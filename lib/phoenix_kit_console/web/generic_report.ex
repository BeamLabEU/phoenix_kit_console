defmodule PhoenixKitConsole.Web.GenericReport do
  @moduledoc """
  The plain way to draw any site's report, for a console that doesn't have the module that
  draws it properly (`PhoenixKitConsole.Renderers`).

  A report should carry `"plain"` for this: a short list of sections, labelled by the
  module on the site, which is all that is drawn:

    * `%{"kind" => "stats", "title" => t, "data" => %{"pairs" => [[label, number, unit], …]}}`
      — a row of tiles (unit optional)
    * `%{"kind" => "series", "title" => t, "data" => %{"points" => [[label, number], …]}}`
      — a bar chart
    * `%{"kind" => "table", "title" => t, "data" => %{"columns" => […], "rows" => [[…], …]}}`

  Without it, the answer's shape alone decides:

    * numbers at the top level, and maps of numbers, become tiles
    * lists of `[label, number]` pairs (a date series) become a bar chart
    * lists of maps become tables (the text and number fields, up to 6 columns, 50 rows)
    * short strings and booleans (the period, its dates) become a line above
    * anything else is left out

  Everything is shown as text, never markup, and every list is cut short. No period picker:
  it shows what the site answers by default.
  """
  use Phoenix.Component
  use Gettext, backend: PhoenixKitConsole.Gettext

  import PhoenixKitConsole.Web.ItemCards, only: [format: 1, text: 1]

  @max_sections 30
  @max_rows 50
  @max_columns 6
  @max_points 120
  @max_number 1.0e15

  @doc "Accepts any map (the site's answer)."
  def decode(%{} = answer), do: {:ok, answer}
  def decode(_answer), do: {:error, :version}

  @doc "Draws `report` (the answer) from its shape."
  attr(:report, :map, required: true)
  attr(:loading, :boolean, default: false)

  def report(assigns) do
    assigns = assign(assigns, sections(assigns.report))

    ~H"""
    <div class={["space-y-6", @loading && "opacity-60 transition-opacity"]} id="generic-report">
      <dl :if={@meta != []} class="flex flex-wrap gap-x-6 gap-y-1 text-sm" id="generic-report-meta">
        <div :for={{k, v} <- @meta} class="flex gap-2">
          <dt class="text-base-content/60">{k}</dt>
          <dd class="font-medium">{v}</dd>
        </div>
      </dl>

      <div :if={@tiles != []} class="grid grid-cols-2 gap-4 lg:grid-cols-3 xl:grid-cols-6">
        <div :for={{k, v} <- @tiles} class="rounded-xl border border-base-300 bg-base-100 p-4 min-w-0">
          <p class="text-xs uppercase tracking-wide text-base-content/60 truncate" title={k}>{k}</p>
          <p class="text-2xl font-bold tabular-nums">{format(v)}</p>
        </div>
      </div>

      <section :for={{title, tiles} <- @groups} class="space-y-2">
        <h3 :if={title != ""} class="text-sm font-semibold text-base-content/70">{title}</h3>
        <div class="grid grid-cols-2 gap-3 lg:grid-cols-3 xl:grid-cols-6">
          <div :for={{k, v, unit} <- tiles} class="rounded-lg border border-base-300 bg-base-100 px-3 py-2 min-w-0">
            <p class="text-xs text-base-content/60 truncate" title={k}>{k}</p>
            <p class="text-lg font-semibold tabular-nums">
              {if is_nil(v), do: "—", else: format(v)}<span :if={unit} class="ml-0.5 text-sm font-normal text-base-content/50">{unit}</span>
            </p>
          </div>
        </div>
      </section>

      <section
        :for={{title, points, bars} <- @charts}
        class="rounded-xl border border-base-300 bg-base-100 p-4 space-y-2"
      >
        <div class="flex items-baseline justify-between gap-3">
          <h3 class="text-sm font-semibold">{title}</h3>
          <span class="text-xs text-base-content/50">
            {gettext("Total")} {format(points |> Enum.map(&elem(&1, 1)) |> Enum.sum())}
          </span>
        </div>
        <svg
          viewBox={"0 0 #{length(bars) * 6} 60"}
          preserveAspectRatio="none"
          class="w-full h-32 text-primary"
          role="img"
          aria-label={title}
        >
          <rect
            :for={{{label, value, h}, i} <- Enum.with_index(bars)}
            x={i * 6}
            y={60 - h}
            width="5"
            height={h}
            fill="currentColor"
          >
            <title>{label}: {format(value)}</title>
          </rect>
        </svg>
        <p class="flex justify-between text-xs text-base-content/50">
          <span>{points |> List.first() |> elem(0)}</span>
          <span>{points |> List.last() |> elem(0)}</span>
        </p>
      </section>

      <div :if={@tables != []} class="grid gap-4 lg:grid-cols-2">
        <section :for={{title, columns, rows} <- @tables} class="rounded-xl border border-base-300 bg-base-100 min-w-0">
          <h3 class="border-b border-base-300 px-4 py-3 text-sm font-semibold">{title}</h3>
          <div class="overflow-x-auto max-h-80">
            <table class="table table-sm">
              <thead>
                <tr><th :for={c <- columns}>{c}</th></tr>
              </thead>
              <tbody>
                <tr :if={rows == []}>
                  <td colspan={length(columns)} class="text-base-content/50">{gettext("Nothing in this period")}</td>
                </tr>
                <tr :for={row <- rows}>
                  <td :for={value <- row} class="break-all">{cell(value)}</td>
                </tr>
              </tbody>
            </table>
          </div>
        </section>
      </div>
    </div>
    """
  end

  # ── reading the shape ──────────────────────────────────────────────────

  @doc false
  def sections(%{"plain" => [_ | _] = plain}) do
    acc = %{meta: [], tiles: [], groups: [], charts: [], tables: []}

    plain
    |> Enum.take(@max_sections)
    |> Enum.reduce(acc, &add_plain/2)
    |> Map.new(fn {k, list} -> {k, Enum.reverse(list)} end)
  end

  def sections(%{} = report) do
    entries =
      report
      |> Enum.filter(fn {k, _} -> is_binary(k) and k != "v" end)
      |> Enum.sort_by(fn {k, _} -> k end)
      |> Enum.take(@max_sections)

    acc = %{meta: [], tiles: [], groups: [], charts: [], tables: []}

    entries
    |> Enum.reduce(acc, fn {k, v}, acc -> add(acc, humanize(k), v) end)
    |> Map.new(fn {k, list} -> {k, Enum.reverse(list)} end)
  end

  def sections(_), do: %{meta: [], tiles: [], groups: [], charts: [], tables: []}

  defp add_plain(%{"kind" => "stats", "data" => %{"pairs" => pairs}} = s, acc)
       when is_list(pairs) do
    tiles =
      for pair <- Enum.take(pairs, 24), match?([l, _ | _] when is_binary(l), pair) do
        [label, value | rest] = pair
        unit = List.first(rest)
        {text(label), if(is_number(value), do: value), if(is_binary(unit), do: text(unit))}
      end

    push(acc, :groups, {title(s), tiles})
  end

  defp add_plain(%{"kind" => "series", "data" => %{"points" => points}} = s, acc)
       when is_list(points) do
    # Trimmed before it is read: a site's list costs no more than what is drawn.
    case points |> Enum.take(-@max_points) |> Enum.filter(&pair?/1) do
      [] -> acc
      valid -> push(acc, :charts, chart(title(s), valid))
    end
  end

  defp add_plain(%{"kind" => "table", "data" => %{"rows" => rows} = data} = s, acc)
       when is_list(rows) do
    columns =
      data |> Map.get("columns") |> List.wrap() |> Enum.take(@max_columns) |> Enum.map(&text/1)

    rows =
      for row <- Enum.take(rows, @max_rows), is_list(row) do
        # By position: two columns may have the same title.
        Enum.take(row ++ List.duplicate(nil, length(columns)), length(columns))
      end

    push(acc, :tables, {title(s), columns, rows})
  end

  defp add_plain(_section, acc), do: acc

  defp title(%{"title" => t}) when is_binary(t), do: text(t)
  defp title(_), do: ""

  defp add(acc, k, v) when is_number(v), do: push(acc, :tiles, {k, v})

  defp add(acc, k, v) when is_boolean(v),
    do: push(acc, :meta, {k, if(v, do: gettext("yes"), else: gettext("no"))})

  defp add(acc, k, v) when is_binary(v) and byte_size(v) <= 80, do: push(acc, :meta, {k, text(v)})

  defp add(acc, k, %{} = v) do
    tiles =
      for {nk, nv} <- Enum.take(Enum.sort(v), 24),
          is_binary(nk),
          is_number(nv) or is_nil(nv),
          do: {humanize(nk), nv, nil}

    if tiles == [], do: acc, else: push(acc, :groups, {k, tiles})
  end

  defp add(acc, k, [_ | _] = list) do
    list = Enum.take(list, -@max_points)

    cond do
      Enum.all?(list, &pair?/1) -> push(acc, :charts, chart(k, list))
      Enum.all?(list, &is_map/1) -> push(acc, :tables, table(k, list))
      true -> acc
    end
  end

  defp add(acc, k, []), do: push(acc, :tables, {k, [gettext("Nothing")], []})
  defp add(acc, _k, _v), do: acc

  defp push(acc, key, value), do: Map.update!(acc, key, &[value | &1])

  defp pair?([label, value]) when is_binary(label) and is_number(value),
    do: abs(value) <= @max_number

  defp pair?(_), do: false

  defp chart(title, list) do
    points = list |> Enum.take(-@max_points) |> Enum.map(fn [l, v] -> {short_label(l), v} end)
    max = points |> Enum.map(&max(elem(&1, 1), 0)) |> Enum.max(fn -> 0 end)

    bars =
      Enum.map(points, fn {l, v} ->
        {l, v, if(max > 0, do: round(max(v, 0) / max * 58), else: 0)}
      end)

    {title, points, bars}
  end

  defp table(title, list) do
    rows = list |> Enum.take(@max_rows) |> Enum.map(&cells/1)

    columns =
      rows
      |> Enum.flat_map(&Map.keys/1)
      |> Enum.uniq()
      |> Enum.sort_by(&column_rank/1)
      |> Enum.take(@max_columns)

    {title, columns, Enum.map(rows, fn row -> Enum.map(columns, &row[&1]) end)}
  end

  # The text and number fields of a row, keyed by their names for people.
  defp cells(row) do
    for {k, v} <- Enum.take(row, 20),
        is_binary(k),
        is_binary(v) or is_number(v),
        into: %{},
        do: {humanize(k), v}
  end

  # Labels first, then the rest alphabetically.
  defp column_rank(c) when c in ["Label", "Name", "Page", "Path"], do: {0, c}
  defp column_rank(c), do: {1, c}

  defp cell(nil), do: ""
  defp cell(v) when is_number(v), do: format(v)
  defp cell(v), do: text(v)

  # A date-time loses its "T"; any other label keeps its letters.
  defp short_label(l),
    do: Regex.replace(~r/^(\d{4}-\d{2}-\d{2})T/, String.slice(l, 0, 19), "\\1 ")

  defp humanize(key) do
    key
    |> String.slice(0, 60)
    |> String.replace(~r/[_\-.]+/, " ")
    |> String.trim()
    |> String.capitalize()
  end
end
