defmodule PhoenixKitConsole.Web.Components do
  @moduledoc """
  Shared pieces of the console's pages: the page frame (the host's user-dashboard layout;
  bare when `config :phoenix_kit_console, bare_layout: true`, as in this package's tests)
  and the site state badge.
  """
  use Phoenix.Component
  use Gettext, backend: PhoenixKitConsole.Gettext

  import PhoenixKitWeb.LayoutHelpers, only: [dashboard_assigns: 1]

  attr(:parent, :map, required: true, doc: "the LiveView's assigns")
  slot(:inner_block, required: true)

  def page(assigns) do
    if Application.get_env(:phoenix_kit_console, :bare_layout, false) do
      ~H"""
      <div id="console-page">{render_slot(@inner_block)}</div>
      """
    else
      assigns = assign(assigns, :layout, dashboard_assigns(assigns.parent))

      ~H"""
      <PhoenixKitWeb.Layouts.dashboard {@layout}>
        <div id="console-page">{render_slot(@inner_block)}</div>
      </PhoenixKitWeb.Layouts.dashboard>
      """
    end
  end

  attr(:state, :atom, required: true)

  def state_badge(assigns) do
    ~H"""
    <span class={["badge badge-sm", badge_class(@state)]} data-state={@state}>
      {state_label(@state)}
    </span>
    """
  end

  defp badge_class(:online), do: "badge-success"
  defp badge_class(:stale), do: "badge-warning"
  defp badge_class(:pending), do: "badge-info"
  defp badge_class(:forked), do: "badge-error"
  defp badge_class(:quarantined), do: "badge-warning"
  defp badge_class(_), do: "badge-ghost"

  @doc "The words for a site state."
  def state_label(:online), do: gettext("Online")
  def state_label(:stale), do: gettext("Not checking in")
  def state_label(:pending), do: gettext("Waiting for first check-in")
  def state_label(:forked), do: gettext("Copy detected")
  def state_label(:quarantined), do: gettext("Came back from a restore")
  def state_label(:revoked), do: gettext("Revoked")
  def state_label(:unlinked), do: gettext("Unlinked")
  def state_label(_), do: gettext("Unknown")
end
