defmodule PhoenixKitConsole.Web.OrgLeaveDeleteTest do
  @moduledoc """
  Leaving and deleting a team organisation, and the limits that deleting must not reopen:
  the hourly limit on new organisations counts what a person started (not the
  memberships they still hold), and an organisation with an approval from the last hour
  can't be deleted (the deletion removes the rows the approval limit counts).
  """
  use PhoenixKitConsole.LiveCase, async: false

  import Ecto.Query, only: [from: 2]

  import PhoenixKitConsole.ProtocolHelpers, only: [key_pair: 0, site_params: 1]

  alias PhoenixKitConsole.{Linking, Orgs}
  alias PhoenixKitConsole.Schemas.{Invite, LinkRequest, Membership, Org, Site}
  alias PhoenixKitConsole.Test.Repo

  defp sign_in(conn, user),
    do: put_test_scope(conn, fake_scope(user_uuid: user.uuid, email: user.email))

  defp team_path(org), do: "/admin/console/orgs/#{org.uuid}/team"

  describe "the limit on new organisations" do
    test "handing them to someone else and stepping out does not free the hour" do
      a = user_fixture()
      b = user_fixture()

      for n <- 1..Orgs.team_orgs_per_hour() do
        {:ok, org} = Orgs.create_team_org(a, "Org #{n}")
        {:ok, _} = Orgs.add_member(org, b.email, "owner", a)
        :ok = Orgs.leave(org, a)
      end

      assert Repo.aggregate(from(m in Membership, where: m.user_uuid == ^a.uuid), :count) == 0
      assert {:error, :too_many_orgs} = Orgs.create_team_org(a, "One more")
    end

    test "the upgrade to V9 credits an organisation made before it to its starter" do
      a = user_fixture()
      b = user_fixture()
      {:ok, org} = Orgs.create_team_org(a, "Before V9")
      # A second owner, whom the starter invited: never the one credited.
      {:ok, _} = Orgs.add_member(org, b.email, "owner", a)

      # One whose starter has left: nobody to credit, so it stays uncounted.
      {:ok, left} = Orgs.create_team_org(a, "Handed over before V9")
      {:ok, _} = Orgs.add_member(left, b.email, "owner", a)
      :ok = Orgs.leave(left, a)

      personal = Orgs.ensure_personal_org(a)

      Repo.update_all(from(o in Org, where: o.uuid in ^[org.uuid, left.uuid, personal.uuid]),
        set: [created_by_uuid: nil]
      )

      for sql <- PhoenixKitConsole.Migrations.up_v9_statements("public"), do: Repo.query!(sql)

      assert Repo.get(Org, org.uuid).created_by_uuid == a.uuid
      assert Repo.get(Org, left.uuid).created_by_uuid == nil
      assert Repo.get(Org, personal.uuid).created_by_uuid == nil
    end

    test "a deleted organisation still counts" do
      a = user_fixture()

      for n <- 1..Orgs.team_orgs_per_hour() do
        {:ok, org} = Orgs.create_team_org(a, "Org #{n}")
        :ok = Orgs.delete_org(org, a)
      end

      assert {:error, :too_many_orgs} = Orgs.create_team_org(a, "One more")
    end
  end

  describe "leave/2" do
    test "a member leaves; the last owner and a personal organisation can't" do
      owner = user_fixture()
      member = user_fixture()
      {:ok, org} = Orgs.create_team_org(owner, "Client")
      {:ok, _} = Orgs.add_member(org, member.email, "viewer", owner)

      assert :ok = Orgs.leave(org, member)
      assert Orgs.role(org.uuid, member.uuid) == nil

      assert {:error, :last_owner} = Orgs.leave(org, owner)
      assert {:error, :personal_org} = Orgs.leave(Orgs.ensure_personal_org(owner), owner)
    end

    test "someone invited into another person's personal organisation can leave it" do
      owner = user_fixture()
      guest = user_fixture()
      personal = Orgs.ensure_personal_org(owner)
      {:ok, _} = Orgs.add_member(personal, guest.email, "viewer", owner)

      assert :ok = Orgs.leave(personal, guest)
      assert Orgs.role(personal.uuid, guest.uuid) == nil
      assert Orgs.role(personal.uuid, owner.uuid) == "owner"
    end
  end

  describe "delete_org/2" do
    test "an owner deletes an empty team organisation; it and its invitations go" do
      owner = user_fixture()
      {:ok, org} = Orgs.create_team_org(owner, "Client")
      {:ok, _} = Orgs.invite(org, "later@example.com", "viewer", owner)

      assert :ok = Orgs.delete_org(org, owner)
      assert %Org{deleted_at: %DateTime{}} = Repo.get(Org, org.uuid)
      assert Orgs.get_org(org.uuid) == nil
      assert Repo.all(from(i in Invite, where: i.org_uuid == ^org.uuid)) == []
    end

    test "only an owner, only a team organisation" do
      owner = user_fixture()
      operator = user_fixture()
      {:ok, org} = Orgs.create_team_org(owner, "Client")
      {:ok, _} = Orgs.add_member(org, operator.email, "operator", owner)

      assert {:error, :forbidden} = Orgs.delete_org(org, operator)
      assert {:error, :personal_org} = Orgs.delete_org(Orgs.ensure_personal_org(owner), owner)
      assert Orgs.get_org(org.uuid)
    end

    test "not while a site is linked into it" do
      owner = user_fixture()
      {:ok, org} = Orgs.create_team_org(owner, "Client")

      Repo.insert!(%Site{
        org_uuid: org.uuid,
        name: "Shop",
        url: "https://shop.example",
        status: "active"
      })

      assert {:error, :has_sites} = Orgs.delete_org(org, owner)
      assert Orgs.get_org(org.uuid)
    end

    test "sites that were unlinked don't keep it" do
      owner = user_fixture()
      {:ok, org} = Orgs.create_team_org(owner, "Client")

      Repo.insert!(%Site{
        org_uuid: org.uuid,
        name: "Shop",
        url: "https://shop.example",
        status: "unlinked"
      })

      assert :ok = Orgs.delete_org(org, owner)
      assert Orgs.get_org(org.uuid) == nil
    end

    test "not within an hour of an approval into it, which the approval limit counts" do
      owner = user_fixture()
      {:ok, org} = Orgs.create_team_org(owner, "Client")
      {:ok, request} = Linking.validate_request(site_params(key_pair()))
      {:ok, _url} = Linking.approve(request, org, owner)

      assert {:error, :recent_approvals} = Orgs.delete_org(org, owner)

      hour_ago = DateTime.add(DateTime.utc_now(), -3_700) |> DateTime.truncate(:second)

      Repo.update_all(from(r in LinkRequest, where: r.org_uuid == ^org.uuid),
        set: [inserted_at: hour_ago]
      )

      assert :ok = Orgs.delete_org(org, owner)
    end
  end

  describe "the Team page" do
    test "a member leaves from it and is sent back to the console", %{conn: conn} do
      owner = user_fixture()
      member = user_fixture()
      {:ok, org} = Orgs.create_team_org(owner, "Client")
      {:ok, _} = Orgs.add_member(org, member.email, "viewer", owner)

      {:ok, view, _html} = live(sign_in(conn, member), team_path(org))
      refute has_element?(view, "#delete-org")

      view |> element("#leave-org") |> render_click()
      assert_redirect(view, "/admin/console")
      assert Orgs.role(org.uuid, member.uuid) == nil
    end

    test "a guest of a personal organisation can leave it; its owner can't", %{conn: conn} do
      owner = user_fixture()
      guest = user_fixture()
      personal = Orgs.ensure_personal_org(owner)
      {:ok, _} = Orgs.add_member(personal, guest.email, "operator", owner)

      {:ok, view, _html} = live(sign_in(conn, owner), team_path(personal))
      refute has_element?(view, "#leave-org")
      refute has_element?(view, "#delete-org")

      {:ok, view, _html} = live(sign_in(conn, guest), team_path(personal))
      refute has_element?(view, "#delete-org")

      view |> element("#leave-org") |> render_click()
      assert_redirect(view, "/admin/console")
      assert Orgs.role(personal.uuid, guest.uuid) == nil
    end

    test "an owner removing their own row leaves, without an error", %{conn: conn} do
      a = user_fixture()
      b = user_fixture()
      {:ok, org} = Orgs.create_team_org(a, "Client")
      {:ok, _} = Orgs.add_member(org, b.email, "owner", a)
      own = Repo.get_by!(Membership, org_uuid: org.uuid, user_uuid: a.uuid)

      {:ok, view, _html} = live(sign_in(conn, a), team_path(org))
      render_click(view, "remove_member", %{"membership" => own.uuid})

      {path, flash} = assert_redirect(view)
      assert path == "/admin/console"
      assert flash["info"] =~ "You left Client"
      refute flash["error"]
      assert Orgs.role(org.uuid, a.uuid) == nil
    end

    test "the sole owner deletes an empty organisation from it; they can't leave it",
         %{conn: conn} do
      owner = user_fixture()
      {:ok, org} = Orgs.create_team_org(owner, "Client")

      {:ok, view, _html} = live(sign_in(conn, owner), team_path(org))
      refute has_element?(view, "#leave-org")

      view |> element("#delete-org") |> render_click()
      assert_redirect(view, "/admin/console")
      assert Orgs.get_org(org.uuid) == nil
    end
  end
end
