defmodule PhoenixKitConsole.Service do
  @moduledoc """
  A service that plugs into the console (backups, hosting, third parties). Phase 1 defines
  the shape only; no service exists yet.

  A service:

    * names itself (`key/0`, `title/0`) and the console version it needs
      (`min_console_version/0`)
    * declares what it may do (`permissions/0`): what it reads (`:none`, `:site_metadata`,
      `{:snapshots, :ops | :business}`), whether it creates sites, dispatches commands or
      adds check-in sections. The operator consents to this at install; an organisation's
      owner enables the service per organisation (`phoenix_kit_console_org_services`); a
      site's admin stays the floor for anything that reaches a site
    * may react to the console's lifecycle events (`handle_event/2`, optional), e.g. a
      backups service cleaning its storage on `:site_unlinked`

  Services call the console's context functions only, never its tables or `Repo`, and own
  their own tables keyed by console ids. In-process code can't be sandboxed: an installed
  service is trusted operator code.
  """

  @type permission ::
          {:reads, :none | :site_metadata | {:snapshots, :ops | :business}}
          | {:creates_sites, boolean()}
          | {:dispatches_commands, boolean()}
          | {:check_in_sections, [String.t()]}

  @callback key() :: String.t()
  @callback title() :: String.t()
  @callback min_console_version() :: String.t()
  @callback permissions() :: [permission()]
  @callback handle_event(event :: atom(), payload :: map()) :: any()

  @optional_callbacks handle_event: 2
end
