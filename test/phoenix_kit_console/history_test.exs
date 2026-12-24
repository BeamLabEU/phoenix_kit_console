defmodule PhoenixKitConsole.HistoryTest do
  @moduledoc "History: stored on change, bucketed, compacted, bounded, deleted with its site."
  use PhoenixKitConsole.DataCase, async: false

  import PhoenixKitConsole.ProtocolHelpers

  alias PhoenixKitConsole.{History, Sites}
  alias PhoenixKitConsole.Schemas.HistoryPoint

  @t0 ~U[2026-12-01 12:00:00Z]

  defp at(seconds), do: DateTime.add(@t0, seconds)

  defp points(site),
    do: Repo.all(from(h in HistoryPoint, where: h.site_uuid == ^site, order_by: h.bucket))

  defp stat(v), do: %{"kind" => "stat", "v" => 1, "data" => %{"value" => v}}

  defp declared(keys, personal \\ []) do
    manifest =
      for k <- keys, do: %{"key" => k, "kind" => "stat", "personal_data" => k in personal}

    %{"manifest" => manifest, "manifest_hash" => Enum.join(keys, ",")}
  end

  test "a constant value is one point a day; a change is written at once" do
    site = linked_site().site_id

    for minute <- 0..120, do: History.record(site, [{"core.users", 5}], at(minute * 60))
    assert [%{last: 5.0, count: 1}] = points(site)

    History.record(site, [{"core.users", 6}], at(3 * 3600))
    assert [%{last: 5.0}, %{last: 6.0}] = points(site)

    History.record(site, [{"core.users", 6}], at(3 * 3600 + 86_400))
    assert length(points(site)) == 3
  end

  test "values in one 5-minute bucket fold into it: last, min, max, sum, count" do
    site = linked_site().site_id
    for {v, s} <- [{3, 0}, {9, 60}, {1, 120}], do: History.record(site, [{"x", v}], at(s))
    assert [%{last: 1.0, min: 1.0, max: 9.0, sum: 13.0, count: 3}] = points(site)
  end

  test "numbers no float can hold are skipped, not a crash" do
    site = linked_site().site_id
    assert History.record(site, [{"x", Integer.pow(10, 320)}, {"y", 1}], at(0)) == 1
  end

  test "a value never written takes no key slot" do
    site = linked_site().site_id
    Application.put_env(:phoenix_kit_console, :history_max_keys, 1)
    on_exit(fn -> Application.delete_env(:phoenix_kit_console, :history_max_keys) end)

    assert History.record(site, [{"a", 1.0e16}, {"b", 5}], at(0)) == 1
    assert History.keys(site) == ["b"]
  end

  test "at most history_max_keys keys per site" do
    site = linked_site().site_id
    Application.put_env(:phoenix_kit_console, :history_max_keys, 2)
    on_exit(fn -> Application.delete_env(:phoenix_kit_console, :history_max_keys) end)

    History.record(site, [{"a", 1}, {"b", 1}, {"c", 1}], at(0))
    assert Enum.sort(History.keys(site)) == ["a", "b"]
    History.record(site, [{"a", 2}, {"c", 2}], at(600))
    assert Enum.sort(History.keys(site)) == ["a", "b"]
  end

  test "compaction rolls closed buckets up and deletes the oldest" do
    site = linked_site().site_id
    now = DateTime.utc_now() |> DateTime.truncate(:second)

    old =
      DateTime.add(now, -10 * 86_400)
      |> then(&DateTime.from_unix!(div(DateTime.to_unix(&1), 3600) * 3600))

    for {v, s} <- [{1, 0}, {4, 300}, {2, 600}],
        do: History.record(site, [{"x", v}], DateTime.add(old, s))

    # A recent point stays raw.
    History.record(site, [{"x", 7}], now)

    assert %{hourly: 1} = History.compact(now)

    assert [
             %{resolution: 1, last: 2.0, min: 1.0, max: 4.0, sum: 7.0, count: 3},
             %{resolution: 0, last: 7.0}
           ] =
             points(site)

    # Compacting again changes nothing.
    assert %{hourly: 0, daily: 0, deleted: 0} = History.compact(now)

    ancient = DateTime.add(now, -800 * 86_400)

    Repo.update_all(from(h in HistoryPoint, where: h.resolution == 1),
      set: [resolution: 2, bucket: ancient]
    )

    assert %{deleted: 1} = History.compact(now)
  end

  test "series gives one value per bucket and reaches now" do
    site = linked_site().site_id
    now = DateTime.utc_now() |> DateTime.truncate(:second)
    History.record(site, [{"x", 1}], DateTime.add(now, -3600))
    History.record(site, [{"x", 3}], DateTime.add(now, -1800))

    assert [{_, 1.0}, {_, 3.0}, {t, 3.0}] = History.series(site, "x", "24h")
    assert_in_delta t, DateTime.to_unix(now), 2
    assert History.series(site, "nothing", "24h") == []
  end

  test "compaction keeps going past one batch in a run" do
    site = linked_site().site_id
    now = DateTime.utc_now() |> DateTime.truncate(:second)
    start = DateTime.from_unix!(div(DateTime.to_unix(now) - 40 * 86_400, 86_400) * 86_400)

    # 5,100 raw points in 5-minute buckets, all well past the raw window.
    rows =
      for i <- 0..5_099 do
        %{
          site_uuid: site,
          item_key: "x",
          resolution: 0,
          bucket: DateTime.add(start, i * 300),
          last: i * 1.0,
          min: i * 1.0,
          max: i * 1.0,
          sum: i * 1.0,
          count: 1,
          updated_at: now
        }
      end

    rows |> Enum.chunk_every(1_000) |> Enum.each(&Repo.insert_all(HistoryPoint, &1))

    History.compact(now)

    refute Repo.exists?(
             from(h in HistoryPoint, where: h.site_uuid == ^site and h.resolution == 0)
           )
  end

  test "the value from before the window never draws over the first point inside it" do
    site = linked_site().site_id
    now = DateTime.utc_now() |> DateTime.truncate(:second)
    since = DateTime.add(now, -7 * 86_400)

    # A raw point an hour before the window, and one 30 s into it: thinned to the hour,
    # the second sits at or before the window's start.
    History.record(site, [{"x", 1}], DateTime.add(since, -3_600))
    History.record(site, [{"x", 9}], DateTime.add(since, 30))

    points = History.series(site, "x", "7d")
    assert points == Enum.sort_by(points, &elem(&1, 0))
    assert {_, 9.0} = List.last(points)

    # Oldest first, as the chart reads it; the new value already starts the window, so
    # the old one isn't drawn after it.
    assert [{_, 9.0} | _] = points
  end

  describe "through check-ins" do
    test "numeric stats are recorded; personal ones and other kinds are not" do
      s = linked_site()

      extra =
        Map.merge(declared(["core.users", "x.secret", "x.table"], ["x.secret"]), %{
          "items" => %{
            "core.users" => stat(5),
            "x.secret" => stat(1),
            "x.table" => %{"kind" => "table", "data" => %{"rows" => []}}
          }
        })

      {200, _} = check_in(s.link_id, s.keys, s.token, token(), extra: extra)
      assert History.keys(s.site_id) == ["core.users"]
    end

    test "withdrawing a key, a tombstone or unlinking deletes its history" do
      s = linked_site()
      n2 = token()
      n3 = token()

      extra =
        Map.put(declared(["a", "b", "c"]), "items", %{
          "a" => stat(1),
          "b" => stat(1),
          "c" => stat(1)
        })

      {200, _} = check_in(s.link_id, s.keys, s.token, n2, extra: extra)
      assert length(History.keys(s.site_id)) == 3

      extra = Map.put(declared(["a", "b"]), "items", %{"b" => %{"tombstone" => true}})
      {200, _} = check_in(s.link_id, s.keys, n2, n3, extra: extra)
      assert History.keys(s.site_id) == ["a"]

      :ok = Sites.unlink_site(s.site_id, :owner)
      assert History.keys(s.site_id) == []
    end
  end
end
