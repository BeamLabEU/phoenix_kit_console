defmodule PhoenixKitConsole do
  @moduledoc """
  PhoenixKit Console: people link their PhoenixKit sites to one place and see them together.

  This module is the **console** (installed on phoenixkit.eu, or on any site that wants to
  be a console). The **site** side lives in core (`PhoenixKit.ConsoleAgent`): a site links
  itself from Settings → Console and checks in on its own clock.

  * Pages for signed-in people (not admins), on the user dashboard: `/dashboard/console`
    (organisations, sites, members) and `/dashboard/console/link` (approving a site).
  * The protocol at the root of the site (`PhoenixKitConsole.Routes`):
    `GET /console/link`, `POST /console/api/v1/link/exchange`,
    `POST /console/api/v1/check-in`, `POST /console/api/v1/unlink`.
  * Tables: `PhoenixKitConsole.Migrations`.
  * One permission function: `PhoenixKitConsole.Authz.can?/4`.
  * Services plug in through `PhoenixKitConsole.Service` (none yet).

  Plan: the vault note "PhoenixKit Console — plan".
  """
  use PhoenixKit.Module

  alias PhoenixKit.Dashboard.Tab
  alias PhoenixKit.Settings

  @version Mix.Project.config()[:version]

  @impl PhoenixKit.Module
  def module_key, do: "console"

  @impl PhoenixKit.Module
  def module_name, do: "Console"

  @impl PhoenixKit.Module
  def enabled? do
    Settings.get_boolean_setting("console_enabled", false)
  rescue
    _ -> false
  catch
    :exit, _ -> false
  end

  @impl PhoenixKit.Module
  def enable_system,
    do: Settings.update_boolean_setting_with_module("console_enabled", true, module_key())

  @impl PhoenixKit.Module
  def disable_system,
    do: Settings.update_boolean_setting_with_module("console_enabled", false, module_key())

  @impl PhoenixKit.Module
  def version, do: @version

  @impl PhoenixKit.Module
  def get_config, do: %{enabled: enabled?()}

  @impl PhoenixKit.Module
  def permission_metadata, do: nil

  @impl PhoenixKit.Module
  def migration_module, do: PhoenixKitConsole.Migrations

  @impl PhoenixKit.Module
  def route_module, do: PhoenixKitConsole.Routes

  @impl PhoenixKit.Module
  def reserved_route_prefixes, do: ["console"]

  @impl PhoenixKit.Module
  def oban_crons, do: [{"*/5 * * * *", PhoenixKitConsole.PruneWorker}]

  @impl PhoenixKit.Module
  def css_sources, do: [:phoenix_kit_console]

  @impl PhoenixKit.Module
  def user_dashboard_tabs do
    [
      %Tab{
        id: :dashboard_console,
        label: "Console",
        gettext_backend: PhoenixKitConsole.Gettext,
        gettext_domain: "default",
        icon: "hero-signal",
        path: "console",
        priority: 260,
        match: :prefix,
        group: :main,
        live_view: {PhoenixKitConsole.Web.ConsoleLive, :index}
      },
      %Tab{
        id: :dashboard_console_link,
        label: "Link a site",
        gettext_backend: PhoenixKitConsole.Gettext,
        gettext_domain: "default",
        path: "console/link",
        priority: 261,
        visible: false,
        group: :main,
        live_view: {PhoenixKitConsole.Web.LinkLive, :index}
      }
    ]
  end
end
