defmodule PhoenixKitConsole.Web.SettingsLiveTest do
  @moduledoc "Admin → Settings → Console: the opt-in switches for deleting what sites shared."
  use PhoenixKitConsole.LiveCase, async: false

  alias PhoenixKit.Settings
  alias PhoenixKitConsole.Retention
  alias PhoenixKitConsole.Web.SettingsLive

  defp sign_in(conn, user, permissions),
    do:
      put_test_scope(
        conn,
        fake_scope(user_uuid: user.uuid, email: user.email, permissions: permissions)
      )

  setup do
    on_exit(fn ->
      for key <- ["console_snapshot_prune_enabled", "console_history_thinning_enabled"],
          do: Settings.update_boolean_setting_with_module(key, false, "console")
    end)

    :ok
  end

  test "both are off by default, and the page says so", %{conn: conn} do
    refute Retention.snapshots_enabled?()
    refute Retention.history_enabled?()
    assert Retention.snapshot_retention_days() == nil
    assert Retention.history_days(:daily) == nil

    {:ok, view, html} =
      live(sign_in(conn, user_fixture(), ["console", "settings"]), "/admin/settings/console")

    assert html =~ "Off by default: nothing is deleted unless ticked."
    refute has_element?(view, "#retention-snapshots[checked]")
    refute has_element?(view, "#retention-history[checked]")
  end

  test "an admin switches one on, with its age", %{conn: conn} do
    {:ok, view, _} =
      live(sign_in(conn, user_fixture(), ["console", "settings"]), "/admin/settings/console")

    view
    |> form("#console-retention-form", %{
      "snapshots" => "true",
      "snapshot_days" => "45",
      "raw_days" => "7",
      "hourly_days" => "90",
      "daily_days" => "730"
    })
    |> render_submit()

    assert Retention.snapshot_retention_days() == 45
    refute Retention.history_enabled?()
    assert has_element?(view, "#retention-snapshots[checked]")

    # A bad age saves nothing.
    view
    |> form("#console-retention-form", %{"history" => "true", "daily_days" => "0"})
    |> render_submit()

    refute Retention.history_enabled?()
  end

  test "a console customer without the Settings permission is sent back", %{conn: conn} do
    assert {:error, {:live_redirect, %{to: "/admin/console"}}} =
             live(sign_in(conn, user_fixture(), ["console"]), "/admin/settings/console")

    refute SettingsLive.allowed?(fake_scope(permissions: ["console"]))
  end
end
