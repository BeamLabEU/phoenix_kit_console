defmodule PhoenixKitConsole.Items do
  @moduledoc """
  What the console shows of a site's shared items: its snapshots joined with the link's
  manifest, filtered by what the viewer may see.

  Each entry is a map: `key`, `kind`, `title`, `description`, `unit`, `source`,
  `sensitivity`, `attention`, `error`, `collected_at` and `data` (the item's `"data"` as the
  site sent it, or `nil`). Business items are left out unless `business: true`; an item
  whose manifest entry is missing counts as business (the safe side).
  """

  use Gettext, backend: PhoenixKitConsole.Gettext

  alias PhoenixKitConsole.Schemas.{Site, SiteLink}
  alias PhoenixKitConsole.Snapshots

  @doc "The items to show for `site`, in manifest order (then by key)."
  @spec for_site(Site.t(), SiteLink.t() | nil, keyword()) :: [map()]
  def for_site(%Site{} = site, link, opts \\ []) do
    business? = Keyword.get(opts, :business, false)
    manifest = manifest(link)
    order = manifest |> Enum.with_index() |> Map.new(fn {%{"key" => k}, i} -> {k, i} end)
    by_key = Map.new(manifest, &{&1["key"], &1})

    site.uuid
    |> Snapshots.for_site()
    |> Enum.reject(&(&1.kind == "report"))
    |> Enum.map(&entry(&1, Map.get(by_key, &1.item_key)))
    |> Enum.filter(&(business? or &1.sensitivity == "ops"))
    |> Enum.sort_by(&{Map.get(order, &1.key, 10_000), &1.key})
  end

  @doc """
  The reports `link`'s site shares (manifest entries of kind `"report"`): `[%{key, title,
  description, source, renderer, sensitivity}]`. Business ones only with `business: true`.
  """
  @spec reports(SiteLink.t() | nil, keyword()) :: [map()]
  def reports(link, opts \\ []) do
    business? = Keyword.get(opts, :business, false)

    # The host application shares no reports: its tab is always its cards.
    for %{"kind" => "report"} = m <- manifest(link),
        m["source"] != "app",
        sensitivity = if(m["sensitivity"] == "ops", do: "ops", else: "business"),
        business? or sensitivity == "ops" do
      %{
        key: m["key"],
        title: m["title"] || m["key"],
        description: m["description"],
        source: m["source"],
        renderer: m["renderer"],
        sensitivity: sensitivity
      }
    end
  end

  @doc """
  The sources (modules) other than core that share something `link`'s site lets the viewer
  see, in manifest order: each gets its own tab on the site's page (and in its URL, so only
  plain names, `[a-z0-9_]`, count).
  """
  @spec sources(SiteLink.t() | nil, keyword()) :: [String.t()]
  def sources(link, opts \\ []) do
    business? = Keyword.get(opts, :business, false)

    for m <- manifest(link),
        is_binary(m["source"]) and m["source"] != "core" and m["source"] =~ ~r/^[a-z0-9_]{1,60}$/,
        business? or m["sensitivity"] == "ops",
        uniq: true,
        do: m["source"]
  end

  @doc "A source's name for people: `core` is PhoenixKit, `web_analytics` Web Analytics."
  @spec source_label(String.t() | nil) :: String.t()
  def source_label("core"), do: "PhoenixKit"
  # The host application's own items (`config :phoenix_kit, console_items:` on the site).
  def source_label("app"), do: gettext("Custom")

  def source_label(source) when is_binary(source) do
    source
    |> String.slice(0, 60)
    |> String.split("_")
    |> Enum.map_join(" ", &String.capitalize/1)
  end

  def source_label(_), do: "Other"

  @doc """
  Whether `site` needs attention (`"warning"` or `"error"`), for the site list: from all its
  items with `business: true`, from its operational items only otherwise.
  """
  @spec attention(Site.t(), keyword()) :: String.t() | nil
  def attention(%Site{} = site, opts \\ []) do
    a = if Keyword.get(opts, :business, false), do: site.attention, else: site.ops_attention
    if a in ["warning", "error"], do: a
  end

  defp manifest(%SiteLink{manifest: m}) when is_list(m), do: Enum.filter(m, &is_binary(&1["key"]))
  defp manifest(_), do: []

  defp entry(snapshot, meta) do
    meta = meta || %{}

    item =
      case Snapshots.decode(snapshot) do
        {:ok, item} -> item
        _ -> %{}
      end

    %{
      key: snapshot.item_key,
      kind: snapshot.kind,
      title: meta["title"] || snapshot.item_key,
      description: meta["description"],
      unit: meta["unit"],
      source: meta["source"],
      # Operational only while both the stored value and the link's manifest say so: an
      # item whose manifest entry is missing counts as business.
      sensitivity:
        if(snapshot.sensitivity == "ops" and meta["sensitivity"] == "ops",
          do: "ops",
          else: "business"
        ),
      attention: snapshot.attention,
      notify: meta["notify"],
      error: snapshot.error || Snapshots.clean(item["error"], 200),
      collected_at: snapshot.collected_at,
      data: item["data"]
    }
  end
end
