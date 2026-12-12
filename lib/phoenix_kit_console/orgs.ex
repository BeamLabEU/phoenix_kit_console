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
  alias PhoenixKitConsole.Events
  alias PhoenixKitConsole.Schemas.{Invite, Membership, Org}
  alias PhoenixKitConsole.TeamNotices

  @doc "The user's personal organisation, created (with them as owner) when missing."
  @spec ensure_personal_org(%{uuid: String.t()}) :: Org.t()
  def ensure_personal_org(%{uuid: user_uuid} = user) do
    query =
      from(o in Org,
        join: m in Membership,
        on: m.org_uuid == o.uuid,
        where: m.user_uuid == ^user_uuid and m.role == "owner" and o.type == "personal",
        limit: 1
      )

    case repo().one(query) do
      %Org{} = org ->
        org

      nil ->
        {:ok, org} =
          create_org(user, %{name: personal_name(user), type: "personal"})

        org
    end
  end

  defp personal_name(%{email: email}) when is_binary(email), do: email
  defp personal_name(_), do: "Personal"

  @doc "Creates an organisation owned by `user`."
  @spec create_org(%{uuid: String.t()}, map()) :: {:ok, Org.t()} | {:error, Ecto.Changeset.t()}
  def create_org(%{uuid: user_uuid}, attrs) do
    attrs = Map.new(attrs, fn {k, v} -> {to_string(k), v} end)
    slug = attrs["slug"] || unique_slug(attrs["name"] || "org")

    repo().transaction(fn ->
      with {:ok, org} <-
             %Org{} |> Org.changeset(Map.put(attrs, "slug", slug)) |> repo().insert(),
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
      order_by: [desc: o.type == "personal", asc: o.name],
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
        where: m.org_uuid == ^org_uuid and m.user_uuid == ^user_uuid,
        select: m.role
      )
    )
  end

  @doc "An organisation by row uuid, or nil."
  @spec get_org(String.t()) :: Org.t() | nil
  def get_org(uuid) do
    case Ecto.UUID.cast(uuid) do
      {:ok, uuid} -> repo().get(Org, uuid)
      :error -> nil
    end
  end

  @doc "The members of an organisation: `[%{membership, email, user}]`, owners first."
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
  Adds an existing account (by email) to an organisation. `actor` must be allowed to
  manage members (checked here, not only on the page).
  """
  @spec add_member(Org.t(), String.t(), String.t(), map()) ::
          {:ok, Membership.t()} | {:error, term()}
  def add_member(%Org{} = org, email, role, actor) do
    with :ok <- authorize(actor, :manage_members, org),
         %{uuid: user_uuid} <-
           Auth.get_user_by_email(String.trim(email || "")) ||
             {:error, :no_such_user},
         {:ok, membership} <-
           %Membership{}
           |> Membership.changeset(%{
             org_uuid: org.uuid,
             user_uuid: user_uuid,
             role: role,
             invited_by_uuid: actor.uuid
           })
           |> repo().insert() do
      Events.broadcast(:members_changed, %{org_uuid: org.uuid})
      TeamNotices.added(org, user_uuid, membership.role, actor)
      {:ok, membership}
    else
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
  into a membership when the account with that confirmed email opens the console
  (`join_invites/1`). Whether such an account exists is never told to the inviter; when it
  does, its owner gets a notification.
  """
  @spec invite(Org.t(), String.t(), String.t(), map()) :: {:ok, Invite.t()} | {:error, term()}
  def invite(%Org{} = org, email, role, actor) do
    email = Invite.normalize(email)

    with :ok <- authorize(actor, :manage_members, org),
         :ok <- if(member_email?(org.uuid, email), do: {:error, :already_member}, else: :ok),
         {:ok, invite} <-
           %Invite{}
           |> Invite.changeset(%{
             org_uuid: org.uuid,
             email: email,
             role: role,
             invited_by_uuid: actor.uuid
           })
           |> repo().insert() do
      Events.broadcast(:members_changed, %{org_uuid: org.uuid})

      case Auth.get_user_by_email(email) do
        %{uuid: uuid} -> TeamNotices.invited(org, uuid, invite.role, actor)
        _ -> :ok
      end

      {:ok, invite}
    else
      {:error, %Ecto.Changeset{} = cs} ->
        cond do
          Keyword.has_key?(cs.errors, :org_uuid) -> {:error, :already_invited}
          Keyword.has_key?(cs.errors, :email) -> {:error, :invalid_email}
          true -> {:error, cs}
        end

      other ->
        other
    end
  end

  defp member_email?(org_uuid, email) do
    repo().exists?(
      from(m in Membership,
        join: u in PhoenixKit.Users.Auth.User,
        on: u.uuid == m.user_uuid,
        where: m.org_uuid == ^org_uuid and fragment("lower(?)", u.email) == ^email
      )
    )
  end

  @doc "An organisation's open invitations, oldest first."
  @spec invites(String.t()) :: [Invite.t()]
  def invites(org_uuid) do
    repo().all(from(i in Invite, where: i.org_uuid == ^org_uuid, order_by: [asc: i.inserted_at]))
  end

  @doc "Changes the level an invitation will join at."
  @spec change_invite_role(Org.t(), String.t(), String.t(), map()) :: :ok | {:error, term()}
  def change_invite_role(%Org{} = org, invite_uuid, role, actor) do
    with :ok <- authorize(actor, :manage_members, org),
         true <- role in Membership.roles() || {:error, :invalid_role},
         %Invite{} = invite <- get_invite(org, invite_uuid) || {:error, :not_found} do
      invite |> Ecto.Changeset.change(role: role) |> repo().update!()
      Events.broadcast(:members_changed, %{org_uuid: org.uuid})
      :ok
    end
  end

  @doc "Cancels an invitation."
  @spec cancel_invite(Org.t(), String.t(), map()) :: :ok | {:error, term()}
  def cancel_invite(%Org{} = org, invite_uuid, actor) do
    with :ok <- authorize(actor, :manage_members, org),
         %Invite{} = invite <- get_invite(org, invite_uuid) || {:error, :not_found} do
      repo().delete!(invite)
      Events.broadcast(:members_changed, %{org_uuid: org.uuid})
      :ok
    end
  end

  defp get_invite(org, uuid) do
    case Ecto.UUID.cast(uuid) do
      {:ok, uuid} -> repo().get_by(Invite, uuid: uuid, org_uuid: org.uuid)
      :error -> nil
    end
  end

  @doc """
  Turns the invitations for `user`'s email into memberships, and tells whoever invited
  them. Only a confirmed email joins, so registering someone else's address claims
  nothing. Returns how many teams were joined. Cheap when there is nothing to join.
  """
  @spec join_invites(map() | nil) :: non_neg_integer()
  def join_invites(%{uuid: user_uuid}) when is_binary(user_uuid) do
    # Read fresh: the email and its confirmation are what count, not a session's copy.
    case Auth.get_user(user_uuid) do
      %{email: email, confirmed_at: %{}} = user when is_binary(email) -> join(user)
      _ -> 0
    end
  end

  def join_invites(_user), do: 0

  defp join(%{email: email} = user) do
    email = Invite.normalize(email)

    from(i in Invite, where: i.email == ^email)
    |> repo().all()
    |> Enum.count(&join_one(&1, user))
  end

  # One invitation at a time: whoever deletes it (a second tab may race) adds the membership.
  defp join_one(invite, user) do
    case repo().transaction(fn -> take_invite(invite, user.uuid) end) do
      {:ok, true} ->
        Events.broadcast(:members_changed, %{org_uuid: invite.org_uuid})

        if org = get_org(invite.org_uuid),
          do: TeamNotices.joined(org, invite.invited_by_uuid, user)

        true

      _ ->
        false
    end
  end

  defp take_invite(invite, user_uuid) do
    case repo().delete_all(from(i in Invite, where: i.uuid == ^invite.uuid)) do
      {1, _} ->
        %Membership{}
        |> Membership.changeset(%{
          org_uuid: invite.org_uuid,
          user_uuid: user_uuid,
          role: invite.role,
          invited_by_uuid: invite.invited_by_uuid
        })
        |> repo().insert(on_conflict: :nothing)

        true

      _ ->
        false
    end
  end

  @doc "Changes a member's role. The last owner can't be demoted."
  @spec change_role(Org.t(), String.t(), String.t(), map()) :: :ok | {:error, term()}
  def change_role(%Org{} = org, membership_uuid, role, actor) do
    with :ok <- authorize(actor, :manage_members, org),
         true <- role in Membership.roles() || {:error, :invalid_role} do
      locked(org, fn -> with_membership(org, membership_uuid, &set_role(org, &1, role)) end)
      |> notify(org, &maybe_role_notice(org, &1, role, actor))
    end
  end

  # Demoting an owner needs another owner left.
  defp set_role(org, %Membership{role: "owner"} = m, role) when role != "owner",
    do: unless_last_owner(org, fn -> update_role(m, role) end)

  defp set_role(_org, %Membership{} = m, role), do: update_role(m, role)

  # Returns the membership as it was, so the notice can tell what changed.
  defp update_role(%Membership{} = m, role) do
    repo().update_all(from(x in Membership, where: x.uuid == ^m.uuid),
      set: [role: role, updated_at: DateTime.utc_now() |> DateTime.truncate(:second)]
    )

    {:done, m}
  end

  @doc "Removes a member. The last owner can't be removed."
  @spec remove_member(Org.t(), String.t(), map()) :: :ok | {:error, term()}
  def remove_member(%Org{} = org, membership_uuid, actor) do
    with :ok <- authorize(actor, :manage_members, org) do
      locked(org, fn -> with_membership(org, membership_uuid, &drop(org, &1)) end)
      |> notify(org, &TeamNotices.removed(org, &1.user_uuid, actor))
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
    repo().delete!(m)
    {:done, m}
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

  # Membership changes of one organisation run one at a time, so two owners demoting each
  # other at once can't leave it without an owner.
  defp locked(org, fun) do
    {:ok, result} =
      repo().transaction(fn ->
        repo().one!(
          from(o in Org, where: o.uuid == ^org.uuid, lock: "FOR UPDATE", select: o.uuid)
        )

        fun.()
      end)

    result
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
