defmodule PhoenixKitConsole.Egress do
  @moduledoc """
  The guard on every request the console starts toward a site (the wake-up call today).

  A site's address is whatever its admin linked from, so it could name a host on the
  console's own network. Before connecting, the host is resolved and every address it has
  must be public (`PhoenixKit.Utils.PublicAddress.resolve_public/1`: no loopback, private,
  link-local, metadata or other special-purpose ranges); the request then goes to that
  address (the name is kept for TLS and the `Host` header), so a second DNS answer can't
  point elsewhere. Redirects are never followed.

  An operator can allow named hosts anyway (a console and its sites on one private
  network): `config :phoenix_kit_console, :egress_allow_hosts, ["intranet.example"]`.
  """

  alias PhoenixKit.Utils.PublicAddress

  @doc """
  `{:ok, %{url: url_to_connect_to, hostname: name}}` when `url` may be reached, else
  `{:error, reason}`.
  """
  @spec check(String.t()) :: {:ok, map()} | {:error, atom()}
  def check(url) when is_binary(url) do
    uri = URI.parse(url)

    cond do
      uri.scheme != "https" or not is_binary(uri.host) or uri.host == "" ->
        {:error, :not_https}

      uri.host in Application.get_env(:phoenix_kit_console, :egress_allow_hosts, []) ->
        {:ok, %{url: url, hostname: uri.host}}

      true ->
        case PublicAddress.resolve_public(uri.host) do
          {:ok, ip} ->
            {:ok, %{url: URI.to_string(%{uri | host: ip_host(ip)}), hostname: uri.host}}

          {:error, reason} ->
            {:error, reason}
        end
    end
  end

  @doc "Req `connect_options` for a checked target."
  @spec connect_options(map(), keyword()) :: keyword()
  def connect_options(%{hostname: hostname}, opts), do: [hostname: hostname] ++ opts

  defp ip_host({_, _, _, _} = ip), do: ip |> :inet.ntoa() |> to_string()
  defp ip_host(ip), do: "[" <> (ip |> :inet.ntoa() |> to_string()) <> "]"
end
