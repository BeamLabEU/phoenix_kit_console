defmodule PhoenixKitConsole.Web.Components do
  @moduledoc """
  Shared pieces of the console's pages: the site state badge and its words. The admin
  area's live session supplies the layout, menu and breadcrumb.
  """
  use Phoenix.Component
  use Gettext, backend: PhoenixKitConsole.Gettext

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

  attr(:datetime, :any, required: true, doc: "a DateTime, or nil")
  attr(:now, :any, required: true, doc: "the page's clock (`assign_clock/1`)")
  attr(:class, :string, default: nil)

  @doc """
  How long ago `datetime` was ("37s ago"), worked out against the page's `now`. The page
  moves `now` on every second (`tick_clock/1`), so the text counts up in the browser; the
  exact time is the hover title.
  """
  def ago(assigns) do
    ~H"""
    <span :if={is_nil(@datetime)} class={@class}>—</span>
    <time
      :if={@datetime}
      class={@class}
      datetime={DateTime.to_iso8601(@datetime)}
      title={Calendar.strftime(@datetime, "%Y-%m-%d %H:%M:%S UTC")}
    >
      {ago_text(@datetime, @now)}
    </time>
    """
  end

  @doc "The words for how long ago `datetime` was, against `now`."
  def ago_text(datetime, now) do
    seconds = DateTime.diff(now, datetime)

    cond do
      seconds < 1 -> gettext("just now")
      seconds < 60 -> gettext("%{n}s ago", n: seconds)
      seconds < 3600 -> gettext("%{n}m ago", n: div(seconds, 60))
      seconds < 86_400 -> gettext("%{n}h ago", n: div(seconds, 3600))
      true -> gettext("%{n}d ago", n: div(seconds, 86_400))
    end
  end

  @clock_ms 1_000

  @doc "Sets the page's clock (`now`), and starts it moving once the page is connected."
  def assign_clock(socket) do
    if Phoenix.LiveView.connected?(socket), do: Process.send_after(self(), :clock, @clock_ms)
    Phoenix.Component.assign(socket, :now, DateTime.utc_now())
  end

  @doc "Moves the clock on and asks for the next tick; call it from `handle_info(:clock, …)`."
  def tick_clock(socket) do
    Process.send_after(self(), :clock, @clock_ms)
    Phoenix.Component.assign(socket, :now, DateTime.utc_now())
  end
end
