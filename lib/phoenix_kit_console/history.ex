defmodule PhoenixKitConsole.History do
  @moduledoc """
  What a site's numbers were over time: users, visitors, anything it shares as a `stat`.

  **Stored on change, at full precision by default.** A value is written only when it
  differs from the key's latest point, or when the key has had no point for a day (a
  keep-alive, so a constant value is about one row a day, not one per check-in). Each
  change is its own point at the check-in's second, so a number that changes at every
  check-in grows by one row per check-in. Each row holds `last`, `min`, `max`, `sum`,
  `count` (one value: all equal, count 1).

  **Saving space is opt-in** (`PhoenixKitConsole.Retention`, Admin → Settings → Console,
  each off by default and each doing only its own thing): *grouping* merges the changes of
  the same 5 minutes into one point (one upsert each); *compaction* (`compact/1`, from the
  5-minute prune job) turns points older than the raw age (7 days) into hourly ones and
  hourly ones older than the hourly age (90) into daily ones, aggregates kept; *deleting
  old history* removes daily points older than the daily age (730). An upgrade changes
  nothing already stored until one is switched on. Only closed buckets are compacted, so
  compaction never races a write.

  **Charts fold at read time.** `series/3` and `recent/2` keep one row per chart bucket in
  the database query, so a long period of fine points never loads every row.

  **Bounded per site:** at most `history_max_keys` (50) keys have history; a key the
  manifest no longer declares, or now marks as personal data, loses its history
  (`delete_undeclared/2`); an owner revoking a site, or deleting what an unlinked site
  shared, deletes it (`delete_for_site/1`), as does retiring its organisation (the V8
  trigger). A site that unlinks itself leaves it in place.

  Read with `series/3`, one resolution per period.
  """

  import Ecto.Query

  alias PhoenixKitConsole.Schemas.HistoryPoint

  @raw 0
  @hour 1
  @day 2
  # The finest chart bucket (24 hours); points themselves are as fine as Retention says.
  @bucket_seconds 300
  @keep_alive 86_400
  @batch 5_000

  @resolution_seconds %{@raw => @bucket_seconds, @hour => 3_600, @day => 86_400}

  @periods %{
    "24h" => {86_400, @raw},
    "7d" => {7 * 86_400, @hour},
    "30d" => {30 * 86_400, @hour},
    "1y" => {365 * 86_400, @day}
  }

  @doc "The chart periods `series/3` takes."
  @spec periods() :: [String.t()]
  def periods, do: ["24h", "7d", "30d", "1y"]

  @doc """
  Records `values` (`[{item_key, number}]`) for `site_uuid` at the console's time now.
  Call it under the site's link lock (a check-in's payload step), which serialises it with
  every other write for the site. Returns how many points were written.
  """
  @spec record(String.t(), [{String.t(), number()}], DateTime.t() | nil) :: non_neg_integer()
  def record(site_uuid, values, now \\ nil)
  def record(_site_uuid, [], _now), do: 0

  def record(site_uuid, values, now) do
    # A value never written must not take one of the site's key slots either.
    values = Enum.filter(values, fn {_key, v} -> finite?(v) end)
    now = (now || DateTime.utc_now()) |> DateTime.truncate(:second)
    width = PhoenixKitConsole.Retention.bucket_seconds()
    bucket = bucket_of(now, width)
    latest = latest(site_uuid, Enum.map(values, &elem(&1, 0)), now, width)
    allowed = allowed_keys(site_uuid, Map.keys(latest), values)

    rows =
      for {key, v} <- values,
          MapSet.member?(allowed, key),
          v = v / 1,
          write?(latest[key], v, now) do
        %{
          uuid: UUIDv7.generate(),
          site_uuid: site_uuid,
          item_key: key,
          resolution: @raw,
          bucket: bucket,
          last: v,
          min: v,
          max: v,
          sum: v,
          count: 1,
          updated_at: now
        }
      end

    if rows == [] do
      0
    else
      {n, _} =
        repo().insert_all(HistoryPoint, rows,
          on_conflict: merge_on_conflict(),
          conflict_target: [:site_uuid, :item_key, :resolution, :bucket]
        )

      n
    end
  end

  # A value the same as the latest point, which is less than a day old, adds nothing (so
  # `count` is the number of changes recorded in a bucket, not of check-ins).
  defp write?(nil, _v, _now), do: true

  defp write?({last, at}, v, now),
    do: last != v or DateTime.diff(now, at) >= @keep_alive

  # Checked before the float conversion: an integer past a float's range (JSON allows
  # 10^320) raises in `/ 1`. The cards show nothing larger than 10^15 either, and with
  # that bound no sum of a bucket can overflow.
  defp finite?(v), do: abs(v) <= 1.0e15

  # The latest raw point of each key within the last day and a bucket: `%{key => {last, bucket}}`.
  defp latest(site_uuid, keys, now, width) do
    since = DateTime.add(now, -(@keep_alive + width))

    site_uuid
    |> newest(keys, [@raw], dynamic([h], h.bucket >= ^since))
    |> Map.new(fn {key, last, at} -> {key, {last, at}} end)
  end

  # The newest point of each key at each resolution, among those `where` admits:
  # `[{key, last, bucket}]`. One step down the unique index `(site_uuid, item_key,
  # resolution, bucket)` for each, however much history lies behind it; a DISTINCT ON
  # reads all of it, and by default history is never thinned.
  defp newest(site_uuid, keys, resolutions, where) do
    point =
      from(h in HistoryPoint,
        where: h.site_uuid == ^site_uuid,
        where: h.item_key == parent_as(:slot).key,
        where: h.resolution == parent_as(:slot).resolution,
        where: ^where,
        order_by: [desc: h.bucket],
        limit: 1,
        select: %{last: h.last, bucket: h.bucket}
      )

    from(
      s in fragment(
        "SELECT k AS key, r AS resolution FROM unnest(?::text[]) k CROSS JOIN unnest(?::int[]) r",
        ^keys,
        ^resolutions
      ),
      as: :slot,
      inner_lateral_join: p in subquery(point),
      on: true,
      select: {s.key, p.last, p.bucket}
    )
    |> repo().all()
  end

  # The value of each key in force at `since`: its latest point before it, at any
  # resolution (the finest of those at the same time).
  defp in_force(site_uuid, keys, since) do
    site_uuid
    |> newest(keys, [@raw, @hour, @day], dynamic([h], h.bucket < ^since))
    |> Enum.group_by(&elem(&1, 0))
    |> Map.new(fn {key, points} ->
      {_key, last, _at} = Enum.max_by(points, &elem(&1, 2), DateTime)
      {key, last}
    end)
  end

  # Keys that may be written: those with history already, then new ones up to the cap.
  defp allowed_keys(site_uuid, recent, values) do
    max = Application.get_env(:phoenix_kit_console, :history_max_keys, 50)
    wanted = values |> Enum.map(&elem(&1, 0)) |> Enum.uniq()

    # The usual check-in: every key has a point from the last day, so all have history
    # already and the site's whole key list needn't be read.
    if wanted -- recent == [] do
      MapSet.new(wanted)
    else
      existing = site_uuid |> keys() |> MapSet.new() |> MapSet.union(MapSet.new(recent))

      room = max(max - MapSet.size(existing), 0)
      new = wanted |> Enum.reject(&MapSet.member?(existing, &1)) |> Enum.take(room)
      existing |> MapSet.intersection(MapSet.new(wanted)) |> MapSet.union(MapSet.new(new))
    end
  end

  defp merge_on_conflict do
    from(h in HistoryPoint,
      update: [
        set: [
          last: fragment("EXCLUDED.last"),
          min: fragment("LEAST(?, EXCLUDED.min)", h.min),
          max: fragment("GREATEST(?, EXCLUDED.max)", h.max),
          sum: fragment("? + EXCLUDED.sum", h.sum),
          count: fragment("? + EXCLUDED.count", h.count),
          updated_at: fragment("EXCLUDED.updated_at")
        ]
      ]
    )
  end

  @doc """
  The points of `item_key` for `period` (`"24h"`, `"7d"`, `"30d"`, `"1y"`) as
  `[{unix_seconds, value}]`, oldest first: the bucket's latest value, at the bucket's start.
  A constant value is stored about once a day, so a chart should draw steps; the last
  point is repeated at `now` when it is older, so the line reaches the present.
  """
  @spec series(String.t(), String.t(), String.t(), DateTime.t() | nil) :: [{integer(), float()}]
  def series(site_uuid, item_key, period, now \\ nil) do
    {span, resolution} = Map.get(@periods, period, @periods["24h"])
    now = (now || DateTime.utc_now()) |> DateTime.truncate(:second)
    since = DateTime.add(now, -span)

    # The value in force when the window opens: the latest point before it, at any
    # resolution, so a number that hasn't changed for weeks still draws a line.
    before = in_force(site_uuid, [item_key], since)[item_key]

    # Every resolution: with a short hourly age part of the window is daily
    # rows already. Finer rows are folded to the chart's bucket, a coarser one is one point.
    # The database keeps only the latest row of each chart bucket: with long compaction ages
    # many fine rows sit in the window, and they need not all reach the page.
    seconds = @resolution_seconds[resolution]

    points =
      from(h in HistoryPoint,
        where: h.site_uuid == ^site_uuid and h.item_key == ^item_key and h.bucket >= ^since,
        distinct: [asc: fragment("floor(extract(epoch from ?) / ?)", h.bucket, ^seconds)],
        order_by: [desc: h.bucket],
        select: {h.bucket, h.resolution, h.last}
      )
      |> repo().all()
      |> thin(resolution)

    points
    |> with_opening(before, DateTime.to_unix(since))
    |> reaching(DateTime.to_unix(now))
  end

  # The opening value goes at the window's start, unless the first point (floored to its
  # bucket) already sits there: placed after it, it would draw the old value over the new.
  defp with_opening(points, nil, _since_unix), do: points
  defp with_opening([{t, _} | _] = points, _before, since_unix) when t <= since_unix, do: points
  defp with_opening(points, before, since_unix), do: [{since_unix, before} | points]

  # The last point repeated at `now` when it is older than a bucket, so the line reaches it.
  defp reaching(points, now_unix) do
    case List.last(points) do
      nil -> []
      {t, v} when now_unix - t > @bucket_seconds -> points ++ [{now_unix, v}]
      _ -> points
    end
  end

  @doc """
  The last 24 hours of each of `keys` on `site_uuid`, for sparklines, in one pass:
  `%{key => [value]}`, oldest first: the value in force when the day began (the latest
  point before it, at any resolution), then one value per hour that has one (the latest).
  A number that changes rarely is stored about once a day, so it often has a single value
  here: that one is given twice, a flat line, so its history can still be opened. Keys
  with no history at all are left out.
  """
  @spec recent(String.t(), [String.t()]) :: %{String.t() => [float()]}
  def recent(_site_uuid, []), do: %{}

  def recent(site_uuid, keys) do
    since = DateTime.utc_now() |> DateTime.add(-86_400) |> DateTime.truncate(:second)

    before = in_force(site_uuid, keys, since)

    day =
      from(h in HistoryPoint,
        where: h.site_uuid == ^site_uuid and h.item_key in ^keys and h.bucket >= ^since,
        where: h.resolution == @raw,
        # The latest point of each hour, in the query: at full precision a busy number
        # has a point per check-in.
        distinct: [h.item_key, fragment("floor(extract(epoch from ?) / 3600)", h.bucket)],
        order_by: [desc: h.bucket],
        select: {h.item_key, h.bucket, h.resolution, h.last}
      )
      |> repo().all()
      |> Enum.group_by(&elem(&1, 0), fn {_k, at, res, v} -> {at, res, v} end)
      |> Map.new(fn {key, rows} -> {key, rows |> thin(@hour) |> Enum.map(&elem(&1, 1))} end)

    for key <- keys, values = spark(before[key], Map.get(day, key, [])), into: %{} do
      {key, values}
    end
  end

  defp spark(nil, []), do: nil
  defp spark(nil, [only]), do: [only, only]
  defp spark(nil, values), do: values
  defp spark(opening, []), do: [opening, opening]
  defp spark(opening, values), do: [opening | values]

  # Finer points inside the window are folded to the chart's resolution: the latest value
  # of each coarser bucket.
  defp thin(rows, resolution) do
    seconds = @resolution_seconds[resolution]

    rows
    |> Enum.chunk_by(fn {at, _res, _v} -> div(DateTime.to_unix(at), seconds) end)
    |> Enum.map(fn chunk ->
      {at, _res, v} = List.last(chunk)
      {div(DateTime.to_unix(at), seconds) * seconds, v}
    end)
  end

  @doc """
  Compacts old history: raw points past the raw window into hourly ones and hourly past the
  hourly window into daily ones (only while compaction is switched on), and deletes daily
  ones past the daily window (only while deleting old history is switched on). Works in
  batches of #{@batch} rows per step; call it again (the prune job runs every 5 minutes).
  Returns `%{hourly: n, daily: n, deleted: n}`: coarser buckets written, and daily ones
  deleted.
  """
  @spec compact(DateTime.t() | nil) :: %{
          hourly: non_neg_integer(),
          daily: non_neg_integer(),
          deleted: non_neg_integer()
        }
  def compact(now \\ nil) do
    now = (now || DateTime.utc_now()) |> DateTime.truncate(:second)

    # Only buckets that are closed for good: older than the window, by whole target buckets.
    # Each step only while its switch is on (`PhoenixKitConsole.Retention`): off, nothing
    # is compacted or deleted.
    hourly =
      when_configured(:raw, fn days ->
        drain(fn ->
          roll_up(@raw, @hour, "hour", bucket_of(DateTime.add(now, -days * 86_400), 3_600))
        end)
      end)

    daily =
      when_configured(:hourly, fn days ->
        drain(fn ->
          roll_up(@hour, @day, "day", bucket_of(DateTime.add(now, -days * 86_400), 86_400))
        end)
      end)

    deleted =
      when_configured(:daily, fn days ->
        drain(fn -> expire_daily(DateTime.add(now, -days * 86_400)) end)
      end)

    %{hourly: hourly, daily: daily, deleted: deleted}
  end

  defp when_configured(key, fun) do
    case days(key) do
      nil -> 0
      days -> fun.(days)
    end
  end

  # Daily points past the window, a batch at a time like the roll-ups: after a long
  # outage, or a shorter `history_daily_days`, one statement would delete them all at once.
  defp expire_daily(cutoff) do
    batch =
      from(h in HistoryPoint,
        where: h.resolution == @day and h.bucket < ^cutoff,
        select: h.uuid,
        limit: @batch
      )

    {n, _} = from(h in HistoryPoint, where: h.uuid in subquery(batch)) |> repo().delete_all()
    {n, n}
  end

  # Batches until one comes back short, at most @max_batches a run: one batch a run (every
  # five minutes) falls behind a console whose sites change many numbers every minute.
  @max_batches 50
  defp drain(fun, n \\ 0, total \\ 0) do
    {written, moved} = fun.()
    total = total + written

    if moved >= @batch and n + 1 < @max_batches, do: drain(fun, n + 1, total), else: total
  end

  defp roll_up(from_res, to_res, unit, cutoff) do
    table = table()

    sql = """
    WITH batch AS (
      SELECT uuid FROM #{table}
      WHERE resolution = $1 AND bucket < $2
      ORDER BY bucket
      LIMIT #{@batch}
    ), moved AS (
      DELETE FROM #{table} h USING batch WHERE h.uuid = batch.uuid
      RETURNING h.site_uuid, h.item_key, h.bucket, h.last, h.min, h.max, h.sum, h.count
    )
    , written AS (
    INSERT INTO #{table} (site_uuid, item_key, resolution, bucket, last, min, max, sum, count, updated_at)
    SELECT site_uuid, item_key, $3, date_trunc('#{unit}', bucket),
           (array_agg(last ORDER BY bucket DESC))[1], min(min), max(max), sum(sum), sum(count)::integer, now()
    FROM moved
    GROUP BY site_uuid, item_key, date_trunc('#{unit}', bucket)
    ON CONFLICT (site_uuid, item_key, resolution, bucket) DO UPDATE SET
      last = EXCLUDED.last,
      min = LEAST(#{table}.min, EXCLUDED.min),
      max = GREATEST(#{table}.max, EXCLUDED.max),
      sum = #{table}.sum + EXCLUDED.sum,
      count = #{table}.count + EXCLUDED.count,
      updated_at = now()
    RETURNING 1
    )
    SELECT (SELECT count(*) FROM written), (SELECT count(*) FROM moved)
    """

    # `{target buckets written, source rows moved}`.
    {:ok, result} =
      repo().transaction(fn ->
        %{rows: [[written, moved]]} =
          repo().query!(sql, [from_res, DateTime.to_naive(cutoff), to_res])

        {written, moved}
      end)

    result
  end

  @doc """
  Deletes the history of `site_uuid`'s keys that `declared` doesn't list: the keys its
  manifest declares that may have history (not the ones it marks as personal data).
  """
  @spec delete_undeclared(String.t(), [String.t()]) :: non_neg_integer()
  def delete_undeclared(site_uuid, declared) do
    {n, _} =
      from(h in HistoryPoint, where: h.site_uuid == ^site_uuid and h.item_key not in ^declared)
      |> repo().delete_all()

    n
  end

  @doc "Deletes the history of `item_key` (switched off) on `site_uuid`."
  @spec delete_key(String.t(), String.t()) :: non_neg_integer()
  def delete_key(site_uuid, item_key) do
    {n, _} =
      from(h in HistoryPoint, where: h.site_uuid == ^site_uuid and h.item_key == ^item_key)
      |> repo().delete_all()

    n
  end

  @doc "Deletes all of `site_uuid`'s history (unlink, purge)."
  @spec delete_for_site(String.t()) :: non_neg_integer()
  def delete_for_site(site_uuid) do
    {n, _} = from(h in HistoryPoint, where: h.site_uuid == ^site_uuid) |> repo().delete_all()
    n
  end

  @doc "How many history points `site_uuid` has stored (all keys, every resolution)."
  @spec count(String.t()) :: non_neg_integer()
  def count(site_uuid),
    do: repo().aggregate(from(h in HistoryPoint, where: h.site_uuid == ^site_uuid), :count)

  @doc "The keys of `site_uuid` that have history."
  @spec keys(String.t()) :: [String.t()]
  # From key to key down the index: a DISTINCT reads every point, and a site that declares
  # more numbers than may have history asks at every check-in.
  def keys(site_uuid) do
    table = table()

    sql = """
    WITH RECURSIVE k AS (
      SELECT min(item_key) AS key FROM #{table} WHERE site_uuid = $1
      UNION ALL
      SELECT (SELECT min(item_key) FROM #{table} WHERE site_uuid = $1 AND item_key > k.key)
      FROM k WHERE k.key IS NOT NULL
    )
    SELECT key FROM k WHERE key IS NOT NULL
    """

    %{rows: rows} = repo().query!(sql, [Ecto.UUID.dump!(site_uuid)])
    List.flatten(rows)
  end

  defp bucket_of(%DateTime{} = at, seconds) do
    unix = DateTime.to_unix(at)
    DateTime.from_unix!(unix - rem(unix, seconds))
  end

  # The step's age while its switch is on, else nil: the step doesn't run
  # (`PhoenixKitConsole.Retention`).
  defp days(step), do: PhoenixKitConsole.Retention.history_days(step)

  defp table do
    case HistoryPoint.__schema__(:prefix) do
      nil -> "phoenix_kit_console_history"
      prefix -> ~s("#{prefix}".phoenix_kit_console_history)
    end
  end

  defp repo, do: PhoenixKit.RepoHelper.repo()
end
