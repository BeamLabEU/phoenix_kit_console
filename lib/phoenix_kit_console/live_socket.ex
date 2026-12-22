defmodule PhoenixKitConsole.LiveSocket do
  @moduledoc """
  One site's live socket, on the console (`WebSock`). Opened by
  `PhoenixKitConsole.Web.LiveSocketController` after the signed upgrade.

  * One socket per link: it connects with the site's fencing token, which must be newer
    than any seen before (the site takes a new one for every connection attempt); an older
    or equal token is refused, and a newer socket arriving tells this one (over PubSub, on every node) to
    close with code 4001, which the site does not retry.
  * Every 15 s it checks the viewer lease and tells the site `stream` (with the time left)
    or `idle`, and marks itself seen if the site was heard from in the last 45 s (any
    frame or ping; an idle site pings every 20 s), so a site gone silent stops showing as
    live. Pages that open meanwhile reach it at once through
    `{:want, ttl}`.
  * `{"type":"values","values":{…}}` from the site is stored like a check-in's items, only
    while this socket has told the site to stream, only for keys in the link's manifest, at
    most one frame a second of any kind (others are dropped before they are parsed); the
    organisation's open pages are told.
    Anything else is ignored.
  * `{:query, id, pid, key, params}` (from `Live.query/4`, over PubSub) is sent on to the
    site as `{"type":"query",…}`; its `{"type":"answer","id":id,…}` goes back to `pid` as
    `{:phoenix_kit_console_answer, id, result}`. Only answers to a question asked here are
    read (and before the one-frame-a-second limit, which they don't count against, though at
    most eight such frames are parsed per 15 s); at most four are waited for, each for 30 s.
  * The link stops being active (revoked, forked): closed with 4003.
  """
  @behaviour WebSock

  import Ecto.Query

  alias PhoenixKit.PubSub.Manager
  alias PhoenixKitConsole.{Events, Live, Snapshots}
  alias PhoenixKitConsole.Schemas.SiteLink

  @tick_ms 15_000
  @silent_ms 45_000
  @max_pending 4
  @answer_ms 30_000
  # Frames parsed as possible answers between two ticks.
  @answer_budget 8

  @impl true
  def init(%{link_uuid: uuid, fence: fence}) do
    with true <- PhoenixKitConsole.enabled?(),
         {:ok, link} <- active(repo().get(SiteLink, uuid)),
         :ok <- Live.connected(link, fence) do
      Manager.subscribe(Live.link_topic(uuid))
      Manager.broadcast(Live.link_topic(uuid), {:live_taken, fence, self()})
      # Report-only sites may never send a values frame. Pages can ask again now.
      broadcast(link)
      Process.send_after(self(), :tick, 0)

      {:ok,
       %{
         link_uuid: uuid,
         site_uuid: link.site_uuid,
         fence: fence,
         streaming?: false,
         last_values_at: nil,
         heard_at: System.monotonic_time(:millisecond),
         pending: %{},
         answer_budget: @answer_budget
       }}
    else
      false -> disabled(%{link_uuid: uuid, fence: fence})
      # Revoked, forked or gone: the same answer `current_link/2` gives later on.
      :inactive -> {:stop, :normal, {4003, "link not active"}, %{link_uuid: uuid, fence: fence}}
      :stale -> {:stop, :normal, {4001, "superseded"}, %{link_uuid: uuid, fence: fence}}
    end
  end

  defp active(%SiteLink{status: "active"} = link), do: {:ok, link}
  defp active(_link), do: :inactive

  @impl true
  def handle_in({raw, [opcode: :text]}, %{pending: pending, answer_budget: budget} = state)
      when map_size(pending) > 0 and budget > 0 do
    # Only a frame that can be an answer is parsed here, within a budget; anything else goes
    # through the one-frame-a-second limit as usual.
    {decoded, state} =
      if :binary.match(raw, ~s("answer")) != :nomatch,
        do: {Jason.decode(raw), %{state | answer_budget: budget - 1}},
        else: {nil, state}

    case decoded do
      {:ok, %{"type" => "answer", "id" => id} = answer} when is_map_key(pending, id) ->
        with {:ok, _link} <- current_link(state) do
          {pid, _at} = Map.fetch!(pending, id)
          send(pid, {:phoenix_kit_console_answer, id, answer_result(answer)})

          {:ok,
           %{
             state
             | pending: Map.delete(pending, id),
               heard_at: System.monotonic_time(:millisecond)
           }}
        end

      _ ->
        handle_values(raw, state)
    end
  end

  def handle_in({raw, [opcode: :text]}, state), do: handle_values(raw, state)

  def handle_in(_frame, state),
    do: {:ok, %{state | heard_at: System.monotonic_time(:millisecond)}}

  defp answer_result(%{"data" => %{} = data}), do: {:ok, data}
  defp answer_result(%{"error" => reason}) when is_binary(reason), do: {:error, reason}
  defp answer_result(_answer), do: {:error, "invalid"}

  defp handle_values(raw, state) do
    now = System.monotonic_time(:millisecond)
    on_time? = is_nil(state.last_values_at) or now - state.last_values_at >= 1_000
    # A frame inside the second is dropped unparsed; one on time starts the next second
    # whatever it turns out to be.
    state = %{
      state
      | heard_at: now,
        last_values_at: if(on_time?, do: now, else: state.last_values_at)
    }

    with true <- on_time?,
         true <- state.streaming?,
         {:ok, %{"type" => "values", "values" => %{} = values}} <- Jason.decode(raw) do
      store_values(state, values)
    else
      _ -> {:ok, state}
    end
  end

  # Take the same lock as check-ins and unlinking. The manifest, fence and active
  # status must stay current until the last snapshot has been written.
  defp store_values(state, values) do
    {:ok, result} =
      repo().transaction(fn ->
        with {:ok, link} <- current_link(state, lock: true) do
          items = values |> Map.reject(&tombstone?/1) |> declared(link)
          # History is written by check-ins only: a frame a second would be churn.
          Snapshots.store(link, %{"items" => items}, history: false)
          Live.seen(state.link_uuid, state.fence)
          {:ok, link}
        end
      end)

    with {:ok, link} <- result do
      broadcast(link)
      {:ok, state}
    end
  end

  defp current_link(state, opts \\ []) do
    if PhoenixKitConsole.enabled?(), do: fetch_link(state, opts), else: disabled(state)
  end

  # Core retries 1013. A 4xxx refusal would permanently stop this connection.
  defp disabled(state), do: {:stop, :normal, {1013, "console disabled"}, state}

  defp fetch_link(state, opts) do
    query = from(l in SiteLink, where: l.uuid == ^state.link_uuid)

    query =
      if opts[:lock],
        do: lock(query, "FOR UPDATE"),
        else: select(query, [l], struct(l, [:status, :live_fence]))

    case repo().one(query) do
      %SiteLink{status: "active", live_fence: fence} = link when fence == state.fence ->
        {:ok, link}

      %SiteLink{status: "active"} ->
        {:stop, :normal, {4001, "superseded"}, state}

      _ ->
        {:stop, :normal, {4003, "link not active"}, state}
    end
  end

  @impl true
  def handle_control(_frame, state),
    do: {:ok, %{state | heard_at: System.monotonic_time(:millisecond)}}

  @impl true
  def handle_info(:tick, state) do
    Process.send_after(self(), :tick, @tick_ms)

    state = %{
      state
      | pending: expire(state.pending, System.monotonic_time(:millisecond)),
        answer_budget: @answer_budget
    }

    with {:ok, _link} <- current_link(state) do
      if System.monotonic_time(:millisecond) - state.heard_at <= @silent_ms,
        do: Live.seen(state.link_uuid, state.fence)

      tell(state, Live.wanted?(state.site_uuid))
    end
  end

  def handle_info({:want, _ttl}, state) do
    with {:ok, _link} <- current_link(state), do: tell(state, true)
  end

  def handle_info({:query, id, pid, key, params}, state)
      when is_binary(id) and is_pid(pid) and is_binary(key) and is_map(params) do
    with {:ok, _link} <- current_link(state) do
      now = System.monotonic_time(:millisecond)
      pending = expire(state.pending, now)

      if map_size(pending) >= @max_pending do
        send(pid, {:phoenix_kit_console_answer, id, {:error, "busy"}})
        {:ok, %{state | pending: pending}}
      else
        frame = Jason.encode!(%{"type" => "query", "id" => id, "key" => key, "params" => params})
        {:push, {:text, frame}, %{state | pending: Map.put(pending, id, {pid, now})}}
      end
    end
  end

  def handle_info({:live_taken, fence, pid}, state) when pid != self() and fence >= state.fence,
    do: {:stop, :normal, {4001, "superseded"}, state}

  def handle_info(_msg, state), do: {:ok, state}

  @impl true
  def terminate(_reason, %{site_uuid: _} = state) do
    Live.closed(state.link_uuid, state.fence)
    broadcast(%{site_uuid: state.site_uuid})
    :ok
  rescue
    _ -> :ok
  end

  def terminate(_reason, _state), do: :ok

  # Questions unanswered for 30 s are forgotten (their asker gave up long before).
  defp expire(pending, now),
    do: Map.reject(pending, fn {_id, {_pid, at}} -> now - at > @answer_ms end)

  # Tells the site what to do now; resends `stream` each tick so the site's own stream
  # deadline keeps moving while someone looks.
  defp tell(state, true) do
    message = %{"type" => "stream", "ttl" => Live.lease_seconds()}
    {:push, {:text, Jason.encode!(message)}, %{state | streaming?: true}}
  end

  defp tell(%{streaming?: true} = state, false),
    do: {:push, {:text, ~s({"type":"idle"})}, %{state | streaming?: false}}

  defp tell(state, false), do: {:ok, state}

  # Only keys the site declared in its manifest (what its admin switched on).
  defp declared(values, %SiteLink{manifest: manifest}) do
    keys = for %{"key" => key} <- manifest || [], is_binary(key), do: key
    Map.take(values, keys)
  end

  defp tombstone?({_key, %{"tombstone" => true}}), do: true
  defp tombstone?(_), do: false

  defp broadcast(link) do
    case repo().get(PhoenixKitConsole.Schemas.Site, link.site_uuid) do
      %{org_uuid: org_uuid} ->
        Events.broadcast(:site_live, %{org_uuid: org_uuid, site_uuid: link.site_uuid})

      _ ->
        :ok
    end
  end

  defp repo, do: PhoenixKit.RepoHelper.repo()
end
