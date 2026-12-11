defmodule PhoenixKitConsole.ModuleTest do
  use PhoenixKitConsole.DataCase, async: false

  import PhoenixKitConsole.ProtocolHelpers, only: [linked_site: 1, user_fixture: 0]

  alias PhoenixKit.Dashboard.Tab

  test "the pages live in the admin area, behind the console permission" do
    assert %{key: "console"} = PhoenixKitConsole.permission_metadata()

    tabs = PhoenixKitConsole.admin_tabs()

    assert Enum.map(tabs, & &1.path) == [
             "console",
             "console/add",
             "console/link",
             "console/sites/:id",
             "console/sites/:id/team",
             "console/sites/:id/settings"
           ]

    # In the menu: Console alone; its sites come from `console_children/1`.
    assert tabs |> Enum.filter(&(&1.visible != false)) |> Enum.map(& &1.id) == [:admin_console]
    assert [%{dynamic_children: fun}] = Enum.filter(tabs, &(&1.id == :admin_console))
    assert is_function(fun, 1)

    for tab <- tabs do
      assert %Tab{level: :admin, permission: "console"} = tab
    end

    assert PhoenixKitConsole.user_dashboard_tabs() == []
  end

  test "the sidebar lists the person's sites, each with Overview, Team and Settings" do
    user = user_fixture()
    s = linked_site(user)
    other = linked_site(user_fixture())

    tabs = PhoenixKitConsole.console_children(%{user: user})
    base = "console/sites/#{s.site_id}"

    assert [site | children] = tabs
    assert %Tab{parent: :admin_console, path: ^base, label: "Shop", permission: "console"} = site

    assert Enum.map(children, &{&1.label, &1.path, &1.parent}) == [
             {"Overview", base, site.id},
             {"Team", base <> "/team", site.id},
             {"Settings", base <> "/settings", site.id}
           ]

    refute Enum.any?(tabs, &String.contains?(&1.path, other.site_id))
    assert PhoenixKitConsole.console_children(nil) == []
  end

  test "a site still named PhoenixKit shows its address instead" do
    assert PhoenixKitConsole.Sites.display_name(%{name: "PhoenixKit", url: "https://a.example"}) ==
             "a.example"

    assert PhoenixKitConsole.Sites.display_name(%{name: "", url: "http://localhost:4001"}) ==
             "localhost:4001"

    assert PhoenixKitConsole.Sites.display_name(%{name: "Shop", url: "https://a.example"}) ==
             "Shop"
  end
end
