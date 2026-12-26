defmodule PhoenixKitConsole.Alerts do
  @moduledoc """
  Alerts: the console tells the people of a site's organisation when something there needs
  attention, through PhoenixKit notifications (the type **Console → Site alerts**).

  ## What alerts

    * **An item the site marks `notify`** (`"error"` or `"warning"`) in its manifest: only
      a non-personal item read at every check-in, and at most `alert_items_per_site` (10)
      of them a site, by priority then key (the rest are stored as plain items). It is
      bad when its attention reaches that level.
    * **The console's own**, which need nothing from the site (`sweep/1`, every 5 minutes
      from `PhoenixKitConsole.PruneWorker`): `"console.stale"` when an active site has
      not checked in for max(3 delays, 10 minutes), and `"console.unreported:<key>"` when
      an online site has sent no successful reading of a notify item for as long (its
      collector keeps failing, or its manifest stopped arriving). Nothing fires until the
      console itself has been up for that long, or a deploy would mark every site stale.

  ## The state machine (item alerts)

  Readings come from accepted check-ins, decided on the console's clock. Only a
  successful reading counts: a collector that failed (the value carries `"error"`) is no
  observation, and feeds the "not reported" alert instead. Live-socket frames don't count.

  | state | bad reading | good reading |
  |---|---|---|
  | `ok` | `pending` | `ok` |
  | `pending` | `firing` (a new generation; notice "firing") | `ok` |
  | `firing` | `firing` (a notice the cooldown held back goes now) | `resolving` |
  | `resolving` | `firing` (no notice) | `ok` (notice "resolved", only if "firing" went this generation) |

  An opening notice within 15 minutes of the alert's last one (`alert_cooldown_seconds`) is
  held back: the alert shows at once, and its notice goes at the first reading after the
  cooldown while it is still firing. There are no reminders.

  ## Notices

  A transition writes its notice as an Oban job (`PhoenixKitConsole.AlertNotifyWorker`) in
  the same transaction, under the link's lock, unique per alert, generation and
  transition: a crash can't leave an alert firing with nobody told, and a retried
  check-in can't send twice. The job tells the owners and operators of the site's
  organisation (never viewers), minus those who muted the site, within the hourly caps
  (`Limits`); a notice over a cap is counted on the alert (`suppressed_count`), never
  queued. The text is the console's own; the only text of the site's in it is the item's
  title and the site's name, both cleaned (`clean_title/1`).

  ## Deletion

  Nothing here is deleted on a timer. An alert row goes with what it is about: its item
  (switched off, withdrawn from the manifest, no longer `notify`, tombstoned) and the
  site's data (an owner's revoke, a purge, the
  organisation retired). A site that unlinks itself keeps its data, and its alerts are
  closed (`unlinked`). Withdrawing never sends a "resolved" notice.

  Everything here runs inside the check-in's payload step under a savepoint (`safely/1`):
  an alert that fails to update is logged and the values are still stored.
  """
  use Gettext, backend: PhoenixKitConsole.Gettext

  import Ecto.Query

  require Logger

  alias PhoenixKitConsole.{AlertNotifyWorker, Limits, Snapshots}
  alias PhoenixKitConsole.Schemas.{Alert, AlertMute, Site, SiteLink}

  @rank %{"ok" => 0, "warning" => 1, "error" => 2}
  @priorities %{"high" => 0, "normal" => 1, "low" => 2}
  @stale_key "console.stale"
  @unreported "console.unreported:"
  @min_quiet 600

  @doc "The key of the console's \"site stopped checking in\" alert."
  @spec stale_key() :: String.t()
  def stale_key, do: @stale_key

  @doc "The key of the \"not reported\" alert of an item."
  @spec unreported_key(String.t()) :: String.t()
  def unreported_key(item_key), do: @unreported <> item_key

  @doc "How many notify items of one site count (`alert_items_per_site`, 10)."
  @spec items_per_site() :: pos_integer()
  def items_per_site, do: Limits.config(:alert_items_per_site, 10)

  @doc "The quiet before a held-back opening notice may go (`alert_cooldown_seconds`, 900)."
  @spec cooldown() :: pos_integer()
  def cooldown, do: Limits.config(:alert_cooldown_seconds, 900)

  # ── the manifest ───────────────────────────────────────────────────────

  @doc """
  The manifest entries (as stored, cleaned) that alert: `notify` is `"error"` or
  `"warning"`, the entry is no report, carries no personal data and is read every
  check-in, and is among the first `items_per_site/0` by priority then key. Returns
  `%{key => threshold}`.
  """
  @spec armed(list() | nil) :: %{String.t() => String.t()}
  def armed(manifest) do
    (manifest || [])
    |> Enum.filter(&armable?/1)
    |> Enum.sort_by(&{Map.get(@priorities, &1["priority"], 1), &1["key"]})
    |> Enum.take(items_per_site())
    |> Map.new(&{&1["key"], &1["notify"]})
  end

  # A key in the console's own namespace never alerts: it would share a row (and its caps)
  # with the console's alerts.
  defp armable?(%{"key" => key, "notify" => n} = entry)
       when is_binary(key) and n in ["error", "warning"] do
    # 140 bytes leaves room for the "not reported" row's prefix in `alert_key` (160).
    byte_size(key) <= 140 and not String.starts_with?(key, "console.") and
      entry["kind"] != "report" and
      entry["personal_data"] != true and entry["every"] in [nil, "check_in"]
  end

  defp armable?(_entry), do: false

  @doc """
  A manifest was stored for `link` (locked by the caller): rows of items that no longer
  alert go (with their "not reported" rows, and with no notice), the threshold of the
  others follows the manifest, and a newly armed item gets its row (so the "not reported"
  alert counts from now).
  """
  @spec sync(SiteLink.t(), list()) :: :ok
  def sync(%SiteLink{site_uuid: site_uuid} = link, manifest) do
    armed = armed(manifest)
    keys = Map.keys(armed)
    unreported = Enum.map(keys, &unreported_key/1)

    repo().delete_all(
      from(a in Alert,
        where: a.site_uuid == ^site_uuid and a.source == "item" and a.alert_key not in ^keys
      )
    )

    repo().delete_all(
      from(a in Alert,
        where: a.site_uuid == ^site_uuid and a.source == "console",
        where: like(a.alert_key, ^(@unreported <> "%")) and a.alert_key not in ^unreported
      )
    )

    Enum.each(armed, fn {key, threshold} -> ensure_row(link, key, threshold) end)
    :ok
  end

  defp ensure_row(link, key, threshold, source \\ "item") do
    now = now()

    repo().insert!(
      %Alert{
        site_uuid: link.site_uuid,
        link_uuid: link.uuid,
        alert_key: key,
        source: source,
        threshold: threshold,
        last_observed_at: now,
        inserted_at: now,
        updated_at: now
      },
      on_conflict: [set: [threshold: threshold, updated_at: now]],
      conflict_target: [:site_uuid, :alert_key]
    )

    alert = repo().get_by!(Alert, site_uuid: link.site_uuid, alert_key: key)
    relinked(alert, link)
  end

  # A new link (the site linked again) starts its alerts afresh.
  defp relinked(%Alert{link_uuid: uuid} = alert, %SiteLink{uuid: uuid}), do: alert

  defp relinked(alert, link) do
    alert
    |> Ecto.Changeset.change(
      Map.merge(reset_fields(), %{link_uuid: link.uuid, last_observed_at: now()})
    )
    |> repo().update!()
  end

  defp reset_fields do
    %{
      state: "ok",
      bad_count: 0,
      good_count: 0,
      opened_at: nil,
      confirmed_at: nil,
      pending_notice_after: nil
    }
  end

  # ── readings ───────────────────────────────────────────────────────────

  @doc """
  The values a check-in stored for `link` (locked by the caller): `[{key, item}]`. Each of
  an armed item moves its alert; a successful one also ends its "not reported" alert.
  """
  @spec observe(SiteLink.t(), [{String.t(), map()}], DateTime.t()) :: :ok
  def observe(%SiteLink{} = link, values, now \\ now()) do
    armed = armed(link.manifest)

    with true <- armed != %{} and alerts_enabled?(link.site_uuid) do
      for {key, item} <- values, threshold = armed[key], threshold != nil do
        observe_one(link, key, threshold, item, now)
      end
    end

    :ok
  end

  defp observe_one(link, key, threshold, item, now) do
    alert = link |> ensure_row(key, threshold) |> reopen()

    if not is_map(item) or item["error"] != nil or too_large?(item) do
      # A collector that failed, or a value too large to keep (its card says "not stored"):
      # no observation of the condition.
      alert |> Ecto.Changeset.change(last_attempt_at: now) |> repo().update!()
    else
      bad? = rank(item["attention"]) >= rank(threshold)
      {changes, notice} = step(alert, bad?, now)

      alert =
        alert
        |> Ecto.Changeset.change(
          Map.merge(changes, %{last_observed_at: now, last_attempt_at: now})
        )
        |> repo().update!()

      if notice, do: enqueue(alert, notice)
      reported(link, key, now)
    end
  end

  defp too_large?(item), do: byte_size(JSON.encode!(item)) > Limits.item()

  # A closed alert (the site unlinked itself, alerts were switched off) starts afresh.
  defp reopen(%Alert{state: "closed"} = alert),
    do: alert |> Ecto.Changeset.change(reset_fields()) |> repo().update!()

  defp reopen(alert), do: alert

  defp rank(attention), do: Map.get(@rank, attention, 0)

  @doc """
  One reading of `alert` (`bad?`) at `now`: `{changes, notice}`, the fields to write and
  the notice to send (`"firing"`, `"resolved"` or nil). Pure; the table in the moduledoc.
  """
  @spec step(Alert.t(), boolean(), DateTime.t()) :: {map(), String.t() | nil}
  def step(%Alert{state: state}, true, now) when state in ["ok", "closed"] do
    {%{state: "pending", bad_count: 1, good_count: 0, opened_at: now, close_reason: nil}, nil}
  end

  def step(%Alert{state: "pending"} = a, true, now) do
    generation = a.generation + 1

    changes = %{
      state: "firing",
      bad_count: a.bad_count + 1,
      good_count: 0,
      generation: generation,
      confirmed_at: now,
      closed_at: nil,
      close_reason: nil,
      suppressed_count: 0,
      incidents_total: a.incidents_total + 1
    }

    open_notice(a, changes, generation, now)
  end

  def step(%Alert{state: state} = a, true, now) when state in ["firing", "resolving"] do
    changes = %{state: "firing", bad_count: a.bad_count + 1, good_count: 0}

    if due?(a.pending_notice_after, now),
      do: {Map.merge(changes, sent(a.generation, now)), "firing"},
      else: {changes, nil}
  end

  def step(%Alert{state: "pending"}, false, _now),
    do: {%{state: "ok", bad_count: 0, good_count: 0, opened_at: nil}, nil}

  def step(%Alert{state: "firing"} = a, false, _now),
    do: {%{state: "resolving", good_count: a.good_count + 1}, nil}

  def step(%Alert{state: "resolving"} = a, false, now) do
    changes = %{
      state: "ok",
      bad_count: 0,
      good_count: 0,
      closed_at: now,
      close_reason: "resolved",
      pending_notice_after: nil
    }

    # "Resolved" only to people who were told it was firing.
    if a.notified_generation == a.generation, do: {changes, "resolved"}, else: {changes, nil}
  end

  def step(%Alert{}, false, _now), do: {%{bad_count: 0}, nil}

  # A new incident's notice: now, or held back while the last one is recent.
  defp open_notice(a, changes, generation, now) do
    held = a.notified_at && DateTime.diff(now, a.notified_at) < cooldown()

    if held,
      do: {Map.put(changes, :pending_notice_after, DateTime.add(a.notified_at, cooldown())), nil},
      else: {Map.merge(changes, sent(generation, now)), "firing"}
  end

  defp sent(generation, now),
    do: %{notified_at: now, notified_generation: generation, pending_notice_after: nil}

  defp due?(nil, _now), do: false
  defp due?(at, now), do: DateTime.compare(now, at) != :lt

  # A successful reading of `key`: its "not reported" alert ends.
  defp reported(link, key, now) do
    case repo().get_by(Alert, site_uuid: link.site_uuid, alert_key: unreported_key(key)) do
      %Alert{state: "firing"} = alert -> resolve_console(alert, "resolved", now)
      _ -> :ok
    end
  end

  @doc "An accepted check-in of `link` (locked by the caller): its \"stale\" alert ends."
  @spec checked_in(SiteLink.t()) :: :ok
  def checked_in(%SiteLink{} = link) do
    case repo().get_by(Alert, site_uuid: link.site_uuid, alert_key: @stale_key) do
      %Alert{state: "firing"} = alert ->
        resolve_console(alert, "resolved", now())
        # Its items weren't reported while it was silent, which "stopped checking in"
        # said already: their quiet time starts again now.
        repo().update_all(
          from(a in Alert, where: a.site_uuid == ^link.site_uuid and a.source == "item"),
          set: [last_observed_at: now()]
        )

      _ ->
        :ok
    end

    :ok
  end

  defp resolve_console(alert, reason, now) do
    notice = if alert.notified_generation == alert.generation, do: "resolved"

    alert =
      alert
      |> Ecto.Changeset.change(
        state: "ok",
        closed_at: now,
        close_reason: reason,
        pending_notice_after: nil
      )
      |> repo().update!()

    if notice, do: enqueue(alert, notice)
    :ok
  end

  # ── the console's own ──────────────────────────────────────────────────

  @doc """
  Raises the console's own alerts (stale sites, items not reported). Nothing while the
  console has been up for less than max(3 delays, 10 minutes) (`:uptime` in seconds
  overrides the node's, `:now` the clock, for tests).
  """
  @spec sweep(keyword()) :: :ok
  def sweep(opts \\ []) do
    now = Keyword.get(opts, :now, now())
    uptime = Keyword.get_lazy(opts, :uptime, &uptime/0)

    # A site that was silent while the console was down hasn't missed a check-in until
    # its quiet time has passed since the console came back.
    booted = DateTime.add(now, -uptime)

    if uptime >= quiet(PhoenixKitConsole.CheckIns.default_delay()) do
      Enum.each(candidates(now), &sweep_link_safely(&1, now, booted))
    end

    :ok
  rescue
    e ->
      Logger.warning("[PhoenixKitConsole] the alert sweep failed: #{inspect(e.__struct__)}")
      :ok
  end

  # One site's failure doesn't skip the others.
  defp sweep_link_safely(link_uuid, now, booted) do
    sweep_link(link_uuid, now, booted)
  rescue
    e ->
      Logger.warning(
        "[PhoenixKitConsole] the alert sweep of a link failed: #{inspect(e.__struct__)}"
      )

      :ok
  end

  defp uptime do
    {ms, _} = :erlang.statistics(:wall_clock)
    div(ms, 1000)
  end

  defp quiet(delay), do: max(3 * (delay || 60), @min_quiet)

  # Active links of active sites that alert, checked in at least once.
  defp candidates(_now) do
    repo().all(
      from(l in SiteLink,
        join: s in Site,
        on: s.uuid == l.site_uuid,
        where: l.status == "active" and s.status == "active" and s.alerts_enabled == true,
        where: not is_nil(l.last_check_in_at),
        select: l.uuid
      )
    )
  end

  defp sweep_link(link_uuid, now, booted) do
    repo().transaction(fn ->
      with %SiteLink{status: "active"} = link <-
             repo().one(from(l in SiteLink, where: l.uuid == ^link_uuid, lock: "FOR UPDATE")),
           do: sweep_locked(link, now, booted)
    end)
  end

  defp sweep_locked(link, now, booted) do
    quiet = quiet(link.last_delay)
    since = later(link.last_check_in_at, booted)

    cond do
      not alerts_enabled?(link.site_uuid) ->
        :ok

      DateTime.diff(now, since) > quiet ->
        fire_console(link, @stale_key, now, link.last_check_in_at)

      true ->
        sweep_items(link, quiet, now, booted)
    end
  end

  defp later(a, b), do: if(DateTime.compare(a, b) == :lt, do: b, else: a)

  # The site checks in: its "stopped checking in" ends even if its payloads keep failing
  # (`checked_in/1` runs in the payload step), its armed items get the rows a failed
  # `sync/2` left out, a held-back opening notice that is due goes (readings may have
  # stopped), and an item not reported for its quiet time raises "not reported".
  defp sweep_items(link, quiet, now, booted) do
    checked_in(link)
    armed = armed(link.manifest)

    rows =
      repo().all(
        from(a in Alert,
          where: a.site_uuid == ^link.site_uuid and a.source == "item",
          where: a.alert_key in ^Map.keys(armed)
        )
      )

    have = MapSet.new(rows, & &1.alert_key)
    for {key, threshold} <- armed, key not in have, do: ensure_row(link, key, threshold)

    Enum.each(rows, &send_due(&1, now))

    rows
    |> Enum.filter(
      &(&1.last_observed_at && DateTime.diff(now, later(&1.last_observed_at, booted)) > quiet)
    )
    |> Enum.each(&fire_console(link, unreported_key(&1.alert_key), now, &1.last_observed_at))
  end

  defp send_due(%Alert{state: state} = alert, now) when state in ["firing", "resolving"] do
    if due?(alert.pending_notice_after, now) do
      alert = alert |> Ecto.Changeset.change(sent(alert.generation, now)) |> repo().update!()
      enqueue(alert, "firing")
    end
  end

  defp send_due(_alert, _now), do: :ok

  defp fire_console(link, key, now, since) do
    alert = ensure_row(link, key, "error", "console")

    if alert.state != "firing" do
      generation = alert.generation + 1

      changes = %{
        state: "firing",
        generation: generation,
        opened_at: since,
        confirmed_at: now,
        closed_at: nil,
        close_reason: nil,
        suppressed_count: 0,
        incidents_total: alert.incidents_total + 1
      }

      {changes, notice} = open_notice(alert, changes, generation, now)
      alert = alert |> Ecto.Changeset.change(changes) |> repo().update!()
      if notice, do: enqueue(alert, notice)
    else
      if due?(alert.pending_notice_after, now) do
        alert = alert |> Ecto.Changeset.change(sent(alert.generation, now)) |> repo().update!()
        enqueue(alert, "firing")
      end
    end
  end

  # ── closing and deleting ───────────────────────────────────────────────

  @doc "Closes every alert of a site, with `reason` (`unlinked`, `disabled`). No notices."
  @spec close_site(String.t(), String.t()) :: :ok
  def close_site(site_uuid, reason) do
    repo().update_all(
      from(a in Alert, where: a.site_uuid == ^site_uuid and a.state != "closed"),
      set: [
        state: "closed",
        close_reason: reason,
        closed_at: now(),
        bad_count: 0,
        good_count: 0,
        pending_notice_after: nil,
        updated_at: now()
      ]
    )

    :ok
  end

  @doc "Deletes the alerts of `keys` of a site (their items went), with their \"not reported\" ones."
  @spec delete_keys(String.t(), [String.t()]) :: :ok
  def delete_keys(_site_uuid, []), do: :ok

  def delete_keys(site_uuid, keys) do
    unreported = Enum.map(keys, &unreported_key/1)

    repo().delete_all(
      from(a in Alert,
        where: a.site_uuid == ^site_uuid,
        where:
          (a.source == "item" and a.alert_key in ^keys) or
            (a.source == "console" and a.alert_key in ^unreported)
      )
    )

    :ok
  end

  @doc "Deletes every alert and mute of a site (its data went: an owner's revoke, a purge)."
  @spec delete_for_site(String.t()) :: :ok
  def delete_for_site(site_uuid) do
    repo().delete_all(from(a in Alert, where: a.site_uuid == ^site_uuid))
    repo().delete_all(from(m in AlertMute, where: m.site_uuid == ^site_uuid))
    :ok
  end

  # ── reading, muting, the owners' switch ────────────────────────────────

  @doc "The alerts of a site that are firing: errors first, then warnings, oldest first."
  @spec firing(String.t()) :: [Alert.t()]
  def firing(site_uuid) do
    from(a in Alert, where: a.site_uuid == ^site_uuid and a.state in ["firing", "resolving"])
    |> repo().all()
    |> Enum.sort_by(
      &{if(&1.threshold == "error", do: 0, else: 1),
       &1.confirmed_at && DateTime.to_unix(&1.confirmed_at)}
    )
  end

  @doc "How many alerts are firing per site, for `site_uuids` (sites without any are left out)."
  @spec firing_counts([String.t()]) :: %{String.t() => pos_integer()}
  def firing_counts([]), do: %{}

  def firing_counts(site_uuids) do
    from(a in Alert,
      join: s in Site,
      on: s.uuid == a.site_uuid,
      where: a.site_uuid in ^site_uuids and a.state in ["firing", "resolving"],
      where: s.alerts_enabled == true,
      group_by: a.site_uuid,
      select: {a.site_uuid, count(a.uuid)}
    )
    |> repo().all()
    |> Map.new()
  end

  @doc "Whether `user_uuid` muted the alerts of `site_uuid`."
  @spec muted?(String.t(), String.t()) :: boolean()
  def muted?(site_uuid, user_uuid) when is_binary(user_uuid),
    do:
      repo().exists?(
        from(m in AlertMute, where: m.site_uuid == ^site_uuid and m.user_uuid == ^user_uuid)
      )

  def muted?(_site_uuid, _user_uuid), do: false

  @doc "The sites among `site_uuids` that `user_uuid` muted."
  @spec muted_sites(String.t(), [String.t()]) :: MapSet.t()
  def muted_sites(user_uuid, site_uuids) do
    from(m in AlertMute,
      where: m.user_uuid == ^user_uuid and m.site_uuid in ^site_uuids,
      select: m.site_uuid
    )
    |> repo().all()
    |> MapSet.new()
  end

  @doc "Mutes (or unmutes) the alerts of `site` for the person. Anyone who sees the site may."
  @spec set_muted(Site.t(), map(), boolean()) :: :ok
  def set_muted(%Site{uuid: site_uuid}, %{uuid: user_uuid}, true) do
    repo().insert!(
      %AlertMute{site_uuid: site_uuid, user_uuid: user_uuid, inserted_at: now()},
      on_conflict: :nothing,
      conflict_target: [:site_uuid, :user_uuid]
    )

    :ok
  end

  def set_muted(%Site{uuid: site_uuid}, %{uuid: user_uuid}, false) do
    repo().delete_all(
      from(m in AlertMute, where: m.site_uuid == ^site_uuid and m.user_uuid == ^user_uuid)
    )

    :ok
  end

  @doc """
  The owners' switch: alerts of `site` on or off for everyone (`{:error, :forbidden}` for
  anyone but an owner). Off closes what is firing, with no notices.
  """
  @spec set_enabled(Site.t(), map(), boolean()) :: :ok | {:error, :forbidden}
  def set_enabled(%Site{} = site, actor, on?) when is_boolean(on?) do
    PhoenixKitConsole.Orgs.with_lock(site.org_uuid, fn ->
      if PhoenixKitConsole.Authz.can?(actor, :manage_alerts, site),
        do: switch(site, on?),
        else: {:error, :forbidden}
    end)
  end

  defp switch(site, on?) do
    repo().update_all(from(s in Site, where: s.uuid == ^site.uuid),
      set: [alerts_enabled: on?, updated_at: now()]
    )

    # Off closes what fires; on counts "not reported" from now (nothing was observed
    # while off).
    if on?,
      do:
        repo().update_all(from(a in Alert, where: a.site_uuid == ^site.uuid),
          set: [last_observed_at: now(), updated_at: now()]
        ),
      else: close_site(site.uuid, "disabled")

    :ok
  end

  @doc """
  Sends `user` a test alert for `site` through the real notification path (the bell, and
  every channel the person turned on for Site alerts). Owners and operators only, at most
  once per person per 10 minutes (`{:error, :too_soon}`).
  """
  @spec send_test(Site.t(), map()) :: :ok | {:error, :forbidden | :disabled | :too_soon}
  def send_test(%Site{} = site, %{uuid: user_uuid} = user) do
    cond do
      not PhoenixKitConsole.Authz.can?(user, :receive_alerts, site) ->
        {:error, :forbidden}

      # Read now: the page's copy of the site may predate an owner's switch.
      not alerts_enabled?(site.uuid) ->
        {:error, :disabled}

      AlertNotifyWorker.recent_test?(user_uuid) ->
        {:error, :too_soon}

      true ->
        AlertNotifyWorker.send_test_once(site, user_uuid)
    end
  end

  # ── text ───────────────────────────────────────────────────────────────

  @url ~r<\S*://\S*|\bwww\.\S*|\bmailto:\S*|\b[\w\-]+(\.[\w\-]+)+/\S*|\b\d{1,3}(\.\d{1,3}){3}\b>iu
  # A bare domain (`evil.example`): out of an item's title, kept in a site's name.
  @domain ~r/\b[\w\-]+(\.[\w\-]+)*\.[a-z]{2,}\b/iu
  # C0/C1 controls, and the bidirectional marks and isolates a hostile name could use to
  # reorder the text around it.
  @controls ~r/[\x{0000}-\x{001F}\x{007F}-\x{009F}\x{200E}\x{200F}\x{202A}-\x{202E}\x{2066}-\x{2069}\x{061C}]/u

  @doc """
  A site's text as a notification may carry it: at most 80 characters, no control or
  bidirectional characters, no line breaks, nothing that looks like a link (`scheme://…`,
  `www.…`, `mailto:…`, `domain.tld/…`, and a bare `domain.tld` unless `domains: true`, for
  a site's name). nil when nothing is left.
  """
  @spec clean_title(term(), keyword()) :: String.t() | nil
  def clean_title(text, opts \\ [])

  def clean_title(text, opts) when is_binary(text) do
    cleaned =
      text
      |> Snapshots.clean(400)
      |> to_string()
      |> String.replace(@controls, " ")
      |> String.replace(@url, "")
      |> then(&if(opts[:domains], do: &1, else: String.replace(&1, @domain, "")))
      |> String.replace(~r/\s+/u, " ")
      |> String.trim()
      |> String.codepoints()
      |> Enum.take(80)
      |> Enum.join()
      |> String.trim()

    if cleaned == "", do: nil, else: cleaned
  end

  def clean_title(_text, _opts), do: nil

  # ── helpers ────────────────────────────────────────────────────────────

  @doc """
  Runs `fun` under a savepoint of the caller's transaction: a failure is logged and rolled
  back to the savepoint, so the rest of the transaction (the values a check-in carried)
  still commits.
  """
  @spec safely((-> any())) :: :ok
  def safely(fun) do
    if repo().in_transaction?(), do: savepoint(fun), else: own_transaction(fun)
  end

  defp own_transaction(fun) do
    repo().transaction(fn -> fun.() end)
    :ok
  rescue
    e ->
      Logger.warning("[PhoenixKitConsole] updating alerts failed: #{inspect(e.__struct__)}")
      :ok
  end

  defp savepoint(fun) do
    repo().query!("SAVEPOINT pkc_alerts", [], log: false)

    try do
      fun.()
      repo().query!("RELEASE SAVEPOINT pkc_alerts", [], log: false)
      :ok
    rescue
      e ->
        repo().query!("ROLLBACK TO SAVEPOINT pkc_alerts", [], log: false)
        repo().query!("RELEASE SAVEPOINT pkc_alerts", [], log: false)
        Logger.warning("[PhoenixKitConsole] updating alerts failed: #{inspect(e.__struct__)}")
        :ok
    end
  end

  # A plain insert: a unique job takes a nested transaction, whose failure would mark the
  # check-in's whole transaction for rollback past the savepoint. The worker is idempotent.
  defp enqueue(%Alert{} = alert, transition) do
    %{"alert_uuid" => alert.uuid, "generation" => alert.generation, "transition" => transition}
    |> AlertNotifyWorker.new()
    |> Oban.insert!()
  end

  defp alerts_enabled?(site_uuid),
    do: repo().exists?(from(s in Site, where: s.uuid == ^site_uuid and s.alerts_enabled == true))

  defp now, do: DateTime.utc_now() |> DateTime.truncate(:second)
  defp repo, do: PhoenixKit.RepoHelper.repo()
end
