defmodule PhoenixKitConsole.Web.TeamLive do
  @moduledoc """
  A site's Team (`/admin/console/sites/:id/team`): the people who see it, and in what role.

  The team belongs to the organisation that owns the site, so it is the same on each of
  that organisation's sites; the page says so when there is more than one. Changes are
  checked again by `PhoenixKitConsole.Orgs`. A site outside the person's organisations
  doesn't open (back to the console).
  """
  use PhoenixKitWeb, :live_view
  use Gettext, backend: PhoenixKitConsole.Gettext

  alias PhoenixKitConsole.{Orgs, Sites}
  alias PhoenixKitConsole.Schemas.Membership
  alias PhoenixKitConsole.Web.Context

  @impl true
  def mount(_params, _session, socket) do
    {:ok, assign(socket, user: Context.current_user(socket), site: nil, members: [])}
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
        {:noreply, Context.site_trail(socket, site, gettext("Team"))}
    end
  end

  defp load(socket) do
    socket = Context.assign_site(socket, socket.assigns.site_id)

    case socket.assigns.org do
      nil ->
        socket

      org ->
        site_count =
          org.uuid |> Sites.list_sites() |> Enum.count(&(&1.status != "unlinked"))

        assign(socket, members: Orgs.members(org.uuid), site_count: site_count)
    end
  end

  @impl true
  def handle_info({:phoenix_kit_console, _event, _payload}, socket), do: {:noreply, load(socket)}
  def handle_info(_msg, socket), do: {:noreply, socket}

  @impl true
  def handle_event("add_member", %{"email" => email, "role" => role}, socket) do
    result(
      socket,
      Orgs.add_member(socket.assigns.org, email, role, socket.assigns.user),
      gettext("Member added.")
    )
  end

  def handle_event("change_role", %{"membership" => uuid, "role" => role}, socket) do
    result(
      socket,
      Orgs.change_role(socket.assigns.org, uuid, role, socket.assigns.user),
      gettext("Role changed.")
    )
  end

  def handle_event("remove_member", %{"membership" => uuid}, socket) do
    result(
      socket,
      Orgs.remove_member(socket.assigns.org, uuid, socket.assigns.user),
      gettext("Member removed.")
    )
  end

  def handle_event(_event, _params, socket), do: {:noreply, socket}

  defp result(socket, {:error, reason}, _ok),
    do: {:noreply, socket |> put_flash(:error, member_error(reason)) |> load()}

  defp result(socket, _ok_result, ok), do: {:noreply, socket |> put_flash(:info, ok) |> load()}

  defp member_error(:forbidden), do: gettext("Only an owner can change members.")
  defp member_error(:no_such_user), do: gettext("No account has that email address.")
  defp member_error(:already_member), do: gettext("That account is already a member.")
  defp member_error(:last_owner), do: gettext("An organisation needs at least one owner.")
  defp member_error(_), do: gettext("That didn't work.")

  defp role_label("owner"), do: gettext("Owner")
  defp role_label("admin"), do: gettext("Admin")
  defp role_label("member"), do: gettext("Member")
  defp role_label(other), do: other

  @impl true
  def render(%{site: nil} = assigns), do: ~H""

  def render(assigns) do
    assigns =
      assign(assigns,
        roles: Membership.roles(),
        can_manage: Context.can?(assigns, :manage_members)
      )

    ~H"""
    <div class="container flex flex-col mx-auto px-4 py-6" id="console-team">
      <div class="w-full max-w-3xl mx-auto space-y-6">
        <p class="text-sm text-base-content/70" id="team-scope">
          <%= cond do %>
            <% @site_count > 1 and @org.type == "personal" -> %>
              {gettext(
                "The same team sees all %{count} sites of this personal organisation.",
                count: @site_count
              )}
            <% @site_count > 1 -> %>
              {gettext("The same team sees all %{count} sites of %{org}.",
                org: @org.name,
                count: @site_count
              )}
            <% true -> %>
              {gettext("The people who see this site, and what each of them may do.")}
          <% end %>
        </p>

        <.table_default id="console-members" size="sm">
          <.table_default_header>
            <.table_default_row>
              <.table_default_header_cell lead>{gettext("Email")}</.table_default_header_cell>
              <.table_default_header_cell>{gettext("Role")}</.table_default_header_cell>
              <.table_default_header_cell :if={@can_manage}></.table_default_header_cell>
            </.table_default_row>
          </.table_default_header>
          <.table_default_body>
            <.table_default_row :for={%{membership: m, email: email} <- @members} id={"member-#{m.uuid}"}>
              <.table_default_cell lead class="break-all">{email}</.table_default_cell>
              <.table_default_cell>
                <form :if={@can_manage} id={"member-role-#{m.uuid}"} phx-change="change_role">
                  <input type="hidden" name="membership" value={m.uuid} />
                  <select name="role" class="select select-bordered select-xs">
                    <option :for={r <- @roles} value={r} selected={r == m.role}>{role_label(r)}</option>
                  </select>
                </form>
                <span :if={!@can_manage}>{role_label(m.role)}</span>
              </.table_default_cell>
              <.table_default_cell :if={@can_manage} class="text-right">
                <button
                  type="button"
                  phx-click="remove_member"
                  phx-value-membership={m.uuid}
                  data-confirm={gettext("Remove this member?")}
                  class="btn btn-ghost btn-xs text-error"
                >
                  {gettext("Remove")}
                </button>
              </.table_default_cell>
            </.table_default_row>
          </.table_default_body>
        </.table_default>

        <.form_section :if={@can_manage} title={gettext("Add a member")} icon="hero-user-plus">
          <form id="console-add-member-form" phx-submit="add_member" class="flex gap-2 flex-wrap items-end">
            <label class="form-control flex-1 min-w-48">
              <span class="label-text mb-1 text-sm">{gettext("Email of an existing account")}</span>
              <input type="email" name="email" class="input input-bordered input-sm w-full" />
            </label>
            <select name="role" class="select select-bordered select-sm">
              <option :for={r <- @roles} value={r} selected={r == "member"}>{role_label(r)}</option>
            </select>
            <button type="submit" class="btn btn-primary btn-sm">{gettext("Add")}</button>
          </form>
        </.form_section>
      </div>
    </div>
    """
  end
end
