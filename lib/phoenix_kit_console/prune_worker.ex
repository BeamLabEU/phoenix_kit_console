defmodule PhoenixKitConsole.PruneWorker do
  @moduledoc """
  Cron, every 5 minutes: forgets used nonces past the clock window, deletes links that were
  never confirmed by their site (10 minutes) and expired or old link requests.

  What sites shared is deleted or thinned **only when configured** (all off by default, so
  nothing a site shared is deleted on its own): snapshots not updated for
  `config :phoenix_kit_console, snapshot_retention_days:` days (`Snapshots.prune/0`), and
  history by `history_raw_days`, `history_hourly_days` and `history_daily_days`
  (`PhoenixKitConsole.History.compact/1`).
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
