defmodule PhoenixKitConsole.Web.AlertsLiveTest do
  @moduledoc "The Custom tab, the alert strip, the stale banner, the Alerts panel and the site list badge."
  use PhoenixKitConsole.LiveCase, async: false

  import Ecto.Query, only: [from: 2]
  import PhoenixKitConsole.ProtocolHelpers, only: [linked_site: 1, check_in: 5, token: 0]

  alias PhoenixKit.ConsoleAgent.Items
  alias PhoenixKitConsole.{Alerts, Orgs}
  alias PhoenixKitConsole.Schemas.{Membership, SiteLink}
  alias PhoenixKitConsole.Test.Repo

  @sign_in %{
    "key" => "app.shelly_sign_in",
    "kind" => "status",
    "title" => "Shelly sign-in",
    "sensitivity" => "ops",
    "source" => "app",
    "notify" => "error"
  }
  @boilers %{
    "key" => "app.boilers",
    "kind" => "key_values",
    "title" => "Boilers",
    "sensitivity" => "ops",
    "source" => "app"
  }

  defp sign_in(conn, user),
    do: put_test_scope(conn, fake_scope(user_uuid: user.uuid, email: user.email))

  defp status(state),
    do: %{
      "kind" => "status",
      "v" => 1,
      "data" => %{"state" => state, "text" => "Expired"},
      "attention" => state
    }

  defp check(s, items, manifest \\ [@sign_in, @boilers]) do
    next = token()

    {200, _} =
      check_in(s.link_id, s.keys, s.token, next,
        extra: %{
          "items" => items,
          "manifest" => manifest,
          "manifest_hash" => Items.manifest_hash(manifest)
        }
      )

    %{s | token: next}
  end

  defp firing_site(user) do
    s = linked_site(user)
    s = check(s, %{"app.shelly_sign_in" => status("error")})
    check(s, %{"app.shelly_sign_in" => status("error"), "app.boilers" => boilers()})
  end

  defp boilers,
    do: %{
      "kind" => "key_values",
      "v" => 1,
      "data" => %{"pairs" => [["Kitchen", "On"], ["Hall", nil]]},
      "attention" => "warning",
      "at" => System.system_time(:second)
    }

  test "the Custom tab exists only with an app item, labelled Custom, attention first", %{
    conn: conn
  } do
    user = user_fixture()
    s = linked_site(user)
    conn = sign_in(conn, user)

    assert {:error, {:live_redirect, _}} = live(conn, "/admin/console/sites/#{s.site_id}/m/app")

    s = firing_site(user)
    {:ok, view, html} = live(conn, "/admin/console/sites/#{s.site_id}/m/app")
    assert html =~ "Shelly sign-in"
    # A key_values pair with no value shows as a dash, not dropped.
    assert view |> element("#console-item-app-boilers", "Hall") |> has_element?()
    assert view |> element("#console-item-app-boilers", "—") |> has_element?()
    # The error card before the warning one, though the manifest sorts it later.
    assert html |> :binary.match("console-item-app-shelly_sign_in") <
             html |> :binary.match("console-item-app-boilers")

    labels =
      %{user: %{uuid: user.uuid}}
      |> PhoenixKitConsole.console_children()
      |> Enum.map(& &1.label)

    assert "Custom" in labels
  end

  test "the alert strip shows on the overview and the Custom tab; the stale banner dims cards",
       %{conn: conn} do
    user = user_fixture()
    s = firing_site(user)
    conn = sign_in(conn, user)

    {:ok, view, _html} = live(conn, "/admin/console/sites/#{s.site_id}")
    assert view |> element("#alert-strip", "Shelly sign-in") |> has_element?()
    refute has_element?(view, "#stale-banner")

    old = DateTime.utc_now() |> DateTime.add(-3_600) |> DateTime.truncate(:second)

    Repo.update_all(from(l in SiteLink, where: l.uuid == ^s.link_id),
      set: [last_check_in_at: old]
    )

    {:ok, view, _html} = live(conn, "/admin/console/sites/#{s.site_id}/m/app")
    assert has_element?(view, "#alert-strip")
    assert has_element?(view, "#stale-banner")
    assert has_element?(view, "#console-item-app-boilers [data-role=collected]")
  end

  test "mute, the test alert and its limit, for an owner; the owners' switch", %{conn: conn} do
    user = user_fixture()
    s = firing_site(user)
    {:ok, view, _html} = live(sign_in(conn, user), "/admin/console/sites/#{s.site_id}/m/app")

    view |> element("#alerts-mute") |> render_click()
    assert Alerts.muted?(s.site_id, user.uuid)
    view |> element("#alerts-mute") |> render_click()
    refute Alerts.muted?(s.site_id, user.uuid)

    assert view |> element("#alerts-test") |> render_click() =~ "Test alert sent"
    assert view |> element("#alerts-test") |> render_click() =~ "less than 10 minutes ago"

    view |> element("#alerts-switch") |> render_click()
    refute Repo.get!(PhoenixKitConsole.Schemas.Site, s.site_id).alerts_enabled
    refute has_element?(view, "#alert-strip")
    assert has_element?(view, "#alerts-off-note")
  end

  test "an operator gets mute and test, not the switch; a viewer neither", %{conn: conn} do
    owner = user_fixture()
    s = firing_site(owner)
    team = Repo.update!(Ecto.Changeset.change(s.org, type: "team"))
    operator = user_fixture()
    viewer = user_fixture()
    {:ok, _} = Orgs.add_member(team, operator.email, "operator", owner)
    {:ok, _} = Orgs.add_member(team, viewer.email, "viewer", owner)

    {:ok, view, _} = live(sign_in(conn, operator), "/admin/console/sites/#{s.site_id}/m/app")
    assert has_element?(view, "#alerts-mute")
    assert has_element?(view, "#alerts-test")
    refute has_element?(view, "#alerts-switch")
    # Forged: the event is refused by the context.
    assert render_click(view, "toggle_alerts", %{}) =~ "Only an owner can switch alerts."
    assert Repo.get!(PhoenixKitConsole.Schemas.Site, s.site_id).alerts_enabled

    {:ok, view, _} = live(sign_in(conn, viewer), "/admin/console/sites/#{s.site_id}/m/app")
    refute has_element?(view, "#alerts-mute")
    refute has_element?(view, "#alerts-test")
    assert render_click(view, "send_test_alert", %{}) =~ "Only owners and operators"
    assert render_click(view, "toggle_mute", %{}) =~ "Only owners and operators"
    refute Alerts.muted?(s.site_id, viewer.uuid)
    assert Repo.aggregate(Membership, :count) == 3
  end

  test "the site list shows a badge for confirmed alerts, not for a muted site", %{conn: conn} do
    user = user_fixture()
    s = linked_site(user)
    conn = sign_in(conn, user)

    s = check(s, %{"app.shelly_sign_in" => status("error")})
    {:ok, view, _} = live(conn, "/admin/console")
    refute has_element?(view, "#site-alerts-#{s.site_id}")

    _s = check(s, %{"app.shelly_sign_in" => status("error")})
    {:ok, view, _} = live(conn, "/admin/console")
    assert view |> element("#site-alerts-#{s.site_id}", "1 alert") |> has_element?()

    :ok = Alerts.set_muted(Repo.get!(PhoenixKitConsole.Schemas.Site, s.site_id), user, true)
    {:ok, view, _} = live(conn, "/admin/console")
    refute has_element?(view, "#site-alerts-#{s.site_id}")
  end
end
