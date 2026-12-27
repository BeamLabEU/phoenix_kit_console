defmodule PhoenixKitConsole.Web.LinkRedirectController do
  @moduledoc """
  `GET /console/link`: where a site sends its admin (the address is part of the protocol,
  the same on every console). Forwards the query to the approval page in the admin
  area, which needs a signed-in person holding `console`.
  """
  use Phoenix.Controller, formats: [:html]

  plug(PhoenixKitConsole.Web.RequireEnabled, as: :text)

  alias PhoenixKit.Utils.Routes
  alias Plug.Conn.Query

  def show(conn, _params) do
    target = Routes.path("/admin/console/link")
    # Encoded again: `redirect/2` raises on a raw backslash or an encoded tab after a slash.
    query = conn |> Plug.Conn.fetch_query_params() |> Map.fetch!(:query_params)
    target = if query == %{}, do: target, else: target <> "?" <> Query.encode(query)
    redirect(conn, to: target)
  end
end
