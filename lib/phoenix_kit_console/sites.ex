defmodule PhoenixKitConsole.Sites do
  @moduledoc """
  Sites and their links as people see them: lists, the state shown on a badge, and what an
  organisation's owner can do (revoke a link, accept an installation that came back).

  Unlinking keeps the site as a **tombstone** (`unlinked`, `unlinked_at`): access stops at
  once and a minimal record stays for whatever references it later (billing, backups).
  """

  import Ecto.Query

  alias PhoenixKitConsole.{Authz, CheckIns, Events, Orgs, TeamNotices}
  alias PhoenixKitConsole.Crypto
  alias PhoenixKitConsole.Schemas.{Site, SiteLink}

  @doc "Number of sites in the organisation, excluding unlinked sites."
  @spec count_linked(String.t()) :: non_neg_integer()
  def count_linked(org_uuid) do
    repo().aggregate(
      from(s in Site, where: s.org_uuid == ^org_uuid and s.status != "unlinked"),
      :count
    )
  end

  # Only the newest link of each site: it is the one that speaks for it (`current_link/1`),
  # and a site's older links (revoked, or replaced on key rotation) would otherwise be loaded
  # on every list, tick and sidebar render. `distinct` is `DISTINCT ON (site_uuid)`; Ecto puts
  # `site_uuid` first in the ordering.
  defp newest_links do
    from(l in SiteLink, distinct: l.site_uuid, order_by: [desc: l.inserted_at, desc: l.uuid])
  end

  @doc """
  The sites of an organisation with their current link, newest first. Checks no right: for
  a caller that already holds the organisation through someone's membership (team
  notices); a page lists through `list_for_user/2`.
  """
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

  @doc """
  An organisation's unlinked sites (revoked here, or forgotten by the site), the most
  recently unlinked first, at most `limit`, and how many there are in all: `{sites, total}`.
  Read-only history; nothing prunes these tombstones, so the list is bounded. Checks no
  right, like `list_sites/1`: reach it with an organisation from the person's memberships.
  """
  @spec list_unlinked(String.t(), pos_integer()) :: {[Site.t()], non_neg_integer()}
  def list_unlinked(org_uuid, limit \\ 20),
    do: Map.fetch!(list_unlinked_by_org([org_uuid], limit), org_uuid)

  @doc """
  `list_unlinked/2` for several organisations in one query: a map from each organisation id
  to its `{sites, total}` (`{[], 0}` for one without unlinked sites). The console's landing
  page reloads up to twice a second while a site streams; one query per organisation made
  that a query per organisation per reload. Checks no right, like `list_unlinked/2`.
  """
  @spec list_unlinked_by_org([String.t()], pos_integer()) ::
          %{String.t() => {[Site.t()], non_neg_integer()}}
  def list_unlinked_by_org(org_uuids, limit \\ 20)
  def list_unlinked_by_org([], _limit), do: %{}

  def list_unlinked_by_org(org_uuids, limit) when is_list(org_uuids) do
    ranked =
      from(s in Site,
        where: s.org_uuid in ^org_uuids and s.status == "unlinked",
        windows: [
          newest: [
            partition_by: s.org_uuid,
            order_by: [desc_nulls_last: s.unlinked_at, desc: s.uuid]
          ],
          all: [partition_by: s.org_uuid]
        ],
        select: %{
          uuid: s.uuid,
          rank: over(row_number(), :newest),
          total: over(count(s.uuid), :all)
        }
      )

    rows =
      from(s in Site,
        join: r in subquery(ranked),
        on: r.uuid == s.uuid,
        where: r.rank <= ^limit,
        order_by: [asc: s.org_uuid, asc: r.rank],
        select: {s, r.total}
      )
      |> repo().all()

    found =
      rows
      |> Enum.group_by(fn {site, _} -> site.org_uuid end)
      |> Map.new(fn {org, [{_, total} | _] = list} ->
        {org, {Enum.map(list, &elem(&1, 0)), total}}
      end)

    Map.new(org_uuids, &{&1, Map.get(found, &1, {[], 0})})
  end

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
        # Only the scheme's own default port is hidden: http://host:443 is not https.
        if is_nil(port) or URI.default_port(scheme) == port,
          do: host,
          else: "#{host}:#{port}"

      _ ->
        nil
    end
  end

  defp short_url(_), do: nil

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
    # The right is checked under the organisation's lock, which every team change takes: an
    # owner demoted a moment ago can't finish a revoke they had started.
    result =
      Orgs.with_lock(site.org_uuid, fn ->
        cond do
          not Authz.can?(actor, :manage_sites, site) -> {:error, :forbidden}
          # Already unlinked (a second click, another tab): its date and events stay as they are.
          unlinked?(site.uuid) -> {:ok, nil}
          true -> {:ok, revoke_links(site.uuid)}
        end
      end)

    with {:ok, unlinked} <- result do
      announce_unlinked(unlinked, :owner)
    end
  end

  defp unlinked?(site_uuid),
    do: repo().exists?(from(s in Site, where: s.uuid == ^site_uuid and s.status == "unlinked"))

  @doc """
  Accepts the installation that came back to a quarantined link (owner): its next check-in,
  which presents the token it already sent, becomes the head again.
  """
  @spec accept_installation(Site.t(), map()) :: :ok | {:error, atom()}
  def accept_installation(%Site{} = site, actor) do
    Orgs.with_lock(site.org_uuid, fn ->
      with true <- Authz.can?(actor, :manage_sites, site) || {:error, :forbidden},
           %SiteLink{status: "quarantined"} = link <-
             current_link(site) || {:error, :not_quarantined},
           {:ok, query, accepted} <- candidate(link),
           {1, _} <-
             repo().update_all(query, set: [accepted_presented_hash: accepted, updated_at: now()]) do
        :ok
      else
        {0, _} -> {:error, :changed}
        %SiteLink{} -> {:error, :not_quarantined}
        {:error, reason} -> {:error, reason}
      end
    end)
  end

  # The installation the page showed, still the one held: matched on what it presented, or,
  # for one restored from before its first acknowledged check-in (it presents no token), on
  # its next token. Either way the update finds nothing if another came back meanwhile.
  defp candidate(%SiteLink{candidate_presented_hash: presented} = link)
       when is_binary(presented) do
    {:ok,
     from(l in SiteLink,
       where: l.uuid == ^link.uuid and l.status == "quarantined",
       where: l.candidate_presented_hash == ^presented
     ), presented}
  end

  defp candidate(%SiteLink{candidate_presented_hash: nil, candidate_next_hash: next} = link)
       when is_binary(next) do
    {:ok,
     from(l in SiteLink,
       where: l.uuid == ^link.uuid and l.status == "quarantined",
       where: is_nil(l.candidate_presented_hash) and l.candidate_next_hash == ^next
     ), SiteLink.no_token()}
  end

  defp candidate(_link), do: {:error, :not_quarantined}

  @doc """
  A site's signed notice that it forgot `link`. `proof` is what the notice carried:
  `{:token, presented, next}` (the site's chain tokens, as in a check-in; a core that
  advertises `unlink_token` sends them) or `:tokenless` (an older core).

    * `forked` or `quarantined`: `{:held, status}`. A copy of the site's database (a
      staging clone, a restored backup) holds the same key, and the notice may come from
      the copy, not the site the owner keeps. The owner resolves those links.
    * revoked: `:ignored`: the site may have been linked again since, and that link isn't
      this key's to end.
    * the tokens don't continue the chain (`CheckIns.verdict/3` would not acknowledge
      them), or no tokens from a link whose site once advertised `unlink_token` (a
      downgrade, or a copy pretending to be older): `{:refused, site}`. The site stays
      linked and its owners are told.
    * otherwise the site is unlinked, but **what it shared is kept**: a fresh copy of the
      database holds the current token too, so the console can't tell it from the site the
      owner keeps. Its owners are told; one of them deletes the data on the site's page
      (`delete_shared/2`).

  The link is read again under the organisation's lock, the one revoking takes.
  """
  @spec unlink_by_site(SiteLink.t(), {:token, String.t(), String.t() | nil} | :tokenless) ::
          :ok | :ignored | {:held, String.t()} | {:refused, Site.t()}
  def unlink_by_site(%SiteLink{} = link, proof \\ :tokenless) do
    case repo().get(Site, link.site_uuid) do
      %Site{org_uuid: org_uuid} ->
        org_uuid |> Orgs.with_lock(fn -> unlink_locked(link, proof) end) |> announce_by_site()

      nil ->
        :ignored
    end
  end

  defp announce_by_site({:ok, site}) do
    announce_unlinked(site, :site)
    TeamNotices.site_unlinked(site, Orgs.owner_uuids(site.org_uuid))
    :ok
  end

  defp announce_by_site({:refused, site} = refused) do
    TeamNotices.unlink_refused(site, Orgs.owner_uuids(site.org_uuid))
    refused
  end

  defp announce_by_site(other), do: other

  defp unlink_locked(link, proof) do
    case repo().get(SiteLink, link.uuid) do
      %SiteLink{status: status} when status in ["forked", "quarantined"] ->
        {:held, status}

      %SiteLink{status: status} = current when status != "revoked" ->
        if unlink_proven?(current, proof),
          do: {:ok, revoke_links(link.site_uuid, keep_data: true)},
          else: {:refused, repo().get(Site, link.site_uuid)}

      _ ->
        :ignored
    end
  end

  # The tokens a check-in would be acknowledged with: the current head (`:rotate`), the
  # pair whose reply was lost (`:retry`), or a link not activated yet (`:activate`).
  defp unlink_proven?(link, {:token, presented, next}) do
    hp = if presented == "", do: nil, else: Crypto.hash(presented)
    hn = if is_binary(next), do: Crypto.hash(next)
    CheckIns.verdict(link, hp, hn) in [:rotate, :retry, :activate]
  end

  defp unlink_proven?(link, :tokenless), do: not unlink_token_seen?(link)

  @doc """
  Whether `link`'s site has ever advertised the `unlink_token` capability (its unlink
  notices carry its chain tokens). Remembered for good once seen (`CheckIns`), so a later
  notice without tokens is refused.
  """
  @spec unlink_token_seen?(SiteLink.t()) :: boolean()
  def unlink_token_seen?(%SiteLink{capabilities: caps}) do
    case Map.get(caps || %{}, "unlink_token") do
      n when is_integer(n) and n > 0 -> true
      _ -> false
    end
  end

  @doc """
  Revokes every link of a site and marks it unlinked (a tombstone). `by` is `:owner`
  (what the site shared is deleted with it) or `:site` (the site said it forgot the link:
  what it shared is kept until an owner deletes it, `delete_shared/2`).
  """
  @spec unlink_site(String.t(), :owner | :site) :: :ok
  def unlink_site(site_uuid, by) do
    {:ok, site} =
      repo().transaction(fn -> revoke_links(site_uuid, keep_data: by == :site) end)

    announce_unlinked(site, by)
  end

  @doc """
  Whether an unlinked site still has what it shared (snapshots, history or notices), kept
  because the site unlinked itself.
  """
  @spec shared_data?(String.t()) :: boolean()
  def shared_data?(site_uuid) do
    repo().exists?(
      from(s in PhoenixKitConsole.Schemas.Snapshot, where: s.site_uuid == ^site_uuid)
    ) or
      repo().exists?(
        from(h in PhoenixKitConsole.Schemas.HistoryPoint, where: h.site_uuid == ^site_uuid)
      ) or
      repo().exists?(
        from(e in PhoenixKitConsole.Schemas.NoticeEvent, where: e.site_uuid == ^site_uuid)
      )
  end

  @doc """
  Deletes what an **unlinked** site shared (its snapshots, history and notices), at an owner's
  request: a site that unlinks itself leaves them in place. `{:error, :forbidden}` for
  anyone but an owner, `{:error, :not_unlinked}` while the site is still linked (revoke it
  first).
  """
  @spec delete_shared(Site.t(), map()) :: :ok | {:error, atom()}
  def delete_shared(%Site{} = site, actor) do
    result =
      Orgs.with_lock(site.org_uuid, fn ->
        cond do
          not Authz.can?(actor, :manage_sites, site) -> {:error, :forbidden}
          not unlinked?(site.uuid) -> {:error, :not_unlinked}
          true -> {:ok, PhoenixKitConsole.Snapshots.delete_for_site(site.uuid)}
        end
      end)

    with {:ok, _n} <- result do
      if org = Orgs.get_org(site.org_uuid),
        do:
          TeamNotices.recorded(org, "console.site_data_deleted", actor, %{
            "site_uuid" => site.uuid
          })

      Events.broadcast(:site_unlinked, %{
        org_uuid: site.org_uuid,
        site_uuid: site.uuid,
        by: :owner
      })

      :ok
    end
  end

  # Inside a transaction; the events go out only after it commits (`announce_unlinked/2`),
  # so a page that reloads on them sees the site unlinked. An owner's revoke deletes what
  # the site shared at once; `keep_data: true` (the site unlinked itself) leaves it.
  defp revoke_links(site_uuid, opts \\ []) do
    repo().update_all(
      from(l in SiteLink, where: l.site_uuid == ^site_uuid and l.status != "revoked"),
      set: [status: "revoked", revoked_at: now(), updated_at: now()]
    )

    repo().update_all(from(s in Site, where: s.uuid == ^site_uuid),
      set: [status: "unlinked", unlinked_at: now(), updated_at: now()]
    )

    if Keyword.get(opts, :keep_data, false),
      do: PhoenixKitConsole.Alerts.close_site(site_uuid, "unlinked"),
      else: PhoenixKitConsole.Snapshots.delete_for_site(site_uuid)

    repo().get(Site, site_uuid)
  end

  defp announce_unlinked(nil, _by), do: :ok

  defp announce_unlinked(%Site{} = site, by) do
    payload = %{org_uuid: site.org_uuid, site_uuid: site.uuid, by: by}
    Events.broadcast(:link_revoked, payload)
    Events.broadcast(:site_unlinked, payload)
    :ok
  end

  defp now, do: DateTime.utc_now() |> DateTime.truncate(:second)
  defp repo, do: PhoenixKit.RepoHelper.repo()
end
