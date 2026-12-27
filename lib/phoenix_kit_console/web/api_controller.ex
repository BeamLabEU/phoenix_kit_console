defmodule PhoenixKitConsole.Web.ApiController do
  @moduledoc """
  The console protocol's endpoints, called by sites (never by browsers):

    * `POST /console/api/v1/link/exchange` (`link_exchange`)
    * `POST /console/api/v1/check-in` (`check_in`)
    * `POST /console/api/v1/unlink` (`unlink`)
    * `GET /console/api/v1/hello` (unsigned): "a PhoenixKit Console answers here", the
      protocols it speaks and its limits. A site asks before it sends an admin to link.

  Every request but `hello` is signed (`PhoenixKitConsole.Envelope`) and sent as
  `application/octet-stream`, so the host's `Plug.Parsers` leaves the body unread and the
  signature is checked over exactly the bytes received. No session, no CSRF: the signature
  is the authentication. Replies are JSON; errors are `{"status": "error", "reason": …}`.
  """
  use Phoenix.Controller, formats: [:json]

  plug(PhoenixKitConsole.Web.RequireEnabled)

  alias PhoenixKit.Users.RateLimiter.Backend

  # Refusals a stranger can cause: a bad signature, an unknown link, a replay, a malformed
  # body. Not 429 (already limited) or a structured revoked/quarantined answer (a 200).
  @failure_statuses [400, 401, 404, 409, 413, 422]
  alias PhoenixKit.Utils.IpAddress
  alias PhoenixKitConsole.{CheckIns, Linking}

  @max_body PhoenixKitConsole.Limits.body()

  @doc false
  def hello(conn, _params) do
    case Backend.hit("console_hello:#{client_ip(conn) || "unknown"}", 60_000, 60) do
      {:allow, _} ->
        conn
        |> Plug.Conn.put_resp_header("cache-control", "public, max-age=300")
        |> send_json(200, %{
          "console" => "phoenix_kit_console",
          "protocols" => [PhoenixKitConsole.Agent.protocol_version()],
          "limits" => PhoenixKitConsole.Limits.to_map()
        })

      {:deny, _} ->
        send_json(conn, 429, %{"status" => "error", "reason" => "rate_limited"})
    end
  end

  def exchange(conn, _params), do: with_body(conn, &Linking.exchange(conn, &1))

  def check_in(conn, _params),
    do: with_body(conn, &CheckIns.handle(conn, &1, ip: client_ip(conn)))

  def unlink(conn, _params), do: with_body(conn, &CheckIns.unlink(conn, &1))

  # Before anything is read: at most 600 requests a minute from one address
  # (`config :phoenix_kit_console, requests_per_minute:`). Generous (a server hosting many
  # sites checks in once a minute for each); a flood stops here. An
  # address whose requests keep failing (bad signatures, unknown links, replays: at most
  # 60 a minute, `config :phoenix_kit_console, failed_requests_per_minute:`) is stopped
  # much sooner, which bounds the signature checks a stranger can make the console do
  # without slowing a healthy host.
  defp with_body(conn, fun) do
    ip = client_ip(conn) || "unknown"

    cond do
      failures(ip) >= failures_per_minute() ->
        rate_limited(conn)

      match?({:deny, _}, Backend.hit("console_api:#{ip}", 60_000, requests_per_minute())) ->
        rate_limited(conn)

      true ->
        read_and_run(conn, ip, fun)
    end
  end

  defp failures(ip), do: Backend.get("console_api_fail:#{ip}", 60_000)

  @doc false
  # Counts one failed protocol request from `ip` (shared with the live socket route).
  def count_failure(ip), do: Backend.inc("console_api_fail:#{ip || "unknown"}", 60_000)

  @doc false
  def failures_exceeded?(ip), do: failures(ip || "unknown") >= failures_per_minute()

  defp requests_per_minute, do: PhoenixKitConsole.Limits.config(:requests_per_minute, 600)

  defp failures_per_minute,
    do: Application.get_env(:phoenix_kit_console, :failed_requests_per_minute, 60)

  defp rate_limited(conn),
    do: send_json(conn, 429, %{"status" => "error", "reason" => "rate_limited"})

  defp read_and_run(conn, ip, fun) do
    case read_raw(conn) do
      {:ok, raw, conn} ->
        {status, reply} = fun.(raw)
        if status in @failure_statuses, do: count_failure(ip)
        send_json(conn, status, reply)

      {:error, :too_large, conn} ->
        count_failure(ip)
        send_json(conn, 413, %{"status" => "error", "reason" => "too_large"})

      {:error, _, conn} ->
        count_failure(ip)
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

      # More to come with the limit already reached: too large, without buffering more.
      {:more, chunk, conn} ->
        body = acc <> chunk

        # Exactly the limit may still end here (a chunk that fills the read, then only
        # the terminator), so only past it is too large.
        if byte_size(body) > @max_body,
          do: {:error, :too_large, conn},
          else: read_all(conn, body)

      {:error, reason} ->
        {:error, reason, conn}
    end
  end

  defp send_json(conn, status, reply) do
    conn
    |> Plug.Conn.put_resp_content_type("application/json")
    |> Plug.Conn.send_resp(status, JSON.encode!(reply))
  end

  defp client_ip(conn) do
    IpAddress.extract_from_conn(conn)
  rescue
    _ -> nil
  end
end
