defmodule PhoenixKitConsole.Web.LinkLiveTest do
  use PhoenixKitConsole.LiveCase, async: false

  import PhoenixKitConsole.ProtocolHelpers, only: [key_pair: 0, site_params: 1]

  alias PhoenixKit.ConsoleAgent.Crypto
  alias PhoenixKitConsole.Orgs
  alias PhoenixKitConsole.Schemas.LinkRequest
  alias PhoenixKitConsole.Test.Repo

  defp sign_in(conn, user),
    do: put_test_scope(conn, fake_scope(user_uuid: user.uuid, email: user.email))

  defp link_path(params), do: "/admin/console/link?" <> URI.encode_query(params)

  test "GET /console/link forwards the query to the approval page", %{conn: conn} do
    conn = get(conn, "/console/link?a=1&b=2")
    assert redirected_to(conn) == "/admin/console/link?a=1&b=2"
  end

  test "GET /console/link tells a person in plain text when the console is off", %{conn: conn} do
    PhoenixKitConsole.disable_system()
    off = get(conn, "/console/link?a=1")
    PhoenixKitConsole.enable_system()

    assert off.status == 503
    assert [content_type] = get_resp_header(off, "content-type")
    assert content_type =~ "text/plain"
    assert off.resp_body =~ "Console is switched off"
  end

  test "shows the site and its fingerprint, approves into the personal organisation", %{
    conn: conn
  } do
    user = user_fixture()
    keys = key_pair()
    params = site_params(keys)

    {:ok, view, html} = live(sign_in(conn, user), link_path(params))
    assert html =~ "Shop"
    assert html =~ Crypto.fingerprint(keys.public)

    org = Orgs.ensure_personal_org(user)

    assert {:error, {:redirect, %{to: url}}} =
             view |> form("#link-approve-form", %{"org_uuid" => org.uuid}) |> render_submit()

    assert String.starts_with?(url, params["callback"] <> "?")
    query = url |> URI.parse() |> Map.get(:query) |> URI.decode_query()
    assert query["state"] == params["state"]
    assert is_binary(query["code"])
    assert Repo.aggregate(LinkRequest, :count) == 1
  end

  test "approving into a new organisation creates it, owned by the approver", %{conn: conn} do
    user = user_fixture()
    params = site_params(key_pair())

    {:ok, view, _html} = live(sign_in(conn, user), link_path(params))

    html = view |> form("#link-approve-form") |> render_change(%{"org_uuid" => "new"})
    assert html =~ "link-new-org"

    html =
      view
      |> form("#link-approve-form")
      |> render_submit(%{"org_uuid" => "new", "new_org_name" => " "})

    assert html =~ "Give the new organisation a name."

    assert {:error, {:redirect, %{to: url}}} =
             view
             |> form("#link-approve-form")
             |> render_submit(%{"org_uuid" => "new", "new_org_name" => "Client"})

    assert String.starts_with?(url, params["callback"] <> "?")

    assert {org, "owner"} =
             Enum.find(Orgs.list_for_user(user), fn {o, _} -> o.name == "Client" end)

    assert org.type == "team"
  end

  test "a demotion while the approval page is open prevents approval", %{conn: conn} do
    owner = user_fixture()
    operator = user_fixture()
    {:ok, team} = Orgs.create_org(owner, %{name: "Team"})
    {:ok, membership} = Orgs.add_member(team, operator.email, "operator", owner)
    {:ok, view, html} = live(sign_in(conn, operator), link_path(site_params(key_pair())))
    assert html =~ team.uuid

    :ok = Orgs.change_role(team, membership.uuid, "viewer", owner)
    html = render_submit(view, "approve", %{"org_uuid" => team.uuid})
    assert html =~ "You can&#39;t link sites into that organisation"
    refute Repo.exists?(LinkRequest)
  end

  test "deny sends the browser back with error=denied", %{conn: conn} do
    user = user_fixture()
    params = site_params(key_pair())
    {:ok, view, _} = live(sign_in(conn, user), link_path(params))

    assert {:error, {:redirect, %{to: url}}} = view |> element("button", "Deny") |> render_click()
    assert url =~ "error=denied"
    assert Repo.aggregate(LinkRequest, :count) == 0
  end

  test "a member can't approve into a team organisation, even by a forged submit", %{conn: conn} do
    owner = user_fixture()
    member = user_fixture()
    {:ok, team} = Orgs.create_org(owner, %{name: "Team", type: "team"})
    {:ok, _} = Orgs.add_member(team, member.email, "viewer", owner)

    {:ok, view, html} = live(sign_in(conn, member), link_path(site_params(key_pair())))
    refute html =~ ~s(value="#{team.uuid}")

    html = render_submit(view, "approve", %{"org_uuid" => team.uuid})
    assert html =~ "can&#39;t link sites into that organisation"
    assert Repo.aggregate(LinkRequest, :count) == 0
  end

  test "a callback on another site is refused before anything is offered", %{conn: conn} do
    user = user_fixture()

    params =
      site_params(key_pair())
      |> Map.put("callback", "https://evil.example/steal")

    {:ok, _view, html} = live(sign_in(conn, user), link_path(params))
    assert html =~ "link-error"
    refute html =~ "link-approve-form"
  end
end
