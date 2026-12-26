defmodule PhoenixKitConsole.Retention do
  @moduledoc """
  How the console stores history and what it removes on its own. **By default every
  change is kept at full precision and nothing is grouped, compacted or deleted**: a
  number is written only when it changes (and once a day while it doesn't), each change
  its own point at the check-in's second. A number that changes at every check-in therefore
  grows by one row per check-in. Four switches on Admin → Settings → Console
  (`PhoenixKitConsole.Web.SettingsLive`) save space, each **off by default** and each doing
  only its own thing:

    * **Grouping** (`console_history_grouping_enabled`): changes within the same 5 minutes
      (`config :phoenix_kit_console, history_bucket_seconds:`) are merged into one point
      (last/min/max/sum/count).
    * **Compaction** (`console_history_compaction_enabled`): points older than
      `console_history_raw_days` become hourly ones, hourly ones older than
      `console_history_hourly_days` daily ones (aggregates kept).
    * **Deleting old history** (`console_history_delete_enabled`): daily points older than
      `console_history_daily_days` are deleted.
    * **Deleting old snapshots** (`console_snapshot_prune_enabled`): an item a site stopped
      sending is deleted once not updated for `console_snapshot_retention_days`.

  An upgrade changes nothing already stored until someone ticks one. The ages come from
  the page; without one, from `config :phoenix_kit_console` (`snapshot_retention_days`,
  `history_raw_days`, `history_hourly_days`, `history_daily_days`), else 30, 7, 90 and 730
  days. Config sets only ages and the bucket width, never a switch. Anything unreadable (a
  settings error) counts as off.
  """

  alias PhoenixKit.Settings

  @switches %{
    snapshots: "console_snapshot_prune_enabled",
    grouping: "console_history_grouping_enabled",
    compaction: "console_history_compaction_enabled",
    history_delete: "console_history_delete_enabled"
  }

  @ages %{
    snapshots: {"console_snapshot_retention_days", :snapshot_retention_days, 30},
    raw: {"console_history_raw_days", :history_raw_days, 7},
    hourly: {"console_history_hourly_days", :history_hourly_days, 90},
    daily: {"console_history_daily_days", :history_daily_days, 730}
  }

  @max_days 36_500

  @doc "The switches, by name (`:snapshots`, `:grouping`, `:compaction`, `:history_delete`)."
  @spec switches() :: [atom()]
  def switches, do: Map.keys(@switches)

  @doc "Whether switch `name` is on. Every switch is off unless an admin ticked it."
  @spec enabled?(atom()) :: boolean()
  def enabled?(name) do
    key = Map.fetch!(@switches, name)
    safe(fn -> Settings.get_boolean_setting(key, false) end) == true
  end

  @doc "The snapshot retention in days while it is switched on, else nil (kept)."
  @spec snapshot_retention_days() :: pos_integer() | nil
  def snapshot_retention_days, do: if(enabled?(:snapshots), do: days(:snapshots))

  @doc """
  The age in days of a history step while its switch is on, else nil (the step doesn't
  run): `:raw` and `:hourly` with compaction, `:daily` with deleting old history.
  """
  @spec history_days(:raw | :hourly | :daily) :: pos_integer() | nil
  def history_days(step) when step in [:raw, :hourly],
    do: if(enabled?(:compaction), do: days(step))

  def history_days(:daily), do: if(enabled?(:history_delete), do: days(:daily))

  @doc """
  The width in seconds of the bucket a new history point goes into: 1 (every change its
  own point, at full precision) unless grouping is on, then
  `config :phoenix_kit_console, history_bucket_seconds:` (300).
  """
  @spec bucket_seconds() :: pos_integer()
  def bucket_seconds do
    if enabled?(:grouping) do
      case Application.get_env(:phoenix_kit_console, :history_bucket_seconds) do
        n when is_integer(n) and n >= 60 and n <= 3_600 -> n
        _ -> 300
      end
    else
      1
    end
  end

  @doc "The age in days of `step` (`:snapshots`, `:raw`, `:hourly`, `:daily`), switched on or not."
  @spec days(atom()) :: pos_integer()
  def days(step) do
    {key, config_key, default} = Map.fetch!(@ages, step)

    case positive(safe(fn -> Settings.get_setting(key, nil) end)) do
      nil -> positive(Application.get_env(:phoenix_kit_console, config_key)) || default
      n -> n
    end
  end

  @doc """
  Saves the settings page: `params` with the switches (`"snapshots"`, `"grouping"`,
  `"compaction"`, `"history_delete"`; `"true"` ticks one) and the ages (`"snapshot_days"`,
  `"raw_days"`, `"hourly_days"`, `"daily_days"`), each a whole number of days from 1 to
  #{@max_days}. Logged as `console.retention_updated` with `actor`. `{:error, field}` names
  the first bad age; nothing is saved then.
  """
  @spec save(map(), map() | nil) :: :ok | {:error, atom()}
  def save(params, actor) do
    fields = [
      snapshots: "snapshot_days",
      raw: "raw_days",
      hourly: "hourly_days",
      daily: "daily_days"
    ]

    parsed =
      Enum.reduce_while(fields, [], fn {step, field}, acc ->
        case parse_days(params[field]) do
          {:ok, n} -> {:cont, [{step, n} | acc]}
          :error -> {:halt, {:error, String.to_existing_atom(field)}}
        end
      end)

    with ages when is_list(ages) <- parsed do
      module = PhoenixKitConsole.module_key()

      {on, off} =
        Enum.split_with(@switches, fn {name, _} -> params[Atom.to_string(name)] == "true" end)

      # Off, then the ages, then on: the prune job may run in between, and must never delete
      # by an age the admin replaced, or by a new one under a switch being turned off.
      store_switches(off, false, module)

      for {step, n} <- ages do
        {key, _, _} = @ages[step]
        {:ok, _} = Settings.update_setting_with_module(key, Integer.to_string(n), module)
      end

      store_switches(on, true, module)

      log(actor, Map.new(@switches, &{elem(&1, 0), &1 in on}), Map.new(ages))
      :ok
    end
  end

  defp store_switches(switches, value, module) do
    for {_name, key} <- switches,
        do: {:ok, _} = Settings.update_boolean_setting_with_module(key, value, module)
  end

  defp log(actor, on, ages) do
    PhoenixKit.Activity.log(%{
      action: "console.retention_updated",
      module: "console",
      mode: "manual",
      actor_uuid: actor_uuid(actor),
      resource_type: "console_settings",
      metadata: %{
        "switches" => Map.new(on, fn {k, v} -> {Atom.to_string(k), v} end),
        "days" => Map.new(ages, fn {k, v} -> {Atom.to_string(k), v} end)
      }
    })
  rescue
    _ -> :ok
  end

  defp actor_uuid(%{uuid: uuid}) when is_binary(uuid), do: uuid
  defp actor_uuid(_), do: nil

  defp parse_days(value) when is_binary(value) do
    case Integer.parse(String.trim(value)) do
      {n, ""} when n >= 1 and n <= @max_days -> {:ok, n}
      _ -> :error
    end
  end

  defp parse_days(_), do: :error

  defp positive(n) when is_integer(n) and n > 0 and n <= @max_days, do: n

  defp positive(s) when is_binary(s) do
    case Integer.parse(s) do
      {n, ""} -> positive(n)
      _ -> nil
    end
  end

  defp positive(_), do: nil

  defp safe(fun) do
    fun.()
  rescue
    _ -> nil
  catch
    :exit, _ -> nil
  end
end
