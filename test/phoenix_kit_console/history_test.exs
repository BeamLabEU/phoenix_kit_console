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

  # Every switch is off unless a test ticks it (`PhoenixKitConsole.Retention`).
  defp switch_on(names) do
    alias PhoenixKit.Settings

    for name <- List.wrap(names) do
      key = "console_history_#{name}_enabled"
      {:ok, _} = Settings.update_boolean_setting_with_module(key, true, "console")
      on_exit(fn -> Settings.update_boolean_setting_with_module(key, false, "console") end)
    end
  end

  defp ages(ages) do
    for {step, days} <- ages do
      {:ok, _} =
        PhoenixKit.Settings.update_setting_with_module(
          "console_history_#{step}_days",
          "#{days}",
          "console"
        )
    end
  end

  defp retention(ages, opts \\ []) do
    ages(ages)
    switch_on(Keyword.get(opts, :on, [:compaction]))
  end

  @retention [raw: 7, hourly: 90, daily: 730]

  defp stat(v), do: %{"kind" => "stat", "v" => 1, "data" => %{"value" => v}}

  defp declared(keys, personal \\ []) do
    manifest =
      for k <- keys, do: %{"key" => k, "kind" => "stat", "personal_data" => k in personal}

    %{"manifest" => manifest, "manifest_hash" => Enum.join(keys, ",")}
  end

  test "the value in force before the window is the newest at any resolution; keys/1 lists each once" do
    site = linked_site().site_id
    now = DateTime.truncate(DateTime.utc_now(), :second)

    for {key, resolution, days, v} <- [
          {"core.a", 0, 5, 1.0},
          {"core.a", 1, 3, 2.0},
          {"core.a", 2, 4, 3.0},
          {"core.b", 2, 9, 4.0},
          {"core.b", 2, 8, 5.0}
        ] do
      Repo.insert!(%HistoryPoint{
        site_uuid: site,
        item_key: key,
        resolution: resolution,
        bucket: DateTime.add(now, -days, :day),
        last: v,
        min: v,
        max: v,
        sum: v,
        count: 1,
        updated_at: now
      })
    end

    assert History.recent(site, ["core.a", "core.b", "core.none"]) ==
             %{"core.a" => [2.0, 2.0], "core.b" => [5.0, 5.0]}

    assert [{_, 2.0} | _] = History.series(site, "core.a", "24h")
    assert History.keys(site) == ["core.a", "core.b"]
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

  test "by default every change is its own point, at full precision" do
    site = linked_site().site_id
    for {v, s} <- [{3, 0}, {9, 60}, {1, 120}], do: History.record(site, [{"x", v}], at(s))

    assert [
             %{last: 3.0, min: 3.0, max: 3.0, sum: 3.0, count: 1, bucket: b0},
             %{last: 9.0, count: 1, bucket: b1},
             %{last: 1.0, count: 1, bucket: b2}
           ] = points(site)

    assert Enum.map([b0, b1, b2], &DateTime.diff(&1, @t0)) == [0, 60, 120]
  end

  test "with grouping on, values in one 5-minute bucket fold into it: last, min, max, sum, count" do
    switch_on(:grouping)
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

  test "by default (and after an upgrade) nothing stored is grouped, compacted or deleted" do
    site = linked_site().site_id
    now = DateTime.utc_now() |> DateTime.truncate(:second)

    # Fine points of all ages, plus hourly and daily rows an older version already made.
    for days <- [1_000, 100, 10, 1],
        do: History.record(site, [{"x", days}], DateTime.add(now, -days * 86_400))

    for {res, days} <- [{1, 200}, {2, 900}] do
      Repo.insert!(%HistoryPoint{
        site_uuid: site,
        item_key: "x",
        resolution: res,
        bucket: DateTime.add(now, -days * 86_400),
        last: 1.0,
        min: 1.0,
        max: 1.0,
        sum: 1.0,
        count: 1,
        updated_at: now
      })
    end

    before = points(site)
    assert length(before) == 6

    assert %{hourly: 0, daily: 0, deleted: 0} = History.compact(now)
    assert PhoenixKitConsole.PruneWorker.perform(%Oban.Job{}) == :ok
    assert points(site) == before

    # Ages alone (config or the page) switch nothing on.
    for key <- [:history_raw_days, :history_hourly_days, :history_daily_days] do
      Application.put_env(:phoenix_kit_console, key, 1)
      on_exit(fn -> Application.delete_env(:phoenix_kit_console, key) end)
    end

    ages(raw: 1, hourly: 1, daily: 1)
    assert %{hourly: 0, daily: 0, deleted: 0} = History.compact(now)
    assert points(site) == before
  end

  test "each switch does only its own thing" do
    site = linked_site().site_id
    now = DateTime.utc_now() |> DateTime.truncate(:second)
    old = DateTime.add(now, -1_000 * 86_400)
    History.record(site, [{"x", 1}], old)

    Repo.insert!(%HistoryPoint{
      site_uuid: site,
      item_key: "y",
      resolution: 2,
      bucket: old,
      last: 1.0,
      min: 1.0,
      max: 1.0,
      sum: 1.0,
      count: 1,
      updated_at: now
    })

    ages(raw: 7, hourly: 90, daily: 730)

    # Deleting alone: the old daily point goes; the old fine point stays as it is.
    switch_on(:delete)
    assert %{hourly: 0, daily: 0, deleted: 1} = History.compact(now)
    assert [%{item_key: "x", resolution: 0}] = points(site)

    # Compaction (with deleting still on): the fine point becomes hourly, then daily, and
    # being old enough, that daily point is then deleted too.
    switch_on(:compaction)
    assert %{hourly: 1, daily: 1, deleted: 1} = History.compact(now)
    assert points(site) == []
  end

  test "compaction rolls closed buckets up and deletes the oldest" do
    retention(@retention, on: [:compaction, :delete])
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

  test "charts and sparklines over many full-precision points fold in the query" do
    site = linked_site().site_id
    now = DateTime.utc_now() |> DateTime.truncate(:second)

    # A year (up to a day ago) of a point every 30 minutes, then the last day at a point a
    # minute.
    year =
      for i <- 0..(364 * 48 - 1) do
        {DateTime.add(now, -(365 * 86_400) + i * 1_800 + 60), i * 1.0}
      end

    day = for i <- 1..1_440, do: {DateTime.add(now, -i * 60), 100_000.0 + i}

    (year ++ day)
    |> Enum.map(fn {at, v} ->
      %{
        site_uuid: site,
        item_key: "x",
        resolution: 0,
        bucket: at,
        last: v,
        min: v,
        max: v,
        sum: v,
        count: 1,
        updated_at: now
      }
    end)
    |> Enum.chunk_every(2_000)
    |> Enum.each(&Repo.insert_all(HistoryPoint, &1, on_conflict: :nothing))

    assert Repo.aggregate(from(h in HistoryPoint, where: h.site_uuid == ^site), :count) > 18_000

    for {period, most} <- [{"24h", 290}, {"7d", 170}, {"30d", 722}, {"1y", 368}] do
      points = History.series(site, "x", period, now)
      assert length(points) <= most, "#{period}: #{length(points)} points"
      assert points == Enum.sort_by(points, &elem(&1, 0))
    end

    # Each chart bucket shows the latest value in it.
    [{_, newest} | _] = site |> History.series("x", "24h", now) |> Enum.reverse()
    assert newest == 100_001.0

    assert %{"x" => spark} = History.recent(site, ["x"])
    assert length(spark) <= 26
  end

  test "a chart keeps the points compaction already made coarser than its own resolution" do
    retention(Keyword.put(@retention, :hourly, 14))

    site = linked_site().site_id
    now = DateTime.utc_now() |> DateTime.truncate(:second)
    History.record(site, [{"x", 1}], DateTime.add(now, -20 * 86_400))
    History.record(site, [{"x", 2}], DateTime.add(now, -10 * 86_400))
    History.record(site, [{"x", 3}], DateTime.add(now, -3600))

    assert %{hourly: 2, daily: 1} = History.compact(now)
    assert [%{resolution: 2}, %{resolution: 1}, %{resolution: 0}] = points(site)

    # The 30-day chart is hourly; the point from 20 days ago is a daily row by now.
    assert [1.0, 2.0, 3.0] =
             site |> History.series("x", "30d", now) |> Enum.map(&elem(&1, 1)) |> Enum.dedup()
  end

  describe "recent/2, for sparklines" do
    test "a number that changes rarely still gets a line, so its history can be opened" do
      site = linked_site().site_id
      now = DateTime.utc_now() |> DateTime.truncate(:second)
      # Changed once, five days ago: nothing in the last day.
      History.record(site, [{"rare", 5}], DateTime.add(now, -5 * 86_400))
      # One value today, none before.
      History.record(site, [{"new", 2}], DateTime.add(now, -3600))
      # A value from before the day, then a change in it.
      History.record(site, [{"moved", 1}], DateTime.add(now, -3 * 86_400))
      History.record(site, [{"moved", 4}], DateTime.add(now, -7200))

      assert History.recent(site, ["rare", "new", "moved", "never"]) == %{
               "rare" => [5.0, 5.0],
               "new" => [2.0, 2.0],
               "moved" => [1.0, 4.0]
             }
    end
  end

  test "compaction keeps going past one batch in a run" do
    retention(@retention)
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

  describe "the value from before the window" do
    defp opening_series(now, into_window) do
      site = linked_site().site_id
      since = DateTime.add(now, -7 * 86_400)

      History.record(site, [{"x", 1}], DateTime.add(since, -3_600))
      History.record(site, [{"x", 9}], DateTime.add(since, into_window))

      {History.series(site, "x", "7d", now), DateTime.to_unix(since), DateTime.to_unix(now)}
    end

    test "never draws over a first point that, thinned to its hour, starts the window" do
      # The window opens at 12:07; the point of 12:10 is drawn at 12:00, its hour.
      {points, _since, now} = opening_series(~U[2026-12-08 12:07:00Z], 210)

      # Oldest first, as the chart reads it: the old value isn't put after the new one.
      assert points == [{DateTime.to_unix(~U[2026-12-01 12:00:00Z]), 9.0}, {now, 9.0}]
    end

    test "opens the window when the first point comes later" do
      # The window opens at 12:57; the point of 13:02 is drawn at 13:00, inside it.
      {points, since, now} = opening_series(~U[2026-12-08 12:57:00Z], 300)

      assert points == [
               {since, 1.0},
               {DateTime.to_unix(~U[2026-12-01 13:00:00Z]), 9.0},
               {now, 9.0}
             ]
    end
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

    test "a key the manifest starts to mark as personal data loses its history" do
      s = linked_site()
      n2 = token()
      items = %{"a" => stat(1), "b" => stat(1)}

      {200, _} =
        check_in(s.link_id, s.keys, s.token, n2,
          extra: Map.put(declared(["a", "b"]), "items", items)
        )

      assert Enum.sort(History.keys(s.site_id)) == ["a", "b"]

      extra =
        declared(["a", "b"], ["b"])
        |> Map.merge(%{"manifest_hash" => "b is personal now", "items" => items})

      {200, _} = check_in(s.link_id, s.keys, n2, token(), extra: extra)
      assert History.keys(s.site_id) == ["a"]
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
