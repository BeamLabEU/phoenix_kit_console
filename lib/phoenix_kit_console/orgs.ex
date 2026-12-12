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
  alias PhoenixKitConsole.Schemas.{Membership, Org}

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

  @doc "Changes a member's role. The last owner can't be demoted."
  @spec change_role(Org.t(), String.t(), String.t(), map()) :: :ok | {:error, term()}
  def change_role(%Org{} = org, membership_uuid, role, actor) do
    with :ok <- authorize(actor, :manage_members, org),
         true <- role in Membership.roles() || {:error, :invalid_role} do
      locked(org, fn -> with_membership(org, membership_uuid, &set_role(org, &1, role)) end)
      |> notify(org)
    end
  end

  # Demoting an owner needs another owner left.
  defp set_role(org, %Membership{role: "owner"} = m, role) when role != "owner",
    do: unless_last_owner(org, fn -> update_role(m.uuid, role) end)

  defp set_role(_org, %Membership{} = m, role), do: update_role(m.uuid, role)

  defp update_role(uuid, role) do
    repo().update_all(from(m in Membership, where: m.uuid == ^uuid),
      set: [role: role, updated_at: DateTime.utc_now() |> DateTime.truncate(:second)]
    )

    :ok
  end

  @doc "Removes a member. The last owner can't be removed."
  @spec remove_member(Org.t(), String.t(), map()) :: :ok | {:error, term()}
  def remove_member(%Org{} = org, membership_uuid, actor) do
    with :ok <- authorize(actor, :manage_members, org) do
      locked(org, fn -> with_membership(org, membership_uuid, &drop(org, &1)) end)
      |> notify(org)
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
    :ok
  end

  defp notify(:ok, org) do
    Events.broadcast(:members_changed, %{org_uuid: org.uuid})
    :ok
  end

  defp notify(other, _org), do: other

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
