defmodule PhoenixKitConsole.Web.LinkRedirectTest do
  use PhoenixKitConsole.DataCase, async: false

  alias PhoenixKitConsole.Web.LinkRedirectController

  defp location(query) do
    conn =
      :get
      |> Plug.Test.conn("/console/link?" <> query)
      |> LinkRedirectController.show(%{})

    assert conn.status == 302
    [location] = Plug.Conn.get_resp_header(conn, "location")
    location
  end

  test "the query reaches the approval page unchanged in meaning" do
    query = "site=https%3A%2F%2Fa.example%2Fx&name=A+%26+B&state=s"
    %URI{path: path, query: sent} = URI.parse(location(query))
    assert path =~ "/admin/console/link"
    assert URI.decode_query(sent) == URI.decode_query(query)
  end

  test "a hand-made query doesn't raise" do
    assert location("a=/%09b&c=\\\\x") =~ "/admin/console/link?"
  end
end
