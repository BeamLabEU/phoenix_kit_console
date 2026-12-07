defmodule PhoenixKitConsole.Web.ConsoleLiveTest do
  use PhoenixKitConsole.LiveCase, async: false

  import PhoenixKitConsole.ProtocolHelpers, only: [linked_site: 1]

  alias PhoenixKitConsole.Orgs
  alias PhoenixKitConsole.Schemas.{Membership, Org}
  alias PhoenixKitConsole.Test.Repo

  defp sign_in(conn, user),
    do: put_test_scope(conn, fake_scope(user_uuid: user.uuid, email: user.email))

  test "a first visit creates the personal organisation and shows how to link", %{conn: conn} do
    user = user_fixture()
    {:ok, _view, html} = live(sign_in(conn, user), "/dashboard/console")
    assert html =~ "No sites yet"
    assert [%Org{type: "personal"}] = Repo.all(Org)
    assert [%Membership{role: "owner"}] = Repo.all(Membership)
  end

  test "lists a linked site as online and opens its page", %{conn: conn} do
    user = user_fixture()
    s = linked_site(user)

    {:ok, view, html} = live(sign_in(conn, user), "/dashboard/console")
    assert html =~ "Shop"
    assert html =~ ~s(data-state="online")

    html = view |> element("#site-#{s.site_id} a") |> render_click()
    assert html =~ "site-detail-#{s.site_id}"
    assert html =~ "Revoke link"
  end

  test "a site of another organisation doesn't open", %{conn: conn} do
    s = linked_site(user_fixture())
    stranger = user_fixture()

    {:ok, _view, html} = live(sign_in(conn, stranger), "/dashboard/console?site=#{s.site_id}")
    refute html =~ "site-detail-"
    refute html =~ "Shop"
  end

  test "the owner revokes a site from its page", %{conn: conn} do
    user = user_fixture()
    s = linked_site(user)
    org = Orgs.ensure_personal_org(user)

    {:ok, view, _} =
      live(sign_in(conn, user), "/dashboard/console?org=#{org.uuid}&site=#{s.site_id}")

    html = view |> element("button", "Revoke link") |> render_click()
    assert html =~ ~s(data-state="unlinked")
  end

  test "an owner adds a member; a member sees but can't manage", %{conn: conn} do
    owner = user_fixture()
    member = user_fixture()
    org = Orgs.ensure_personal_org(owner)

    {:ok, view, _} = live(sign_in(conn, owner), "/dashboard/console?org=#{org.uuid}&view=members")

    html =
      view
      |> form("#console-add-member-form", %{"email" => member.email, "role" => "member"})
      |> render_submit()

    assert html =~ member.email
    assert Orgs.role(org.uuid, member.uuid) == "member"

    {:ok, _view, html} =
      live(sign_in(build_conn(), member), "/dashboard/console?org=#{org.uuid}&view=members")

    assert html =~ owner.email
    refute html =~ "console-add-member-form"
  end

  test "the last owner can't be demoted", %{conn: conn} do
    owner = user_fixture()
    org = Orgs.ensure_personal_org(owner)
    [%{membership: m}] = Orgs.members(org.uuid)

    {:ok, view, _} = live(sign_in(conn, owner), "/dashboard/console?org=#{org.uuid}&view=members")

    html = render_change(view, "change_role", %{"membership" => m.uuid, "role" => "member"})
    assert html =~ "at least one owner"
    assert Orgs.role(org.uuid, owner.uuid) == "owner"
  end
end
