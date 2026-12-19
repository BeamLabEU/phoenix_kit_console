defmodule PhoenixKitConsole.Web.ReportPageTest do
  use PhoenixKitConsole.LiveCase, async: false

  import PhoenixKitConsole.ProtocolHelpers, only: [linked_site: 1, check_in: 5, token: 0]

  alias PhoenixKit.PubSub.Manager
  alias PhoenixKitConsole.{Items, Live, Snapshots}
  alias PhoenixKitConsole.Schemas.SiteLink
  alias PhoenixKitConsole.Test.Repo
  alias PhoenixKitConsole.Web.GenericReport

  defp sign_in(conn, user),
    do: put_test_scope(conn, fake_scope(user_uuid: user.uuid, email: user.email))

  setup do
    Application.put_env(:phoenix_kit_console, :renderers, %{
      "test.report" => PhoenixKitConsole.Test.Renderer
    })

    on_exit(fn -> Application.delete_env(:phoenix_kit_console, :renderers) end)
  end

  defp site_with_report(renderer \\ "test.report") do
    s = linked_site(user_fixture())

    manifest = [
      %{
        "key" => "core.users",
        "kind" => "stat",
        "title" => "Users",
        "sensitivity" => "ops",
        "source" => "core"
      },
      %{
        "key" => "web_analytics.reports",
        "kind" => "report",
        "title" => "Reports",
        "sensitivity" => "business",
        "source" => "web_analytics",
        "renderer" => renderer
      }
    ]

    next = token()

    {200, _} =
      check_in(s.link_id, s.keys, s.token, next,
        extra: %{"items" => %{}, "manifest" => manifest, "manifest_hash" => "h1"}
      )

    Manager.subscribe(Live.link_topic(s.link_id))
    %{s | token: next}
  end

  defp page(conn, s),
    do: live(sign_in(conn, s.user), "/admin/console/sites/#{s.site_id}/m/web_analytics")

  test "the report is asked of the site and drawn from its answer; the default one is kept",
       %{conn: conn} do
    s = site_with_report()
    {:ok, view, html} = page(conn, s)
    assert html =~ "report-waiting"

    assert_receive {:query, id, pid, "web_analytics.reports", %{}}, 1_000

    send(
      pid,
      {:phoenix_kit_console_answer, id, {:ok, %{"v" => 1, "views" => 42, "period" => "7d"}}}
    )

    assert render(view) =~ "views=42 period=7d loading=false"

    # Kept: the next visit shows it at once, then asks again.
    assert {%{"views" => 42}, _at} = Snapshots.report(s.site_id, "web_analytics.reports")
    {:ok, _view, html} = page(conn, s)
    assert html =~ "views=42"
    assert html =~ "Report from"
  end

  test "changing the form asks again with its params, which aren't kept", %{conn: conn} do
    s = site_with_report()
    {:ok, view, _html} = page(conn, s)
    assert_receive {:query, id, pid, _key, %{}}, 1_000

    send(
      pid,
      {:phoenix_kit_console_answer, id, {:ok, %{"v" => 1, "views" => 1, "period" => "7d"}}}
    )

    view
    |> element("#test-report-form")
    |> render_change(%{"period" => "30d", "_target" => ["period"]})

    assert_receive {:query, id2, ^pid, _key, %{"period" => "30d"}}, 1_000
    assert render(view) =~ "loading=true"

    send(
      pid,
      {:phoenix_kit_console_answer, id2, {:ok, %{"v" => 1, "views" => 9, "period" => "30d"}}}
    )

    assert render(view) =~ "views=9 period=30d"
    assert {%{"views" => 1}, _} = Snapshots.report(s.site_id, "web_analytics.reports")
  end

  test "an error, an answer it can't read, and a stale answer", %{conn: conn} do
    s = site_with_report()
    {:ok, view, _html} = page(conn, s)
    assert_receive {:query, id, pid, _key, _params}, 1_000

    send(pid, {:phoenix_kit_console_answer, "someone-else", {:ok, %{"v" => 1, "views" => 5}}})
    refute render(view) =~ "views=5"

    send(pid, {:phoenix_kit_console_answer, id, {:error, "not_shared"}})
    assert render(view) =~ "doesn&#39;t share this report"

    send(view.pid, {:phoenix_kit_console_answer, id, {:ok, %{"v" => 1, "views" => 6}}})
    refute render(view) =~ "views=6"
  end

  test "an answer the renderer chokes on, and a timeout, keep the page up", %{conn: conn} do
    s = site_with_report()
    {:ok, view, _html} = page(conn, s)
    assert_receive {:query, id, pid, _key, _params}, 1_000
    send(pid, {:phoenix_kit_console_answer, id, {:ok, %{"v" => 1, "boom" => true}}})
    assert render(view) =~ "can&#39;t read"

    view |> element("#report-waiting") |> render()
    send(view.pid, {:phoenix_kit_console_answer, "x", {:error, "timeout"}})
    render_click(view, "retry_report", %{})
    assert_receive {:query, id2, ^pid, _key, _params}, 1_000
    send(pid, {:phoenix_kit_console_answer, id2, {:error, "timeout"}})
    assert render(view) =~ "didn&#39;t answer in time"
  end

  test "without the module that draws it, the report is drawn plainly from its shape",
       %{conn: conn} do
    s = site_with_report("other.renderer")
    {:ok, view, html} = page(conn, s)
    assert html =~ "report-plain-note"
    assert html =~ "Install the Web Analytics module"

    assert_receive {:query, id, pid, "web_analytics.reports", %{}}, 1_000

    answer = %{
      "v" => 1,
      "period" => "7d",
      "visitors" => 12,
      "overview" => %{"pageviews" => 30, "bounce_rate" => 41.5},
      "series" => [["2026-12-01", 3], ["2026-12-02", 5]],
      "top_paths" => [%{"label" => "<b>/</b>", "pageviews" => 7}],
      "odd" => [1, %{"x" => 1}],
      "nested" => %{"deep" => %{"x" => 1}}
    }

    send(pid, {:phoenix_kit_console_answer, id, {:ok, answer}})
    html = render(view)
    assert html =~ "generic-report"
    assert html =~ "Visitors"
    assert html =~ "Bounce rate"
    assert html =~ "41.50"
    assert html =~ "Top paths"
    assert html =~ "&lt;b&gt;/&lt;/b&gt;"
    refute html =~ "<b>/</b>"
    assert html =~ "<svg"

    # Kept like any report.
    assert {%{"visitors" => 12}, _} = Snapshots.report(s.site_id, "web_analytics.reports")
  end

  test "a report's own plain sections are all the plain view draws" do
    answer = %{
      "session_timeout" => 30,
      "plain" => [
        %{
          "kind" => "stats",
          "title" => "Overview",
          "data" => %{
            "pairs" => [["Visitors", 22], ["Bounce rate", 95.5, "%"], ["Odd", "x"], [1, 2]]
          }
        },
        %{
          "kind" => "series",
          "title" => "Page views",
          "data" => %{"points" => [["2026-12-01", 3]]}
        },
        %{
          "kind" => "table",
          "title" => "Top pages",
          "data" => %{"columns" => ["Page", "Views"], "rows" => [["<i>/</i>", 7], "bad"]}
        },
        %{"kind" => "script", "data" => %{}}
      ]
    }

    html = render_component(&GenericReport.report/1, report: answer, loading: false)
    assert html =~ "Visitors"
    assert html =~ "95.50"
    assert html =~ "Top pages"
    assert html =~ "&lt;i&gt;/&lt;/i&gt;"
    assert html =~ "<svg"
    refute html =~ "Session timeout"
  end

  test "the plain view takes any shape without failing" do
    for answer <- [
          %{},
          %{"a" => nil, "b" => [], "c" => [[1, 2]], "d" => [["x", 1.0e300]], "e" => "x"},
          %{"rows" => [%{"k" => %{"x" => 1}, "n" => 1}], "m" => %{"a" => "b"}},
          %{String.duplicate("k", 500) => 1}
        ] do
      html =
        render_component(&GenericReport.report/1,
          report: answer,
          loading: false
        )

      assert html =~ "generic-report"
    end
  end

  test "the module's tab is listed for the site; an unknown one goes back to the overview",
       %{conn: conn} do
    s = site_with_report()
    link = Repo.get!(SiteLink, s.link_id)
    assert Items.sources(link, business: true) == ["web_analytics"]
    assert Items.sources(link, business: false) == []

    assert {:error, {:live_redirect, %{to: to}}} =
             live(sign_in(conn, s.user), "/admin/console/sites/#{s.site_id}/m/nothing")

    assert to =~ s.site_id
  end

  test "a report no longer in the manifest loses its kept answer" do
    s = site_with_report()
    link = Repo.get!(SiteLink, s.link_id)
    Snapshots.store_report(link, "web_analytics.reports", %{"v" => 1})
    assert Snapshots.report(s.site_id, "web_analytics.reports")

    {200, _} =
      check_in(s.link_id, s.keys, s.token, token(),
        extra: %{"items" => %{}, "manifest" => [], "manifest_hash" => "h2"}
      )

    refute Snapshots.report(s.site_id, "web_analytics.reports")
  end
end
