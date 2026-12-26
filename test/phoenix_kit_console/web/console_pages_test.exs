defmodule PhoenixKitConsole.Web.ConsolePagesTest do
  use PhoenixKitConsole.LiveCase, async: false

  import Ecto.Query, only: [from: 2]
  import PhoenixKitConsole.ProtocolHelpers, only: [linked_site: 1, check_in: 5, token: 0]

  alias PhoenixKitConsole.Orgs
  alias PhoenixKitConsole.Schemas.{Membership, Org, Site, SiteLink}
  alias PhoenixKitConsole.Test.Repo
  alias PhoenixKitConsole.Web.{SiteLive, TeamLive}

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
      assert %{page_title: "Console", page_section: nil} = assigns(view)
    end

    test "a card per linked site and a card to add one; a card opens the site", %{conn: conn} do
      user = user_fixture()
      s = linked_site(user)

      conn = sign_in(conn, user)
      {:ok, view, html} = live(conn, "/admin/console")
      assert html =~ "Shop"
      assert html =~ ~s(data-state="online")
      assert html =~ "console-add-site"
      # No figures across the top of the page.
      refute html =~ "console-counts"

      {:ok, _site_view, html} =
        view |> element("#site-#{s.site_id} h3 a") |> render_click() |> follow_redirect(conn)

      assert html =~ "site-summary"
    end

    test "the check-in time counts up on its own, once a second", %{conn: conn} do
      user = user_fixture()
      linked_site(user)

      {:ok, view, html} = live(sign_in(conn, user), "/admin/console")
      assert html =~ "Checked in"

      %{now: first} = assigns(view)
      Process.sleep(1_100)
      %{now: next} = assigns(view)
      assert DateTime.compare(next, first) == :gt
    end

    test "someone in two organisations sees the sites under each one's name", %{conn: conn} do
      user = user_fixture()
      linked_site(user)
      {:ok, _} = Orgs.create_org(user, %{name: "Client", type: "team"})

      {:ok, _view, html} = live(sign_in(conn, user), "/admin/console")
      assert html =~ user.email
      refute html =~ "console-org-form"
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
    test "Overview and Settings, with the trail Console / site / Settings", %{conn: conn} do
      user = user_fixture()
      s = linked_site(user)

      {:ok, view, html} = live(sign_in(conn, user), "/admin/console/sites/#{s.site_id}")
      assert html =~ "site-summary"
      refute html =~ "site-tabs"
      refute html =~ "site-facts"
      assert %{page_title: "Shop", page_section: "Console", page_crumbs: []} = assigns(view)

      PhoenixKitConsole.History.record(s.site_id, [{"x", 1}, {"y", 2}], DateTime.utc_now())

      {:ok, view, html} = live(sign_in(conn, user), "/admin/console/sites/#{s.site_id}/settings")
      assert html =~ "site-settings"
      # How many history points the site has stored.
      assert view |> element("#site-history-rows") |> render() =~ ">2<"
      assert html =~ "Revoke link"
      # The console's own key, which the site shows as "Console key" to compare.
      assert view |> element("#console-key-fingerprint") |> render() =~
               PhoenixKitConsole.Identity.fingerprint()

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
      {:ok, _} = Orgs.add_member(org, member.email, "viewer", owner)

      {:ok, _view, html} =
        live(sign_in(conn, member), "/admin/console/sites/#{s.site_id}/settings")

      refute html =~ "site-revoke"
    end
  end

  describe "Team" do
    test "removing a viewer returns their open team page to the console", %{conn: conn} do
      s = linked_site(user_fixture())
      viewer = user_fixture()
      {:ok, member} = Orgs.add_member(s.org, viewer.email, "viewer", s.user)
      {:ok, view, _} = live(sign_in(conn, viewer), "/admin/console/sites/#{s.site_id}/team")
      :ok = Orgs.remove_member(s.org, member.uuid, s.user)
      assert_redirect(view, "/admin/console")
    end

    test "a late event after access is lost does nothing, and malformed input is ignored" do
      lost = %Phoenix.LiveView.Socket{assigns: %{__changed__: %{}, org: nil, site: nil}}

      for {event, params} <- [
            {"add_member", %{"email" => "a@b.c"}},
            {"remove_member", %{"membership" => Ecto.UUID.generate()}},
            {"member_search", %{"q" => "a"}}
          ] do
        assert {:noreply, ^lost} =
                 TeamLive.handle_event(event, params, lost)
      end

      for event <- ["revoke", "accept"] do
        assert {:noreply, ^lost} = SiteLive.handle_event(event, %{}, lost)
      end

      # A crafted client sends a map where text belongs: no crash, nothing staged.
      open = %Phoenix.LiveView.Socket{
        assigns: %{__changed__: %{}, org: %Org{}, can_search: true}
      }

      assert {:noreply, ^open} =
               TeamLive.handle_event("member_search", %{"q" => %{}}, open)

      assert {:noreply, ^open} =
               TeamLive.handle_event(
                 "member_pick",
                 %{"uuid" => %{}, "label" => "x"},
                 open
               )
    end

    test "an owner adds a member; a member sees but can't manage", %{conn: conn} do
      owner = user_fixture()
      member = user_fixture()
      s = linked_site(owner)
      org = Orgs.ensure_personal_org(owner)

      {:ok, view, html} = live(sign_in(conn, owner), "/admin/console/sites/#{s.site_id}/team")
      assert html =~ "team-scope"
      assert %{page_title: "Team", page_crumbs: [%{label: "Shop"}]} = assigns(view)

      html =
        view
        |> form("#console-add-member-form", %{"email" => member.email, "role" => "viewer"})
        |> render_submit()

      # An invitation: the email alone, until they accept it.
      assert html =~ "Invited"
      assert html =~ String.downcase(member.email)
      assert Orgs.role(org.uuid, member.uuid) == nil

      # Only a confirmed email joins.
      {:ok, _view, _} = live(sign_in(build_conn(), member), "/admin/console")
      assert Orgs.role(org.uuid, member.uuid) == nil

      member =
        member
        |> Ecto.Changeset.change(confirmed_at: DateTime.utc_now() |> DateTime.truncate(:second))
        |> PhoenixKit.RepoHelper.repo().update!()

      # Opening the console lists the invitation; it joins only when accepted.
      {:ok, view, html} = live(sign_in(build_conn(), member), "/admin/console")
      assert html =~ "pending-invites"
      assert Orgs.role(org.uuid, member.uuid) == nil
      [%{uuid: invite_uuid}] = Orgs.invites(org.uuid)
      render_click(view, "accept_invite", %{"invite" => invite_uuid})
      assert Orgs.role(org.uuid, member.uuid) == "viewer"
      refute render(view) =~ "pending-invite-#{invite_uuid}"

      {:ok, _view, html} =
        live(sign_in(build_conn(), member), "/admin/console/sites/#{s.site_id}/team")

      assert html =~ owner.email
      refute html =~ "console-add-member-form"
    end

    test "people are searched only by an admin of this console", %{conn: conn} do
      owner = user_fixture()
      s = linked_site(owner)

      {:ok, view, html} = live(sign_in(conn, owner), "/admin/console/sites/#{s.site_id}/team")
      # A customer of the console types an exact email; no account search.
      assert html =~ ~s(name="email")
      refute html =~ "add-member-person"
      render_hook(view, "member_search", %{"q" => "a", "id" => "x"})
      assert_push_event(view, "member_results", %{results: []})
    end

    test "an owner can't add someone by a picked uuid without search rights", %{conn: conn} do
      owner = user_fixture()
      other = user_fixture()
      s = linked_site(owner)
      org = Orgs.ensure_personal_org(owner)

      {:ok, view, _} = live(sign_in(conn, owner), "/admin/console/sites/#{s.site_id}/team")
      render_submit(view, "add_member", %{"user" => other.uuid, "role" => "viewer"})
      assert Orgs.role(org.uuid, other.uuid) == nil
      assert Orgs.invites(org.uuid) == []
    end

    test "the levels are explained, and removing asks first", %{conn: conn} do
      owner = user_fixture()
      member = user_fixture()
      s = linked_site(owner)
      org = Orgs.ensure_personal_org(owner)
      {:ok, _} = Orgs.add_member(org, member.email, "operator", owner)

      {:ok, _view, html} = live(sign_in(conn, owner), "/admin/console/sites/#{s.site_id}/team")
      assert html =~ "can approve new sites"
      refute html =~ "commands"
      assert html =~ "Sees everything, changes nothing."
      assert html =~ "Remove from the team?"

      {:ok, _view, html} =
        live(sign_in(build_conn(), member), "/admin/console/sites/#{s.site_id}/team")

      assert html =~ "team-levels"
    end

    test "an invitation can change level or be cancelled before they join", %{conn: conn} do
      owner = user_fixture()
      s = linked_site(owner)
      org = Orgs.ensure_personal_org(owner)
      {:ok, invite} = Orgs.invite(org, "Someone@Example.com ", "viewer", owner)
      assert invite.email == "someone@example.com"

      {:ok, view, html} = live(sign_in(conn, owner), "/admin/console/sites/#{s.site_id}/team")
      assert html =~ "invite-#{invite.uuid}"

      render_change(view, "change_invite_role", %{"invite" => invite.uuid, "role" => "operator"})
      assert [%{role: "operator"}] = Orgs.invites(org.uuid)

      html = render_click(view, "cancel_invite", %{"invite" => invite.uuid})
      refute html =~ "invite-#{invite.uuid}"
      assert Orgs.invites(org.uuid) == []
    end

    test "the last owner can't be demoted", %{conn: conn} do
      owner = user_fixture()
      s = linked_site(owner)
      org = Orgs.ensure_personal_org(owner)
      [%{membership: m}] = Orgs.members(org.uuid)

      {:ok, view, _} = live(sign_in(conn, owner), "/admin/console/sites/#{s.site_id}/team")

      refute has_element?(view, "#member-role-#{m.uuid}")
      html = render_change(view, "change_role", %{"membership" => m.uuid, "role" => "viewer"})
      assert html =~ "at least one owner"
      assert Orgs.role(org.uuid, owner.uuid) == "owner"
    end

    test "a check-in or a live value doesn't re-read the team; a team change does", %{conn: conn} do
      owner = user_fixture()
      member = user_fixture()
      s = linked_site(owner)
      org = Orgs.ensure_personal_org(owner)

      {:ok, view, html} = live(sign_in(conn, owner), "/admin/console/sites/#{s.site_id}/team")
      refute html =~ member.email

      # Written behind the page's back, so only a re-read shows it.
      Repo.insert!(%Membership{org_uuid: org.uuid, user_uuid: member.uuid, role: "viewer"})
      payload = %{org_uuid: org.uuid, site_uuid: s.site_id}

      # A site that streams sends `:site_live` once a second to every open page.
      for event <- [:site_live, :site_checked_in] do
        send(view.pid, {:phoenix_kit_console, event, payload})
        refute render(view) =~ member.email
      end

      send(view.pid, {:phoenix_kit_console, :members_changed, %{org_uuid: org.uuid}})
      assert render(view) =~ member.email
    end

    test "a site of another organisation's team doesn't open", %{conn: conn} do
      s = linked_site(user_fixture())

      assert {:error, {:live_redirect, %{to: "/admin/console"}}} =
               live(sign_in(conn, user_fixture()), "/admin/console/sites/#{s.site_id}/team")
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
        "sensitivity" => "ops",
        "source" => "core"
      },
      %{
        "key" => "core.versions",
        "kind" => "key_values",
        "title" => "Versions",
        "sensitivity" => "ops",
        "source" => "core"
      },
      %{
        "key" => "wa.top",
        "kind" => "table",
        "title" => "Top pages",
        "sensitivity" => "business",
        "source" => "web_analytics"
      },
      %{
        "key" => "wa.visits",
        "kind" => "series",
        "title" => "Visits",
        "sensitivity" => "business",
        "source" => "web_analytics"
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

    # The Overview holds PhoenixKit's own items; Web Analytics has its own page.
    {:ok, _view, html} = live(sign_in(conn, user), "/admin/console/sites/#{s.site_id}")
    assert html =~ ~s(data-mode="checking_in")
    assert html =~ "last check-in"
    assert html =~ "checks in with the console about every"
    assert html =~ "tile-core-failed_jobs"
    assert html =~ "1 234"
    assert html =~ "core-versions"
    assert html =~ "&lt;b&gt;3.12&lt;/b&gt;"
    refute html =~ "<b>3.12</b>"
    refute html =~ "Top pages"

    {:ok, _view, html} =
      live(sign_in(conn, user), "/admin/console/sites/#{s.site_id}/m/web_analytics")

    assert html =~ "Top pages"
    assert html =~ ~s(data-kind="series")
    refute html =~ "tile-core-failed_jobs"

    {:ok, _view, html} = live(sign_in(conn, user), "/admin/console")
    assert html =~ "Needs attention"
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

    manifest = for {key, %{"kind" => kind}} <- items, do: %{"key" => key, "kind" => kind}

    {200, _} =
      check_in(s.link_id, s.keys, s.token, token(),
        extra: %{"items" => items, "manifest" => manifest, "manifest_hash" => "big"}
      )

    # An owner sees business items.
    {:ok, _view, html} = live(sign_in(conn, user), "/admin/console/sites/#{s.site_id}")
    assert html =~ "console-item-x-big"
    assert html =~ "…"
  end

  describe "history and the payload note (2026-12-22)" do
    test "a number with history shows a sparkline that opens its chart", %{conn: conn} do
      user = user_fixture()
      s = linked_site(user)
      now = DateTime.utc_now() |> DateTime.truncate(:second)

      for {v, ago} <- [{3, 7200}, {5, 3600}],
          do:
            PhoenixKitConsole.History.record(
              s.site_id,
              [{"core.users", v}],
              DateTime.add(now, -ago)
            )

      {200, _} =
        check_in(s.link_id, s.keys, s.token, token(),
          extra: %{
            "items" => %{"core.users" => %{"kind" => "stat", "data" => %{"value" => 5}}},
            "manifest" => [%{"key" => "core.users", "kind" => "stat"}],
            "manifest_hash" => "u"
          }
        )

      {:ok, view, html} = live(sign_in(conn, user), "/admin/console/sites/#{s.site_id}")
      assert html =~ "spark-core-users"
      refute html =~ ~s(id="history-chart")

      html = view |> element("#spark-core-users") |> render_click()
      assert html =~ ~s(id="history-chart")
      assert html =~ "history-core.users"

      html = render_click(view, "history", %{"key" => "core.users", "period" => "1y"})
      assert html =~ ~s(id="history-chart")

      # Only keys among the page's items: nothing opens for any other name.
      render_click(view, "history", %{"key" => "core.users"})
      html = render_click(view, "history", %{"key" => "x.secret", "period" => "24h"})
      refute html =~ ~s(id="history-chart")
    end

    test "an open chart follows the number as the site checks in", %{conn: conn} do
      user = user_fixture()
      s = linked_site(user)
      now = DateTime.utc_now() |> DateTime.truncate(:second)
      PhoenixKitConsole.History.record(s.site_id, [{"core.users", 3}], DateTime.add(now, -7200))

      shares = fn value ->
        %{
          "items" => %{"core.users" => %{"kind" => "stat", "data" => %{"value" => value}}},
          "manifest" => [%{"key" => "core.users", "kind" => "stat"}],
          "manifest_hash" => "u"
        }
      end

      n2 = token()
      {200, _} = check_in(s.link_id, s.keys, s.token, n2, extra: shares.(5))

      {:ok, view, _html} = live(sign_in(conn, user), "/admin/console/sites/#{s.site_id}")
      render_click(view, "history", %{"key" => "core.users", "period" => "24h"})
      opened = view |> element("#history-chart") |> render()

      {200, _} = check_in(s.link_id, s.keys, n2, token(), extra: shares.(4_321))

      # The page reloads on the check-in's event; the chart is read again with it.
      changed? =
        Enum.any?(1..40, fn _ ->
          Process.sleep(50)
          view |> element("#history-chart") |> render() != opened
        end)

      assert changed?
    end

    test "a console still waiting for the site's item list says that, not that it is wrong",
         %{conn: conn} do
      user = user_fixture()
      s = linked_site(user)

      {200, %{"refused" => %{"manifest" => "needed"}}} =
        check_in(s.link_id, s.keys, s.token, token(), extra: %{"manifest_hash" => "unknown"})

      {:ok, _view, html} = live(sign_in(conn, user), "/admin/console/sites/#{s.site_id}")
      assert html =~ ~s(id="payload-note")
      assert html =~ "waiting for the site"
      refute html =~ "not well formed"
    end

    test "an open chart closes when the site is revoked", %{conn: conn} do
      user = user_fixture()
      s = linked_site(user)

      {200, _} =
        check_in(s.link_id, s.keys, s.token, token(),
          extra: %{
            "items" => %{"core.users" => %{"kind" => "stat", "data" => %{"value" => 5}}},
            "manifest" => [%{"key" => "core.users", "kind" => "stat"}],
            "manifest_hash" => "u"
          }
        )

      {:ok, view, _html} = live(sign_in(conn, user), "/admin/console/sites/#{s.site_id}")

      assert render_click(view, "history", %{"key" => "core.users", "period" => "24h"}) =~
               ~s(id="history-chart")

      html = render_click(view, "revoke", %{})
      refute html =~ ~s(id="history-chart")
    end

    test "the history event on a tab with no items does nothing", %{conn: conn} do
      user = user_fixture()
      s = linked_site(user)
      {:ok, view, _html} = live(sign_in(conn, user), "/admin/console/sites/#{s.site_id}/settings")
      assert render_hook(view, "history", %{"key" => "core.users"}) =~ "site-"
      assert render_hook(view, "history", %{"key" => "core.users", "period" => "nope"})
    end

    test "values the console deferred are said on the site page", %{conn: conn} do
      user = user_fixture()
      s = linked_site(user)

      {200, %{"deferred" => ["x.extra"]}} =
        check_in(s.link_id, s.keys, s.token, token(),
          extra: %{
            "items" => %{"x.extra" => %{"kind" => "stat", "data" => %{"value" => 1}}},
            "manifest" => [],
            "manifest_hash" => "empty"
          }
        )

      {:ok, _view, html} = live(sign_in(conn, user), "/admin/console/sites/#{s.site_id}")
      assert html =~ ~s(id="payload-note")
      assert html =~ "1 item was left for later"
      # A core that ignores `deferred` sends it with its next turn, not at once.
      assert html =~ "up to an hour or a day"
    end

    test "a forked site's banner says to stop the other copy first, and what revoking removes",
         %{conn: conn} do
      user = user_fixture()
      s = linked_site(user)

      for schema <- [SiteLink, Site] do
        id = if schema == Site, do: s.site_id, else: s.link_id

        Repo.update_all(
          from(x in schema, where: x.uuid == ^id),
          set: [status: "forked"]
        )
      end

      {:ok, view, _html} = live(sign_in(conn, user), "/admin/console/sites/#{s.site_id}")
      banner = view |> element("#site-forked") |> render()
      assert banner =~ "find the other installation and stop it"
      assert banner =~ "snapshots, history and notices"
    end

    test "a payload the console couldn't store says when the site sends it again",
         %{conn: conn} do
      user = user_fixture()
      s = linked_site(user)

      Repo.update_all(
        from(l in SiteLink, where: l.uuid == ^s.link_id),
        set: [payload_note: "failed:2", payload_note_at: DateTime.utc_now(:second)]
      )

      {:ok, _view, html} = live(sign_in(conn, user), "/admin/console/sites/#{s.site_id}")
      assert html =~ "couldn&#39;t store" or html =~ "couldn't store"
      assert html =~ "up to an hour or a day"
    end
  end
end
