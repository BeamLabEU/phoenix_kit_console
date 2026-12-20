defmodule PhoenixKitConsole.Web.ApiController do
  @moduledoc """
  The console protocol's endpoints, called by sites (never by browsers):

    * `POST /console/api/v1/link/exchange` (`link_exchange`)
    * `POST /console/api/v1/check-in` (`check_in`)
    * `POST /console/api/v1/unlink` (`unlink`)

  Every request is signed (`PhoenixKit.ConsoleAgent.Envelope`) and sent as
  `application/octet-stream`, so the host's `Plug.Parsers` leaves the body unread and the
  signature is checked over exactly the bytes received. No session, no CSRF: the signature
  is the authentication. Replies are JSON; errors are `{"status": "error", "reason": …}`.
  """
  use Phoenix.Controller, formats: [:json]

  plug(PhoenixKitConsole.Web.RequireEnabled)

  alias PhoenixKit.Users.RateLimiter.Backend
  alias PhoenixKit.Utils.IpAddress
  alias PhoenixKitConsole.{CheckIns, Linking}

  @max_body 256 * 1024

  def exchange(conn, _params), do: with_body(conn, &Linking.exchange(conn, &1))

  def check_in(conn, _params),
    do: with_body(conn, &CheckIns.handle(conn, &1, ip: client_ip(conn)))

  def unlink(conn, _params), do: with_body(conn, &CheckIns.unlink(conn, &1))

  # Before anything is read: at most 600 requests a minute from one address. Generous (a
  # server hosting many sites checks in once a minute for each); a flood stops here.
  defp with_body(conn, fun) do
    case Backend.hit("console_api:#{client_ip(conn) || "unknown"}", 60_000, 600) do
      {:allow, _} -> read_and_run(conn, fun)
      {:deny, _} -> send_json(conn, 429, %{"status" => "error", "reason" => "rate_limited"})
    end
  end

  defp read_and_run(conn, fun) do
    case read_raw(conn) do
      {:ok, raw, conn} ->
        {status, reply} = fun.(raw)
        send_json(conn, status, reply)

      {:error, :too_large, conn} ->
        send_json(conn, 413, %{"status" => "error", "reason" => "too_large"})

      {:error, _, conn} ->
        send_json(conn, 400, %{"status" => "error", "reason" => "unreadable"})
    end
  end

  # A host whose parsers did read the body (a content type it parses) left nothing to hash.
  defp read_raw(%Plug.Conn{body_params: %Plug.Conn.Unfetched{}} = conn), do: read_all(conn, "")
  defp read_raw(%Plug.Conn{body_params: params} = conn) when params == %{}, do: read_all(conn, "")
  defp read_raw(conn), do: {:error, :parsed, conn}

  defp read_all(conn, acc) do
    case Plug.Conn.read_body(conn, length: @max_body, read_length: 64 * 1024) do
      {:ok, chunk, conn} ->
        body = acc <> chunk
        if byte_size(body) > @max_body, do: {:error, :too_large, conn}, else: {:ok, body, conn}

      {:more, chunk, conn} ->
        body = acc <> chunk
        if byte_size(body) > @max_body, do: {:error, :too_large, conn}, else: read_all(conn, body)

      {:error, reason} ->
        {:error, reason, conn}
    end
  end

  defp send_json(conn, status, reply) do
    conn
    |> Plug.Conn.put_resp_content_type("application/json")
    |> Plug.Conn.send_resp(status, Jason.encode!(reply))
  end

  defp client_ip(conn) do
    IpAddress.extract_from_conn(conn)
  rescue
    _ -> nil
  end
end
