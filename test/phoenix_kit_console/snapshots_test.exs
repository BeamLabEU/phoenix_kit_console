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

  test "oversized and malformed items are dropped, the check-in still succeeds" do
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

    assert [%Snapshot{item_key: "x.ok"}] = Snapshots.for_site(s.site_id)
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

    site = Sites.get_site(s.org.uuid, s.site_id)
    link = Sites.current_link(site)

    assert ["core.failed_jobs", "core.users", "x.unknown"] =
             site |> Items.for_site(link, business: true) |> Enum.map(& &1.key)

    assert ["core.failed_jobs"] = site |> Items.for_site(link) |> Enum.map(& &1.key)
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
end
