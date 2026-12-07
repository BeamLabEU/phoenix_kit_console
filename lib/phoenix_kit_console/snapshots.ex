defmodule PhoenixKitConsole.Snapshots do
  @moduledoc """
  What sites share (phase 2): the manifest of a link's items and the latest snapshot of each.

  Called from a check-in the console accepted, inside its transaction:

    * `manifest` (when sent): stored on the link with its hash; the reply acknowledges the
      hash (`manifest_ack`) so the site stops sending it
    * `items`: each upserted as the site's latest snapshot; a tombstone deletes it
    * the site's `attention` becomes the worst attention of its snapshots

  Bounded: at most #{100} items and #{200} manifest entries a check-in, a key at most 120
  characters, a body at most 64 KB. Unknown kinds are stored as they came (the page shows
  a plain card); nothing is rendered through code the site supplies.

  Items the manifest marks `personal_data` are always stored encrypted (`enc:v1`); others
  plainly unless `config :phoenix_kit_console, encrypt_snapshots: true` (the operator's
  choice).
  """

  import Ecto.Query

  alias PhoenixKit.Integrations.Encryption
  alias PhoenixKitConsole.Schemas.{Site, SiteLink, Snapshot}

  @max_items 100
  @max_manifest 200
  @max_body 64 * 1024
  @attention_rank %{"ok" => 0, "warning" => 1, "error" => 2}

  @doc """
  Stores what a check-in carried for `link`. Returns the link (with its manifest updated
  when one was sent).
  """
  @spec store(SiteLink.t(), map()) :: SiteLink.t()
  def store(%SiteLink{} = link, %{} = body) do
    link = store_manifest(link, body)
    personal = personal_keys(link.manifest)

    body
    |> Map.get("items")
    |> items()
    |> Enum.each(fn {key, item} -> store_item(link.site_uuid, key, item, key in personal) end)

    refresh_attention(link.site_uuid)
    link
  end

  defp store_manifest(link, %{"manifest" => manifest, "manifest_hash" => hash})
       when is_list(manifest) and is_binary(hash) and byte_size(hash) <= 64 do
    entries =
      manifest
      |> Enum.take(@max_manifest)
      |> Enum.filter(&(is_map(&1) and is_binary(&1["key"])))
      |> Enum.map(&sanitize_entry/1)

    link
    |> Ecto.Changeset.change(manifest: entries, manifest_hash: hash)
    |> repo().update!()
  end

  defp store_manifest(link, _body), do: link

  @entry_fields ~w(key kind title description unit measure every sensitivity personal_data source)

  defp sanitize_entry(entry) do
    entry
    |> Map.take(@entry_fields)
    |> Map.new(fn
      {k, v} when is_binary(v) -> {k, String.slice(v, 0, 300)}
      {k, v} when is_boolean(v) -> {k, v}
      {k, _} -> {k, nil}
    end)
  end

  defp personal_keys(manifest) do
    for %{"key" => key, "personal_data" => true} <- manifest || [], do: key
  end

  defp items(%{} = items) do
    items
    |> Enum.filter(fn {k, v} -> is_binary(k) and byte_size(k) <= 120 and is_map(v) end)
    |> Enum.take(@max_items)
  end

  defp items(_), do: []

  defp store_item(site_uuid, key, %{"tombstone" => true}, _personal?) do
    repo().delete_all(
      from(s in Snapshot, where: s.site_uuid == ^site_uuid and s.item_key == ^key)
    )
  end

  defp store_item(site_uuid, key, item, personal?) do
    json = Jason.encode!(item)

    if byte_size(json) <= @max_body do
      {encoding, body} = encode(json, personal?)
      now = DateTime.utc_now() |> DateTime.truncate(:second)

      repo().insert!(
        %Snapshot{
          site_uuid: site_uuid,
          item_key: key,
          kind: text(item["kind"]),
          encoding: encoding,
          body: body,
          attention: attention(item["attention"]),
          error: text(item["error"], 200),
          collected_at: collected_at(item["at"]),
          inserted_at: now,
          updated_at: now
        },
        on_conflict:
          {:replace, [:kind, :encoding, :body, :attention, :error, :collected_at, :updated_at]},
        conflict_target: [:site_uuid, :item_key]
      )
    end
  end

  defp encode(json, personal?) do
    if personal? or Application.get_env(:phoenix_kit_console, :encrypt_snapshots, false) do
      case Encryption.encrypt_value(json) do
        "enc:v1:" <> _ = enc -> {"enc:v1", enc}
        _plain -> {"json", json}
      end
    else
      {"json", json}
    end
  end

  @doc "The item map stored in a snapshot (`{:error, :unreadable}` when it can't be read)."
  @spec decode(Snapshot.t()) :: {:ok, map()} | {:error, :unreadable}
  def decode(%Snapshot{encoding: "enc:v1", body: body}) do
    with {:ok, json} when is_binary(json) <- Encryption.decrypt_value(body),
         {:ok, %{} = map} <- Jason.decode(json) do
      {:ok, map}
    else
      _ -> {:error, :unreadable}
    end
  end

  def decode(%Snapshot{body: body}) do
    case Jason.decode(body || "") do
      {:ok, %{} = map} -> {:ok, map}
      _ -> {:error, :unreadable}
    end
  end

  @doc "The snapshots of a site, by item key."
  @spec for_site(String.t()) :: [Snapshot.t()]
  def for_site(site_uuid),
    do: repo().all(from(s in Snapshot, where: s.site_uuid == ^site_uuid, order_by: s.item_key))

  @doc "Deletes every snapshot of a site (unlink, purge)."
  @spec delete_for_site(String.t()) :: non_neg_integer()
  def delete_for_site(site_uuid) do
    {n, _} = repo().delete_all(from(s in Snapshot, where: s.site_uuid == ^site_uuid))
    refresh_attention(site_uuid)
    n
  end

  @doc """
  Deletes snapshots not updated for the retention period (30 days by default): an item a
  site stopped sending without a tombstone, a site that went quiet.
  """
  @spec prune() :: non_neg_integer()
  def prune do
    days = Application.get_env(:phoenix_kit_console, :snapshot_retention_days, 30)
    cutoff = DateTime.utc_now() |> DateTime.add(-days * 86_400) |> DateTime.truncate(:second)

    {n, rows} =
      repo().delete_all(from(s in Snapshot, where: s.updated_at < ^cutoff, select: s.site_uuid))

    rows |> Enum.uniq() |> Enum.each(&refresh_attention/1)
    n
  end

  @doc false
  def refresh_attention(site_uuid) do
    worst =
      from(s in Snapshot, where: s.site_uuid == ^site_uuid, select: s.attention)
      |> repo().all()
      |> Enum.max_by(&Map.get(@attention_rank, &1, -1), fn -> nil end)

    worst = if worst in Map.keys(@attention_rank), do: worst

    repo().update_all(from(s in Site, where: s.uuid == ^site_uuid), set: [attention: worst])
  end

  defp attention(a) when a in ["ok", "warning", "error"], do: a
  defp attention(_), do: nil

  defp collected_at(ts) when is_integer(ts) do
    case DateTime.from_unix(ts) do
      {:ok, dt} -> DateTime.truncate(dt, :second)
      _ -> nil
    end
  end

  defp collected_at(_), do: nil

  defp text(v, max) when is_binary(v), do: String.slice(v, 0, max)
  defp text(_, _), do: nil

  defp text(v), do: text(v, 20) || "unknown"

  defp repo, do: PhoenixKit.RepoHelper.repo()
end
