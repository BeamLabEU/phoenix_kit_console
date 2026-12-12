defmodule PhoenixKitConsole.Web.CoreOverviewTest do
  use ExUnit.Case, async: true

  import Phoenix.LiveViewTest

  alias PhoenixKitConsole.Web.CoreOverview

  defp item(key, kind, data),
    do: %{
      key: key,
      kind: kind,
      title: key,
      description: nil,
      unit: nil,
      source: "core",
      sensitivity: "ops",
      attention: nil,
      error: nil,
      collected_at: ~U[2026-12-12 10:00:00Z],
      data: data
    }

  defp site, do: %{name: "PhoenixKit", url: "https://shop.example"}

  test "a logo is only loaded from the site itself, over https" do
    assert CoreOverview.safe_logo("https://shop.example/f/logo.png", "https://shop.example") ==
             "https://shop.example/f/logo.png"

    refute CoreOverview.safe_logo("http://shop.example/logo.png", "https://shop.example")
    refute CoreOverview.safe_logo("https://evil.example/logo.png", "https://shop.example")
    refute CoreOverview.safe_logo("javascript:alert(1)", "https://shop.example")
    refute CoreOverview.safe_logo("", "https://shop.example")
    refute CoreOverview.safe_logo(nil, "https://shop.example")

    refute CoreOverview.safe_logo(
             "https://evil.example\\@shop.example/l.png",
             "https://shop.example"
           )

    refute CoreOverview.safe_logo("https://u@shop.example/l.png", "https://shop.example")
    refute CoreOverview.safe_logo("https://shop.example:8443/l.png", "https://shop.example")

    assert CoreOverview.safe_logo("https://SHOP.example/l.png", "https://shop.example") ==
             "https://SHOP.example/l.png"
  end

  test "the site's details head the overview, as text" do
    details =
      item("core.site", "key_values", %{
        "pairs" => [
          ["name", "<b>Shop</b>"],
          ["url", "javascript:alert(1)"],
          ["logo_url", "https://evil.example/x.png"],
          ["time_zone", "UTC+2"],
          ["registration", "closed"]
        ]
      })

    html =
      render_component(&CoreOverview.core_overview/1,
        items: [details],
        now: DateTime.utc_now(),
        site: site()
      )

    assert html =~ "core-site-details"
    assert html =~ "&lt;b&gt;Shop&lt;/b&gt;"
    assert html =~ "UTC+2"
    assert html =~ "Sign-up closed"
    refute html =~ "evil.example"
    refute html =~ "javascript:"
    assert html =~ ~s(title="Updated 2026-12-12 10:00:00 UTC")
    assert html =~ ~r/>\s*B\s*</
  end

  test "odd values in the details don't break the page" do
    for data <- [%{}, %{"pairs" => "x"}, %{"pairs" => [["name", 5], [1, 2], "x"]}, nil] do
      html =
        render_component(&CoreOverview.core_overview/1,
          items: [item("core.site", "key_values", data)],
          now: DateTime.utc_now(),
          site: site()
        )

      assert html =~ "core-site-details"
    end
  end
end
