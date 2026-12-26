defmodule PhoenixKitConsole.Web.OrgsAndGuidesTest do
  @moduledoc """
  Organisation Team pages and New organisation, unlinked sites, the personal organisation's
  name, the link page without a request, the approval limit's words and times in the
  viewer's zone.
  """
  use PhoenixKitConsole.LiveCase, async: false

  import Ecto.Query, only: [from: 2]

  import PhoenixKitConsole.ProtocolHelpers,
    only: [check_in: 5, linked_site: 1, key_pair: 0, site_params: 1, token: 0]

  alias PhoenixKit.Users.Auth.User
  alias PhoenixKitConsole.{Linking, Orgs, Sites}
  alias PhoenixKitConsole.Schemas.{LinkRequest, Org, Site}
  alias PhoenixKitConsole.Test.Repo
  alias PhoenixKitConsole.Web.Components

  defp sign_in(conn, user),
    do: put_test_scope(conn, fake_scope(user_uuid: user.uuid, email: user.email))

  describe "a team organisation without sites" do
    test "shows on the landing page with its Team link, and its Team page invites",
         %{conn: conn} do
      owner = user_fixture()
      {:ok, org} = Orgs.create_team_org(owner, "Client")

      {:ok, view, html} = live(sign_in(conn, owner), "/admin/console")
      assert html =~ "Client"
      assert html =~ "No sites in this organisation yet"
      assert has_element?(view, "#org-team-#{org.uuid}")

      {:ok, team, html} = live(sign_in(conn, owner), "/admin/console/orgs/#{org.uuid}/team")
      assert html =~ "Client has no sites yet"
      assert html =~ "console-add-member-form"

      team
      |> form("#console-add-member-form", %{"email" => "new@example.com", "role" => "viewer"})
      |> render_submit()

      assert [%{email: "new@example.com"}] = Orgs.invites(org.uuid)
    end

    test "someone outside the organisation is sent back to the console", %{conn: conn} do
      {:ok, org} = Orgs.create_team_org(user_fixture(), "Client")

      assert {:error, {:live_redirect, %{to: "/admin/console"}}} =
               live(sign_in(conn, user_fixture()), "/admin/console/orgs/#{org.uuid}/team")

      assert {:error, {:live_redirect, %{to: "/admin/console"}}} =
               live(sign_in(conn, user_fixture()), "/admin/console/orgs/not-a-uuid/team")
    end

    test "opening the organisation's Team page or a site's address joins nothing",
         %{conn: conn} do
      owner = user_fixture()

      invited =
        user_fixture()
        |> Ecto.Changeset.change(confirmed_at: DateTime.utc_now() |> DateTime.truncate(:second))
        |> Repo.update!()

      {:ok, org} = Orgs.create_team_org(owner, "Client X")
      {:ok, _} = Orgs.invite(org, invited.email, "viewer", owner)
      site = PhoenixKitConsole.ProtocolHelpers.linked_site(owner)

      Repo.update_all(
        from(s in PhoenixKitConsole.Schemas.Site, where: s.uuid == ^site.site_id),
        set: [org_uuid: org.uuid]
      )

      assert {:error, {:live_redirect, %{to: "/admin/console"}}} =
               live(sign_in(conn, invited), "/admin/console/orgs/#{org.uuid}/team")

      assert {:error, {:live_redirect, %{to: "/admin/console"}}} =
               live(sign_in(build_conn(), invited), "/admin/console/sites/#{site.site_id}")

      assert Orgs.role(org.uuid, invited.uuid) == nil

      # The console's page lists it to accept.
      {:ok, _view, html} = live(sign_in(build_conn(), invited), "/admin/console")
      assert html =~ "pending-invites"
      assert html =~ "Client X"
    end

    test "an invitation is accepted only by the account it is for", %{conn: conn} do
      owner = user_fixture()

      confirmed = fn u ->
        u
        |> Ecto.Changeset.change(confirmed_at: DateTime.utc_now() |> DateTime.truncate(:second))
        |> Repo.update!()
      end

      invited = confirmed.(user_fixture())
      other = confirmed.(user_fixture())
      {:ok, org} = Orgs.create_team_org(owner, "Client X")
      {:ok, invite} = Orgs.invite(org, invited.email, "viewer", owner)

      # Another person sending the invitation's id from their own page: nothing happens.
      {:ok, view, _} = live(sign_in(conn, other), "/admin/console")
      render_click(view, "accept_invite", %{"invite" => invite.uuid})
      render_click(view, "decline_invite", %{"invite" => invite.uuid})
      assert Orgs.role(org.uuid, other.uuid) == nil
      assert [_] = Orgs.invites(org.uuid)

      {:ok, view, _} = live(sign_in(build_conn(), invited), "/admin/console")
      view |> element("#accept-invite-#{invite.uuid}") |> render_click()
      assert Orgs.role(org.uuid, invited.uuid) == "viewer"
    end

    test "a member removed meanwhile is sent back on the next reload", %{conn: conn} do
      owner = user_fixture()
      member = user_fixture()
      {:ok, org} = Orgs.create_team_org(owner, "Client")
      {:ok, m} = Orgs.add_member(org, member.email, "viewer", owner)

      {:ok, view, html} = live(sign_in(conn, member), "/admin/console/orgs/#{org.uuid}/team")
      refute html =~ "console-add-member-form"

      :ok = Orgs.remove_member(org, m.uuid, owner)
      assert_redirect(view, "/admin/console", 1_000)
    end
  end

  describe "New organisation" do
    test "creates a team organisation owned by the person and opens its Team page",
         %{conn: conn} do
      user = user_fixture()
      {:ok, view, html} = live(sign_in(conn, user), "/admin/console/orgs/new")
      assert html =~ "console-new-org-form"

      assert {:error, {:live_redirect, %{to: "/admin/console/orgs/" <> _}}} =
               view |> form("#console-new-org-form", %{"name" => "  Acme  "}) |> render_submit()

      assert [%Org{name: "Acme", type: "team"} = org] =
               Repo.all(from(o in Org, where: o.type == "team"))

      assert Orgs.role(org.uuid, user.uuid) == "owner"
    end

    test "a blank name is refused" do
      assert {:error, :org_name} = Orgs.create_team_org(user_fixture(), "   ")
      assert {:error, :org_name} = Orgs.create_team_org(user_fixture(), nil)
    end

    test "at most the hourly limit per person; joining someone else's doesn't count" do
      user = user_fixture()
      other = user_fixture()
      {:ok, theirs} = Orgs.create_team_org(other, "Theirs")
      {:ok, _} = Orgs.add_member(theirs, user.email, "owner", other)

      for n <- 1..Orgs.team_orgs_per_hour(),
          do: assert({:ok, _} = Orgs.create_team_org(user, "Org #{n}"))

      assert {:error, :too_many_orgs} = Orgs.create_team_org(user, "One more")
      assert {:ok, _} = Orgs.create_team_org(other, "Still fine")
    end

    test "a name is cut to what the column holds, in code points" do
      {:ok, org} = Orgs.create_team_org(user_fixture(), String.duplicate("👩‍💻", 100))
      assert String.length(org.name) <= 200
    end
  end

  describe "the personal organisation's name" do
    test "is the person's name, else a mail address that reaches them, never a placeholder" do
      assert Orgs.personal_name(%{first_name: "Ann", last_name: " Lee ", email: "a@x.ee"}) ==
               "Ann Lee"

      assert Orgs.personal_name(%{username: "ann", email: "a@x.ee"}) == "a@x.ee"
      assert Orgs.personal_name(%{email: "a@x.ee"}) == "a@x.ee"

      managed = %User{
        email: "org-1@organization.invalid",
        managed_by_members: true,
        contact_email: nil
      }

      assert Orgs.personal_name(managed) == "Personal"
      assert Orgs.personal_name(%{managed | organization_name: "Acme Ltd"}) == "Acme Ltd"
      assert Orgs.personal_name(%{managed | contact_email: "hi@acme.ee"}) == "hi@acme.ee"
    end

    test "one still named after the login email takes the name once there is one" do
      user = user_fixture()
      org = Orgs.ensure_personal_org(user)
      assert org.name == user.email

      named = %{user | first_name: "Ann", last_name: "Lee"}
      assert %Org{name: "Ann Lee"} = Orgs.ensure_personal_org(named)
      assert Repo.get(Org, org.uuid).name == "Ann Lee"

      # A name that isn't the old default is left alone.
      assert %Org{name: "Ann Lee"} = Orgs.ensure_personal_org(%{named | first_name: "Bo"})
    end
  end

  describe "unlinked sites" do
    test "are listed under their organisation and their page says so, read-only",
         %{conn: conn} do
      user = user_fixture()
      s = linked_site(user)
      site = Repo.get(Site, s.site_id) |> Repo.preload(:links)
      :ok = Sites.revoke(site, %{uuid: user.uuid})

      {:ok, view, html} = live(sign_in(conn, user), "/admin/console")
      assert html =~ "Unlinked sites (1)"
      assert has_element?(view, "#unlinked-site-#{s.site_id}")
      # Open or closed is the browser's: the page's updates must leave it as it is.
      assert has_element?(view, ~s(details[id^="unlinked-"][phx-mounted*="ignore_attrs"]))
      refute html =~ "No sites yet"

      {:ok, _site, html} = live(sign_in(conn, user), "/admin/console/sites/#{s.site_id}")
      assert html =~ "site-unlinked"
      refute html =~ "Nothing shared yet"

      # Nothing is asked of a site with no link.
      assert is_nil(Repo.get(Site, s.site_id).live_wanted_until)

      # A second revoke (another tab) leaves the date as it was.
      Repo.update_all(from(x in Site, where: x.uuid == ^s.site_id),
        set: [unlinked_at: ~U[2026-01-01 00:00:00Z]]
      )

      :ok = Sites.revoke(site, %{uuid: user.uuid})
      assert Repo.get(Site, s.site_id).unlinked_at == ~U[2026-01-01 00:00:00Z]
    end

    test "notices alone count as kept data, and go with it", %{conn: conn} do
      user = user_fixture()
      s = linked_site(user)

      notice = %{
        "id" => "evt_1_abcdefgh",
        "seq" => 1,
        "key" => "k.a",
        "state" => "open",
        "title" => "Pump off"
      }

      {200, _} =
        check_in(s.link_id, s.keys, s.token, token(), extra: %{"notices" => [notice]})

      :ok = Sites.unlink_site(s.site_id, :site)
      assert Sites.shared_data?(s.site_id)

      {:ok, view, _html} = live(sign_in(conn, user), "/admin/console/sites/#{s.site_id}")
      view |> element("#site-delete-shared") |> render_click()
      refute Sites.shared_data?(s.site_id)
      assert PhoenixKitConsole.Notices.list(s.site_id) == []
    end

    test "a site that unlinked itself keeps what it shared until an owner deletes it",
         %{conn: conn} do
      user = user_fixture()
      operator = user_fixture()
      s = linked_site(user)
      org = Orgs.ensure_personal_org(user)
      {:ok, _} = Orgs.add_member(org, operator.email, "operator", user)
      PhoenixKitConsole.History.record(s.site_id, [{"x", 1}], DateTime.utc_now())
      :ok = Sites.unlink_site(s.site_id, :site)
      assert Sites.shared_data?(s.site_id)

      # Not an owner: told it's kept, no button.
      {:ok, _view, html} =
        live(sign_in(build_conn(), operator), "/admin/console/sites/#{s.site_id}")

      assert html =~ "is kept until an owner deletes it"
      refute html =~ "site-delete-shared"

      {:ok, view, _html} = live(sign_in(conn, user), "/admin/console/sites/#{s.site_id}")
      assert has_element?(view, "#site-delete-shared")
      view |> element("#site-delete-shared") |> render_click()
      refute Sites.shared_data?(s.site_id)
      refute has_element?(view, "#site-delete-shared")
      assert render(view) =~ "what it shared is gone"
    end

    test "are bounded per organisation, with the full count" do
      user = user_fixture()
      org = Orgs.ensure_personal_org(user)

      for n <- 1..3 do
        Repo.insert!(%Site{
          org_uuid: org.uuid,
          name: "Old #{n}",
          url: "https://old#{n}.example",
          status: "unlinked",
          unlinked_at: DateTime.utc_now() |> DateTime.add(-n) |> DateTime.truncate(:second)
        })
      end

      assert {[%Site{name: "Old 1"}, %Site{name: "Old 2"}], 3} = Sites.list_unlinked(org.uuid, 2)
      assert {[_, _, _], 3} = Sites.list_unlinked(org.uuid, 5)
    end

    test "are read for several organisations at once, each bounded on its own" do
      user = user_fixture()
      personal = Orgs.ensure_personal_org(user)
      {:ok, team} = Orgs.create_team_org(user, "Team")
      {:ok, empty} = Orgs.create_team_org(user, "Empty")

      for {org, n} <- [{personal, 1}, {personal, 2}, {personal, 3}, {team, 4}] do
        Repo.insert!(%Site{
          org_uuid: org.uuid,
          name: "Old #{n}",
          url: "https://old#{n}.example",
          status: "unlinked",
          unlinked_at: DateTime.utc_now() |> DateTime.add(-n) |> DateTime.truncate(:second)
        })
      end

      by_org = Sites.list_unlinked_by_org([personal.uuid, team.uuid, empty.uuid], 2)

      assert {[%Site{name: "Old 1"}, %Site{name: "Old 2"}], 3} = by_org[personal.uuid]
      assert {[%Site{name: "Old 4"}], 1} = by_org[team.uuid]
      assert by_org[empty.uuid] == {[], 0}
      assert Sites.list_unlinked_by_org([], 2) == %{}
    end
  end

  test "revoking asks in the kit's dialog, with its own words", %{conn: conn} do
    user = user_fixture()
    s = linked_site(user)

    {:ok, _view, html} = live(sign_in(conn, user), "/admin/console/sites/#{s.site_id}/settings")
    assert html =~ ~s(data-pk-confirm-title="Revoke this site&#39;s link?")
    assert html =~ ~s(data-pk-confirm-label="Revoke link")
  end

  describe "the link page" do
    test "opened without a request says so and shows the way back", %{conn: conn} do
      {:ok, view, html} = live(sign_in(conn, user_fixture()), "/admin/console/link")
      assert html =~ "There is no linking request here."
      assert html =~ "Settings → Console"
      assert has_element?(view, "#link-back[href='/admin/console']")
    end

    test "the approval limit says how many and when the next one is possible", %{conn: conn} do
      user = user_fixture()
      org = Orgs.ensure_personal_org(user)

      for _ <- 1..Linking.approvals_per_hour() do
        Repo.insert!(%LinkRequest{
          org_uuid: org.uuid,
          approved_by_uuid: user.uuid,
          code_hash: :crypto.strong_rand_bytes(16) |> Base.encode16(),
          public_key: "k",
          site_url: "https://shop.example",
          callback: "https://shop.example/cb",
          name: "Shop",
          status: "approved",
          expires_at: DateTime.utc_now() |> DateTime.add(120) |> DateTime.truncate(:second)
        })
      end

      assert Linking.next_approval_in(user.uuid) in 3500..3600

      {:ok, view, _} =
        live(
          sign_in(conn, user),
          "/admin/console/link?" <> URI.encode_query(site_params(key_pair()))
        )

      html = view |> form("#link-approve-form", %{"org_uuid" => org.uuid}) |> render_submit()
      assert html =~ "up to 30 links an hour"
      assert html =~ "60 min"
    end
  end

  describe "times" do
    test "are shown in the viewer's zone, saying which" do
      at = ~U[2026-07-01 10:00:05Z]
      assert Components.exact_time(at, "Europe/Tallinn") == "2026-07-01 13:00:05 Europe/Tallinn"
      assert Components.exact_time(at, "2", seconds: false) == "2026-07-01 12:00 UTC+2"
      assert Components.exact_time(at, "0") == "2026-07-01 10:00:05 UTC"
      assert Components.exact_time(nil, "0") == "—"
      # A value the zone helpers can't use stays UTC, and says so.
      assert Components.exact_time(at, "bad") == "2026-07-01 10:00:05 UTC"
    end
  end
end
