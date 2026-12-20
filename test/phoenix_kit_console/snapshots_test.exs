defmodule PhoenixKitConsole.SnapshotsTest do
  @moduledoc "Phase 2 on the console: the manifest, snapshots, tombstones, attention, purge."
  use PhoenixKitConsole.DataCase, async: false

  import PhoenixKitConsole.ProtocolHelpers

  alias PhoenixKitConsole.{Items, Sites, Snapshots}
  alias PhoenixKitConsole.Schemas.{Site, SiteLink, Snapshot}

  @manifest [
    %{
      "key" => "core.failed_jobs",
      "kind" => "stat",
      "title" => "Failed jobs",
      "sensitivity" => "ops"
    },
    %{"key" => "core.users", "kind" => "stat", "title" => "Users", "sensitivity" => "business"},
    %{
      "key" => "x.emails",
      "kind" => "table",
      "title" => "Recent sign-ups",
      "sensitivity" => "business",
      "personal_data" => true,
      "evil" => "<script>"
    }
  ]

  defp items(map), do: [extra: %{"items" => map}]

  defp with_manifest(map),
    do: [extra: %{"items" => map, "manifest" => @manifest, "manifest_hash" => "mh1"}]

  defp stat(v, attention \\ nil),
    do: %{
      "kind" => "stat",
      "v" => 1,
      "data" => %{"value" => v},
      "attention" => attention,
      "at" => 1_765_000_000
    }

  test "items and the manifest are stored and the manifest acknowledged" do
    s = linked_site()
    n2 = token()

    assert {200, %{"status" => "ok", "manifest_ack" => "mh1"}} =
             check_in(
               s.link_id,
               s.keys,
               s.token,
               n2,
               with_manifest(%{
                 "core.failed_jobs" => stat(3, "warning"),
                 "core.users" => stat(12)
               })
             )

    link = Repo.get!(SiteLink, s.link_id)
    assert link.manifest_hash == "mh1"
    refute Enum.any?(link.manifest, &Map.has_key?(&1, "evil"))

    assert [%Snapshot{item_key: "core.failed_jobs", attention: "warning", encoding: "json"}, _] =
             Snapshots.for_site(s.site_id)

    assert Repo.get!(Site, s.site_id).attention == "warning"

    # acknowledged again without resending the manifest
    assert {200, %{"manifest_ack" => "mh1"}} =
             check_in(
               s.link_id,
               s.keys,
               n2,
               token(),
               items(%{"core.failed_jobs" => stat(0, "ok")})
             )

    assert Repo.get!(Site, s.site_id).attention == "ok"
  end

  test "an oversized manifest cannot lose the privacy flag or advance the chain" do
    s = linked_site()
    manifest = for i <- 1..200, do: %{"key" => "x.#{i}", "kind" => "stat"}
    personal = %{"key" => "x.personal", "kind" => "stat", "personal_data" => true}
    oversized = manifest ++ [personal]
    next = token()

    extra = %{
      "manifest" => oversized,
      "manifest_hash" => PhoenixKit.ConsoleAgent.Items.manifest_hash(oversized),
      "items" => %{"x.personal" => stat(42)}
    }

    assert {422, %{"reason" => "manifest_too_large"}} =
             check_in(s.link_id, s.keys, s.token, next, extra: extra)

    assert [] = Snapshots.for_site(s.site_id)
    assert %SiteLink{manifest_hash: nil, manifest: []} = Repo.get!(SiteLink, s.link_id)

    # The same token pair still works once the site reduces its selection.
    smaller = %{extra | "manifest" => tl(oversized), "manifest_hash" => "smaller"}

    assert {200, %{"manifest_ack" => "smaller"}} =
             check_in(s.link_id, s.keys, s.token, next, extra: smaller)

    assert [%Snapshot{encoding: "enc:v1"}] = Snapshots.for_site(s.site_id)
  end

  test "a tombstone deletes the item" do
    s = linked_site()
    n2 = token()
    {200, _} = check_in(s.link_id, s.keys, s.token, n2, with_manifest(%{"core.users" => stat(5)}))

    {200, _} =
      check_in(s.link_id, s.keys, n2, token(), items(%{"core.users" => %{"tombstone" => true}}))

    assert Snapshots.for_site(s.site_id) == []
  end

  test "a personal-data item is stored encrypted and reads back" do
    s = linked_site()
    table = %{"kind" => "table", "data" => %{"columns" => ["Email"], "rows" => [["a@b.c"]]}}

    {200, _} =
      check_in(s.link_id, s.keys, s.token, token(), with_manifest(%{"x.emails" => table}))

    [snap] = Snapshots.for_site(s.site_id)
    assert snap.encoding == "enc:v1"
    refute snap.body =~ "a@b.c"
    assert {:ok, %{"data" => %{"rows" => [["a@b.c"]]}}} = Snapshots.decode(snap)
  end

  test "personal error messages stay inside the encrypted body" do
    s = linked_site()
    item = %{"kind" => "table", "error" => "Missing a@b.c"}

    assert {200, _} =
             check_in(s.link_id, s.keys, s.token, token(), with_manifest(%{"x.emails" => item}))

    assert [%Snapshot{encoding: "enc:v1", error: nil}] = Snapshots.for_site(s.site_id)

    %{site: site} = Sites.get_for_user(s.user, s.site_id)

    assert [%{error: "Missing a@b.c"}] =
             Items.for_site(site, Sites.current_link(site), business: true)
  end

  test "a forked or quarantined check-in stores nothing" do
    s = linked_site()
    {200, _} = check_in(s.link_id, s.keys, s.token, token())

    assert {200, %{"status" => "forked"}} =
             check_in(
               s.link_id,
               s.keys,
               s.token,
               token(),
               with_manifest(%{"core.users" => stat(9)})
             )

    assert Snapshots.for_site(s.site_id) == []
  end

  test "malformed items are dropped and an oversized one says so; the check-in succeeds" do
    s = linked_site()
    big = %{"kind" => "table", "data" => %{"rows" => [[String.duplicate("x", 70_000)]]}}
    long_key = String.duplicate("k", 200)

    assert {200, %{"status" => "ok"}} =
             check_in(
               s.link_id,
               s.keys,
               s.token,
               token(),
               items(%{"x.big" => big, long_key => stat(1), "x.notmap" => 5, "x.ok" => stat(1)})
             )

    assert [
             %Snapshot{item_key: "x.big", body: nil, error: "not stored: larger than 64 KB"},
             %Snapshot{item_key: "x.ok"}
           ] = Snapshots.for_site(s.site_id)
  end

  test "members see operational items only; unknown items count as business" do
    s = linked_site()

    {200, _} =
      check_in(
        s.link_id,
        s.keys,
        s.token,
        token(),
        with_manifest(%{
          "core.failed_jobs" => stat(1),
          "core.users" => stat(2),
          "x.unknown" => stat(3)
        })
      )

    %{site: site} = Sites.get_for_user(s.user, s.site_id)
    link = Sites.current_link(site)

    assert ["core.failed_jobs", "core.users", "x.unknown"] =
             site |> Items.for_site(link, business: true) |> Enum.map(& &1.key)

    assert ["core.failed_jobs"] = site |> Items.for_site(link) |> Enum.map(& &1.key)
  end

  test "an item no longer declared operational is hidden from members at once" do
    s = linked_site()
    n2 = token()

    {200, _} =
      check_in(
        s.link_id,
        s.keys,
        s.token,
        n2,
        with_manifest(%{"core.failed_jobs" => stat(1, "error")})
      )

    assert Repo.get!(Site, s.site_id).ops_attention == "error"

    # The site withdraws the item from its manifest and sends no tombstone: the kept value
    # stays until it expires, but only as business.
    rest = Enum.reject(@manifest, &(&1["key"] == "core.failed_jobs"))

    {200, _} =
      check_in(s.link_id, s.keys, n2, token(),
        extra: %{"manifest" => rest, "manifest_hash" => "mh2"}
      )

    %{site: site} = Sites.get_for_user(s.user, s.site_id)
    link = Sites.current_link(site)

    assert Items.for_site(site, link) == []

    assert [%{key: "core.failed_jobs", sensitivity: "business"}] =
             Items.for_site(site, link, business: true)

    assert [%Snapshot{sensitivity: "business"}] = Snapshots.for_site(s.site_id)
    assert %{attention: "error", ops_attention: nil} = Repo.get!(Site, s.site_id)

    # Even a value still stamped operational shows as business without its manifest entry.
    Repo.update_all(Snapshot, set: [sensitivity: "ops"])
    assert Items.for_site(site, link) == []
  end

  test "a site's lists load only its newest link" do
    s = linked_site()
    older = Repo.get!(SiteLink, s.link_id)
    at = DateTime.utc_now() |> DateTime.add(-3600) |> DateTime.truncate(:second)
    Repo.update_all(from(l in SiteLink, where: l.uuid == ^older.uuid), set: [inserted_at: at])

    # A second link of the same site (as a key rotation would add), newer than the first.
    newer =
      Repo.insert!(%SiteLink{
        site_uuid: older.site_uuid,
        public_key: older.public_key,
        key_id: "rotated",
        bound_url: older.bound_url,
        status: "active"
      })

    assert [%{site: %{links: [%SiteLink{uuid: uuid}]}}] = Sites.list_for_user(s.user)
    assert uuid == newer.uuid
    assert [%Site{links: [%SiteLink{uuid: ^uuid}]}] = Sites.list_sites(s.org.uuid)
    assert %{site: %{links: [%SiteLink{uuid: ^uuid}]}} = Sites.get_for_user(s.user, s.site_id)
  end

  test "unlinking deletes the snapshots; old ones are pruned" do
    s = linked_site()
    {200, _} = check_in(s.link_id, s.keys, s.token, token(), items(%{"core.users" => stat(5)}))

    old = DateTime.utc_now() |> DateTime.add(-40 * 86_400) |> DateTime.truncate(:second)
    Repo.update_all(Snapshot, set: [updated_at: old])
    assert Snapshots.prune() == 1

    {200, _} = check_in(s.link_id, s.keys, token(), token())
    t = linked_site()
    {200, _} = check_in(t.link_id, t.keys, t.token, token(), items(%{"core.users" => stat(5)}))
    :ok = Sites.unlink_site(t.site_id, :owner)
    assert Snapshots.for_site(t.site_id) == []
  end

  describe "hostile site input (panel review, 2026-12-07)" do
    test "a scalar site, NUL characters and long graphemes don't crash a check-in" do
      s = linked_site()
      kind = String.duplicate("a\u0301", 20)

      assert {200, %{"status" => "ok"}} =
               check_in(s.link_id, s.keys, s.token, token(),
                 extra: %{
                   "site" => 123,
                   "items" => %{
                     "x.nul" => %{
                       "kind" => kind,
                       "data" => %{"value" => 1},
                       "error" => "a\u0000b"
                     },
                     "x\u0000key" => stat(1)
                   }
                 }
               )

      assert [%Snapshot{item_key: "x.nul", error: "ab"} = snap] = Snapshots.for_site(s.site_id)
      assert String.length(snap.kind) <= 20
    end

    test "tombstones are applied beyond the per-check-in cap; a site keeps at most 200 items" do
      s = linked_site()
      many = Map.new(1..100, &{"x.k#{&1}", stat(&1)})
      n2 = token()
      {200, _} = check_in(s.link_id, s.keys, s.token, n2, items(many))
      more = Map.new(101..250, &{"x.k#{&1}", stat(&1)})
      n3 = token()
      {200, _} = check_in(s.link_id, s.keys, n2, n3, items(Map.new(Enum.take(more, 100))))

      {200, _} =
        check_in(s.link_id, s.keys, n3, n4 = token(), items(Map.new(Enum.drop(more, 100))))

      assert length(Snapshots.for_site(s.site_id)) == 200

      # Report answers share the cap. Updating an existing key still works.
      reports = for key <- ["x.report", "x.k1"], do: %{"key" => key, "kind" => "report"}

      {200, _} =
        check_in(s.link_id, s.keys, n4, n5 = token(),
          extra: %{"manifest" => reports, "manifest_hash" => "reports"}
        )

      link = Repo.get!(SiteLink, s.link_id)
      Snapshots.store_report(link, "x.report", %{"views" => 1})
      Snapshots.store_report(link, "x.k1", %{"views" => 2})
      refute Snapshots.report(s.site_id, "x.report")
      assert {%{"views" => 2}, _} = Snapshots.report(s.site_id, "x.k1")

      # 120 tombstones and 80 values in one check-in: every tombstone lands.
      tombs = Map.new(1..120, &{"x.k#{&1}", %{"tombstone" => true}})
      vals = Map.new(1..80, &{"y.v#{&1}", stat(&1)})
      {200, _} = check_in(s.link_id, s.keys, n5, token(), items(Map.merge(tombs, vals)))
      keys = s.site_id |> Snapshots.for_site() |> Enum.map(& &1.item_key)
      refute Enum.any?(keys, &(&1 in Map.keys(tombs)))
      assert Enum.count(keys, &String.starts_with?(&1, "y.")) == 80
      assert length(keys) <= 200
    end

    test "a personal-data item is not stored when the console can't encrypt" do
      s = linked_site()
      Application.put_env(:phoenix_kit, :integration_encryption_enabled, false)

      on_exit(fn -> Application.delete_env(:phoenix_kit, :integration_encryption_enabled) end)

      table = %{"kind" => "table", "data" => %{"rows" => [["a@b.c"]]}}

      {200, _} =
        check_in(s.link_id, s.keys, s.token, token(), with_manifest(%{"x.emails" => table}))

      case Snapshots.for_site(s.site_id) do
        [%Snapshot{encoding: "enc:v1"}] -> :ok
        [snap] -> assert is_nil(snap.body) and snap.error =~ "not stored"
      end
    end

    test "a member doesn't see the attention of business items" do
      s = linked_site()

      {200, _} =
        check_in(
          s.link_id,
          s.keys,
          s.token,
          token(),
          with_manifest(%{"core.users" => stat(5, "error"), "core.failed_jobs" => stat(0, "ok")})
        )

      site = Repo.get!(Site, s.site_id)
      assert Items.attention(site, business: true) == "error"
      assert Items.attention(site) == nil
    end
  end
end
