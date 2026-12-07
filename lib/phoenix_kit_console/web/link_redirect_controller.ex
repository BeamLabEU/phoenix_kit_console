defmodule PhoenixKitConsole.Web.LinkRedirectController do
  @moduledoc """
  `GET /console/link`: where a site sends its admin (the address is part of the protocol,
  the same on every console). Forwards the query to the approval page in the user
  dashboard, which needs a signed-in person.
  """
  use Phoenix.Controller, formats: [:html]

  alias PhoenixKit.Utils.Routes

  def show(conn, _params) do
    target = Routes.path("/dashboard/console/link")
    target = if conn.query_string == "", do: target, else: target <> "?" <> conn.query_string
    redirect(conn, to: target)
  end
end
