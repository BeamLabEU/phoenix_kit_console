defmodule PhoenixKitConsole.Agent.Notices do
  @moduledoc """
  Notices: the site tells its console that something happened, in its own words, and the
  console tells its people. Called through `PhoenixKitConsole.Agent.notify/2` and
  `PhoenixKitConsole.Agent.resolve/2`:

      PhoenixKitConsole.Agent.notify("shelly.signed_out",
        level: :critical,
        title: "Shelly signed out all accounts",
        message: "Boilers can't be controlled until someone signs in again on the Devices page."
      )

      PhoenixKitConsole.Agent.resolve("shelly.signed_out", message: "Signed in again.")

  The **key** names the condition (`[a-z0-9_.:-]`, 1–80 characters, starting with a letter
  or digit, never `console.`): a console keeps one open incident per key, so calling
  `notify/2` again while it is open updates it rather than raising a second one, and
  `resolve/2` closes it. Levels are `:info`, `:warning` (the default) and `:critical`. The
  title (required, at most 120 characters) and message (optional, at most 1,000) are plain
  text: no HTML, no Markdown, and a console never makes a link in them clickable. Longer
  text is cut (in code points), with a warning in the log. Never put credentials or personal data in them.

  **Safe to call on every poll.** A call that repeats what the console was last told (same
  key, level, title and message; a `resolve/2` of a key that isn't open) reads the link row
  and writes nothing, so a health check can call it every time it runs.

  ## Off until the site admin switches it on

  Like every item, notices are off for a link until a site admin turns on "Notices" on
  Settings → Console (`set_sharing/2`): deploying code that calls `notify/2` doesn't start
  sending text to a console by itself. While off, `notify/2` answers
  `{:error, :not_shared}` and keeps nothing.

  ## Delivery

  `notify/2` writes the notice into the link's **outbox** (`settings["outbox"]`, under the
  row lock) and asks for an early check-in: within 15 s of the last one, not after the full
  delay. Notices travel only inside signed check-ins, so they share the chain token that
  tells a copy of the site's database from the site (a copy is held apart, and sends
  nothing but its heartbeat). The console acknowledges each notice by id
  (`"notices_ack"`), and only then does it leave the outbox; a lost reply sends it again,
  and the console recognises it. A notice the console refuses for good
  (`"notices_refused"`: invalid, or notices from this site blocked by its owner) leaves
  too, and the settings page shows why. Anything else stays and goes with the next
  check-ins, however long the console is away: nothing in the outbox expires.

  Each notice is an event with its own `id` and a per-link `seq`. Two notices for one key
  that wait together and say the same thing happened (an open followed by a newer open)
  become one, the newer; an open and a resolve both go, so a condition that came and went
  between two check-ins still reaches the console.

  At most #{50} notices wait per link (`{:error, :outbox_full}`; a `resolve/2` has 10 more
  places and 16 KB more, so a condition can usually be closed), and at most 16 KB of them
  go in one check-in, ahead of items: those no check-in carried yet first, so notices the
  console keeps putting off (over its limits) never hold back newer ones.

  ## Console support

  A console that accepts notices says so in every reply (`capabilities.notices`). Until a
  link's console has answered once, notices wait; a console that answers without the
  capability gets none (`{:error, :console_unsupported}`), and what waited stays until it
  gains it or an admin discards it.
  """

  import Ecto.Query

  alias PhoenixKitConsole.Agent, as: ConsoleAgent
  alias PhoenixKitConsole.Agent.{CheckInWorker, Items, Link}
  alias PhoenixKitConsole.{Crypto, Snapshots}

  require Logger

  @levels ~w(info warning critical)
  @key ~r/\A[a-z0-9][a-z0-9_.:\-]{0,79}\z/
  @max_title 120
  @max_message 1_000
  @max_outbox 50
  @resolve_reserve 10
  @max_outbox_bytes 96 * 1024
  @resolve_reserve_bytes 16 * 1024
  @max_known 200
  @body_bytes 16 * 1024
  @body_count 20
  @early_gap 15
  @max_refused_log 10
  # How long the same text of a refused notice is held back (`unchanged?/2`).
  @refused_backoff 3_600

  @type level :: :info | :warning | :critical

  @doc "The levels a notice may have."
  @spec levels() :: [level()]
  def levels, do: Enum.map(@levels, &String.to_existing_atom/1)

  @doc """
  Raises (or updates) the notice `key` on every link that shares notices. Options:
  `:level` (`:info | :warning | :critical`, default `:warning`), `:title` (required),
  `:message`.

  Returns `:ok` when the notice is waiting for the console (or the console was already
  told exactly this), `{:error, :invalid}` for a bad key, level or title,
  `{:error, :not_linked}` with no active or paused link, `{:error, :not_shared}` while
  notices are off for the link, `{:error, :console_unsupported}` when its console doesn't
  accept notices, `{:error, :outbox_full}`, and `{:error, :unavailable}` when the database
  can't be read or written.

  Safe inside the host's own transaction: it never raises, exits or rolls back. Whatever
  it answers, the caller's transaction is left as it was (a full outbox or an unchanged
  notice writes nothing and marks nothing failed).
  """
  @spec notify(String.t(), keyword()) :: :ok | {:error, atom()}
  def notify(key, opts \\ []) do
    isolated(key, fn ->
      with {:ok, event} <- build(key, "open", opts) do
        deliver(event)
      end
    end)
  end

  @doc """
  Says the condition `key` is over. Option `:message` (what changed). `:ok` also when `key`
  isn't open (nothing is sent).
  """
  @spec resolve(String.t(), keyword()) :: :ok | {:error, atom()}
  def resolve(key, opts \\ []) do
    isolated(key, fn ->
      with {:ok, event} <- build(key, "resolved", opts) do
        deliver(event)
      end
    end)
  end

  @savepoint "phoenix_kit_console_notice"
  @hurry_savepoint "phoenix_kit_console_hurry"

  # `notify/2` and `resolve/2` run inside the host's transactions. Inside one, the work runs
  # under a SAVEPOINT and never through `repo.transaction/1`: a raise that crosses a nested
  # `repo.transaction` marks the outer one failed, and a failed statement aborts the whole
  # PostgreSQL transaction unless it is rolled back to a savepoint. So a database error (a
  # lock timeout, a dropped table) is rolled back to the savepoint and answered
  # `{:error, :unavailable}`, and the host's transaction goes on as if nothing was called.
  defp isolated(key, fun) do
    repo = ConsoleAgent.repo()

    if repo.in_transaction?() do
      in_savepoint(repo, @savepoint, fn -> guarded(key, fun) end)
    else
      guarded(key, fun)
    end
  rescue
    e -> unavailable(key, e.__struct__)
  catch
    kind, _reason -> unavailable(key, kind)
  end

  # Runs `fun`, which never raises: `{:error, :unavailable}` undoes what it did.
  defp in_savepoint(repo, name, fun) do
    repo.query!("SAVEPOINT #{name}", [], log: false)

    case fun.() do
      {:error, :unavailable} = error ->
        # ROLLBACK TO keeps the savepoint; release it so a host transaction that sends
        # many failing notices doesn't collect one per call.
        _ = repo.query("ROLLBACK TO SAVEPOINT #{name}", [], log: false)
        _ = repo.query("RELEASE SAVEPOINT #{name}", [], log: false)
        error

      result ->
        repo.query!("RELEASE SAVEPOINT #{name}", [], log: false)
        result
    end
  end

  defp guarded(key, fun) do
    fun.()
  rescue
    e -> unavailable(key, e.__struct__)
  catch
    kind, _reason -> unavailable(key, kind)
  end

  defp unavailable(key, what) do
    Logger.warning("[Console agent] notify: #{inspect(key)} not queued: #{inspect(what)}")
    {:error, :unavailable}
  end

  # ── building and checking ──────────────────────────────────────────────

  defp build(key, state, opts) when is_binary(key) and is_list(opts) do
    level = Keyword.get(opts, :level, :warning)
    title = opts |> Keyword.get(:title) |> text(@max_title, key, :title)
    message = opts |> Keyword.get(:message) |> text(@max_message, key, :message)

    cond do
      not valid_key?(key) ->
        Logger.warning("[Console agent] notify: invalid key #{inspect(key)}")
        {:error, :invalid}

      level not in levels() ->
        Logger.warning("[Console agent] notify: #{key} has level #{inspect(level)}")
        {:error, :invalid}

      state == "open" and title in [nil, ""] ->
        Logger.warning("[Console agent] notify: #{key} needs a title")
        {:error, :invalid}

      true ->
        event =
          %{"key" => key, "state" => state, "level" => Atom.to_string(level)}
          |> put_text("title", if(state == "open", do: title))
          |> put_text("message", message)

        {:ok, Map.put(event, "hash", fingerprint(event))}
    end
  end

  defp build(_key, _state, _opts), do: {:error, :invalid}

  @doc "Whether `key` is a notice key a site may use."
  @spec valid_key?(term()) :: boolean()
  def valid_key?(key) when is_binary(key),
    do: Regex.match?(@key, key) and not String.starts_with?(key, "console.")

  def valid_key?(_key), do: false

  defp put_text(event, _field, nil), do: event
  defp put_text(event, _field, ""), do: event
  defp put_text(event, field, value), do: Map.put(event, field, value)

  # Plain text: valid UTF-8, no NUL or other control characters (line breaks kept in a
  # message, none in a title), no bidirectional overrides, cut to `max` code points.
  defp text(nil, _max, _key, _field), do: nil

  defp text(value, max, key, field) when is_binary(value) do
    cleaned = clean(value, field)

    # Code points, as the console's columns count them (a grapheme may hold many).
    points = String.codepoints(cleaned)

    if length(points) > max do
      Logger.warning("[Console agent] notify: #{key}'s #{field} is cut to #{max} characters")
      points |> Enum.take(max) |> Enum.join() |> String.trim()
    else
      cleaned
    end
  end

  defp text(value, max, key, field) when is_number(value),
    do: text(to_string(value), max, key, field)

  defp text(_value, _max, _key, _field), do: nil

  @controls ~r/[\x{0000}-\x{0008}\x{000B}\x{000C}\x{000E}-\x{001F}\x{007F}-\x{009F}\x{200B}-\x{200F}\x{202A}-\x{202E}\x{2060}-\x{2064}\x{2066}-\x{2069}\x{061C}\x{FEFF}\x{00AD}\x{034F}\x{115F}\x{1160}\x{17B4}\x{17B5}\x{180B}-\x{180F}\x{3164}\x{FFA0}\x{E0000}-\x{E007F}]/u

  @doc false
  def clean(value, field) do
    value =
      value
      |> String.replace_invalid()
      |> String.replace(~r/\r\n?|[\x{2028}\x{2029}\x{0085}]/u, "\n")
      |> String.replace(@controls, "")

    case field do
      :title ->
        value |> String.replace(~r/\s+/u, " ") |> String.trim()

      _ ->
        value
        |> String.replace(~r/[\t ]+/u, " ")
        |> String.replace(~r/\n{3,}/u, "\n\n")
        |> String.trim()
    end
  end

  defp fingerprint(event) do
    [event["state"], event["level"], event["title"] || "", event["message"] || ""]
    |> Enum.join(<<0>>)
    |> Crypto.hash()
  end

  # ── the outbox ─────────────────────────────────────────────────────────

  defp deliver(event) do
    case links() do
      [] ->
        {:error, :not_linked}

      links ->
        results = Enum.map(links, &deliver_to(&1, event))

        if Enum.member?(results, :ok), do: :ok, else: hd(results)
    end
  end

  # One console at a time (`ConsoleAgent.start_linking/3`), but the table allows several.
  defp links do
    ConsoleAgent.repo().all(from(l in Link, where: l.status in ["active", "paused"]))
  end

  defp deliver_to(%Link{} = link, event) do
    cond do
      not sharing?(link) ->
        {:error, :not_shared}

      unsupported?(link) ->
        {:error, :console_unsupported}

      # Cheap path: what the console was last told, or what waits already. No lock, no write.
      unchanged?(link.settings || %{}, event) ->
        :ok

      true ->
        enqueue(link, event)
    end
  end

  @doc "Whether `link` shares notices (Settings → Console → Notices)."
  @spec sharing?(Link.t()) :: boolean()
  def sharing?(%Link{settings: settings}), do: Map.get(settings || %{}, "notices") == true

  @doc """
  The console has answered and doesn't accept notices: its last acknowledged reply named
  no `notices` capability (or none at all, as an older console's does). Unknown (no reply
  yet) is not unsupported.
  """
  @spec unsupported?(Link.t()) :: boolean()
  def unsupported?(%Link{} = link),
    do: Items.console_answered?(link) and not supported_caps?(Items.console_capabilities(link))

  @doc "Whether the console of `link` said it accepts notices."
  @spec supported?(Link.t()) :: boolean()
  def supported?(%Link{} = link), do: supported_caps?(Items.console_capabilities(link))

  defp supported_caps?(caps), do: match?(n when is_integer(n) and n >= 1, caps["notices"])

  # The last state of `key` the site queued or the console accepted is this one already.
  # A resolve of a key never opened (or already resolved) is no news either.
  # Keys whose last state the console may not hold: the next call of either state goes.
  defp unknown(known, keys),
    do: Enum.reduce(keys, known, &Map.put(&2, &1, %{"s" => "?"}))

  # A notice the console refused for good is remembered with its text (`"s" => "refused"`):
  # the same text again is no news until the back-off (`@refused_backoff`) ends, so a health
  # check calling `notify/2` on every poll does not resend a blocked notice every 15 s.
  # Different text goes at once; after the back-off the same text is tried again (the owner
  # may have unblocked the site).
  defp unchanged?(settings, %{"key" => key, "state" => state, "hash" => hash}) do
    known = get_in(settings, ["notice_keys", key])

    case {state, known} do
      {_, %{"s" => "refused", "h" => ^hash, "until" => until}} -> not passed?(until)
      {_, %{"s" => "refused"}} -> false
      {"resolved", nil} -> settings["notice_keys_overflow"] != true
      {"resolved", %{"s" => "resolved"}} -> true
      {_, %{"h" => ^hash}} -> true
      _ -> false
    end
  end

  defp passed?(until) when is_integer(until), do: System.os_time(:second) >= until
  defp passed?(_until), do: true

  # Under the row lock. Every outcome but a write leaves the transaction with a value, never
  # a rollback or a throw: `notify/2` is called inside the host's own transactions, and a
  # rollback (or a throw through `repo.transaction`) of a nested transaction marks the
  # host's outer one as failed, so a console outage would discard the host's writes.
  defp enqueue(link, event) do
    repo = ConsoleAgent.repo()

    locked_enqueue = fn ->
      case repo.one(from(l in Link, where: l.uuid == ^link.uuid, lock: "FOR UPDATE")) do
        nil -> {:error, :not_linked}
        locked -> enqueue_locked(repo, locked, event)
      end
    end

    # Inside the host's transaction (and `isolated/2`'s savepoint) the row lock is held to
    # its end; otherwise in a transaction of our own.
    result =
      if repo.in_transaction?(),
        do: {:ok, locked_enqueue.()},
        else: repo.transaction(locked_enqueue)

    case result do
      {:ok, :queued} ->
        hurry(link.uuid)
        :ok

      {:ok, :unchanged} ->
        :ok

      {:ok, {:error, reason}} ->
        {:error, reason}

      {:error, _reason} ->
        {:error, :unavailable}
    end
  end

  defp enqueue_locked(repo, locked, event) do
    settings = locked.settings || %{}

    cond do
      Map.get(settings, "notices") != true ->
        {:error, :not_shared}

      unchanged?(settings, event) ->
        :unchanged

      true ->
        with {:ok, settings} <- put_event(settings, event), do: write(repo, locked, settings)
    end
  end

  defp write(repo, locked, settings) do
    case locked |> Ecto.Changeset.change(settings: settings) |> repo.update() do
      {:ok, _link} -> :queued
      {:error, _changeset} -> {:error, :unavailable}
    end
  end

  defp put_event(settings, event) do
    # Never lower than the clock (milliseconds): a restored database, whose counter went
    # back, still numbers its new notices above what the console holds.
    seq = max(int(settings["notice_seq"]) + 1, System.os_time(:millisecond))
    outbox = Map.get(settings, "outbox", [])

    # A newer open of a key whose open is still waiting says the same thing happened, with
    # newer words: it takes the older one's place. An open and a resolve both go.
    state = event["state"]

    outbox =
      case outbox |> Enum.filter(&(&1["key"] == event["key"])) |> List.last() do
        %{"state" => ^state, "id" => id} -> Enum.reject(outbox, &(&1["id"] == id))
        _ -> outbox
      end

    {room, bytes} =
      if event["state"] == "resolved",
        do: {@max_outbox + @resolve_reserve, @max_outbox_bytes + @resolve_reserve_bytes},
        else: {@max_outbox, @max_outbox_bytes}

    entry =
      event
      |> Map.delete("hash")
      |> Map.merge(%{
        "id" => Crypto.random_token(),
        "seq" => seq,
        "at" => DateTime.to_iso8601(ConsoleAgent.now())
      })

    outbox = outbox ++ [entry]

    if length(outbox) > room or byte_size(JSON.encode!(outbox)) > bytes do
      {:error, :outbox_full}
    else
      {:ok,
       settings
       |> Map.put("outbox", outbox)
       |> Map.put("notice_seq", seq)
       |> remember(event, seq)}
    end
  end

  # What was last said of each key, for the cheap path. A cache of what the site sent, not
  # data, and never more than #{@max_known} keys: past that the oldest resolved, refused or
  # unknown ones are forgotten first, then the oldest open ones (keys per order or per
  # user would otherwise grow the link's row for good). A forgotten key's next open is
  # sent. Its next resolve is not, unless an open key was ever forgotten on this link
  # (`notice_keys_overflow`): then a resolve of a key not in the cache is sent once, so
  # an incident the console holds open is still closed (a console ignores a resolve of a
  # key it has no open incident for).
  defp remember(settings, %{"key" => key, "state" => state, "hash" => hash}, seq) do
    known =
      settings
      |> Map.get("notice_keys", %{})
      |> Map.put(key, %{"s" => state, "h" => hash, "q" => seq})

    put_known(settings, known, [key])
  end

  # The cache, capped (never dropping the keys in `keep`, just written), and whether an open
  # key ever had to go.
  defp put_known(settings, known, keep) do
    {known, forgot_open?} = cap_known(known, keep)

    settings
    |> Map.put("notice_keys", known)
    |> then(&if forgot_open?, do: Map.put(&1, "notice_keys_overflow", true), else: &1)
  end

  defp int(n) when is_integer(n), do: n
  defp int(_), do: 0

  @doc false
  # `{known, whether an open key had to go}`, at most #{@max_known} keys.
  # The order keys go in: resolved first, then refused, then unknown ("?", which may be an
  # incident the console holds open), then open; the oldest first within each; the keys in
  # `keep` (just written) last, so a key's own call is never undone by the cap.
  def cap_known(known, keep \\ []) do
    over = map_size(known) - @max_known

    if over > 0 do
      keep = MapSet.new(keep)

      drop =
        known
        |> Enum.sort_by(fn {k, v} ->
          {MapSet.member?(keep, k), forget_rank(v["s"]), int(v["q"])}
        end)
        |> Enum.take(over)

      forgot_open? = Enum.any?(drop, fn {_k, v} -> v["s"] in ["open", "?"] end)
      {Map.drop(known, Enum.map(drop, &elem(&1, 0))), forgot_open?}
    else
      {known, false}
    end
  end

  defp forget_rank("resolved"), do: 0
  defp forget_rank("refused"), do: 1
  defp forget_rank("open"), do: 3
  defp forget_rank(_unknown), do: 2

  @doc "The notices waiting for the console of `link`, oldest first."
  @spec waiting(Link.t()) :: [map()]
  def waiting(%Link{settings: settings}), do: Map.get(settings || %{}, "outbox", [])

  @doc "The last notices the console refused for good, newest first (`id`, `key`, `reason`, `at`)."
  @spec refused(Link.t()) :: [map()]
  def refused(%Link{settings: settings}), do: Map.get(settings || %{}, "notices_refused", [])

  @doc "How many notices the console of `link` acknowledged since notices were switched on."
  @spec delivered(Link.t()) :: non_neg_integer()
  def delivered(%Link{settings: settings}), do: Map.get(settings || %{}, "notices_delivered", 0)

  @doc """
  Switches notices on or off for a link. Off keeps what waits (an admin discards it with
  `discard/1`) and sends nothing until it is on again.
  """
  @spec set_sharing(Link.t(), boolean()) :: {:ok, Link.t()} | {:error, term()}
  def set_sharing(%Link{uuid: uuid}, on?) when is_boolean(on?) do
    with {:ok, link} <- Items.update_settings(uuid, &Map.put(&1, "notices", on?)) do
      if on?, do: hurry(uuid)
      {:ok, link}
    end
  end

  @doc """
  Discards what waits in the outbox of `link`, by hand (Settings → Console). Its keys are
  marked unknown, so the next `notify/2` or `resolve/2` of one of them is sent again (the
  console may hold an open incident the discarded resolve would have closed).
  """
  @spec discard(Link.t()) :: {:ok, Link.t()} | {:error, term()}
  def discard(%Link{uuid: uuid}) do
    Items.update_settings(uuid, fn settings ->
      keys = settings |> Map.get("outbox", []) |> Enum.map(& &1["key"])

      settings
      |> Map.put("outbox", [])
      |> put_known(unknown(Map.get(settings, "notice_keys", %{}), keys), keys)
    end)
  end

  # ── on the wire ────────────────────────────────────────────────────────

  @doc false
  # The notices a check-in of `link` carries: oldest unsent first, at most #{@body_count} and
  # #{div(@body_bytes, 1024)} KB, only while notices are on and the console accepts them.
  # Added before the items, so the items' budget counts them.
  def add_to_body(body, %Link{} = link) do
    with true <- sharing?(link) and supported?(link),
         [_ | _] = outbox <- waiting(link) do
      # Those no check-in carried yet go first, then the ones the console put off: a batch
      # it keeps putting off (over its limits) never holds back what came after it.
      sent = Map.get(link.settings || %{}, "notice_seq_sent", 0)
      outbox = Enum.sort_by(outbox, &{(&1["seq"] || 0) <= sent, &1["seq"] || 0})

      case batch(outbox) do
        [] -> body
        batch -> Map.put(body, "notices", batch)
      end
    else
      _ -> body
    end
  end

  # As many of `outbox` as one check-in carries, in order: at most #{@body_count}, within
  # #{div(@body_bytes, 1024)} KB (two brackets, and a comma or nothing per entry).
  defp batch(outbox) do
    {batch, _} =
      Enum.reduce_while(outbox, {[], 2}, fn entry, {acc, used} ->
        size = byte_size(JSON.encode!(entry)) + 1

        if length(acc) >= @body_count or used + size > @body_bytes,
          do: {:halt, {acc, used}},
          else: {:cont, {[entry | acc], used + size}}
      end)

    Enum.reverse(batch)
  end

  @doc false
  # After an acknowledged check-in: the notices the console stored (`notices_ack`) or
  # refused for good (`notices_refused`, `%{id => reason}`) leave the outbox, by id (one
  # queued meanwhile, even for the same key, stays). Nothing else is removed.
  def after_ack(%Link{uuid: uuid}, body, reply) do
    sent = Map.get(body, "notices", [])

    if sent != [] do
      sent_ids = MapSet.new(sent, & &1["id"])
      acked = reply |> Map.get("notices_ack") |> ids() |> Enum.filter(&(&1 in sent_ids))

      refused = refused_ids(reply["notices_refused"], sent_ids)

      gone = MapSet.new(acked ++ Map.keys(refused))

      Items.update_settings(uuid, fn settings ->
        settings
        |> Map.put(
          "notice_seq_sent",
          max(Map.get(settings, "notice_seq_sent", 0), sent_seq(body))
        )
        |> settle(sent, gone, refused)
      end)
    end

    :ok
  rescue
    e ->
      Logger.warning(
        "[Console agent] recording delivered notices failed: #{inspect(e.__struct__)}"
      )

      :ok
  end

  defp settle(settings, sent, gone, refused) do
    outbox = Map.get(settings, "outbox", [])
    {left, removed} = Enum.split_with(outbox, &(&1["id"] not in gone))

    log =
      for entry <- sent, Map.has_key?(refused, entry["id"]) do
        %{
          "id" => entry["id"],
          "key" => entry["key"],
          "reason" => refused[entry["id"]],
          "at" => DateTime.to_iso8601(ConsoleAgent.now())
        }
      end

    # A refused key keeps what was refused (`unchanged?/2`): the same text again waits out
    # the back-off, then is tried again (the owner may unblock the site, and a refused
    # resolve may have left an incident open there); other text goes at once.
    refused_entries = for e <- removed, Map.has_key?(refused, e["id"]), do: e
    still_waiting = MapSet.new(left, & &1["key"])
    delivered = Enum.count(removed, &(not Map.has_key?(refused, &1["id"])))

    settings
    |> Map.put("outbox", left)
    |> Map.update("notices_delivered", delivered, &(&1 + delivered))
    |> Map.put(
      "notices_refused",
      Enum.take(Enum.reverse(log) ++ Map.get(settings, "notices_refused", []), @max_refused_log)
    )
    |> then(fn settings ->
      refused = Enum.reject(refused_entries, &MapSet.member?(still_waiting, &1["key"]))
      known = Enum.reduce(refused, Map.get(settings, "notice_keys", %{}), &refused_key/2)
      put_known(settings, known, Enum.map(refused, & &1["key"]))
    end)
  end

  defp refused_key(entry, known) do
    Map.put(known, entry["key"], %{
      "s" => "refused",
      "h" => fingerprint(entry),
      "q" => entry["seq"] || 0,
      "until" => System.os_time(:second) + @refused_backoff
    })
  end

  defp refused_ids(%{} = map, sent_ids),
    do: for({id, reason} <- map, id in sent_ids, into: %{}, do: {id, reason(reason)})

  defp refused_ids(_other, _sent_ids), do: %{}

  defp ids(list) when is_list(list), do: list |> Enum.filter(&is_binary/1) |> Enum.take(200)
  defp ids(_), do: []

  defp reason(r) when is_binary(r), do: Snapshots.clean(r, 40)
  defp reason(_), do: "refused"

  # ── an early check-in ─────────────────────────────────────────────────

  @doc false
  # Brings the next check-in of `link_uuid` forward to 15 s after the last one (at least
  # 2 s from now), when notices wait that the last check-in didn't carry. Only on a healthy
  # link: one backing off after failures keeps its back-off, and one checking in right now
  # is brought forward by `CheckInWorker` when that check-in ends.
  #
  # Never raises. Inside a host's transaction (`notify/2`) it runs under a savepoint of its
  # own: failing here undoes only this, and the notice goes with the next ordinary check-in.
  # Only the row is moved there, not the waiting job: its row in `oban_jobs` would stay
  # locked until the host commits, and Oban stages all due jobs, of every queue, in one
  # UPDATE that waits for it. The job runs at its own time (within the console's delay).
  def hurry(link_uuid) do
    repo = ConsoleAgent.repo()

    if repo.in_transaction?(),
      do: in_savepoint(repo, @hurry_savepoint, fn -> try_hurry(link_uuid) end),
      else: try_hurry(link_uuid)

    :ok
  end

  defp try_hurry(link_uuid) do
    case ConsoleAgent.repo().get(Link, link_uuid) do
      %Link{status: "active", failures: 0} = link ->
        if early?(link), do: bring_forward(link)
        :ok

      _ ->
        :ok
    end
  rescue
    e -> not_hurried(e.__struct__)
  catch
    kind, _reason -> not_hurried(kind)
  end

  defp not_hurried(what) do
    Logger.warning("[Console agent] a check-in was not brought forward: #{inspect(what)}")
    {:error, :unavailable}
  end

  @doc false
  # Whether notices wait that no check-in has carried yet (a check-in that carried them and
  # whose reply was lost is retried on the normal schedule).
  def early?(%Link{} = link) do
    held? = link.last_reply_status in Link.held_statuses()
    sent = Map.get(link.settings || %{}, "notice_seq_sent", 0)

    sharing?(link) and supported?(link) and not held? and
      Enum.any?(waiting(link), &((&1["seq"] || 0) > sent))
  end

  defp bring_forward(link) do
    now = ConsoleAgent.now()
    soon = DateTime.add(now, 2)

    soon =
      case link.last_check_in_at do
        %DateTime{} = last ->
          after_last = DateTime.add(last, @early_gap)
          if DateTime.compare(after_last, soon) == :gt, do: after_last, else: soon

        nil ->
          soon
      end

    {count, _} =
      ConsoleAgent.repo().update_all(
        from(l in Link,
          where: l.uuid == ^link.uuid and l.status == "active" and l.failures == 0,
          where: is_nil(l.lease_until) or l.lease_until < ^now,
          where: is_nil(l.next_due_at) or l.next_due_at > ^soon
        ),
        set: [next_due_at: soon]
      )

    if count == 1, do: reschedule(%{link | next_due_at: soon})
  end

  # Not inside a host's transaction (`hurry/1`); `Oban.insert/1` would also open a nested
  # one, whose failure marks the host's as failed, savepoint or not.
  defp reschedule(link) do
    unless ConsoleAgent.repo().in_transaction?(), do: CheckInWorker.schedule(link)
  end

  @doc false
  # The highest `seq` a check-in body carried, for `early?/1` (written when it is
  # acknowledged, in `after_ack/3`'s bookkeeping).
  def sent_seq(body) do
    body |> Map.get("notices", []) |> Enum.map(&(&1["seq"] || 0)) |> Enum.max(fn -> 0 end)
  end
end
