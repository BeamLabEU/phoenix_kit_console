defmodule PhoenixKitConsole.HelloTest do
  use PhoenixKitConsole.DataCase, async: false

  alias PhoenixKitConsole.Test.Endpoint

  import Phoenix.ConnTest

  @endpoint PhoenixKitConsole.Test.Endpoint

  test "answers who it is, its protocols and its limits, without a signature" do
    conn = get(build_conn(), "/console/api/v1/hello")

    assert conn.status == 200
    assert ["public, max-age=300"] = Plug.Conn.get_resp_header(conn, "cache-control")

    assert %{
             "console" => "phoenix_kit_console",
             "protocols" => [1],
             "limits" => %{"body" => _, "items" => _, "item" => _, "manifest" => _}
           } = JSON.decode!(conn.resp_body)
  end

  test "answers one address sixty times a minute" do
    alias PhoenixKit.Users.RateLimiter.Backend

    PhoenixKitConsole.ProtocolHelpers.steady_minute()
    Backend.set("console_hello:127.0.0.1", 60_000, 60)
    on_exit(fn -> Backend.set("console_hello:127.0.0.1", 60_000, 0) end)

    conn = get(build_conn(), "/console/api/v1/hello")
    assert conn.status == 429
    assert %{"reason" => "rate_limited"} = JSON.decode!(conn.resp_body)
  end

  test "says the console is switched off while it is" do
    PhoenixKitConsole.disable_system()
    on_exit(fn -> PhoenixKitConsole.enable_system() end)

    conn = get(build_conn(), "/console/api/v1/hello")
    assert conn.status == 503
    assert %{"reason" => "console_disabled"} = JSON.decode!(conn.resp_body)
  end

  # Core's probe before Connect ships after 3.13.0; see test/test_helper.exs.
  @tag :needs_unreleased_core
  test "the site's probe recognises it" do
    plug = fn conn -> Endpoint.call(conn, []) end

    assert :ok =
             PhoenixKit.ConsoleAgent.probe_console("https://console.example",
               req_options: [plug: plug]
             )
  end
end
