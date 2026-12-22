defmodule PhoenixKitConsole.PruneWorker do
  @moduledoc """
  Cron, every 5 minutes: forgets used nonces past the clock window, deletes links that were
  never confirmed by their site (10 minutes), expired or old link requests, and snapshots
  nothing updated for the retention period (`config :phoenix_kit_console,
  snapshot_retention_days:`, default 30), and thins history
  (`PhoenixKitConsole.History.compact/1`: 5-minute points to hourly, hourly to daily, old
  daily ones deleted).
  """
  use Oban.Worker, queue: :default, max_attempts: 1, unique: [period: 240]

  @impl Oban.Worker
  def perform(_job) do
    PhoenixKitConsole.Nonces.prune()
    PhoenixKitConsole.Linking.expire_pending()
    PhoenixKitConsole.Snapshots.prune()
    PhoenixKitConsole.History.compact()
    :ok
  end
end
