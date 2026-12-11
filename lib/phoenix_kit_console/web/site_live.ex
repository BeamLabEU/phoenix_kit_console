defmodule PhoenixKitConsole.Web.SiteLive do
  @moduledoc """
  One site: its **Overview** (`/admin/console/sites/:id`, `:show`: state, live view and
  what it shares, as cards) and its **Settings** (`/settings`, `:settings`: details and
  key, accepting a restored installation, revoking the link). The sidebar holds the site's
  pages (Overview, Team, Settings), so the page has no tabs of its own.

  A site outside the person's organisations doesn't open (back to the list). While the
  overview is open the page keeps the viewer lease (`PhoenixKitConsole.Live.want/1`, every
  45 s), which makes the site stream its values; the cards update as they arrive.
  """
  use PhoenixKitWeb, :live_view
  use Gettext, backend: PhoenixKitConsole.Gettext

  import PhoenixKitConsole.Web.Components
  import PhoenixKitConsole.Web.ItemCards

  alias PhoenixKit.ConsoleAgent.Crypto
  alias PhoenixKitConsole.{Items, Live, Sites}
  alias PhoenixKitConsole.Web.Context

  @tick_ms 30_000
  # Renews the viewer lease (120 s) while the overview stays open.
  @live_ms 45_000

  @impl true
  def mount(_params, _session, socket) do
    if connected?(socket), do: Process.send_after(self(), :tick, @tick_ms)

    {:ok,
     socket
     |> assign_clock()
     |> assign(
       user: Context.current_user(socket),
       site: nil,
       live_state: nil,
       live_timer: false,
       reload_pending: false
     )}
  end

  @impl true
  def handle_params(%{"id" => id}, _uri, socket) do
    socket = socket |> assign(:site_id, id) |> load()

    case socket.assigns.site do
      nil ->
        {:noreply,
         socket
         |> put_flash(:error, gettext("That site isn't in your console."))
         |> push_navigate(to: Context.sites_path())}

      site ->
        {:noreply, socket |> put_trail(site) |> want_live()}
    end
  end

  defp load(socket) do
    socket = Context.assign_site(socket, socket.assigns.site_id)

    case socket.assigns.site do
      nil ->
        socket

      site ->
        link = Sites.current_link(site)
        business = Context.can?(socket.assigns, :view_business)

        assign(socket,
          link: link,
          state: Sites.state(site),
          items: Items.for_site(site, link, business: business),
          live_state: Live.live_state(site)
        )
    end
  end

  defp put_trail(socket, site) do
    case socket.assigns.live_action do
      :settings -> Context.site_trail(socket, site, gettext("Settings"))
      _ -> Context.site_trail(socket, site, nil)
    end
  end

  # Opening the overview asks for live values; the page renews it while open.
  defp want_live(%{assigns: %{live_action: :show, site: %{} = site}} = socket) do
    if connected?(socket) do
      state = Live.want(site)
      socket = assign(socket, :live_state, state)

      if socket.assigns.live_timer do
        socket
      else
        Process.send_after(self(), :live_want, @live_ms)
        assign(socket, :live_timer, true)
      end
    else
      socket
    end
  end

  defp want_live(socket), do: socket

  @impl true
  def handle_info({:phoenix_kit_console, :site_live, %{site_uuid: uuid}}, socket) do
    case socket.assigns.site do
      %{uuid: ^uuid} -> {:noreply, schedule_reload(socket)}
      _ -> {:noreply, socket}
    end
  end

  def handle_info({:phoenix_kit_console, _event, _payload}, socket),
    do: {:noreply, schedule_reload(socket)}

  def handle_info(:reload, socket),
    do: {:noreply, socket |> assign(:reload_pending, false) |> load()}

  def handle_info(:live_want, socket),
    do: {:noreply, socket |> assign(:live_timer, false) |> want_live()}

  def handle_info(:clock, socket), do: {:noreply, tick_clock(socket)}

  def handle_info(:tick, socket) do
    Process.send_after(self(), :tick, @tick_ms)
    {:noreply, load(socket)}
  end

  def handle_info(_msg, socket), do: {:noreply, socket}

  defp schedule_reload(%{assigns: %{reload_pending: true}} = socket), do: socket

  defp schedule_reload(socket) do
    Process.send_after(self(), :reload, 500)
    assign(socket, :reload_pending, true)
  end

  @impl true
  def handle_event("revoke", _params, socket) do
    case Sites.revoke(socket.assigns.site, socket.assigns.user) do
      :ok ->
        {:noreply,
         socket
         |> put_flash(:info, gettext("The site's link is revoked. It stops reporting."))
         |> load()}

      {:error, _} ->
        {:noreply, put_flash(socket, :error, gettext("Only an owner can revoke a site."))}
    end
  end

  def handle_event("accept", _params, socket) do
    message =
      case Sites.accept_installation(socket.assigns.site, socket.assigns.user) do
        :ok -> {:info, gettext("Accepted. The installation counts again from its next check-in.")}
        {:error, :forbidden} -> {:error, gettext("Only an owner can accept an installation.")}
        {:error, _} -> {:error, gettext("There is nothing to accept for this site now.")}
      end

    {kind, text} = message
    {:noreply, socket |> put_flash(kind, text) |> load()}
  end

  def handle_event(_event, _params, socket), do: {:noreply, socket}

  @impl true
  def render(%{site: nil} = assigns), do: ~H""

  def render(%{live_action: :settings} = assigns) do
    ~H"""
    <div class="container flex flex-col mx-auto px-4 py-6" id={"site-#{@site.uuid}"}>
      <div class="w-full max-w-2xl mx-auto space-y-6">
        <.state_alerts state={@state} />
        <.settings_tab
          site={@site}
          link={@link}
          state={@state}
          can_manage={Context.can?(assigns, :manage_sites)}
        />
      </div>
    </div>
    """
  end

  def render(assigns) do
    ~H"""
    <div class="container flex flex-col mx-auto px-4 py-6 gap-4" id={"site-#{@site.uuid}"}>
      <div class="flex items-center gap-x-3 gap-y-1 flex-wrap min-w-0 text-sm" id="site-summary">
        <.state_badge state={@state} />
        <.live_badge state={@live_state} />
        <a
          href={@site.url}
          target="_blank"
          rel="noopener"
          class="font-mono text-xs text-base-content/60 link link-hover truncate"
        >
          {@site.url}
        </a>
        <span class="text-base-content/60">PhoenixKit {@site.phoenix_kit_version || "—"}</span>
        <span class="text-base-content/60 [&_time]:pointer-events-none">
          <%= if @site.last_seen_at do %>
            {gettext("Checked in")} <.ago datetime={@site.last_seen_at} now={@now} />
          <% else %>
            {gettext("No check-in yet")}
          <% end %>
        </span>
      </div>

      <.state_alerts state={@state} />

      <p :if={@live_state == :unreachable} class="text-sm text-base-content/70" id="live-unreachable">
        {gettext(
          "The console can't start live view for this site itself: its address isn't https, or wake-up calls get no answer (a firewall, a private network, a password in front of it, or the site is paused). It still goes live at its next check-in, within a few minutes. To make it instant, the site's admin can turn on \"Always stay connected\" in its Settings → Console."
        )}
      </p>

      <.empty_state
        :if={@items == []}
        icon="hero-squares-2x2"
        title={gettext("Nothing shared yet")}
        description={
          gettext(
            "The site only sends a heartbeat until its admin switches items on, in the site's Settings → Console."
          )
        }
      />
      <.item_cards :if={@items != []} items={@items} now={@now} />
    </div>
    """
  end

  attr(:state, :atom, required: true)

  defp state_alerts(assigns) do
    ~H"""
    <div :if={@state == :forked} class="alert alert-error text-sm" id="site-forked">
      <.icon name="hero-exclamation-triangle" class="w-5 h-5" />
      <span>
        {gettext(
          "Two installations of this site checked in with the same link: its database was probably copied to another server (staging made from production). Nothing from it counts until you decide. Revoke the link in Settings, then link the copy you keep again."
        )}
      </span>
    </div>
    <div :if={@state == :quarantined} class="alert alert-warning text-sm" id="site-quarantined">
      <.icon name="hero-arrow-uturn-left" class="w-5 h-5" />
      <span>
        {gettext(
          "This site came back with an older state, as after a restore from backup (or a copy of a server that is gone). If you know why, accept the installation in Settings and it counts again."
        )}
      </span>
    </div>
    """
  end

  attr(:site, :map, required: true)
  attr(:link, :map, default: nil)
  attr(:state, :atom, required: true)
  attr(:can_manage, :boolean, required: true)

  defp settings_tab(assigns) do
    ~H"""
    <div class="space-y-6" id="site-settings">
      <.form_section title={gettext("Details")} body_class="space-y-3">
        <dl class="grid grid-cols-[max-content_1fr] gap-x-6 gap-y-2 text-sm">
          <dt class="text-base-content/60">{gettext("Name")}</dt>
          <dd class="wrap-anywhere">{@site.name}</dd>
          <dt class="text-base-content/60">{gettext("Address")}</dt>
          <dd class="break-all">{@site.url}</dd>
          <dt class="text-base-content/60">{gettext("Status")}</dt>
          <dd><.state_badge state={@state} /></dd>
          <dt class="text-base-content/60">PhoenixKit</dt>
          <dd>{@site.phoenix_kit_version || "—"}</dd>
          <dt class="text-base-content/60">{gettext("Linked")}</dt>
          <dd>{Context.when_text(@link && @link.activated_at)}</dd>
          <dt class="text-base-content/60">{gettext("Site key")}</dt>
          <dd class="font-mono text-xs break-all">{fingerprint(@link && @link.public_key)}</dd>
        </dl>
        <p class="text-xs text-base-content/60">
          {gettext(
            "The site's name and what it shares are set on the site itself, in its Settings → Console."
          )}
        </p>
      </.form_section>

      <.form_section
        :if={@can_manage and @state == :quarantined}
        title={gettext("Restored installation")}
        icon="hero-arrow-uturn-left"
        body_class="space-y-3"
      >
        <p class="text-sm text-base-content/70">
          {gettext("Accept it if you know why the site came back with an older state.")}
        </p>
        <div>
          <button type="button" phx-click="accept" class="btn btn-sm btn-primary" id="site-accept">
            {gettext("Accept this installation")}
          </button>
        </div>
      </.form_section>

      <.form_section
        :if={@can_manage and @site.status != "unlinked"}
        title={gettext("Revoke the link")}
        icon="hero-no-symbol"
        class="border border-error/30"
        body_class="space-y-3"
      >
        <p class="text-sm text-base-content/70">
          {gettext(
            "The site stops reporting to this console and the console forgets what it shared. Its admin can link it again later."
          )}
        </p>
        <div>
          <button
            type="button"
            phx-click="revoke"
            data-confirm={gettext("Revoke this site's link? It stops reporting until linked again.")}
            class="btn btn-sm btn-error btn-outline"
            id="site-revoke"
          >
            {gettext("Revoke link")}
          </button>
        </div>
      </.form_section>
    </div>
    """
  end

  attr(:state, :atom, default: nil)

  defp live_badge(%{state: :live} = assigns) do
    ~H"""
    <span class="badge badge-success badge-sm gap-1" id="live-badge" title={gettext("Values update as the site sends them")}>
      <span class="inline-block w-2 h-2 rounded-full bg-current animate-pulse"></span>
      {gettext("Live")}
    </span>
    """
  end

  defp live_badge(%{state: :connecting} = assigns) do
    ~H"""
    <span class="badge badge-ghost badge-sm gap-1" id="live-badge">
      <span class="loading loading-dots loading-xs"></span> {gettext("Waiting for the site…")}
    </span>
    """
  end

  defp live_badge(assigns), do: ~H""

  defp fingerprint(nil), do: "—"

  defp fingerprint(key) do
    case Crypto.decode_public_key(key) do
      {:ok, bin} -> Crypto.fingerprint(bin)
      :error -> "—"
    end
  end
end
