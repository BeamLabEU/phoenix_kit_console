defmodule PhoenixKitConsole.TeamNotices do
  @moduledoc """
  Tells a person when the team of an organisation changes around them: added, their level
  changed, removed. Each is an activity (`PhoenixKit.Activity`) with the person as its
  target, so core's notifications deliver it (the bell, the inbox, and email or other
  channels the person chose). Core skips it when the person did it themselves.

  Nothing here may fail a team change: every notice, its wording included, runs inside one
  rescue (`safely/2`), and a notice that can't be written is logged and dropped.

  An invitation tells the person at most once a day per organisation, so inviting,
  cancelling and inviting again can't flood them.
  """
  use Gettext, backend: PhoenixKitConsole.Gettext

  require Logger

  alias PhoenixKit.Users.Auth.User
  alias PhoenixKit.Utils.Routes
  alias PhoenixKitConsole.Schemas.Org
  alias PhoenixKitConsole.Sites

  @doc false
  def added(%Org{} = org, user_uuid, role, actor) do
    safely("console.team_added", fn ->
      notice(org, user_uuid, actor, "console.team_added", %{"role" => role},
        text:
          gettext("%{actor} added you to the team of %{sites}, as %{level}.",
            actor: actor_name(actor),
            sites: sites(org),
            level: level(role)
          ),
        icon: "hero-user-plus"
      )
    end)
  end

  @doc false
  def invited(%Org{} = org, user_uuid, role, actor) do
    safely("console.team_invited", fn ->
      unless recently_invited?(org, user_uuid) do
        notice(org, user_uuid, actor, "console.team_invited", %{"role" => role},
          text:
            gettext(
              "%{actor} invited you to the team of %{sites}, as %{level}. Open the console to join.",
              actor: actor_name(actor),
              sites: sites(org),
              level: level(role)
            ),
          icon: "hero-envelope"
        )
      end
    end)
  end

  @doc "Tells the person who sent an invitation that it was taken up."
  def joined(%Org{} = org, inviter_uuid, user) when is_binary(inviter_uuid) do
    safely("console.team_joined", fn ->
      notice(org, inviter_uuid, user, "console.team_joined", %{},
        text:
          gettext("%{person} joined the team of %{sites}.",
            person: actor_name(user),
            sites: sites(org)
          ),
        icon: "hero-user-group"
      )
    end)
  end

  def joined(_org, _inviter, _user), do: :ok

  @doc false
  def role_changed(%Org{} = org, user_uuid, role, actor) do
    safely("console.team_role_changed", fn ->
      notice(org, user_uuid, actor, "console.team_role_changed", %{"role" => role},
        text:
          gettext("%{actor} changed your access to %{sites} to %{level}.",
            actor: actor_name(actor),
            sites: sites(org),
            level: level(role)
          ),
        icon: "hero-key"
      )
    end)
  end

  @doc false
  def removed(%Org{} = org, user_uuid, actor) do
    safely("console.team_removed", fn ->
      notice(org, user_uuid, actor, "console.team_removed", %{},
        text:
          gettext("%{actor} removed you from the team of %{sites}.",
            actor: actor_name(actor),
            sites: sites(org)
          ),
        icon: "hero-user-minus",
        link: false
      )
    end)
  end

  defp safely(action, fun) do
    fun.()
    :ok
  rescue
    error ->
      Logger.warning("[Console] team notice #{action} failed: #{inspect(error)}")
      :ok
  end

  defp recently_invited?(org, user_uuid) do
    import Ecto.Query

    since = DateTime.utc_now() |> DateTime.add(-86_400, :second)

    PhoenixKit.RepoHelper.repo().exists?(
      from(e in PhoenixKit.Activity.Entry,
        where:
          e.target_uuid == ^user_uuid and e.action == "console.team_invited" and
            e.resource_uuid == ^org.uuid and e.inserted_at >= ^since
      )
    )
  end

  defp notice(org, user_uuid, actor, action, meta, opts) do
    link = if Keyword.get(opts, :link, true), do: Routes.path("/admin/console")

    metadata =
      meta
      |> Map.merge(%{
        "org_uuid" => org.uuid,
        "notification_text" => opts[:text],
        "notification_title" => gettext("Console team"),
        "notification_icon" => opts[:icon]
      })
      |> then(
        &if(link,
          do:
            Map.merge(&1, %{
              "notification_link" => link,
              "notification_action" => gettext("Open the console")
            }),
          else: &1
        )
      )

    PhoenixKit.Activity.log(%{
      action: action,
      module: "console",
      mode: "manual",
      actor_uuid: actor_uuid(actor),
      target_uuid: user_uuid,
      resource_type: "console_org",
      resource_uuid: org.uuid,
      metadata: metadata
    })

    :ok
  rescue
    error ->
      Logger.warning("[Console] team notice #{action} failed: #{inspect(error)}")
      :ok
  end

  # Up to two site names, then "and N more".
  defp sites(org) do
    names =
      org.uuid
      |> Sites.list_sites()
      |> Enum.reject(&(&1.status == "unlinked"))
      |> Enum.map(&Sites.display_name/1)

    case names do
      [] -> org_name(org)
      [a] -> a
      [a, b] -> gettext("%{a} and %{b}", a: a, b: b)
      [a, b | rest] -> gettext("%{a}, %{b} and %{count} more", a: a, b: b, count: length(rest))
    end
  end

  # A team organisation without sites yet (what New organisation makes) goes by its name.
  defp org_name(%{type: "team", name: name}) when is_binary(name) do
    case String.trim(name) do
      "" -> gettext("a console organisation")
      name -> name
    end
  end

  defp org_name(_org), do: gettext("a console organisation")

  defp level("owner"), do: gettext("Owner")
  defp level("operator"), do: gettext("Operator")
  defp level("viewer"), do: gettext("Viewer")
  defp level(other), do: to_string(other)

  defp actor_name(%User{} = user), do: User.display_name(user)

  defp actor_name(%{email: email}) when is_binary(email), do: email
  defp actor_name(_), do: gettext("Someone")

  defp actor_uuid(%{uuid: uuid}) when is_binary(uuid), do: uuid
  defp actor_uuid(_), do: nil
end
