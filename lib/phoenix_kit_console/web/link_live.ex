defmodule PhoenixKitConsole.Web.LinkLive do
  @moduledoc """
  The approval page a site's admin lands on (`/admin/console/link`, reached through
  `GET /console/link`): which site wants to link, with which key, and into which
  organisation. Only organisations where the person may approve links are offered
  (`Authz` `:approve_link`), and the choice is checked again on submit. The person's own
  personal organisation comes first and is the one preselected; an organisation they don't
  own says what they are in it, so a site never lands in someone else's by default.

  The person's pending invitations are listed above, to accept or decline. Accepting one
  only adds its organisation to the choice (when its level may approve links): the person
  still picks it and approves.

  Approve sends the browser back to the site's callback with a single-use code; Deny sends it
  back with `error=denied`. A request whose parameters don't check out (a callback on
  another address, a bad key) shows why and sends nothing anywhere.
  """
  use PhoenixKitWeb, :live_view
  use Gettext, backend: PhoenixKitConsole.Gettext

  alias PhoenixKit.Utils.Routes
  alias PhoenixKitConsole.{Authz, Linking, Orgs}
  alias PhoenixKitConsole.Web.{Components, TeamLive}

  @impl true
  def mount(params, _session, socket) do
    user = current_user(socket)

    socket =
      socket
      |> assign(:page_title, gettext("Link a site"))
      |> assign(:page_section, gettext("Console"))
      |> assign(:page_section_path, Routes.path("/admin/console"))
      |> assign(:user, user)
      |> assign(:picked, "new")
      |> assign(:invites, [])

    socket =
      case user && request(params) do
        nil ->
          assign(socket, request: nil, error: :not_signed_in, orgs: [])

        {:ok, request} ->
          own = Orgs.ensure_personal_org(user)
          orgs = approvable_orgs(user, own)

          # Someone invited in order to link a site comes straight here from that site: their
          # invitations are listed to accept first, which adds the organisation to the choice
          # (the person's own stays preselected).
          assign(socket,
            request: request,
            error: nil,
            orgs: orgs,
            own: own,
            picked: first_pick(orgs),
            invites: Orgs.pending_invites(user)
          )

        {:error, reason} ->
          assign(socket, request: nil, error: reason, orgs: [])
      end

    {:ok, socket}
  end

  defp current_user(socket) do
    case socket.assigns[:phoenix_kit_current_scope] do
      %{user: %{uuid: _} = user} -> user
      _ -> socket.assigns[:phoenix_kit_current_user]
    end
  end

  # Opened without any of a site's parameters (typed in, or a bookmark): nothing to check.
  defp request(params) when is_map(params) do
    if Enum.any?(~w(public_key site_url callback state), &Map.has_key?(params, &1)),
      do: Linking.validate_request(params),
      else: {:error, :no_request}
  end

  defp request(_params), do: {:error, :no_request}

  # `[{org, role}]`, the person's own personal organisation first: the list itself puts
  # every personal organisation first by name, and one they were invited into can sort
  # ahead of their own.
  defp approvable_orgs(user, own) do
    {mine, others} =
      user
      |> Orgs.list_for_user()
      |> Enum.filter(fn {_org, role} -> :approve_link in Authz.grants(role) end)
      |> Enum.split_with(fn {org, _role} -> org.uuid == own.uuid end)

    mine ++ others
  end

  defp first_pick([{org, _role} | _]), do: org.uuid
  defp first_pick([]), do: "new"

  defp org_options(orgs) do
    Enum.map(orgs, fn {org, role} -> {org_label(org, role), org.uuid} end) ++
      [{gettext("New organisation…"), "new"}]
  end

  defp org_label(org, "owner"), do: org.name

  defp org_label(org, role),
    do: gettext("%{org} (you are %{role})", org: org.name, role: TeamLive.role_label(role))

  @impl true
  def handle_event("pick_org", %{"org_uuid" => org_uuid}, socket) when is_binary(org_uuid),
    do: {:noreply, assign(socket, :picked, org_uuid)}

  def handle_event(
        "approve",
        %{"org_uuid" => org_uuid} = params,
        %{assigns: %{request: req}} = socket
      )
      when not is_nil(req) do
    user = socket.assigns.user

    # One transaction: a new organisation exists only if the site was approved into it.
    result =
      PhoenixKit.RepoHelper.repo().transaction(fn ->
        with {:ok, org} <- target_org(org_uuid, params["new_org_name"], user),
             {:ok, url} <- Linking.approve(req, org, user) do
          url
        else
          {:error, reason} -> PhoenixKit.RepoHelper.repo().rollback(reason)
        end
      end)

    case result do
      {:ok, url} ->
        {:noreply, redirect(socket, external: url)}

      {:error, :encryption_unavailable} ->
        {:noreply,
         put_flash(
           socket,
           :error,
           gettext("The console needs a working encryption key to link a site.")
         )}

      {:error, :rate_limited} ->
        {:noreply, put_flash(socket, :error, rate_limited_text(user))}

      {:error, :org_name} ->
        {:noreply, put_flash(socket, :error, gettext("Give the new organisation a name."))}

      {:error, :too_many_orgs} ->
        {:noreply,
         put_flash(
           socket,
           :error,
           gettext("You can start up to %{limit} organisations an hour. Try again later.",
             limit: Orgs.team_orgs_per_hour()
           )
         )}

      {:error, _} ->
        {:noreply,
         put_flash(socket, :error, gettext("You can't link sites into that organisation."))}
    end
  end

  def handle_event("accept_invite", %{"invite" => uuid}, %{assigns: %{request: req}} = socket)
      when is_binary(uuid) and not is_nil(req),
      do: {:noreply, invite_done(socket, :accept, Orgs.accept_invite(socket.assigns.user, uuid))}

  def handle_event("decline_invite", %{"invite" => uuid}, %{assigns: %{request: req}} = socket)
      when is_binary(uuid) and not is_nil(req),
      do:
        {:noreply, invite_done(socket, :decline, Orgs.decline_invite(socket.assigns.user, uuid))}

  def handle_event("deny", _params, %{assigns: %{request: req}} = socket) when not is_nil(req),
    do: {:noreply, redirect(socket, external: Linking.deny_url(req))}

  def handle_event(_event, _params, socket), do: {:noreply, socket}

  # The choice is read again (an accepted team's organisation joins it); what was picked
  # stays picked, so accepting never moves the site into the new team by itself.
  defp invite_done(socket, action, result) do
    {kind, text} = Components.invite_result(action, result)
    user = socket.assigns.user
    orgs = approvable_orgs(user, socket.assigns.own)

    picked =
      if socket.assigns.picked == "new" or
           Enum.any?(orgs, fn {org, _} -> org.uuid == socket.assigns.picked end),
         do: socket.assigns.picked,
         else: first_pick(orgs)

    socket
    |> put_flash(kind, text)
    |> assign(orgs: orgs, picked: picked, invites: Orgs.pending_invites(user))
  end

  # The organisation the site joins: one the person may approve into, or a new one they
  # start here (and own).
  defp target_org("new", name, user), do: Orgs.create_team_org(user, name)

  defp target_org(org_uuid, _name, _user) do
    case Orgs.get_org(org_uuid) do
      %{} = org -> {:ok, org}
      nil -> {:error, :forbidden}
    end
  end

  defp rate_limited_text(user) do
    minutes = max(div(Linking.next_approval_in(user.uuid) + 59, 60), 1)

    gettext(
      "You can approve up to %{limit} links an hour. You can approve the next one in %{minutes} min.",
      limit: Linking.approvals_per_hour(),
      minutes: minutes
    )
  end

  defp error_text(:not_signed_in), do: gettext("Sign in to link a site.")
  defp error_text(:no_request), do: gettext("There is no linking request here.")
  defp error_text(:invalid_key), do: gettext("The site sent an invalid key.")

  defp error_text(:insecure_site_url),
    do: gettext("The site's address is not https. Only https sites can be linked.")

  defp error_text(:callback_mismatch),
    do: gettext("The site's return address is not on the site itself, so it is refused.")

  defp error_text(_), do: gettext("This linking request is incomplete or invalid.")

  @impl true
  def render(assigns) do
    ~H"""
    <div class="container flex flex-col mx-auto px-4 py-6" id="console-link-page">
      <div class="w-full max-w-2xl mx-auto space-y-6">
        <div :if={@error} class="alert alert-error" id="link-error">
          {error_text(@error)}
        </div>
        <div :if={@error && @error != :not_signed_in} class="space-y-4" id="link-error-help">
          <p class="text-sm text-base-content/70">
            {gettext(
              "To link a site, start on that site: in its admin, open Settings → Console, enter this console's address and press Connect. It brings you back here with everything filled in."
            )}
          </p>
          <.link navigate={Routes.path("/admin/console")} class="btn btn-ghost btn-sm" id="link-back">
            <.icon name="hero-arrow-left" class="w-4 h-4" /> {gettext("Back to the console")}
          </.link>
        </div>

        <Components.pending_invites :if={@request} rows={@invites} />
        <p :if={@request && @invites != []} class="text-sm text-base-content/70" id="link-invites-help">
          {gettext(
            "Accept an invitation to link this site into that team's organisation; then choose it below."
          )}
        </p>

        <.form_section :if={@request} title={@request.name} icon="hero-link" id="link-request" body_class="space-y-4">
          <p class="text-sm text-base-content/70">
            {gettext(
              "This site asks to report to this console. It will send a heartbeat (that it is up, its address and its PhoenixKit version) and only what its admin switches on there."
            )}
          </p>
          <dl class="grid grid-cols-[max-content_1fr] gap-x-6 gap-y-2 text-sm">
            <dt class="text-base-content/60">{gettext("Address")}</dt>
            <dd class="break-all">{@request.site_url}</dd>
            <dt class="text-base-content/60">{gettext("Site key")}</dt>
            <dd class="font-mono text-xs break-all" id="link-fingerprint">
              {@request.fingerprint}
            </dd>
          </dl>
          <p class="text-xs text-base-content/60">
            {gettext(
              "The site shows the same key fingerprint on its Console settings page. Approve only a site you run."
            )}
          </p>

          <form
            id="link-approve-form"
            phx-submit="approve"
            phx-change="pick_org"
            class="flex flex-col gap-3"
          >
            <.select
              id="link-org"
              name="org_uuid"
              label={gettext("Organisation")}
              value={@picked}
              options={org_options(@orgs)}
            />
            <label :if={@picked == "new"} class="fieldset" id="link-new-org">
              <span class="fieldset-legend mb-1">{gettext("Name of the new organisation")}</span>
              <input type="text" name="new_org_name" class="input w-full" />
              <span class="text-xs text-base-content/60 mt-1">
                {gettext("A separate group of sites with its own team, such as one for a client.")}
              </span>
            </label>
            <div class="flex gap-2">
              <button type="submit" class="btn btn-primary">{gettext("Approve")}</button>
              <button type="button" phx-click="deny" class="btn btn-ghost">
                {gettext("Deny")}
              </button>
            </div>
          </form>
        </.form_section>
      </div>
    </div>
    """
  end
end
