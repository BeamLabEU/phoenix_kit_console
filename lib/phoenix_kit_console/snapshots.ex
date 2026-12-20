defmodule PhoenixKitConsole.Snapshots do
  @moduledoc """
  What sites share (phase 2): the manifest of a link's items and the latest snapshot of each.

  Called from a check-in the console accepted, inside its transaction:

    * `manifest` (when sent): stored on the link with its hash; the reply acknowledges the
      hash (`manifest_ack`) so the site stops sending it
    * `items`: each upserted as the site's latest snapshot; a tombstone deletes it
    * the site's `attention` becomes the worst attention of its snapshots, `ops_attention`
      the worst of its operational ones (for a level that sees operations only)

  Bounded: at most #{100} items and #{200} manifest entries a check-in, at most #{200} items
  kept per site (a new key past that is dropped), a key at most 120 characters, a body at most
  64 KB; NUL characters (which PostgreSQL text refuses) are removed from every string kept
  outside the JSON body. Unknown kinds are stored as they came (the page shows
  a plain card); nothing is rendered through code the site supplies.

  Items the manifest marks `personal_data` are always stored encrypted (`enc:v1`); when the
  console has no encryption key such an item is not stored at all (its card says so). Others
  are stored plainly unless `config :phoenix_kit_console, encrypt_snapshots: true` (the
  operator's choice). Whether an item is personal is read from the stored manifest, so a site
  that later sends a manifest saying otherwise changes it only from then on.
  """

  import Ecto.Query

  alias PhoenixKit.Integrations.Encryption
  alias PhoenixKitConsole.Schemas.{Site, SiteLink, Snapshot}

  @max_items 100
  @max_manifest 200
  @max_per_site 200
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
    ops = ops_keys(link.manifest)
    known = MapSet.new(keys_of(link.site_uuid))
    {tombstones, values} = body |> Map.get("items") |> items()

    # Tombstones first and outside the cap: the site forgets one only once it is acknowledged.
    Enum.each(tombstones, fn {key, _} -> delete_item(link.site_uuid, key) end)
    known = Enum.reduce(tombstones, known, fn {key, _}, acc -> MapSet.delete(acc, key) end)

    _kept =
      Enum.reduce(values, MapSet.size(known), fn {key, item}, count ->
        keep(link.site_uuid, key, item, item_meta(key, personal, ops), known, count)
      end)

    refresh_attention(link.site_uuid)
    link
  end

  # Stores one value unless it is a new key past the per-site cap; returns the new count.
  defp keep(site_uuid, key, item, meta, known, count) do
    new? = not MapSet.member?(known, key)

    cond do
      new? and count >= @max_per_site ->
        count

      new? ->
        store_item(site_uuid, key, item, meta)
        count + 1

      true ->
        store_item(site_uuid, key, item, meta)
        count
    end
  end

  defp item_meta(key, personal, ops),
    do: %{personal?: key in personal, sensitivity: if(key in ops, do: "ops", else: "business")}

  # Never acknowledge a partial manifest. The agent would stop sending it and a
  # personal item beyond the cut would be treated as an ordinary value forever.
  # Roll back the whole check-in, including the chain advance, so it can be retried.
  defp store_manifest(_link, %{"manifest" => entries})
       when is_list(entries) and length(entries) > @max_manifest,
       do: repo().rollback(:manifest_too_large)

  defp store_manifest(link, %{"manifest" => manifest, "manifest_hash" => hash})
       when is_list(manifest) and is_binary(hash) and byte_size(hash) <= 64 do
    entries =
      manifest
      # The same key rule as values: a key a snapshot can't hold isn't declared at all.
      |> Enum.filter(&(is_map(&1) and is_binary(&1["key"]) and byte_size(&1["key"]) <= 120))
      |> Enum.map(&sanitize_entry/1)

    reports = for %{"kind" => "report", "key" => key} <- entries, do: key

    # A report no longer shared takes its kept answer with it (reports send no tombstones).
    repo().delete_all(
      from(s in Snapshot,
        where:
          s.site_uuid == ^link.site_uuid and s.kind == "report" and s.item_key not in ^reports
      )
    )

    # A value kept as operational stays so only while the manifest says so: one withdrawn,
    # or now marked business, is hidden from a level that sees operations only at once, not
    # when its snapshot expires. (Never the other way: a value collected as business turns
    # operational with the next one the site sends.)
    ops = ops_keys(entries)

    repo().update_all(
      from(s in Snapshot,
        where: s.site_uuid == ^link.site_uuid and s.sensitivity == "ops",
        where: s.item_key not in ^ops
      ),
      set: [sensitivity: "business"]
    )

    link
    |> Ecto.Changeset.change(manifest: entries, manifest_hash: clean(hash, 64))
    |> repo().update!()
  end

  defp store_manifest(_link, %{"manifest" => _}), do: repo().rollback(:invalid_manifest)
  defp store_manifest(link, _body), do: link

  @entry_fields ~w(key kind title description unit measure every sensitivity personal_data source renderer)

  defp sanitize_entry(entry) do
    entry
    |> Map.take(@entry_fields)
    |> Map.new(fn
      {k, v} when is_binary(v) -> {k, clean(v, 300)}
      {k, v} when is_boolean(v) -> {k, v}
      {k, _} -> {k, nil}
    end)
  end

  defp personal_keys(manifest) do
    for %{"key" => key, "personal_data" => true} <- manifest || [], do: key
  end

  defp ops_keys(manifest) do
    for %{"key" => key, "sensitivity" => "ops"} <- manifest || [], do: key
  end

  # `{tombstones, values}`, each bounded.
  defp items(%{} = items) do
    {tombstones, values} =
      items
      |> Enum.filter(fn {k, v} ->
        is_binary(k) and byte_size(k) <= 120 and not String.contains?(k, <<0>>) and is_map(v)
      end)
      |> Enum.split_with(fn {_k, v} -> Map.get(v, "tombstone") == true end)

    {Enum.take(tombstones, @max_manifest), Enum.take(values, @max_items)}
  end

  defp items(_), do: {[], []}

  defp delete_item(site_uuid, key) do
    repo().delete_all(
      from(s in Snapshot, where: s.site_uuid == ^site_uuid and s.item_key == ^key)
    )
  end

  defp store_item(site_uuid, key, item, %{personal?: personal?, sensitivity: sensitivity}) do
    json = Jason.encode!(item)

    # Too large to keep: the card says so instead of silently showing nothing.
    {encoding, body, error} =
      if byte_size(json) <= @max_body,
        do: encode(json, personal?),
        else: {"json", nil, "not stored: larger than 64 KB"}

    now = DateTime.utc_now() |> DateTime.truncate(:second)

    repo().insert!(
      %Snapshot{
        site_uuid: site_uuid,
        item_key: key,
        kind: text(item["kind"]),
        encoding: encoding,
        body: body,
        attention: attention(item["attention"]),
        sensitivity: sensitivity,
        # A site's error message may itself contain personal data. When the
        # body is encrypted, read the message from there instead of copying it.
        error: error || if(encoding == "json", do: text(item["error"], 200)),
        collected_at: collected_at(item["at"]),
        inserted_at: now,
        updated_at: now
      },
      on_conflict:
        {:replace,
         [:kind, :encoding, :body, :attention, :sensitivity, :error, :collected_at, :updated_at]},
      conflict_target: [:site_uuid, :item_key]
    )
  end

  # `{encoding, body, error}`. Personal data never falls back to plain text: without an
  # encryption key it isn't stored, and the card says why. Other items asked to be encrypted
  # by the operator's setting do fall back, as the rest of PhoenixKit does.
  defp encode(json, personal?) do
    if personal? or Application.get_env(:phoenix_kit_console, :encrypt_snapshots, false) do
      case Encryption.encrypt_value(json) do
        "enc:v1:" <> _ = enc -> {"enc:v1", enc, nil}
        _plain when personal? -> {"json", nil, "not stored: this console has no encryption key"}
        _plain -> {"json", json, nil}
      end
    else
      {"json", json, nil}
    end
  end

  @max_report 256 * 1024

  @doc """
  Keeps the last answer `link`'s site gave to its report `key` for the default period, so
  the report shows at once (marked with its time) while the site isn't connected. Stored as
  the report's snapshot (kind `"report"`, encrypted like any item when the manifest or the
  operator asks), only for a key the manifest declares as a report.
  """
  @spec store_report(SiteLink.t(), String.t(), map()) :: :ok
  def store_report(%SiteLink{uuid: uuid}, key, %{} = data) when is_binary(key) do
    json = Jason.encode!(%{"kind" => "report", "data" => data})

    if byte_size(json) <= @max_report and PhoenixKitConsole.enabled?() do
      repo().transaction(fn -> store_report_locked(uuid, key, json) end)
    end

    :ok
  end

  # The page's copy can predate an unlink or a change to what is shared.
  # Serialize with both, including changes to the report's privacy settings.
  defp store_report_locked(uuid, key, json) do
    query =
      from(l in SiteLink, where: l.uuid == ^uuid and l.status == "active", lock: "FOR UPDATE")

    with %SiteLink{} = link <- repo().one(query),
         %{} = entry <- Enum.find(link.manifest, &(&1["key"] == key and &1["kind"] == "report")),
         keys = keys_of(link.site_uuid),
         true <- length(keys) < @max_per_site or key in keys do
      save_report(link.site_uuid, key, entry, json)
    end
  end

  defp save_report(site_uuid, key, entry, json) do
    sensitivity = if entry["sensitivity"] == "ops", do: "ops", else: "business"

    with {encoding, body, nil} <- encode(json, entry["personal_data"] == true) do
      now = DateTime.utc_now() |> DateTime.truncate(:second)

      repo().insert!(
        %Snapshot{
          site_uuid: site_uuid,
          item_key: key,
          kind: "report",
          encoding: encoding,
          body: body,
          sensitivity: sensitivity,
          collected_at: now,
          inserted_at: now,
          updated_at: now
        },
        on_conflict:
          {:replace,
           [
             :kind,
             :encoding,
             :body,
             :attention,
             :error,
             :sensitivity,
             :collected_at,
             :updated_at
           ]},
        conflict_target: [:site_uuid, :item_key]
      )
    end
  end

  @doc "The kept answer of `site_uuid`'s report `key`: `{data, at}` or nil."
  @spec report(String.t(), String.t()) :: {map(), DateTime.t()} | nil
  def report(site_uuid, key) do
    with %Snapshot{} = snap <-
           repo().one(
             from(s in Snapshot,
               where: s.site_uuid == ^site_uuid and s.item_key == ^key and s.kind == "report"
             )
           ),
         {:ok, %{"data" => %{} = data}} <- decode(snap) do
      {data, snap.collected_at}
    else
      _ -> nil
    end
  end

  defp keys_of(site_uuid),
    do: repo().all(from(s in Snapshot, where: s.site_uuid == ^site_uuid, select: s.item_key))

  @doc false
  # A string as the console keeps it outside a JSON body: at most `max` characters, no NUL.
  # Counted in code points, as varchar(n) counts: a grapheme can hold several.
  def clean(v, max) when is_binary(v) do
    if String.valid?(v) do
      v |> String.replace(<<0>>, "") |> String.codepoints() |> Enum.take(max) |> Enum.join()
    end
  end

  def clean(_, _), do: nil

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
    rows =
      from(s in Snapshot,
        where: s.site_uuid == ^site_uuid and not is_nil(s.attention),
        group_by: [s.attention, s.sensitivity],
        select: {s.attention, s.sensitivity}
      )
      |> repo().all()

    repo().update_all(from(s in Site, where: s.uuid == ^site_uuid),
      set: [
        attention: worst(Enum.map(rows, &elem(&1, 0))),
        ops_attention: worst(for {a, "ops"} <- rows, do: a)
      ]
    )
  end

  defp worst(attentions) do
    worst = Enum.max_by(attentions, &Map.get(@attention_rank, &1, -1), fn -> nil end)
    if worst in Map.keys(@attention_rank), do: worst
  end

  defp attention(a) when a in ["ok", "warning", "error"], do: a
  defp attention(_), do: nil

  # Within 2000–2200: PostgreSQL's timestamp range is far wider, but a site's clock isn't.
  defp collected_at(ts) when is_integer(ts) and ts > 946_684_800 and ts < 7_258_118_400 do
    case DateTime.from_unix(ts) do
      {:ok, dt} -> DateTime.truncate(dt, :second)
      _ -> nil
    end
  end

  defp collected_at(_), do: nil

  defp text(v, max), do: clean(v, max)

  defp text(v), do: text(v, 20) || "unknown"

  defp repo, do: PhoenixKit.RepoHelper.repo()
end
