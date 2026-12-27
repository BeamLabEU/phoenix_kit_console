defmodule PhoenixKitConsole.Web.NewOrgLive do
  @moduledoc """
  New organisation (`/admin/console/orgs/new`): starts a team organisation, owned by the
  person, without linking a site first, and opens its Team page so people can be invited
  before any site joins. `PhoenixKitConsole.Orgs.create_team_org/2` checks the name and the
  hourly limit.
  """
  use PhoenixKitWeb, :live_view
  use Gettext, backend: PhoenixKitConsole.Gettext

  alias PhoenixKitConsole.Orgs
  alias PhoenixKitConsole.Web.Context

  @impl true
  def mount(_params, _session, socket) do
    {:ok,
     socket
     |> assign(user: Context.current_user(socket), name: "")
     |> Context.trail(gettext("New organisation"))}
  end

  @impl true
  def handle_event("create", %{"name" => name}, %{assigns: %{user: %{uuid: _} = user}} = socket)
      when is_binary(name) do
    case Orgs.create_team_org(user, name) do
      {:ok, org} ->
        {:noreply,
         socket
         |> put_flash(:info, gettext("%{org} is ready. Invite its team here.", org: org.name))
         |> push_navigate(to: Context.org_team_path(org))}

      {:error, :too_many_orgs} ->
        {:noreply,
         socket
         |> assign(:name, name)
         |> put_flash(
           :error,
           gettext("You can start up to %{limit} organisations an hour. Try again later.",
             limit: Orgs.team_orgs_per_hour()
           )
         )}

      {:error, _} ->
        {:noreply,
         socket
         |> assign(:name, name)
         |> put_flash(:error, gettext("Give the new organisation a name."))}
    end
  end

  def handle_event(_event, _params, socket), do: {:noreply, socket}

  @impl true
  def render(assigns) do
    ~H"""
    <div class="container flex flex-col mx-auto px-4 py-6" id="console-new-org">
      <div class="w-full max-w-2xl mx-auto space-y-6">
        <p class="text-sm text-base-content/70">
          {gettext(
            "A separate group of sites with its own team, such as one for a client. You own it; invite people on its Team page, and choose it when you approve a site."
          )}
        </p>
        <.form_section icon="hero-building-office">
          <form id="console-new-org-form" phx-submit="create" class="space-y-4">
            <label class="fieldset">
              <span class="fieldset-legend mb-1">{gettext("Name of the new organisation")}</span>
              <input
                type="text"
                name="name"
                value={@name}
                required
                maxlength="200"
                class="input w-full"
                id="console-new-org-name"
              />
            </label>
            <.form_actions
              submit_label={gettext("Create organisation")}
              submitting_label={gettext("Creating…")}
              cancel_to={Context.sites_path()}
            />
          </form>
        </.form_section>
      </div>
    </div>
    """
  end
end
