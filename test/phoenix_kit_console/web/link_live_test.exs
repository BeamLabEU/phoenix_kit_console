defmodule PhoenixKitConsole.Web.LinkLiveTest do
  use PhoenixKitConsole.LiveCase, async: false

  import PhoenixKitConsole.ProtocolHelpers, only: [key_pair: 0, site_params: 1]

  import Ecto.Query, only: [from: 2]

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

  defp confirm(user) do
    user
    |> Ecto.Changeset.change(confirmed_at: DateTime.utc_now() |> DateTime.truncate(:second))
    |> Repo.update!()
  end

  defp rename(org, name) do
    Repo.update_all(from(o in PhoenixKitConsole.Schemas.Org, where: o.uuid == ^org.uuid),
      set: [name: name]
    )
  end

  test "the person's own organisation is preselected, ahead of one they were invited into",
       %{conn: conn} do
    alice = user_fixture()
    bob = user_fixture()
    alices = Orgs.ensure_personal_org(alice)
    bobs = Orgs.ensure_personal_org(bob)
    # Personal organisations sort by name: Alice's would come first.
    rename(alices, "Alice")
    rename(bobs, "Bob")
    {:ok, _} = Orgs.add_member(alices, bob.email, "operator", alice)

    {:ok, view, _html} = live(sign_in(conn, bob), link_path(site_params(key_pair())))

    assert has_element?(view, ~s(label.select > select[name="org_uuid"]))
    assert has_element?(view, ~s(#link-org option[value="#{bobs.uuid}"][selected]), "Bob")
    refute has_element?(view, ~s(#link-org option[value="#{alices.uuid}"][selected]))

    assert has_element?(
             view,
             ~s(#link-org option[value="#{alices.uuid}"]),
             "Alice (you are Operator)"
           )

    assert view |> element("#link-org option:first-child") |> render() =~ bobs.uuid

    # Picking the other one keeps it picked.
    view |> form("#link-approve-form") |> render_change(%{"org_uuid" => alices.uuid})
    assert has_element?(view, ~s(#link-org option[value="#{alices.uuid}"][selected]))
  end

  test "an invitation is accepted here first, then the person picks its organisation",
       %{conn: conn} do
    owner = user_fixture()
    invited = confirm(user_fixture())
    own = Orgs.ensure_personal_org(invited)
    {:ok, team} = Orgs.create_team_org(owner, "Client X")
    {:ok, invite} = Orgs.invite(team, invited.email, "operator", owner)

    {:ok, view, _html} = live(sign_in(conn, invited), link_path(site_params(key_pair())))

    # Opening the page joins nothing: the invitation waits to be accepted.
    assert Orgs.role(team.uuid, invited.uuid) == nil
    assert has_element?(view, "#pending-invite-#{invite.uuid}", "Client X")
    refute has_element?(view, ~s(#link-org option[value="#{team.uuid}"]))

    view |> element("#accept-invite-#{invite.uuid}") |> render_click()
    assert Orgs.role(team.uuid, invited.uuid) == "operator"
    refute has_element?(view, "#pending-invite-#{invite.uuid}")

    # The team's organisation is offered now; the person's own stays the one picked.
    assert has_element?(view, ~s(#link-org option[value="#{team.uuid}"]))
    assert has_element?(view, ~s(#link-org option[value="#{own.uuid}"][selected]))
  end

  test "an invitation declined here goes, and nobody is told", %{conn: conn} do
    owner = user_fixture()
    invited = confirm(user_fixture())
    {:ok, team} = Orgs.create_team_org(owner, "Client X")
    {:ok, invite} = Orgs.invite(team, invited.email, "operator", owner)

    {:ok, view, _html} = live(sign_in(conn, invited), link_path(site_params(key_pair())))
    view |> element("#decline-invite-#{invite.uuid}") |> render_click()

    assert Orgs.invites(team.uuid) == []
    assert Orgs.role(team.uuid, invited.uuid) == nil
    refute has_element?(view, ~s(#link-org option[value="#{team.uuid}"]))

    refute Repo.exists?(
             from(e in PhoenixKit.Activity.Entry,
               where: e.target_uuid == ^owner.uuid
             )
           )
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
