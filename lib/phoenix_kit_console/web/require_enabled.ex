defmodule PhoenixKitConsole.Web.RequireEnabled do
  @moduledoc false
  @behaviour Plug

  import Plug.Conn

  @impl true
  def init(opts), do: Keyword.get(opts, :as, :json)

  # Routes are compiled into the host even when the module is off. A 503
  # leaves the site's link intact so it can resume when the console returns.
  # `as: :text` is for the one address a person's browser opens (`GET /console/link`).
  @impl true
  def call(conn, format) do
    if PhoenixKitConsole.enabled?() do
      conn
    else
      conn |> refuse(format) |> halt()
    end
  end

  defp refuse(conn, :text) do
    conn
    |> put_resp_content_type("text/plain")
    |> send_resp(503, "Console is switched off on this site. Try again later.")
  end

  defp refuse(conn, :json) do
    conn
    |> put_resp_content_type("application/json")
    |> send_resp(503, Jason.encode!(%{"status" => "error", "reason" => "console_disabled"}))
  end
end
