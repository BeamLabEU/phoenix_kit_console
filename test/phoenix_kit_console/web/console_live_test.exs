defmodule PhoenixKitConsole.Web.ConsoleLiveTest do
  use PhoenixKitConsole.LiveCase, async: false

  import PhoenixKitConsole.ProtocolHelpers, only: [linked_site: 1, check_in: 5, token: 0]

  alias PhoenixKitConsole.Orgs
  alias PhoenixKitConsole.Schemas.{Membership, Org}
  alias PhoenixKitConsole.Test.Repo

  defp sign_in(conn, user),
    do: put_test_scope(conn, fake_scope(user_uuid: user.uuid, email: user.email))

  test "a first visit creates the personal organisation and shows how to link", %{conn: conn} do
    user = user_fixture()
    {:ok, _view, html} = live(sign_in(conn, user), "/admin/console")
    assert html =~ "No sites yet"
    assert [%Org{type: "personal"}] = Repo.all(Org)
    assert [%Membership{role: "owner"}] = Repo.all(Membership)
  end

  test "the admin header trail: Console, then the page", %{conn: conn} do
    user = user_fixture()
    {:ok, view, _html} = live(sign_in(conn, user), "/admin/console")
    assigns = :sys.get_state(view.pid).socket.assigns
    assert assigns.page_section == "Console"
    assert assigns.page_section_path == "/admin/console"
    assert assigns.page_title == "Sites"
  end

  test "lists a linked site as online and opens its page", %{conn: conn} do
    user = user_fixture()
    s = linked_site(user)

    {:ok, view, html} = live(sign_in(conn, user), "/admin/console")
    assert html =~ "Shop"
    assert html =~ ~s(data-state="online")

    html = view |> element("#site-#{s.site_id} a") |> render_click()
    assert html =~ "site-detail-#{s.site_id}"
    assert html =~ "Revoke link"
  end

  test "a site of another organisation doesn't open", %{conn: conn} do
    s = linked_site(user_fixture())
    stranger = user_fixture()

    {:ok, _view, html} = live(sign_in(conn, stranger), "/admin/console?site=#{s.site_id}")
    refute html =~ "site-detail-"
    refute html =~ "Shop"
  end

  test "the owner revokes a site from its page", %{conn: conn} do
    user = user_fixture()
    s = linked_site(user)
    org = Orgs.ensure_personal_org(user)

    {:ok, view, _} =
      live(sign_in(conn, user), "/admin/console?org=#{org.uuid}&site=#{s.site_id}")

    html = view |> element("button", "Revoke link") |> render_click()
    assert html =~ ~s(data-state="unlinked")
  end

  test "an owner adds a member; a member sees but can't manage", %{conn: conn} do
    owner = user_fixture()
    member = user_fixture()
    org = Orgs.ensure_personal_org(owner)

    {:ok, view, _} = live(sign_in(conn, owner), "/admin/console?org=#{org.uuid}&view=members")

    html =
      view
      |> form("#console-add-member-form", %{"email" => member.email, "role" => "member"})
      |> render_submit()

    assert html =~ member.email
    assert Orgs.role(org.uuid, member.uuid) == "member"

    {:ok, _view, html} =
      live(sign_in(build_conn(), member), "/admin/console?org=#{org.uuid}&view=members")

    assert html =~ owner.email
    refute html =~ "console-add-member-form"
  end

  test "the last owner can't be demoted", %{conn: conn} do
    owner = user_fixture()
    org = Orgs.ensure_personal_org(owner)
    [%{membership: m}] = Orgs.members(org.uuid)

    {:ok, view, _} = live(sign_in(conn, owner), "/admin/console?org=#{org.uuid}&view=members")

    html = render_change(view, "change_role", %{"membership" => m.uuid, "role" => "member"})
    assert html =~ "at least one owner"
    assert Orgs.role(org.uuid, owner.uuid) == "owner"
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

    {:ok, _view, html} = live(sign_in(conn, user), "/admin/console?site=#{s.site_id}")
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
    {:ok, _view, html} = live(sign_in(conn, user), "/admin/console?site=#{s.site_id}")
    assert html =~ "console-item-x-big"
    assert html =~ "…"
  end
end
