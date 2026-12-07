defmodule PhoenixKitConsole.Web.TeamLive do
  @moduledoc """
  Team (`/admin/console/team`): who else sees this organisation's sites, and in what role;
  and the organisations themselves (a person can belong to several, and start a new one
  here). Changes are checked again by `PhoenixKitConsole.Orgs`.
  """
  use PhoenixKitWeb, :live_view
  use Gettext, backend: PhoenixKitConsole.Gettext

  import PhoenixKitConsole.Web.Components

  alias PhoenixKitConsole.Orgs
  alias PhoenixKitConsole.Schemas.Membership
  alias PhoenixKitConsole.Web.Context

  @impl true
  def mount(_params, _session, socket) do
    {:ok,
     socket
     |> assign(user: Context.current_user(socket), members: [])
     |> Context.trail(gettext("Team"))}
  end

  @impl true
  def handle_params(params, _uri, socket),
    do: {:noreply, socket |> assign(:params, params) |> load()}

  defp load(socket) do
    socket = Context.assign_org(socket, socket.assigns.params)

    members =
      case socket.assigns.org do
        nil -> []
        org -> Orgs.members(org.uuid)
      end

    assign(socket, :members, members)
  end

  @impl true
  def handle_info({:phoenix_kit_console, _event, _payload}, socket), do: {:noreply, load(socket)}
  def handle_info(_msg, socket), do: {:noreply, socket}

  @impl true
  def handle_event("select_org", %{"org" => org_uuid}, socket),
    do:
      {:noreply,
       push_patch(socket, to: Context.team_path(%{uuid: org_uuid}, socket.assigns.orgs))}

  def handle_event("create_org", %{"name" => name}, socket) do
    case Orgs.create_org(socket.assigns.user, %{name: String.trim(name), type: "team"}) do
      {:ok, org} ->
        orgs = Orgs.list_for_user(socket.assigns.user)

        {:noreply,
         socket
         |> put_flash(:info, gettext("Organisation created."))
         |> push_patch(to: Context.team_path(org, orgs))}

      {:error, _} ->
        {:noreply, put_flash(socket, :error, gettext("Give the organisation a name."))}
    end
  end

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
  def render(assigns) do
    assigns =
      assign(assigns,
        roles: Membership.roles(),
        can_manage: Context.can?(assigns, :manage_members)
      )

    ~H"""
    <div class="flex flex-col w-full px-4 pt-2 pb-4 gap-4" id="console-team">
      <.org_picker orgs={@orgs} org={@org} />

      <.table_default id="console-members" size="sm">
        <:toolbar_title>
          <span class="text-sm text-base-content/70">
            {gettext("People who see this organisation's sites.")}
          </span>
        </:toolbar_title>
        <.table_default_header>
          <.table_default_row>
            <.table_default_header_cell>{gettext("Email")}</.table_default_header_cell>
            <.table_default_header_cell>{gettext("Role")}</.table_default_header_cell>
            <.table_default_header_cell :if={@can_manage}></.table_default_header_cell>
          </.table_default_row>
        </.table_default_header>
        <.table_default_body>
          <.table_default_row :for={%{membership: m, email: email} <- @members} id={"member-#{m.uuid}"}>
            <.table_default_cell>{email}</.table_default_cell>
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
                class="btn btn-ghost btn-xs"
              >
                {gettext("Remove")}
              </button>
            </.table_default_cell>
          </.table_default_row>
        </.table_default_body>
      </.table_default>

      <div class="grid gap-4 lg:grid-cols-2">
        <div :if={@can_manage} class="card bg-base-100 shadow-sm">
          <div class="card-body gap-3">
            <h2 class="card-title text-base">{gettext("Add a member")}</h2>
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
          </div>
        </div>

        <div class="card bg-base-100 shadow-sm">
          <div class="card-body gap-3">
            <h2 class="card-title text-base">{gettext("New organisation")}</h2>
            <p class="text-sm text-base-content/70">
              {gettext("A separate group of sites with its own members, such as one for a client.")}
            </p>
            <form id="console-create-org-form" phx-submit="create_org" class="flex gap-2">
              <input
                type="text"
                name="name"
                class="input input-bordered input-sm flex-1"
                placeholder={gettext("Name")}
              />
              <button type="submit" class="btn btn-sm">{gettext("Create")}</button>
            </form>
          </div>
        </div>
      </div>
    </div>
    """
  end
end
