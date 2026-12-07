defmodule PhoenixKitConsole.Web.ConsolePagesTest do
  use PhoenixKitConsole.LiveCase, async: false

  import PhoenixKitConsole.ProtocolHelpers, only: [linked_site: 1, check_in: 5, token: 0]

  alias PhoenixKitConsole.Orgs
  alias PhoenixKitConsole.Schemas.{Membership, Org}
  alias PhoenixKitConsole.Test.Repo

  defp sign_in(conn, user),
    do: put_test_scope(conn, fake_scope(user_uuid: user.uuid, email: user.email))

  defp assigns(view), do: :sys.get_state(view.pid).socket.assigns

  describe "Sites, the landing page" do
    test "a first visit creates the personal organisation and offers to add a site",
         %{conn: conn} do
      user = user_fixture()
      {:ok, view, html} = live(sign_in(conn, user), "/admin/console")
      assert html =~ "No sites yet"
      assert html =~ "Add your first site"
      assert [%Org{type: "personal"}] = Repo.all(Org)
      assert [%Membership{role: "owner"}] = Repo.all(Membership)
      # One organisation: no picker.
      refute html =~ "console-org-form"

      assert %{page_title: "Console", page_section: nil} = assigns(view)
    end

    test "lists a linked site with the counts; a row opens the site", %{conn: conn} do
      user = user_fixture()
      s = linked_site(user)

      conn = sign_in(conn, user)
      {:ok, view, html} = live(conn, "/admin/console")
      assert html =~ "Shop"
      assert html =~ ~s(data-state="online")
      assert html =~ "console-counts"
      assert html =~ "console-add-site"

      {:ok, _site_view, html} =
        view |> element("#site-#{s.site_id} a") |> render_click() |> follow_redirect(conn)

      assert html =~ "site-tabs"
    end

    test "the organisation picker shows for someone in two", %{conn: conn} do
      user = user_fixture()
      Orgs.ensure_personal_org(user)
      {:ok, _} = Orgs.create_org(user, %{name: "Client", type: "team"})

      {:ok, _view, html} = live(sign_in(conn, user), "/admin/console")
      assert html =~ "console-org-form"
      assert html =~ "Client"
    end
  end

  describe "Add a site" do
    test "gives the steps and this console's address", %{conn: conn} do
      {:ok, view, html} = live(sign_in(conn, user_fixture()), "/admin/console/add")
      assert html =~ "Settings → Console"
      assert html =~ "console-address-copy"
      assert %{page_title: "Add a site", page_section: "Console"} = assigns(view)
    end
  end

  describe "a site's page" do
    test "Overview and Settings tabs, with the trail Console / site / Settings", %{conn: conn} do
      user = user_fixture()
      s = linked_site(user)

      {:ok, view, html} = live(sign_in(conn, user), "/admin/console/sites/#{s.site_id}")
      assert html =~ "site-facts"
      assert %{page_title: "Shop", page_section: "Console", page_crumbs: []} = assigns(view)

      {:ok, view, html} = live(sign_in(conn, user), "/admin/console/sites/#{s.site_id}/settings")
      assert html =~ "site-settings"
      assert html =~ "Revoke link"
      assert %{page_title: "Settings", page_crumbs: [%{label: "Shop"}]} = assigns(view)
    end

    test "a site of another organisation doesn't open", %{conn: conn} do
      s = linked_site(user_fixture())

      assert {:error, {:live_redirect, %{to: "/admin/console"}}} =
               live(sign_in(conn, user_fixture()), "/admin/console/sites/#{s.site_id}")
    end

    test "the owner revokes a site in Settings", %{conn: conn} do
      user = user_fixture()
      s = linked_site(user)

      {:ok, view, _} = live(sign_in(conn, user), "/admin/console/sites/#{s.site_id}/settings")
      html = view |> element("#site-revoke") |> render_click()
      assert html =~ ~s(data-state="unlinked")
    end

    test "a member can't revoke", %{conn: conn} do
      owner = user_fixture()
      member = user_fixture()
      s = linked_site(owner)
      org = Orgs.ensure_personal_org(owner)
      {:ok, _} = Orgs.add_member(org, member.email, "member", owner)

      {:ok, _view, html} =
        live(sign_in(conn, member), "/admin/console/sites/#{s.site_id}/settings")

      refute html =~ "site-revoke"
    end
  end

  describe "Team" do
    test "an owner adds a member; a member sees but can't manage", %{conn: conn} do
      owner = user_fixture()
      member = user_fixture()
      org = Orgs.ensure_personal_org(owner)

      {:ok, view, _} = live(sign_in(conn, owner), "/admin/console/team")

      html =
        view
        |> form("#console-add-member-form", %{"email" => member.email, "role" => "member"})
        |> render_submit()

      assert html =~ member.email
      assert Orgs.role(org.uuid, member.uuid) == "member"

      {:ok, _view, html} =
        live(sign_in(build_conn(), member), "/admin/console/team?org=#{org.uuid}")

      assert html =~ owner.email
      refute html =~ "console-add-member-form"
    end

    test "the last owner can't be demoted", %{conn: conn} do
      owner = user_fixture()
      org = Orgs.ensure_personal_org(owner)
      [%{membership: m}] = Orgs.members(org.uuid)

      {:ok, view, _} = live(sign_in(conn, owner), "/admin/console/team")

      html = render_change(view, "change_role", %{"membership" => m.uuid, "role" => "member"})
      assert html =~ "at least one owner"
      assert Orgs.role(org.uuid, owner.uuid) == "owner"
    end

    test "a new organisation is made here and becomes the one in view", %{conn: conn} do
      user = user_fixture()
      {:ok, view, _} = live(sign_in(conn, user), "/admin/console/team")

      view |> form("#console-create-org-form", %{"name" => "Client"}) |> render_submit()
      assert Enum.any?(Repo.all(Org), &(&1.name == "Client"))
      assert render(view) =~ "console-org-form"
    end
  end

  test "the site page shows shared items by kind, text only", %{conn: conn} do
    user = user_fixture()
    s = linked_site(user)

    manifest = [
      %{
        "key" => "core.failed_jobs",
        "kind" => "stat",
        "title" => "Failed jobs",
        "sensitivity" => "ops"
      },
      %{
        "key" => "core.versions",
        "kind" => "key_values",
        "title" => "Versions",
        "sensitivity" => "ops"
      },
      %{
        "key" => "wa.top",
        "kind" => "table",
        "title" => "Top pages",
        "sensitivity" => "business"
      },
      %{
        "key" => "wa.visits",
        "kind" => "series",
        "title" => "Visits",
        "sensitivity" => "business"
      }
    ]

    items = %{
      "core.failed_jobs" => %{
        "kind" => "stat",
        "data" => %{"value" => 1234},
        "attention" => "warning"
      },
      "core.versions" => %{
        "kind" => "key_values",
        "data" => %{"pairs" => [["PhoenixKit", "<b>3.12</b>"]]}
      },
      "wa.top" => %{
        "kind" => "table",
        "data" => %{"columns" => ["Page", "Views"], "rows" => [["/", 7]]}
      },
      "wa.visits" => %{
        "kind" => "series",
        "data" => %{"points" => [["2026-12-01", 3], ["2026-12-02", 5]]}
      }
    }

    {200, _} =
      check_in(s.link_id, s.keys, s.token, token(),
        extra: %{"items" => items, "manifest" => manifest, "manifest_hash" => "h"}
      )

    {:ok, _view, html} = live(sign_in(conn, user), "/admin/console/sites/#{s.site_id}")
    assert html =~ "console-item-core-failed_jobs"
    assert html =~ "1 234"
    assert html =~ "&lt;b&gt;3.12&lt;/b&gt;"
    refute html =~ "<b>3.12</b>"
    assert html =~ "Top pages"
    assert html =~ ~s(data-kind="series")

    {:ok, _view, html} = live(sign_in(conn, user), "/admin/console")
    assert html =~ ~s(data-attention="warning")
  end

  test "series values that would overflow don't break the site page", %{conn: conn} do
    user = user_fixture()
    s = linked_site(user)

    items = %{
      "x.big" => %{
        "kind" => "series",
        "data" => %{"points" => [["a", -1.0e307], ["b", 1.0e308], ["c", 1.0e308], ["d", 4]]}
      },
      "x.huge" => %{"kind" => "stat", "data" => %{"value" => Integer.pow(10, 320)}}
    }

    {200, _} = check_in(s.link_id, s.keys, s.token, token(), extra: %{"items" => items})

    # An owner sees business (unlisted) items.
    {:ok, _view, html} = live(sign_in(conn, user), "/admin/console/sites/#{s.site_id}")
    assert html =~ "console-item-x-big"
    assert html =~ "…"
  end
end
