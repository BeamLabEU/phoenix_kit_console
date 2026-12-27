defmodule PhoenixKitConsole.Web.SettingsLiveTest do
  @moduledoc "Admin → Settings → Console: the opt-in switches for grouping, compacting and deleting."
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
      for key <- [
            "console_snapshot_prune_enabled",
            "console_history_grouping_enabled",
            "console_history_compaction_enabled",
            "console_history_delete_enabled"
          ],
          do: Settings.update_boolean_setting_with_module(key, false, "console")
    end)

    :ok
  end

  test "every switch is off by default, and the page says so", %{conn: conn} do
    for name <- Retention.switches(), do: refute(Retention.enabled?(name))
    assert Retention.snapshot_retention_days() == nil
    assert Retention.history_days(:raw) == nil
    assert Retention.history_days(:hourly) == nil
    assert Retention.history_days(:daily) == nil
    # Full precision: a point at the check-in's second.
    assert Retention.bucket_seconds() == 1

    {:ok, view, html} =
      live(
        sign_in(conn, user_fixture(), ["console", "settings"]),
        "/admin/settings/console/hosting"
      )

    assert html =~ "By default every change is kept at full precision"
    assert html =~ "Off by default: nothing is deleted unless ticked."

    for name <- ~w(snapshots grouping compaction history_delete) do
      assert has_element?(view, "#retention-#{name}")
      refute has_element?(view, "#retention-#{name}[checked]")
    end
  end

  test "an admin switches one on, with its age", %{conn: conn} do
    {:ok, view, _} =
      live(
        sign_in(conn, user_fixture(), ["console", "settings"]),
        "/admin/settings/console/hosting"
      )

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
    # Only the one ticked.
    refute Retention.enabled?(:grouping)
    refute Retention.enabled?(:compaction)
    refute Retention.enabled?(:history_delete)
    assert has_element?(view, "#retention-snapshots[checked]")

    view
    |> form("#console-retention-form", %{"snapshots" => "true", "grouping" => "true"})
    |> render_submit()

    assert Retention.bucket_seconds() == 300
    refute Retention.enabled?(:compaction)

    # A bad age saves nothing.
    view
    |> form("#console-retention-form", %{"history_delete" => "true", "daily_days" => "0"})
    |> render_submit()

    refute Retention.enabled?(:history_delete)
  end

  test "a console customer without the Settings permission is sent back", %{conn: conn} do
    assert {:error, {:live_redirect, %{to: "/admin/console"}}} =
             live(sign_in(conn, user_fixture(), ["console"]), "/admin/settings/console/hosting")

    refute SettingsLive.allowed?(fake_scope(permissions: ["console"]))
  end
end
