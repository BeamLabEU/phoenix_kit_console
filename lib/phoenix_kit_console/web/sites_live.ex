defmodule PhoenixKitConsole.Web.SitesLive do
  @moduledoc """
  The console's landing page (`/admin/console`): one card per site the person sees, the
  way Publishing shows its groups, and a card to add another. Each card opens the site; the
  sidebar lists the same sites, each with its Overview, Team and Settings.

  Someone in more than one organisation sees the cards under each organisation's name.
  The page follows the organisations' events (a check-in, a new site) and re-reads every
  30 seconds, so "online" turns into "not checking in" on its own.
  """
  use PhoenixKitWeb, :live_view
  use Gettext, backend: PhoenixKitConsole.Gettext

  import PhoenixKitConsole.Web.Components

  alias PhoenixKitConsole.{Events, Items, Orgs, Sites}
  alias PhoenixKitConsole.Web.Context

  @tick_ms 30_000

  # Opening the console takes up any invitation waiting for this account (once, on the
  # live connection).
  # Never at the cost of the page: a failure is logged and the page opens.
  defp join(socket, user) do
    if connected?(socket), do: PhoenixKitConsole.Orgs.join_invites(user)
    user
  rescue
    error ->
      require Logger
      Logger.warning("[Console] taking up invitations failed: #{inspect(error)}")
      user
  end

  @impl true
  def mount(_params, _session, socket) do
    if connected?(socket), do: Process.send_after(self(), :tick, @tick_ms)

    {:ok,
     socket
     |> assign(
       user: join(socket, Context.current_user(socket)),
       groups: [],
       orgs: [],
       reload_pending: false
     )
     |> Context.trail(:landing)
     |> assign_clock()
     |> load()}
  end

  defp load(%{assigns: %{user: nil}} = socket), do: assign(socket, groups: [], orgs: [])

  defp load(socket) do
    user = socket.assigns.user
    Orgs.ensure_personal_org(user)
    orgs = Orgs.list_for_user(user)
    socket = subscribe(socket, orgs)

    cards =
      Enum.map(Sites.list_for_user(user), fn %{site: site, org: org, role: role} ->
        business = Context.can?(%{role: role}, :view_business)

        %{
          site: site,
          org: org,
          state: Sites.state(site),
          attention: List.wrap(Items.attention(site, business: business))
        }
      end)

    groups =
      cards
      |> Enum.chunk_by(& &1.org.uuid)
      |> Enum.map(fn [first | _] = cards -> %{org: first.org, cards: cards} end)

    assign(socket, groups: groups, orgs: orgs)
  end

  defp subscribe(socket, orgs) do
    known = socket.assigns[:subscribed] || MapSet.new()
    uuids = MapSet.new(orgs, fn {org, _} -> org.uuid end)

    if connected?(socket) do
      uuids |> MapSet.difference(known) |> Enum.each(&Events.subscribe_org/1)
      # Organisations left meanwhile: their events no longer concern this page.
      known |> MapSet.difference(uuids) |> Enum.each(&Events.unsubscribe_org/1)
    end

    assign(socket, :subscribed, uuids)
  end

  @impl true
  def handle_info({:phoenix_kit_console, _event, _payload}, socket),
    do: {:noreply, schedule_reload(socket)}

  def handle_info(:reload, socket),
    do: {:noreply, socket |> assign(:reload_pending, false) |> load()}

  def handle_info(:clock, socket), do: {:noreply, tick_clock(socket)}

  def handle_info(:tick, socket) do
    Process.send_after(self(), :tick, @tick_ms)
    {:noreply, load(socket)}
  end

  def handle_info(_msg, socket), do: {:noreply, socket}

  # Live values reach every open page of the organisation; this one reloads at most twice
  # a second.
  defp schedule_reload(%{assigns: %{reload_pending: true}} = socket), do: socket

  defp schedule_reload(socket) do
    Process.send_after(self(), :reload, 500)
    assign(socket, :reload_pending, true)
  end

  @impl true
  def render(assigns) do
    assigns = assign(assigns, :headed, length(assigns.orgs) > 1)

    ~H"""
    <div class="container flex flex-col mx-auto px-4 py-6" id="console-sites">
      <%= if @groups == [] do %>
        <.empty_state
          variant="featured"
          icon="hero-signal"
          title={gettext("No sites yet")}
          description={
            gettext(
              "Link your PhoenixKit sites to see them in one place: whether they are up, their versions, and what each one chooses to share."
            )
          }
        >
          <:cta>
            <.link navigate={Context.add_path()} class="btn btn-primary" id="console-add-first">
              <.icon name="hero-plus" class="w-4 h-4" /> {gettext("Add your first site")}
            </.link>
          </:cta>
        </.empty_state>
      <% else %>
        <div class="space-y-6">
          <section
            :for={{group, i} <- Enum.with_index(@groups)}
            id={"org-#{group.org.uuid}"}
            class="space-y-3"
          >
            <h2 :if={@headed} class="text-sm font-semibold text-base-content/70">{group.org.name}</h2>
            <div class="@container">
              <div class="grid gap-3 sm:gap-4 @4xl:grid-cols-2 @[84rem]:grid-cols-3 @4xl:auto-rows-fr">
                <.site_card :for={card <- group.cards} card={card} now={@now} />
                <.add_card :if={i == length(@groups) - 1} />
              </div>
            </div>
          </section>
        </div>
      <% end %>
    </div>
    """
  end

  attr(:card, :map, required: true)
  attr(:now, :any, required: true)

  defp site_card(assigns) do
    ~H"""
    <div
      id={"site-#{@card.site.uuid}"}
      class="card min-w-0 bg-base-100 shadow-sm border border-base-200 hover:border-primary/60 transition h-full"
    >
      <div class="card-body p-3 sm:p-6 space-y-1.5 sm:space-y-4 h-full flex flex-col">
        <div class="min-w-0 space-y-0.5 sm:space-y-1">
          <h3
            class="text-lg sm:text-xl font-semibold text-base-content wrap-anywhere line-clamp-3"
            title={Sites.display_name(@card.site)}
          >
            <.link navigate={Context.site_path(@card.site)} class="hover:text-primary transition-colors">
              {Sites.display_name(@card.site)}
            </.link>
          </h3>
          <p class="text-xs font-mono text-base-content/50 truncate" title={@card.site.url}>
            {@card.site.url}
          </p>
          <p class="hidden sm:block text-xs text-base-content/60 truncate [&_time]:pointer-events-none">
            <%= if @card.site.last_seen_at do %>
              {gettext("Checked in")} <.ago datetime={@card.site.last_seen_at} now={@now} />
            <% else %>
              {gettext("No check-in yet")}
            <% end %>
          </p>
        </div>

        <div class="grid grid-cols-2 gap-1.5 sm:gap-3">
          <div class="rounded-lg bg-base-200/60 px-1.5 py-1 sm:px-3 sm:py-2 text-center">
            <p class="text-[10px] sm:text-xs uppercase tracking-wide text-base-content/60">
              PhoenixKit
            </p>
            <p class="text-sm sm:text-base font-semibold text-base-content truncate">
              {@card.site.phoenix_kit_version || "—"}
            </p>
          </div>
          <div
            class={["rounded-lg px-1.5 py-1 sm:px-3 sm:py-2 text-center", tone_bg(@card)]}
            data-state={@card.state}
          >
            <p class={["text-[10px] sm:text-xs uppercase tracking-wide", tone_text(@card)]}>
              {gettext("Status")}
            </p>
            <p class={["text-sm sm:text-base font-semibold truncate", tone_text(@card)]}>
              {status_text(@card)}
            </p>
          </div>
        </div>

        <div class="@container flex flex-nowrap items-center gap-1.5 mt-auto min-w-0">
          <.button
            navigate={Context.site_path(@card.site)}
            aria-label={gettext("Open")}
            variant="primary"
            size="xs"
            class="shrink min-w-0"
          >
            <.icon name="hero-arrow-right" class="w-4 h-4 shrink-0" />
            <span class="hidden @[24rem]:inline truncate">{gettext("Open")}</span>
          </.button>
          <.button
            navigate={Context.site_path(@card.site, :settings)}
            aria-label={gettext("Settings")}
            variant="outline"
            size="xs"
            class="shrink min-w-0"
          >
            <.icon name="hero-cog-6-tooth" class="w-4 h-4 shrink-0" />
            <span class="hidden @[24rem]:inline truncate">{gettext("Settings")}</span>
          </.button>
          <.button
            href={@card.site.url}
            target="_blank"
            rel="noopener"
            aria-label={gettext("Visit site")}
            variant="outline"
            size="xs"
            class="shrink min-w-0"
          >
            <.icon name="hero-arrow-top-right-on-square" class="w-4 h-4 shrink-0" />
            <span class="hidden @[24rem]:inline truncate">{gettext("Visit")}</span>
          </.button>
        </div>
      </div>
    </div>
    """
  end

  defp add_card(assigns) do
    ~H"""
    <.link
      navigate={Context.add_path()}
      id="console-add-site"
      aria-label={gettext("Add site")}
      class="card h-full min-h-40 border-2 border-dashed border-base-content/25 bg-base-200/40 shadow-none transition hover:border-primary/70 hover:bg-base-100 group"
    >
      <div class="card-body h-full items-center justify-center gap-2 text-base-content/70 transition-colors group-hover:text-primary">
        <.icon name="hero-plus" class="w-10 h-10" />
        <span class="text-sm font-medium">{gettext("Add site")}</span>
      </div>
    </.link>
    """
  end

  # The Status figure: what the badge says, or "Needs attention" when the site is online
  # but one of its items warns.
  defp status_text(%{state: :online, attention: [_ | _]}), do: gettext("Needs attention")
  defp status_text(%{state: state}), do: state_label(state)

  defp tone(%{state: :online, attention: [_ | _]}), do: :warning
  defp tone(%{state: :online}), do: :success
  defp tone(%{state: :forked}), do: :error
  defp tone(%{state: state}) when state in [:stale, :quarantined], do: :warning
  defp tone(_), do: :neutral

  defp tone_bg(card) do
    case tone(card) do
      :success -> "bg-success/10"
      :warning -> "bg-warning/10"
      :error -> "bg-error/10"
      :neutral -> "bg-base-200/60"
    end
  end

  defp tone_text(card) do
    case tone(card) do
      :success -> "text-success"
      :warning -> "text-warning"
      :error -> "text-error"
      :neutral -> "text-base-content/70"
    end
  end
end
