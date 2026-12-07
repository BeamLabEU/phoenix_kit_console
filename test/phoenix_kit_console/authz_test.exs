defmodule PhoenixKitConsole.AuthzTest do
  use PhoenixKitConsole.DataCase, async: false

  import PhoenixKitConsole.ProtocolHelpers, only: [user_fixture: 0]

  alias PhoenixKitConsole.{Authz, Orgs}

  test "roles grant what the table says, and nothing outside the organisation" do
    owner = user_fixture()
    admin = user_fixture()
    member = user_fixture()
    stranger = user_fixture()
    {:ok, org} = Orgs.create_org(owner, %{name: "Team"})
    {:ok, _} = Orgs.add_member(org, admin.email, "admin", owner)
    {:ok, _} = Orgs.add_member(org, member.email, "member", owner)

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

  test "only an owner manages members; an organisation keeps an owner" do
    owner = user_fixture()
    admin = user_fixture()
    {:ok, org} = Orgs.create_org(owner, %{name: "Team"})
    {:ok, m} = Orgs.add_member(org, admin.email, "admin", owner)

    assert {:error, :forbidden} = Orgs.add_member(org, user_fixture().email, "member", admin)
    assert {:error, :already_member} = Orgs.add_member(org, admin.email, "member", owner)
    assert {:error, :no_such_user} = Orgs.add_member(org, "nobody@example.com", "member", owner)

    [%{membership: owner_m} | _] = Orgs.members(org.uuid)
    assert {:error, :last_owner} = Orgs.remove_member(org, owner_m.uuid, owner)

    assert :ok = Orgs.change_role(org, m.uuid, "owner", owner)
    assert :ok = Orgs.change_role(org, owner_m.uuid, "member", owner)
    assert Orgs.role(org.uuid, owner.uuid) == "member"
  end

  test "ensure_personal_org/1 is idempotent" do
    user = user_fixture()
    a = Orgs.ensure_personal_org(user)
    b = Orgs.ensure_personal_org(user)
    assert a.uuid == b.uuid
  end
end
