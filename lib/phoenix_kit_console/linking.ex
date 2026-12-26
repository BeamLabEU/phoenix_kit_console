defmodule PhoenixKitConsole.Linking do
  @moduledoc """
  The console's half of linking a site (plan §2).

  1. The site's admin arrives at the approval page with the site's new public key, address,
     name, callback and an opaque `state` (`validate_request/1`).
  2. A person who may approve links in an organisation approves (`approve/3`): a
     single-use code (stored hashed, 2 minutes) bound to that key, address and callback,
     and the browser goes back to the callback with `code` and `state`. Or they deny
     (`deny_url/1`).
  3. The site exchanges the code in a request signed with the key it was approved for
     (`exchange/2`). The console creates the site and its link, both `pending`, and answers
     with their ids and the console's public key. Exchanging the same code again (a new
     signed request: a replayed one is refused by its nonce) returns the same answer, for a
     site that lost the reply.
  4. The site's first check-in activates the link (`PhoenixKitConsole.CheckIns`). A link
     still pending after 10 minutes is deleted with its site (`expire_pending/0`).
  """

  import Ecto.Query

  alias PhoenixKit.ConsoleAgent.{Crypto, Envelope}
  alias PhoenixKit.Users.RateLimiter.Backend
  alias PhoenixKitConsole.{Authz, Events, Identity, Nonces, Orgs, Snapshots}
  alias PhoenixKitConsole.Schemas.{LinkRequest, Org, Site, SiteLink}

  @code_ttl 120
  @pending_ttl 600
  @approvals_per_hour 30
  @max_text 200

  @doc "How long an approved code may be exchanged, in seconds."
  def code_ttl, do: @code_ttl

  @doc "How many links one person may approve in an hour."
  def approvals_per_hour, do: @approvals_per_hour

  @doc """
  Seconds until `user_uuid` may approve another link: 0 when they may now, else until the
  oldest approval of the last hour leaves the window.
  """
  @spec next_approval_in(String.t()) :: non_neg_integer()
  def next_approval_in(user_uuid) do
    since = DateTime.add(now(), -3600)

    recent =
      from(r in LinkRequest,
        where: r.approved_by_uuid == ^user_uuid and r.inserted_at > ^since,
        order_by: [desc: r.inserted_at],
        limit: @approvals_per_hour,
        select: r.inserted_at
      )
      |> repo().all()

    # The approval that has to leave the window is the one @approvals_per_hour back from
    # the newest: once it is an hour old, the count drops below the limit.
    case Enum.at(recent, @approvals_per_hour - 1) do
      nil -> 0
      at -> max(DateTime.diff(DateTime.add(at, 3600), now()), 0)
    end
  end

  @doc """
  Checks the parameters the site sent the admin with. Returns the request, with the decoded
  key and its fingerprint, or `{:error, reason}`.
  """
  @spec validate_request(map()) :: {:ok, map()} | {:error, atom()}
  def validate_request(params) when is_map(params) do
    with {:ok, key} <- public_key(params["public_key"]),
         {:ok, site_origin} <- site_origin(params["site_url"]),
         {:ok, callback} <- callback(params["callback"], site_origin),
         {:ok, state} <- short_text(params["state"], :invalid_state),
         {:ok, name} <- name(params["name"], params["site_url"]) do
      {:ok,
       %{
         public_key: params["public_key"],
         key: key,
         fingerprint: Crypto.fingerprint(key),
         site_url: String.trim_trailing(params["site_url"], "/"),
         callback: callback,
         state: state,
         name: name
       }}
    end
  end

  def validate_request(_), do: {:error, :invalid_request}

  defp public_key(value) do
    case Crypto.decode_public_key(value) do
      {:ok, key} -> {:ok, key}
      :error -> {:error, :invalid_key}
    end
  end

  defp site_origin(url) when is_binary(url) do
    case origin(url) do
      {:ok, {scheme, host, _port} = origin} ->
        if scheme == "https" or http_allowed?(host),
          do: {:ok, origin},
          else: {:error, :insecure_site_url}

      :error ->
        {:error, :invalid_site_url}
    end
  end

  defp site_origin(_), do: {:error, :invalid_site_url}

  defp callback(url, site_origin) when is_binary(url) do
    case origin(url) do
      # No fragment: the code and state go in the query, which a fragment would swallow.
      {:ok, ^site_origin} ->
        if URI.parse(url).fragment, do: {:error, :invalid_callback}, else: {:ok, url}

      {:ok, _other} ->
        {:error, :callback_mismatch}

      :error ->
        {:error, :invalid_callback}
    end
  end

  defp callback(_url, _origin), do: {:error, :invalid_callback}

  defp short_text(value, reason)
       when is_binary(value) and value != "" and byte_size(value) <= 256 do
    # Valid UTF-8 throughout: it is echoed into a redirect, and PostgreSQL refuses a
    # byte sequence it cannot decode.
    if String.valid?(value), do: {:ok, value}, else: {:error, reason}
  end

  defp short_text(_value, reason), do: {:error, reason}

  # As the column keeps it: at most 200 code points (what varchar(200) counts; a grapheme
  # can hold several) and no NUL, which PostgreSQL refuses. A name that is not valid UTF-8
  # counts as no name and falls back, like a blank one.
  defp name(value, fallback) do
    text =
      if is_binary(value) and String.valid?(value) and String.trim(value) != "",
        do: value,
        else: fallback

    {:ok, text |> String.trim() |> Snapshots.clean(@max_text)}
  end

  @doc "`{scheme, host, port}` of an http(s) URL, lower-cased, default ports filled in."
  @spec origin(String.t()) :: {:ok, {String.t(), String.t(), integer()}} | :error
  def origin(url) when is_binary(url) do
    # Valid UTF-8 and no control character anywhere in it: a NUL can't be stored, none
    # belongs in an address the browser is sent to, and an undecodable byte sequence
    # would raise on the approve insert.
    with true <- String.valid?(url),
         false <- url =~ ~r/[\x00-\x1f\x7f]/,
         %URI{scheme: scheme, host: host, port: port, userinfo: nil}
         when scheme in ["http", "https"] and is_binary(host) and host != "" <- URI.parse(url) do
      {:ok, {scheme, String.downcase(host), port}}
    else
      _ -> :error
    end
  end

  def origin(_), do: :error

  defp http_allowed?(host),
    do:
      host in ["localhost", "127.0.0.1", "::1"] or
        Application.get_env(:phoenix_kit_console, :allow_http_sites, false) == true

  @doc """
  The person approves the request into `org`. Returns the URL to send the browser back to.
  """
  @spec approve(map(), Org.t(), map()) :: {:ok, String.t()} | {:error, atom()}
  def approve(%{} = request, %Org{} = org, %{uuid: _} = user) do
    Orgs.with_lock(org.uuid, fn -> approve_locked(request, org, user) end)
  end

  defp approve_locked(request, org, %{uuid: user_uuid} = user) do
    # The organisation's lock only orders approvals into one organisation: the person's
    # lock makes the hourly count and the insert one step across all of theirs, so two
    # approvals at once into two organisations can't both pass at 29.
    repo().query!("SELECT pg_advisory_xact_lock(hashtext($1))", [
      "phoenix_kit_console_approve:" <> user_uuid
    ])

    cond do
      not PhoenixKitConsole.enabled?() or not Authz.can?(user, :approve_link, org) ->
        {:error, :forbidden}

      approvals_last_hour(user_uuid) >= @approvals_per_hour ->
        {:error, :rate_limited}

      match?({:error, _}, Identity.linking_key()) ->
        {:error, :encryption_unavailable}

      true ->
        code = Crypto.random_token()

        %LinkRequest{
          org_uuid: org.uuid,
          approved_by_uuid: user_uuid,
          code_hash: Crypto.hash(code),
          public_key: request.public_key,
          site_url: request.site_url,
          callback: request.callback,
          name: request.name,
          status: "approved",
          expires_at: DateTime.add(now(), @code_ttl)
        }
        |> repo().insert!()

        {:ok, with_query(request.callback, %{"code" => code, "state" => request.state})}
    end
  end

  @doc "The URL that tells the site its admin's request was denied."
  @spec deny_url(map()) :: String.t()
  def deny_url(%{callback: callback, state: state}),
    do: with_query(callback, %{"error" => "denied", "state" => state})

  defp with_query(url, params) do
    sep = if String.contains?(url, "?"), do: "&", else: "?"
    url <> sep <> URI.encode_query(params)
  end

  defp approvals_last_hour(user_uuid) do
    since = DateTime.add(now(), -3600)

    repo().aggregate(
      from(r in LinkRequest, where: r.approved_by_uuid == ^user_uuid and r.inserted_at > ^since),
      :count
    )
  end

  @doc """
  Exchanges a code. `conn` carries the envelope, `raw` is the body exactly as received.
  Returns `{http_status, reply_map}`.
  """
  @spec exchange(Plug.Conn.t(), binary()) :: {pos_integer(), map()}
  def exchange(conn, raw) do
    with {:ok, body} <- decode_body(raw),
         {:ok, request} <- find_request(body["code"]),
         {:ok, key} <- public_key(request.public_key),
         {:ok, env} <- verify(conn, raw, key),
         :ok <- same(body["public_key"], request.public_key, :key_mismatch),
         :ok <- same(body["site_url"], request.site_url, :site_url_mismatch),
         :ok <- same(body["callback"], request.callback, :callback_mismatch),
         :ok <- allow_exchange(request),
         :ok <- claim(request, env.nonce),
         {:ok, public} <- Identity.linking_key() do
      finish_exchange(request, public)
    else
      {:error, reason} -> error(reason)
    end
  end

  # An exchanged code may be exchanged again (a reply lost on the way) while its request
  # lasts, but a site needs that a few times, not a stream of org-locking requests.
  defp allow_exchange(request) do
    case Backend.hit("console_exchange:#{request.uuid}", 60_000, 10) do
      {:allow, _} -> :ok
      {:deny, _} -> {:error, :rate_limited}
    end
  end

  defp decode_body(raw) do
    case JSON.decode(raw) do
      {:ok, %{} = body} -> {:ok, body}
      _ -> {:error, :invalid_body}
    end
  end

  defp find_request(code) when is_binary(code) and code != "" do
    case repo().get_by(LinkRequest, code_hash: Crypto.hash(code)) do
      nil -> {:error, :unknown_code}
      request -> {:ok, request}
    end
  end

  defp find_request(_), do: {:error, :unknown_code}

  defp verify(conn, raw, key) do
    case Envelope.verify(conn, raw, key, "link_exchange") do
      {:ok, env} -> {:ok, env}
      {:error, _} -> {:error, :bad_signature}
    end
  end

  defp same(a, b, _reason) when is_binary(a) and a == b, do: :ok
  defp same(_a, _b, reason), do: {:error, reason}

  defp claim(request, nonce) do
    case Nonces.claim("req:" <> request.uuid, nonce) do
      :ok -> :ok
      {:error, :replay} -> {:error, :replay}
    end
  end

  defp finish_exchange(request, public) do
    # Account deletion locks the organisation before retiring its approvals.
    result =
      Orgs.with_lock(request.org_uuid, fn ->
        from(r in LinkRequest, where: r.uuid == ^request.uuid, lock: "FOR UPDATE")
        |> repo().one()
        |> exchange_step()
      end)

    case result do
      {:existing, link} ->
        reply(link, public)

      {:created, site, link} ->
        Events.broadcast(:site_created, %{org_uuid: site.org_uuid, site_uuid: site.uuid})
        reply(link, public)

      {:error, reason} ->
        error(reason)
    end
  end

  # An exchanged request answers with the link it made (a resent exchange); an expired one,
  # or one whose link was since deleted, is gone.
  defp exchange_step(%LinkRequest{status: "exchanged", link_uuid: link_uuid})
       when is_binary(link_uuid) do
    case repo().get(SiteLink, link_uuid) do
      %SiteLink{} = link -> {:existing, link}
      nil -> {:error, :expired}
    end
  end

  defp exchange_step(%LinkRequest{status: "exchanged"}), do: {:error, :expired}

  # Deleted by the expiry sweep between the lookup and the lock.
  defp exchange_step(nil), do: {:error, :expired}

  defp exchange_step(%LinkRequest{} = request) do
    if DateTime.compare(request.expires_at, now()) == :lt,
      do: {:error, :expired},
      else: create_site_and_link(request)
  end

  defp create_site_and_link(request) do
    {:ok, key} = Crypto.decode_public_key(request.public_key)

    site =
      repo().insert!(%Site{
        org_uuid: request.org_uuid,
        name: request.name || request.site_url,
        url: request.site_url,
        status: "pending",
        created_via: "admin_link"
      })

    link =
      repo().insert!(%SiteLink{
        site_uuid: site.uuid,
        public_key: request.public_key,
        key_id: Crypto.key_id(key),
        bound_url: request.site_url,
        status: "pending"
      })

    repo().update_all(from(r in LinkRequest, where: r.uuid == ^request.uuid),
      set: [status: "exchanged", link_uuid: link.uuid, updated_at: now()]
    )

    {:created, site, link}
  end

  defp reply(%SiteLink{} = link, public) do
    site = repo().get!(Site, link.site_uuid)
    org = repo().get!(Org, site.org_uuid)

    {200,
     %{
       "status" => "ok",
       "site_id" => site.uuid,
       "link_id" => link.uuid,
       "console_public_key" => public,
       "console_name" => Identity.console_name(),
       "org_name" => org.name
     }}
  end

  @doc false
  def error(reason) do
    status =
      case reason do
        :bad_signature -> 401
        :replay -> 409
        :unknown_code -> 404
        :expired -> 410
        :encryption_unavailable -> 503
        :rate_limited -> 429
        _ -> 422
      end

    {status, %{"status" => "error", "reason" => Atom.to_string(reason)}}
  end

  @doc """
  Deletes links still `pending` 10 minutes after they were created (the admin never
  confirmed), with their sites, approved codes past their expiry, and exchanged
  requests after a day (kept that long so a resent exchange gets the same answer). Conditional on the
  rows still being pending, so a link activated meanwhile is kept.
  """
  @spec expire_pending() :: %{links: non_neg_integer(), requests: non_neg_integer()}
  def expire_pending do
    cutoff = DateTime.add(now(), -@pending_ttl)

    {sites, _} =
      repo().delete_all(
        from(s in Site,
          as: :site,
          where: s.status == "pending" and s.inserted_at < ^cutoff,
          where:
            not exists(
              from(l in SiteLink,
                where: l.site_uuid == parent_as(:site).uuid and l.status != "pending"
              )
            )
        )
      )

    # An approval stays an hour after it was made, used or not: the
    # `approvals_per_hour/0` limit counts these rows, so deleting a code once it
    # expired (two minutes) would let a person approve 30 more every few minutes.
    {requests, _} =
      repo().delete_all(
        from(r in LinkRequest,
          where:
            (r.status == "approved" and r.expires_at < ^now() and
               r.inserted_at < ^DateTime.add(now(), -3600)) or
              (r.status == "exchanged" and r.inserted_at < ^DateTime.add(now(), -86_400))
        )
      )

    %{links: sites, requests: requests}
  end

  defp now, do: DateTime.utc_now() |> DateTime.truncate(:second)
  defp repo, do: PhoenixKit.RepoHelper.repo()
end
