defmodule PhoenixKitConsole.Web.ConsoleLive do
  @moduledoc """
  The console (`/admin/console`): the sites of an organisation, one site's details, and
  the organisation's members. One LiveView, patched by query:

    * `?org=<uuid>`: which organisation (default: the first, the personal one)
    * `?site=<uuid>`: a site's page
    * `?view=members`: the members

  Every list is read from the person's own memberships, so a foreign organisation or site
  simply doesn't open, and every action is checked again by the context function it calls
  (`PhoenixKitConsole.Authz`). The page follows the organisation's events (a check-in, a
  new site) and refreshes its state every 30 seconds, so "online" turns into "not checking
  in" on its own.
  """
  use PhoenixKitWeb, :live_view
  use Gettext, backend: PhoenixKitConsole.Gettext

  import PhoenixKitConsole.Web.Components
  import PhoenixKitConsole.Web.ItemCards

  alias PhoenixKit.ConsoleAgent.Crypto
  alias PhoenixKit.PubSub.Manager
  alias PhoenixKit.Utils.Routes
  alias PhoenixKitConsole.{Authz, Events, Items, Live, Orgs, Sites}
  alias PhoenixKitConsole.Schemas.Membership

  @tick_ms 30_000
  # Renews the viewer lease (120 s) while a site page stays open.
  @live_ms 45_000

  @impl true
  def mount(_params, _session, socket) do
    user = current_user(socket)
    if user, do: Orgs.ensure_personal_org(user)
    if connected?(socket), do: Process.send_after(self(), :tick, @tick_ms)

    {:ok,
     socket
     |> assign(:page_title, gettext("Console"))
     |> assign(:user, user)
     |> assign(:subscribed, nil)
     |> assign(:orgs, [])
     |> assign(:org, nil)
     |> assign(:role, nil)
     |> assign(:view, :sites)
     |> assign(:site, nil)
     |> assign(:live_state, nil)
     |> assign(:live_timer, false)
     |> assign(:reload_pending, false)
     |> assign(:sites, [])
     |> assign(:members, [])}
  end

  defp current_user(socket) do
    case socket.assigns[:phoenix_kit_current_scope] do
      %{user: %{uuid: _} = user} -> user
      _ -> socket.assigns[:phoenix_kit_current_user]
    end
  end

  @impl true
  def handle_params(params, _uri, socket) do
    {:noreply, socket |> assign(:params, params) |> load(params) |> want_live()}
  end

  # A site page asks for live values when it opens and every 45 s while it stays open;
  # other views ask for nothing (the lease runs out on its own).
  defp want_live(%{assigns: %{view: :site, site: %{} = site}} = socket) do
    if connected?(socket) do
      unless socket.assigns.live_timer, do: Process.send_after(self(), :live_want, @live_ms)
      assign(socket, live_state: Live.want(site), live_timer: true)
    else
      socket
    end
  end

  defp want_live(socket), do: socket

  defp load(%{assigns: %{user: nil}} = socket, _params), do: socket

  defp load(socket, params), do: socket |> load_view(params) |> put_trail()

  # The admin header's trail: Console, then the page (a site's name, Members).
  defp put_trail(%{assigns: %{view: :site, site: %{} = site}} = socket),
    do: trail(socket, site.name)

  defp put_trail(%{assigns: %{view: :members}} = socket), do: trail(socket, gettext("Members"))
  defp put_trail(socket), do: trail(socket, gettext("Sites"))

  defp trail(socket, title) do
    assign(socket,
      page_title: title,
      page_section: gettext("Console"),
      page_section_path: Routes.path("/admin/console")
    )
  end

  defp load_view(socket, params) do
    user = socket.assigns.user
    orgs = Orgs.list_for_user(user)

    {org, role} =
      Enum.find(orgs, List.first(orgs), fn {o, _} -> o.uuid == params["org"] end) || {nil, nil}

    socket = assign(socket, orgs: orgs, org: org, role: role) |> subscribe(org)

    cond do
      is_nil(org) ->
        socket

      params["view"] == "members" ->
        assign(socket, view: :members, site: nil, members: Orgs.members(org.uuid))

      is_binary(params["site"]) ->
        case Sites.get_site(org.uuid, params["site"]) do
          nil -> assign(socket, view: :sites, site: nil, sites: Sites.list_sites(org.uuid))
          site -> assign(socket, view: :site, site: site, live_state: Live.live_state(site))
        end

      true ->
        assign(socket, view: :sites, site: nil, sites: Sites.list_sites(org.uuid))
    end
  end

  defp subscribe(socket, nil), do: socket

  defp subscribe(%{assigns: %{subscribed: uuid}} = socket, %{uuid: uuid}), do: socket

  defp subscribe(socket, org) do
    if connected?(socket) do
      if socket.assigns.subscribed,
        do: Manager.unsubscribe(Events.org_topic(socket.assigns.subscribed))

      Events.subscribe_org(org.uuid)
    end

    assign(socket, :subscribed, org.uuid)
  end

  @impl true
  # Events reach every open page of the organisation; live values arrive every few seconds
  # per site. A page reloads at most twice a second, and a site page ignores another
  # site's live values.
  def handle_info({:phoenix_kit_console, :site_live, %{site_uuid: uuid}}, socket) do
    case socket.assigns do
      %{view: :site, site: %{uuid: ^uuid}} -> {:noreply, schedule_reload(socket)}
      %{view: :site} -> {:noreply, socket}
      _ -> {:noreply, schedule_reload(socket)}
    end
  end

  def handle_info({:phoenix_kit_console, _event, _payload}, socket),
    do: {:noreply, schedule_reload(socket)}

  def handle_info(:reload, socket) do
    socket = assign(socket, :reload_pending, false)
    {:noreply, load(socket, socket.assigns.params)}
  end

  def handle_info(:live_want, socket) do
    socket = assign(socket, :live_timer, false)
    {:noreply, want_live(socket)}
  end

  def handle_info(:tick, socket) do
    Process.send_after(self(), :tick, @tick_ms)
    {:noreply, load(socket, socket.assigns.params)}
  end

  def handle_info(_msg, socket), do: {:noreply, socket}

  defp schedule_reload(%{assigns: %{reload_pending: true}} = socket), do: socket

  defp schedule_reload(socket) do
    Process.send_after(self(), :reload, 500)
    assign(socket, :reload_pending, true)
  end

  @impl true
  def handle_event("select_org", %{"org" => org_uuid}, socket),
    do: {:noreply, push_patch(socket, to: path(%{"org" => org_uuid}))}

  def handle_event("create_org", %{"name" => name}, socket) do
    case Orgs.create_org(socket.assigns.user, %{name: String.trim(name), type: "team"}) do
      {:ok, org} ->
        {:noreply,
         socket
         |> put_flash(:info, gettext("Organisation created."))
         |> push_patch(to: path(%{"org" => org.uuid}))}

      {:error, _} ->
        {:noreply, put_flash(socket, :error, gettext("Give the organisation a name."))}
    end
  end

  def handle_event("revoke", %{"site" => site_uuid}, socket) do
    with_site(socket, site_uuid, fn site ->
      case Sites.revoke(site, socket.assigns.user) do
        :ok -> {:info, gettext("The site's link is revoked. It stops reporting.")}
        {:error, _} -> {:error, gettext("Only an owner can revoke a site.")}
      end
    end)
  end

  def handle_event("accept", %{"site" => site_uuid}, socket) do
    with_site(socket, site_uuid, fn site ->
      case Sites.accept_installation(site, socket.assigns.user) do
        :ok ->
          {:info, gettext("Accepted. The installation counts again from its next check-in.")}

        {:error, :forbidden} ->
          {:error, gettext("Only an owner can accept an installation.")}

        {:error, _} ->
          {:error, gettext("There is nothing to accept for this site now.")}
      end
    end)
  end

  def handle_event("add_member", %{"email" => email, "role" => role}, socket) do
    case Orgs.add_member(socket.assigns.org, email, role, socket.assigns.user) do
      {:ok, _} ->
        {:noreply, socket |> put_flash(:info, gettext("Member added.")) |> reload()}

      {:error, reason} ->
        {:noreply, socket |> put_flash(:error, member_error(reason)) |> reload()}
    end
  end

  def handle_event("change_role", %{"membership" => uuid, "role" => role}, socket) do
    case Orgs.change_role(socket.assigns.org, uuid, role, socket.assigns.user) do
      :ok ->
        {:noreply, socket |> put_flash(:info, gettext("Role changed.")) |> reload()}

      {:error, reason} ->
        {:noreply, socket |> put_flash(:error, member_error(reason)) |> reload()}
    end
  end

  def handle_event("remove_member", %{"membership" => uuid}, socket) do
    case Orgs.remove_member(socket.assigns.org, uuid, socket.assigns.user) do
      :ok ->
        {:noreply, socket |> put_flash(:info, gettext("Member removed.")) |> reload()}

      {:error, reason} ->
        {:noreply, socket |> put_flash(:error, member_error(reason)) |> reload()}
    end
  end

  def handle_event(_event, _params, socket), do: {:noreply, socket}

  defp with_site(%{assigns: %{org: nil}} = socket, _uuid, _fun), do: {:noreply, socket}

  defp with_site(socket, site_uuid, fun) do
    socket =
      case Sites.get_site(socket.assigns.org.uuid, site_uuid) do
        nil ->
          socket

        site ->
          case fun.(site) do
            {:info, msg} -> put_flash(socket, :info, msg)
            {:error, msg} -> put_flash(socket, :error, msg)
          end
      end

    {:noreply, reload(socket)}
  end

  defp reload(socket), do: load(socket, socket.assigns.params)

  defp member_error(:forbidden), do: gettext("Only an owner can change members.")
  defp member_error(:no_such_user), do: gettext("No account has that email address.")
  defp member_error(:already_member), do: gettext("That account is already a member.")
  defp member_error(:last_owner), do: gettext("An organisation needs at least one owner.")
  defp member_error(_), do: gettext("That didn't work.")

  defp path(query), do: Routes.path("/admin/console") <> "?" <> URI.encode_query(query)

  defp org_path(org, extra \\ %{}), do: path(Map.put(extra, "org", org.uuid))

  defp can?(assigns, action), do: Authz.grants(assigns.role || "") |> Enum.member?(action)

  defp fingerprint(nil), do: "—"

  defp fingerprint(key) do
    case Crypto.decode_public_key(key) do
      {:ok, bin} -> Crypto.fingerprint(bin)
      :error -> "—"
    end
  end

  defp when_text(nil), do: "—"
  defp when_text(%DateTime{} = dt), do: Calendar.strftime(dt, "%Y-%m-%d %H:%M UTC")

  defp role_label("owner"), do: gettext("Owner")
  defp role_label("admin"), do: gettext("Admin")
  defp role_label("member"), do: gettext("Member")
  defp role_label(other), do: other

  @impl true
  def render(assigns) do
    ~H"""
    <.page parent={assigns}>
      <div class="px-4 py-6 flex flex-col gap-6 max-w-5xl">
        <div class="flex items-center justify-between gap-3 flex-wrap">
          <h1 class="text-2xl font-semibold">{gettext("Console")}</h1>
          <form :if={length(@orgs) > 1} id="console-org-form" phx-change="select_org">
            <select name="org" class="select select-bordered select-sm">
              <option :for={{o, _} <- @orgs} value={o.uuid} selected={@org && o.uuid == @org.uuid}>
                {o.name}
              </option>
            </select>
          </form>
        </div>

        <div :if={@org} role="tablist" class="tabs tabs-border">
          <.link
            patch={org_path(@org)}
            role="tab"
            class={["tab", @view in [:sites, :site] && "tab-active"]}
          >
            {gettext("Sites")}
          </.link>
          <.link
            patch={org_path(@org, %{"view" => "members"})}
            role="tab"
            class={["tab", @view == :members && "tab-active"]}
          >
            {gettext("Members")}
          </.link>
        </div>

        <%= case @view do %>
          <% :sites -> %>
            <.sites_list sites={@sites} org={@org} business={can?(assigns, :view_business)} />
          <% :site -> %>
            <.site_detail
              site={@site}
              org={@org}
              can_manage={can?(assigns, :manage_sites)}
              business={can?(assigns, :view_business)}
              live_state={@live_state}
            />
          <% :members -> %>
            <.members_list
              members={@members}
              user={@user}
              can_manage={can?(assigns, :manage_members)}
            />
        <% end %>

        <details :if={@org} class="collapse collapse-arrow bg-base-200" id="console-new-org">
          <summary class="collapse-title text-sm">{gettext("New organisation")}</summary>
          <div class="collapse-content">
            <form id="console-create-org-form" phx-submit="create_org" class="flex gap-2">
              <input
                type="text"
                name="name"
                class="input input-bordered input-sm"
                placeholder={gettext("Name")}
              />
              <button type="submit" class="btn btn-sm">{gettext("Create")}</button>
            </form>
          </div>
        </details>
      </div>
    </.page>
    """
  end

  attr(:sites, :list, required: true)
  attr(:org, :map, required: true)
  attr(:business, :boolean, default: false)

  defp sites_list(assigns) do
    ~H"""
    <div id="console-sites">
      <div :if={@sites == []} class="card bg-base-100 border border-base-300">
        <div class="card-body text-sm text-base-content/70">
          <p>{gettext("No sites yet.")}</p>
          <p>
            {gettext(
              "To link a site, open its admin, go to Settings → Console, enter this console's address and press Connect."
            )}
          </p>
        </div>
      </div>
      <div :if={@sites != []} class="overflow-x-auto">
        <table class="table">
          <thead>
            <tr>
              <th>{gettext("Site")}</th>
              <th>{gettext("State")}</th>
              <th>{gettext("Last seen")}</th>
              <th>{gettext("PhoenixKit")}</th>
            </tr>
          </thead>
          <tbody>
            <tr :for={site <- @sites} id={"site-#{site.uuid}"} class="hover">
              <td>
                <.link patch={org_path(@org, %{"site" => site.uuid})} class="link link-hover font-medium">
                  {site.name}
                </.link>
                <div class="text-xs text-base-content/60 break-all">{site.url}</div>
              </td>
              <td>
                <div class="flex gap-1 flex-wrap items-center">
                  <.state_badge state={Sites.state(site)} />
                  <span
                    :for={attention <- List.wrap(Items.attention(site, business: @business))}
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
              </td>
              <td class="text-sm">{when_text(site.last_seen_at)}</td>
              <td class="text-sm">{site.phoenix_kit_version || "—"}</td>
            </tr>
          </tbody>
        </table>
      </div>
    </div>
    """
  end

  attr(:state, :atom, default: nil)

  defp live_badge(%{state: :live} = assigns) do
    ~H"""
    <span class="badge badge-success gap-1" id="live-badge" title={gettext("Values update as the site sends them")}>
      <span class="inline-block w-2 h-2 rounded-full bg-current animate-pulse"></span>
      {gettext("Live")}
    </span>
    """
  end

  defp live_badge(%{state: :connecting} = assigns) do
    ~H"""
    <span class="badge badge-ghost gap-1" id="live-badge">
      <span class="loading loading-dots loading-xs"></span> {gettext("Waiting for the site…")}
    </span>
    """
  end

  defp live_badge(assigns), do: ~H""

  attr(:site, :map, required: true)
  attr(:org, :map, required: true)
  attr(:can_manage, :boolean, required: true)
  attr(:business, :boolean, default: false)
  attr(:live_state, :atom, default: nil)

  defp site_detail(assigns) do
    link = Sites.current_link(assigns.site)

    assigns =
      assign(assigns,
        link: link,
        items: Items.for_site(assigns.site, link, business: assigns.business)
      )

    ~H"""
    <div class="flex flex-col gap-4" id={"site-detail-#{@site.uuid}"}>
      <div class="flex items-center gap-3 flex-wrap">
        <.link patch={org_path(@org)} class="btn btn-ghost btn-sm">← {gettext("Sites")}</.link>
        <h2 class="text-xl font-semibold">{@site.name}</h2>
        <.state_badge state={Sites.state(@site)} />
        <.live_badge state={@live_state} />
      </div>
      <p :if={@live_state == :unreachable} class="text-sm text-base-content/70" id="live-unreachable">
        {gettext(
          "The console can't start live view for this site itself: its address isn't https, or wake-up calls get no answer (a firewall, a private network, a password in front of it, or the site is paused). It still goes live at its next check-in, within a few minutes. To make it instant, the site's admin can turn on \"Always stay connected\" in its Settings → Console."
        )}
      </p>

      <div :if={Sites.state(@site) == :forked} class="alert alert-error text-sm">
        {gettext(
          "Two installations of this site checked in with the same link: its database was probably copied to another server (staging made from production). Nothing from it counts until you decide. Revoke the link, then link the copy you keep again."
        )}
      </div>
      <div :if={Sites.state(@site) == :quarantined} class="alert alert-warning text-sm">
        {gettext(
          "This site came back with an older state, as after a restore from backup (or a copy of a server that is gone). If you know why, accept the installation and it counts again."
        )}
      </div>

      <div class="card bg-base-100 border border-base-300">
        <div class="card-body">
          <dl class="grid grid-cols-[max-content_1fr] gap-x-6 gap-y-2 text-sm">
            <dt class="text-base-content/60">{gettext("Address")}</dt>
            <dd class="break-all">{@site.url}</dd>
            <dt class="text-base-content/60">{gettext("PhoenixKit")}</dt>
            <dd>{@site.phoenix_kit_version || "—"}</dd>
            <dt class="text-base-content/60">{gettext("Last seen")}</dt>
            <dd>{when_text(@site.last_seen_at)}</dd>
            <dt class="text-base-content/60">{gettext("Linked")}</dt>
            <dd>{when_text(@link && @link.activated_at)}</dd>
            <dt class="text-base-content/60">{gettext("Site key")}</dt>
            <dd class="font-mono text-xs break-all">{fingerprint(@link && @link.public_key)}</dd>
          </dl>
        </div>
      </div>

      <.item_cards items={@items} />

      <div :if={@can_manage and @site.status != "unlinked"} class="flex gap-2 flex-wrap">
        <button
          :if={Sites.state(@site) == :quarantined}
          type="button"
          phx-click="accept"
          phx-value-site={@site.uuid}
          class="btn btn-sm btn-primary"
        >
          {gettext("Accept this installation")}
        </button>
        <button
          type="button"
          phx-click="revoke"
          phx-value-site={@site.uuid}
          data-confirm={gettext("Revoke this site's link? It stops reporting until linked again.")}
          class="btn btn-sm btn-error btn-outline"
        >
          {gettext("Revoke link")}
        </button>
      </div>
    </div>
    """
  end

  attr(:members, :list, required: true)
  attr(:user, :map, required: true)
  attr(:can_manage, :boolean, required: true)

  defp members_list(assigns) do
    assigns = assign(assigns, :roles, Membership.roles())

    ~H"""
    <div class="flex flex-col gap-4" id="console-members">
      <div class="overflow-x-auto">
        <table class="table">
          <thead>
            <tr>
              <th>{gettext("Email")}</th>
              <th>{gettext("Role")}</th>
              <th :if={@can_manage}></th>
            </tr>
          </thead>
          <tbody>
            <tr :for={%{membership: m, email: email} <- @members} id={"member-#{m.uuid}"}>
              <td>{email}</td>
              <td>
                <form
                  :if={@can_manage}
                  id={"member-role-#{m.uuid}"}
                  phx-change="change_role"
                >
                  <input type="hidden" name="membership" value={m.uuid} />
                  <select name="role" class="select select-bordered select-xs">
                    <option :for={r <- @roles} value={r} selected={r == m.role}>
                      {role_label(r)}
                    </option>
                  </select>
                </form>
                <span :if={!@can_manage}>{role_label(m.role)}</span>
              </td>
              <td :if={@can_manage}>
                <button
                  type="button"
                  phx-click="remove_member"
                  phx-value-membership={m.uuid}
                  data-confirm={gettext("Remove this member?")}
                  class="btn btn-ghost btn-xs"
                >
                  {gettext("Remove")}
                </button>
              </td>
            </tr>
          </tbody>
        </table>
      </div>

      <form
        :if={@can_manage}
        id="console-add-member-form"
        phx-submit="add_member"
        class="flex gap-2 flex-wrap items-end"
      >
        <label class="form-control">
          <span class="label-text mb-1">{gettext("Email of an existing account")}</span>
          <input type="email" name="email" class="input input-bordered input-sm" />
        </label>
        <select name="role" class="select select-bordered select-sm">
          <option :for={r <- @roles} value={r} selected={r == "member"}>{role_label(r)}</option>
        </select>
        <button type="submit" class="btn btn-sm">{gettext("Add member")}</button>
      </form>
    </div>
    """
  end
end
