defmodule PhoenixKitConsole.AuthzTest do
  use PhoenixKitConsole.DataCase, async: false

  import PhoenixKitConsole.ProtocolHelpers, only: [user_fixture: 0]

  alias PhoenixKitConsole.{Authz, Orgs}

  test "a deleted organisation no longer grants permissions through stale memberships" do
    owner = user_fixture()
    {:ok, org} = Orgs.create_org(owner, %{name: "Former team"})
    Repo.update!(Ecto.Changeset.change(org, deleted_at: DateTime.utc_now(:second)))

    refute Authz.can?(owner, :view, org)
    assert {:error, :forbidden} = Orgs.invite(org, "member@example.com", "viewer", owner)
  end

  test "roles grant what the table says, and nothing outside the organisation" do
    owner = user_fixture()
    admin = user_fixture()
    member = user_fixture()
    stranger = user_fixture()
    {:ok, org} = Orgs.create_org(owner, %{name: "Team"})
    {:ok, _} = Orgs.add_member(org, admin.email, "operator", owner)
    {:ok, _} = Orgs.add_member(org, member.email, "viewer", owner)

    for action <- [:view, :approve_link, :manage_sites, :manage_members],
        do: assert(Authz.can?(owner, action, org))

    assert Authz.can?(admin, :approve_link, org)
    refute Authz.can?(admin, :manage_sites, org)
    refute Authz.can?(admin, :manage_members, org)
    assert Authz.can?(member, :view, org)
    refute Authz.can?(member, :approve_link, org)
    refute Authz.can?(stranger, :view, org)
    refute Authz.can?(nil, :view, org)
  end

  test "the three levels: owner does everything, operator views and sends commands, viewer views" do
    owner = user_fixture()
    operator = user_fixture()
    viewer = user_fixture()
    {:ok, org} = Orgs.create_org(owner, %{name: "Team"})
    {:ok, _} = Orgs.add_member(org, operator.email, "operator", owner)
    {:ok, _} = Orgs.add_member(org, viewer.email, "viewer", owner)

    all = [:view, :view_business, :send_commands, :approve_link, :manage_sites, :manage_members]
    assert Enum.filter(all, &Authz.can?(owner, &1, org)) == all

    assert Enum.filter(all, &Authz.can?(operator, &1, org)) ==
             [:view, :view_business, :send_commands, :approve_link]

    assert Enum.filter(all, &Authz.can?(viewer, &1, org)) == [:view, :view_business]
    assert {:error, _} = Orgs.add_member(org, user_fixture().email, "admin", owner)
  end

  test "v4 renames the old roles" do
    [a, b] = PhoenixKitConsole.Migrations.up_v4_statements("public")
    assert a =~ "SET role = 'operator' WHERE role = 'admin'"
    assert b =~ "SET role = 'viewer' WHERE role = 'member'"
  end

  test "only an owner manages members; an organisation keeps an owner" do
    owner = user_fixture()
    admin = user_fixture()
    {:ok, org} = Orgs.create_org(owner, %{name: "Team"})
    {:ok, m} = Orgs.add_member(org, admin.email, "operator", owner)

    assert {:error, :forbidden} = Orgs.add_member(org, user_fixture().email, "viewer", admin)
    assert {:error, :already_member} = Orgs.add_member(org, admin.email, "viewer", owner)
    assert {:error, :no_such_user} = Orgs.add_member(org, "nobody@example.com", "viewer", owner)

    [%{membership: owner_m} | _] = Orgs.members(org.uuid)
    assert {:error, :last_owner} = Orgs.remove_member(org, owner_m.uuid, owner)

    assert :ok = Orgs.change_role(org, m.uuid, "owner", owner)
    assert :ok = Orgs.change_role(org, owner_m.uuid, "viewer", owner)
    assert Orgs.role(org.uuid, owner.uuid) == "viewer"
  end

  describe "invitations" do
    test "only an owner invites; members and repeats are refused" do
      owner = user_fixture()
      operator = user_fixture()
      {:ok, org} = Orgs.create_org(owner, %{name: "Team"})
      {:ok, _} = Orgs.add_member(org, operator.email, "operator", owner)

      assert {:error, :forbidden} = Orgs.invite(org, "a@example.com", "viewer", operator)

      assert {:error, :already_member} =
               Orgs.invite(org, String.upcase(operator.email), "viewer", owner)

      assert {:error, :invalid_email} = Orgs.invite(org, "not an email", "viewer", owner)
      # A NUL would make PostgreSQL raise inside the organisation's lock.
      assert {:error, :invalid_email} = Orgs.invite(org, "a\0@b.co", "viewer", owner)
      assert {:error, :invalid_email} = Orgs.invite(org, "a@b\u0001.co", "viewer", owner)
      assert {:ok, _} = Orgs.invite(org, "a@example.com", "viewer", owner)
      assert {:error, :already_invited} = Orgs.invite(org, "A@example.com", "viewer", owner)
      assert {:error, _} = Orgs.invite(org, "b@example.com", "admin", owner)
    end

    test "a confirmed account with the email joins, once, at the invited level" do
      owner = user_fixture()
      person = user_fixture()
      {:ok, org} = Orgs.create_org(owner, %{name: "Team"})
      {:ok, invite} = Orgs.invite(org, person.email, "operator", owner)

      person = confirm(person)
      assert [%{invite: %{uuid: uuid}, org: %{uuid: org_uuid}}] = Orgs.pending_invites(person)
      assert uuid == invite.uuid and org_uuid == org.uuid
      # Listed only: nothing joins until they accept.
      assert Orgs.role(org.uuid, person.uuid) == nil

      assert Orgs.accept_invite(person, invite.uuid) == :ok
      assert Orgs.role(org.uuid, person.uuid) == "operator"
      assert Orgs.invites(org.uuid) == []
      assert Orgs.pending_invites(person) == []
      assert Orgs.accept_invite(person, invite.uuid) == {:error, :not_found}
    end

    test "an unconfirmed account claims nothing" do
      owner = user_fixture()
      person = user_fixture()
      {:ok, org} = Orgs.create_org(owner, %{name: "Team"})
      {:ok, invite} = Orgs.invite(org, person.email, "viewer", owner)

      # Even a session that claims a confirmation: the database's copy counts.
      claimed = %{person | confirmed_at: DateTime.utc_now()}
      assert Orgs.pending_invites(claimed) == []
      assert Orgs.accept_invite(claimed, invite.uuid) == {:error, :not_found}
      assert Orgs.decline_invite(claimed, invite.uuid) == {:error, :not_found}
      assert Orgs.role(org.uuid, person.uuid) == nil
      assert [_] = Orgs.invites(org.uuid)
    end

    test "a personal organisation keeps its one owner" do
      owner = user_fixture()
      person = user_fixture()
      org = Orgs.ensure_personal_org(owner)

      assert {:error, :personal_owner} = Orgs.invite(org, person.email, "owner", owner)
      {:ok, m} = Orgs.add_member(org, person.email, "viewer", owner)
      assert {:error, :personal_owner} = Orgs.change_role(org, m.uuid, "owner", owner)
    end

    test "cancelling or changing an invitation that's gone is an answer, not a crash" do
      owner = user_fixture()
      {:ok, org} = Orgs.create_org(owner, %{name: "Team"})
      {:ok, invite} = Orgs.invite(org, "x@example.com", "viewer", owner)

      assert :ok = Orgs.cancel_invite(org, invite.uuid, owner)
      assert {:error, :not_found} = Orgs.cancel_invite(org, invite.uuid, owner)
      assert {:error, :not_found} = Orgs.change_invite_role(org, invite.uuid, "operator", owner)
      assert {:error, :not_found} = Orgs.cancel_invite(org, "not-a-uuid", owner)
    end

    test "joining takes the level stored now, and an existing member doesn't 'join' again" do
      owner = user_fixture()
      person = confirm(user_fixture())
      {:ok, org} = Orgs.create_org(owner, %{name: "Team"})
      {:ok, invite} = Orgs.invite(org, person.email, "owner", owner)
      :ok = Orgs.change_invite_role(org, invite.uuid, "viewer", owner)
      assert Orgs.accept_invite(person, invite.uuid) == :ok
      assert Orgs.role(org.uuid, person.uuid) == "viewer"

      # Invited elsewhere while already a member of that team: nothing joins.
      {:ok, team2} = Orgs.create_org(owner, %{name: "Team 2"})
      {:ok, _} = Orgs.add_member(team2, person.email, "operator", owner)

      second =
        PhoenixKit.RepoHelper.repo().insert!(%PhoenixKitConsole.Schemas.Invite{
          org_uuid: team2.uuid,
          email: String.downcase(person.email),
          role: "viewer"
        })

      assert Orgs.accept_invite(person, second.uuid) == {:error, :already_member}
      assert Orgs.role(team2.uuid, person.uuid) == "operator"
      assert Orgs.invites(team2.uuid) == []
    end

    test "a removed owner can no longer change the team" do
      a = user_fixture()
      b = user_fixture()
      {:ok, org} = Orgs.create_org(a, %{name: "Team"})
      {:ok, mb} = Orgs.add_member(org, b.email, "owner", a)

      [%{membership: ma} | _] =
        Enum.filter(Orgs.members(org.uuid), &(&1.membership.user_uuid == a.uuid))

      :ok = Orgs.remove_member(org, ma.uuid, b)

      assert {:error, :forbidden} = Orgs.remove_member(org, mb.uuid, a)
      assert {:error, :forbidden} = Orgs.invite(org, "y@example.com", "viewer", a)
    end

    test "inviting, cancelling and inviting again notifies once a day" do
      owner = user_fixture()
      person = user_fixture()
      {:ok, org} = Orgs.create_org(owner, %{name: "Team"})

      for _ <- 1..3 do
        {:ok, i} = Orgs.invite(org, person.email, "viewer", owner)
        :ok = Orgs.cancel_invite(org, i.uuid, owner)
      end

      import Ecto.Query

      assert PhoenixKit.RepoHelper.repo().aggregate(
               from(e in PhoenixKit.Activity.Entry,
                 where: e.target_uuid == ^person.uuid and e.action == "console.team_invited"
               ),
               :count
             ) == 1
    end

    test "the invited account is notified, and the inviter when they join" do
      owner = user_fixture()
      person = user_fixture()
      {:ok, org} = Orgs.create_org(owner, %{name: "Team"})
      {:ok, invite} = Orgs.invite(org, person.email, "viewer", owner)
      assert notice?(person.uuid, "console.team_invited")

      :ok = Orgs.accept_invite(confirm(person), invite.uuid)
      assert notice?(owner.uuid, "console.team_joined")
    end
  end

  test "a notice about a team organisation without sites names the organisation" do
    import Ecto.Query

    owner = user_fixture()
    person = user_fixture()
    {:ok, org} = Orgs.create_team_org(owner, "Client X")
    {:ok, _} = Orgs.invite(org, person.email, "viewer", owner)

    text =
      PhoenixKit.RepoHelper.repo().one(
        from(e in PhoenixKit.Activity.Entry,
          where: e.target_uuid == ^person.uuid and e.action == "console.team_invited",
          select: e.metadata["notification_text"]
        )
      )

    assert text =~ "the team of Client X"
    refute text =~ "a console organisation"
  end

  defp confirm(user) do
    user
    |> Ecto.Changeset.change(confirmed_at: DateTime.utc_now() |> DateTime.truncate(:second))
    |> PhoenixKit.RepoHelper.repo().update!()
  end

  defp notice?(user_uuid, action) do
    import Ecto.Query

    PhoenixKit.RepoHelper.repo().exists?(
      from(e in PhoenixKit.Activity.Entry,
        where: e.target_uuid == ^user_uuid and e.action == ^action
      )
    )
  end

  test "ensure_personal_org/1 is idempotent" do
    user = user_fixture()
    a = Orgs.ensure_personal_org(user)
    b = Orgs.ensure_personal_org(user)
    assert a.uuid == b.uuid
  end
end
