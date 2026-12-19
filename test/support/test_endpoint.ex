defmodule PhoenixKitConsole.Test.Endpoint do
  @moduledoc """
  Minimal Phoenix.Endpoint used by the LiveView test suite.

  `phoenix_kit_console` is a library — in production it borrows the
  host app's endpoint and router. For tests we spin up a tiny endpoint
  + router (`PhoenixKitConsole.Test.Router`) so `Phoenix.LiveViewTest`
  can drive our LiveViews through `live/2` with real URLs.
  """

  use Phoenix.Endpoint, otp_app: :phoenix_kit_console

  @session_options [
    store: :cookie,
    key: "_phoenix_kit_console_test_key",
    signing_salt: "console-test-salt",
    same_site: "Lax"
  ]

  socket("/live", Phoenix.LiveView.Socket, websocket: [connect_info: [session: @session_options]])

  # As a host's endpoint has it: the console's signed requests (octet-stream) pass through
  # unparsed, which is what the API controller relies on.
  plug(Plug.Parsers,
    parsers: [:urlencoded, :multipart, :json],
    pass: ["*/*"],
    json_decoder: Jason
  )

  plug(Plug.Session, @session_options)
  plug(PhoenixKitConsole.Test.Router)
end
