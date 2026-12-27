defmodule PhoenixKitConsole.Web.TeamLive do
  @moduledoc """
  A site's Team (`/admin/console/sites/:id/team`, `:index`) or an organisation's
  (`/admin/console/orgs/:id/team`, `:org`, opened from the console's organisation headings,
  so a team organisation with no site yet, or only revoked ones, can still manage its people):
  the accounts of this console that see its sites, and at which of three levels
  (`PhoenixKitConsole.Authz`):

    * **Owner**: everything: the team, and linking and revoking sites
    * **Operator**: sees everything and can approve new sites into the organisation
    * **Viewer**: sees everything, changes nothing

  The team belongs to the organisation that owns the site, so it is the same on each of
  that organisation's sites; the page says so when there is more than one. Changes are
  checked again by `PhoenixKitConsole.Orgs`. A site or organisation outside the person's
  organisations doesn't open (back to the console), and membership is read again on every
  reload, so someone removed meanwhile is sent back too.

  Adding someone is an invitation (`PhoenixKitConsole.Orgs.invite/4`): it shows as the email
  alone and becomes a membership, with name and picture, when that account accepts it in the console.
  Someone who may see this website's users (Owner, or the Users permission) picks the
  account by name or email (core's `<.search_picker>`); anyone else types an email, so a
  customer of a public console can neither browse its accounts nor learn whether an email
  has one.
  """
  use PhoenixKitWeb, :live_view
  use Gettext, backend: PhoenixKitConsole.Gettext

  alias PhoenixKit.Users.Auth
  alias PhoenixKit.Users.Auth.{Scope, User}
  alias PhoenixKitConsole.{Orgs, Sites}
  alias PhoenixKitConsole.Schemas.Membership
  alias PhoenixKitConsole.Web.Context

  @impl true
  def mount(_params, _session, socket) do
    {:ok,
     assign(socket,
       user: Context.current_user(socket),
       site: nil,
       org: nil,
       site_count: 0,
       members: [],
       invites: [],
       add_user: nil,
       add_role: "viewer",
       can_search: site_admin?(socket.assigns[:phoenix_kit_current_scope])
     )}
  end

  # Searching every account is for whoever may already see this website's users.
  defp site_admin?(scope), do: Scope.owner?(scope) or Scope.has_module_access?(scope, "users")

  @impl true
  def handle_params(%{"id" => id}, _uri, socket) do
    {:noreply, socket |> assign(:target_id, id) |> load()}
  end

  # The site's page, or the organisation's: either way the organisation comes from the
  # person's own memberships, read again on every reload.
  defp resolve(%{assigns: %{live_action: :org, target_id: id}} = socket),
    do: Context.assign_org(socket, id)

  defp resolve(socket), do: Context.assign_site(socket, socket.assigns.target_id)

  defp load(socket) do
    socket = resolve(socket)

    case socket.assigns.org do
      nil ->
        socket

      org ->
        socket
        |> put_trail()
        |> assign(
          members: Orgs.members(org.uuid),
          invites: Orgs.invites(org.uuid),
          site_count: Sites.count_linked(org.uuid)
        )
    end
  end

  defp put_trail(%{assigns: %{site: nil, org: org}} = socket),
    do: Context.trail(socket, gettext("Team"), [%{label: org.name, path: Context.sites_path()}])

  defp put_trail(socket), do: Context.site_trail(socket, socket.assigns.site, gettext("Team"))

  # A check-in or a live value changes nothing shown here, and a site that streams sends one
  # a second to every open page of its organisation: only the other events re-read the team.
  @impl true
  def handle_info({:phoenix_kit_console, event, _payload}, socket)
      when event in [:site_live, :site_checked_in],
      do: {:noreply, socket}

  def handle_info({:phoenix_kit_console, _event, _payload}, socket), do: {:noreply, load(socket)}
  def handle_info(_msg, socket), do: {:noreply, socket}

  # Access lost (the page is on its way back to the console): nothing to act on. Every
  # change is checked again in `Orgs` anyway; this only keeps a late event from crashing.
  @impl true
  def handle_event(_event, _params, %{assigns: %{org: nil}} = socket), do: {:noreply, socket}

  def handle_event("member_search", %{"q" => q} = params, socket) when is_binary(q) do
    rows = if socket.assigns.can_search, do: search_rows(q, socket), else: []

    {:noreply,
     push_event(socket, "member_results", %{
       q: q,
       results: rows,
       has_more: false,
       id: params["id"]
     })}
  end

  def handle_event("member_pick", %{"uuid" => uuid, "label" => label} = params, socket)
      when is_binary(uuid) and is_binary(label) do
    {:noreply,
     socket
     |> push_event("member_staged", %{id: params["id"]})
     |> assign(add_user: %{uuid: uuid, label: label})}
  end

  def handle_event("member_unpick", _params, socket),
    do: {:noreply, assign(socket, add_user: nil)}

  def handle_event("pick_role", %{"role" => role}, socket),
    do: {:noreply, assign(socket, add_role: valid_role(role))}

  def handle_event("add_member", params, socket) do
    role = valid_role(params["role"])

    case added_email(params, socket) do
      nil ->
        {:noreply, put_flash(socket, :error, gettext("Pick the person to add."))}

      email ->
        case Orgs.invite(socket.assigns.org, email, role, socket.assigns.user) do
          {:ok, _} ->
            {:noreply,
             socket
             |> assign(add_user: nil, add_role: "viewer")
             |> put_flash(
               :info,
               gettext(
                 "Invited %{email}. They join when they accept it in the console, with that email address confirmed.",
                 email: String.downcase(String.trim(email))
               )
             )
             |> load()}

          error ->
            result(socket, error, nil)
        end
    end
  end

  def handle_event("change_role", %{"membership" => uuid, "role" => role}, socket) do
    result(
      socket,
      Orgs.change_role(socket.assigns.org, uuid, role, socket.assigns.user),
      gettext("Access level changed.")
    )
  end

  def handle_event("change_invite_role", %{"invite" => uuid, "role" => role}, socket) do
    result(
      socket,
      Orgs.change_invite_role(socket.assigns.org, uuid, role, socket.assigns.user),
      gettext("Access level changed.")
    )
  end

  def handle_event("cancel_invite", %{"invite" => uuid}, socket) do
    result(
      socket,
      Orgs.cancel_invite(socket.assigns.org, uuid, socket.assigns.user),
      gettext("Invitation cancelled.")
    )
  end

  def handle_event("remove_member", %{"membership" => uuid}, socket) do
    # An owner removing their own row has left: the page they are on is no longer theirs.
    own? =
      Enum.any?(
        socket.assigns.members,
        &(&1.membership.uuid == uuid and &1.membership.user_uuid == socket.assigns.user.uuid)
      )

    case Orgs.remove_member(socket.assigns.org, uuid, socket.assigns.user) do
      :ok when own? -> left(socket)
      other -> result(socket, other, gettext("Removed from the team."))
    end
  end

  def handle_event("leave_org", _params, socket) do
    case Orgs.leave(socket.assigns.org, socket.assigns.user) do
      :ok -> left(socket)
      error -> result(socket, error, nil)
    end
  end

  def handle_event("rename_org", %{"name" => name}, socket) do
    case Orgs.rename(socket.assigns.org, name, socket.assigns.user) do
      {:ok, org} ->
        {:noreply,
         socket
         |> put_flash(:info, gettext("The organisation is now called %{org}.", org: org.name))
         |> load()}

      error ->
        result(socket, error, nil)
    end
  end

  def handle_event("delete_org", _params, socket) do
    case Orgs.delete_org(socket.assigns.org, socket.assigns.user) do
      :ok ->
        {:noreply,
         socket
         |> put_flash(:info, gettext("%{org} was deleted.", org: socket.assigns.org.name))
         |> push_navigate(to: Context.sites_path())}

      error ->
        result(socket, error, nil)
    end
  end

  def handle_event(_event, _params, socket), do: {:noreply, socket}

  defp left(socket) do
    {:noreply,
     socket
     |> put_flash(:info, gettext("You left %{org}.", org: socket.assigns.org.name))
     |> push_navigate(to: Context.sites_path())}
  end

  # The picked account (only for someone allowed to search), else the typed email.
  defp added_email(%{"user" => uuid}, %{assigns: %{can_search: true}})
       when is_binary(uuid) and uuid != "" do
    case Ecto.UUID.cast(uuid) do
      {:ok, uuid} ->
        case Auth.get_user(uuid) do
          %{email: email} -> email
          _ -> nil
        end

      :error ->
        nil
    end
  end

  defp added_email(%{"email" => email}, _socket) when is_binary(email) do
    case String.trim(email) do
      "" -> nil
      email -> email
    end
  end

  defp added_email(_params, _socket), do: nil

  defp search_rows(q, socket) do
    in_team = MapSet.new(socket.assigns.members, & &1.membership.user_uuid)
    invited = MapSet.new(socket.assigns.invites, & &1.email)

    q
    |> Auth.search_users()
    |> Enum.reject(
      &(MapSet.member?(in_team, &1.uuid) or
          MapSet.member?(invited, String.downcase(&1[:email] || "")))
    )
    |> Enum.map(fn u ->
      name = person_name(u)

      %{
        kind: "user",
        uuid: u.uuid,
        label: name,
        sublabel: if(name != u[:email], do: u[:email]),
        icon: "hero-user"
      }
    end)
  end

  defp person_name(u) do
    full = [u[:first_name], u[:last_name]] |> Enum.reject(&(&1 in [nil, ""])) |> Enum.join(" ")

    cond do
      full != "" -> full
      u[:username] not in [nil, ""] -> u.username
      true -> u[:email] || ""
    end
  end

  defp valid_role(role) do
    if role in Membership.roles(), do: role, else: "viewer"
  end

  defp result(socket, {:error, reason}, _ok),
    do: {:noreply, socket |> put_flash(:error, member_error(reason)) |> load()}

  defp result(socket, _ok_result, ok), do: {:noreply, socket |> put_flash(:info, ok) |> load()}

  defp member_error(:forbidden), do: gettext("Only an owner can change the team.")
  defp member_error(:no_such_user), do: gettext("No account here has that email address.")
  defp member_error(:already_member), do: gettext("That account is already in the team.")
  defp member_error(:already_invited), do: gettext("That email is already invited.")
  defp member_error(:invalid_email), do: gettext("That isn't an email address.")

  defp member_error(:too_many_invites),
    do:
      gettext(
        "This organisation already has %{count} open invitations. Cancel some before inviting more.",
        count: Orgs.open_invites_per_org()
      )

  defp member_error(:too_many_invites_sent),
    do:
      gettext("You have sent %{count} invitations in the last hour. Try again later.",
        count: Orgs.invites_per_hour()
      )

  defp member_error(:org_name), do: gettext("The organisation needs a name.")

  defp member_error(:personal_owner),
    do:
      gettext("Your personal sites have one owner. To share ownership, use a team organisation.")

  defp member_error(:not_found), do: gettext("That has changed in the meantime.")
  defp member_error(:last_owner), do: gettext("The team needs at least one owner.")

  defp member_error(:has_sites),
    do: gettext("Only an organisation without sites can be deleted. Revoke its sites first.")

  defp member_error(:recent_approvals),
    do:
      gettext(
        "A site was approved into this organisation in the last hour. It can be deleted an hour after the last approval."
      )

  defp member_error(:personal_org),
    do: gettext("Your personal organisation can't be left or deleted.")

  defp member_error(_), do: gettext("That didn't work.")

  @doc false
  def role_label("owner"), do: gettext("Owner")
  def role_label("operator"), do: gettext("Operator")
  def role_label("viewer"), do: gettext("Viewer")
  def role_label(other), do: other

  defp role_text("owner"), do: gettext("Everything: the team, and linking and revoking sites.")

  defp role_text("operator"),
    do: gettext("Sees everything and can approve new sites into the organisation.")

  defp role_text("viewer"), do: gettext("Sees everything, changes nothing.")
  defp role_text(_), do: ""

  defp role_icon("owner"), do: "hero-key"
  defp role_icon("operator"), do: "hero-command-line"
  defp role_icon(_), do: "hero-eye"

  defp member_name(%{user: %User{} = user}), do: User.display_name(user)
  defp member_name(%{email: email}), do: email

  # The address mail reaches them at, never the placeholder login of an organisation account.
  defp member_email(%{user: %User{} = user}), do: User.delivery_email(user)
  defp member_email(%{email: email}), do: email

  @impl true
  def render(%{org: nil} = assigns), do: ~H""

  def render(assigns) do
    assigns =
      assign(assigns,
        roles: Membership.roles(),
        # The levels that can be given: a personal organisation keeps its one owner.
        levels:
          if(assigns.org && assigns.org.type == "personal",
            do: Membership.roles() -- ["owner"],
            else: Membership.roles()
          ),
        can_manage: Context.can?(assigns, :manage_members),
        me: assigns.user && assigns.user.uuid,
        owners: Enum.count(assigns.members, &(&1.membership.role == "owner"))
      )

    # The last owner can't leave (they delete it, or make someone else owner first), which
    # covers the owner of a personal organisation; someone invited into one can.
    assigns =
      assign(assigns,
        sole_owner:
          assigns.owners == 1 and
            Enum.any?(
              assigns.members,
              &(&1.membership.user_uuid == assigns.me and &1.membership.role == "owner")
            )
      )

    ~H"""
    <div class="container flex flex-col mx-auto px-4 py-6" id="console-team">
      <div class="w-full max-w-3xl mx-auto space-y-6">
        <p class="text-sm text-base-content/70" id="team-scope">
          <%= cond do %>
            <% is_nil(@site) and @site_count == 0 -> %>
              {gettext(
                "%{org} has no sites yet. The people here will see every site linked into it, and what each of them may do is set below.",
                org: @org.name
              )}
            <% is_nil(@site) and @org.type == "personal" -> %>
              {gettext("The people who see your sites, and what each of them may do.")}
            <% is_nil(@site) -> %>
              {gettext("The people who see the sites of %{org}, and what each of them may do.",
                org: @org.name
              )}
            <% @site_count > 1 and @org.type == "personal" -> %>
              {gettext(
                "The people who see your %{count} sites. The same team sees all of them.",
                count: @site_count
              )}
            <% @site_count > 1 -> %>
              {gettext("The people who see the %{count} sites of %{org}. The same team sees all of them.",
                org: @org.name,
                count: @site_count
              )}
            <% true -> %>
              {gettext("The people who see this site, and what each of them may do.")}
          <% end %>
        </p>

        <div class="card border border-base-300 bg-base-100" id="console-members">
          <div class="divide-y divide-base-200">
            <div
              :for={%{membership: m} = member <- @members}
              class="flex items-center gap-3 px-4 py-3"
              id={"member-#{m.uuid}"}
            >
              <.user_avatar :if={member.user} user={member.user} size="sm" />
              <div class="min-w-0 flex-1">
                <p class="text-sm font-medium truncate">
                  {member_name(member)}
                  <span :if={m.user_uuid == @me} class="text-base-content/50 font-normal">
                    ({gettext("you")})
                  </span>
                </p>
                <p :if={member_email(member)} class="text-xs text-base-content/60 truncate">
                  {member_email(member)}
                </p>
              </div>
              <% sole_owner = m.role == "owner" and @owners == 1 %>
              <span
                :if={@can_manage and sole_owner}
                class="badge badge-ghost gap-1 shrink-0"
                title={gettext("The team needs at least one owner. Make someone else an owner first.")}
              >
                <.icon name="hero-key" class="h-3.5 w-3.5" /> {role_label("owner")}
              </span>
              <form
                :if={@can_manage and not sole_owner}
                id={"member-role-#{m.uuid}"}
                phx-change="change_role"
                class="w-36 shrink-0"
              >
                <input type="hidden" name="membership" value={m.uuid} />
                <.select
                  name="role"
                  value={m.role}
                  class="select-sm"
                  aria-label={gettext("Access level")}
                  options={for r <- @levels, do: {role_label(r), r}}
                />
              </form>
              <span :if={!@can_manage} class="badge badge-ghost gap-1 shrink-0">
                <.icon name={role_icon(m.role)} class="h-3.5 w-3.5" /> {role_label(m.role)}
              </span>
              <button
                :if={@can_manage and not sole_owner}
                type="button"
                phx-click="remove_member"
                phx-value-membership={m.uuid}
                class="btn btn-ghost btn-xs btn-circle text-error shrink-0"
                aria-label={gettext("Remove from the team")}
                {confirm_attrs(
                  gettext("%{name} will no longer see these sites.", name: member_name(member)),
                  title: gettext("Remove from the team?"),
                  label: gettext("Remove"),
                  danger: true
                )}
              >
                <.icon name="hero-x-mark" class="h-4 w-4" />
              </button>
            </div>
            <div
              :for={invite <- @invites}
              class="flex items-center gap-3 px-4 py-3"
              id={"invite-#{invite.uuid}"}
            >
              <div class="flex h-8 w-8 shrink-0 items-center justify-center rounded-full border border-dashed border-base-content/30 text-base-content/40">
                <.icon name="hero-envelope" class="h-4 w-4" />
              </div>
              <div class="min-w-0 flex-1">
                <p class="text-sm font-medium truncate">{invite.email}</p>
                <p class="text-xs text-base-content/60">
                  {gettext("Invited · joins when they accept it in the console, with this email confirmed")}
                </p>
              </div>
              <form
                :if={@can_manage}
                id={"invite-role-#{invite.uuid}"}
                phx-change="change_invite_role"
                class="w-36 shrink-0"
              >
                <input type="hidden" name="invite" value={invite.uuid} />
                <.select
                  name="role"
                  value={invite.role}
                  class="select-sm"
                  aria-label={gettext("Access level")}
                  options={for r <- @levels, do: {role_label(r), r}}
                />
              </form>
              <span :if={!@can_manage} class="badge badge-ghost gap-1 shrink-0">
                <.icon name={role_icon(invite.role)} class="h-3.5 w-3.5" /> {role_label(invite.role)}
              </span>
              <button
                :if={@can_manage}
                type="button"
                phx-click="cancel_invite"
                phx-value-invite={invite.uuid}
                class="btn btn-ghost btn-xs btn-circle text-error shrink-0"
                aria-label={gettext("Cancel the invitation")}
                {confirm_attrs(
                  gettext("%{email} won't be able to join with it.", email: invite.email),
                  title: gettext("Cancel the invitation?"),
                  label: gettext("Cancel invitation"),
                  danger: true
                )}
              >
                <.icon name="hero-x-mark" class="h-4 w-4" />
              </button>
            </div>
          </div>
        </div>

        <.form_section :if={@can_manage} title={gettext("Invite someone")} icon="hero-user-plus">
          <form id="console-add-member-form" phx-submit="add_member" class="space-y-4">
            <div :if={@can_search}>
              <span class="fieldset-legend mb-1 block text-sm">{gettext("Person")}</span>
              <input type="hidden" name="user" value={@add_user && @add_user.uuid} />
              <.search_picker
                id="add-member-person"
                dropdown_id="add-member-person-list"
                search_event="member_search"
                results_event="member_results"
                pick_event="member_pick"
                staged_event="member_staged"
                chosen={@add_user && @add_user.label}
                clear_event="member_unpick"
                clear_label={gettext("Clear")}
                close_on_pick
                row_layout="stacked"
                placeholder={gettext("Type a name or email…")}
                class="input input-sm w-full"
                searching_label={gettext("Searching…")}
                no_matches_label={gettext("No matches")}
              />
            </div>
            <label :if={!@can_search} class="block">
              <span class="fieldset-legend mb-1 block text-sm">{gettext("Email")}</span>
              <input
                type="email"
                name="email"
                required
                placeholder={gettext("name@example.com")}
                class="input input-sm w-full"
              />
              <span class="mt-1 block text-xs text-base-content/60">
                {gettext(
                  "If they have an account here, they get a notification. They join when they accept the invitation in the console, once that email address is confirmed."
                )}
              </span>
            </label>

            <fieldset>
              <legend class="fieldset-legend mb-2 text-sm">{gettext("Access level")}</legend>
              <div
                class={[
                  "grid gap-2",
                  if(length(@levels) == 3, do: "sm:grid-cols-3", else: "sm:grid-cols-2")
                ]}
                id="add-member-levels"
              >
                <label
                  :for={r <- Enum.reverse(@levels)}
                  class={[
                    "flex cursor-pointer flex-col gap-1 rounded-lg border p-3 transition-colors",
                    "has-[:focus-visible]:outline-2 has-[:focus-visible]:outline-primary",
                    if(r == @add_role,
                      do: "border-primary bg-primary/5",
                      else: "border-base-300 hover:border-base-content/30"
                    )
                  ]}
                >
                  <input
                    type="radio"
                    name="role"
                    value={r}
                    checked={r == @add_role}
                    phx-click="pick_role"
                    phx-value-role={r}
                    class="sr-only"
                  />
                  <span class="flex items-center gap-2 text-sm font-semibold">
                    <.icon name={role_icon(r)} class="h-4 w-4" /> {role_label(r)}
                  </span>
                  <span class="text-xs text-base-content/60">{role_text(r)}</span>
                </label>
              </div>
            </fieldset>

            <div class="flex justify-end">
              <button type="submit" class="btn btn-primary btn-sm" phx-disable-with={gettext("Adding…")}>
                <.icon name="hero-envelope" class="h-4 w-4" /> {gettext("Invite")}
              </button>
            </div>
          </form>
        </.form_section>

        <.form_section
          :if={@org.type == "team" and @can_manage}
          title={gettext("Organisation name")}
          icon="hero-pencil-square"
        >
          <form id="rename-org-form" phx-submit="rename_org" class="flex flex-wrap items-end gap-2">
            <label class="min-w-0 flex-1">
              <span class="sr-only">{gettext("Organisation name")}</span>
              <input
                type="text"
                name="name"
                value={@org.name}
                required
                maxlength="200"
                class="input input-sm w-full"
              />
            </label>
            <button type="submit" class="btn btn-sm" phx-disable-with={gettext("Saving…")}>
              {gettext("Rename")}
            </button>
          </form>
        </.form_section>

        <div
          :if={not @sole_owner or (@org.type == "team" and @can_manage and @site_count == 0)}
          class="flex flex-wrap justify-end gap-2"
          id="team-org-actions"
        >
          <button
            :if={not @sole_owner}
            type="button"
            id="leave-org"
            phx-click="leave_org"
            class="btn btn-ghost btn-sm text-error"
            {confirm_attrs(
              gettext("You will no longer see the sites of %{org}.", org: @org.name),
              title: gettext("Leave the organisation?"),
              label: gettext("Leave"),
              danger: true
            )}
          >
            <.icon name="hero-arrow-right-start-on-rectangle" class="h-4 w-4" /> {gettext(
              "Leave the organisation"
            )}
          </button>
          <button
            :if={@org.type == "team" and @can_manage and @site_count == 0}
            type="button"
            id="delete-org"
            phx-click="delete_org"
            class="btn btn-ghost btn-sm text-error"
            {confirm_attrs(
              gettext("%{org} and its team and invitations go. It has no sites.", org: @org.name),
              title: gettext("Delete the organisation?"),
              label: gettext("Delete"),
              danger: true
            )}
          >
            <.icon name="hero-trash" class="h-4 w-4" /> {gettext("Delete the organisation")}
          </button>
        </div>

        <div :if={!@can_manage} class="grid gap-2 sm:grid-cols-3 text-xs" id="team-levels">
          <div :for={r <- @roles} class="rounded-lg border border-base-300 p-3">
            <p class="flex items-center gap-2 text-sm font-semibold">
              <.icon name={role_icon(r)} class="h-4 w-4" /> {role_label(r)}
            </p>
            <p class="mt-1 text-base-content/60">{role_text(r)}</p>
          </div>
        </div>
      </div>
    </div>
    """
  end
end
