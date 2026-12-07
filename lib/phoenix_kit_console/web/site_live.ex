defmodule PhoenixKitConsole.Web.SiteLive do
  @moduledoc """
  One site (`/admin/console/sites/:id`), in two tabs:

    * **Overview** (`:show`): its state, live view, and what it shares, as cards.
    * **Settings** (`:settings`): its details and key, accepting a restored installation,
      revoking the link.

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
     assign(socket,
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
      :settings ->
        Context.trail(socket, gettext("Settings"), [
          %{label: site.name, path: Context.site_path(site)}
        ])

      _ ->
        Context.trail(socket, site.name)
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

  def render(assigns) do
    ~H"""
    <div class="flex flex-col w-full px-4 pt-2 pb-4 gap-4" id={"site-#{@site.uuid}"}>
      <div class="flex items-center gap-2 flex-wrap min-w-0">
        <a href={@site.url} target="_blank" rel="noopener" class="text-sm text-base-content/60 link link-hover truncate">
          {@site.url}
        </a>
        <.state_badge state={@state} />
        <.live_badge :if={@live_action == :show} state={@live_state} />
      </div>

      <div role="tablist" class="tabs tabs-border tabs-sm" id="site-tabs">
        <.link
          navigate={Context.site_path(@site)}
          role="tab"
          class={["tab gap-1", @live_action == :show && "tab-active"]}
        >
          <.icon name="hero-chart-bar" class="w-4 h-4" /> {gettext("Overview")}
        </.link>
        <.link
          navigate={Context.site_path(@site, :settings)}
          role="tab"
          class={["tab gap-1", @live_action == :settings && "tab-active"]}
        >
          <.icon name="hero-cog-6-tooth" class="w-4 h-4" /> {gettext("Settings")}
        </.link>
      </div>

      <.state_alerts state={@state} />

      <%= if @live_action == :settings do %>
        <.settings_tab site={@site} link={@link} state={@state} can_manage={Context.can?(assigns, :manage_sites)} />
      <% else %>
        <p :if={@live_state == :unreachable} class="text-sm text-base-content/70" id="live-unreachable">
          {gettext(
            "The console can't start live view for this site itself: its address isn't https, or wake-up calls get no answer (a firewall, a private network, a password in front of it, or the site is paused). It still goes live at its next check-in, within a few minutes. To make it instant, the site's admin can turn on \"Always stay connected\" in its Settings → Console."
          )}
        </p>

        <div class="grid grid-cols-2 lg:grid-cols-4 gap-4" id="site-facts">
          <.fact label={gettext("PhoenixKit")} value={@site.phoenix_kit_version || "—"} />
          <.fact label={gettext("Last seen")} value={Context.when_text(@site.last_seen_at)} />
          <.fact label={gettext("Linked")} value={Context.when_text(@link && @link.activated_at)} />
          <.fact label={gettext("Shared items")} value={to_string(length(@items))} />
        </div>

        <.item_cards items={@items} />
      <% end %>
    </div>
    """
  end

  attr(:label, :string, required: true)
  attr(:value, :string, required: true)

  defp fact(assigns) do
    ~H"""
    <div class="card bg-base-100 shadow-sm">
      <div class="card-body p-4 gap-1">
        <div class="text-xs text-base-content/60">{@label}</div>
        <div class="font-medium truncate">{@value}</div>
      </div>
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
    <div class="flex flex-col gap-4 max-w-3xl" id="site-settings">
      <div class="card bg-base-100 shadow-sm">
        <div class="card-body gap-3">
          <h2 class="card-title text-base">{gettext("Details")}</h2>
          <dl class="grid grid-cols-[max-content_1fr] gap-x-6 gap-y-2 text-sm">
            <dt class="text-base-content/60">{gettext("Name")}</dt>
            <dd>{@site.name}</dd>
            <dt class="text-base-content/60">{gettext("Address")}</dt>
            <dd class="break-all">{@site.url}</dd>
            <dt class="text-base-content/60">{gettext("PhoenixKit")}</dt>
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
        </div>
      </div>

      <div :if={@can_manage and @state == :quarantined} class="card bg-base-100 shadow-sm">
        <div class="card-body gap-3">
          <h2 class="card-title text-base">{gettext("Restored installation")}</h2>
          <p class="text-sm text-base-content/70">
            {gettext("Accept it if you know why the site came back with an older state.")}
          </p>
          <div>
            <button type="button" phx-click="accept" class="btn btn-sm btn-primary" id="site-accept">
              {gettext("Accept this installation")}
            </button>
          </div>
        </div>
      </div>

      <div :if={@can_manage and @site.status != "unlinked"} class="card bg-base-100 shadow-sm border border-error/30">
        <div class="card-body gap-3">
          <h2 class="card-title text-base text-error">{gettext("Revoke the link")}</h2>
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
        </div>
      </div>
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
