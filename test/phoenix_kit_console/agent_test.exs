defmodule PhoenixKitConsole.AgentTest do
  use PhoenixKitConsole.DataCase, async: false
  alias PhoenixKitConsole.Agent, as: ConsoleAgent
  alias PhoenixKitConsole.Agent.CheckIn
  alias PhoenixKitConsole.{Linking, Orgs, Sites}
  import PhoenixKitConsole.ProtocolHelpers, only: [user_fixture: 0]

  defp params(url), do: URI.decode_query(URI.parse(url).query)

  test "the core agent retries a disabled console and pauses only after revocation" do
    Application.put_env(:phoenix_kit_console, :console_agent_req_options,
      plug: PhoenixKitConsole.Test.Endpoint
    )

    on_exit(fn -> Application.delete_env(:phoenix_kit_console, :console_agent_req_options) end)
    # Oban runs for the whole suite (`test_helper.exs`, `testing: :manual`).
    user = user_fixture()
    org = Orgs.ensure_personal_org(user)

    opts = [
      site_url: "https://shop.example",
      callback: "https://shop.example/admin/settings/console/callback",
      name: "Shop"
    ]

    assert {:ok, _, url} = ConsoleAgent.start_linking("https://console.test", user, opts)
    assert {:ok, request} = Linking.validate_request(params(url))
    assert {:ok, callback} = Linking.approve(request, org, user)
    assert %{"state" => state, "code" => code} = params(callback)
    assert {:ok, enrolled} = ConsoleAgent.complete_linking(state, code, user, opts)
    assert {:ok, active} = ConsoleAgent.confirm_linking(enrolled)

    assert Repo.exists?(
             from(j in Oban.Job,
               where:
                 j.worker == "PhoenixKitConsole.Agent.CheckInWorker" and j.state == "scheduled"
             )
           )

    PhoenixKitConsole.disable_system()
    assert {:error, {:http_status, 503}} = CheckIn.run(active)
    assert %{status: "active", failures: 1} = retry = ConsoleAgent.get_link(active.uuid)

    PhoenixKitConsole.enable_system()
    assert {:ok, fresh} = CheckIn.run(retry)
    assert %{site: site} = Sites.get_for_user(user, fresh.console_site_id)
    assert Sites.state(site) == :online
    assert :ok = Sites.revoke(site, user)
    assert {:error, :revoked} = CheckIn.run(fresh)
    assert ConsoleAgent.get_link(fresh.uuid).status == "paused"
  end
end
