defmodule PhoenixKitConsole.CheckIns do
  @moduledoc """
  The console's half of a check-in (plan §3): verify the signed envelope, decide what the
  presented chain token means, record what the site reported, answer.

  Only **hashes** of tokens are stored. A link's `head_hash` is the token its next check-in
  must present; `prev_head_hash` the one before it. With `H` = SHA-256:

  | link | presented / next | verdict |
  |---|---|---|
  | pending | `""` | activate: head = H(next) |
  | active | H(presented) = head | rotate: prev = head, head = H(next) |
  | active | H(presented) = prev, H(next) = head | the reply was lost: ack again |
  | active | `""`, no prev, H(next) = head | the activation reply was lost: ack again |
  | active | H(presented) = prev, H(next) ≠ head | two installations moved on from one token: **forked** |
  | active | anything else, head used recently | another copy is checking in: **forked** |
  | active | anything else, head quiet | a restore, or a copy of a dead original: **quarantined** |
  | quarantined | H(presented) = the owner-accepted token | becomes the head again: active |
  | quarantined | `""`, H(next) = the owner-accepted next | a restore from before the first ack: active |

  A forked link answers `forked` to everyone until the owner acts (revoke, re-link); a
  quarantined one `quarantined` until the owner accepts the installation that came back.
  A revoked link answers `revoked`, the only answer that makes a site stop.

  Each check-in runs under a row lock on the link, so two arriving at once are decided one
  after the other.
  """

  import Ecto.Query

  alias PhoenixKit.ConsoleAgent.{Crypto, Envelope}
  alias PhoenixKitConsole.{Events, Nonces, Snapshots}
  alias PhoenixKitConsole.Schemas.{Site, SiteLink}

  @default_delay 60
  @penalty_delay 300
  @min_recent_seconds 900

  @doc "The delay the console asks for between check-ins, in seconds."
  @spec default_delay() :: pos_integer()
  def default_delay,
    do: Application.get_env(:phoenix_kit_console, :check_in_delay, @default_delay)

  @doc "Handles one check-in request. Returns `{http_status, reply_map}`."
  @spec handle(Plug.Conn.t(), binary(), keyword()) :: {pos_integer(), map()}
  def handle(conn, raw, opts \\ []) do
    with {:ok, env} <- read_envelope(conn),
         {:ok, link} <- find_link(env.link),
         {:ok, key} <- link_key(link),
         {:ok, env} <- verify(conn, raw, key),
         {:ok, body} <- decode_body(raw),
         {:ok, presented, next} <- tokens(body),
         :ok <- claim(link, env.nonce) do
      decide(link.uuid, presented, next, body, Keyword.get(opts, :ip))
    else
      {:error, reason} -> error(reason)
    end
  end

  defp read_envelope(conn) do
    case Envelope.read(conn) do
      {:ok, env} -> {:ok, env}
      {:error, _} -> {:error, :bad_signature}
    end
  end

  defp find_link(link_id) do
    with {:ok, uuid} <- Ecto.UUID.cast(link_id),
         %SiteLink{} = link <- repo().get(SiteLink, uuid) do
      {:ok, link}
    else
      _ -> {:error, :unknown_link}
    end
  end

  defp link_key(%SiteLink{public_key: key}) do
    case Crypto.decode_public_key(key) do
      {:ok, key} -> {:ok, key}
      :error -> {:error, :unknown_link}
    end
  end

  defp verify(conn, raw, key) do
    case Envelope.verify(conn, raw, key, "check_in") do
      {:ok, env} -> {:ok, env}
      {:error, _} -> {:error, :bad_signature}
    end
  end

  defp decode_body(raw) do
    case Jason.decode(raw) do
      {:ok, %{} = body} -> {:ok, body}
      _ -> {:error, :invalid_body}
    end
  end

  defp tokens(%{"presented" => presented, "next" => next})
       when is_binary(presented) and is_binary(next) and byte_size(next) in 16..128 and
              byte_size(presented) <= 128,
       do: {:ok, presented, next}

  defp tokens(_), do: {:error, :invalid_body}

  defp claim(link, nonce) do
    case Nonces.claim(link.uuid, nonce) do
      :ok -> :ok
      {:error, :replay} -> {:error, :replay}
    end
  end

  defp decide(link_uuid, presented, next, body, ip) do
    result =
      repo().transaction(fn ->
        link_uuid
        |> lock_link()
        |> decide_locked(presented, next, body, ip)
      end)

    case result do
      {:ok, {verdict, link}} ->
        announce(verdict, link)
        answer(verdict, link)

      {:error, reason} ->
        error(reason)
    end
  end

  defp lock_link(uuid),
    do: repo().one(from(l in SiteLink, where: l.uuid == ^uuid, lock: "FOR UPDATE"))

  # Deleted by the pending-link sweep between the lookup and the lock.
  defp decide_locked(nil, _presented, _next, _body, _ip), do: repo().rollback(:unknown_link)

  defp decide_locked(link, presented, next, body, ip) do
    hp = if presented == "", do: nil, else: Crypto.hash(presented)
    hn = Crypto.hash(next)
    verdict = verdict(link, hp, hn)
    {verdict, apply_verdict(link, verdict, hp, hn, body, ip)}
  end

  @doc false
  # The decision table of the moduledoc, on hashes. Pure.
  def verdict(%SiteLink{status: "revoked"}, _hp, _hn), do: :revoked
  def verdict(%SiteLink{status: "forked"}, _hp, _hn), do: :forked

  def verdict(%SiteLink{status: "pending"}, nil, _hn), do: :activate
  def verdict(%SiteLink{status: "pending"}, _hp, _hn), do: :not_active

  def verdict(%SiteLink{status: "quarantined"} = link, hp, hn) do
    no_token = SiteLink.no_token()

    cond do
      hp != nil and eq?(hp, link.accepted_presented_hash) ->
        :adopt

      # Restored from before its first acknowledged check-in: it has only its next token.
      is_nil(hp) and link.accepted_presented_hash == no_token and
          eq?(hn, link.candidate_next_hash) ->
        :adopt

      true ->
        :quarantined
    end
  end

  # The activation pair resent (its reply was lost): nothing presented yet, next is the head.
  def verdict(%SiteLink{status: "active", prev_head_hash: nil} = link, nil, hn) do
    if eq?(hn, link.head_hash), do: :retry, else: unknown_token(link)
  end

  def verdict(%SiteLink{status: "active"} = link, nil, _hn), do: unknown_token(link)

  def verdict(%SiteLink{status: "active"} = link, hp, hn) do
    cond do
      eq?(hp, link.head_hash) -> :rotate
      eq?(hp, link.prev_head_hash) -> previous_token(link, hn)
      true -> unknown_token(link)
    end
  end

  def verdict(_link, _hp, _hn), do: :not_active

  # The previous head again: the same pair resent (lost reply) or a second successor (copy).
  defp previous_token(link, hn), do: if(eq?(hn, link.head_hash), do: :retry, else: :fork)

  # A token the chain doesn't know: a copy running beside a live head, or a restore.
  defp unknown_token(link), do: if(recently_active?(link), do: :fork, else: :quarantine)

  defp eq?(a, b) when is_binary(a) and is_binary(b), do: Crypto.secure_equal?(a, b)
  defp eq?(_a, _b), do: false

  # The current head checked in within three of its delays (at least 15 minutes): a
  # different token now is another installation running beside it.
  defp recently_active?(%SiteLink{last_check_in_at: nil}), do: false

  defp recently_active?(%SiteLink{last_check_in_at: at, last_delay: delay}) do
    window = max(3 * (delay || @default_delay), @min_recent_seconds)
    DateTime.diff(now(), at) <= window
  end

  defp apply_verdict(link, verdict, hp, hn, body, ip)
       when verdict in [:activate, :rotate, :adopt] do
    head =
      case verdict do
        :activate -> %{head_hash: hn, prev_head_hash: nil, activated_at: now()}
        :rotate -> %{head_hash: hn, prev_head_hash: link.head_hash}
        # The site's live counter came back with its database, below the fence this
        # console last saw: start the fence again, or every socket it opens is refused.
        :adopt -> %{head_hash: hn, prev_head_hash: hp, live_fence: 0, live_seen_at: nil}
      end

    link
    |> Ecto.Changeset.change(
      Map.merge(head, %{
        status: "active",
        candidate_presented_hash: nil,
        candidate_next_hash: nil,
        accepted_presented_hash: nil,
        quarantined_at: nil
      })
    )
    |> seen(body, ip)
    |> repo().update!()
    |> touch_site("active", body)
    |> Snapshots.store(body)
  end

  # A resent check-in: its items are stored again (an upsert, so idempotent).
  defp apply_verdict(link, :retry, _hp, _hn, body, ip) do
    link
    |> Ecto.Changeset.change()
    |> seen(body, ip)
    |> repo().update!()
    |> touch_site("active", body)
    |> Snapshots.store(body)
  end

  defp apply_verdict(link, :fork, _hp, _hn, _body, ip) do
    link
    |> Ecto.Changeset.change(status: "forked", fork_detected_at: now(), last_ip: ip)
    |> repo().update!()
    |> set_site_status("forked")
  end

  defp apply_verdict(link, :quarantine, hp, hn, _body, ip) do
    link
    |> Ecto.Changeset.change(
      status: "quarantined",
      quarantined_at: now(),
      candidate_presented_hash: hp,
      candidate_next_hash: hn,
      last_ip: ip
    )
    |> repo().update!()
    |> set_site_status("quarantined")
  end

  # Quarantined: remember the latest installation that came back, so the owner accepts the
  # one checking in now. A held site resends the same pair, so once accepted its next
  # check-in presents the same token again (`:adopt` in `verdict/3`). One that presents no
  # token is remembered by its next token, which it resends the same way.
  defp apply_verdict(link, :quarantined, hp, hn, _body, ip) do
    # Once accepted, the candidate stays put; an installation presenting no token can't
    # replace one that presented a token.
    changes =
      if link.accepted_presented_hash || (is_nil(hp) and link.candidate_presented_hash),
        do: [last_ip: ip],
        else: [candidate_presented_hash: hp, candidate_next_hash: hn, last_ip: ip]

    link |> Ecto.Changeset.change(changes) |> repo().update!()
  end

  defp apply_verdict(link, _verdict, _hp, _hn, _body, _ip), do: link

  defp seen(changeset, body, ip) do
    Ecto.Changeset.change(changeset,
      last_check_in_at: now(),
      last_ip: ip,
      last_delay: default_delay(),
      capabilities: capabilities(body["capabilities"]),
      site_info: site_info(body["site"])
    )
  end

  defp site_info(%{} = site) do
    site
    |> Map.take(["url", "name", "phoenix_kit_version"])
    |> Map.filter(fn {_k, v} -> is_binary(v) end)
    |> Map.new(fn {k, v} -> {k, Snapshots.clean(v, 200)} end)
  end

  defp site_info(_), do: %{}

  # Flat and plain, like everything else a site sends that is stored: at most 50 keys,
  # scalar values, text cleaned (PostgreSQL's jsonb refuses a NUL).
  defp capabilities(%{} = map) when map_size(map) <= 50 do
    for {k, v} <- map,
        is_binary(k) and byte_size(k) <= 64,
        key = Snapshots.clean(k, 64),
        is_binary(key),
        value = capability(v),
        not is_nil(value),
        into: %{},
        do: {key, value}
  end

  defp capabilities(_), do: %{}

  defp capability(v) when is_binary(v), do: Snapshots.clean(v, 300)
  defp capability(v) when is_integer(v) or is_boolean(v), do: v

  defp capability(v) when is_list(v),
    do: v |> Enum.take(20) |> Enum.map(&capability/1) |> Enum.reject(&(is_nil(&1) or is_list(&1)))

  defp capability(_), do: nil

  defp touch_site(link, status, body) do
    site = if is_map(body["site"]), do: body["site"], else: %{}

    version =
      case site do
        %{"phoenix_kit_version" => v} when is_binary(v) -> Snapshots.clean(v, 40)
        _ -> nil
      end

    set = [status: status, last_seen_at: now(), phoenix_kit_version: version, updated_at: now()]

    # The site's name is its project title as it is now: renamed there, renamed here. A
    # site that sends none (or a blank one) keeps the name it was linked with.
    set =
      case site_name(site["name"]) do
        nil -> set
        name -> Keyword.put(set, :name, name)
      end

    repo().update_all(from(s in Site, where: s.uuid == ^link.site_uuid), set: set)

    link
  end

  defp site_name(name) when is_binary(name) do
    case name |> Snapshots.clean(200) |> to_string() |> String.trim() do
      "" -> nil
      name -> name
    end
  end

  defp site_name(_name), do: nil

  defp set_site_status(link, status) do
    repo().update_all(from(s in Site, where: s.uuid == ^link.site_uuid),
      set: [status: status, updated_at: now()]
    )

    link
  end

  defp announce(verdict, link) do
    event =
      case verdict do
        :activate -> :site_linked
        :fork -> :link_forked
        :quarantine -> :link_quarantined
        v when v in [:rotate, :retry, :adopt] -> :site_checked_in
        _ -> nil
      end

    if event do
      site = repo().get(Site, link.site_uuid)
      if site, do: Events.broadcast(event, %{org_uuid: site.org_uuid, site_uuid: site.uuid})
    end
  end

  defp answer(verdict, link) when verdict in [:activate, :rotate, :retry, :adopt] do
    {200,
     %{
       "status" => "ok",
       "ack" => true,
       "next_delay" => default_delay(),
       "capabilities" => %{"items" => 1},
       "directives" => %{},
       "services" => %{}
     }
     |> then(fn reply ->
       if link.manifest_hash, do: Map.put(reply, "manifest_ack", link.manifest_hash), else: reply
     end)
     |> PhoenixKitConsole.Live.add_to_reply(link)}
  end

  defp answer(verdict, _link) when verdict in [:fork, :forked],
    do: {200, %{"status" => "forked", "next_delay" => @penalty_delay}}

  defp answer(verdict, _link) when verdict in [:quarantine, :quarantined],
    do: {200, %{"status" => "quarantined", "next_delay" => @penalty_delay}}

  defp answer(:revoked, link), do: {200, %{"status" => "revoked", "link_id" => link.uuid}}

  defp answer(:not_active, _link), do: error(:not_active)

  @doc false
  def error(reason) do
    status =
      case reason do
        :bad_signature -> 401
        :unknown_link -> 404
        :replay -> 409
        _ -> 422
      end

    {status, %{"status" => "error", "reason" => Atom.to_string(reason)}}
  end

  @doc """
  An unlink notice from the site (signed by the link's key): the link is revoked and the
  site kept as a tombstone. Returns `{http_status, reply_map}`.
  """
  @spec unlink(Plug.Conn.t(), binary()) :: {pos_integer(), map()}
  def unlink(conn, raw) do
    with {:ok, env} <- read_envelope(conn),
         {:ok, link} <- find_link(env.link),
         {:ok, key} <- link_key(link),
         {:ok, env} <- verify_type(conn, raw, key, "unlink"),
         :ok <- claim(link, env.nonce) do
      PhoenixKitConsole.Sites.unlink_site(link.site_uuid, :site)
      {200, %{"status" => "ok"}}
    else
      {:error, reason} -> error(reason)
    end
  end

  defp verify_type(conn, raw, key, type) do
    case Envelope.verify(conn, raw, key, type) do
      {:ok, env} -> {:ok, env}
      {:error, _} -> {:error, :bad_signature}
    end
  end

  defp now, do: DateTime.utc_now() |> DateTime.truncate(:second)
  defp repo, do: PhoenixKit.RepoHelper.repo()
end
