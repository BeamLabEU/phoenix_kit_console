defmodule PhoenixKitConsole.Web.LiveSocketController do
  @moduledoc """
  `GET /console/api/v1/live?fence=N`: a site opens its live socket.

  The upgrade request is signed like every protocol request (`Envelope`, type `"live"`,
  the link's key, the signed body being `"fence=N"`), its nonce is single use, and the link
  must be active. Then the connection is handed to `PhoenixKitConsole.LiveSocket`.
  Refusals are plain HTTP errors, before any upgrade.
  """
  use Phoenix.Controller, formats: [:json]

  plug(PhoenixKitConsole.Web.RequireEnabled)

  alias PhoenixKit.ConsoleAgent.{Crypto, Envelope}
  alias PhoenixKit.Users.RateLimiter.Backend
  alias PhoenixKit.Utils.IpAddress
  alias PhoenixKitConsole.{LiveSocket, Nonces}
  alias PhoenixKitConsole.Schemas.SiteLink
  alias PhoenixKitConsole.Web.ApiController

  @max_frame 256 * 1024

  def connect(conn, params) do
    ip = client_ip(conn)

    with :ok <- allow_ip(ip),
         {:ok, fence} <- fence(params),
         {:ok, env} <- read(conn),
         {:ok, link} <- find(env.link),
         {:ok, key} <- key(link),
         {:ok, env} <- verify(conn, key, fence),
         # A replayed upgrade is refused before it can use up the link's quota.
         :ok <- Nonces.claim(link.uuid, env.nonce),
         :ok <- allow(link.uuid) do
      conn
      |> WebSockAdapter.upgrade(LiveSocket, %{link_uuid: link.uuid, fence: fence},
        timeout: 60_000,
        max_frame_size: @max_frame,
        compress: false
      )
      |> halt()
    else
      {:error, :too_many} = error ->
        refuse(conn, elem(error, 1))

      {:error, reason} ->
        ApiController.count_failure(ip)
        refuse(conn, reason)
    end
  end

  # Before the envelope is read: 120 upgrade attempts a minute from one address, and none
  # once its protocol requests keep failing (the check-in route's counter).
  defp allow_ip(ip) do
    cond do
      ApiController.failures_exceeded?(ip) ->
        {:error, :too_many}

      match?({:deny, _}, Backend.hit("console_live_ip:#{ip || "unknown"}", 60_000, 120)) ->
        {:error, :too_many}

      true ->
        :ok
    end
  end

  defp client_ip(conn) do
    IpAddress.extract_from_conn(conn)
  rescue
    _ -> nil
  end

  # At most 15 digits: always inside a bigint.
  defp fence(%{"fence" => raw}) when is_binary(raw) and byte_size(raw) <= 15 do
    case Integer.parse(raw) do
      {fence, ""} when fence > 0 -> {:ok, fence}
      _ -> {:error, :bad_request}
    end
  end

  defp fence(_params), do: {:error, :bad_request}

  # At most 20 upgrades a minute per link (a healthy site reconnects a few times at most).
  defp allow(link_uuid) do
    case Backend.hit("console_live:#{link_uuid}", 60_000, 20) do
      {:allow, _} -> :ok
      {:deny, _} -> {:error, :too_many}
    end
  end

  defp read(conn) do
    case Envelope.read(conn) do
      {:ok, env} -> {:ok, env}
      _ -> {:error, :bad_signature}
    end
  end

  defp find(link_id) do
    with {:ok, uuid} <- Ecto.UUID.cast(link_id),
         %SiteLink{status: "active"} = link <- PhoenixKit.RepoHelper.repo().get(SiteLink, uuid) do
      {:ok, link}
    else
      _ -> {:error, :unknown_link}
    end
  end

  defp key(%SiteLink{public_key: key}) do
    case Crypto.decode_public_key(key) do
      {:ok, key} -> {:ok, key}
      :error -> {:error, :unknown_link}
    end
  end

  defp verify(conn, key, fence) do
    case Envelope.verify(conn, "fence=#{fence}", key, "live") do
      {:ok, env} -> {:ok, env}
      _ -> {:error, :bad_signature}
    end
  end

  defp refuse(conn, reason) do
    status =
      case reason do
        :bad_signature -> 401
        :unknown_link -> 404
        :replay -> 409
        :too_many -> 429
        _ -> 400
      end

    conn
    |> put_status(status)
    |> json(%{"status" => "error", "reason" => Atom.to_string(reason)})
  end
end
