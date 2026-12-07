defmodule PhoenixKitConsole.LiveSocket do
  @moduledoc """
  One site's live socket, on the console (`WebSock`). Opened by
  `PhoenixKitConsole.Web.LiveSocketController` after the signed upgrade.

  * One socket per link: it connects with the site's fencing token; an older token is
    refused, and a newer socket arriving tells this one (over PubSub, on every node) to
    close with code 4001, which the site does not retry.
  * Every 15 s it checks the viewer lease and tells the site `stream` (with the time left)
    or `idle`, and marks itself seen. Pages that open meanwhile reach it at once through
    `{:want, ttl}`.
  * `{"type":"values","values":{…}}` from the site is stored like a check-in's items (at
    most one message a second; others are dropped) and the organisation's open pages are
    told. Anything else is ignored.
  * The link stops being active (revoked, forked): closed with 4003.
  """
  @behaviour WebSock

  alias PhoenixKit.PubSub.Manager
  alias PhoenixKitConsole.{Events, Live, Snapshots}
  alias PhoenixKitConsole.Schemas.SiteLink

  @tick_ms 15_000

  @impl true
  def init(%{link_uuid: uuid, fence: fence}) do
    with %SiteLink{status: "active"} = link <- repo().get(SiteLink, uuid),
         :ok <- Live.connected(link, fence) do
      Manager.subscribe(Live.link_topic(uuid))
      Manager.broadcast(Live.link_topic(uuid), {:live_taken, fence, self()})
      Process.send_after(self(), :tick, 0)

      {:ok,
       %{
         link_uuid: uuid,
         site_uuid: link.site_uuid,
         fence: fence,
         streaming?: false,
         last_values_at: nil
       }}
    else
      _ -> {:stop, :normal, {4001, "superseded"}, %{link_uuid: uuid, fence: fence}}
    end
  end

  @impl true
  def handle_in({raw, [opcode: :text]}, state) do
    now = System.monotonic_time(:millisecond)

    with true <- is_nil(state.last_values_at) or now - state.last_values_at >= 1_000,
         {:ok, %{"type" => "values", "values" => %{} = values}} <- Jason.decode(raw),
         %SiteLink{status: "active"} = link <- repo().get(SiteLink, state.link_uuid) do
      Snapshots.store(link, %{"items" => Map.reject(values, &tombstone?/1)})
      Live.seen(state.link_uuid, state.fence)
      broadcast(link)
      {:ok, %{state | last_values_at: now}}
    else
      %SiteLink{} -> {:stop, :normal, {4003, "link not active"}, state}
      nil -> {:stop, :normal, {4003, "link not active"}, state}
      _ -> {:ok, state}
    end
  end

  def handle_in(_frame, state), do: {:ok, state}

  @impl true
  def handle_info(:tick, state) do
    Process.send_after(self(), :tick, @tick_ms)

    case repo().get(SiteLink, state.link_uuid) do
      %SiteLink{status: "active", live_fence: fence} when fence <= state.fence ->
        Live.seen(state.link_uuid, state.fence)
        tell(state, Live.wanted?(state.site_uuid))

      _ ->
        {:stop, :normal, {4003, "link not active"}, state}
    end
  end

  def handle_info({:want, _ttl}, state), do: tell(%{state | streaming?: false}, true)

  def handle_info({:live_taken, fence, pid}, state) when pid != self() and fence > state.fence,
    do: {:stop, :normal, {4001, "superseded"}, state}

  def handle_info(_msg, state), do: {:ok, state}

  @impl true
  def terminate(_reason, state) do
    Live.closed(state.link_uuid, state.fence)
    :ok
  end

  # Tells the site what to do now; resends `stream` each tick so the site's own stream
  # deadline keeps moving while someone looks.
  defp tell(state, true) do
    message = %{"type" => "stream", "ttl" => Live.lease_seconds()}
    {:push, {:text, Jason.encode!(message)}, %{state | streaming?: true}}
  end

  defp tell(%{streaming?: true} = state, false),
    do: {:push, {:text, ~s({"type":"idle"})}, %{state | streaming?: false}}

  defp tell(state, false), do: {:ok, state}

  defp tombstone?({_key, %{"tombstone" => true}}), do: true
  defp tombstone?(_), do: false

  defp broadcast(link) do
    case repo().get(PhoenixKitConsole.Schemas.Site, link.site_uuid) do
      %{org_uuid: org_uuid} ->
        Events.broadcast(:site_live, %{org_uuid: org_uuid, site_uuid: link.site_uuid})

      _ ->
        :ok
    end
  end

  defp repo, do: PhoenixKit.RepoHelper.repo()
end
