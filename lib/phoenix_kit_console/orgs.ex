defmodule PhoenixKitConsole.Orgs do
  @moduledoc """
  Organisations and memberships.

  Every account gets a **personal organisation** the first time it opens a console page
  (`ensure_personal_org/1`), so a site is never linked without an owner. Team
  organisations follow PhoenixKit's own model: whoever creates one owns it, then adds
  members with roles. Several owners are allowed; the last owner can't be removed or
  demoted.
  """

  import Ecto.Query

  alias PhoenixKit.Users.Auth
  alias PhoenixKit.Users.Auth.User
  alias PhoenixKitConsole.{Events, Snapshots}
  alias PhoenixKitConsole.Schemas.{Invite, LinkRequest, Membership, Org, Site}
  alias PhoenixKitConsole.TeamNotices

  @doc """
  The user's personal organisation, created (with them as owner) when missing. Looked up and
  created under a per-user advisory lock, so two first visits at once make one.
  """
  @spec ensure_personal_org(%{uuid: String.t()}) :: Org.t()
  def ensure_personal_org(%{uuid: user_uuid} = user) do
    query =
      from(o in Org,
        join: m in Membership,
        on: m.org_uuid == o.uuid,
        where:
          m.user_uuid == ^user_uuid and m.role == "owner" and o.type == "personal" and
            is_nil(o.deleted_at),
        order_by: [asc: o.inserted_at],
        limit: 1
      )

    case repo().one(query) do
      %Org{} = org ->
        refresh_personal_name(org, user)

      nil ->
        {:ok, org} = repo().transaction(fn -> create_personal_org(user, query) end)
        org
    end
  end

  defp create_personal_org(%{uuid: user_uuid} = user, query) do
    repo().query!("SELECT pg_advisory_xact_lock(hashtext($1))", [
      "phoenix_kit_console_personal:" <> user_uuid
    ])

    with nil <- repo().one(query) do
      {:ok, org} = create_org(user, %{name: personal_name(user), type: "personal"})
      org
    end
  end

  @doc """
  The name a personal organisation gets: the person's name (first and last, else the
  organisation name of an organisation account), else the address mail reaches them at (`User.delivery_email/1`, so never the
  placeholder login of an account its organisation manages), else "Personal". Not the
  username: registration makes one up from the email, which says less than the email.
  """
  @spec personal_name(map()) :: String.t()
  def personal_name(user) when is_map(user) do
    full =
      [Map.get(user, :first_name), Map.get(user, :last_name)]
      |> Enum.map(&trimmed/1)
      |> Enum.reject(&(&1 == ""))
      |> Enum.join(" ")

    name =
      cond do
        full != "" -> full
        trimmed(Map.get(user, :organization_name)) != "" -> trimmed(user.organization_name)
        trimmed(User.delivery_email(user)) != "" -> trimmed(User.delivery_email(user))
        true -> "Personal"
      end

    Snapshots.clean(name, 200)
  end

  defp trimmed(v) when is_binary(v), do: String.trim(v)
  defp trimmed(_), do: ""

  # Personal organisations used to be named after the login email. One still carrying it
  # takes the person's name once there is a better one; a name that is anything else is left.
  defp refresh_personal_name(%Org{name: name} = org, %{email: email} = user)
       when is_binary(email) and name == email do
    case personal_name(user) do
      ^name ->
        org

      better ->
        repo().update_all(
          from(o in Org,
            where: o.uuid == ^org.uuid and o.name == ^name and is_nil(o.deleted_at)
          ),
          set: [name: better, updated_at: now()]
        )

        %{org | name: better}
    end
  end

  defp refresh_personal_name(org, _user), do: org

  @team_orgs_per_hour 10

  @doc "How many team organisations one person may start in an hour."
  def team_orgs_per_hour, do: @team_orgs_per_hour

  @doc """
  Starts a team organisation named `name`, owned by `user`: from the console's New
  organisation page, or while approving a link into it. The name is trimmed and cut to what
  the column holds; a blank one is `{:error, :org_name}`. At most `team_orgs_per_hour/0` a
  person (`{:error, :too_many_orgs}`), counted under a per-person lock so two tabs at once
  can't both pass. Safe inside an outer transaction: an error rolls it back.
  """
  @spec create_team_org(%{uuid: String.t()}, term()) :: {:ok, Org.t()} | {:error, atom()}
  def create_team_org(%{uuid: _} = user, name) do
    case Snapshots.clean(trimmed(name), 200) do
      blank when blank in [nil, ""] ->
        {:error, :org_name}

      name ->
        repo().transaction(fn -> start_team_org(user, name) end) |> recorded_start(user)
    end
  end

  defp recorded_start({:ok, org}, user) do
    TeamNotices.recorded(org, "console.org_created", user, %{"name" => org.name})
    {:ok, org}
  end

  defp recorded_start(error, _user), do: error

  @doc """
  Renames the team organisation `org`, for one of its owners (`{:error, :forbidden}`
  otherwise). The name is cleaned like `create_team_org/2`'s (trimmed, cut to what the
  column holds; a blank one is `{:error, :org_name}`). A personal organisation goes by its
  owner's name (`{:error, :personal_org}`). Under the organisation's lock, so an owner
  removed meanwhile can't finish it.
  """
  @spec rename(Org.t(), term(), map()) :: {:ok, Org.t()} | {:error, atom()}
  def rename(%Org{type: "personal"}, _name, _actor), do: {:error, :personal_org}

  def rename(%Org{} = org, name, actor) do
    case Snapshots.clean(trimmed(name), 200) do
      blank when blank in [nil, ""] ->
        {:error, :org_name}

      name ->
        org |> locked(fn -> rename_locked(org, name, actor) end) |> renamed(org, actor)
    end
  end

  defp rename_locked(org, name, actor) do
    with :ok <- authorize(actor, :manage_members, org) do
      case repo().update_all(
             from(o in Org, where: o.uuid == ^org.uuid and is_nil(o.deleted_at)),
             set: [name: name, updated_at: now()]
           ) do
        {1, _} -> {:ok, %{org | name: name}}
        _ -> {:error, :not_found}
      end
    end
  end

  defp renamed({:ok, %Org{} = renamed}, org, actor) do
    Events.broadcast(:members_changed, %{org_uuid: org.uuid})

    TeamNotices.recorded(renamed, "console.org_renamed", actor, %{
      "from" => org.name,
      "to" => renamed.name
    })

    {:ok, renamed}
  end

  defp renamed(other, _org, _actor), do: other

  # Inside the transaction, under the person's lock: the count and the insert can't
  # interleave with another tab's.
  defp start_team_org(%{uuid: user_uuid} = user, name) do
    repo().query!("SELECT pg_advisory_xact_lock(hashtext($1))", [
      "phoenix_kit_console_team:" <> user_uuid
    ])

    if team_orgs_started_since(user_uuid, DateTime.add(now(), -3600)) >= @team_orgs_per_hour,
      do: repo().rollback(:too_many_orgs)

    case create_org(user, %{name: name, type: "team"}) do
      {:ok, org} -> org
      {:error, _} -> repo().rollback(:org_name)
    end
  end

  # Organisations this person started (`created_by_uuid`, V9), whatever became of their
  # membership since (made someone else owner and stepped down, left, was removed) and
  # deleted ones too: counting memberships let a person hand ten off and start ten more.
  defp team_orgs_started_since(user_uuid, since) do
    repo().aggregate(
      from(o in Org,
        where: o.created_by_uuid == ^user_uuid and o.type == "team" and o.inserted_at > ^since
      ),
      :count
    )
  end

  @doc "Creates an organisation owned by `user`."
  @spec create_org(%{uuid: String.t()}, map()) :: {:ok, Org.t()} | {:error, Ecto.Changeset.t()}
  def create_org(%{uuid: user_uuid}, attrs) do
    attrs = Map.new(attrs, fn {k, v} -> {to_string(k), v} end)
    slug = attrs["slug"] || unique_slug(attrs["name"] || "org")

    repo().transaction(fn ->
      with {:ok, org} <-
             %Org{created_by_uuid: user_uuid}
             |> Org.changeset(Map.put(attrs, "slug", slug))
             |> repo().insert(),
           {:ok, _} <-
             %Membership{}
             |> Membership.changeset(%{org_uuid: org.uuid, user_uuid: user_uuid, role: "owner"})
             |> repo().insert() do
        org
      else
        {:error, changeset} -> repo().rollback(changeset)
      end
    end)
  end

  defp unique_slug(name) do
    base =
      name
      |> String.downcase()
      |> String.replace(~r/[^a-z0-9]+/, "-")
      |> String.trim("-")
      |> String.slice(0, 60)

    base = if base == "", do: "org", else: base
    base <> "-" <> (:crypto.strong_rand_bytes(4) |> Base.encode32(case: :lower, padding: false))
  end

  @doc "The organisations `user` belongs to, each with their role: `[{org, role}]`."
  @spec list_for_user(%{uuid: String.t()}) :: [{Org.t(), String.t()}]
  def list_for_user(%{uuid: user_uuid}) do
    from(o in Org,
      join: m in Membership,
      on: m.org_uuid == o.uuid,
      where: m.user_uuid == ^user_uuid and is_nil(o.deleted_at),
      order_by: [desc: o.type == "personal", asc: o.name, asc: o.uuid],
      select: {o, m.role}
    )
    |> repo().all()
  end

  @doc "The user's role in an organisation, or nil."
  @spec role(String.t(), String.t() | nil) :: String.t() | nil
  def role(_org_uuid, nil), do: nil

  def role(org_uuid, user_uuid) do
    repo().one(
      from(m in Membership,
        join: o in assoc(m, :org),
        where: m.org_uuid == ^org_uuid and m.user_uuid == ^user_uuid and is_nil(o.deleted_at),
        select: m.role
      )
    )
  end

  @doc "An organisation by row uuid, or nil."
  @spec get_org(String.t()) :: Org.t() | nil
  def get_org(uuid) do
    case Ecto.UUID.cast(uuid) do
      {:ok, uuid} -> repo().one(from(o in Org, where: o.uuid == ^uuid and is_nil(o.deleted_at)))
      :error -> nil
    end
  end

  @doc """
  The members of an organisation: `[%{membership, email, user}]`, owners first.

  Checks no right: for a caller that reached `org_uuid` through the person's own
  memberships (`Sites.get_for_user/2`, `list_for_user/1`), as every page does.
  """
  @spec members(String.t()) :: [map()]
  def members(org_uuid) do
    from(m in Membership,
      join: u in PhoenixKit.Users.Auth.User,
      on: u.uuid == m.user_uuid,
      where: m.org_uuid == ^org_uuid,
      order_by: [
        asc: fragment("CASE ? WHEN 'owner' THEN 0 WHEN 'operator' THEN 1 ELSE 2 END", m.role),
        asc: u.email
      ],
      select: %{membership: m, email: u.email, user: u}
    )
    |> repo().all()
  end

  @doc """
  Adds an existing account (by email) to an organisation straight away. For internal use and
  tests only: its `:no_such_user` answer tells whether an email has an account, so pages
  invite instead (`invite/4`). `actor` must be allowed to
  manage members (checked here, not only on the page).
  """
  @spec add_member(Org.t(), String.t(), String.t(), map()) ::
          {:ok, Membership.t()} | {:error, term()}
  def add_member(%Org{} = org, email, role, actor) do
    with {:ok, membership} <- locked(org, fn -> insert_member(org, email, role, actor) end) do
      Events.broadcast(:members_changed, %{org_uuid: org.uuid})
      TeamNotices.added(org, membership.user_uuid, membership.role, actor)
      {:ok, membership}
    end
  end

  # Under the organisation's lock, like every other team change. An existing member is
  # answered before the insert: a unique violation would abort the whole transaction.
  defp insert_member(org, email, role, actor) do
    with :ok <- authorize(actor, :manage_members, org),
         :ok <- level_allowed(org, role),
         %{uuid: user_uuid} <-
           Auth.get_user_by_email(String.trim(email || "")) ||
             {:error, :no_such_user},
         false <- member?(org.uuid, user_uuid),
         {:ok, membership} <-
           %Membership{}
           |> Membership.changeset(%{
             org_uuid: org.uuid,
             user_uuid: user_uuid,
             role: role,
             invited_by_uuid: actor.uuid
           })
           |> repo().insert() do
      {:ok, membership}
    else
      true ->
        {:error, :already_member}

      {:error, %Ecto.Changeset{} = cs} ->
        if Keyword.has_key?(cs.errors, :org_uuid),
          do: {:error, :already_member},
          else: {:error, cs}

      other ->
        other
    end
  end

  @doc """
  Invites `email` to the team at `role`. The invitation shows as the email alone and turns
  into a membership when the account with that confirmed email accepts it on the console's
  page (`accept_invite/2`; it may decline it too, `decline_invite/2`). Whether such an account exists is never told to the inviter; when it
  does, its owner gets a notification (at most one a day per organisation, so inviting,
  cancelling and inviting again can't be used to flood someone).

  Every team change below checks the actor's right **inside** the organisation's lock, so
  an owner removed a moment ago can't finish a change they had started.
  """
  @spec invite(Org.t(), String.t(), String.t(), map()) :: {:ok, Invite.t()} | {:error, term()}
  def invite(%Org{} = org, email, role, actor) do
    email = Invite.normalize(email)

    # Checked before any query sees it: the first one compares it with the members' emails.
    result =
      if Invite.valid_email?(email),
        do: locked(org, fn -> insert_invite(org, email, role, actor) end),
        else: {:error, :invalid_email}

    case result do
      {:ok, invite} ->
        Events.broadcast(:members_changed, %{org_uuid: org.uuid})
        notify_invited(org, email, invite, actor)
        {:ok, invite}

      {:error, %Ecto.Changeset{} = cs} ->
        {:error, invite_error(cs)}

      other ->
        other
    end
  end

  @doc """
  How many open invitations an organisation may hold at once: 50, or
  `config :phoenix_kit_console, open_invites_per_org: n`.
  """
  def open_invites_per_org, do: PhoenixKitConsole.Limits.config(:open_invites_per_org, 50)

  @doc """
  How many invitations one person may send in an hour, across organisations (cancelled
  ones count): 20, or `config :phoenix_kit_console, invites_per_hour: n`.
  """
  def invites_per_hour, do: PhoenixKitConsole.Limits.config(:invites_per_hour, 20)

  defp insert_invite(org, email, role, actor) do
    with :ok <- authorize(actor, :manage_members, org),
         :ok <- level_allowed(org, role),
         :ok <- if(member_email?(org.uuid, email), do: {:error, :already_member}, else: :ok),
         :ok <- if(invited?(org.uuid, email), do: {:error, :already_invited}, else: :ok),
         :ok <- open_invites_left(org),
         :ok <- invites_left_this_hour(actor),
         {:ok, invite} <-
           %Invite{}
           |> Invite.changeset(%{
             org_uuid: org.uuid,
             email: email,
             role: role,
             invited_by_uuid: actor.uuid
           })
           |> repo().insert() do
      # Inside the transaction and under the person's lock: the next invitation counts it.
      TeamNotices.recorded(org, "console.invite_sent", actor, %{
        "invite_uuid" => invite.uuid,
        "role" => invite.role
      })

      {:ok, invite}
    end
  end

  # Under the organisation's lock: two invitations at once can't both take the last place.
  defp open_invites_left(org) do
    count = repo().aggregate(from(i in Invite, where: i.org_uuid == ^org.uuid), :count)
    if count >= open_invites_per_org(), do: {:error, :too_many_invites}, else: :ok
  end

  # Counted from the activity entries of the invitations sent, which cancelling one does
  # not remove, under a per-person lock (a person invites into several organisations, each
  # with its own lock).
  defp invites_left_this_hour(%{uuid: actor_uuid}) do
    repo().query!("SELECT pg_advisory_xact_lock(hashtext($1))", [
      "phoenix_kit_console_invites:" <> actor_uuid
    ])

    since = DateTime.add(now(), -3600)

    sent =
      repo().aggregate(
        from(e in PhoenixKit.Activity.Entry,
          where:
            e.actor_uuid == ^actor_uuid and e.action == "console.invite_sent" and
              e.inserted_at > ^since
        ),
        :count
      )

    if sent >= invites_per_hour(), do: {:error, :too_many_invites_sent}, else: :ok
  end

  defp notify_invited(org, email, invite, actor) do
    case Auth.get_user_by_email(email) do
      %{uuid: uuid} -> TeamNotices.invited(org, uuid, invite.role, actor)
      _ -> :ok
    end
  end

  defp invite_error(cs) do
    cond do
      Keyword.has_key?(cs.errors, :org_uuid) -> :already_invited
      Keyword.has_key?(cs.errors, :email) -> :invalid_email
      true -> cs
    end
  end

  # A personal organisation has one owner, the person it was made for: an owner invited
  # into it would take it for their own (`ensure_personal_org/1` finds it by ownership).
  # To share ownership, make a team organisation.
  defp level_allowed(%Org{type: "personal"}, "owner"), do: {:error, :personal_owner}

  defp level_allowed(_org, role),
    do: if(role in Membership.roles(), do: :ok, else: {:error, :invalid_role})

  # Checked under the lock before inserting: a unique violation inside the transaction
  # would abort it.
  defp invited?(org_uuid, email),
    do: repo().exists?(from(i in Invite, where: i.org_uuid == ^org_uuid and i.email == ^email))

  defp member_email?(org_uuid, email) do
    repo().exists?(
      from(m in Membership,
        join: u in PhoenixKit.Users.Auth.User,
        on: u.uuid == m.user_uuid,
        where: m.org_uuid == ^org_uuid and fragment("lower(?)", u.email) == ^email
      )
    )
  end

  @doc """
  An organisation's open invitations, oldest first. Checks no right, like `members/1`.
  """
  @spec invites(String.t()) :: [Invite.t()]
  def invites(org_uuid) do
    repo().all(from(i in Invite, where: i.org_uuid == ^org_uuid, order_by: [asc: i.inserted_at]))
  end

  @doc "Changes the level an invitation will join at."
  @spec change_invite_role(Org.t(), String.t(), String.t(), map()) :: :ok | {:error, term()}
  def change_invite_role(%Org{} = org, invite_uuid, role, actor) do
    locked(org, fn ->
      with :ok <- authorize(actor, :manage_members, org),
           :ok <- level_allowed(org, role),
           {:ok, uuid} <- cast(invite_uuid) do
        repo().update_all(
          from(i in Invite, where: i.uuid == ^uuid and i.org_uuid == ^org.uuid),
          set: [role: role, updated_at: now()]
        )
        |> changed()
      end
    end)
    |> broadcast_if_ok(org)
  end

  @doc "Cancels an invitation."
  @spec cancel_invite(Org.t(), String.t(), map()) :: :ok | {:error, term()}
  def cancel_invite(%Org{} = org, invite_uuid, actor) do
    locked(org, fn ->
      with :ok <- authorize(actor, :manage_members, org),
           {:ok, uuid} <- cast(invite_uuid) do
        repo().delete_all(from(i in Invite, where: i.uuid == ^uuid and i.org_uuid == ^org.uuid))
        |> changed()
      end
    end)
    |> broadcast_if_ok(org)
  end

  # Gone already (cancelled in another tab, or taken up): not found, never a crash.
  defp changed({1, _}), do: :ok
  defp changed(_), do: {:error, :not_found}

  defp cast(uuid) do
    case Ecto.UUID.cast(uuid) do
      {:ok, uuid} -> {:ok, uuid}
      :error -> {:error, :not_found}
    end
  end

  defp broadcast_if_ok(:ok, org) do
    Events.broadcast(:members_changed, %{org_uuid: org.uuid})
    :ok
  end

  defp broadcast_if_ok(other, _org), do: other

  defp now, do: DateTime.utc_now() |> DateTime.truncate(:second)

  @doc """
  The invitations waiting for `user`, oldest first: `[%{invite, org, inviter}]`, `inviter`
  the account that sent it (or nil). Only for a confirmed email (read from the database,
  not the session), so registering someone else's address shows nothing. Nothing joins
  until the person accepts one (`accept_invite/2`).
  """
  @spec pending_invites(map() | nil) :: [
          %{invite: Invite.t(), org: Org.t(), inviter: map() | nil}
        ]
  def pending_invites(user) do
    case confirmed(user) do
      %{email: email} ->
        from(i in Invite,
          join: o in Org,
          on: o.uuid == i.org_uuid,
          left_join: u in PhoenixKit.Users.Auth.User,
          on: u.uuid == i.invited_by_uuid,
          where: i.email == ^Invite.normalize(email) and is_nil(o.deleted_at),
          order_by: [asc: i.inserted_at],
          select: %{invite: i, org: o, inviter: u}
        )
        |> repo().all()

      nil ->
        []
    end
  end

  @doc """
  `user` accepts the invitation `invite_uuid`: it becomes a membership at the level stored
  now, and whoever invited them is told. Only an invitation for the person's own confirmed
  email, so an id from another person's page joins nothing (`{:error, :not_found}`).
  `{:error, :already_member}` when they joined that team another way meanwhile (the
  invitation is used up).
  """
  @spec accept_invite(map() | nil, String.t()) :: :ok | {:error, :not_found | :already_member}
  def accept_invite(user, invite_uuid) do
    with %{} = user <- confirmed(user),
         {:ok, uuid} <- cast(invite_uuid),
         org_uuid when is_binary(org_uuid) <- invite_org(uuid, user) do
      join_one({org_uuid, uuid}, user)
    else
      _ -> {:error, :not_found}
    end
  end

  @doc """
  `user` declines the invitation `invite_uuid`: it is deleted, so it leaves the team's list
  of invitations. Nobody is told (a notice would tell the inviter the account exists). Only
  an invitation for the person's own confirmed email.
  """
  @spec decline_invite(map() | nil, String.t()) :: :ok | {:error, :not_found}
  def decline_invite(user, invite_uuid) do
    with %{} = user <- confirmed(user),
         {:ok, uuid} <- cast(invite_uuid),
         org_uuid when is_binary(org_uuid) <- invite_org(uuid, user) do
      email = Invite.normalize(user.email)

      org_uuid
      |> with_lock(fn ->
        from(i in Invite, where: i.uuid == ^uuid and i.email == ^email)
        |> repo().delete_all()
        |> changed()
      end)
      |> declined(org_uuid, user, uuid)
    else
      _ -> {:error, :not_found}
    end
  end

  defp declined(:ok, org_uuid, user, invite_uuid) do
    Events.broadcast(:members_changed, %{org_uuid: org_uuid})

    if org = get_org(org_uuid),
      do:
        TeamNotices.recorded(org, "console.invite_declined", user, %{
          "invite_uuid" => invite_uuid
        })

    :ok
  end

  defp declined(other, _org_uuid, _user, _invite_uuid), do: other

  # The account as the database has it, when its email is confirmed.
  defp confirmed(%{uuid: user_uuid}) when is_binary(user_uuid) do
    case Auth.get_user(user_uuid) do
      %{email: email, confirmed_at: %{}} = user when is_binary(email) -> user
      _ -> nil
    end
  end

  defp confirmed(_user), do: nil

  defp invite_org(uuid, %{email: email}) do
    repo().one(
      from(i in Invite,
        where: i.uuid == ^uuid and i.email == ^Invite.normalize(email),
        select: i.org_uuid
      )
    )
  end

  # The invitation is deleted and read in one statement, so the level is the one stored at
  # that moment (a downgrade a second earlier counts) and only one tab takes it. The account
  # is checked again inside the same transaction, and the invitation must still be for its
  # email: an email changed since the first read no longer joins.
  defp join_one({org_uuid, invite_uuid}, user) do
    # Lock the organisation before consuming its invitation, in the same order
    # as a cancellation or the last owner's account deletion.
    result =
      repo().transaction(fn ->
        lock_org(org_uuid)
        take_and_join(invite_uuid, user)
      end)

    case result do
      {:ok, %{org_uuid: org_uuid} = invite} ->
        Events.broadcast(:members_changed, %{org_uuid: org_uuid})

        if org = get_org(org_uuid),
          do: TeamNotices.joined(org, invite.invited_by_uuid, user)

        :ok

      {:ok, :already_member} ->
        Events.broadcast(:members_changed, %{org_uuid: org_uuid})
        {:error, :already_member}

      _ ->
        {:error, :not_found}
    end
  end

  # Inside the transaction. Already in the team (added another way): the invitation is used
  # up and nothing joins.
  defp take_and_join(invite_uuid, user) do
    with true <- still_confirmed?(user) || repo().rollback(:not_confirmed),
         %{} = invite <- take_invite(invite_uuid, user.email) || repo().rollback(:gone),
         # An organisation deleted meanwhile: nobody joins it.
         %Org{} <- get_org(invite.org_uuid) || repo().rollback(:gone),
         false <- member?(invite.org_uuid, user.uuid) do
      {:ok, _} = insert_member(invite, user)
      invite
    else
      true -> :already_member
    end
  end

  defp still_confirmed?(%{uuid: uuid, email: email}) do
    repo().exists?(
      from(u in PhoenixKit.Users.Auth.User,
        where: u.uuid == ^uuid and u.email == ^email and not is_nil(u.confirmed_at)
      )
    )
  end

  defp take_invite(uuid, email) do
    case repo().delete_all(
           from(i in Invite,
             where: i.uuid == ^uuid and i.email == ^Invite.normalize(email),
             select: %{org_uuid: i.org_uuid, role: i.role, invited_by_uuid: i.invited_by_uuid}
           )
         ) do
      {1, [invite]} -> invite
      _ -> nil
    end
  end

  defp member?(org_uuid, user_uuid),
    do:
      repo().exists?(
        from(m in Membership, where: m.org_uuid == ^org_uuid and m.user_uuid == ^user_uuid)
      )

  defp insert_member(invite, user) do
    %Membership{}
    |> Membership.changeset(%{
      org_uuid: invite.org_uuid,
      user_uuid: user.uuid,
      role: invite.role,
      invited_by_uuid: invite.invited_by_uuid
    })
    |> repo().insert()
  end

  @doc "Changes a member's role. The last owner can't be demoted."
  @spec change_role(Org.t(), String.t(), String.t(), map()) :: :ok | {:error, term()}
  def change_role(%Org{} = org, membership_uuid, role, actor) do
    locked(org, fn ->
      with :ok <- authorize(actor, :manage_members, org),
           :ok <- level_allowed(org, role) do
        with_membership(org, membership_uuid, &set_role(org, &1, role))
      end
    end)
    |> notify(org, &maybe_role_notice(org, &1, role, actor))
  end

  # Demoting an owner needs another owner left.
  defp set_role(org, %Membership{role: "owner"} = m, role) when role != "owner",
    do: unless_last_owner(org, fn -> update_role(m, role) end)

  defp set_role(_org, %Membership{} = m, role), do: update_role(m, role)

  # Returns the membership as it was, so the notice can tell what changed.
  defp update_role(%Membership{} = m, role) do
    case repo().update_all(from(x in Membership, where: x.uuid == ^m.uuid),
           set: [role: role, updated_at: now()]
         ) do
      {1, _} -> {:done, m}
      # Gone meanwhile (an account deletion cascades it): not a change to announce.
      _ -> {:error, :not_found}
    end
  end

  @doc "Removes a member. The last owner can't be removed."
  @spec remove_member(Org.t(), String.t(), map()) :: :ok | {:error, term()}
  def remove_member(%Org{} = org, membership_uuid, actor) do
    locked(org, fn ->
      with :ok <- authorize(actor, :manage_members, org) do
        with_membership(org, membership_uuid, &drop(org, &1))
      end
    end)
    |> notify(org, &TeamNotices.removed(org, &1.user_uuid, actor))
  end

  @doc """
  `user` leaves the organisation `org`: their own membership goes. Anyone may leave a team
  organisation but its last owner (`{:error, :last_owner}`: make someone else owner, or
  delete it). The owner of a personal organisation can't leave it
  (`{:error, :personal_org}`); a person invited into someone else's can.
  """
  @spec leave(Org.t(), %{uuid: String.t()}) :: :ok | {:error, term()}
  def leave(%Org{} = org, %{uuid: user_uuid} = user) do
    org
    |> locked(fn -> leave_locked(org, user_uuid) end)
    |> notify(org, fn {_m, owners} -> TeamNotices.left(org, owners, person(user)) end)
  end

  defp leave_locked(org, user_uuid) do
    case repo().get_by(Membership, org_uuid: org.uuid, user_uuid: user_uuid) do
      %Membership{role: "owner"} when org.type == "personal" -> {:error, :personal_org}
      %Membership{} = m -> org |> drop(m) |> with_owners(org)
      nil -> {:error, :not_found}
    end
  end

  # The membership that went, and the owners left to tell.
  defp with_owners({:done, m}, org), do: {:done, {m, owners(org)}}
  defp with_owners(other, _org), do: other

  # The owners left after a change, read inside the lock.
  defp owners(org), do: owner_uuids(org.uuid)

  @doc "The user ids of an organisation's owners. Checks no right, like `members/1`."
  @spec owner_uuids(String.t()) :: [String.t()]
  def owner_uuids(org_uuid) do
    repo().all(
      from(m in Membership,
        where: m.org_uuid == ^org_uuid and m.role == "owner",
        select: m.user_uuid
      )
    )
  end

  # Who to name in a notice: the account as it is now (a bare `%{uuid: _}` names nobody).
  defp person(%User{} = user), do: user
  defp person(%{uuid: uuid} = user), do: Auth.get_user(uuid) || user

  @doc """
  Deletes the team organisation `org`, for one of its owners. Only an empty one: no site
  that isn't unlinked (`{:error, :has_sites}`, revoke them first), and no link approved
  into it in the last hour (`{:error, :recent_approvals}`: the hourly approval limit counts
  those rows, which the deletion removes). Its memberships are deleted, and the database
  trigger that retires an organisation left without an owner (V7) does the rest: the
  organisation is marked deleted, its invitations and link requests go. A personal
  organisation can't be deleted (`{:error, :personal_org}`).
  """
  @spec delete_org(Org.t(), map()) :: :ok | {:error, term()}
  def delete_org(%Org{type: "personal"}, _actor), do: {:error, :personal_org}

  def delete_org(%Org{} = org, actor) do
    locked(org, fn ->
      with :ok <- authorize(actor, :manage_members, org),
           :ok <- empty(org),
           {count, members} when count > 0 <-
             repo().delete_all(
               from(m in Membership, where: m.org_uuid == ^org.uuid, select: m.user_uuid)
             ) do
        {:done, members}
      else
        {0, _} -> {:error, :not_found}
        error -> error
      end
    end)
    |> notify(org, fn members ->
      TeamNotices.recorded(org, "console.org_deleted", actor, %{"name" => org.name})
      TeamNotices.org_deleted(org, members -- [actor_uuid(actor)], actor)
    end)
  end

  defp actor_uuid(%{uuid: uuid}), do: uuid
  defp actor_uuid(_), do: nil

  defp empty(org) do
    hour_ago = DateTime.add(now(), -3600)

    cond do
      repo().exists?(from(s in Site, where: s.org_uuid == ^org.uuid and s.status != "unlinked")) ->
        {:error, :has_sites}

      repo().exists?(
        from(r in LinkRequest, where: r.org_uuid == ^org.uuid and r.inserted_at > ^hour_ago)
      ) ->
        {:error, :recent_approvals}

      true ->
        :ok
    end
  end

  defp with_membership(org, membership_uuid, fun) do
    with {:ok, uuid} <- Ecto.UUID.cast(membership_uuid),
         %Membership{} = m <- repo().get_by(Membership, uuid: uuid, org_uuid: org.uuid) do
      fun.(m)
    else
      _ -> {:error, :not_found}
    end
  end

  defp unless_last_owner(org, fun),
    do: if(owner_count(org.uuid) > 1, do: fun.(), else: {:error, :last_owner})

  defp drop(org, %Membership{role: "owner"} = m), do: unless_last_owner(org, fn -> delete(m) end)
  defp drop(_org, %Membership{} = m), do: delete(m)

  defp delete(m) do
    case repo().delete_all(from(x in Membership, where: x.uuid == ^m.uuid)) do
      {1, _} -> {:done, m}
      _ -> {:error, :not_found}
    end
  end

  defp maybe_role_notice(_org, %Membership{role: role}, role, _actor), do: :ok

  defp maybe_role_notice(org, %Membership{} = m, role, actor),
    do: TeamNotices.role_changed(org, m.user_uuid, role, actor)

  # After the transaction: tell the pages, then the person.
  defp notify({:done, m}, org, tell) do
    Events.broadcast(:members_changed, %{org_uuid: org.uuid})
    tell.(m)
    :ok
  end

  defp notify(other, _org, _tell), do: other

  defp locked(org, fun), do: with_lock(org.uuid, fun)

  @doc """
  Runs `fun` in a transaction holding the organisation's row lock, and returns what it
  returns. Membership changes of one organisation run one at a time under it (so two
  owners demoting each other at once can't leave it without an owner), and so does
  anything that checks a member's right and then acts on it (`Sites.revoke/2`): a role
  changed meanwhile is seen.
  """
  @spec with_lock(String.t(), (-> result)) :: result | {:error, term()} when result: term()
  def with_lock(org_uuid, fun) do
    case repo().transaction(fn ->
           lock_org(org_uuid)
           fun.()
         end) do
      {:ok, result} -> result
      # A rollback inside `fun` is its answer, not a MatchError.
      {:error, reason} -> {:error, reason}
    end
  end

  defp lock_org(org_uuid) do
    repo().one!(from(o in Org, where: o.uuid == ^org_uuid, lock: "FOR UPDATE", select: o.uuid))
  end

  defp owner_count(org_uuid) do
    repo().aggregate(
      from(m in Membership, where: m.org_uuid == ^org_uuid and m.role == "owner"),
      :count
    )
  end

  defp authorize(actor, action, org) do
    if PhoenixKitConsole.Authz.can?(actor, action, org), do: :ok, else: {:error, :forbidden}
  end

  defp repo, do: PhoenixKit.RepoHelper.repo()
end
