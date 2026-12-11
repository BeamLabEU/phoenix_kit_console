defmodule PhoenixKitConsole.Web.CoreOverview do
  @moduledoc """
  A site's Overview: what PhoenixKit itself shares, laid out for a glance. Tiles across the
  top for the numbers and checks (failed jobs, users, job queues, migrations), then the
  versions: PhoenixKit, Elixir and Erlang/OTP, and every module with whether it is on.

  Core items this page doesn't know yet (a newer site) fall back to the generic cards;
  items the site doesn't share simply aren't there.
  """
  use Phoenix.Component
  use Gettext, backend: PhoenixKitConsole.Gettext

  import PhoenixKitConsole.Web.Components, only: [ago: 1]
  import PhoenixKitConsole.Web.ItemCards, only: [item_cards: 1, format: 1, text: 1]

  @tiles ~w(core.failed_jobs core.users core.job_queues core.migrations)
  @versions "core.versions"

  attr(:items, :list, required: true, doc: "the site's core items (`PhoenixKitConsole.Items`)")
  attr(:now, :any, required: true)

  def core_overview(assigns) do
    by_key = Map.new(assigns.items, &{&1.key, &1})

    assigns =
      assign(assigns,
        tiles: for(key <- @tiles, item = by_key[key], do: item),
        versions: by_key[@versions],
        others: Enum.reject(assigns.items, &(&1.key in [@versions | @tiles]))
      )

    ~H"""
    <div class="space-y-6" id="core-overview">
      <div :if={@tiles != []} class="grid grid-cols-2 gap-4 xl:grid-cols-4" id="core-tiles">
        <.tile :for={item <- @tiles} item={item} now={@now} />
      </div>

      <.versions :if={@versions} item={@versions} now={@now} />

      <.item_cards :if={@others != []} items={@others} now={@now} />
    </div>
    """
  end

  attr(:item, :map, required: true)
  attr(:now, :any, required: true)

  defp tile(assigns) do
    ~H"""
    <div
      class={[
        "rounded-xl border bg-base-100 p-4 flex flex-col gap-1 min-w-0",
        border(@item)
      ]}
      id={"tile-#{String.replace(@item.key, ".", "-")}"}
      data-attention={@item.attention}
    >
      <p class="text-xs font-medium uppercase tracking-wide text-base-content/60 truncate" title={@item.description}>
        {tile_label(@item)}
      </p>
      <.tile_value item={@item} />
      <p class="text-xs text-base-content/50 mt-auto">
        {gettext("Updated")} <.ago datetime={@item.collected_at} now={@now} />
      </p>
    </div>
    """
  end

  attr(:item, :map, required: true)

  defp tile_value(%{item: %{error: error}} = assigns) when is_binary(error) do
    ~H"""
    <p class="text-sm text-error">{gettext("Couldn't collect")}: {text(@item.error)}</p>
    """
  end

  defp tile_value(%{item: %{kind: "stat", data: %{"value" => _}}} = assigns) do
    ~H"""
    <p class="text-3xl font-bold tabular-nums leading-tight">
      {format(@item.data["value"])}<span :if={@item.unit} class="ml-1 text-sm font-normal text-base-content/50">{@item.unit}</span>
    </p>
    """
  end

  defp tile_value(%{item: %{kind: "status", data: %{"state" => state}}} = assigns) do
    assigns = assign(assigns, :state, state)

    ~H"""
    <div class="flex items-center gap-2 min-w-0">
      <span class={["inline-block h-2.5 w-2.5 shrink-0 rounded-full", dot(@state)]}></span>
      <p class={["text-lg font-semibold leading-tight", tone(@state)]}>{state_word(@state)}</p>
    </div>
    <p :if={is_binary(@item.data["text"])} class="text-xs text-base-content/70 truncate" title={@item.data["text"]}>
      {text(@item.data["text"])}
    </p>
    """
  end

  defp tile_value(assigns) do
    ~H"""
    <p class="text-3xl font-bold text-base-content/40">—</p>
    """
  end

  attr(:item, :map, required: true)
  attr(:now, :any, required: true)

  defp versions(assigns) do
    pairs =
      case assigns.item.data do
        %{"pairs" => pairs} when is_list(pairs) ->
          for [k, v] <- Enum.take(pairs, 200), is_binary(k), do: {k, to_string(v)}

        _ ->
          []
      end

    {runtime, modules} =
      Enum.split_with(pairs, fn {k, _} -> k in ["PhoenixKit", "Elixir", "Erlang/OTP"] end)

    modules =
      modules
      |> Enum.map(fn {name, v} ->
        off? = String.ends_with?(v, " (off)")
        %{name: name, version: String.replace_suffix(v, " (off)", ""), on?: not off?}
      end)
      |> Enum.sort_by(&{not &1.on?, String.downcase(&1.name)})

    assigns =
      assign(assigns, runtime: runtime, modules: modules, on: Enum.count(modules, & &1.on?))

    ~H"""
    <div class="rounded-xl border border-base-300 bg-base-100" id="core-versions">
      <div class="flex items-center justify-between gap-3 border-b border-base-300 px-4 py-3">
        <h2 class="text-sm font-semibold">{gettext("Versions")}</h2>
        <span class="text-xs text-base-content/50">
          {gettext("Updated")} <.ago datetime={@item.collected_at} now={@now} />
        </span>
      </div>

      <div class="grid grid-cols-3 divide-x divide-base-300 border-b border-base-300">
        <div :for={{name, version} <- @runtime} class="px-4 py-3 min-w-0">
          <p class="text-xs uppercase tracking-wide text-base-content/60">{text(name)}</p>
          <p class="text-xl font-semibold font-mono truncate">{text(version)}</p>
        </div>
      </div>

      <div :if={@modules != []} class="px-4 py-3 space-y-2">
        <p class="text-xs text-base-content/60">
          {gettext("Modules: %{on} on, %{off} off", on: @on, off: length(@modules) - @on)}
        </p>
        <div class="grid gap-x-6 gap-y-1 sm:grid-cols-2 xl:grid-cols-3">
          <div
            :for={m <- @modules}
            class={["flex items-center justify-between gap-2 text-sm min-w-0", not m.on? && "text-base-content/50"]}
          >
            <span class="flex items-center gap-2 min-w-0">
              <span class={["inline-block h-2 w-2 shrink-0 rounded-full", if(m.on?, do: "bg-success", else: "bg-base-300")]}></span>
              <span class="truncate">{text(m.name)}</span>
            </span>
            <span class="font-mono text-xs shrink-0">{text(m.version)}</span>
          </div>
        </div>
      </div>
    </div>
    """
  end

  defp tile_label(%{key: "core.failed_jobs"}), do: gettext("Failed jobs, 24 h")
  defp tile_label(%{key: "core.users"}), do: gettext("Users")
  defp tile_label(%{key: "core.job_queues"}), do: gettext("Job queues")
  defp tile_label(%{key: "core.migrations"}), do: gettext("Migrations")
  defp tile_label(item), do: item.title

  defp border(%{attention: "error"}), do: "border-error/50"
  defp border(%{attention: "warning"}), do: "border-warning/60"
  defp border(_), do: "border-base-300"

  defp dot("ok"), do: "bg-success"
  defp dot("warning"), do: "bg-warning"
  defp dot("error"), do: "bg-error"
  defp dot(_), do: "bg-base-300"

  defp tone("ok"), do: "text-success"
  defp tone("warning"), do: "text-warning"
  defp tone("error"), do: "text-error"
  defp tone(_), do: "text-base-content/60"

  defp state_word("ok"), do: gettext("OK")
  defp state_word("warning"), do: gettext("Warning")
  defp state_word("error"), do: gettext("Problem")
  defp state_word(_), do: gettext("Unknown")
end
