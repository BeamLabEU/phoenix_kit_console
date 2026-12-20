defmodule PhoenixKitConsole.Sites do
  @moduledoc """
  Sites and their links as people see them: lists, the state shown on a badge, and what an
  organisation's owner can do (revoke a link, accept an installation that came back).

  Unlinking keeps the site as a **tombstone** (`unlinked`, `unlinked_at`): access stops at
  once and a minimal record stays for whatever references it later (billing, backups).
  """

  import Ecto.Query

  alias PhoenixKitConsole.{Authz, CheckIns, Events}
  alias PhoenixKitConsole.Schemas.{Site, SiteLink}

  @doc "Number of sites in the organisation, excluding unlinked sites."
  @spec count_linked(String.t()) :: non_neg_integer()
  def count_linked(org_uuid) do
    repo().aggregate(
      from(s in Site, where: s.org_uuid == ^org_uuid and s.status != "unlinked"),
      :count
    )
  end

  defp newest_links, do: from(l in SiteLink, order_by: [desc: l.inserted_at, desc: l.uuid])

  @doc "The sites of an organisation with their current link, newest first."
  @spec list_sites(String.t()) :: [Site.t()]
  def list_sites(org_uuid) do
    from(s in Site,
      where: s.org_uuid == ^org_uuid,
      order_by: [asc: s.status == "unlinked", desc: s.inserted_at],
      preload: [links: ^newest_links()]
    )
    |> repo().all()
  end

  @doc """
  Every site `user` sees, across their organisations: `[%{site, org, role}]`, by
  organisation, then by the name shown (`display_name/1`), then by age, so the order
  never changes between reads. Unlinked sites are left out unless `unlinked: true`.
  """
  @spec list_for_user(%{uuid: String.t()} | nil, keyword()) :: [map()]
  def list_for_user(user, opts \\ [])

  def list_for_user(%{uuid: user_uuid}, opts) do
    query =
      from([s, o] in visible_sites(user_uuid),
        order_by: [desc: o.type == "personal", asc: o.name, asc: o.uuid]
      )

    query =
      if Keyword.get(opts, :unlinked, false),
        do: query,
        else: where(query, [s], s.status != "unlinked")

    # Within an organisation, by the name people see (two sites still called PhoenixKit
    # show their addresses), then by when they were added: the same order every time.
    query
    |> repo().all()
    |> Enum.chunk_by(& &1.org.uuid)
    |> Enum.flat_map(fn rows ->
      Enum.sort_by(rows, fn %{site: site} ->
        {String.downcase(display_name(site)), DateTime.to_unix(site.inserted_at), site.uuid}
      end)
    end)
  end

  def list_for_user(_user, _opts), do: []

  @doc "A site and the user's current membership, or nil if it is outside their console."
  @spec get_for_user(map() | nil, String.t()) :: map() | nil
  def get_for_user(%{uuid: user_uuid}, site_uuid) do
    case Ecto.UUID.cast(site_uuid) do
      {:ok, uuid} -> repo().one(from(s in visible_sites(user_uuid), where: s.uuid == ^uuid))
      :error -> nil
    end
  end

  def get_for_user(_user, _site_uuid), do: nil

  defp visible_sites(user_uuid) do
    from(s in Site,
      join: o in assoc(s, :org),
      join: m in PhoenixKitConsole.Schemas.Membership,
      on: m.org_uuid == o.uuid and m.user_uuid == ^user_uuid,
      where: is_nil(o.deleted_at),
      preload: [links: ^newest_links()],
      select: %{site: s, org: o, role: m.role}
    )
  end

  @doc """
  The name to show for a site: its own (the project title it reports), or its address
  without the scheme while it still has PhoenixKit's default name, so two sites that never
  set a title can be told apart.
  """
  @spec display_name(Site.t() | map()) :: String.t()
  def display_name(%{name: name, url: url}) do
    if name in [nil, "", "PhoenixKit"], do: short_url(url) || name || "", else: name
  end

  defp short_url(url) when is_binary(url) do
    case URI.parse(url) do
      %URI{host: host, port: port, scheme: scheme} when is_binary(host) ->
        if port in [nil, 80, 443] or URI.default_port(scheme) == port,
          do: host,
          else: "#{host}:#{port}"

      _ ->
        nil
    end
  end

  defp short_url(_), do: nil

  @doc "A site of an organisation, with its links, or nil."
  @spec get_site(String.t(), String.t()) :: Site.t() | nil
  def get_site(org_uuid, uuid) do
    with {:ok, uuid} <- Ecto.UUID.cast(uuid),
         %Site{} = site <-
           repo().one(
             from(s in Site,
               where: s.uuid == ^uuid and s.org_uuid == ^org_uuid,
               preload: [links: ^newest_links()]
             )
           ) do
      site
    else
      _ -> nil
    end
  end

  @doc "The link that speaks for a site now: the newest one."
  @spec current_link(Site.t()) :: SiteLink.t() | nil
  def current_link(%Site{links: links}) when is_list(links), do: List.first(links)
  def current_link(_), do: nil

  @doc """
  What a site's badge says: `:online` (checked in within three delays), `:stale`, `:pending`,
  `:forked`, `:quarantined`, `:revoked`, `:unlinked`.
  """
  @spec state(Site.t()) :: atom()
  def state(%Site{status: "unlinked"}), do: :unlinked

  def state(%Site{} = site) do
    case current_link(site) do
      nil -> :pending
      %SiteLink{status: "pending"} -> :pending
      %SiteLink{status: "forked"} -> :forked
      %SiteLink{status: "quarantined"} -> :quarantined
      %SiteLink{status: "revoked"} -> :revoked
      %SiteLink{} = link -> if online?(link), do: :online, else: :stale
    end
  end

  defp online?(%SiteLink{last_check_in_at: nil}), do: false

  defp online?(%SiteLink{last_check_in_at: at, last_delay: delay}),
    do: DateTime.diff(now(), at) <= 3 * (delay || CheckIns.default_delay())

  @doc "Revokes a site's current link (owner). The site's next check-in is told so."
  @spec revoke(Site.t(), map()) :: :ok | {:error, atom()}
  def revoke(%Site{} = site, actor) do
    if Authz.can?(actor, :manage_sites, site) do
      unlink_site(site.uuid, :owner)
      :ok
    else
      {:error, :forbidden}
    end
  end

  @doc """
  Accepts the installation that came back to a quarantined link (owner): its next check-in,
  which presents the token it already sent, becomes the head again.
  """
  @spec accept_installation(Site.t(), map()) :: :ok | {:error, atom()}
  def accept_installation(%Site{} = site, actor) do
    with true <- Authz.can?(actor, :manage_sites, site) || {:error, :forbidden},
         %SiteLink{status: "quarantined", candidate_presented_hash: candidate} = link
         when is_binary(candidate) <- current_link(site) || {:error, :not_quarantined} do
      {count, _} =
        repo().update_all(
          from(l in SiteLink,
            where: l.uuid == ^link.uuid and l.status == "quarantined",
            where: l.candidate_presented_hash == ^candidate
          ),
          set: [accepted_presented_hash: candidate, updated_at: now()]
        )

      if count == 1, do: :ok, else: {:error, :changed}
    else
      %SiteLink{} -> {:error, :not_quarantined}
      {:error, reason} -> {:error, reason}
      _ -> {:error, :not_quarantined}
    end
  end

  @doc """
  Revokes every link of a site and marks it unlinked (a tombstone). `by` is `:owner` or
  `:site` (the site said it forgot the link).
  """
  @spec unlink_site(String.t(), :owner | :site) :: :ok
  def unlink_site(site_uuid, by) do
    {:ok, site} =
      repo().transaction(fn ->
        repo().update_all(
          from(l in SiteLink, where: l.site_uuid == ^site_uuid and l.status != "revoked"),
          set: [status: "revoked", revoked_at: now(), updated_at: now()]
        )

        repo().update_all(from(s in Site, where: s.uuid == ^site_uuid),
          set: [status: "unlinked", unlinked_at: now(), updated_at: now()]
        )

        # Unlinked: what the site shared goes at once (the plan's 30-day ceiling is met
        # trivially); the site row stays as a tombstone.
        PhoenixKitConsole.Snapshots.delete_for_site(site_uuid)

        repo().get(Site, site_uuid)
      end)

    if site do
      payload = %{org_uuid: site.org_uuid, site_uuid: site.uuid, by: by}
      Events.broadcast(:link_revoked, payload)
      Events.broadcast(:site_unlinked, payload)
    end

    :ok
  end

  defp now, do: DateTime.utc_now() |> DateTime.truncate(:second)
  defp repo, do: PhoenixKit.RepoHelper.repo()
end
