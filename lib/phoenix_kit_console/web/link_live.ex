defmodule PhoenixKitConsole.Web.LinkLive do
  @moduledoc """
  The approval page a site's admin lands on (`/admin/console/link`, reached through
  `GET /console/link`): which site wants to link, with which key, and into which
  organisation. Only organisations where the person may approve links are offered
  (`Authz` `:approve_link`), and the choice is checked again on submit.

  Approve sends the browser back to the site's callback with a single-use code; Deny sends it
  back with `error=denied`. A request whose parameters don't check out (a callback on
  another address, a bad key) shows why and sends nothing anywhere.
  """
  use PhoenixKitWeb, :live_view
  use Gettext, backend: PhoenixKitConsole.Gettext

  import PhoenixKitConsole.Web.Components

  alias PhoenixKit.Utils.Routes
  alias PhoenixKitConsole.{Authz, Linking, Orgs}

  @impl true
  def mount(params, _session, socket) do
    user = current_user(socket)

    socket =
      socket
      |> assign(:page_title, gettext("Link a site"))
      |> assign(:page_section, gettext("Console"))
      |> assign(:page_section_path, Routes.path("/admin/console"))
      |> assign(:user, user)

    socket =
      case user && Linking.validate_request(params) do
        nil ->
          assign(socket, request: nil, error: :not_signed_in, orgs: [])

        {:ok, request} ->
          Orgs.ensure_personal_org(user)
          assign(socket, request: request, error: nil, orgs: approvable_orgs(user))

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

  defp approvable_orgs(user) do
    user
    |> Orgs.list_for_user()
    |> Enum.filter(fn {_org, role} -> :approve_link in Authz.grants(role) end)
    |> Enum.map(fn {org, _role} -> org end)
  end

  @impl true
  def handle_event("approve", %{"org_uuid" => org_uuid}, %{assigns: %{request: req}} = socket)
      when not is_nil(req) do
    with %{} = org <- Orgs.get_org(org_uuid) || {:error, :forbidden},
         {:ok, url} <- Linking.approve(req, org, socket.assigns.user) do
      {:noreply, redirect(socket, external: url)}
    else
      {:error, :rate_limited} ->
        {:noreply, put_flash(socket, :error, gettext("Too many links approved this hour."))}

      {:error, _} ->
        {:noreply,
         put_flash(socket, :error, gettext("You can't link sites into that organisation."))}
    end
  end

  def handle_event("deny", _params, %{assigns: %{request: req}} = socket) when not is_nil(req),
    do: {:noreply, redirect(socket, external: Linking.deny_url(req))}

  def handle_event(_event, _params, socket), do: {:noreply, socket}

  defp error_text(:not_signed_in), do: gettext("Sign in to link a site.")
  defp error_text(:invalid_key), do: gettext("The site sent an invalid key.")

  defp error_text(:insecure_site_url),
    do: gettext("The site's address is not https. Only https sites can be linked.")

  defp error_text(:callback_mismatch),
    do: gettext("The site's return address is not on the site itself, so it is refused.")

  defp error_text(_), do: gettext("This linking request is incomplete or invalid.")

  @impl true
  def render(assigns) do
    ~H"""
    <.page parent={assigns}>
      <div class="max-w-2xl mx-auto px-4 py-6 flex flex-col gap-4">
        <h1 class="text-2xl font-semibold">{gettext("Link a site")}</h1>

        <div :if={@error} class="alert alert-error" id="link-error">
          {error_text(@error)}
        </div>

        <div :if={@request} class="card bg-base-100 border border-base-300" id="link-request">
          <div class="card-body gap-4">
            <p class="text-sm text-base-content/70">
              {gettext(
                "This site asks to report to this console. It will send a heartbeat (that it is up, its address and its PhoenixKit version) and only what its admin switches on there."
              )}
            </p>
            <dl class="grid grid-cols-[max-content_1fr] gap-x-6 gap-y-2 text-sm">
              <dt class="text-base-content/60">{gettext("Site")}</dt>
              <dd class="font-medium">{@request.name}</dd>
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

            <form :if={@orgs != []} id="link-approve-form" phx-submit="approve" class="flex flex-col gap-3">
              <label class="form-control">
                <span class="label-text mb-1">{gettext("Organisation")}</span>
                <select name="org_uuid" class="select select-bordered w-full">
                  <option :for={org <- @orgs} value={org.uuid}>{org.name}</option>
                </select>
              </label>
              <div class="flex gap-2">
                <button type="submit" class="btn btn-primary">{gettext("Approve")}</button>
                <button type="button" phx-click="deny" class="btn btn-ghost">
                  {gettext("Deny")}
                </button>
              </div>
            </form>

            <div :if={@orgs == []} class="alert alert-warning text-sm" id="link-no-orgs">
              {gettext(
                "You can't link sites into any organisation: ask an owner or admin of one to add you, or to approve this site."
              )}
            </div>
          </div>
        </div>
      </div>
    </.page>
    """
  end
end
