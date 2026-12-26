defmodule PhoenixKitConsole.Web.TeamChangesTest do
  @moduledoc """
  Team changes beyond adding and removing: the limits on invitations, renaming a team
  organisation, the entries and notices of starting, leaving and deleting one, and notices
  worded in the recipient's language.
  """
  use PhoenixKitConsole.LiveCase, async: false

  import Ecto.Query, only: [from: 2]

  alias PhoenixKit.Activity.Entry
  alias PhoenixKitConsole.Orgs
  alias PhoenixKitConsole.Schemas.Invite
  alias PhoenixKitConsole.Test.Repo

  defp sign_in(conn, user),
    do: put_test_scope(conn, fake_scope(user_uuid: user.uuid, email: user.email))

  defp team_path(org), do: "/admin/console/orgs/#{org.uuid}/team"

  defp entries(action, where_fun) do
    from(e in Entry, where: e.action == ^action)
    |> Repo.all()
    |> Enum.filter(where_fun)
  end

  defp notice_text(user_uuid, action) do
    Repo.one(
      from(e in Entry,
        where: e.target_uuid == ^user_uuid and e.action == ^action,
        select: e.metadata["notification_text"]
      )
    )
  end

  defp fresh_email, do: "nobody-#{System.unique_integer([:positive])}@example.com"

  describe "the limits on invitations" do
    test "an organisation holds at most open_invites_per_org/0 open invitations" do
      owner = user_fixture()
      {:ok, org} = Orgs.create_team_org(owner, "Client")

      for _ <- 1..Orgs.open_invites_per_org() do
        Repo.insert!(%Invite{org_uuid: org.uuid, email: fresh_email(), role: "viewer"})
      end

      assert {:error, :too_many_invites} = Orgs.invite(org, fresh_email(), "viewer", owner)
    end

    test "a person sends at most invites_per_hour/0 an hour, cancelled ones and other organisations included" do
      owner = user_fixture()
      {:ok, a} = Orgs.create_team_org(owner, "A")
      {:ok, b} = Orgs.create_team_org(owner, "B")
      half = div(Orgs.invites_per_hour(), 2)

      for org <- [a, b], _ <- 1..half do
        {:ok, invite} = Orgs.invite(org, fresh_email(), "viewer", owner)
        :ok = Orgs.cancel_invite(org, invite.uuid, owner)
      end

      assert {:error, :too_many_invites_sent} = Orgs.invite(a, fresh_email(), "viewer", owner)

      # Someone else in the same team still can.
      other = user_fixture()
      {:ok, _} = Orgs.add_member(a, other.email, "owner", owner)
      assert {:ok, _} = Orgs.invite(a, fresh_email(), "viewer", other)
    end

    test "an account gets at most invite_notices_per_day/0 invitation notices a day" do
      person = user_fixture()

      for n <- 1..(PhoenixKitConsole.TeamNotices.invite_notices_per_day() + 2) do
        owner = user_fixture()
        {:ok, org} = Orgs.create_team_org(owner, "Org #{n}")
        {:ok, _} = Orgs.invite(org, person.email, "viewer", owner)
      end

      assert Repo.aggregate(
               from(e in Entry,
                 where: e.target_uuid == ^person.uuid and e.action == "console.team_invited"
               ),
               :count
             ) == PhoenixKitConsole.TeamNotices.invite_notices_per_day()
    end

    test "the limits are set in config; a value that isn't a positive integer is the default" do
      owner = user_fixture()
      {:ok, org} = Orgs.create_team_org(owner, "Client")

      Application.put_env(:phoenix_kit_console, :open_invites_per_org, 2)
      on_exit(fn -> Application.delete_env(:phoenix_kit_console, :open_invites_per_org) end)

      {:ok, _} = Orgs.invite(org, fresh_email(), "viewer", owner)
      {:ok, _} = Orgs.invite(org, fresh_email(), "viewer", owner)
      assert {:error, :too_many_invites} = Orgs.invite(org, fresh_email(), "viewer", owner)

      for bad <- [0, -1, "3", nil] do
        Application.put_env(:phoenix_kit_console, :invites_per_hour, bad)
        assert Orgs.invites_per_hour() == 20
      end

      Application.delete_env(:phoenix_kit_console, :invites_per_hour)
      Application.put_env(:phoenix_kit_console, :invite_notices_per_day, 1)
      on_exit(fn -> Application.delete_env(:phoenix_kit_console, :invite_notices_per_day) end)
      assert PhoenixKitConsole.TeamNotices.invite_notices_per_day() == 1
    end

    test "the Team page says when a limit is reached", %{conn: conn} do
      owner = user_fixture()
      {:ok, org} = Orgs.create_team_org(owner, "Client")

      for _ <- 1..Orgs.open_invites_per_org() do
        Repo.insert!(%Invite{org_uuid: org.uuid, email: fresh_email(), role: "viewer"})
      end

      {:ok, view, _html} = live(sign_in(conn, owner), team_path(org))

      html = render_submit(view, "add_member", %{"email" => fresh_email(), "role" => "viewer"})

      assert html =~ "already has 50 open invitations"
    end
  end

  test "the inviter is told the invitation waits for a confirmed email", %{conn: conn} do
    owner = user_fixture()
    {:ok, org} = Orgs.create_team_org(owner, "Client")
    {:ok, view, _html} = live(sign_in(conn, owner), team_path(org))

    html = render_submit(view, "add_member", %{"email" => fresh_email(), "role" => "viewer"})

    assert html =~ "with that email address confirmed"
    assert html =~ "with this email confirmed"
  end

  test "a notice is worded in the recipient's language, not the actor's" do
    owner = user_fixture()
    estonian = user_fixture()
    english = user_fixture()

    estonian
    |> Ecto.Changeset.change(custom_fields: %{"preferred_locale" => "et-EE"})
    |> Repo.update!()

    {:ok, org} = Orgs.create_team_org(owner, "Client")

    Gettext.with_locale(PhoenixKitConsole.Gettext, "ru", fn ->
      {:ok, _} = Orgs.add_member(org, estonian.email, "viewer", owner)
      {:ok, _} = Orgs.add_member(org, english.email, "viewer", owner)
    end)

    assert notice_text(estonian.uuid, "console.team_added") =~ "lisas sind"
    # No preference: the site's content language (English here), never the actor's Russian.
    assert notice_text(english.uuid, "console.team_added") =~ "added you to the team of"
  end

  describe "renaming a team organisation" do
    test "an owner renames it; the name is cleaned and the change recorded" do
      owner = user_fixture()
      {:ok, org} = Orgs.create_team_org(owner, "Clinet")

      assert {:ok, %{name: "Client"}} = Orgs.rename(org, "  Client  ", owner)
      assert Orgs.get_org(org.uuid).name == "Client"

      assert [entry] = entries("console.org_renamed", &(&1.resource_uuid == org.uuid))
      assert entry.actor_uuid == owner.uuid
      assert entry.metadata["from"] == "Clinet" and entry.metadata["to"] == "Client"
    end

    test "only an owner, never blank, never a personal organisation" do
      owner = user_fixture()
      viewer = user_fixture()
      {:ok, org} = Orgs.create_team_org(owner, "Client")
      {:ok, _} = Orgs.add_member(org, viewer.email, "viewer", owner)

      assert {:error, :forbidden} = Orgs.rename(org, "Mine", viewer)
      assert {:error, :org_name} = Orgs.rename(org, "   ", owner)

      assert {:error, :personal_org} =
               Orgs.rename(Orgs.ensure_personal_org(owner), "Other", owner)

      assert Orgs.get_org(org.uuid).name == "Client"
    end

    test "from the Team page", %{conn: conn} do
      owner = user_fixture()
      viewer = user_fixture()
      {:ok, org} = Orgs.create_team_org(owner, "Clinet")
      {:ok, _} = Orgs.add_member(org, viewer.email, "viewer", owner)

      {:ok, view, _html} = live(sign_in(conn, owner), team_path(org))
      html = view |> form("#rename-org-form", %{"name" => "Client"}) |> render_submit()
      assert html =~ "now called Client"
      assert Orgs.get_org(org.uuid).name == "Client"

      {:ok, view, _html} = live(sign_in(conn, viewer), team_path(org))
      refute has_element?(view, "#rename-org-form")

      {:ok, view, _html} =
        live(sign_in(conn, owner), team_path(Orgs.ensure_personal_org(owner)))

      refute has_element?(view, "#rename-org-form")
    end
  end

  describe "starting, leaving and deleting are recorded" do
    test "starting a team organisation is recorded" do
      owner = user_fixture()
      {:ok, org} = Orgs.create_team_org(owner, "Client")

      assert [%{actor_uuid: actor}] =
               entries("console.org_created", &(&1.resource_uuid == org.uuid))

      assert actor == owner.uuid
    end

    test "the owners are told when someone leaves" do
      owner = user_fixture()
      member = user_fixture()
      {:ok, org} = Orgs.create_team_org(owner, "Client")
      {:ok, _} = Orgs.add_member(org, member.email, "viewer", owner)

      :ok = Orgs.leave(org, member)

      assert notice_text(owner.uuid, "console.team_left") =~ "left the team of Client"
      assert notice_text(member.uuid, "console.team_left") == nil
    end

    test "the people of a deleted organisation are told; the deletion is recorded" do
      owner = user_fixture()
      member = user_fixture()
      {:ok, org} = Orgs.create_team_org(owner, "Client")
      {:ok, _} = Orgs.add_member(org, member.email, "viewer", owner)

      :ok = Orgs.delete_org(org, owner)

      assert notice_text(member.uuid, "console.team_org_deleted") =~
               "deleted the console organisation Client"

      assert notice_text(owner.uuid, "console.team_org_deleted") == nil
      assert [_] = entries("console.org_deleted", &(&1.resource_uuid == org.uuid))
    end
  end
end
