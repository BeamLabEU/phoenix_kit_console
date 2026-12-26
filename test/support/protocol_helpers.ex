defmodule PhoenixKitConsole.ProtocolHelpers do
  @moduledoc """
  Builds what a real site sends: a key pair, an approved link request, signed requests
  through the test router (so the raw-body hashing of the envelope is exercised end to end).
  """

  import Phoenix.ConnTest
  import Plug.Conn

  alias PhoenixKit.ConsoleAgent.{Crypto, Envelope}
  alias PhoenixKit.Users.Auth.User
  alias PhoenixKitConsole.{Linking, Orgs}

  @endpoint PhoenixKitConsole.Test.Endpoint
  @host "http://www.example.com"

  def key_pair do
    {pub, priv} = Crypto.generate_key_pair()
    %{public: pub, private: priv, encoded: Crypto.encode(pub)}
  end

  def user_fixture do
    email = "user-#{System.unique_integer([:positive])}@example.com"

    %User{}
    |> User.registration_changeset(%{
      email: email,
      password: "ValidPassword123!"
    })
    |> PhoenixKit.RepoHelper.repo().insert!()
  end

  def site_params(keys, overrides \\ %{}) do
    Map.merge(
      %{
        "v" => "1",
        "public_key" => keys.encoded,
        "site_url" => "https://shop.example",
        "name" => "Shop",
        "callback" => "https://shop.example/admin/settings/console/callback",
        "state" => "state-#{System.unique_integer([:positive])}"
      },
      overrides
    )
  end

  @doc "Approves a request for `keys` into the user's personal org; returns `{code, request}`."
  def approved_code(user, keys, overrides \\ %{}) do
    org = Orgs.ensure_personal_org(user)
    {:ok, request} = Linking.validate_request(site_params(keys, overrides))
    {:ok, url} = Linking.approve(request, org, user)
    %{"code" => code} = url |> URI.parse() |> Map.get(:query) |> URI.decode_query()
    {code, request, org}
  end

  @doc "POSTs `body` (a map, or raw bytes) to `path`, signed as message `type`."
  def signed_post(path, type, body, keys, opts \\ []) do
    raw = if is_binary(body), do: body, else: JSON.encode!(body)
    signed_raw = Keyword.get(opts, :sign_body, raw)

    headers =
      Envelope.sign_headers(
        type: type,
        method: "POST",
        url: @host <> path,
        link_id: Keyword.get(opts, :link_id, ""),
        public_key: keys.public,
        private_key: keys.private,
        body: signed_raw,
        nonce: Keyword.get(opts, :nonce, Crypto.random_token(18)),
        now: Keyword.get(opts, :now, System.system_time(:second))
      )

    conn =
      Enum.reduce(headers, build_conn(), fn {k, v}, conn -> put_req_header(conn, k, v) end)

    conn = post(conn, path, raw)
    {conn.status, JSON.decode!(conn.resp_body)}
  end

  def exchange(code, keys, request, opts \\ []) do
    body = %{
      "protocol_version" => 1,
      "code" => code,
      "public_key" => keys.encoded,
      "site_url" => request.site_url,
      "callback" => request.callback
    }

    signed_post("/console/api/v1/link/exchange", "link_exchange", body, keys, opts)
  end

  def check_in(link_id, keys, presented, next, opts \\ []) do
    body = %{
      "protocol_version" => 1,
      "presented" => presented,
      "next" => next,
      "capabilities" => %{"items" => 1},
      "site" => %{
        "url" => "https://shop.example",
        "name" => "Shop",
        "phoenix_kit_version" => "3.13.0"
      },
      "items" => %{},
      "services" => %{},
      "future_field" => "ignored"
    }

    body = Map.merge(body, Keyword.get(opts, :extra, %{}))

    signed_post(
      "/console/api/v1/check-in",
      "check_in",
      body,
      keys,
      Keyword.put(opts, :link_id, link_id)
    )
  end

  def token, do: Crypto.random_token()

  @doc """
  Waits out the last seconds of a wall-clock minute. The rate limiter counts in fixed
  minutes, so a test whose requests straddle two would see its counter start again and
  the request it expects refused would pass.
  """
  def steady_minute(margin_ms \\ 5_000) do
    left = 60_000 - rem(System.system_time(:millisecond), 60_000)
    if left < margin_ms, do: Process.sleep(left + 50)
    :ok
  end

  @doc "Links a fresh site end to end; returns `%{keys, link_id, site_id, org, user, token}`."
  def linked_site(user \\ nil) do
    user = user || user_fixture()
    keys = key_pair()
    {code, request, org} = approved_code(user, keys)
    {200, %{"link_id" => link_id, "site_id" => site_id}} = exchange(code, keys, request)
    first = token()
    {200, %{"status" => "ok"}} = check_in(link_id, keys, "", first)
    %{keys: keys, link_id: link_id, site_id: site_id, org: org, user: user, token: first}
  end
end
