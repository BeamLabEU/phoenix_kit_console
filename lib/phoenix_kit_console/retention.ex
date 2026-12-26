defmodule PhoenixKitConsole.Retention do
  @moduledoc """
  Whether the console deletes or thins what sites shared on its own, and after how long.
  **Off by default: nothing is deleted unless an admin ticks it** on the console's settings
  page (Admin → Settings → Console, `PhoenixKitConsole.Web.SettingsLive`). An upgrade from a
  version that pruned by default deletes nothing until someone switches it on.

  Two switches, stored as settings:

    * **Snapshots** (`console_snapshot_prune_enabled`): delete an item a site stopped
      sending, once not updated for `console_snapshot_retention_days` days.
    * **History** (`console_history_thinning_enabled`): turn 5-minute points older than
      `console_history_raw_days` into hourly ones, hourly ones older than
      `console_history_hourly_days` into daily ones, and delete daily ones older than
      `console_history_daily_days`.

  The ages come from the page; without one, from `config :phoenix_kit_console`
  (`snapshot_retention_days`, `history_raw_days`, `history_hourly_days`,
  `history_daily_days`), else 30, 7, 90 and 730 days. Config sets only the age, never the
  switch. Anything unreadable (a settings error) counts as off.
  """

  alias PhoenixKit.Settings

  @snapshots_key "console_snapshot_prune_enabled"
  @history_key "console_history_thinning_enabled"

  @ages %{
    snapshots: {"console_snapshot_retention_days", :snapshot_retention_days, 30},
    raw: {"console_history_raw_days", :history_raw_days, 7},
    hourly: {"console_history_hourly_days", :history_hourly_days, 90},
    daily: {"console_history_daily_days", :history_daily_days, 730}
  }

  @max_days 36_500

  @doc "Whether old snapshots are deleted (off unless switched on)."
  @spec snapshots_enabled?() :: boolean()
  def snapshots_enabled?, do: enabled?(@snapshots_key)

  @doc "Whether history is thinned and its oldest daily points deleted (off unless switched on)."
  @spec history_enabled?() :: boolean()
  def history_enabled?, do: enabled?(@history_key)

  @doc "The snapshot retention in days while it is switched on, else nil (kept)."
  @spec snapshot_retention_days() :: pos_integer() | nil
  def snapshot_retention_days, do: if(snapshots_enabled?(), do: days(:snapshots))

  @doc "The age in days of a history step (`:raw`, `:hourly`, `:daily`) while thinning is on, else nil."
  @spec history_days(:raw | :hourly | :daily) :: pos_integer() | nil
  def history_days(step) when step in [:raw, :hourly, :daily],
    do: if(history_enabled?(), do: days(step))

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
  Saves the settings page: `params` with `"snapshots"` / `"history"` (`"true"` ticks one)
  and the ages (`"snapshot_days"`, `"raw_days"`, `"hourly_days"`, `"daily_days"`), each a
  whole number of days from 1 to #{@max_days}. Logged as `console.retention_updated` with
  `actor`. `{:error, field}` names the first bad age; nothing is saved then.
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
      snapshots = params["snapshots"] == "true"
      history = params["history"] == "true"
      module = PhoenixKitConsole.module_key()

      {:ok, _} = Settings.update_boolean_setting_with_module(@snapshots_key, snapshots, module)
      {:ok, _} = Settings.update_boolean_setting_with_module(@history_key, history, module)

      for {step, n} <- ages do
        {key, _, _} = @ages[step]
        {:ok, _} = Settings.update_setting_with_module(key, Integer.to_string(n), module)
      end

      log(actor, snapshots, history, Map.new(ages))
      :ok
    end
  end

  defp log(actor, snapshots, history, ages) do
    PhoenixKit.Activity.log(%{
      action: "console.retention_updated",
      module: "console",
      mode: "manual",
      actor_uuid: actor_uuid(actor),
      resource_type: "console_settings",
      metadata: %{
        "snapshots" => snapshots,
        "history" => history,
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

  defp enabled?(key), do: safe(fn -> Settings.get_boolean_setting(key, false) end) == true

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
