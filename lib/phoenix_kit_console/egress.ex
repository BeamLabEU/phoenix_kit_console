defmodule PhoenixKitConsole.Egress do
  @moduledoc """
  The guard on every request the console starts toward a site (the wake-up call today).

  A site's address is whatever its admin linked from, so it could name a host on the
  console's own network. Before connecting, the host is resolved and every address it has
  must be public (`PhoenixKit.Utils.PublicAddress.resolve_public/1`: no loopback, private,
  link-local, metadata or other special-purpose ranges); the request then goes to that
  address (the name is kept for TLS and the `Host` header), so a second DNS answer can't
  point elsewhere. Only port 443. Redirects are never followed. The request itself is one Mint connection
  (`PhoenixKitConsole.Live`), no pool, and only the status line is read.

  An operator can allow named hosts anyway (a console and its sites on one private
  network): `config :phoenix_kit_console, :egress_allow_hosts, ["intranet.example"]`.
  The connection then goes to the name as given — a second DNS answer can move it — but
  still only to port 443.
  """

  alias PhoenixKit.Utils.PublicAddress

  @doc """
  `{:ok, %{address: ip_tuple_or_host, hostname: name, port: port, path: path}}` when `url`
  may be reached (connect to `address`, present `hostname`), else `{:error, reason}`.
  """
  @spec check(String.t()) :: {:ok, map()} | {:error, atom()}
  def check(url) when is_binary(url) do
    uri = URI.parse(url)

    cond do
      uri.scheme != "https" or not is_binary(uri.host) or uri.host == "" ->
        {:error, :not_https}

      # Only the https port: a wake-up must not become a way to probe other ports. This
      # holds for an operator's allowed hosts too, so the check comes first.
      uri.port != 443 ->
        {:error, :port}

      uri.host in Application.get_env(:phoenix_kit_console, :egress_allow_hosts, []) ->
        {:ok, target(uri, uri.host)}

      true ->
        case PublicAddress.resolve_public(uri.host) do
          {:ok, ip} -> {:ok, target(uri, ip)}
          {:error, reason} -> {:error, reason}
        end
    end
  end

  defp target(uri, address),
    do: %{address: address, hostname: uri.host, port: uri.port || 443, path: uri.path || "/"}
end
