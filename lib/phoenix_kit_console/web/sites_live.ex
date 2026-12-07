defmodule PhoenixKitConsole.Web.SitesLive do
  @moduledoc """
  The console's landing page (`/admin/console`): how the organisation's sites are doing at
  a glance, and the list of them, each opening its own page. "Add site" leads to the
  steps for linking one. An organisation picker shows only for someone in more than one.

  The page follows the organisation's events (a check-in, a new site) and re-reads every
  30 seconds, so "online" turns into "not checking in" on its own.
  """
  use PhoenixKitWeb, :live_view
  use Gettext, backend: PhoenixKitConsole.Gettext

  import PhoenixKitConsole.Web.Components

  alias PhoenixKitConsole.{Items, Sites}
  alias PhoenixKitConsole.Web.Context

  @tick_ms 30_000

  @impl true
  def mount(_params, _session, socket) do
    if connected?(socket), do: Process.send_after(self(), :tick, @tick_ms)

    {:ok,
     socket
     |> assign(user: Context.current_user(socket), sites: [], reload_pending: false)
     |> Context.trail(:landing)}
  end

  @impl true
  def handle_params(params, _uri, socket),
    do: {:noreply, socket |> assign(:params, params) |> load()}

  defp load(socket) do
    socket = Context.assign_org(socket, socket.assigns.params)

    sites =
      case socket.assigns.org do
        nil -> []
        org -> Sites.list_sites(org.uuid)
      end

    business = Context.can?(socket.assigns, :view_business)

    rows =
      Enum.map(sites, fn site ->
        %{
          site: site,
          state: Sites.state(site),
          attention: Items.attention(site, business: business)
        }
      end)

    assign(socket, sites: rows, counts: counts(rows))
  end

  defp counts(rows) do
    %{
      total: length(rows),
      online: Enum.count(rows, &(&1.state == :online)),
      attention:
        Enum.count(rows, &(&1.attention not in [nil, []] or &1.state in [:forked, :quarantined])),
      silent: Enum.count(rows, &(&1.state == :stale))
    }
  end

  @impl true
  def handle_info({:phoenix_kit_console, _event, _payload}, socket),
    do: {:noreply, schedule_reload(socket)}

  def handle_info(:reload, socket),
    do: {:noreply, socket |> assign(:reload_pending, false) |> load()}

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
  def handle_event("select_org", %{"org" => org_uuid}, socket),
    do:
      {:noreply,
       push_patch(socket, to: Context.sites_path(%{uuid: org_uuid}, socket.assigns.orgs))}

  def handle_event(_event, _params, socket), do: {:noreply, socket}

  @impl true
  def render(assigns) do
    ~H"""
    <div class="flex flex-col w-full px-4 pt-2 pb-4 gap-4" id="console-sites">
      <.org_picker orgs={@orgs} org={@org} />

      <%= if @sites == [] do %>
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
            <.link navigate={Context.add_path(@org, @orgs)} class="btn btn-primary">
              <.icon name="hero-plus" class="w-4 h-4" /> {gettext("Add your first site")}
            </.link>
          </:cta>
        </.empty_state>
      <% else %>
        <div class="grid grid-cols-2 lg:grid-cols-4 gap-4" id="console-counts">
          <.count_tile label={gettext("Sites")} value={@counts.total} icon="hero-globe-alt" />
          <.count_tile label={gettext("Online")} value={@counts.online} icon="hero-check-circle" tone="success" />
          <.count_tile
            label={gettext("Need attention")}
            value={@counts.attention}
            icon="hero-exclamation-triangle"
            tone={if @counts.attention > 0, do: "warning"}
          />
          <.count_tile
            label={gettext("Not checking in")}
            value={@counts.silent}
            icon="hero-signal-slash"
            tone={if @counts.silent > 0, do: "warning"}
          />
        </div>

        <.table_default id="console-sites-table" size="sm" fit>
          <:toolbar_primary>
            <.link navigate={Context.add_path(@org, @orgs)} class="btn btn-primary btn-sm" id="console-add-site">
              <.icon name="hero-plus" class="w-4 h-4" /> {gettext("Add site")}
            </.link>
          </:toolbar_primary>
          <.table_default_header>
            <.table_default_row>
              <.table_default_header_cell lead>{gettext("Site")}</.table_default_header_cell>
              <.table_default_header_cell>{gettext("State")}</.table_default_header_cell>
              <.table_default_header_cell priority={2}>{gettext("Last seen")}</.table_default_header_cell>
              <.table_default_header_cell priority={1}>{gettext("PhoenixKit")}</.table_default_header_cell>
            </.table_default_row>
          </.table_default_header>
          <.table_default_body>
            <.table_default_row :for={row <- @sites} id={"site-#{row.site.uuid}"}>
              <.table_default_cell lead>
                <.link navigate={Context.site_path(row.site)} class="font-medium link link-hover">
                  {row.site.name}
                </.link>
                <div class="text-xs text-base-content/60 truncate">{row.site.url}</div>
              </.table_default_cell>
              <.table_default_cell>
                <div class="flex gap-1 flex-wrap items-center">
                  <.state_badge state={row.state} />
                  <span
                    :for={attention <- List.wrap(row.attention)}
                    class={[
                      "badge badge-sm badge-outline",
                      attention == "error" && "badge-error",
                      attention == "warning" && "badge-warning"
                    ]}
                    data-attention={attention}
                  >
                    {gettext("Needs attention")}
                  </span>
                </div>
              </.table_default_cell>
              <.table_default_cell class="text-sm whitespace-nowrap">
                {Context.when_text(row.site.last_seen_at)}
              </.table_default_cell>
              <.table_default_cell class="text-sm">{row.site.phoenix_kit_version || "—"}</.table_default_cell>
            </.table_default_row>
          </.table_default_body>
        </.table_default>
      <% end %>
    </div>
    """
  end

  attr(:label, :string, required: true)
  attr(:value, :integer, required: true)
  attr(:icon, :string, required: true)
  attr(:tone, :string, default: nil)

  defp count_tile(assigns) do
    ~H"""
    <div class="card bg-base-100 shadow-sm">
      <div class="card-body p-4 flex-row items-center gap-3">
        <div class={[
          "rounded-lg p-2",
          @tone == "success" && "bg-success/10 text-success",
          @tone == "warning" && "bg-warning/10 text-warning",
          is_nil(@tone) && "bg-base-200 text-base-content/70"
        ]}>
          <.icon name={@icon} class="w-5 h-5" />
        </div>
        <div>
          <div class="text-2xl font-semibold leading-none">{@value}</div>
          <div class="text-xs text-base-content/60 mt-1">{@label}</div>
        </div>
      </div>
    </div>
    """
  end
end
