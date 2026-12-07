defmodule PhoenixKitConsole do
  @moduledoc """
  PhoenixKit Console: people link their PhoenixKit sites to one place and see them together.

  This module is the **console** (installed on phoenixkit.eu, or on any site that wants to
  be a console). The **site** side lives in core (`PhoenixKit.ConsoleAgent`): a site links
  itself from Settings → Console and checks in on its own clock.

  * Pages in the admin area, behind the `console` permission, as subtabs of Console:
    Sites (`/admin/console`, the landing page), Team (`/admin/console/team`); and, not in
    the menu, Add a site (`/admin/console/add`), a site's Overview and Settings
    (`/admin/console/sites/:id`, `…/settings`), approving a link (`/admin/console/link`). On a
    public console (phoenixkit.eu) the role new accounts get holds `console`, so a customer
    sees this and nothing else of the admin area.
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
  def permission_metadata do
    %{
      key: module_key(),
      label: "Console",
      icon: "hero-signal",
      description:
        "Link PhoenixKit sites and see them together: their organisations, sites and members",
      gettext_backend: PhoenixKitConsole.Gettext,
      gettext_domain: "default"
    }
  end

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
  def admin_tabs do
    [
      %Tab{
        id: :admin_console,
        label: "Console",
        gettext_backend: PhoenixKitConsole.Gettext,
        gettext_domain: "default",
        path: "console",
        priority: 660,
        level: :admin,
        permission: module_key(),
        icon: "hero-signal",
        match: :prefix,
        group: :admin_modules,
        subtab_display: :when_active,
        highlight_with_subtabs: false,
        live_view: {PhoenixKitConsole.Web.SitesLive, :index}
      },
      %Tab{
        id: :admin_console_sites,
        label: "Sites",
        gettext_backend: PhoenixKitConsole.Gettext,
        gettext_domain: "default",
        path: "console",
        priority: 661,
        level: :admin,
        permission: module_key(),
        icon: "hero-globe-alt",
        match: :exact,
        parent: :admin_console,
        live_view: {PhoenixKitConsole.Web.SitesLive, :index}
      },
      %Tab{
        id: :admin_console_team,
        label: "Team",
        gettext_backend: PhoenixKitConsole.Gettext,
        gettext_domain: "default",
        path: "console/team",
        priority: 662,
        level: :admin,
        permission: module_key(),
        icon: "hero-user-group",
        parent: :admin_console,
        live_view: {PhoenixKitConsole.Web.TeamLive, :index}
      },
      %Tab{
        id: :admin_console_add,
        label: "Add a site",
        gettext_backend: PhoenixKitConsole.Gettext,
        gettext_domain: "default",
        path: "console/add",
        priority: 663,
        level: :admin,
        permission: module_key(),
        parent: :admin_console,
        visible: false,
        live_view: {PhoenixKitConsole.Web.AddSiteLive, :index}
      },
      %Tab{
        id: :admin_console_link,
        label: "Link a site",
        gettext_backend: PhoenixKitConsole.Gettext,
        gettext_domain: "default",
        path: "console/link",
        priority: 664,
        level: :admin,
        permission: module_key(),
        parent: :admin_console,
        visible: false,
        live_view: {PhoenixKitConsole.Web.LinkLive, :index}
      },
      %Tab{
        id: :admin_console_site,
        label: "Site",
        gettext_backend: PhoenixKitConsole.Gettext,
        gettext_domain: "default",
        path: "console/sites/:id",
        priority: 665,
        level: :admin,
        permission: module_key(),
        parent: :admin_console,
        visible: false,
        live_view: {PhoenixKitConsole.Web.SiteLive, :show}
      },
      %Tab{
        id: :admin_console_site_settings,
        label: "Site settings",
        gettext_backend: PhoenixKitConsole.Gettext,
        gettext_domain: "default",
        path: "console/sites/:id/settings",
        priority: 666,
        level: :admin,
        permission: module_key(),
        parent: :admin_console,
        visible: false,
        live_view: {PhoenixKitConsole.Web.SiteLive, :settings}
      }
    ]
  end
end
