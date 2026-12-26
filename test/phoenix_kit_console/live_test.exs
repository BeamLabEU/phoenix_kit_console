defmodule PhoenixKitConsole.LiveTest do
  @moduledoc """
  Live view, the console's side: the viewer lease, the rules for wake-up calls (signed,
  at most one per 10 s, counted as working only when a socket follows, given up after 3
  that didn't), the egress guard, `go_live` and the suggestion in check-in replies, the
  socket endpoint's refusals and the socket handler.
  """
  use PhoenixKitConsole.DataCase, async: false

  import Phoenix.ConnTest
  import PhoenixKitConsole.ProtocolHelpers
  import Plug.Conn

  alias PhoenixKit.ConsoleAgent.{Crypto, Envelope}
  alias PhoenixKit.Users.RateLimiter.Backend
  alias PhoenixKitConsole.{Egress, Identity, Live, LiveSocket}
  alias PhoenixKitConsole.Schemas.{Site, SiteLink, Snapshot}

  @endpoint PhoenixKitConsole.Test.Endpoint

  @caps %{
    "capabilities" => %{"items" => 1, "live" => 1, "wake_path" => "/phoenix_kit/console/wake"}
  }

  setup do
    unless Process.whereis(PhoenixKit.TaskSupervisor),
      do: start_supervised!({Task.Supervisor, name: PhoenixKit.TaskSupervisor})

    test_pid = self()

    # Stands in for the Mint request: the wake as the site would receive it.
    transport = fn target, headers, body ->
      conn =
        Enum.reduce(
          headers,
          Plug.Test.conn("POST", "https://#{target.hostname}#{target.path}", body),
          fn {k, v}, conn -> Plug.Conn.put_req_header(conn, k, v) end
        )

      send(test_pid, {:wake, conn, body})
      {:ok, 202}
    end

    Application.put_env(:phoenix_kit_console, :wake_transport, transport)
    Application.put_env(:phoenix_kit_console, :egress_allow_hosts, ["shop.example"])

    on_exit(fn ->
      Application.delete_env(:phoenix_kit_console, :wake_transport)
      Application.delete_env(:phoenix_kit_console, :egress_allow_hosts)
    end)

    site = linked_site()
    next = token()
    {200, %{"status" => "ok"}} = check_in(site.link_id, site.keys, site.token, next, extra: @caps)

    %{site: site, token: next}
  end

  defp repo, do: PhoenixKit.RepoHelper.repo()
  defp link(ctx), do: repo().get!(SiteLink, ctx.site.link_id)
  defp site_row(ctx), do: repo().get!(Site, ctx.site.site_id)

  defp shift_wake(ctx, seconds) do
    at = DateTime.utc_now() |> DateTime.add(seconds) |> DateTime.truncate(:second)

    repo().update_all(from(l in SiteLink, where: l.uuid == ^ctx.site.link_id),
      set: [wake_sent_at: at]
    )
  end

  describe "want/2 and wake-up calls" do
    test "opening a site page wants it live and sends one signed wake", ctx do
      assert Live.want(site_row(ctx), ctx.site.user) == :connecting
      assert Live.wanted?(site_row(ctx))

      assert_receive {:wake, conn, body}
      assert conn.request_path == "/phoenix_kit/console/wake"
      assert JSON.decode!(body) == %{"ttl" => 120}

      {:ok, console_key} = Crypto.decode_public_key(Identity.public_key())

      assert {:ok, %{link: link_id}} =
               Envelope.verify(%{conn | host: "shop.example"}, body, console_key, "wake")

      assert link_id == ctx.site.link_id

      # A second page within 10 s sends none.
      Live.want(site_row(ctx), ctx.site.user)
      refute_receive {:wake, _, _}
    end

    test "a wake no socket followed counts; three such and the console stops", ctx do
      for _ <- 1..3 do
        shift_wake(ctx, -20)
        Live.want(site_row(ctx), ctx.site.user)
      end

      assert link(ctx).wake_failures == 3
      assert Live.gave_up?(link(ctx))
      assert Live.live_state(site_row(ctx)) == :unreachable

      flush()
      shift_wake(ctx, -20)
      Live.want(site_row(ctx), ctx.site.user)
      refute_receive {:wake, _, _}

      # An hour on, it tries again.
      shift_wake(ctx, -3_700)
      Live.want(site_row(ctx), ctx.site.user)
      assert_receive {:wake, _, _}
    end

    test "a socket a check-in brought doesn't make the wake before it a success", ctx do
      ago = fn s -> DateTime.utc_now() |> DateTime.add(-s) |> DateTime.truncate(:second) end
      Live.want(site_row(ctx), ctx.site.user)

      for fence <- 1..3 do
        # The wake went unanswered; a check-in after it was told `go_live`, and the site
        # connected, inside the time a socket would otherwise be put down to the wake.
        repo().update_all(from(l in SiteLink, where: l.uuid == ^ctx.site.link_id),
          set: [wake_sent_at: ago.(12), last_check_in_at: ago.(5)]
        )

        assert :ok = Live.connected(link(ctx), fence)
        assert link(ctx).wake_ok_at == nil

        # The viewer leaves and comes back: the next wake counts the last one as failed.
        Live.closed(ctx.site.link_id, fence)
        Live.want(site_row(ctx), ctx.site.user)
        assert link(ctx).wake_failures == fence
      end

      assert Live.gave_up?(link(ctx))
      assert Live.live_state(site_row(ctx)) == :unreachable
    end

    test "a socket arriving after a wake marks wakes as working", ctx do
      Live.want(site_row(ctx), ctx.site.user)
      assert :ok = Live.connected(link(ctx), 1)

      link = link(ctx)
      assert link.wake_ok_at
      assert link.wake_failures == 0
      assert Live.live_state(site_row(ctx)) == :live

      # While a socket is connected, no wake at all.
      flush()
      shift_wake(ctx, -60)
      Live.want(site_row(ctx), ctx.site.user)
      refute_receive {:wake, _, _}
    end

    test "an older fence than the one connected is stale", ctx do
      assert :ok = Live.connected(link(ctx), 5)
      assert :stale = Live.connected(link(ctx), 4)
      assert :ok = Live.connected(link(ctx), 6)
    end

    test "a lower fence is taken once the last socket has gone quiet (a restored site)",
         ctx do
      assert :ok = Live.connected(link(ctx), 40)
      # Still heard from: a lower fence is an older attempt.
      assert :stale = Live.connected(link(ctx), 3)

      quiet = DateTime.utc_now() |> DateTime.add(-60) |> DateTime.truncate(:second)

      repo().update_all(from(l in SiteLink, where: l.uuid == ^ctx.site.link_id),
        set: [live_seen_at: quiet]
      )

      assert :ok = Live.connected(link(ctx), 3)
      assert link(ctx).live_fence == 3
      # And it is the one to beat from now on.
      assert :stale = Live.connected(link(ctx), 2)
      assert :ok = Live.connected(link(ctx), 4)
    end

    test "a connection cannot claim a link revoked during the upgrade", ctx do
      link = link(ctx)
      :ok = PhoenixKitConsole.Sites.unlink_site(link.site_uuid, :owner)
      assert :stale = Live.connected(link, 1)
      refute Live.connected?(link(ctx))
    end

    test "only a member extends the lease or wakes the site", ctx do
      assert Live.want(site_row(ctx), user_fixture()) == :unavailable
      assert Live.want(site_row(ctx), nil) == :unavailable
      refute Live.wanted?(site_row(ctx))
      refute_receive {:wake, _, _}
    end

    test "a report question needs the right to see that report", ctx do
      viewer = user_fixture()

      {:ok, _} =
        PhoenixKitConsole.Orgs.add_member(ctx.site.org, viewer.email, "viewer", ctx.site.user)

      repo().update_all(from(l in SiteLink, where: l.uuid == ^ctx.site.link_id),
        set: [
          manifest: [
            %{"key" => "x.ops", "kind" => "report", "sensitivity" => "ops"},
            %{"key" => "x.business", "kind" => "report"},
            %{"key" => "x.stat", "kind" => "stat", "sensitivity" => "ops"}
          ]
        ]
      )

      site = site_row(ctx)

      # Every level sees business data today; someone outside the team sees nothing.
      assert {:ok, _} = Live.query(site, ctx.site.user, "x.business", %{})
      assert {:ok, _} = Live.query(site, viewer, "x.ops", %{})
      assert {:ok, _} = Live.query(site, viewer, "x.business", %{})
      assert {:error, :forbidden} = Live.query(site, user_fixture(), "x.ops", %{})
      assert {:error, :forbidden} = Live.query(site, user_fixture(), "x.business", %{})
      assert {:error, :forbidden} = Live.query(site, nil, "x.ops", %{})
      # Not a report the site declares: nothing to ask.
      assert {:error, :unavailable} = Live.query(site, ctx.site.user, "x.stat", %{})
      assert {:error, :unavailable} = Live.query(site, ctx.site.user, "x.gone", %{})
    end

    test "a site too old for live view: no wake, state unavailable", ctx do
      repo().update_all(from(l in SiteLink, where: l.uuid == ^ctx.site.link_id),
        set: [capabilities: %{"items" => 1}]
      )

      assert Live.want(site_row(ctx), ctx.site.user) == :unavailable
      refute_receive {:wake, _, _}
    end
  end

  defp flush do
    receive do
      {:wake, _, _} -> flush()
    after
      50 -> :ok
    end
  end

  describe "wake_url/1" do
    test "the site's origin and the path it gave, nothing else" do
      ok = %SiteLink{
        bound_url: "https://a.example:8443/x",
        capabilities: %{"wake_path" => "/pk/console/wake"}
      }

      assert {:ok, "https://a.example:8443/pk/console/wake"} = Live.wake_url(ok)

      for {url, path} <- [
            {"http://a.example", "/w"},
            {"https://a.example", "//evil.example/w"},
            {"https://a.example", "relative"},
            {"https://a.example", String.duplicate("/a", 200)},
            {"https://a.example", nil}
          ] do
        link = %SiteLink{bound_url: url, capabilities: %{"wake_path" => path}}
        assert {:error, :no_wake_url} = Live.wake_url(link)
      end
    end
  end

  defp declare(ctx, keys) do
    manifest = for key <- keys, do: %{"key" => key, "kind" => "stat"}

    repo().update_all(from(l in SiteLink, where: l.uuid == ^ctx.site.link_id),
      set: [manifest: manifest]
    )
  end

  describe "Egress.check/1" do
    test "refuses internal addresses and plain http; pins a public one" do
      Application.delete_env(:phoenix_kit_console, :egress_allow_hosts)

      for url <- [
            "https://127.0.0.1/w",
            "https://10.0.0.5/w",
            "https://169.254.169.254/latest",
            "https://[::1]/w",
            "https://localhost/w",
            "http://93.184.215.14/w"
          ] do
        assert {:error, _} = Egress.check(url), url
      end

      assert {:ok,
              %{address: {93, 184, 215, 14}, hostname: "93.184.215.14", port: 443, path: "/w"}} =
               Egress.check("https://93.184.215.14/w")
    end

    test "an operator's allowed host passes as it is" do
      Application.put_env(:phoenix_kit_console, :egress_allow_hosts, ["intranet.example"])

      assert {:ok, %{address: "intranet.example", hostname: "intranet.example"}} =
               Egress.check("https://intranet.example/w")
    end
  end

  describe "check-in replies" do
    test "go_live while someone looks and no socket is connected", ctx do
      Live.want(site_row(ctx), ctx.site.user)
      next = token()

      {200, reply} = check_in(ctx.site.link_id, ctx.site.keys, ctx.token, next, extra: @caps)
      assert reply["go_live"] == 120
      assert reply["directives"]["suggest_always_connected"] == false

      Live.connected(link(ctx), 1)
      {200, reply} = check_in(ctx.site.link_id, ctx.site.keys, next, token(), extra: @caps)
      refute Map.has_key?(reply, "go_live")
    end

    test "a site the console can't wake at all (plain http) is told at once", ctx do
      repo().update_all(from(l in SiteLink, where: l.uuid == ^ctx.site.link_id),
        set: [bound_url: "http://localhost:4001"]
      )

      assert Live.live_state(site_row(ctx)) == :unreachable
      Live.want(site_row(ctx), ctx.site.user)
      refute_receive {:wake, _, _}

      {200, reply} = check_in(ctx.site.link_id, ctx.site.keys, ctx.token, token(), extra: @caps)
      assert reply["directives"]["suggest_always_connected"] == true
      assert reply["go_live"] == 120
    end

    test "after wakes stopped working, the site admin is told", ctx do
      repo().update_all(from(l in SiteLink, where: l.uuid == ^ctx.site.link_id),
        set: [wake_failures: 3]
      )

      {200, reply} = check_in(ctx.site.link_id, ctx.site.keys, ctx.token, token(), extra: @caps)
      assert reply["directives"]["suggest_always_connected"] == true
    end
  end

  describe "the socket endpoint" do
    defp upgrade_conn(ctx, opts) do
      fence = Keyword.get(opts, :fence, "1")
      path = "/console/api/v1/live"

      headers =
        Envelope.sign_headers(
          type: Keyword.get(opts, :type, "live"),
          method: "GET",
          url: "http://www.example.com" <> path,
          link_id: Keyword.get(opts, :link_id, ctx.site.link_id),
          public_key: ctx.site.keys.public,
          private_key: Keyword.get(opts, :private, ctx.site.keys.private),
          body: "fence=#{Keyword.get(opts, :signed_fence, fence)}"
        )

      Enum.reduce(headers, build_conn(), fn {k, v}, conn -> put_req_header(conn, k, v) end)
      |> get(path <> "?fence=#{fence}")
    end

    test "disable pauses upgrades, open streams, leases and wakes", ctx do
      declare(ctx, ["core.users"])
      id = ctx.site.link_id
      {:ok, socket} = LiveSocket.init(%{link_uuid: id, fence: 1})
      PhoenixKitConsole.disable_system()

      assert upgrade_conn(ctx, fence: "2").status == 503
      assert {:stop, :normal, {1013, _}, _} = LiveSocket.init(%{link_uuid: id, fence: 2})
      assert {:stop, :normal, {1013, _}, _} = LiveSocket.handle_info(:tick, socket)

      frame =
        JSON.encode!(%{"type" => "values", "values" => %{"core.users" => %{"kind" => "stat"}}})

      assert {:stop, :normal, {1013, _}, _} =
               LiveSocket.handle_in({frame, [opcode: :text]}, %{socket | streaming?: true})

      refute Repo.exists?(Snapshot)
      assert :unavailable = Live.want(site_row(ctx), ctx.site.user)
      refute Live.wanted?(site_row(ctx))
      refute_receive {:wake, _, _}
    end

    test "refuses before any upgrade", ctx do
      other = key_pair()

      assert upgrade_conn(ctx, private: other.private).status == 401
      assert upgrade_conn(ctx, type: "check_in").status == 401
      assert upgrade_conn(ctx, signed_fence: "2").status == 401
      assert upgrade_conn(ctx, fence: "0").status == 400
      assert upgrade_conn(ctx, fence: "x").status == 400
      assert upgrade_conn(ctx, link_id: Ecto.UUID.generate()).status == 404
      assert get(build_conn(), "/console/api/v1/live?fence=1").status == 401
    end

    test "an address whose protocol requests keep failing is refused before the envelope", ctx do
      steady_minute()
      Application.put_env(:phoenix_kit_console, :failed_requests_per_minute, 2)
      Backend.set("console_api_fail:127.0.0.1", 60_000, 0)

      on_exit(fn ->
        Application.put_env(:phoenix_kit_console, :failed_requests_per_minute, 100_000)
        Backend.set("console_api_fail:127.0.0.1", 60_000, 0)
      end)

      other = key_pair()
      assert upgrade_conn(ctx, private: other.private).status == 401
      assert upgrade_conn(ctx, private: other.private).status == 401

      # A correctly signed upgrade from that address waits now too.
      conn = upgrade_conn(ctx, [])
      assert conn.status == 429
      assert JSON.decode!(conn.resp_body)["reason"] == "too_many"
    end
  end

  describe "the socket handler" do
    defp open(ctx, fence) do
      {:ok, state} = LiveSocket.init(%{link_uuid: ctx.site.link_id, fence: fence})
      state
    end

    test "a socket announces its arrival even before the first values frame", ctx do
      PhoenixKitConsole.Events.subscribe_org(ctx.site.org.uuid)
      open(ctx, 1)
      assert_receive {:phoenix_kit_console, :site_live, %{site_uuid: uuid}}
      assert uuid == ctx.site.site_id
    end

    test "a superseded socket drops pending answers and live values", ctx do
      declare(ctx, ["core.users"])
      old = %{open(ctx, 1) | streaming?: true}
      {:push, _, old} = LiveSocket.handle_info({:query, "id", self(), "report", %{}}, old)
      open(ctx, 2)

      assert {:stop, :normal, {4001, _}, _} = LiveSocket.handle_info({:want, 120}, old)

      assert {:stop, :normal, {4001, _}, _} =
               LiveSocket.handle_info({:query, "new", self(), "report", %{}}, old)

      answer = JSON.encode!(%{"type" => "answer", "id" => "id", "data" => %{}})
      assert {:stop, :normal, {4001, _}, _} = LiveSocket.handle_in({answer, [opcode: :text]}, old)
      refute_receive {:phoenix_kit_console_answer, _, _}

      values =
        JSON.encode!(%{"type" => "values", "values" => %{"core.users" => %{"kind" => "stat"}}})

      assert {:stop, :normal, {4001, _}, _} = LiveSocket.handle_in({values, [opcode: :text]}, old)
      assert PhoenixKitConsole.Snapshots.for_site(ctx.site.site_id) == []
    end

    test "tells the site to stream while someone looks, idle after", ctx do
      state = open(ctx, 1)
      assert {:ok, ^state} = LiveSocket.handle_info(:tick, state)

      Live.want(site_row(ctx), ctx.site.user)
      assert {:push, {:text, json}, state} = LiveSocket.handle_info(:tick, state)
      assert %{"type" => "stream", "ttl" => 120} = JSON.decode!(json)

      repo().update_all(from(s in Site, where: s.uuid == ^ctx.site.site_id),
        set: [live_wanted_until: nil]
      )

      assert {:push, {:text, ~s({"type":"idle"})}, _} = LiveSocket.handle_info(:tick, state)
    end

    test "stores values (at most once a second) and ignores tombstones", ctx do
      declare(ctx, ["core.failed_jobs", "core.users", "core.x"])
      state = %{open(ctx, 1) | streaming?: true}

      values = %{
        "core.failed_jobs" => %{"kind" => "stat", "v" => 1, "data" => %{"value" => 7}},
        "core.users" => %{"tombstone" => true}
      }

      frame = JSON.encode!(%{"type" => "values", "values" => values})
      assert {:ok, state} = LiveSocket.handle_in({frame, [opcode: :text]}, state)

      [snapshot] = repo().all(from(s in Snapshot, where: s.site_uuid == ^ctx.site.site_id))
      assert snapshot.item_key == "core.failed_jobs"

      again = JSON.encode!(%{"type" => "values", "values" => %{"core.x" => %{"kind" => "stat"}}})
      assert {:ok, _} = LiveSocket.handle_in({again, [opcode: :text]}, state)

      assert repo().aggregate(
               from(s in Snapshot, where: s.site_uuid == ^ctx.site.site_id),
               :count
             ) == 1
    end

    test "values are dropped while idle, and keys the site never declared", ctx do
      declare(ctx, ["core.failed_jobs"])
      stat = %{"kind" => "stat", "v" => 1, "data" => %{"value" => 7}}
      frame = JSON.encode!(%{"type" => "values", "values" => %{"core.failed_jobs" => stat}})

      assert {:ok, _} = LiveSocket.handle_in({frame, [opcode: :text]}, open(ctx, 1))
      assert repo().all(from(s in Snapshot, where: s.site_uuid == ^ctx.site.site_id)) == []

      other = JSON.encode!(%{"type" => "values", "values" => %{"core.secret" => stat}})
      state = %{open(ctx, 2) | streaming?: true}
      assert {:ok, _} = LiveSocket.handle_in({other, [opcode: :text]}, state)
      assert repo().all(from(s in Snapshot, where: s.site_uuid == ^ctx.site.site_id)) == []
    end

    test "an equal fence is refused: one socket per link", ctx do
      _first = open(ctx, 1)
      assert :stale = Live.connected(link(ctx), 1)

      assert {:stop, :normal, {4001, _}, _} =
               LiveSocket.init(%{link_uuid: ctx.site.link_id, fence: 1})
    end

    test "a link that isn't active is refused as such, not as superseded", ctx do
      :ok = PhoenixKitConsole.Sites.unlink_site(ctx.site.site_id, :owner)

      assert {:stop, :normal, {4003, "link not active"}, _} =
               LiveSocket.init(%{link_uuid: ctx.site.link_id, fence: 1})
    end

    test "one socket per link: a newer one closes the older", ctx do
      old = open(ctx, 1)
      _new = open(ctx, 2)

      assert {:stop, :normal, {4001, _}, _} =
               LiveSocket.handle_info({:live_taken, 2, self_pid()}, old)

      assert {:stop, :normal, {4001, _}, _} =
               LiveSocket.init(%{link_uuid: ctx.site.link_id, fence: 1})
    end

    test "a link that stops being active closes its socket", ctx do
      state = open(ctx, 1)

      repo().update_all(from(l in SiteLink, where: l.uuid == ^ctx.site.link_id),
        set: [status: "revoked"]
      )

      assert {:stop, :normal, {4003, _}, _} = LiveSocket.handle_info(:tick, state)
    end
  end

  defp self_pid, do: spawn(fn -> :ok end)
end
