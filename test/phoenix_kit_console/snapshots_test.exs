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

  # Items with a manifest declaring exactly their keys (a site always declares what it sends).
  defp items(map) do
    manifest =
      for {key, v} <- map,
          is_binary(key),
          is_map(v),
          v["tombstone"] != true,
          do: %{"key" => key, "kind" => v["kind"]}

    [
      extra: %{
        "items" => map,
        "manifest" => manifest,
        "manifest_hash" => PhoenixKit.ConsoleAgent.Items.manifest_hash(manifest)
      }
    ]
  end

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
               extra: %{
                 "items" => %{"core.failed_jobs" => stat(0, "ok")},
                 "manifest_hash" => "mh1"
               }
             )

    assert Repo.get!(Site, s.site_id).attention == "ok"
  end

  test "an oversized manifest is refused, but the heartbeat and the chain go on" do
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

    assert {200,
            %{
              "status" => "ok",
              "ack" => true,
              "deferred" => ["x.personal"],
              "refused" => %{"manifest" => "too_large", "limit" => 200}
            } = reply} = check_in(s.link_id, s.keys, s.token, next, extra: extra)

    # Never the site's own hash, so any core sends the manifest again.
    assert reply["manifest_ack"] == ""
    assert [] = Snapshots.for_site(s.site_id)

    assert %SiteLink{
             manifest_hash: nil,
             manifest: [],
             payload_note: "manifest_refused:too_large",
             last_check_in_at: %DateTime{}
           } = Repo.get!(SiteLink, s.link_id)

    # The chain moved on: the next check-in presents `next`, with a smaller selection.
    smaller = %{extra | "manifest" => tl(oversized), "manifest_hash" => "smaller"}

    assert {200, %{"manifest_ack" => "smaller"} = reply} =
             check_in(s.link_id, s.keys, next, token(), extra: smaller)

    refute Map.has_key?(reply, "deferred")
    assert [%Snapshot{encoding: "enc:v1"}] = Snapshots.for_site(s.site_id)
    assert %SiteLink{payload_note: nil} = Repo.get!(SiteLink, s.link_id)
  end

  test "a manifest with a key twice or a privacy flag that isn't a boolean is refused" do
    s = linked_site()
    n2 = token()

    twice = [%{"key" => "x.a", "kind" => "stat"}, %{"key" => "x.a", "kind" => "stat"}]

    assert {200, %{"refused" => %{"manifest" => "duplicate_keys"}, "deferred" => ["x.a"]}} =
             check_in(s.link_id, s.keys, s.token, n2,
               extra: %{
                 "manifest" => twice,
                 "manifest_hash" => "h1",
                 "items" => %{"x.a" => stat(1)}
               }
             )

    vague = [%{"key" => "x.a", "kind" => "stat", "personal_data" => "true"}]

    assert {200, %{"refused" => %{"manifest" => "invalid"}}} =
             check_in(s.link_id, s.keys, n2, token(),
               extra: %{
                 "manifest" => vague,
                 "manifest_hash" => "h2",
                 "items" => %{"x.a" => stat(1)}
               }
             )

    assert [] = Snapshots.for_site(s.site_id)
  end

  test "a manifest entry without a usable key refuses the manifest; nothing is deleted" do
    s = linked_site()
    n2 = token()
    {200, _} = check_in(s.link_id, s.keys, s.token, n2, with_manifest(%{"core.users" => stat(2)}))

    bad = [[%{"personal_data" => "yes"}], [%{"key" => "x\u0000"}], ["text"], [%{"key" => ""}]]

    Enum.reduce(bad, n2, fn manifest, presented ->
      next = token()

      assert {200, %{"refused" => %{"manifest" => "invalid"}} = reply} =
               check_in(s.link_id, s.keys, presented, next,
                 extra: %{"manifest" => manifest, "manifest_hash" => "bad"}
               )

      assert reply["manifest_ack"] == "mh1"
      next
    end)

    assert [%Snapshot{item_key: "core.users"}] = Snapshots.for_site(s.site_id)
  end

  test "the deferred list stays small enough for a site to read the reply" do
    s = linked_site()

    tombstones =
      Map.new(1..800, fn i ->
        {"m." <> String.pad_leading(to_string(i), 118, "x"), %{"tombstone" => true}}
      end)

    assert {200, %{"ack" => true, "deferred" => deferred} = reply} =
             check_in(s.link_id, s.keys, s.token, token(), extra: %{"items" => tombstones})

    assert byte_size(JSON.encode!(reply)) < 60 * 1024
    assert length(deferred) < 800
    assert reply["deferred_truncated"] == true
  end

  test "keys that grow when escaped still fit the reply" do
    s = linked_site()

    # Values under a manifest hash the console doesn't hold: all of them come back.
    values =
      Map.new(1..100, fn i ->
        {"m." <> String.duplicate(<<1>>, 115) <> String.pad_leading(to_string(i), 3, "0"),
         stat(i)}
      end)

    assert {200, %{"ack" => true} = reply} =
             check_in(s.link_id, s.keys, s.token, token(),
               extra: %{"items" => values, "manifest_hash" => "unknown"}
             )

    assert byte_size(JSON.encode!(reply)) < 60 * 1024
    assert reply["deferred_truncated"] == true
  end

  test "a manifest of nothing but over-long keys is refused, not taken as empty" do
    s = linked_site()
    next = token()

    {200, _} =
      check_in(s.link_id, s.keys, s.token, next, with_manifest(%{"core.users" => stat(2)}))

    assert [_] = Snapshots.for_site(s.site_id)

    long = "m." <> String.duplicate("x", 119)

    assert {200, %{"refused" => %{"manifest" => "invalid"}}} =
             check_in(s.link_id, s.keys, next, token(),
               extra: %{
                 "manifest" => [%{"key" => long, "kind" => "stat"}],
                 "manifest_hash" => "B"
               }
             )

    assert [_] = Snapshots.for_site(s.site_id)
  end

  test "a declaration with an over-long key is ignored; the rest of the manifest stands" do
    s = linked_site()
    long = "m." <> String.duplicate("x", 119)
    manifest = [%{"key" => "core.users", "kind" => "stat"}, %{"key" => long, "kind" => "stat"}]

    assert {200, reply} =
             check_in(s.link_id, s.keys, s.token, token(),
               extra: %{
                 "manifest" => manifest,
                 "manifest_hash" => "long",
                 "items" => %{"core.users" => stat(2)}
               }
             )

    refute Map.has_key?(reply, "refused")
    assert [%Snapshot{item_key: "core.users"}] = Snapshots.for_site(s.site_id)
  end

  test "a manifest hash that isn't a clean short string is refused, with or without a manifest" do
    s = linked_site()
    n2 = token()
    {200, _} = check_in(s.link_id, s.keys, s.token, n2, with_manifest(%{"core.users" => stat(2)}))

    Enum.reduce([42, "mh1\u0000", String.duplicate("h", 65)], n2, fn hash, presented ->
      next = token()

      assert {200, %{"refused" => %{"manifest" => "invalid"}, "deferred" => ["core.users"]}} =
               check_in(s.link_id, s.keys, presented, next,
                 extra: %{"manifest_hash" => hash, "items" => %{"core.users" => stat(3)}}
               )

      next
    end)
  end

  test "a hash the console doesn't hold is answered as needed even with nothing to store" do
    s = linked_site()

    assert {200, %{"refused" => %{"manifest" => "needed"}} = reply} =
             check_in(s.link_id, s.keys, s.token, token(), extra: %{"manifest_hash" => "unknown"})

    assert reply["manifest_ack"] == ""
  end

  test "every value not stored is deferred, past the classifying cap too" do
    s = linked_site()
    Application.put_env(:phoenix_kit_console, :items_per_check_in, 1)
    on_exit(fn -> Application.delete_env(:phoenix_kit_console, :items_per_check_in) end)

    # 25 values: 10 stored (the floor), 10 more classified and deferred, 5 past the
    # classifying cap (twice the limit) deferred too.
    values = Map.new(1..25, &{"x.#{&1}", stat(&1)})
    manifest = for k <- Map.keys(values), do: %{"key" => k, "kind" => "stat"}

    assert {200, %{"deferred" => deferred}} =
             check_in(s.link_id, s.keys, s.token, token(),
               extra: %{"items" => values, "manifest" => manifest, "manifest_hash" => "abc"}
             )

    stored = s.site_id |> Snapshots.for_site() |> Enum.map(& &1.item_key)
    assert length(stored) == 10
    assert Enum.sort(stored ++ deferred) == Enum.sort(Map.keys(values))
  end

  test "values the manifest doesn't declare are not stored, and are deferred" do
    s = linked_site()

    assert {200, %{"deferred" => ["x.unknown"]}} =
             check_in(s.link_id, s.keys, s.token, token(),
               extra: %{
                 "manifest" => @manifest,
                 "manifest_hash" => "mh1",
                 "items" => %{"core.users" => stat(2), "x.unknown" => stat(3)}
               }
             )

    assert [%Snapshot{item_key: "core.users"}] = Snapshots.for_site(s.site_id)
  end

  test "values sent against a manifest the console doesn't have are deferred until it comes" do
    s = linked_site()
    n2 = token()

    assert {200, %{"deferred" => ["core.users"], "refused" => %{"manifest" => "needed"}}} =
             check_in(s.link_id, s.keys, s.token, n2,
               extra: %{"manifest_hash" => "mh1", "items" => %{"core.users" => stat(2)}}
             )

    assert [] = Snapshots.for_site(s.site_id)

    assert {200, %{"manifest_ack" => "mh1"}} =
             check_in(s.link_id, s.keys, n2, token(), with_manifest(%{"core.users" => stat(2)}))

    assert [%Snapshot{item_key: "core.users"}] = Snapshots.for_site(s.site_id)
  end

  test "a tombstone deletes the item" do
    s = linked_site()
    n2 = token()
    {200, _} = check_in(s.link_id, s.keys, s.token, n2, with_manifest(%{"core.users" => stat(5)}))

    # Against the manifest the console holds, which still declares the key: only the
    # tombstone can delete it (a manifest without the key would, as undeclared).
    {200, _} =
      check_in(s.link_id, s.keys, n2, token(),
        extra: %{"manifest_hash" => "mh1", "items" => %{"core.users" => %{"tombstone" => true}}}
      )

    assert Snapshots.for_site(s.site_id) == []
    assert "core.users" in Enum.map(Repo.get!(SiteLink, s.link_id).manifest, & &1["key"])
  end

  test "a tombstone deletes the item even when the manifest is refused" do
    s = linked_site()
    n2 = token()

    {200, _} =
      check_in(
        s.link_id,
        s.keys,
        s.token,
        n2,
        with_manifest(%{"core.users" => stat(5), "core.failed_jobs" => stat(0)})
      )

    assert {200, %{"refused" => %{"manifest" => "needed"}, "deferred" => ["core.failed_jobs"]}} =
             check_in(s.link_id, s.keys, n2, token(),
               extra: %{
                 "manifest_hash" => "not the one stored",
                 "items" => %{
                   "core.users" => %{"tombstone" => true},
                   "core.failed_jobs" => stat(1)
                 }
               }
             )

    assert [%Snapshot{item_key: "core.failed_jobs"}] = Snapshots.for_site(s.site_id)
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
               extra: %{
                 "items" => %{
                   "x.big" => big,
                   long_key => stat(1),
                   "x.notmap" => 5,
                   "x.ok" => stat(1)
                 },
                 "manifest" => [
                   %{"key" => "x.big", "kind" => "table"},
                   %{"key" => "x.ok", "kind" => "stat"}
                 ],
                 "manifest_hash" => "big"
               }
             )

    assert [
             %Snapshot{item_key: "x.big", body: nil, error: "not stored: larger than 64 KB"},
             %Snapshot{item_key: "x.ok"}
           ] = Snapshots.for_site(s.site_id)
  end

  test "members see operational items only; undeclared items are not kept" do
    s = linked_site()

    {200, _} =
      check_in(
        s.link_id,
        s.keys,
        s.token,
        token(),
        with_manifest(%{
          "core.failed_jobs" => stat(1),
          "core.users" => stat(2)
        })
      )

    %{site: site} = Sites.get_for_user(s.user, s.site_id)
    link = Sites.current_link(site)

    assert ["core.failed_jobs", "core.users"] =
             site |> Items.for_site(link, business: true) |> Enum.map(& &1.key)

    assert ["core.failed_jobs"] = site |> Items.for_site(link) |> Enum.map(& &1.key)
  end

  test "an item withdrawn from the manifest is deleted with it" do
    s = linked_site()
    n2 = token()

    {200, _} =
      check_in(
        s.link_id,
        s.keys,
        s.token,
        n2,
        with_manifest(%{"core.failed_jobs" => stat(1, "error"), "core.users" => stat(2)})
      )

    assert Repo.get!(Site, s.site_id).ops_attention == "error"

    # The site withdraws the item from its manifest and sends no tombstone.
    rest = Enum.reject(@manifest, &(&1["key"] == "core.failed_jobs"))

    {200, _} =
      check_in(s.link_id, s.keys, n2, token(),
        extra: %{"manifest" => rest, "manifest_hash" => "mh2"}
      )

    %{site: site} = Sites.get_for_user(s.user, s.site_id)
    link = Sites.current_link(site)

    assert Items.for_site(site, link) == []
    assert [%{key: "core.users"}] = Items.for_site(site, link, business: true)
    assert [%Snapshot{item_key: "core.users"}] = Snapshots.for_site(s.site_id)
    assert %{attention: nil, ops_attention: nil} = Repo.get!(Site, s.site_id)
  end

  test "an item no longer marked operational is hidden from members at once" do
    s = linked_site()
    n2 = token()

    {200, _} =
      check_in(s.link_id, s.keys, s.token, n2, with_manifest(%{"core.failed_jobs" => stat(1)}))

    business =
      Enum.map(@manifest, fn
        %{"key" => "core.failed_jobs"} = e -> Map.put(e, "sensitivity", "business")
        e -> e
      end)

    {200, _} =
      check_in(s.link_id, s.keys, n2, token(),
        extra: %{"manifest" => business, "manifest_hash" => "mh2"}
      )

    %{site: site} = Sites.get_for_user(s.user, s.site_id)
    link = Sites.current_link(site)
    assert Items.for_site(site, link) == []
    assert [%Snapshot{sensitivity: "business"}] = Snapshots.for_site(s.site_id)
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

  test "an owner's unlink deletes the snapshots; old ones are pruned only when configured" do
    s = linked_site()
    {200, _} = check_in(s.link_id, s.keys, s.token, token(), items(%{"core.users" => stat(5)}))

    old = DateTime.utc_now() |> DateTime.add(-40 * 86_400) |> DateTime.truncate(:second)
    Repo.update_all(Snapshot, set: [updated_at: old])

    # Off by default: an old snapshot stays.
    assert Snapshots.retention_days() == nil
    assert Snapshots.prune() == 0
    assert PhoenixKitConsole.PruneWorker.perform(%Oban.Job{}) == :ok
    assert [_] = Snapshots.for_site(s.site_id)

    # An age in config alone is not the switch.
    Application.put_env(:phoenix_kit_console, :snapshot_retention_days, 30)
    on_exit(fn -> Application.delete_env(:phoenix_kit_console, :snapshot_retention_days) end)
    assert Snapshots.prune() == 0

    {:ok, _} =
      PhoenixKit.Settings.update_boolean_setting_with_module(
        "console_snapshot_prune_enabled",
        true,
        "console"
      )

    on_exit(fn ->
      PhoenixKit.Settings.update_boolean_setting_with_module(
        "console_snapshot_prune_enabled",
        false,
        "console"
      )
    end)

    assert Snapshots.retention_days() == 30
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
                   "manifest" => [%{"key" => "x.nul", "kind" => "stat"}],
                   "manifest_hash" => "nul",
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

    test "a full manifest's values all fit; 120 tombstones land beside 160 values" do
      s = linked_site()
      many = Map.new(1..200, &{"x.k#{&1}", stat(&1)})
      n2 = token()
      assert {200, reply} = check_in(s.link_id, s.keys, s.token, n2, items(many))
      refute Map.has_key?(reply, "deferred")
      assert length(Snapshots.for_site(s.site_id)) == 200

      # 120 tombstones and 80 new values (the 120 are withdrawn from the manifest too).
      tombs = Map.new(1..120, &{"x.k#{&1}", %{"tombstone" => true}})
      kept = Map.new(121..200, &{"x.k#{&1}", stat(&1)})
      vals = Map.new(1..80, &{"y.v#{&1}", stat(&1)})

      {200, _} =
        check_in(
          s.link_id,
          s.keys,
          n2,
          token(),
          items(tombs |> Map.merge(kept) |> Map.merge(vals))
        )

      keys = s.site_id |> Snapshots.for_site() |> Enum.map(& &1.item_key)
      refute Enum.any?(keys, &(&1 in Map.keys(tombs)))
      assert Enum.count(keys, &String.starts_with?(&1, "y.")) == 80
      assert length(keys) == 160
    end

    test "values past the per-check-in limit are deferred, not dropped silently" do
      s = linked_site()
      manifest = for i <- 1..200, do: %{"key" => "x.k#{i}", "kind" => "stat"}
      values = Map.new(1..200, &{"x.k#{&1}", stat(&1)})

      Application.put_env(:phoenix_kit_console, :items_per_check_in, 150)
      on_exit(fn -> Application.delete_env(:phoenix_kit_console, :items_per_check_in) end)

      assert {200, %{"deferred" => deferred}} =
               check_in(s.link_id, s.keys, s.token, token(),
                 extra: %{"manifest" => manifest, "manifest_hash" => "m", "items" => values}
               )

      assert length(deferred) == 50
      assert length(Snapshots.for_site(s.site_id)) == 150
      assert %SiteLink{payload_note: "deferred:50"} = Repo.get!(SiteLink, s.link_id)
    end

    test "a payload the console can't store is deferred whole, and the heartbeat stands" do
      s = linked_site()

      # The database refuses every snapshot: the payload step fails, whatever it holds.
      Repo.query!("""
      CREATE FUNCTION pk_console_test_refuse() RETURNS trigger LANGUAGE plpgsql AS $$
      BEGIN RAISE EXCEPTION 'refused by the test'; END $$
      """)

      Repo.query!("""
      CREATE TRIGGER pk_console_test_refuse BEFORE INSERT ON phoenix_kit_console_snapshots
      FOR EACH ROW EXECUTE FUNCTION pk_console_test_refuse()
      """)

      manifest = [%{"key" => "x.a", "kind" => "stat"}, %{"key" => "x.b", "kind" => "stat"}]

      extra = %{
        "manifest" => manifest,
        "manifest_hash" => "m",
        "items" => %{"x.a" => stat(1), "x.b" => stat(2)}
      }

      n2 = token()

      ExUnit.CaptureLog.capture_log(fn ->
        assert {200, %{"ack" => true, "deferred" => deferred}} =
                 check_in(s.link_id, s.keys, s.token, n2, extra: extra)

        assert Enum.sort(deferred) == ["x.a", "x.b"]
      end)

      assert %SiteLink{payload_note: "failed:2"} = Repo.get!(SiteLink, s.link_id)
      assert Snapshots.for_site(s.site_id) == []

      # The chain moved on: the next check-in presents the token this one sent.
      Repo.query!("DROP TRIGGER pk_console_test_refuse ON phoenix_kit_console_snapshots")
      assert {200, %{"ack" => true}} = check_in(s.link_id, s.keys, n2, token(), extra: extra)
      assert length(Snapshots.for_site(s.site_id)) == 2
      assert %SiteLink{payload_note: nil} = Repo.get!(SiteLink, s.link_id)
    end

    test "a payload whose link moved on meanwhile is deferred whole, not a storage failure" do
      s = linked_site()

      # Between the heartbeat and the payload step the link stops being what the first step
      # wrote: here the heartbeat's own update leaves it quarantined, as another request
      # would have.
      Repo.query!("""
      CREATE FUNCTION pk_console_test_move() RETURNS trigger LANGUAGE plpgsql AS $$
      BEGIN
        IF NEW.head_hash IS DISTINCT FROM OLD.head_hash THEN NEW.status := 'quarantined'; END IF;
        RETURN NEW;
      END $$
      """)

      Repo.query!("""
      CREATE TRIGGER pk_console_test_move BEFORE UPDATE ON phoenix_kit_console_site_links
      FOR EACH ROW EXECUTE FUNCTION pk_console_test_move()
      """)

      manifest = [%{"key" => "x.a", "kind" => "stat"}]
      extra = %{"manifest" => manifest, "manifest_hash" => "m", "items" => %{"x.a" => stat(1)}}

      assert {200, %{"deferred" => ["x.a"]}} =
               check_in(s.link_id, s.keys, s.token, token(), extra: extra)

      assert %SiteLink{status: "quarantined", payload_note: nil} =
               Repo.get!(SiteLink, s.link_id)

      assert Snapshots.for_site(s.site_id) == []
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
