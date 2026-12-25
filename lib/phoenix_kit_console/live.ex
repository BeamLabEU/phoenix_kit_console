defmodule PhoenixKitConsole.Live do
  @moduledoc """
  Live view, the console's side.

  * **The viewer lease** (`sites.live_wanted_until`): a member's site page calls `want/2`
    when it opens and every ~45 s while it stays open. The lease is relative (120 s),
    in the database, so every node of the console sees it.
  * **Wake**: `want/2` also asks the site to connect, with a signed
    `POST <site>/…/console/wake` (the path the site gave in its check-in capabilities). At
    most one per site every 10 s, never while a socket is connected, only to a public
    address (`PhoenixKitConsole.Egress`). A wake counts as working only when a socket from
    that link arrives right after it, before any check-in (a check-in is answered
    `go_live`, and the socket that follows is its doing); after 3 that didn't, the console
    stops waking the site (once an hour it tries again) and suggests "Always stay
    connected" to the site admin in its check-in replies.
  * **Fallback**: a check-in while the lease runs is answered with `go_live`.
  * **The socket** (`PhoenixKitConsole.LiveSocket`) forwards the lease to the site
    (`stream` / `idle`), stores what the site sends and tells the open pages.
  """

  import Ecto.Query

  alias PhoenixKit.ConsoleAgent.{Crypto, Envelope}
  alias PhoenixKit.PubSub.Manager
  alias PhoenixKitConsole.{Authz, Egress, Identity}
  alias PhoenixKitConsole.Schemas.{Site, SiteLink}

  @lease_seconds 120
  @wake_every 10
  @max_wake_failures 3
  @wake_credit_seconds 15
  @retry_after 3_600
  @quiet_seconds 30

  @doc "The viewer lease, in seconds."
  @spec lease_seconds() :: pos_integer()
  def lease_seconds, do: @lease_seconds

  @doc "The PubSub topic of one link's live socket."
  @spec link_topic(String.t()) :: String.t()
  def link_topic(link_uuid), do: "phoenix_kit_console:live:" <> link_uuid

  @doc """
  `actor` is looking at `site`: extends its viewer lease, tells a connected socket, and
  wakes the site when no socket is connected. Returns the site's live state
  (`live_state/1`); `:unavailable` when `actor` may not view the site.
  """
  @spec want(Site.t(), map() | nil) :: atom()
  def want(%Site{uuid: uuid} = site, actor) do
    if PhoenixKitConsole.enabled?() and Authz.can?(actor, :view, site),
      do: extend(site, uuid),
      else: :unavailable
  rescue
    _ -> :unavailable
  catch
    :exit, _ -> :unavailable
  end

  defp extend(site, uuid) do
    until = DateTime.add(now(), @lease_seconds)
    repo().update_all(from(s in Site, where: s.uuid == ^uuid), set: [live_wanted_until: until])

    case active_link(uuid) do
      %SiteLink{} = link ->
        Manager.broadcast(link_topic(link.uuid), {:want, @lease_seconds})
        unless connected?(link), do: maybe_wake(link)
        live_state(%{site | live_wanted_until: until})

      nil ->
        :unavailable
    end
  end

  @doc """
  Asks `site`'s report `key` a question over its live socket, on whichever node holds it.
  The answer comes to the calling process as `{:phoenix_kit_console_answer, id, result}`,
  `result` being `{:ok, data}` or `{:error, reason}`; nothing comes when no socket is
  connected, so the caller keeps its own timeout. Returns `{:ok, id}`.

  Only for a report the site's current manifest declares, and only when `actor` may see
  it: any member for an operational report, `:view_business` for the others.
  """
  @spec query(Site.t(), map() | nil, String.t(), map()) ::
          {:ok, String.t()} | {:error, :unavailable | :forbidden}
  def query(%Site{uuid: uuid} = site, actor, key, params)
      when is_binary(key) and is_map(params) do
    with true <- PhoenixKitConsole.enabled?() || {:error, :unavailable},
         %SiteLink{} = link <- active_link(uuid) || {:error, :unavailable},
         %{} = report <- declared_report(link, key) || {:error, :unavailable},
         true <- Authz.can?(actor, report_right(report), site) || {:error, :forbidden} do
      id = Base.url_encode64(:crypto.strong_rand_bytes(9), padding: false)
      Manager.broadcast(link_topic(link.uuid), {:query, id, self(), key, params})
      {:ok, id}
    end
  end

  defp declared_report(%SiteLink{manifest: manifest}, key),
    do: Enum.find(manifest || [], &(&1["key"] == key and &1["kind"] == "report"))

  defp report_right(%{"sensitivity" => "ops"}), do: :view
  defp report_right(_report), do: :view_business

  @doc "Whether someone wants `site` live right now."
  @spec wanted?(Site.t() | String.t()) :: boolean()
  def wanted?(%Site{live_wanted_until: until}), do: future?(until)

  def wanted?(site_uuid) when is_binary(site_uuid) do
    repo().one(from(s in Site, where: s.uuid == ^site_uuid, select: s.live_wanted_until))
    |> future?()
  end

  @doc """
  What a site page shows: `:live` (values arriving), `:connecting` (asked, waiting),
  `:unreachable` (wakes don't work and the site isn't always connected), `:unavailable`
  (no active link, or a site too old for live view).
  """
  @spec live_state(Site.t()) :: atom()
  def live_state(%Site{uuid: uuid}), do: link_state(active_link(uuid))

  @doc "Live state from a link already loaded with its site."
  @spec link_state(SiteLink.t() | nil) :: atom()
  def link_state(%SiteLink{status: "active"} = link) do
    cond do
      not live_capable?(link) -> :unavailable
      connected?(link) -> :live
      unwakeable?(link) -> :unreachable
      true -> :connecting
    end
  end

  def link_state(_), do: :unavailable

  @doc "Whether a socket of `link` was heard from in the last #{@quiet_seconds} s."
  @spec connected?(SiteLink.t()) :: boolean()
  def connected?(%SiteLink{live_seen_at: %DateTime{} = seen}),
    do: DateTime.diff(now(), seen) <= @quiet_seconds

  def connected?(_link), do: false

  @doc "Whether the console has stopped waking `link` (wakes never produced a socket)."
  @spec gave_up?(SiteLink.t()) :: boolean()
  def gave_up?(%SiteLink{wake_failures: failures})
      when is_integer(failures) and failures >= @max_wake_failures,
      do: true

  def gave_up?(_link), do: false

  @doc """
  Whether the console can't start `link`'s socket itself: wakes stopped working, or the
  site's address can't be woken at all (not https: a dev site on localhost).
  """
  @spec unwakeable?(SiteLink.t()) :: boolean()
  def unwakeable?(%SiteLink{} = link), do: gave_up?(link) or match?({:error, _}, wake_url(link))

  @doc """
  Adds live view to a check-in reply: `go_live` while someone wants the site and no socket
  is connected, and the directive suggesting "Always stay connected" once wakes stopped
  working. A site too old for live view gets neither.
  """
  @spec add_to_reply(map(), SiteLink.t()) :: map()
  def add_to_reply(reply, %SiteLink{} = link) do
    if live_capable?(link) do
      directives =
        reply
        |> Map.get("directives", %{})
        |> Map.put("suggest_always_connected", unwakeable?(link))

      reply
      |> Map.put("directives", directives)
      |> maybe_go_live(wanted?(link.site_uuid) and not connected?(link))
    else
      reply
    end
  rescue
    _ -> reply
  end

  defp maybe_go_live(reply, true), do: Map.put(reply, "go_live", @lease_seconds)
  defp maybe_go_live(reply, false), do: reply

  # A wake, if the rules allow one now. The decision and its bookkeeping are one locked
  # step, so two pages opening at once send one wake.
  defp maybe_wake(%SiteLink{} = link) do
    with true <- live_capable?(link),
         {:ok, url} <- wake_url(link),
         {:ok, link} <- claim_wake(link.uuid) do
      Task.Supervisor.start_child(PhoenixKit.TaskSupervisor, fn -> send_wake(link, url) end)
    end
  end

  defp claim_wake(link_uuid) do
    repo().transaction(fn ->
      link = repo().one(from(l in SiteLink, where: l.uuid == ^link_uuid, lock: "FOR UPDATE"))

      case wake_refusal(link, now()) do
        nil -> record_wake(link)
        reason -> repo().rollback(reason)
      end
    end)
  end

  defp record_wake(link) do
    failures = if last_wake_failed?(link), do: link.wake_failures + 1, else: link.wake_failures

    link
    |> Ecto.Changeset.change(wake_sent_at: now(), wake_failures: failures)
    |> repo().update!()
  end

  defp wake_refusal(nil, _now), do: :inactive
  defp wake_refusal(%SiteLink{status: status}, _now) when status != "active", do: :inactive
  defp wake_refusal(%SiteLink{wake_sent_at: nil}, _now), do: nil

  defp wake_refusal(%SiteLink{wake_sent_at: sent} = link, now) do
    cond do
      DateTime.diff(now, sent) < @wake_every -> :too_soon
      gave_up?(link) and DateTime.diff(now, sent) < @retry_after -> :gave_up
      true -> nil
    end
  end

  # The previous wake was never credited with a socket (`connected/2`). A socket that
  # came some other way since (a check-in answered `go_live`) doesn't make it a success:
  # at the usual 60 s check-ins one always comes, and the count would never reach the limit.
  defp last_wake_failed?(%SiteLink{wake_sent_at: nil}), do: false
  defp last_wake_failed?(%SiteLink{wake_ok_at: nil}), do: true

  defp last_wake_failed?(%SiteLink{wake_sent_at: sent, wake_ok_at: ok}),
    do: DateTime.compare(ok, sent) == :lt

  defp send_wake(link, url) do
    with true <- PhoenixKitConsole.enabled?(),
         {:ok, private} <- Identity.private_key(),
         {:ok, public} <- Crypto.decode_public_key(Identity.public_key()),
         {:ok, target} <- Egress.check(url) do
      body = JSON.encode!(%{"ttl" => @lease_seconds})

      headers =
        Envelope.sign_headers(
          type: "wake",
          method: "POST",
          url: url,
          link_id: link.uuid,
          public_key: public,
          private_key: private,
          body: body
        )

      transport().(target, headers, body)
    end

    :ok
  rescue
    _ -> :ok
  catch
    :exit, _ -> :ok
  end

  # Tests replace the transport (`config :phoenix_kit_console, :wake_transport, fun/3`).
  defp transport, do: Application.get_env(:phoenix_kit_console, :wake_transport, &post/3)

  @doc false
  # One Mint connection to the checked address, the site's name for TLS and `Host`; waits
  # at most 5 s for the status line and reads nothing else, then closes. No pool, so a
  # site's name creates nothing that outlives the request, and its answer can't be large.
  def post(target, headers, body) do
    host_header =
      if target.port == 443, do: target.hostname, else: "#{target.hostname}:#{target.port}"

    with {:ok, conn} <-
           Mint.HTTP1.connect(:https, target.address, target.port,
             hostname: target.hostname,
             transport_opts: [timeout: 5_000]
           ),
         {:ok, conn, ref} <-
           Mint.HTTP1.request(conn, "POST", target.path, [{"host", host_header} | headers], body) do
      status = await_status(conn, ref, System.monotonic_time(:millisecond) + 5_000)
      Mint.HTTP1.close(conn)
      status
    end
  end

  defp await_status(conn, ref, deadline) do
    left = max(deadline - System.monotonic_time(:millisecond), 0)

    receive do
      message -> on_message(conn, ref, deadline, message)
    after
      left -> {:error, :timeout}
    end
  end

  defp on_message(conn, ref, deadline, message) do
    case Mint.HTTP1.stream(conn, message) do
      {:ok, conn, responses} ->
        case Enum.find(responses, &match?({:status, ^ref, _}, &1)) do
          {:status, ^ref, status} -> {:ok, status}
          nil -> await_status(conn, ref, deadline)
        end

      _ ->
        {:error, :closed}
    end
  end

  @doc false
  # The wake URL: the site's own origin (from its link) and the path it gave.
  def wake_url(%SiteLink{bound_url: bound, capabilities: caps}) do
    path = Map.get(caps || %{}, "wake_path")
    uri = URI.parse(bound || "")

    # A plain path only: no control characters, spaces, query or fragment (the site sends it).
    if is_binary(path) and byte_size(path) <= 200 and path =~ ~r{\A/[A-Za-z0-9/_\-.~%+]*\z} and
         not String.starts_with?(path, "//") and uri.scheme == "https" and is_binary(uri.host) do
      {:ok,
       URI.to_string(%{
         uri
         | scheme: "https",
           path: path,
           query: nil,
           fragment: nil,
           userinfo: nil
       })}
    else
      {:error, :no_wake_url}
    end
  end

  defp live_capable?(%SiteLink{capabilities: caps}), do: Map.get(caps || %{}, "live") == 1

  @doc """
  A socket of `link` connected with `fence`: records it (and that a wake worked, when one
  was sent in the #{@wake_credit_seconds} s before it and no check-in came in between: a
  socket that came later, or after a check-in answered `go_live`, came from the check-in
  and says nothing about wakes). `:ok`, or `:stale` when the link isn't active, or
  this fence is not newer than the last one seen while that socket is still heard from.

  A fence is the site's own counter, which goes back when its database is restored. So
  once the last socket has been quiet for #{@quiet_seconds} s (gone, as far as anyone can
  tell) a lower fence is taken too, and becomes the one to beat; otherwise a restored site
  would be refused, and it doesn't retry a refusal, until its counter passed the old one.
  """
  @spec connected(SiteLink.t(), integer()) :: :ok | :stale
  def connected(%SiteLink{uuid: uuid}, fence) do
    now = now()
    quiet = DateTime.add(now, -@quiet_seconds)

    {count, _} =
      repo().update_all(
        from(l in SiteLink,
          where: l.uuid == ^uuid and l.status == "active",
          where: l.live_fence < ^fence or is_nil(l.live_seen_at) or l.live_seen_at < ^quiet
        ),
        set: [live_fence: fence, live_connected_at: now, live_seen_at: now]
      )

    if count == 1 do
      repo().update_all(
        from(l in SiteLink,
          where: l.uuid == ^uuid and not is_nil(l.wake_sent_at) and l.wake_sent_at <= ^now,
          where: l.wake_sent_at >= ^DateTime.add(now, -@wake_credit_seconds),
          # Times are whole seconds: a check-in in the wake's own second counts as before it.
          where: is_nil(l.last_check_in_at) or l.last_check_in_at <= l.wake_sent_at
        ),
        set: [wake_ok_at: now, wake_failures: 0]
      )

      :ok
    else
      :stale
    end
  end

  @doc "The socket of `link` under `fence` is still there."
  @spec seen(String.t(), integer()) :: :ok
  def seen(link_uuid, fence) do
    repo().update_all(
      from(l in SiteLink, where: l.uuid == ^link_uuid and l.live_fence == ^fence),
      set: [live_seen_at: now()]
    )

    :ok
  end

  @doc "The socket of `link` under `fence` closed."
  @spec closed(String.t(), integer()) :: :ok
  def closed(link_uuid, fence) do
    repo().update_all(
      from(l in SiteLink, where: l.uuid == ^link_uuid and l.live_fence == ^fence),
      set: [live_seen_at: nil]
    )

    :ok
  rescue
    _ -> :ok
  end

  defp active_link(site_uuid) do
    repo().one(
      from(l in SiteLink,
        where: l.site_uuid == ^site_uuid and l.status == "active",
        order_by: [desc: l.activated_at],
        limit: 1
      )
    )
  end

  defp future?(%DateTime{} = at), do: DateTime.compare(at, now()) == :gt
  defp future?(_), do: false

  defp now, do: DateTime.utc_now() |> DateTime.truncate(:second)
  defp repo, do: PhoenixKit.RepoHelper.repo()
end
