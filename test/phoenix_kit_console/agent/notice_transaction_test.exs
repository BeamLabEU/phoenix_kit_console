defmodule PhoenixKitConsole.Agent.NoticeTransactionTest do
  @moduledoc """
  `notify/2` inside the host's transaction when the last step, bringing the check-in
  forward, fails in the database: the host's transaction still commits.
  """
  use PhoenixKitConsole.DataCase, async: false

  import ExUnit.CaptureLog

  alias PhoenixKitConsole.Agent, as: ConsoleAgent
  alias PhoenixKitConsole.Agent.{CheckInWorker, Link, Notices}
  alias PhoenixKitConsole.Crypto

  setup do
    {pub, priv} = Crypto.generate_key_pair()

    link =
      repo().insert!(%Link{
        console_url: "https://console.example",
        status: "active",
        console_link_id: "l-#{System.unique_integer([:positive])}",
        public_key: Crypto.encode(pub),
        key_id: Crypto.key_id(pub),
        private_key: Crypto.encode(priv),
        bound_url: "https://site.example",
        chain_current: "t0",
        next_due_at: DateTime.utc_now() |> DateTime.add(3_600) |> DateTime.truncate(:second),
        settings: %{"notices" => true, "capabilities" => %{"items" => 1, "notices" => 1}}
      })

    repo().query!("""
    CREATE FUNCTION pg_temp.refuse() RETURNS trigger LANGUAGE plpgsql AS
    $$ BEGIN RAISE EXCEPTION 'refused by the test'; END $$
    """)

    %{link: link}
  end

  test "the check-in can't be brought forward: the host's write commits", %{link: link} do
    repo().query!("""
    CREATE TRIGGER refuse BEFORE UPDATE OF next_due_at ON phoenix_kit_console_agent_links
    FOR EACH ROW EXECUTE FUNCTION pg_temp.refuse()
    """)

    assert_host_commits(link)
  end

  test "the check-in's job can't be moved: the host's write commits", %{link: link} do
    {:ok, _job} = CheckInWorker.schedule(link)

    repo().query!("""
    CREATE TRIGGER refuse BEFORE INSERT OR UPDATE ON oban_jobs
    FOR EACH ROW EXECUTE FUNCTION pg_temp.refuse()
    """)

    assert_host_commits(link)
  end

  # Moved there, its row would stay locked until the host commits, and Oban's stager, which
  # updates every due job at once, would wait for it.
  test "the waiting job isn't touched inside the host's transaction", %{link: link} do
    {:ok, job} = CheckInWorker.schedule(link)

    assert {:ok, :ok} =
             repo().transaction(fn ->
               ConsoleAgent.notify("boiler.off", title: "The boiler is off")
             end)

    due = repo().get!(Link, link.uuid).next_due_at
    assert DateTime.diff(due, DateTime.utc_now()) < 60
    assert repo().get!(Oban.Job, job.id).scheduled_at == job.scheduled_at
  end

  test "a check-in that raises is a failure with its back-off, not a loop", %{link: link} do
    due_now(link)

    repo().query!("""
    CREATE TRIGGER refuse BEFORE UPDATE OF chain_next ON phoenix_kit_console_agent_links
    FOR EACH ROW EXECUTE FUNCTION pg_temp.refuse()
    """)

    capture_log(fn -> assert :ok = perform(link) end)

    link = repo().get!(Link, link.uuid)
    assert %{failures: 1, last_error: "crashed", lease_until: nil} = link
    assert DateTime.diff(link.next_due_at, DateTime.utc_now()) >= 28
    assert [%{state: "scheduled"}] = repo().all(Oban.Job)
  end

  test "a lease that can't be taken snoozes the job past the lease", %{link: link} do
    due_now(link)

    repo().query!("""
    CREATE TRIGGER refuse BEFORE UPDATE OF lease_until ON phoenix_kit_console_agent_links
    FOR EACH ROW EXECUTE FUNCTION pg_temp.refuse()
    """)

    capture_log(fn -> assert {:snooze, 65} = perform(link) end)
  end

  defp perform(link), do: CheckInWorker.perform(%Oban.Job{args: %{"link_uuid" => link.uuid}})

  defp due_now(link),
    do: repo().update!(Ecto.Changeset.change(link, next_due_at: ConsoleAgent.now()))

  # The notice itself is kept: it goes with the next ordinary check-in.
  defp assert_host_commits(link) do
    capture_log(fn ->
      assert {:ok, :ok} =
               repo().transaction(fn ->
                 repo().query!("CREATE TEMP TABLE host_write (n int)")
                 answer = ConsoleAgent.notify("boiler.off", title: "The boiler is off")
                 repo().query!("INSERT INTO host_write VALUES (1)")
                 answer
               end)
    end)

    assert %{rows: [[1]]} = repo().query!("SELECT count(*) FROM host_write")
    assert [%{"key" => "boiler.off"}] = Notices.waiting(repo().get!(Link, link.uuid))
  end

  defp repo, do: PhoenixKit.RepoHelper.repo()
end
