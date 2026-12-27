defmodule PhoenixKitConsole.Web.ReportPageTest do
  use PhoenixKitConsole.LiveCase, async: false

  import PhoenixKitConsole.ProtocolHelpers, only: [linked_site: 1, check_in: 5, token: 0]

  alias PhoenixKit.PubSub.Manager
  alias PhoenixKitConsole.{Items, Live, Orgs, Sites, Snapshots}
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

    send(view.pid, {:phoenix_kit_console_answer, "x", {:error, "timeout"}})
    view |> element("#report-retry") |> render_click()
    assert_receive {:query, id2, ^pid, _key, _params}, 1_000
    send(pid, {:phoenix_kit_console_answer, id2, {:error, "timeout"}})
    assert render(view) =~ "didn&#39;t answer in time"
  end

  test "a report that can't be renewed says so, and from when it is", %{conn: conn} do
    s = site_with_report()
    {:ok, view, _html} = page(conn, s)
    assert_receive {:query, id, pid, _key, _params}, 1_000
    send(pid, {:phoenix_kit_console_answer, id, {:ok, %{"v" => 1, "views" => 7}}})
    assert render(view) =~ "views=7"

    # The page's own refresh, with the site live, answered with an error twice.
    quiet_refresh = fn ->
      :sys.replace_state(view.pid, fn state ->
        socket = Phoenix.Component.assign(state.socket, :live_state, :live)
        %{state | socket: socket}
      end)

      {_timer, tag} = :sys.get_state(view.pid).socket.assigns.report_timer
      send(view.pid, {:refresh_report, tag})
      assert_receive {:query, id, ^pid, _key, _params}, 1_000
      id
    end

    for _ <- 1..2 do
      id = quiet_refresh.()
      send(pid, {:phoenix_kit_console_answer, id, {:error, "too_large"}})
      status = view |> element("#report-status") |> render()
      assert status =~ "too large"
      assert status =~ "Report from"
      assert render(view) =~ "views=7"
    end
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

  test "the overview of a site sharing only a module's report points to its tab", %{conn: conn} do
    s = site_with_report()

    {:ok, _view, html} = live(sign_in(conn, s.user), "/admin/console/sites/#{s.site_id}")
    assert html =~ "overview-other-tabs"
    refute html =~ "Nothing shared yet"

    # Nothing at all shared: the heartbeat-only text stays.
    bare = linked_site(user_fixture())
    {:ok, _view, html} = live(sign_in(conn, bare.user), "/admin/console/sites/#{bare.site_id}")
    assert html =~ "Nothing shared yet"
    refute html =~ "overview-other-tabs"
  end

  test "the plain view's chart labels keep their letters; only a date-time loses its T" do
    answer = %{"countries" => [["Thailand", 12], ["Total", 40], ["2026-12-01T10:00:00Z", 3]]}
    html = render_component(&GenericReport.report/1, report: answer, loading: false)

    assert html =~ "Thailand"
    assert html =~ "Total"
    assert html =~ "2026-12-01 10:00:00"
    refute html =~ "2026-12-01T10"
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

  test "a late answer uses the current privacy setting even if the page has an old link" do
    s = site_with_report()
    link = Repo.get!(SiteLink, s.link_id)
    key = "web_analytics.reports"
    report = %{"key" => key, "kind" => "report", "personal_data" => true}

    {200, _} =
      check_in(s.link_id, s.keys, s.token, token(),
        extra: %{"manifest" => [report], "manifest_hash" => "h2"}
      )

    Snapshots.store_report(link, key, %{"views" => 17})
    assert [%{encoding: "enc:v1"}] = Snapshots.for_site(s.site_id)
    assert {%{"views" => 17}, _} = Snapshots.report(s.site_id, key)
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

    # A page may still hold the old link and a question in flight.
    Snapshots.store_report(link, "web_analytics.reports", %{"v" => 1})
    refute Snapshots.report(s.site_id, "web_analytics.reports")
  end

  test "an answer arriving after unlink cannot recreate a snapshot", %{conn: conn} do
    s = site_with_report()
    link = Repo.get!(SiteLink, s.link_id)
    {:ok, view, _} = page(conn, s)
    assert_receive {:query, id, pid, key, %{}}, 1_000
    :ok = Sites.unlink_site(s.site_id, :site)

    data = %{"v" => 1, "views" => 91}
    send(pid, {:phoenix_kit_console_answer, id, {:ok, data}})
    # The page reloads from the database before it leaves: more than the default 100 ms on
    # a busy machine.
    assert_redirect(view, "/admin/console/sites/#{s.site_id}", 1_000)
    Snapshots.store_report(link, key, data)
    assert Snapshots.for_site(s.site_id) == []
  end

  test "an open page drops a withdrawn report and stops asking for it", %{conn: conn} do
    s = site_with_report()
    {:ok, view, _} = page(conn, s)
    assert_receive {:query, id, pid, key, %{}}, 1_000
    send(pid, {:phoenix_kit_console_answer, id, {:ok, %{"v" => 1, "views" => 12}}})
    assert render(view) =~ "views=12"

    item = %{"key" => "web_analytics.visits", "kind" => "stat", "source" => "web_analytics"}

    {200, _} =
      check_in(s.link_id, s.keys, s.token, token(),
        extra: %{"manifest" => [item], "manifest_hash" => "h2"}
      )

    send(pid, :reload)
    refute render(view) =~ "views=12"
    render_click(view, "retry_report", %{})
    refute_receive {:query, _, ^pid, ^key, _}
  end

  test "a removed viewer leaves the report even if the answer arrives before reload", %{
    conn: conn
  } do
    s = site_with_report()
    viewer = user_fixture()
    {:ok, member} = Orgs.add_member(s.org, viewer.email, "viewer", s.user)
    {:ok, view, _} = page(conn, %{s | user: viewer})
    assert_receive {:query, id, pid, _key, %{}}, 1_000
    :ok = Orgs.remove_member(s.org, member.uuid, s.user)
    send(pid, {:phoenix_kit_console_answer, id, {:ok, %{"v" => 1, "views" => 9}}})
    assert_redirect(view, "/admin/console", 1_000)
  end

  test "a pending question is retried on the first live tick without a values frame", %{
    conn: conn
  } do
    s = site_with_report()
    {:ok, _view, _} = page(conn, s)
    assert_receive {:query, id, pid, key, %{}}, 1_000
    link = Repo.get!(SiteLink, s.link_id)
    Repo.update!(Ecto.Changeset.change(link, capabilities: %{"live" => 1}))
    :ok = Live.connected(link, 1)
    send(pid, :tick)
    assert_receive {:query, new_id, ^pid, ^key, %{}}, 1_000
    refute new_id == id

    # A fast reconnect can replace the socket without the page ever seeing it offline.
    :ok = Live.connected(link, 2)
    send(pid, :reload)
    assert_receive {:query, latest_id, ^pid, ^key, %{}}, 1_000
    refute latest_id == new_id
    send(pid, :reload)
    refute_receive {:query, _, ^pid, ^key, %{}}
  end
end
