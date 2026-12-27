defmodule PhoenixKitConsole.CheckInsTest do
  use PhoenixKitConsole.DataCase, async: false

  import PhoenixKitConsole.ProtocolHelpers

  alias PhoenixKitConsole.{Crypto, Envelope}
  alias PhoenixKitConsole.Schemas.{Site, SiteLink}
  alias PhoenixKitConsole.Sites
  alias PhoenixKitConsole.Test.Endpoint

  defp link(id), do: Repo.get!(SiteLink, id)
  defp site(id), do: Repo.get!(Site, id)

  defp age_last_check_in(link_id, seconds) do
    at = DateTime.add(DateTime.utc_now(), -seconds) |> DateTime.truncate(:second)
    Repo.update_all(from(l in SiteLink, where: l.uuid == ^link_id), set: [last_check_in_at: at])
  end

  test "disabling the console pauses protocol requests without consuming codes or tokens" do
    s = linked_site()
    keys = key_pair()
    {code, request, _} = approved_code(s.user, keys)
    next = token()
    extra = %{"items" => %{"core.users" => %{"kind" => "stat"}}}
    PhoenixKitConsole.disable_system()
    refute PhoenixKitConsole.enabled?()

    assert {503, %{"status" => "error", "reason" => "console_disabled"}} =
             check_in(s.link_id, s.keys, s.token, next, extra: extra)

    assert {503, _} = exchange(code, keys, request)

    assert {503, _} =
             signed_post("/console/api/v1/unlink", "unlink", %{}, s.keys, link_id: s.link_id)

    assert [] = PhoenixKitConsole.Snapshots.for_site(s.site_id)
    assert link(s.link_id).head_hash == Crypto.hash(s.token)

    PhoenixKitConsole.enable_system()
    assert {200, %{"ack" => true}} = check_in(s.link_id, s.keys, s.token, next, extra: extra)
    assert {200, _} = exchange(code, keys, request)
  end

  test "the first check-in activates the link and the site, and stores only hashes" do
    s = linked_site()
    l = link(s.link_id)

    assert l.status == "active"
    assert l.activated_at
    assert l.head_hash == Crypto.hash(s.token)
    refute inspect(l) =~ s.token
    assert site(s.site_id).status == "active"
    assert site(s.site_id).phoenix_kit_version == "3.13.0"
    assert Sites.state(Repo.preload(site(s.site_id), :links)) == :online
  end

  test "a site renamed in its own admin shows the new name here; a blank one keeps the old" do
    s = linked_site()
    assert site(s.site_id).name == "Shop"

    rename = fn presented, site_block ->
      next = token()

      assert {200, %{"status" => "ok"}} =
               check_in(s.link_id, s.keys, presented, next, extra: %{"site" => site_block})

      next
    end

    head = rename.(s.token, %{"name" => "  Shop & Co\u0000 ", "phoenix_kit_version" => "3.13.0"})
    assert %{name: "Shop & Co", phoenix_kit_version: "3.13.0"} = site(s.site_id)

    # No name (an older site), a blank one or one that isn't text: the name stays.
    head =
      Enum.reduce([%{}, %{"name" => "   "}, %{"name" => 7}], head, fn site_block, presented ->
        next = rename.(presented, site_block)
        assert site(s.site_id).name == "Shop & Co"
        next
      end)

    # Longer than the column: cut to fit, counted in code points as PostgreSQL counts.
    rename.(head, %{"name" => String.duplicate("e\u0301", 150)})
    assert site(s.site_id).name |> String.codepoints() |> length() == 200
  end

  test "a lost activation reply: the same {\"\", next} again is acknowledged" do
    s = linked_site()
    assert {200, %{"status" => "ok", "ack" => true}} = check_in(s.link_id, s.keys, "", s.token)
    assert link(s.link_id).status == "active"
  end

  test "normal rotation: presenting the head moves it on" do
    s = linked_site()
    n2 = token()

    assert {200, %{"status" => "ok", "ack" => true, "next_delay" => 60}} =
             check_in(s.link_id, s.keys, s.token, n2)

    n3 = token()
    assert {200, %{"status" => "ok"}} = check_in(s.link_id, s.keys, n2, n3)
    assert link(s.link_id).head_hash == Crypto.hash(n3)
  end

  test "a lost reply: the same pair resent is acknowledged without rotating" do
    s = linked_site()
    n2 = token()
    assert {200, %{"status" => "ok"}} = check_in(s.link_id, s.keys, s.token, n2)
    assert {200, %{"status" => "ok"}} = check_in(s.link_id, s.keys, s.token, n2)
    assert link(s.link_id).head_hash == Crypto.hash(n2)

    # and the chain goes on from there
    assert {200, %{"status" => "ok"}} = check_in(s.link_id, s.keys, n2, token())
  end

  test "two installations moving on from the same token: forked" do
    s = linked_site()
    assert {200, %{"status" => "ok"}} = check_in(s.link_id, s.keys, s.token, token())

    # a copy made before that check-in proposes its own successor of the same token
    assert {200, %{"status" => "forked", "next_delay" => 300}} =
             check_in(s.link_id, s.keys, s.token, token())

    assert link(s.link_id).status == "forked"
    assert site(s.site_id).status == "forked"

    # everyone is told, the original too
    assert {200, %{"status" => "forked"}} = check_in(s.link_id, s.keys, token(), token())
  end

  test "an old token while the head checks in regularly: forked" do
    s = linked_site()
    n2 = token()
    {200, _} = check_in(s.link_id, s.keys, s.token, n2)
    {200, _} = check_in(s.link_id, s.keys, n2, token())

    assert {200, %{"status" => "forked"}} = check_in(s.link_id, s.keys, s.token, token())
  end

  test "an old token while the head is quiet: quarantined; the owner accepts it" do
    s = linked_site()
    n2 = token()
    {200, _} = check_in(s.link_id, s.keys, s.token, n2)
    {200, _} = check_in(s.link_id, s.keys, n2, token())
    age_last_check_in(s.link_id, 3600)

    # a restore from a backup taken after the first check-in
    restored_next = token()

    assert {200, %{"status" => "quarantined"}} =
             check_in(s.link_id, s.keys, s.token, restored_next)

    assert link(s.link_id).status == "quarantined"

    # not accepted yet: the resend stays quarantined
    assert {200, %{"status" => "quarantined"}} =
             check_in(s.link_id, s.keys, s.token, restored_next)

    site =
      Repo.preload(site(s.site_id), links: from(l in SiteLink, order_by: [desc: l.inserted_at]))

    assert Sites.state(site) == :quarantined
    assert :ok = Sites.accept_installation(site, s.user)

    # the restored site resends its pair (it never got an ack) and is the head again
    assert {200, %{"status" => "ok"}} = check_in(s.link_id, s.keys, s.token, restored_next)
    assert link(s.link_id).status == "active"
    assert {200, %{"status" => "ok"}} = check_in(s.link_id, s.keys, restored_next, token())
  end

  test "an accepted installation is adopted only with the pair it presented" do
    s = linked_site()
    n2 = token()
    {200, _} = check_in(s.link_id, s.keys, s.token, n2)
    {200, _} = check_in(s.link_id, s.keys, n2, token())
    age_last_check_in(s.link_id, 3600)

    # A restore from a backup taken after the first check-in comes back and is accepted.
    restored_next = token()

    assert {200, %{"status" => "quarantined"}} =
             check_in(s.link_id, s.keys, s.token, restored_next)

    assert :ok = Sites.accept_installation(Repo.preload(site(s.site_id), :links), s.user)

    # A second copy holding the same presented token but a different next (its chain_next
    # was never committed, so it minted its own) must not take the head.
    assert {200, %{"status" => "quarantined"}} =
             check_in(s.link_id, s.keys, s.token, token())

    assert link(s.link_id).status == "quarantined"

    # The accepted installation resends its pair and is the head again.
    assert {200, %{"status" => "ok"}} = check_in(s.link_id, s.keys, s.token, restored_next)
    assert link(s.link_id).status == "active"
  end

  test "a restore from before the first acknowledged check-in can be accepted too" do
    s = linked_site()
    n2 = token()
    {200, _} = check_in(s.link_id, s.keys, s.token, n2)
    {200, _} = check_in(s.link_id, s.keys, n2, token())
    age_last_check_in(s.link_id, 3600)

    # The backup was taken while the activation pair was still unanswered: the restored
    # site has no token to present, only the next one it keeps resending.
    restored_next = token()
    assert {200, %{"status" => "quarantined"}} = check_in(s.link_id, s.keys, "", restored_next)
    assert {200, %{"status" => "quarantined"}} = check_in(s.link_id, s.keys, "", restored_next)

    # Another restore without a token is the one held now; the page's copy goes stale.
    other_next = token()
    stale = Repo.preload(site(s.site_id), :links)
    assert {200, %{"status" => "quarantined"}} = check_in(s.link_id, s.keys, "", other_next)
    assert {:error, :changed} = Sites.accept_installation(stale, s.user)

    site = Repo.preload(site(s.site_id), :links)
    assert :ok = Sites.accept_installation(site, s.user)
    assert link(s.link_id).accepted_presented_hash == SiteLink.no_token()

    # Only the accepted installation comes back; the other stays held.
    assert {200, %{"status" => "quarantined"}} = check_in(s.link_id, s.keys, "", restored_next)
    assert {200, %{"status" => "ok"}} = check_in(s.link_id, s.keys, "", other_next)
    assert link(s.link_id).status == "active"

    # Its reply lost: the same pair is acknowledged again. Then the chain moves on.
    assert {200, %{"status" => "ok"}} = check_in(s.link_id, s.keys, "", other_next)
    assert {200, %{"status" => "ok"}} = check_in(s.link_id, s.keys, other_next, token())
  end

  test "an accepted restore starts the live fence again" do
    s = linked_site()
    n2 = token()
    {200, _} = check_in(s.link_id, s.keys, s.token, n2)
    {200, _} = check_in(s.link_id, s.keys, n2, token())
    :ok = PhoenixKitConsole.Live.connected(link(s.link_id), 40)
    age_last_check_in(s.link_id, 3600)

    restored_next = token()
    {200, %{"status" => "quarantined"}} = check_in(s.link_id, s.keys, s.token, restored_next)
    :ok = Sites.accept_installation(Repo.preload(site(s.site_id), :links), s.user)
    {200, %{"status" => "ok"}} = check_in(s.link_id, s.keys, s.token, restored_next)

    # The restored site's counter is far below 40: its first socket is taken.
    assert %{live_fence: 0, live_seen_at: nil} = link(s.link_id)
    assert :ok = PhoenixKitConsole.Live.connected(link(s.link_id), 3)
  end

  test "a member who is not owner can't accept or revoke" do
    s = linked_site()
    member = user_fixture()
    {:ok, _} = PhoenixKitConsole.Orgs.add_member(s.org, member.email, "operator", s.user)
    site = Repo.preload(site(s.site_id), :links)

    assert {:error, :forbidden} = Sites.revoke(site, member)
    assert {:error, :forbidden} = Sites.accept_installation(site, member)
  end

  test "a replayed request (same nonce) is refused" do
    s = linked_site()
    n2 = token()
    assert {200, _} = check_in(s.link_id, s.keys, s.token, n2, nonce: "n-1")
    assert {409, %{"reason" => "replay"}} = check_in(s.link_id, s.keys, s.token, n2, nonce: "n-1")
  end

  test "a bad signature, a stale timestamp and an unknown link are refused" do
    s = linked_site()

    assert {401, %{"reason" => "bad_signature"}} =
             check_in(s.link_id, key_pair(), s.token, token())

    assert {401, _} =
             check_in(s.link_id, s.keys, s.token, token(), now: System.system_time(:second) - 600)

    assert {404, %{"reason" => "unknown_link"}} =
             check_in(Ecto.UUID.generate(), s.keys, s.token, token())

    assert link(s.link_id).status == "active"
  end

  test "a revoked link is told so, with a structured reply" do
    s = linked_site()
    site = Repo.preload(site(s.site_id), :links)
    assert :ok = Sites.revoke(site, s.user)

    link_id = s.link_id

    assert {200, %{"status" => "revoked", "link_id" => ^link_id}} =
             check_in(s.link_id, s.keys, s.token, token())

    assert site(s.site_id).status == "unlinked"
    assert site(s.site_id).unlinked_at
  end

  test "a site that forgets its link tells the console, which keeps a tombstone" do
    s = linked_site()

    assert {200, %{"status" => "ok"}} =
             signed_post("/console/api/v1/unlink", "unlink", %{"protocol_version" => 1}, s.keys,
               link_id: s.link_id
             )

    assert link(s.link_id).status == "revoked"
    assert site(s.site_id).status == "unlinked"
  end

  describe "an unlink notice with the site's chain tokens" do
    defp unlink(s, body),
      do: signed_post("/console/api/v1/unlink", "unlink", body, s.keys, link_id: s.link_id)

    defp notices(action) do
      Repo.aggregate(from(e in PhoenixKit.Activity.Entry, where: e.action == ^action), :count)
    end

    test "the current token unlinks; what the site shared is kept until an owner deletes it" do
      s = linked_site()
      PhoenixKitConsole.History.record(s.site_id, [{"x", 1}], DateTime.utc_now())

      assert {200, %{"status" => "ok"}} =
               unlink(s, %{"protocol_version" => 1, "presented" => s.token, "next" => nil})

      assert link(s.link_id).status == "revoked"
      assert site(s.site_id).status == "unlinked"
      assert Sites.shared_data?(s.site_id)
      assert notices("console.site_unlinked") == 1

      # Only an owner deletes it, and only by asking.
      other = user_fixture()
      assert {:error, :forbidden} = Sites.delete_shared(site(s.site_id), other)
      assert Sites.shared_data?(s.site_id)
      assert :ok = Sites.delete_shared(site(s.site_id), s.user)
      refute Sites.shared_data?(s.site_id)
    end

    test "a pair whose reply was lost unlinks too" do
      s = linked_site()
      n2 = token()
      # The console moved on to n2; the site never heard, so it still holds the old token
      # and n2 as its next one.
      {200, _} = check_in(s.link_id, s.keys, s.token, n2)

      assert {200, %{"status" => "ok"}} =
               unlink(s, %{"protocol_version" => 1, "presented" => s.token, "next" => n2})

      assert site(s.site_id).status == "unlinked"
    end

    test "tokens that don't continue the chain are refused: the site stays linked, owners told once a day" do
      s = linked_site()
      n2 = token()
      {200, _} = check_in(s.link_id, s.keys, s.token, n2)

      for body <- [
            %{"presented" => token(), "next" => nil},
            # The token the chain has moved past (a copy made before the last check-in).
            %{"presented" => s.token, "next" => nil},
            %{"presented" => s.token, "next" => token()},
            %{"presented" => "", "next" => nil}
          ] do
        ExUnit.CaptureLog.capture_log(fn ->
          assert {409, %{"reason" => "unlink_refused"}} =
                   unlink(s, Map.put(body, "protocol_version", 1))
        end)

        assert link(s.link_id).status == "active"
        assert site(s.site_id).status == "active"
      end

      assert notices("console.unlink_refused") == 1
      assert notices("console.site_unlinked") == 0

      # The current one still works.
      assert {200, %{"status" => "ok"}} = unlink(s, %{"presented" => n2, "next" => nil})
    end

    test "a notice without tokens is refused once the site advertised them, for good" do
      s = linked_site()
      n2 = token()
      n3 = token()
      caps = %{"capabilities" => %{"items" => 1, "unlink_token" => 1}}
      {200, _} = check_in(s.link_id, s.keys, s.token, n2, extra: caps)
      # A later check-in that no longer says so (a downgrade, or a copy pretending to be
      # older) doesn't forget it.
      {200, _} = check_in(s.link_id, s.keys, n2, n3)
      assert link(s.link_id).capabilities["unlink_token"] == 1

      ExUnit.CaptureLog.capture_log(fn ->
        assert {409, _} = unlink(s, %{"protocol_version" => 1})
      end)

      assert site(s.site_id).status == "active"
    end

    test "malformed tokens are an invalid body" do
      s = linked_site()

      for body <- [%{"presented" => 1}, %{"presented" => s.token, "next" => "short"}] do
        assert {422, %{"reason" => "invalid_body"}} = unlink(s, body)
      end

      assert link(s.link_id).status == "active"
    end
  end

  test "an unlink signed by another key is refused" do
    s = linked_site()

    assert {401, _} =
             signed_post("/console/api/v1/unlink", "unlink", %{}, key_pair(), link_id: s.link_id)

    assert link(s.link_id).status == "active"
  end

  test "a check-in before the link is pending-activated with a token is refused" do
    user = user_fixture()
    keys = key_pair()
    {code, request, _org} = approved_code(user, keys)
    {200, %{"link_id" => link_id}} = exchange(code, keys, request)

    assert {422, %{"reason" => "not_active"}} = check_in(link_id, keys, token(), token())
  end

  test "a request a host's parsers already read (JSON content type) is refused, not misread" do
    s = linked_site()

    raw =
      JSON.encode!(%{"presented" => s.token, "next" => token(), "protocol_version" => 1})

    headers =
      Envelope.sign_headers(
        type: "check_in",
        method: "POST",
        url: "http://www.example.com/console/api/v1/check-in",
        link_id: s.link_id,
        public_key: s.keys.public,
        private_key: s.keys.private,
        body: raw
      )
      |> List.keyreplace("content-type", 0, {"content-type", "application/json"})

    conn =
      Enum.reduce(headers, Phoenix.ConnTest.build_conn(), fn {k, v}, c ->
        Plug.Conn.put_req_header(c, k, v)
      end)
      |> Phoenix.ConnTest.dispatch(
        Endpoint,
        :post,
        "/console/api/v1/check-in",
        raw
      )

    assert conn.status in [400, 401]
    assert link(s.link_id).status == "active"
  end

  test "capabilities are kept flat and clean; a NUL in them doesn't break the check-in" do
    s = linked_site()

    caps = %{
      "items" => 1,
      "kinds" => ["stat", %{"x" => 1}],
      "note" => "a\u0000b",
      "deep" => %{"x" => 1},
      "commands" => false
    }

    n2 = token()

    assert {200, %{"status" => "ok"}} =
             check_in(s.link_id, s.keys, s.token, n2, extra: %{"capabilities" => caps})

    # A plain "no" is kept: it is not the same as saying nothing.
    assert link(s.link_id).capabilities == %{
             "items" => 1,
             "kinds" => ["stat"],
             "note" => "ab",
             "commands" => false
           }
  end

  test "the wake-up only goes to the https port" do
    assert {:error, :port} = PhoenixKitConsole.Egress.check("https://1.1.1.1:2222/console/wake")
  end

  test "used nonces past the clock window are cleaned up" do
    s = linked_site()
    old = NaiveDateTime.utc_now() |> NaiveDateTime.add(-600) |> NaiveDateTime.truncate(:second)
    Repo.update_all("phoenix_kit_console_nonces", set: [inserted_at: old])
    assert PhoenixKitConsole.Nonces.prune() >= 1
    assert {200, _} = check_in(s.link_id, s.keys, s.token, token())
  end

  test "a nonce is kept a margin past twice the window, for nodes whose clocks differ" do
    linked_site()
    # Past twice the 60 s window, but inside the margin: another node may stamp later.
    at = NaiveDateTime.utc_now() |> NaiveDateTime.add(-240) |> NaiveDateTime.truncate(:second)
    Repo.update_all("phoenix_kit_console_nonces", set: [inserted_at: at])
    assert PhoenixKitConsole.Nonces.prune() == 0
  end

  describe "open to any site (2026-12-22)" do
    alias PhoenixKit.Users.RateLimiter.Backend

    test "a link checks in at most check_ins_per_minute times; more is a 429 with a delay" do
      steady_minute()
      s = linked_site()
      # linked_site/0 has already checked in once.
      Application.put_env(:phoenix_kit_console, :check_ins_per_minute, 3)
      on_exit(fn -> Application.put_env(:phoenix_kit_console, :check_ins_per_minute, 10_000) end)

      n2 = token()
      n3 = token()
      assert {200, %{"ack" => true}} = check_in(s.link_id, s.keys, s.token, n2)
      assert {200, %{"ack" => true}} = check_in(s.link_id, s.keys, n2, n3)

      assert {429, %{"reason" => "rate_limited", "next_delay" => d}} =
               check_in(s.link_id, s.keys, n3, token())

      assert is_integer(d)
    end

    test "an unlink notice is bounded per link, not only per address" do
      steady_minute()
      s = linked_site()
      Application.put_env(:phoenix_kit_console, :unlinks_per_minute, 2)
      on_exit(fn -> Application.put_env(:phoenix_kit_console, :unlinks_per_minute, 10_000) end)

      body = %{"protocol_version" => 1, "presented" => s.token, "next" => nil}
      assert {200, %{"status" => "ok"}} = unlink(s, body)
      # Revoked now: answered ok again, but the allowance was spent all the same.
      assert {200, %{"status" => "ok"}} = unlink(s, body)
      assert {429, %{"reason" => "rate_limited"}} = unlink(s, body)
    end

    test "an address whose requests keep failing is stopped before the next is read" do
      steady_minute()
      s = linked_site()
      Application.put_env(:phoenix_kit_console, :failed_requests_per_minute, 3)
      Backend.set("console_api_fail:127.0.0.1", 60_000, 0)

      on_exit(fn ->
        Application.put_env(:phoenix_kit_console, :failed_requests_per_minute, 100_000)
        Backend.set("console_api_fail:127.0.0.1", 60_000, 0)
      end)

      other = key_pair()

      for _ <- 1..3,
          do: assert({401, _} = check_in(s.link_id, other, s.token, token()))

      # Even a valid check-in from that address waits now.
      assert {429, %{"reason" => "rate_limited"}} = check_in(s.link_id, s.keys, s.token, token())
    end

    test "an address is stopped after requests_per_minute requests, good ones included" do
      steady_minute()
      s = linked_site()
      Application.put_env(:phoenix_kit_console, :requests_per_minute, 2)
      Backend.set("console_api:127.0.0.1", 60_000, 0)

      on_exit(fn ->
        Application.put_env(:phoenix_kit_console, :requests_per_minute, 100_000)
        Backend.set("console_api:127.0.0.1", 60_000, 0)
      end)

      n2 = token()
      n3 = token()
      assert {200, %{"ack" => true}} = check_in(s.link_id, s.keys, s.token, n2)
      assert {200, %{"ack" => true}} = check_in(s.link_id, s.keys, n2, n3)
      assert {429, %{"reason" => "rate_limited"}} = check_in(s.link_id, s.keys, n3, token())
    end

    test "a requests_per_minute that isn't a positive integer is the default, never a block" do
      steady_minute()
      s = linked_site()
      Backend.set("console_api:127.0.0.1", 60_000, 0)

      on_exit(fn ->
        Application.put_env(:phoenix_kit_console, :requests_per_minute, 100_000)
        Backend.set("console_api:127.0.0.1", 60_000, 0)
      end)

      n2 = token()
      Application.put_env(:phoenix_kit_console, :requests_per_minute, 0)
      assert {200, %{"ack" => true}} = check_in(s.link_id, s.keys, s.token, n2)
      Application.put_env(:phoenix_kit_console, :requests_per_minute, "600")
      assert {200, %{"ack" => true}} = check_in(s.link_id, s.keys, n2, token())
    end

    test "a body over the limit is refused unread" do
      s = linked_site()
      body = String.duplicate("a", PhoenixKitConsole.Limits.body() + 1)

      assert {413, %{"reason" => "too_large"}} =
               signed_post("/console/api/v1/check-in", "check_in", body, s.keys,
                 link_id: s.link_id
               )

      # Nothing of it was read: the chain stands where it was.
      assert {200, %{"ack" => true}} = check_in(s.link_id, s.keys, s.token, token())
    end

    test "a code is exchanged at most ten times a minute" do
      steady_minute()
      keys = key_pair()
      {code, request, _org} = approved_code(user_fixture(), keys)

      for _ <- 1..10, do: assert({200, _} = exchange(code, keys, request))
      assert {429, %{"reason" => "rate_limited"}} = exchange(code, keys, request)
    end

    test "a revoked link's key unlinks nothing" do
      s = linked_site()
      Repo.update_all(from(l in SiteLink, where: l.uuid == ^s.link_id), set: [status: "revoked"])
      t = linked_site()

      Repo.update_all(from(l in SiteLink, where: l.uuid == ^t.link_id),
        set: [site_uuid: s.site_id]
      )

      Repo.update_all(from(x in Site, where: x.uuid == ^s.site_id), set: [status: "active"])

      assert {200, %{"status" => "ok"}} =
               signed_post("/console/api/v1/unlink", "unlink", %{}, s.keys, link_id: s.link_id)

      assert Repo.get!(SiteLink, t.link_id).status == "active"
      assert Repo.get!(Site, s.site_id).status == "active"
    end

    test "a forked or quarantined link's unlink notice unlinks nothing: it may be a copy's" do
      for status <- ["forked", "quarantined"] do
        s = linked_site()

        Repo.update_all(from(l in SiteLink, where: l.uuid == ^s.link_id), set: [status: status])
        Repo.update_all(from(x in Site, where: x.uuid == ^s.site_id), set: [status: status])

        ExUnit.CaptureLog.capture_log(fn ->
          assert {200, %{"status" => ^status}} =
                   signed_post("/console/api/v1/unlink", "unlink", %{}, s.keys,
                     link_id: s.link_id
                   )
        end)

        assert Repo.get!(SiteLink, s.link_id).status == status
        assert Repo.get!(Site, s.site_id).status == status
      end
    end

    test "a wake path with anything but plain path characters is not used" do
      link = fn path ->
        %SiteLink{bound_url: "https://shop.example", capabilities: %{"wake_path" => path}}
      end

      assert {:ok, "https://shop.example/console/wake"} =
               PhoenixKitConsole.Live.wake_url(link.("/console/wake"))

      for bad <- ["/wake\r\nX-Foo: 1", "/wake?x=1", "/wake#f", "/a b", "//evil.example/x"],
          do: assert({:error, :no_wake_url} = PhoenixKitConsole.Live.wake_url(link.(bad)))
    end

    test "an acknowledged reply carries the console's limits" do
      s = linked_site()

      assert {200, %{"limits" => %{"items" => 200, "manifest" => 200, "body" => _, "item" => _}}} =
               check_in(s.link_id, s.keys, s.token, token())
    end
  end
end
