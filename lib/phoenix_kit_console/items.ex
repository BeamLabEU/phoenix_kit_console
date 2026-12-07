defmodule PhoenixKitConsole.Items do
  @moduledoc """
  What the console shows of a site's shared items: its snapshots joined with the link's
  manifest, filtered by what the viewer may see.

  Each entry is a map: `key`, `kind`, `title`, `description`, `unit`, `source`,
  `sensitivity`, `attention`, `error`, `collected_at` and `data` (the item's `"data"` as the
  site sent it, or `nil`). Business items are left out unless `business: true`; an item
  whose manifest entry is missing counts as business (the safe side).
  """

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
    |> Enum.map(&entry(&1, Map.get(by_key, &1.item_key)))
    |> Enum.filter(&(business? or &1.sensitivity == "ops"))
    |> Enum.sort_by(&{Map.get(order, &1.key, 10_000), &1.key})
  end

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

    data =
      case Snapshots.decode(snapshot) do
        {:ok, %{"data" => data}} -> data
        _ -> nil
      end

    %{
      key: snapshot.item_key,
      kind: snapshot.kind,
      title: meta["title"] || snapshot.item_key,
      description: meta["description"],
      unit: meta["unit"],
      source: meta["source"],
      sensitivity: if(snapshot.sensitivity == "ops", do: "ops", else: "business"),
      attention: snapshot.attention,
      error: snapshot.error,
      collected_at: snapshot.collected_at,
      data: data
    }
  end
end
