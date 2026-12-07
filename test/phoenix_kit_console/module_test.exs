defmodule PhoenixKitConsole.ModuleTest do
  use ExUnit.Case, async: true

  alias PhoenixKit.Dashboard.Tab

  test "the pages live in the admin area, behind the console permission" do
    assert %{key: "console"} = PhoenixKitConsole.permission_metadata()

    tabs = PhoenixKitConsole.admin_tabs()
    assert Enum.map(tabs, & &1.path) == ["console", "console/link"]

    for tab <- tabs do
      assert %Tab{level: :admin, permission: "console"} = tab
    end

    assert PhoenixKitConsole.user_dashboard_tabs() == []
  end
end
