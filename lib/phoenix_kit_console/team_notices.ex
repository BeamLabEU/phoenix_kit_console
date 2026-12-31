defmodule PhoenixKitConsole.TeamNotices do
  @moduledoc """
  Tells a person when the team of an organisation changes around them: added, their level
  changed, removed. Each is an activity (`PhoenixKit.Activity`) with the person as its
  target, so core's notifications deliver it (the bell, the inbox, and email or other
  channels the person chose). Core skips it when the person did it themselves.

  Nothing here may fail a team change: every notice, its wording included, runs inside one
  rescue (`safely/2`), and a notice that can't be written is logged and dropped.

  An invitation tells the person at most once a day per organisation, and at most
  `invite_notices_per_day/0` times a day across all organisations, so inviting, cancelling
  and inviting again (or inviting from many organisations) can't flood them.

  Each notice is worded in the **recipient's** language (their saved preference, else the
  site's content language: `PhoenixKit.Utils.RecipientLocale`), never the language of the
  person whose action caused it.

  `recorded/4` writes an entry that tells nobody, for a change with nobody else to tell
  (an organisation started, renamed or deleted, an invitation sent).
  """
  use Gettext, backend: PhoenixKitConsole.Gettext

  require Logger

  alias PhoenixKit.Users.Auth
  alias PhoenixKit.Users.Auth.User
  alias PhoenixKit.Utils.{RecipientLocale, Routes}
  alias PhoenixKitConsole.Schemas.Org
  alias PhoenixKitConsole.Sites

  @doc false
  def added(%Org{} = org, user_uuid, role, actor) do
    safely("console.team_added", user_uuid, fn ->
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
    safely("console.team_invited", user_uuid, fn ->
      PhoenixKit.RepoHelper.repo().transaction(fn ->
        maybe_invite_notice(org, user_uuid, role, actor)
      end)
    end)
  end

  # Counted from the stored notices, under a per-person lock: two organisations inviting
  # the same person at once can't both take the last notice of the day.
  defp maybe_invite_notice(org, user_uuid, role, actor) do
    PhoenixKit.RepoHelper.repo().query!("SELECT pg_advisory_xact_lock(hashtext($1))", [
      "phoenix_kit_console_invite_notice:" <> user_uuid
    ])

    unless recently_invited?(org, user_uuid) or invited_too_often?(user_uuid),
      do: invite_notice(org, user_uuid, role, actor)
  end

  defp invite_notice(org, user_uuid, role, actor) do
    notice(org, user_uuid, actor, "console.team_invited", %{"role" => role},
      text:
        gettext(
          "%{actor} invited you to the team of %{sites}, as %{level}. Open the console to accept.",
          actor: actor_name(actor),
          sites: sites(org),
          level: level(role)
        ),
      icon: "hero-envelope"
    )
  end

  @doc "Tells the person who sent an invitation that it was taken up."
  def joined(%Org{} = org, inviter_uuid, user) when is_binary(inviter_uuid) do
    safely("console.team_joined", inviter_uuid, fn ->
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
    safely("console.team_role_changed", user_uuid, fn ->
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
    safely("console.team_removed", user_uuid, fn ->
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

  @doc false
  # Tells the owners of `org` that `person` left its team.
  def left(%Org{} = org, owner_uuids, person) do
    for owner_uuid <- owner_uuids do
      safely("console.team_left", owner_uuid, fn ->
        notice(org, owner_uuid, person, "console.team_left", %{},
          text:
            gettext("%{person} left the team of %{sites}.",
              person: actor_name(person),
              sites: sites(org)
            ),
          icon: "hero-user-minus"
        )
      end)
    end

    :ok
  end

  @doc false
  # Tells the people who were in `org`'s team that `actor` deleted it. Read before the
  # deletion: afterwards there is no team left to ask.
  def org_deleted(%Org{} = org, member_uuids, actor) do
    for user_uuid <- member_uuids do
      safely("console.team_org_deleted", user_uuid, fn ->
        notice(org, user_uuid, actor, "console.team_org_deleted", %{},
          text:
            gettext("%{actor} deleted the console organisation %{org}.",
              actor: actor_name(actor),
              org: org_name(org)
            ),
          icon: "hero-trash",
          link: false
        )
      end)
    end

    :ok
  end

  @doc """
  Tells `owner_uuids` that `site` unlinked itself (its admin removed the link there), and
  that what it shared is kept until one of them deletes it on the site's page.
  """
  def site_unlinked(%{} = site, owner_uuids) do
    for owner_uuid <- owner_uuids do
      safely("console.site_unlinked", owner_uuid, fn ->
        site_notice(site, owner_uuid, "console.site_unlinked",
          text:
            gettext(
              "%{site} removed its link to this console. What it shared is kept until an owner deletes it on the site's page.",
              site: Sites.display_name(site)
            ),
          icon: "hero-no-symbol"
        )
      end)
    end

    :ok
  end

  @doc """
  Tells `owner_uuids` that an unlink notice for `site` didn't continue its chain (it came
  from another copy of the site's database) and was refused: the site stays linked. At
  most once a day per site, so a copy sending notices can't flood them.
  """
  def unlink_refused(%{} = site, owner_uuids) do
    Logger.warning(
      "[PhoenixKitConsole] unlink notice for site #{site.uuid} refused: its tokens don't continue the link's chain"
    )

    unless recently_noticed?(site.uuid, "console.unlink_refused"),
      do: Enum.each(owner_uuids, &unlink_refused_notice(site, &1))

    :ok
  end

  defp unlink_refused_notice(site, owner_uuid) do
    safely("console.unlink_refused", owner_uuid, fn ->
      site_notice(site, owner_uuid, "console.unlink_refused",
        text:
          gettext(
            "An unlink notice for %{site} came from another copy of its database; the site stays linked.",
            site: Sites.display_name(site)
          ),
        icon: "hero-exclamation-triangle"
      )
    end)
  end

  defp recently_noticed?(site_uuid, action) do
    import Ecto.Query

    since = DateTime.utc_now() |> DateTime.add(-86_400, :second)

    PhoenixKit.RepoHelper.repo().exists?(
      from(e in PhoenixKit.Activity.Entry,
        where:
          e.action == ^action and e.resource_type == "console_site" and
            e.resource_uuid == ^site_uuid and e.inserted_at >= ^since
      )
    )
  end

  # A notice about one site, from the site itself (no actor), linking to the site's page.
  defp site_notice(site, user_uuid, action, opts) do
    PhoenixKit.Activity.log(%{
      action: action,
      module: "console",
      mode: "auto",
      target_uuid: user_uuid,
      resource_type: "console_site",
      resource_uuid: site.uuid,
      metadata: %{
        "org_uuid" => site.org_uuid,
        "site_uuid" => site.uuid,
        "notification_text" => opts[:text],
        "notification_title" => gettext("Console"),
        "notification_icon" => opts[:icon],
        "notification_link" => Routes.path("/admin/console/sites/#{site.uuid}"),
        "notification_action" => gettext("Open the site")
      }
    })

    :ok
  end

  @doc """
  Records a change to `org` made by `actor` that tells nobody (no target): `action` is a
  `"console.…"` name, `meta` goes into the entry's metadata. Never fails the change.
  """
  def recorded(%Org{} = org, action, actor, meta \\ %{}) do
    PhoenixKit.Activity.log(%{
      action: action,
      module: "console",
      mode: "manual",
      actor_uuid: actor_uuid(actor),
      resource_type: "console_org",
      resource_uuid: org.uuid,
      metadata: Map.put(meta, "org_uuid", org.uuid)
    })

    :ok
  rescue
    error ->
      Logger.warning("[Console] activity #{action} failed: #{inspect(error.__struct__)}")
      :ok
  end

  @doc """
  How many invitation notices one person gets a day, across all organisations: 5, or
  `config :phoenix_kit_console, invite_notices_per_day: n`.
  """
  def invite_notices_per_day, do: PhoenixKitConsole.Limits.config(:invite_notices_per_day, 5)

  # The notice is worded in the recipient's language, not the actor's: core's notifications
  # store the text finished.
  defp safely(action, recipient_uuid, fun) do
    in_recipient_locale(recipient_uuid, fun)
    :ok
  rescue
    error ->
      Logger.warning("[Console] team notice #{action} failed: #{inspect(error.__struct__)}")
      :ok
  end

  @doc false
  # Runs `fun` in the recipient's language (their saved preference, else the site's).
  def in_recipient_locale(recipient_uuid, fun) do
    case recipient_locale(recipient_uuid) do
      nil ->
        fun.()

      locale ->
        RecipientLocale.in_locale(locale, fn ->
          Gettext.with_locale(
            PhoenixKitConsole.Gettext,
            RecipientLocale.global_locale(locale),
            fun
          )
        end)
    end
  end

  defp recipient_locale(uuid) when is_binary(uuid) do
    case Auth.get_user(uuid) do
      %User{} = user -> RecipientLocale.for_rendering(user)
      _ -> nil
    end
  end

  defp recipient_locale(_uuid), do: nil

  defp invited_too_often?(user_uuid) do
    import Ecto.Query

    since = DateTime.utc_now() |> DateTime.add(-86_400, :second)

    PhoenixKit.RepoHelper.repo().aggregate(
      from(e in PhoenixKit.Activity.Entry,
        where:
          e.target_uuid == ^user_uuid and e.action == "console.team_invited" and
            e.inserted_at >= ^since
      ),
      :count
    ) >= invite_notices_per_day()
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
      Logger.warning("[Console] team notice #{action} failed: #{inspect(error.__struct__)}")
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
