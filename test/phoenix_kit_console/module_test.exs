defmodule PhoenixKitConsole.ModuleTest do
  use ExUnit.Case, async: true

  alias PhoenixKit.Dashboard.Tab

  test "the pages live in the admin area, behind the console permission" do
    assert %{key: "console"} = PhoenixKitConsole.permission_metadata()

    tabs = PhoenixKitConsole.admin_tabs()

    assert Enum.map(tabs, & &1.path) == [
             "console",
             "console",
             "console/team",
             "console/add",
             "console/link",
             "console/sites/:id",
             "console/sites/:id/settings"
           ]

    # In the menu: Console, with its subtabs Sites and Team.
    assert tabs |> Enum.filter(&(&1.visible != false)) |> Enum.map(& &1.id) ==
             [:admin_console, :admin_console_sites, :admin_console_team]

    for tab <- tabs do
      assert %Tab{level: :admin, permission: "console"} = tab
    end

    assert PhoenixKitConsole.user_dashboard_tabs() == []
  end
end
