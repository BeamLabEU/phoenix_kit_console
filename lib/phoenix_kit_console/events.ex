defmodule PhoenixKitConsole.Events do
  @moduledoc """
  The console's lifecycle events, broadcast over PhoenixKit's PubSub so pages refresh and
  services (backups, hosting, later) can react: `:site_created`, `:site_linked`,
  `:site_checked_in`, `:site_live` (values arrived over a live socket, at most one a second
  per site), `:link_forked`, `:link_quarantined`, `:link_revoked`, `:site_unlinked`,
  `:members_changed`.

  Topics: `"phoenix_kit_console:org:<org row uuid>"` for one organisation, and
  `"phoenix_kit_console:events"` for everything (services). Messages are
  `{:phoenix_kit_console, event, %{org_uuid: …, site_uuid: …}}`.
  """

  alias PhoenixKit.PubSub.Manager

  @all "phoenix_kit_console:events"

  @doc "The topic of one organisation."
  @spec org_topic(String.t()) :: String.t()
  def org_topic(org_uuid), do: "phoenix_kit_console:org:" <> org_uuid

  @doc "Subscribes the caller to an organisation's events."
  @spec subscribe_org(String.t()) :: :ok | {:error, term()}
  def subscribe_org(org_uuid), do: Manager.subscribe(org_topic(org_uuid))

  @doc "Unsubscribes the caller from an organisation's events."
  @spec unsubscribe_org(String.t()) :: :ok
  def unsubscribe_org(org_uuid), do: Manager.unsubscribe(org_topic(org_uuid))

  @doc "Subscribes the caller to every event (services)."
  @spec subscribe_all() :: :ok | {:error, term()}
  def subscribe_all, do: Manager.subscribe(@all)

  @doc "Broadcasts `event` about an organisation (and to the global topic)."
  @spec broadcast(atom(), map()) :: :ok
  def broadcast(event, %{org_uuid: org_uuid} = payload) do
    message = {:phoenix_kit_console, event, payload}
    safe(fn -> Manager.broadcast(org_topic(org_uuid), message) end)
    safe(fn -> Manager.broadcast(@all, message) end)
    PhoenixKitConsole.Services.dispatch(event, payload)
    :ok
  end

  defp safe(fun) do
    fun.()
  rescue
    _ -> :ok
  catch
    :exit, _ -> :ok
  end
end
