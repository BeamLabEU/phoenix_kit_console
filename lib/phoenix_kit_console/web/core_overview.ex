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

  import PhoenixKitWeb.Components.Core.Icon, only: [icon: 1]

  alias PhoenixKitConsole.Web.Components

  import PhoenixKitConsole.Web.ItemCards,
    only: [item_cards: 1, format: 1, history_spark: 1, text: 1]

  @tiles ~w(core.failed_jobs core.users core.job_queues core.migrations)
  @versions "core.versions"
  @site_details "core.site"

  attr(:items, :list, required: true, doc: "the site's core items (`PhoenixKitConsole.Items`)")
  attr(:now, :any, required: true)
  attr(:zone, :string, default: nil)
  attr(:site, :map, required: true)

  def core_overview(assigns) do
    by_key = Map.new(assigns.items, &{&1.key, &1})

    assigns =
      assign(assigns,
        tiles: for(key <- @tiles, item = by_key[key], do: item),
        versions: by_key[@versions],
        details: by_key[@site_details],
        others: Enum.reject(assigns.items, &(&1.key in [@versions, @site_details | @tiles]))
      )

    ~H"""
    <div class="space-y-6" id="core-overview">
      <.details :if={@details} item={@details} site={@site} zone={@zone} />

      <div :if={@tiles != []} class="grid grid-cols-2 gap-4 xl:grid-cols-4" id="core-tiles">
        <.tile :for={item <- @tiles} item={item} now={@now} zone={@zone} />
      </div>

      <.versions :if={@versions} item={@versions} now={@now} zone={@zone} />

      <.item_cards :if={@others != []} items={@others} now={@now} zone={@zone} />
    </div>
    """
  end

  attr(:item, :map, required: true)
  attr(:now, :any, required: true)
  attr(:zone, :string, default: nil)

  defp tile(assigns) do
    ~H"""
    <div
      class={[
        "rounded-xl border bg-base-100 p-4 flex flex-col gap-1 min-w-0",
        border(@item)
      ]}
      id={"tile-#{String.replace(@item.key, ".", "-")}"}
      data-attention={@item.attention}
      title={updated_title(@item, @zone)}
    >
      <p class="text-xs font-medium uppercase tracking-wide text-base-content/60 truncate" title={@item.description}>
        {tile_label(@item)}
      </p>
      <.tile_value item={@item} />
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
    <.history_spark item={@item} />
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
  attr(:zone, :string, default: nil)

  defp versions(assigns) do
    pairs =
      case assigns.item.data do
        %{"pairs" => pairs} when is_list(pairs) ->
          for [k, v] <- Enum.take(pairs, 200), is_binary(k), do: {k, text(v)}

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
    <div class="rounded-xl border border-base-300 bg-base-100" id="core-versions" title={updated_title(@item, @zone)}>
      <div class="flex items-center justify-between gap-3 border-b border-base-300 px-4 py-3">
        <h2 class="text-sm font-semibold">{gettext("Versions")}</h2>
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

  # The exact time, on hover: the status line at the top says how fresh the page is.
  defp updated_title(%{collected_at: %DateTime{} = at}, zone),
    do: gettext("Updated %{at}", at: Components.exact_time(at, zone))

  defp updated_title(_item, _zone), do: nil

  attr(:item, :map, required: true)
  attr(:site, :map, required: true)
  attr(:zone, :string, default: nil)

  # The site's own details, as a header: its logo (only an https link on its own address),
  # name, address, time zone and whether sign-up is open.
  defp details(assigns) do
    pairs =
      case assigns.item.data do
        %{"pairs" => pairs} when is_list(pairs) ->
          for [k, v] <- Enum.take(pairs, 20), is_binary(k), is_binary(v), into: %{}, do: {k, v}

        _ ->
          %{}
      end

    name = presence(pairs["name"]) || assigns.site.name || assigns.site.url

    assigns =
      assign(assigns,
        name: name,
        # The address the console recorded when it linked the site, never one the site
        # sends: a link here must not lead elsewhere.
        url: assigns.site.url,
        logo: safe_logo(pairs["logo_url"], assigns.site.url),
        time_zone: presence(pairs["time_zone"]),
        registration: pairs["registration"]
      )

    ~H"""
    <div
      class="flex items-center gap-4 rounded-xl border border-base-300 bg-base-100 p-4 min-w-0"
      id="core-site-details"
      title={updated_title(@item, @zone)}
    >
      <div class="flex h-14 w-14 shrink-0 items-center justify-center overflow-hidden rounded-lg bg-base-200">
        <img :if={@logo} src={@logo} alt="" class="max-h-full max-w-full object-contain" referrerpolicy="no-referrer" />
        <span :if={!@logo} class="text-xl font-bold text-base-content/50">
          {initial(@name)}
        </span>
      </div>
      <div class="min-w-0 flex-1">
        <p class="text-lg font-semibold truncate">{text(@name)}</p>
        <a href={@url} target="_blank" rel="noopener" class="text-sm text-base-content/60 link link-hover truncate block">
          {text(@url)}
        </a>
      </div>
      <div class="hidden sm:flex flex-wrap justify-end gap-2 text-xs">
        <span :if={@time_zone} class="badge badge-ghost gap-1">
          <.icon name="hero-clock" class="h-3.5 w-3.5" /> {text(@time_zone)}
        </span>
        <span :if={@registration == "open"} class="badge badge-ghost gap-1">
          <.icon name="hero-user-plus" class="h-3.5 w-3.5" /> {gettext("Sign-up open")}
        </span>
        <span :if={@registration == "closed"} class="badge badge-ghost gap-1">
          <.icon name="hero-lock-closed" class="h-3.5 w-3.5" /> {gettext("Sign-up closed")}
        </span>
      </div>
    </div>
    """
  end

  # The first letter or digit of the name, for a site without a logo.
  defp initial(name) do
    case Regex.run(~r/[\p{L}\p{N}]/u, to_string(name)) do
      [char] -> String.upcase(char)
      _ -> "?"
    end
  end

  defp presence(v) when is_binary(v) and v != "", do: v
  defp presence(_), do: nil

  # A logo is only loaded from the site itself, over https: the console never fetches an
  # address a site could point anywhere. No userinfo or backslash (a browser reads
  # `https://evil\\@site/` as evil's), the same host and port as the site's recorded address.
  @doc false
  def safe_logo(url, site_url) when is_binary(url) and is_binary(site_url) do
    with true <- byte_size(url) <= 2_000 and not String.contains?(url, ["\\", "@"]),
         %URI{scheme: "https", host: host, port: port, userinfo: nil} when is_binary(host) <-
           URI.parse(url),
         %URI{scheme: "https", host: site_host, port: ^port} when is_binary(site_host) <-
           URI.parse(site_url),
         true <- String.downcase(host) == String.downcase(site_host) do
      url
    else
      _ -> nil
    end
  end

  def safe_logo(_url, _site_url), do: nil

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
