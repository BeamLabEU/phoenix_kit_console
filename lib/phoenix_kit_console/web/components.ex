defmodule PhoenixKitConsole.Web.Components do
  @moduledoc """
  Shared pieces of the console's pages: the page frame (the admin area's live session
  supplies the layout, menu and breadcrumb; this is only the content's wrapper), the
  organisation picker and the site state badge.
  """
  use Phoenix.Component
  use Gettext, backend: PhoenixKitConsole.Gettext

  attr(:parent, :map, required: true, doc: "the LiveView's assigns")
  slot(:inner_block, required: true)

  def page(assigns) do
    ~H"""
    <div id="console-page">{render_slot(@inner_block)}</div>
    """
  end

  attr(:orgs, :list, required: true)
  attr(:org, :map, default: nil)

  @doc "The organisation picker, shown only to someone in more than one (`select_org`)."
  def org_picker(assigns) do
    ~H"""
    <form :if={length(@orgs) > 1} id="console-org-form" phx-change="select_org" class="flex items-center gap-2">
      <span class="text-sm text-base-content/60">{gettext("Organisation")}</span>
      <select name="org" class="select select-bordered select-sm">
        <option :for={{o, _} <- @orgs} value={o.uuid} selected={@org && o.uuid == @org.uuid}>
          {o.name}
        </option>
      </select>
    </form>
    """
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
