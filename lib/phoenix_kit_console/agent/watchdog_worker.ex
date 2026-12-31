defmodule PhoenixKitConsole.Agent.WatchdogWorker do
  @moduledoc """
  Cron, every 15 minutes: finds active links whose check-ins stopped and starts them again.

  A link is overdue when its `next_due_at` is more than 75 minutes past (above the longest
  delay a console may ask for, 1 h) and no check-in job waits for it, or when its lease ran
  out long ago (a check-in that died mid-way). The scheduling is idempotent
  (`CheckInWorker.schedule/1` is unique per link), so a watchdog running beside a healthy
  schedule does nothing.

  It also takes over the check-ins core 3.13 scheduled before the site side moved to this
  package: waiting jobs of core's `PhoenixKit.ConsoleAgent.CheckInWorker` (which no longer
  exists) are renamed to this package's worker, keeping their time, and a due link with no
  job at all (core's job ran and was discarded before the first watchdog) is scheduled now.
  So a linked site checks in again within 15 minutes of the upgrade.
  """
  # The states are written out, without `:suspended`: an Oban schema older than version 14
  # has no such state, and every insert would fail there.
  use Oban.Worker,
    queue: :default,
    max_attempts: 1,
    unique: [
      period: 600,
      states: [:available, :scheduled, :executing, :retryable, :completed]
    ]

  import Ecto.Query

  alias PhoenixKitConsole.Agent, as: ConsoleAgent
  alias PhoenixKitConsole.Agent.{CheckInWorker, Link}

  @overdue_seconds 75 * 60
  @core_worker "PhoenixKit.ConsoleAgent.CheckInWorker"

  @impl Oban.Worker
  def perform(_job) do
    take_over_core_jobs()
    now = ConsoleAgent.now()

    Link
    |> needs_restart(now)
    |> ConsoleAgent.repo().all()
    |> Enum.each(&restart(&1, now))

    schedule_unscheduled(now)
    :ok
  end

  # An active link that is due and has no check-in job at all (one of core 3.13's, discarded
  # because its worker is gone, or one lost otherwise) is scheduled now, rather than after
  # the overdue wait. `CheckInWorker.schedule/1` is unique per link, and the lease keeps a
  # second job from checking in twice.
  defp schedule_unscheduled(now) do
    waiting =
      Oban.config()
      |> Oban.Repo.all(
        from(j in Oban.Job,
          where: j.worker == ^inspect(CheckInWorker),
          where: j.state in ["available", "scheduled", "executing", "retryable"],
          select: fragment("?->>'link_uuid'", j.args)
        )
      )
      |> MapSet.new()

    from(l in Link,
      where: l.status == "active" and l.next_due_at <= ^now,
      where: is_nil(l.lease_until) or l.lease_until < ^now
    )
    |> ConsoleAgent.repo().all()
    |> Enum.reject(&MapSet.member?(waiting, &1.uuid))
    |> Enum.each(&CheckInWorker.schedule(%{&1 | next_due_at: now}))
  rescue
    _ -> :ok
  catch
    _kind, _reason -> :ok
  end

  @doc false
  # Waiting check-ins core 3.13 scheduled, renamed to this package's worker (same args,
  # `%{"link_uuid" => uuid}`). A link that already has one of this package's jobs (paused
  # and resumed since the upgrade) keeps only that one: its core job is left, and Oban
  # discards it because the worker is gone. Best effort: a failure leaves them to the
  # overdue restart.
  def take_over_core_jobs do
    conf = Oban.config()

    ours =
      from(o in Oban.Job,
        where: o.worker == ^inspect(CheckInWorker),
        where: o.state in ["available", "scheduled", "executing", "retryable"],
        where:
          fragment("?->>'link_uuid'", o.args) == fragment("?->>'link_uuid'", parent_as(:job).args)
      )

    query =
      from(j in Oban.Job,
        as: :job,
        where: j.worker == @core_worker,
        where: j.state in ["available", "scheduled", "retryable"],
        where: not exists(ours)
      )

    {count, _} =
      Oban.Repo.update_all(conf, query, set: [worker: inspect(CheckInWorker), attempt: 0])

    count
  rescue
    _ -> 0
  catch
    _kind, _reason -> 0
  end

  # Checked again in the write: a check-in that started or finished since the read keeps its
  # lease and schedule.
  defp restart(link, now) do
    query = from(l in Link, where: l.uuid == ^link.uuid) |> needs_restart(now)

    case ConsoleAgent.repo().update_all(query, set: [lease_until: nil, next_due_at: now]) do
      {1, _} -> CheckInWorker.schedule(%{link | next_due_at: now})
      _ -> :ok
    end
  end

  # Active and either overdue but not leased now (a late job that just took the lease is
  # running), or leased 10 minutes past the lease's end: a check-in that died mid-way (its node
  # was killed after recording the check-in, before scheduling the next).
  defp needs_restart(query, now) do
    overdue = DateTime.add(now, -@overdue_seconds)
    stuck = DateTime.add(now, -600)

    from(l in query,
      where: l.status == "active",
      where:
        ((is_nil(l.next_due_at) or l.next_due_at < ^overdue) and
           (is_nil(l.lease_until) or l.lease_until < ^now)) or
          (not is_nil(l.lease_until) and l.lease_until < ^stuck)
    )
  end
end
