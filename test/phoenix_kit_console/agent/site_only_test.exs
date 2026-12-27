defmodule PhoenixKitConsole.Agent.SiteOnlyTest do
  @moduledoc """
  The two jobs end to end, in one node: a watched site in site-only mode (hosting off)
  links to a console, checks in and sends a notice, and a console with hosting on stores
  it. The site's requests go through the console's real endpoint and router (a Req plug),
  so every signature, the link code, the chain token and the notice cross the protocol as
  they do between two hosts. Hosting is switched on only while the console answers a
  request, and asserted off at every step the site takes.
  """
  use PhoenixKitConsole.DataCase, async: false

  import Ecto.Query

  alias PhoenixKitConsole.Agent, as: ConsoleAgent
  alias PhoenixKitConsole.Agent.{CheckIn, Link, Notices}
  alias PhoenixKitConsole.{Linking, Orgs, ProtocolHelpers, PruneWorker}
  alias PhoenixKitConsole.Schemas.{Notice, Site}
  alias PhoenixKitConsole.Test.Endpoint

  @console "https://console.example"
  @site [
    site_url: "https://site.example",
    callback: "https://site.example/admin/settings/console/callback",
    name: "Watched site"
  ]

  setup do
    # The site's own state: hosting off ("site only").
    PhoenixKitConsole.disable_system()
    on_exit(fn -> PhoenixKitConsole.enable_system() end)

    # The console's side of every request the site makes: hosting on while it answers.
    plug = fn conn ->
      PhoenixKitConsole.enable_system()

      try do
        Endpoint.call(conn, [])
      after
        PhoenixKitConsole.disable_system()
      end
    end

    Application.put_env(:phoenix_kit_console, :console_agent_req_options, plug: plug)
    on_exit(fn -> Application.delete_env(:phoenix_kit_console, :console_agent_req_options) end)

    :ok
  end

  defp site_only! do
    refute PhoenixKitConsole.enabled?(), "the site's steps run with hosting off"
  end

  # What the console's admin does on its approval page, with hosting on.
  defp approve_on_console(url, console_user) do
    PhoenixKitConsole.enable_system()

    try do
      params = url |> URI.parse() |> Map.get(:query) |> URI.decode_query()
      {:ok, request} = Linking.validate_request(params)
      org = Orgs.ensure_personal_org(console_user)
      {:ok, callback} = Linking.approve(request, org, console_user)
      callback |> URI.parse() |> Map.get(:query) |> URI.decode_query()
    after
      PhoenixKitConsole.disable_system()
    end
  end

  test "a site-only site links, checks in and sends a notice the console stores" do
    site_admin = ProtocolHelpers.user_fixture()
    console_user = ProtocolHelpers.user_fixture()

    # 1. Connect: the site probes the console and makes its key.
    site_only!()

    {:ok, link, url} =
      ConsoleAgent.start_linking(@console, site_admin, @site)

    assert link.status == "enrolling"

    # 2. The console's admin approves; the browser comes back with the code.
    %{"code" => code, "state" => state} = approve_on_console(url, console_user)

    # 3. The site exchanges the code (signed), then confirms with its first check-in.
    site_only!()
    {:ok, link} = ConsoleAgent.complete_linking(state, code, site_admin, @site)
    assert link.status == "awaiting_confirmation"
    {:ok, link} = ConsoleAgent.confirm_linking(link)
    assert link.status == "active"
    assert link.last_reply_status == "ok"
    assert link.settings["capabilities"]["notices"] >= 1

    # The console holds the site, active.
    assert %Site{status: "active"} =
             repo().one(from(s in Site, where: s.url == "https://site.example"))

    # 4. The site shares notices and says something; the next check-in carries it.
    site_only!()
    {:ok, _} = Notices.set_sharing(link, true)

    assert :ok =
             PhoenixKitConsole.notify("app.boiler",
               level: :warning,
               title: "Boiler offline",
               message: "No reading for 10 minutes."
             )

    {:ok, _} = CheckIn.run(repo().get!(Link, link.uuid))
    site_only!()

    # 5. The console stored it, and acked it: nothing waits on the site.
    assert [%Notice{event_key: "app.boiler", state: "open", level: "warning"}] =
             repo().all(Notice)

    assert Notices.waiting(repo().get!(Link, link.uuid)) == []

    # 6. Resolving it closes the console's incident.
    assert :ok = PhoenixKitConsole.resolve("app.boiler")
    {:ok, _} = CheckIn.run(repo().get!(Link, link.uuid))
    assert [%Notice{state: "resolved"}] = repo().all(Notice)
  end

  test "in site-only mode the console's own work does nothing" do
    site_only!()
    # The 5-minute sweep: no nonces pruned, no alerts raised, nothing deleted.
    assert :ok = PruneWorker.perform(%Oban.Job{args: %{}})
    # The console's protocol answers "switched off".
    conn =
      Phoenix.ConnTest.build_conn()
      |> Phoenix.ConnTest.dispatch(Endpoint, :get, "/console/api/v1/hello")

    assert conn.status == 503
  end

  # On core 3.13 core's own site side is there too, and both would work the same link row.
  # The floor moves past it with the core release that drops it; see test_helper.exs.
  @tag :needs_unreleased_core
  test "core runs no site side of its own" do
    refute Code.ensure_loaded?(PhoenixKit.ConsoleAgent)
    refute Code.ensure_loaded?(PhoenixKitWeb.Live.Settings.Console)
    refute Code.ensure_loaded?(PhoenixKitWeb.ConsoleWakeController)
  end

  defp repo, do: PhoenixKit.RepoHelper.repo()
end
