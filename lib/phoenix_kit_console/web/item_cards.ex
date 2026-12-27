defmodule PhoenixKitConsole.Web.ItemCards do
  @moduledoc """
  Renders a site's shared items by kind (`stat`, `status`, `key_values`, `series`,
  `table`); anything else as a plain card naming its kind. Everything a site sent is
  shown as text, never as markup, and every list is cut to a fixed length.
  """
  use Phoenix.Component
  use Gettext, backend: PhoenixKitConsole.Gettext

  import PhoenixKitWeb.Components.Core.Chart, only: [sparkline: 1]

  alias PhoenixKitConsole.Web.Components

  # Larger numbers (a site can send a 300-digit one) show as "…" and are left out of charts.
  @max_number 1.0e15

  attr(:items, :list, required: true)
  attr(:now, :any, required: true)
  attr(:zone, :string, default: nil)

  attr(:headings, :boolean,
    default: true,
    doc: "a heading per source (false on a source's own tab)"
  )

  attr(:stale, :boolean,
    default: false,
    doc: "the site stopped checking in: cards are dimmed and say when they were collected"
  )

  def item_cards(assigns) do
    ~H"""
    <div id="console-items" class="flex flex-col gap-3">
      <h3 :if={@headings} class="text-lg font-semibold">{gettext("Shared by the site")}</h3>
      <p :if={@items == []} class="text-sm text-base-content/60">
        {gettext(
          "Nothing yet. The site sends only a heartbeat until its admin switches items on, on the site's Settings → Console page."
        )}
      </p>
      <section
        :for={{source, items} <- groups(@items)}
        class="flex flex-col gap-2"
        id={"console-source-#{slug(source)}"}
      >
        <h4 :if={@headings} class="text-sm font-semibold text-base-content/70">
          {PhoenixKitConsole.Items.source_label(source)}
        </h4>
        <div class="grid gap-3 md:grid-cols-2 xl:grid-cols-3">
          <.item_card :for={item <- items} item={item} now={@now} zone={@zone} stale={@stale} />
        </div>
      </section>
    </div>
    """
  end

  attr(:item, :map, required: true)
  attr(:now, :any, required: true)
  attr(:zone, :string, default: nil)
  attr(:stale, :boolean, default: false)

  defp item_card(assigns) do
    ~H"""
    <div
      class={["card bg-base-100 border", border(@item.attention), @stale && "opacity-60"]}
      id={"console-item-#{slug(@item.key)}"}
      data-kind={@item.kind}
      title={updated_title(@item.collected_at, @zone)}
    >
      <div class="card-body p-4 gap-2">
        <div class="flex items-start justify-between gap-2">
          <div>
            <h4 class="font-semibold text-sm">{@item.title}</h4>
            <p :if={@item.description} class="text-xs text-base-content/60">{@item.description}</p>
          </div>
          <span class="flex gap-1 shrink-0">
            <span :if={@item.sensitivity == "business"} class="badge badge-ghost badge-xs">
              {gettext("business")}
            </span>
          </span>
        </div>

        <p :if={@stale and @item.collected_at} class="text-xs text-warning" data-role="collected">
          {gettext("Last collected %{at}", at: Components.exact_time(@item.collected_at, @zone))}
        </p>

        <p :if={@item.error} class="text-sm text-error">
          {gettext("The site couldn't collect this:")} {@item.error}
        </p>

        <.body :if={is_nil(@item.error)} item={@item} />

      </div>
    </div>
    """
  end

  attr(:item, :map, required: true)

  defp body(%{item: %{kind: "stat", data: %{"value" => _}}} = assigns) do
    ~H"""
    <p class="text-3xl font-bold tabular-nums">
      {format(@item.data["value"])}<span
        :if={@item.unit}
        class="text-base font-normal text-base-content/60"
      > {@item.unit}</span>
    </p>
    <.history_spark item={@item} />
    """
  end

  defp body(%{item: %{kind: "status", data: %{"state" => _}}} = assigns) do
    ~H"""
    <div class="flex items-center gap-2 text-sm">
      <span class={["badge badge-sm", state_class(@item.data["state"])]}>
        {state_label(@item.data["state"])}
      </span>
      <span :if={is_binary(@item.data["text"])}>{text(@item.data["text"])}</span>
    </div>
    """
  end

  defp body(%{item: %{kind: "key_values", data: %{"pairs" => pairs}}} = assigns)
       when is_list(pairs) do
    assigns = assign(assigns, :pairs, pairs |> Enum.take(100) |> Enum.filter(&pair?/1))

    ~H"""
    <dl class="grid grid-cols-[max-content_1fr] gap-x-4 gap-y-1 text-xs max-h-64 overflow-auto">
      <%= for [k, v] <- @pairs do %>
        <dt class="text-base-content/60">{text(k)}</dt>
        <dd class="font-mono break-all">{text(v)}</dd>
      <% end %>
    </dl>
    """
  end

  defp body(%{item: %{kind: "table", data: %{"rows" => rows} = data}} = assigns)
       when is_list(rows) do
    assigns =
      assign(assigns,
        columns: data |> Map.get("columns") |> list() |> Enum.take(8),
        rows: rows |> Enum.take(50) |> Enum.filter(&is_list/1)
      )

    ~H"""
    <div class="overflow-x-auto max-h-72">
      <table class="table table-xs">
        <thead :if={@columns != []}>
          <tr><th :for={c <- @columns}>{text(c)}</th></tr>
        </thead>
        <tbody>
          <tr :if={@rows == []}>
            <td colspan={max(length(@columns), 1)} class="text-base-content/50">
              {gettext("Nothing yet")}
            </td>
          </tr>
          <tr :for={row <- @rows}>
            <td :for={cell <- Enum.take(row, 8)} class="break-all">{text(cell)}</td>
          </tr>
        </tbody>
      </table>
    </div>
    """
  end

  defp body(%{item: %{kind: "series", data: %{"points" => points}}} = assigns)
       when is_list(points) do
    points =
      points
      |> Enum.take(-120)
      |> Enum.filter(&match?([_, v] when is_number(v) and abs(v) <= @max_number, &1))

    assigns =
      assign(assigns,
        points: points,
        total: points |> Enum.map(&List.last/1) |> Enum.sum(),
        bars: bars(points)
      )

    ~H"""
    <div class="flex flex-col gap-1">
      <p class="text-2xl font-bold tabular-nums">
        {format(@total)}<span :if={@item.unit} class="text-sm font-normal text-base-content/60"> {@item.unit}</span>
      </p>
      <svg
        :if={@bars != []}
        viewBox={"0 0 #{length(@bars) * 6} 40"}
        preserveAspectRatio="none"
        class="w-full h-12 text-primary"
        role="img"
        aria-label={@item.title}
      >
        <rect
          :for={{h, i} <- Enum.with_index(@bars)}
          x={i * 6}
          y={40 - h}
          width="5"
          height={h}
          fill="currentColor"
        >
          <title>{text(Enum.at(@points, i) |> List.first())}: {format(Enum.at(@points, i) |> List.last())}</title>
        </rect>
      </svg>
      <p :if={@points != []} class="text-xs text-base-content/50">
        {text(@points |> List.first() |> List.first())} – {text(@points |> List.last() |> List.first())}
      </p>
    </div>
    """
  end

  defp body(assigns) do
    ~H"""
    <p class="text-xs text-base-content/60">
      {gettext("A %{kind} item this console can't show yet.", kind: text(@item.kind))}
    </p>
    """
  end

  # Items grouped by the source the site named (core first), keeping their order.
  defp groups(items) do
    items
    |> Enum.group_by(&(&1.source || "other"))
    |> Enum.sort_by(fn {source, list} -> {source != "core", list |> hd() |> Map.get(:key)} end)
  end

  @doc false
  # Bar heights 0–38 for the SVG; negative values draw as 0. Values are bounded by
  # @max_number before they get here, so nothing overflows.
  def bars([]), do: []

  def bars(points) do
    # Above 0 whenever a bar is drawn at all (`v > 0`).
    max = points |> Enum.map(&List.last/1) |> Enum.max()

    Enum.map(points, fn [_, v] ->
      if v > 0, do: max(round(v / max * 38), 2), else: 0
    end)
  end

  # A pair whose value is nil is shown as "—" (a site's "unknown"), not dropped.
  defp pair?([k, v])
       when is_binary(k) and (is_binary(v) or is_number(v) or is_boolean(v) or is_nil(v)),
       do: true

  defp pair?(_), do: false

  defp list(l) when is_list(l), do: l
  defp list(_), do: []

  @doc false
  def text(v) when is_binary(v), do: String.slice(v, 0, 200)
  def text(v) when is_number(v), do: format(v)
  def text(v) when is_boolean(v), do: to_string(v)
  def text(nil), do: "—"
  def text(_), do: "…"

  @doc false
  def format(v) when is_number(v) and abs(v) > @max_number, do: "…"

  def format(v) when is_integer(v) and abs(v) >= 1000 do
    v
    |> Integer.to_string()
    |> String.reverse()
    |> String.replace(~r/(\d{3})(?=\d)/, "\\1 ")
    |> String.reverse()
  end

  # A whole float reads as the integer it is: history keeps every number as a float, and a
  # chart's axis should read as the card does.
  def format(v) when is_float(v) and trunc(v) == v, do: v |> trunc() |> format()

  # Two decimals would show 0.004 as 0.00: a small one keeps its two leading digits.
  def format(v) when is_float(v) and abs(v) < 0.01 do
    {sign, v} = if v < 0, do: {"-", -v}, else: {"", v}
    decimals = min(1 - floor(:math.log10(v)), 12)
    sign <> :erlang.float_to_binary(v, decimals: decimals)
  end

  def format(v) when is_float(v) and abs(v) >= 1000 do
    [whole, decimals] = v |> :erlang.float_to_binary(decimals: 2) |> String.split(".")
    format(String.to_integer(whole)) <> "." <> decimals
  end

  def format(v) when is_float(v), do: :erlang.float_to_binary(v, decimals: 2)
  def format(v) when is_number(v), do: to_string(v)
  def format(v), do: text(v)

  defp border("error"), do: "border-error"
  defp border("warning"), do: "border-warning"
  defp border(_), do: "border-base-300"

  defp state_class("ok"), do: "badge-success"
  defp state_class("warning"), do: "badge-warning"
  defp state_class("error"), do: "badge-error"
  defp state_class(_), do: "badge-ghost"

  defp state_label("ok"), do: gettext("OK")
  defp state_label("warning"), do: gettext("Warning")
  defp state_label("error"), do: gettext("Error")
  defp state_label(_), do: gettext("Unknown")

  # When it was collected, on hover: the status line at the top says how fresh the page is.
  defp updated_title(%DateTime{} = at, zone),
    do: gettext("Updated %{at}", at: Components.exact_time(at, zone))

  defp updated_title(_at, _zone), do: nil

  defp slug(key), do: String.replace(key, ~r/[^a-zA-Z0-9_-]/, "-")

  attr(:item, :map, required: true)

  @doc """
  A stat's last day as a sparkline (when the console has kept any history of it: a flat
  line for a number that hasn't changed), which opens its history chart.
  """
  def history_spark(%{item: %{history: [_, _ | _]}} = assigns) do
    ~H"""
    <button
      type="button"
      class="block w-full text-primary/70 hover:text-primary cursor-pointer"
      phx-click="history"
      phx-value-key={@item.key}
      title={gettext("History")}
      id={"spark-#{slug(@item.key)}"}
    >
      <.sparkline values={@item.history} height={32} aria_label={gettext("Last 24 hours")} />
    </button>
    """
  end

  def history_spark(assigns), do: ~H""
end
