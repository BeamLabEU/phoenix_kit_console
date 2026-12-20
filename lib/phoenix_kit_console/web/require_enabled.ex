defmodule PhoenixKitConsole.Web.RequireEnabled do
  @moduledoc false
  @behaviour Plug

  import Plug.Conn

  @impl true
  def init(opts), do: opts

  # Routes are compiled into the host even when the module is off. A 503
  # leaves the site's link intact so it can resume when the console returns.
  @impl true
  def call(conn, _opts) do
    if PhoenixKitConsole.enabled?() do
      conn
    else
      conn
      |> put_resp_content_type("application/json")
      |> send_resp(503, Jason.encode!(%{"status" => "error", "reason" => "console_disabled"}))
      |> halt()
    end
  end
end
