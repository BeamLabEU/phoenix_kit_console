defmodule PhoenixKitConsole.Web.Context do
  @moduledoc """
  What every console page needs: the signed-in person, their organisations and the one in
  view, what their role there allows, the header trail and the paths.

  The organisation in view is `?org=<uuid>` when the person belongs to more than one, else
  their only one (everyone has a personal organisation, made on the first visit). Lists
  are read from the person's own memberships, so a foreign organisation or site simply
  doesn't open; every action is checked again by the context function it calls
  (`PhoenixKitConsole.Authz`).
  """
  use Gettext, backend: PhoenixKitConsole.Gettext

  import Phoenix.Component, only: [assign: 2, assign: 3]

  alias PhoenixKit.PubSub.Manager
  alias PhoenixKit.Utils.Routes
  alias PhoenixKitConsole.{Authz, Events, Orgs, Sites}

  @doc "The signed-in person, or nil."
  def current_user(socket) do
    case socket.assigns[:phoenix_kit_current_scope] do
      %{user: %{uuid: _} = user} -> user
      _ -> socket.assigns[:phoenix_kit_current_user]
    end
  end

  @doc """
  Assigns `user`, `orgs`, `org` (picked by `params["org"]`, else the first) and `role`,
  and follows the organisation's events. The first visit makes the personal organisation.
  """
  def assign_org(socket, params) do
    user = socket.assigns[:user] || current_user(socket)

    if user do
      Orgs.ensure_personal_org(user)
      orgs = Orgs.list_for_user(user)

      {org, role} =
        Enum.find(orgs, List.first(orgs), fn {o, _} -> o.uuid == params["org"] end) ||
          {nil, nil}

      socket
      |> assign(user: user, orgs: orgs, org: org, role: role)
      |> subscribe(org)
    else
      assign(socket, user: nil, orgs: [], org: nil, role: nil)
    end
  end

  @doc """
  Finds `site_uuid` among the person's organisations: assigns `site`, `org` and `role`,
  or `site: nil` when it isn't theirs.
  """
  def assign_site(socket, site_uuid) do
    user = socket.assigns[:user] || current_user(socket)
    orgs = if user, do: Orgs.list_for_user(user), else: []

    found =
      Enum.find_value(orgs, fn {org, role} ->
        case Sites.get_site(org.uuid, site_uuid) do
          nil -> nil
          site -> {site, org, role}
        end
      end)

    case found do
      {site, org, role} ->
        socket
        |> assign(user: user, orgs: orgs, site: site, org: org, role: role)
        |> subscribe(org)

      nil ->
        assign(socket, user: user, orgs: orgs, site: nil, org: nil, role: nil)
    end
  end

  defp subscribe(socket, nil), do: socket

  defp subscribe(%{assigns: %{subscribed: uuid}} = socket, %{uuid: uuid}), do: socket

  defp subscribe(socket, org) do
    if Phoenix.LiveView.connected?(socket) do
      if socket.assigns[:subscribed],
        do: Manager.unsubscribe(Events.org_topic(socket.assigns.subscribed))

      Events.subscribe_org(org.uuid)
    end

    assign(socket, :subscribed, org.uuid)
  end

  @doc "Whether the person's role in the organisation in view allows `action`."
  def can?(assigns, action), do: Authz.grants(assigns[:role] || "") |> Enum.member?(action)

  @doc "The header trail: `title`, under Console unless it is the landing page."
  def trail(socket, title, crumbs \\ [])

  def trail(socket, :landing, _crumbs),
    do: assign(socket, page_title: gettext("Console"), page_section: nil, page_crumbs: [])

  def trail(socket, title, crumbs) do
    assign(socket,
      page_title: title,
      page_section: gettext("Console"),
      page_section_path: sites_path(),
      page_crumbs: crumbs
    )
  end

  @doc "Paths of the console's pages (`org` kept when the person has more than one)."
  def sites_path(org \\ nil, orgs \\ []), do: with_org(Routes.path("/admin/console"), org, orgs)

  def add_path(org \\ nil, orgs \\ []), do: with_org(Routes.path("/admin/console/add"), org, orgs)

  def team_path(org \\ nil, orgs \\ []),
    do: with_org(Routes.path("/admin/console/team"), org, orgs)

  def site_path(%{uuid: uuid}), do: Routes.path("/admin/console/sites/#{uuid}")

  def site_path(%{uuid: uuid}, :settings),
    do: Routes.path("/admin/console/sites/#{uuid}/settings")

  defp with_org(path, %{uuid: uuid}, orgs) when length(orgs) > 1,
    do: path <> "?" <> URI.encode_query(%{"org" => uuid})

  defp with_org(path, _org, _orgs), do: path

  @doc "A date and time, or a dash."
  def when_text(nil), do: "—"
  def when_text(%DateTime{} = dt), do: Calendar.strftime(dt, "%Y-%m-%d %H:%M UTC")
end
