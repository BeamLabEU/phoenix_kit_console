defmodule PhoenixKitConsole.PruneWorker do
  @moduledoc """
  Cron, every 5 minutes: forgets used nonces past the clock window, deletes links that were
  never confirmed by their site (10 minutes) and expired or old link requests.

  History compaction (`History.compact/1`: old points into hourly ones, old hourly ones into
  daily ones), deleting old daily points and deleting old snapshots (`Snapshots.prune/0`)
  each run **only when an admin switched them on** (Admin → Settings → Console; all off by
  default). See `PhoenixKitConsole.Retention`.

  It also raises the console's own alerts (`Alerts.sweep/1`: sites that stopped checking
  in, notify items not reported); that deletes nothing.
  """
  use Oban.Worker, queue: :default, max_attempts: 1, unique: [period: 240]

  @impl Oban.Worker
  def perform(_job) do
    PhoenixKitConsole.Nonces.prune()
    PhoenixKitConsole.Linking.expire_pending()
    PhoenixKitConsole.Snapshots.prune()
    PhoenixKitConsole.History.compact()
    PhoenixKitConsole.Alerts.sweep()
    :ok
  end
end
