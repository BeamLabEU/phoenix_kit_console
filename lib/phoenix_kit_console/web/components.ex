defmodule PhoenixKitConsole.Web.Components do
  @moduledoc """
  Shared pieces of the console's pages: the site state badge and its words. The admin
  area's live session supplies the layout, menu and breadcrumb.
  """
  use Phoenix.Component
  use Gettext, backend: PhoenixKitConsole.Gettext

  alias PhoenixKit.Users.Auth.User
  alias PhoenixKit.Utils.Date, as: UtilsDate
  alias PhoenixKit.Utils.TimeZone
  alias PhoenixKitConsole.Web.TeamLive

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

  attr(:rows, :list, required: true, doc: "`Orgs.pending_invites/1`")

  @doc """
  The invitations waiting for the signed-in person, each with Accept and Decline
  (`accept_invite` / `decline_invite` events, `phx-value-invite`). Nothing joins until
  they press Accept.
  """
  def pending_invites(assigns) do
    ~H"""
    <section
      :if={@rows != []}
      class="rounded-lg border border-primary/30 bg-primary/5 p-4 space-y-3"
      id="pending-invites"
    >
      <h2 class="text-sm font-semibold">{gettext("Pending invitations")}</h2>
      <ul class="divide-y divide-base-200">
        <li
          :for={row <- @rows}
          class="flex flex-wrap items-center gap-x-3 gap-y-2 py-2 text-sm"
          id={"pending-invite-#{row.invite.uuid}"}
        >
          <span class="min-w-0 wrap-anywhere">
            {invite_text(row)}
          </span>
          <span class="ml-auto flex gap-2">
            <button
              type="button"
              phx-click="accept_invite"
              phx-value-invite={row.invite.uuid}
              class="btn btn-primary btn-xs"
              id={"accept-invite-#{row.invite.uuid}"}
            >
              {gettext("Accept")}
            </button>
            <button
              type="button"
              phx-click="decline_invite"
              phx-value-invite={row.invite.uuid}
              class="btn btn-ghost btn-xs"
              id={"decline-invite-#{row.invite.uuid}"}
            >
              {gettext("Decline")}
            </button>
          </span>
        </li>
      </ul>
    </section>
    """
  end

  defp invite_text(%{invite: invite, org: org, inviter: %{} = inviter}),
    do:
      gettext("%{person} invited you to %{org}, as %{level}.",
        person: User.display_name(inviter),
        org: org.name,
        level: TeamLive.role_label(invite.role)
      )

  defp invite_text(%{invite: invite, org: org}),
    do:
      gettext("You are invited to %{org}, as %{level}.",
        org: org.name,
        level: TeamLive.role_label(invite.role)
      )

  @doc """
  What a page shows after `Orgs.accept_invite/2` or `decline_invite/2`: `{flash kind, text}`.
  """
  def invite_result(:accept, :ok), do: {:info, gettext("You joined the team.")}

  def invite_result(:accept, {:error, :already_member}),
    do: {:info, gettext("You are already in that team.")}

  def invite_result(:decline, :ok), do: {:info, gettext("Invitation declined.")}
  def invite_result(_, _), do: {:error, gettext("That invitation is no longer open.")}

  attr(:datetime, :any, required: true, doc: "a DateTime, or nil")
  attr(:now, :any, required: true, doc: "the page's clock (`assign_clock/1`)")
  attr(:zone, :string, default: nil, doc: "the viewer's time zone (`Context.time_zone/1`)")
  attr(:class, :string, default: nil)

  @doc """
  How long ago `datetime` was ("37s ago"), worked out against the page's `now`. The page
  moves `now` on every second (`tick_clock/1`), so the text counts up in the browser; the
  exact time, in the viewer's time zone, is the hover title.
  """
  def ago(assigns) do
    ~H"""
    <span :if={is_nil(@datetime)} class={@class}>—</span>
    <time
      :if={@datetime}
      class={@class}
      datetime={DateTime.to_iso8601(@datetime)}
      title={exact_time(@datetime, @zone)}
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

  @doc """
  A moment as the viewer reads it: `"2026-12-22 16:05:09 Europe/Tallinn"`, in `zone` (an
  IANA id or a legacy offset such as `"2"`, as `PhoenixKit.Utils.TimeZone` takes them; nil
  is the site's zone). Digits only, so it reads the same in every language. `seconds: false`
  leaves the seconds out. A dash for nil.
  """
  @spec exact_time(DateTime.t() | nil, String.t() | nil, keyword()) :: String.t()
  def exact_time(datetime, zone, opts \\ [])

  def exact_time(nil, _zone, _opts), do: "—"

  def exact_time(%DateTime{} = datetime, zone, opts) do
    zone = zone || UtilsDate.site_time_zone()
    format = if Keyword.get(opts, :seconds, true), do: "%Y-%m-%d %H:%M:%S", else: "%Y-%m-%d %H:%M"

    Calendar.strftime(TimeZone.shift(datetime, zone), format) <> " " <> zone_note(zone)
  end

  # Which zone the digits are in: the IANA id, or UTC with the legacy offset.
  defp zone_note(zone) when zone in [nil, "", "0"], do: "UTC"

  # A value `TimeZone.shift/2` can't use leaves the digits in UTC, and says so.
  defp zone_note(zone) do
    cond do
      TimeZone.identifier?(zone) -> zone
      not TimeZone.legacy_offset?(zone) -> "UTC"
      String.starts_with?(zone, ["+", "-"]) -> "UTC" <> zone
      true -> "UTC+" <> zone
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
