defmodule PhoenixKitConsole.PruneWorker do
  @moduledoc """
  Cron, every 5 minutes: forgets used nonces past the clock window, deletes links that were
  never confirmed by their site (10 minutes) and expired or old link requests.

  History compaction (`History.compact/1`: old points into hourly ones, old hourly ones into
  daily ones), deleting old daily points and deleting old snapshots (`Snapshots.prune/0`)
  each run **only when an admin switched them on** (Admin → Settings → Console; all off by
  default). See `PhoenixKitConsole.Retention`.

  It also raises the console's own alert (`Alerts.sweep/1`: sites that stopped checking
  in) and sends the notices held back by their cooldown (`Notices.sweep/1`); neither deletes
  anything.

  The alert and the notices go first, and every step runs on its own: a clean-up that fails
  (a timeout, a deadlock with a check-in) stops neither them nor the other steps. The job
  still fails with the first error, so Oban records it.

  While hosting is off (`PhoenixKitConsole.enabled?/0`, "site only") it returns at once:
  a watched site has no console data to tend.
  """
  # The states are written out, without `:suspended`: an Oban schema older than version 14
  # has no such state, and every insert would fail there.
  use Oban.Worker,
    queue: :default,
    max_attempts: 1,
    unique: [
      period: 240,
      states: [:available, :scheduled, :executing, :retryable, :completed]
    ]

  @impl Oban.Worker
  def perform(_job) do
    if PhoenixKitConsole.enabled?(), do: run()
    :ok
  end

  defp run do
    run_steps([
      &PhoenixKitConsole.Alerts.sweep/0,
      &PhoenixKitConsole.Notices.sweep/0,
      &PhoenixKitConsole.Nonces.prune/0,
      &PhoenixKitConsole.Linking.expire_pending/0,
      &PhoenixKitConsole.Snapshots.prune/0,
      &PhoenixKitConsole.History.compact/0
    ])
  end

  @doc false
  # Every step runs, whatever the ones before it did; the first failure is raised at the end.
  def run_steps(steps) do
    case Enum.flat_map(steps, &failure/1) do
      [] -> :ok
      [{kind, reason, stacktrace} | _] -> :erlang.raise(kind, reason, stacktrace)
    end
  end

  defp failure(step) do
    step.()
    []
  catch
    kind, reason -> [{kind, reason, __STACKTRACE__}]
  end
end
