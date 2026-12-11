defmodule PhoenixKitConsole.Web.SiteLive do
  @moduledoc """
  One site: its **Overview** (`/admin/console/sites/:id`, `:show`: state, live view and
  what PhoenixKit itself shares, `PhoenixKitConsole.Web.CoreOverview`), a page per module
  that shares something (`/m/:source`, `:source`: its report, asked of the site live, or its
  items as cards) and its **Settings** (`/settings`, `:settings`: details and key, accepting
  a restored installation, revoking the link). The sidebar holds the site's pages, so the
  page has no tabs of its own.

  A module's report (`PhoenixKitConsole.Renderers`) is asked of the site over its live
  socket (`Live.query/3`) when the page opens and whenever its form changes (`"filter"`).
  The last answer for the default period is kept, so it shows at once, with its time, until
  a fresh one arrives; a site that isn't connected yet is woken and asked again when it
  connects.

  A site outside the person's organisations doesn't open (back to the list). While the
  overview is open the page keeps the viewer lease (`PhoenixKitConsole.Live.want/1`, every
  45 s), which makes the site stream its values; the cards update as they arrive.
  """
  use PhoenixKitWeb, :live_view
  use Gettext, backend: PhoenixKitConsole.Gettext

  import PhoenixKitConsole.Web.Components
  import PhoenixKitConsole.Web.ItemCards
  import PhoenixKitConsole.Web.CoreOverview

  alias PhoenixKit.ConsoleAgent.Crypto
  alias PhoenixKitConsole.{CheckIns, Items, Live, Renderers, Sites, Snapshots}
  alias PhoenixKitConsole.Web.{Context, GenericReport}

  @tick_ms 30_000
  # Renews the viewer lease (120 s) while the overview stays open.
  @live_ms 45_000
  # How long to wait for a report's answer before saying so.
  @answer_ms 20_000
  @max_params 20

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
       reload_pending: false,
       source: nil,
       report: nil,
       report_params: %{},
       report_data: nil,
       report_view: nil,
       report_generic?: false,
       report_at: nil,
       report_query: nil,
       report_live?: false,
       report_error: nil
     )}
  end

  @impl true
  def handle_params(%{"id" => id} = params, _uri, socket) do
    socket =
      socket
      |> reset_report(id, params["source"])
      |> assign(site_id: id, source: params["source"])
      |> load()

    case socket.assigns.site do
      nil ->
        {:noreply,
         socket
         |> put_flash(:error, gettext("That site isn't in your console."))
         |> push_navigate(to: Context.sites_path())}

      site when socket.assigns.live_action == :source ->
        if socket.assigns.source in socket.assigns.sources do
          {:noreply, socket |> put_trail(site) |> want_live() |> open_report()}
        else
          {:noreply, push_navigate(socket, to: Context.site_path(site))}
        end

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

        items = Items.for_site(site, link, business: business)
        source = socket.assigns.source

        assign(socket,
          link: link,
          state: Sites.state(site),
          items:
            if(socket.assigns.live_action == :source,
              do: Enum.filter(items, &(&1.source == source)),
              else: Enum.filter(items, &(&1.source in [nil, "core"]))
            ),
          sources: Items.sources(link, business: business),
          reports: Enum.filter(Items.reports(link, business: business), &(&1.source == source)),
          live_state: Live.live_state(site)
        )
    end
  end

  defp put_trail(socket, site) do
    case socket.assigns.live_action do
      :settings -> Context.site_trail(socket, site, gettext("Settings"))
      :source -> Context.site_trail(socket, site, Items.source_label(socket.assigns.source))
      _ -> Context.site_trail(socket, site, nil)
    end
  end

  # Opening the overview asks for live values; the page renews it while open.
  defp want_live(%{assigns: %{live_action: action, site: %{} = site}} = socket)
       when action in [:show, :source] do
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

  # ── a module's report ──────────────────────────────────────────────────

  # Another site or module: its report starts over.
  defp reset_report(%{assigns: %{site_id: id, source: source}} = socket, id, source), do: socket

  defp reset_report(socket, _id, _source),
    do:
      assign(socket,
        report: nil,
        report_params: %{},
        report_data: nil,
        report_at: nil,
        report_query: nil,
        report_error: nil
      )

  # The source's first report this console can draw: the kept answer at once, then a fresh one.
  defp open_report(socket) do
    report = List.first(socket.assigns.reports)
    view = report && Renderers.find(report.renderer)
    # Without the module that draws it, the report is drawn plainly from its answer.
    generic? = not is_nil(report) and is_nil(view)
    view = if generic?, do: GenericReport, else: view

    socket =
      assign(socket,
        report: report,
        report_view: view,
        report_generic?: generic?,
        report_error: nil
      )

    cond do
      is_nil(report) ->
        socket

      not is_nil(socket.assigns.report_at) ->
        socket

      true ->
        socket
        |> show_kept()
        |> ask()
    end
  end

  defp show_kept(%{assigns: %{report: report, report_view: view, site: site}} = socket) do
    with {data, at} <- Snapshots.report(site.uuid, report.key),
         {:ok, decoded} <- decode(view, data) do
      assign(socket, report_data: decoded, report_at: at)
    else
      _ -> socket
    end
  end

  defp ask(%{assigns: %{report: %{key: key}, site: site}} = socket) do
    if connected?(socket) do
      case Live.query(site, key, socket.assigns.report_params) do
        {:ok, id} ->
          Process.send_after(self(), {:answer_timeout, id}, @answer_ms)

          assign(socket,
            report_query: id,
            report_live?: socket.assigns.live_state == :live,
            report_error: nil
          )

        {:error, _} ->
          assign(socket, report_query: nil, report_error: :unavailable)
      end
    else
      socket
    end
  end

  defp ask(socket), do: socket

  # A question asked before the site was connected went nowhere: ask again once it is.
  defp reask(%{assigns: %{report_query: id, report_live?: false, live_state: :live}} = socket)
       when is_binary(id),
       do: ask(socket)

  defp reask(socket), do: socket

  defp answer(socket, {:ok, data}) do
    view = socket.assigns.report_view

    case view && decode(view, data) do
      {:ok, decoded} ->
        if socket.assigns.report_params == %{},
          do: Snapshots.store_report(socket.assigns.link, socket.assigns.report.key, data)

        assign(socket,
          report_data: decoded,
          report_at: DateTime.utc_now(),
          report_query: nil,
          report_error: nil
        )

      _ ->
        assign(socket, report_query: nil, report_error: :version)
    end
  end

  defp answer(socket, {:error, reason}),
    do: assign(socket, report_query: nil, report_error: reason)

  # A site's answer is untrusted: a renderer that can't read it must not take the page down.
  defp decode(view, data) do
    view.decode(data)
  rescue
    _ -> {:error, :version}
  end

  # What a report's form sent, as the next question: short strings only, a few of them.
  defp report_params(params) do
    params
    |> Enum.filter(fn {k, v} ->
      is_binary(k) and not String.starts_with?(k, "_") and byte_size(k) <= 40 and
        is_binary(v) and byte_size(v) <= 100
    end)
    |> Enum.reject(fn {_k, v} -> v == "" end)
    |> Enum.take(@max_params)
    |> Map.new()
  end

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
    do: {:noreply, socket |> assign(:reload_pending, false) |> load() |> reask()}

  def handle_info(
        {:phoenix_kit_console_answer, id, result},
        %{assigns: %{report_query: id}} = socket
      ),
      do: {:noreply, answer(socket, result)}

  def handle_info({:answer_timeout, id}, %{assigns: %{report_query: id}} = socket) do
    error = if socket.assigns.live_state == :live, do: :timeout, else: :waiting
    {:noreply, assign(socket, report_error: error)}
  end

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

  def handle_event("filter", params, %{assigns: %{live_action: :source, report: %{}}} = socket) do
    {:noreply, socket |> assign(:report_params, report_params(params)) |> ask()}
  end

  def handle_event("retry_report", _params, %{assigns: %{report: %{}}} = socket),
    do: {:noreply, ask(socket)}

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

  def render(%{live_action: :source} = assigns) do
    ~H"""
    <div class="container flex flex-col mx-auto px-4 py-6 gap-4" id={"site-#{@site.uuid}"}>
      <.summary site={@site} state={@state} live_state={@live_state} now={@now} />

      <%= cond do %>
        <% @report && @report_view -> %>
          <div
            :if={@report_generic?}
            class="flex items-start gap-3 rounded-lg border border-info/30 bg-info/5 px-4 py-3 text-sm"
            id="report-plain-note"
          >
            <.icon name="hero-information-circle" class="w-5 h-5 shrink-0 text-info" />
            <span>
              {gettext(
                "A plain view of what the site sends. Install the %{module} module on this console for its full report, with periods to choose and proper charts. It doesn't need to be switched on here.",
                module: Items.source_label(@source)
              )}
            </span>
          </div>
          <.report_status
            at={@report_at}
            asking={not is_nil(@report_query) and is_nil(@report_error)}
            error={@report_error}
            live_state={@live_state}
            now={@now}
          />
          <.render_report
            :if={@report_data}
            view={@report_view}
            report={@report_data}
            loading={not is_nil(@report_query) and is_nil(@report_error)}
          />
          <div
            :if={!@report_data}
            class="rounded-xl border border-dashed border-base-300 p-10 text-center text-sm text-base-content/60"
            id="report-waiting"
          >
            <span :if={is_nil(@report_error) or @report_error == :waiting} class="loading loading-spinner loading-md mb-2"></span>
            <p>{waiting_text(@live_state, @report_error)}</p>
          </div>
        <% true -> %>
          <.item_cards items={@items} now={@now} headings={false} />
      <% end %>
    </div>
    """
  end

  def render(assigns) do
    ~H"""
    <div class="container flex flex-col mx-auto px-4 py-6 gap-4" id={"site-#{@site.uuid}"}>
      <.summary site={@site} state={@state} live_state={@live_state} now={@now} />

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
      <.core_overview :if={@items != []} items={@items} now={@now} />
    </div>
    """
  end

  attr(:site, :map, required: true)
  attr(:state, :atom, required: true)
  attr(:live_state, :atom, default: nil)
  attr(:now, :any, required: true)

  defp summary(assigns) do
    assigns =
      assign(assigns,
        delay: CheckIns.default_delay(),
        mode: mode(assigns.state, assigns.live_state)
      )

    ~H"""
    <div
      class="flex items-center gap-x-4 gap-y-2 flex-wrap min-w-0 rounded-xl border border-base-300 bg-base-100 px-4 py-3"
      id="site-summary"
      data-mode={@mode}
    >
      <div class="flex items-center gap-2 min-w-0">
        <span class="relative flex h-3 w-3 shrink-0">
          <span :if={@mode == :live} class="absolute inline-flex h-full w-full animate-ping rounded-full bg-success opacity-60"></span>
          <span class={["relative inline-flex h-3 w-3 rounded-full", dot_class(@mode)]}></span>
        </span>
        <span class="font-semibold">{mode_title(@mode, @state)}</span>
        <span class="text-sm text-base-content/70 [&_time]:pointer-events-none">
          <.mode_detail mode={@mode} site={@site} delay={@delay} now={@now} />
        </span>
      </div>

      <div class="flex items-center gap-3 ml-auto text-xs text-base-content/60 min-w-0">
        <a href={@site.url} target="_blank" rel="noopener" class="font-mono link link-hover truncate">
          {@site.url}
        </a>
        <span>PhoenixKit {@site.phoenix_kit_version || "—"}</span>
        <div class="dropdown dropdown-end">
          <div tabindex="0" role="button" class="link link-hover flex items-center gap-1" id="status-help">
            <.icon name="hero-question-mark-circle" class="w-4 h-4" /> {gettext("How this works")}
          </div>
          <div tabindex="0" class="dropdown-content z-10 mt-2 w-80 rounded-box border border-base-300 bg-base-100 p-4 text-sm text-base-content shadow-lg space-y-2">
            <p>
              <span class="font-semibold">{gettext("Check-ins.")}</span>
              {gettext(
                "Every linked site reports to the console about every %{n} seconds, whether anyone is looking or not. That's what \"Online\" means: its last check-in arrived on time.",
                n: @delay
              )}
            </p>
            <p>
              <span class="font-semibold">{gettext("Live.")}</span>
              {gettext(
                "While someone has one of its pages open here, the site also keeps a direct connection and sends changes within a few seconds. It closes again a couple of minutes after the last viewer leaves."
              )}
            </p>
            <p class="text-base-content/60">
              {gettext(
                "A site the console can't reach directly (a laptop, a private network) goes live at its next check-in instead, unless its admin turned on \"Always stay connected\"."
              )}
            </p>
          </div>
        </div>
      </div>
    </div>
    """
  end

  # What the line at the top says: live, about to be, or only checking in (or not).
  defp mode(:online, :live), do: :live
  defp mode(:online, live) when live in [:connecting, :unreachable], do: :connecting
  defp mode(:online, _live), do: :checking_in
  defp mode(:stale, _live), do: :silent
  defp mode(_state, _live), do: :other

  defp dot_class(:live), do: "bg-success"
  defp dot_class(:connecting), do: "bg-info"
  defp dot_class(:checking_in), do: "bg-success/60"
  defp dot_class(:silent), do: "bg-warning"
  defp dot_class(_), do: "bg-base-300"

  defp mode_title(:live, _state), do: gettext("Live")
  defp mode_title(:connecting, _state), do: gettext("Online, connecting live…")
  defp mode_title(:checking_in, _state), do: gettext("Online")
  defp mode_title(:silent, _state), do: gettext("Not checking in")
  defp mode_title(_mode, state), do: state_label(state)

  attr(:mode, :atom, required: true)
  attr(:site, :map, required: true)
  attr(:delay, :integer, required: true)
  attr(:now, :any, required: true)

  defp mode_detail(%{mode: :live} = assigns) do
    ~H"""
    {gettext("changes arrive within a few seconds")} ·
    {gettext("last check-in")} <.ago datetime={@site.last_seen_at} now={@now} />
    """
  end

  defp mode_detail(%{mode: :connecting} = assigns) do
    ~H"""
    {gettext("showing the last check-in,")} <.ago datetime={@site.last_seen_at} now={@now} />
    """
  end

  defp mode_detail(%{mode: :checking_in} = assigns) do
    ~H"""
    {gettext("updates about every %{n} s", n: @delay)} ·
    {gettext("last check-in")} <.ago datetime={@site.last_seen_at} now={@now} />
    """
  end

  defp mode_detail(%{mode: :silent} = assigns) do
    ~H"""
    {gettext("last check-in")} <.ago datetime={@site.last_seen_at} now={@now} />.
    {gettext("The site may be down, or unable to reach the console.")}
    """
  end

  defp mode_detail(%{site: %{last_seen_at: nil}} = assigns),
    do: ~H|{gettext("No check-in yet")}|

  defp mode_detail(assigns) do
    ~H"""
    {gettext("last check-in")} <.ago datetime={@site.last_seen_at} now={@now} />
    """
  end

  attr(:view, :atom, required: true)
  attr(:report, :map, required: true)
  attr(:loading, :boolean, default: false)

  defp render_report(assigns), do: assigns.view.report(assigns)

  attr(:at, :any, default: nil)
  attr(:asking, :boolean, default: false)
  attr(:error, :any, default: nil)
  attr(:live_state, :atom, default: nil)
  attr(:now, :any, required: true)

  defp report_status(assigns) do
    ~H"""
    <div class="flex flex-wrap items-center gap-x-3 gap-y-1 text-xs text-base-content/60" id="report-status">
      <span :if={@at} class="[&_time]:pointer-events-none">
        {gettext("Report from")} <.ago datetime={@at} now={@now} />
      </span>
      <span :if={@asking and @at} class="flex items-center gap-1">
        <span class="loading loading-spinner loading-xs"></span> {gettext("Asking the site…")}
      </span>
      <span :if={@error && @at} class="text-warning flex items-center gap-2">
        {error_text(@error)}
        <button type="button" phx-click="retry_report" class="link">{gettext("Try again")}</button>
      </span>
    </div>
    """
  end

  defp waiting_text(_live, nil), do: gettext("Asking the site for its report…")

  defp waiting_text(:unreachable, :waiting),
    do:
      gettext(
        "Waiting for the site to connect. It does at its next check-in, within a few minutes, and the report appears then."
      )

  defp waiting_text(_live, :waiting), do: gettext("Waiting for the site to connect…")
  defp waiting_text(_live, error), do: error_text(error)

  defp error_text(reason) when reason in [:timeout, "timeout"],
    do: gettext("The site didn't answer in time.")

  defp error_text(:waiting), do: gettext("Waiting for the site to connect.")
  defp error_text(:unavailable), do: gettext("The site's link isn't active.")

  defp error_text(:version),
    do: gettext("The site sent a report this console can't read (a different version).")

  defp error_text("not_shared"), do: gettext("The site doesn't share this report now.")
  defp error_text("busy"), do: gettext("The site is busy with other questions.")
  defp error_text("too_large"), do: gettext("The site's answer was too large.")
  defp error_text(_), do: gettext("The site couldn't make the report.")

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

  defp fingerprint(nil), do: "—"

  defp fingerprint(key) do
    case Crypto.decode_public_key(key) do
      {:ok, bin} -> Crypto.fingerprint(bin)
      :error -> "—"
    end
  end
end
