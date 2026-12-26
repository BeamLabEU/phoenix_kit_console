defmodule PhoenixKitConsole.AlertsTest do
  @moduledoc """
  Alerts: what the manifest arms, the state machine, the payload step, the notices (who,
  how many, in what words), the console's own alerts and what deletes an alert.
  """
  use PhoenixKitConsole.DataCase, async: false
  use Oban.Testing, repo: PhoenixKitConsole.Test.Repo

  import ExUnit.CaptureLog
  import PhoenixKitConsole.ProtocolHelpers

  alias PhoenixKit.Activity.Entry
  alias PhoenixKit.ConsoleAgent.Items
  alias PhoenixKitConsole.{AlertNotifyWorker, Alerts, Orgs, Sites, Snapshots}
  alias PhoenixKitConsole.Schemas.{Alert, Site, SiteLink}

  @sign_in %{
    "key" => "app.shelly_sign_in",
    "kind" => "status",
    "title" => "Shelly sign-in",
    "sensitivity" => "ops",
    "source" => "app",
    "every" => "check_in",
    "notify" => "error"
  }
  @devices %{
    "key" => "app.devices_online",
    "kind" => "stat",
    "title" => "Devices online",
    "sensitivity" => "ops",
    "source" => "app",
    "notify" => "warning"
  }

  defp status(state, opts \\ []) do
    base = %{
      "kind" => "status",
      "v" => 1,
      "data" => %{"state" => state, "text" => Keyword.get(opts, :text, "Expired since 14:25")},
      "attention" => state,
      "at" => 1_765_000_000
    }

    if opts[:error], do: Map.put(base, "error", "timeout"), else: base
  end

  defp manifest(entries \\ [@sign_in, @devices]), do: entries

  # A check-in carrying `items`, with the manifest (sent when `send_manifest`).
  defp check(s, items, manifest \\ manifest()) do
    next = token()
    hash = Items.manifest_hash(manifest)

    {200, %{"status" => "ok"} = reply} =
      check_in(s.link_id, s.keys, s.token, next,
        extra: %{"items" => items, "manifest" => manifest, "manifest_hash" => hash}
      )

    {%{s | token: next}, reply}
  end

  defp alert(s, key \\ "app.shelly_sign_in"),
    do: Repo.get_by(Alert, site_uuid: s.site_id, alert_key: key)

  defp jobs, do: all_enqueued(worker: AlertNotifyWorker)

  defp team(s) do
    team = Repo.update!(change(s.org, type: "team"))
    operator = user_fixture()
    viewer = user_fixture()
    {:ok, _} = Orgs.add_member(team, operator.email, "operator", s.user)
    {:ok, _} = Orgs.add_member(team, viewer.email, "viewer", s.user)
    %{org: team, operator: operator, viewer: viewer}
  end

  defp notices(action \\ nil) do
    query = from(e in Entry, where: e.module == "console" and e.resource_type == "console_site")
    query = if action, do: where(query, [e], e.action == ^action), else: query
    Repo.all(query)
  end

  defp fire(s) do
    {s, _} = check(s, %{"app.shelly_sign_in" => status("error")})
    {s, _} = check(s, %{"app.shelly_sign_in" => status("error")})
    s
  end

  describe "the manifest" do
    test "notify is kept on what may alert, and dropped elsewhere without refusing the manifest" do
      s = linked_site()

      entries = [
        @sign_in,
        Map.merge(@devices, %{"notify" => "loud"}),
        %{"key" => "app.users", "kind" => "table", "personal_data" => true, "notify" => "error"},
        %{"key" => "app.hourly", "kind" => "stat", "every" => "hourly", "notify" => "error"},
        %{"key" => "app.report", "kind" => "report", "notify" => "error"}
      ]

      {_s, reply} = check(s, %{}, entries)
      refute Map.has_key?(reply, "refused")
      assert reply["capabilities"]["alerts"] == 1

      manifest = Repo.get!(SiteLink, s.link_id).manifest
      by_key = Map.new(manifest, &{&1["key"], &1})
      assert by_key["app.shelly_sign_in"]["notify"] == "error"
      refute Map.has_key?(by_key["app.devices_online"], "notify")
      refute Map.has_key?(by_key["app.users"], "notify")
      refute Map.has_key?(by_key["app.hourly"], "notify")
      refute Map.has_key?(by_key["app.report"], "notify")

      assert %Alert{state: "ok", threshold: "error"} = alert(s)
      refute alert(s, "app.devices_online")
    end

    test "a key too long for its \"not reported\" row doesn't alert" do
      long = Map.put(@sign_in, "key", "app." <> String.duplicate("k", 137))
      assert Alerts.armed([long]) == %{}
      assert Alerts.armed([Map.put(long, "key", "app." <> String.duplicate("k", 136))]) != %{}
    end

    test "a title that cleans to nothing reads \"An item\", never the key" do
      s = linked_site()
      bare = Map.put(@sign_in, "title", "https://evil.example/x")
      {s, _} = check(s, %{"app.shelly_sign_in" => status("error")}, [bare])
      {_s, _} = check(s, %{"app.shelly_sign_in" => status("error")}, [bare])
      for job <- jobs(), do: :ok = perform_job(AlertNotifyWorker, job.args)
      [entry] = notices("console.alert_firing")
      assert entry.metadata["notification_text"] == "An item on Shop needs attention."
    end

    test "only the first ten notify items of a site alert, by priority then key" do
      s = linked_site()

      entries =
        for n <- 1..11 do
          %{
            "key" => "app.n#{String.pad_leading("#{n}", 2, "0")}",
            "kind" => "stat",
            "notify" => "error",
            "priority" => if(n == 11, do: "high", else: "normal")
          }
        end

      check(s, %{}, entries)
      armed = Alerts.armed(Repo.get!(SiteLink, s.link_id).manifest)
      assert map_size(armed) == 10
      assert Map.has_key?(armed, "app.n11")
      refute Map.has_key?(armed, "app.n10")
    end
  end

  describe "the state machine" do
    @now ~U[2026-12-24 14:25:00Z]

    defp at(min), do: DateTime.add(@now, min * 60)

    defp run(alert, readings) do
      Enum.reduce(readings, {alert, []}, fn {bad?, min}, {a, notices} ->
        {changes, notice} = Alerts.step(a, bad?, at(min))
        {struct(a, changes), if(notice, do: notices ++ [{notice, min}], else: notices)}
      end)
    end

    test "every row of the table" do
      ok = %Alert{state: "ok"}
      assert {%{state: "pending"}, nil} = Alerts.step(ok, true, @now)
      assert {%{bad_count: 0}, nil} = Alerts.step(ok, false, @now)

      pending = %Alert{state: "pending", bad_count: 1}
      assert {%{state: "firing", generation: 1}, "firing"} = Alerts.step(pending, true, @now)
      assert {%{state: "ok"}, nil} = Alerts.step(pending, false, @now)

      firing = %Alert{state: "firing", generation: 1, notified_generation: 1}
      assert {%{state: "firing"}, nil} = Alerts.step(firing, true, @now)
      assert {%{state: "resolving"}, nil} = Alerts.step(firing, false, @now)

      resolving = %Alert{state: "resolving", generation: 1, notified_generation: 1}
      assert {%{state: "firing"}, nil} = Alerts.step(resolving, true, @now)
      assert {%{state: "ok"}, "resolved"} = Alerts.step(resolving, false, @now)

      # "Resolved" only to people told it was firing.
      quiet = %Alert{state: "resolving", generation: 2, notified_generation: 1}
      assert {%{state: "ok"}, nil} = Alerts.step(quiet, false, @now)
    end

    test "fires after two bad readings and resolves after two good ones" do
      {a, notices} = run(%Alert{state: "ok"}, [{true, 0}, {true, 1}, {false, 2}, {false, 3}])
      assert a.state == "ok"
      assert notices == [{"firing", 1}, {"resolved", 3}]
    end

    test "flapping within the cooldown sends one opening notice, late if still firing" do
      readings = [
        {true, 0},
        {true, 1},
        {false, 2},
        {false, 3},
        # Opens again 5 minutes after its notice: held back.
        {true, 5},
        {true, 6},
        {false, 7},
        {false, 8},
        # And again: held back, until 15 minutes after the first notice.
        {true, 9},
        {true, 10},
        {true, 12},
        {true, 16}
      ]

      {_a, notices} = run(%Alert{state: "ok"}, readings)
      assert notices == [{"firing", 1}, {"resolved", 3}, {"firing", 16}]
    end
  end

  describe "keys in the console's namespace" do
    test "never alert, and their tombstone deletes nothing of the console's" do
      s = linked_site()
      squat = Map.put(@sign_in, "key", "console.unreported:app.x")
      {s, _} = check(s, %{}, [squat, @devices])
      refute alert(s, "console.unreported:app.x")

      assert Alerts.armed(Repo.get!(SiteLink, s.link_id).manifest) == %{
               "app.devices_online" => "warning"
             }

      old = DateTime.utc_now() |> DateTime.add(-3_600) |> DateTime.truncate(:second)

      Repo.update_all(from(l in SiteLink, where: l.uuid == ^s.link_id),
        set: [last_check_in_at: old]
      )

      :ok = Alerts.sweep(uptime: 100_000)
      assert alert(s, Alerts.stale_key())

      {_s, _} = check(s, %{"console.stale" => %{"tombstone" => true}}, [@devices])
      assert %Alert{state: "ok"} = alert(s, Alerts.stale_key())
    end
  end

  describe "the payload step" do
    test "two bad check-ins write one notice job; a resent check-in writes no other" do
      s = linked_site()
      {s, _} = check(s, %{"app.shelly_sign_in" => status("error")})
      assert jobs() == []
      assert alert(s).state == "pending"

      next = token()
      hash = Items.manifest_hash(manifest())

      extra = %{
        "items" => %{"app.shelly_sign_in" => status("error")},
        "manifest" => manifest(),
        "manifest_hash" => hash
      }

      {200, _} = check_in(s.link_id, s.keys, s.token, next, extra: extra)
      assert [%{args: %{"transition" => "firing", "generation" => 1}}] = jobs()
      assert alert(s).state == "firing"

      # The same pair again (the reply was lost): stored again, no new reading.
      {200, %{"ack" => true}} = check_in(s.link_id, s.keys, s.token, next, extra: extra)
      assert length(jobs()) == 1
      assert alert(s).bad_count == 2
    end

    test "a collector that failed is no observation" do
      s = linked_site()
      {s, _} = check(s, %{"app.shelly_sign_in" => status("error", error: true)})
      {_s, _} = check(s, %{"app.shelly_sign_in" => status("error", error: true)})
      assert %Alert{state: "ok", last_attempt_at: %DateTime{}} = alert(s)
      assert jobs() == []
    end

    test "a value too large to keep is no reading" do
      s = linked_site()
      big = Map.put(status("error"), "pad", String.duplicate("x", 70_000))
      {s, _} = check(s, %{"app.shelly_sign_in" => big})
      {_s, _} = check(s, %{"app.shelly_sign_in" => big})
      assert alert(s).state == "ok"
      assert jobs() == []
    end

    test "a warning reaches a warning alert but not an error one" do
      s = linked_site()
      warn = %{"kind" => "stat", "v" => 1, "data" => %{"value" => 3}, "attention" => "warning"}

      {s, _} =
        check(s, %{"app.devices_online" => warn, "app.shelly_sign_in" => status("warning")})

      {s, _} =
        check(s, %{"app.devices_online" => warn, "app.shelly_sign_in" => status("warning")})

      assert alert(s, "app.devices_online").state == "firing"
      assert alert(s).state == "ok"
    end

    test "a live socket frame counts for nothing" do
      s = linked_site()
      {s, _} = check(s, %{})
      link = Repo.get!(SiteLink, s.link_id)

      for _ <- 1..3 do
        Repo.transaction(fn ->
          Snapshots.store(link, %{"items" => %{"app.shelly_sign_in" => status("error")}},
            history: false
          )
        end)
      end

      assert alert(s).state == "ok"
    end

    test "a tombstone, a withdrawn item or an owner's revoke delete the alert, with no notice" do
      s = fire(linked_site())
      assert [_firing] = jobs()

      {s, _} = check(s, %{"app.shelly_sign_in" => %{"tombstone" => true}}, [@devices])
      refute alert(s)

      {s, _} = check(s, %{}, [@sign_in, @devices])
      assert alert(s)
      {s, _} = check(s, %{}, [@sign_in])
      refute alert(s, "app.devices_online")

      site = Repo.get!(Site, s.site_id)
      :ok = Alerts.set_muted(site, s.user, true)
      :ok = Sites.revoke(site, s.user)
      refute alert(s)
      refute Alerts.muted?(s.site_id, s.user.uuid)
      assert [_only_the_first] = jobs()
    end

    test "a site that unlinks itself keeps its alerts, closed" do
      s = fire(linked_site())
      Sites.unlink_site(s.site_id, :site)
      assert %Alert{state: "closed", close_reason: "unlinked"} = alert(s)
    end

    test "with the site's alerts off nothing moves, and what fired closes" do
      s = linked_site()
      {s, _} = check(s, %{"app.shelly_sign_in" => status("error")})
      site = Repo.get!(Site, s.site_id)
      assert {:error, :forbidden} = Alerts.set_enabled(site, user_fixture(), false)
      :ok = Alerts.set_enabled(site, s.user, false)
      {_s, _} = check(s, %{"app.shelly_sign_in" => status("error")})
      assert %Alert{state: "closed", close_reason: "disabled"} = alert(s)
      assert jobs() == []
    end

    test "an alert that fails to update doesn't cost the values" do
      s = linked_site()
      {s, _} = check(s, %{})
      Repo.query!("ALTER TABLE phoenix_kit_console_alerts RENAME COLUMN bad_count TO bc")

      log =
        capture_log(fn ->
          {_s, reply} = check(s, %{"app.shelly_sign_in" => status("error")})
          refute Map.has_key?(reply, "deferred")
        end)

      assert log =~ "updating alerts failed"
      assert [%{item_key: "app.shelly_sign_in"}] = Snapshots.for_site(s.site_id)
    end
  end

  describe "notices" do
    test "owners and operators get one each, viewers and muted people none, with no actor" do
      s = linked_site()
      t = team(s)
      muted = user_fixture()
      {:ok, _} = Orgs.add_member(t.org, muted.email, "operator", s.user)
      :ok = Alerts.set_muted(Repo.get!(Site, s.site_id), muted, true)

      s = fire(s)
      assert [job] = jobs()
      assert :ok = perform_job(AlertNotifyWorker, job.args)

      sent = notices("console.alert_firing")

      assert Enum.sort(Enum.map(sent, & &1.target_uuid)) ==
               Enum.sort([s.user.uuid, t.operator.uuid])

      assert Enum.all?(sent, &is_nil(&1.actor_uuid))

      [entry | _] = sent
      assert entry.metadata["notification_text"] == "Shelly sign-in on Shop needs attention."
      assert entry.metadata["notification_link"] =~ "/sites/#{s.site_id}/m/app"

      # Run again (a retry): nobody gets it twice.
      assert :ok = perform_job(AlertNotifyWorker, job.args)
      assert length(notices("console.alert_firing")) == 2
    end

    test "a notice for an alert that went, closed or moved on sends nothing" do
      s = fire(linked_site())
      [job] = jobs()

      Repo.update_all(from(a in Alert, where: a.site_uuid == ^s.site_id), set: [generation: 2])
      :ok = perform_job(AlertNotifyWorker, job.args)
      assert notices() == []

      Repo.delete_all(Alert)
      :ok = perform_job(AlertNotifyWorker, job.args)
      assert notices() == []
    end

    test "someone made a viewer before the notice goes gets none" do
      s = linked_site()
      t = team(s)
      s = fire(s)
      [job] = jobs()

      [m] =
        Repo.all(
          from(m in PhoenixKitConsole.Schemas.Membership, where: m.user_uuid == ^t.operator.uuid)
        )

      :ok = Orgs.change_role(t.org, m.uuid, "viewer", s.user)
      :ok = perform_job(AlertNotifyWorker, job.args)
      assert Enum.map(notices("console.alert_firing"), & &1.target_uuid) == [s.user.uuid]
    end

    test "over the per-site cap a notice is counted, not sent" do
      Application.put_env(:phoenix_kit_console, :alert_notices_per_site_hour, 1)

      on_exit(fn ->
        Application.delete_env(:phoenix_kit_console, :alert_notices_per_site_hour)
      end)

      s = linked_site()
      warn = %{"kind" => "stat", "v" => 1, "data" => %{"value" => 3}, "attention" => "error"}
      items = %{"app.devices_online" => warn, "app.shelly_sign_in" => status("error")}
      {s, _} = check(s, items)
      {s, _} = check(s, items)

      for job <- jobs(), do: :ok = perform_job(AlertNotifyWorker, job.args)
      assert length(notices()) == 1

      suppressed =
        Repo.all(from(a in Alert, where: a.site_uuid == ^s.site_id, select: a.suppressed_count))

      assert Enum.sort(suppressed) == [0, 1]
    end

    test "over the per-recipient cap the person is skipped and the alert counts it" do
      Application.put_env(:phoenix_kit_console, :alert_notices_per_recipient_hour, 1)

      on_exit(fn ->
        Application.delete_env(:phoenix_kit_console, :alert_notices_per_recipient_hour)
      end)

      s = linked_site()
      warn = %{"kind" => "stat", "v" => 1, "data" => %{"value" => 3}, "attention" => "error"}
      items = %{"app.devices_online" => warn, "app.shelly_sign_in" => status("error")}
      {s, _} = check(s, items)
      {_s, _} = check(s, items)

      for job <- jobs(), do: :ok = perform_job(AlertNotifyWorker, job.args)
      assert length(notices()) == 1
      assert Repo.aggregate(from(a in Alert, where: a.suppressed_count > 0), :count) == 1
    end

    test "resolved goes after two good readings, to whoever was told it fired" do
      s = fire(linked_site())
      [firing] = jobs()
      :ok = perform_job(AlertNotifyWorker, firing.args)

      {s, _} = check(s, %{"app.shelly_sign_in" => status("ok", text: "Signed in")})
      {_s, _} = check(s, %{"app.shelly_sign_in" => status("ok", text: "Signed in")})

      [resolved] = Enum.filter(jobs(), &(&1.args["transition"] == "resolved"))
      :ok = perform_job(AlertNotifyWorker, resolved.args)
      [entry] = notices("console.alert_resolved")
      assert entry.metadata["notification_text"] == "Shelly sign-in on Shop is back to normal."
    end

    test "an incident over before its firing notice went tells nobody it is back to normal" do
      s = fire(linked_site())
      {s, _} = check(s, %{"app.shelly_sign_in" => status("ok")})
      {_s, _} = check(s, %{"app.shelly_sign_in" => status("ok")})

      # Both jobs run only now: the firing one finds the alert over, the resolved one
      # finds nobody who was told.
      for job <- jobs(), do: :ok = perform_job(AlertNotifyWorker, job.args)
      assert notices() == []
    end

    test "the console's own alerts count under a person's cap too" do
      Application.put_env(:phoenix_kit_console, :alert_notices_per_recipient_hour, 1)

      on_exit(fn ->
        Application.delete_env(:phoenix_kit_console, :alert_notices_per_recipient_hour)
      end)

      s = fire(linked_site())
      [job] = jobs()
      :ok = perform_job(AlertNotifyWorker, job.args)

      s2 = linked_site(s.user)
      {s2, _} = check(s2, %{})
      old = DateTime.utc_now() |> DateTime.add(-3_600) |> DateTime.truncate(:second)

      Repo.update_all(from(l in SiteLink, where: l.uuid == ^s2.link_id),
        set: [last_check_in_at: old]
      )

      :ok = Alerts.sweep(uptime: 100_000)

      for job <- jobs(),
          job.args["alert_uuid"] != alert(s).uuid,
          do: :ok = perform_job(AlertNotifyWorker, job.args)

      assert notices("console.site_stale") == []
      assert alert(s2, Alerts.stale_key()).suppressed_count == 1
    end

    test "the text holds the cleaned title only: no status text, link, line break or bidi mark" do
      s = linked_site()

      hostile =
        Map.put(
          @sign_in,
          "title",
          "Sign\u202Ein\nclick https://evil.example/x www.evil.example now evil.example/path " <>
            String.duplicate("x", 120)
        )

      {s, _} =
        check(s, %{"app.shelly_sign_in" => status("error", text: "SECRET-STATUS")}, [hostile])

      {_s, _} =
        check(s, %{"app.shelly_sign_in" => status("error", text: "SECRET-STATUS")}, [hostile])

      for job <- jobs(), do: :ok = perform_job(AlertNotifyWorker, job.args)
      [entry] = notices("console.alert_firing")
      text = entry.metadata["notification_text"]
      meta = JSON.encode!(entry.metadata)

      refute meta =~ "SECRET-STATUS"
      refute text =~ "evil"
      refute text =~ "\n"
      refute text =~ "\u202E"
      [title] = Regex.run(~r/^(.*) on Shop needs attention\.$/u, text, capture: :all_but_first)
      assert String.length(title) <= 80
      assert title =~ "Sign in click"
    end

    test "clean_title" do
      assert Alerts.clean_title("  Shelly\tsign-in \u2066x\u2069 ") == "Shelly sign-in x"
      assert Alerts.clean_title("https://a.b/c") == nil
      assert Alerts.clean_title("see ftp://x.y and www.z.example") == "see and"
      assert String.length(Alerts.clean_title(String.duplicate("é", 200))) == 80
      assert Alerts.clean_title(nil) == nil
      assert Alerts.clean_title("call evil.example or mailto:x@y now") == "call or now"
      assert Alerts.clean_title("nordswitch.eu", domains: true) == "nordswitch.eu"
      assert Alerts.clean_title("1https://evil.com", domains: true) == nil
      assert Alerts.clean_title("see 10.0.0.1 now") == "see now"
    end

    test "a test alert reaches the person who pressed it, once per 10 minutes" do
      s = linked_site()
      t = team(s)
      site = Repo.get!(Site, s.site_id)

      assert :ok = Alerts.send_test(site, s.user)
      assert {:error, :too_soon} = Alerts.send_test(site, s.user)
      assert {:error, :forbidden} = Alerts.send_test(site, t.viewer)

      [entry] = notices("console.alert_test")
      assert entry.target_uuid == s.user.uuid
      assert entry.actor_uuid == nil

      assert [_] =
               Repo.all(
                 from(n in PhoenixKit.Notifications.Notification,
                   where: n.recipient_uuid == ^s.user.uuid
                 )
               )
    end

    test "visible? follows the person's level in the organisation now" do
      s = linked_site()
      t = team(s)
      n = %{metadata: %{"org_uuid" => t.org.uuid}}
      assert AlertNotifyWorker.visible?(n, s.user)
      assert AlertNotifyWorker.visible?(n, t.operator)
      refute AlertNotifyWorker.visible?(n, t.viewer)
      refute AlertNotifyWorker.visible?(n, user_fixture())
    end
  end

  describe "the console's own alerts" do
    defp age(s, seconds) do
      at = DateTime.utc_now() |> DateTime.add(-seconds) |> DateTime.truncate(:second)

      Repo.update_all(from(l in SiteLink, where: l.uuid == ^s.link_id),
        set: [last_check_in_at: at]
      )
    end

    test "a site silent while the console was down gets its quiet time from the restart" do
      s = linked_site()
      {s, _} = check(s, %{})
      Repo.update_all(from(l in SiteLink, where: l.uuid == ^s.link_id), set: [last_delay: 3_600])
      age(s, 4 * 3_600)

      # Up for 20 minutes: the hourly site hasn't missed three check-ins since.
      :ok = Alerts.sweep(uptime: 1_200)
      refute alert(s, Alerts.stale_key())

      :ok = Alerts.sweep(uptime: 4 * 3_600)
      assert %Alert{state: "firing"} = alert(s, Alerts.stale_key())
    end

    test "switched back on, a notify item's quiet time starts again" do
      s = fire(linked_site())
      site = Repo.get!(Site, s.site_id)
      :ok = Alerts.set_enabled(site, s.user, false)

      old = DateTime.utc_now() |> DateTime.add(-3_600) |> DateTime.truncate(:second)

      Repo.update_all(from(a in Alert, where: a.site_uuid == ^s.site_id),
        set: [last_observed_at: old]
      )

      :ok = Alerts.set_enabled(Repo.get!(Site, s.site_id), s.user, true)
      :ok = Alerts.sweep(uptime: 100_000)
      refute alert(s, Alerts.unreported_key("app.shelly_sign_in"))
    end

    test "no test alert while the site's alerts are off" do
      s = linked_site()
      site = Repo.get!(Site, s.site_id)
      :ok = Alerts.set_enabled(site, s.user, false)
      assert {:error, :disabled} = Alerts.send_test(Repo.get!(Site, s.site_id), s.user)
      # A page still holding the site from before the switch.
      assert {:error, :disabled} = Alerts.send_test(site, s.user)
    end

    test "nothing fires while the console has just started" do
      s = linked_site()
      age(s, 3_600)
      :ok = Alerts.sweep(uptime: 30)
      refute alert(s, Alerts.stale_key())
    end

    test "a site that stopped checking in, and is back on its next check-in" do
      s = linked_site()
      {s, _} = check(s, %{})
      age(s, 3_600)

      :ok = Alerts.sweep(uptime: 100_000)
      assert %Alert{state: "firing", source: "console"} = alert(s, Alerts.stale_key())
      assert [%{args: %{"transition" => "firing"}}] = jobs()
      :ok = Alerts.sweep(uptime: 100_000)
      assert length(jobs()) == 1

      [job] = jobs()
      :ok = perform_job(AlertNotifyWorker, job.args)
      [entry] = notices("console.site_stale")
      assert entry.metadata["notification_text"] =~ "Shop stopped checking in (last seen"

      {_s, _} = check(s, %{})
      assert %Alert{state: "ok"} = alert(s, Alerts.stale_key())
      assert Enum.any?(jobs(), &(&1.args["transition"] == "resolved"))
    end

    test "back from being silent, its items aren't \"not reported\" before their next reading" do
      s = fire(linked_site())
      old = DateTime.utc_now() |> DateTime.add(-3_600) |> DateTime.truncate(:second)
      age(s, 3_600)

      Repo.update_all(from(a in Alert, where: a.site_uuid == ^s.site_id),
        set: [last_observed_at: old]
      )

      :ok = Alerts.sweep(uptime: 100_000)
      assert %Alert{state: "firing"} = alert(s, Alerts.stale_key())

      # Back, but this check-in carries no value of the item.
      {_s, _} = check(s, %{})
      :ok = Alerts.sweep(uptime: 100_000)
      assert %Alert{state: "ok"} = alert(s, Alerts.stale_key())
      refute alert(s, Alerts.unreported_key("app.shelly_sign_in"))
    end

    test "the sweep sends a held-back opening notice once due, though readings stopped" do
      s = fire(linked_site())
      past = DateTime.utc_now() |> DateTime.add(-60) |> DateTime.truncate(:second)

      Repo.update_all(from(a in Alert, where: a.site_uuid == ^s.site_id),
        set: [pending_notice_after: past, notified_generation: 0]
      )

      before = length(jobs())
      :ok = Alerts.sweep(uptime: 100_000)
      assert length(jobs()) == before + 1
      assert alert(s).pending_notice_after == nil
      assert alert(s).notified_generation == alert(s).generation
    end

    test "a site whose heartbeats land but payloads fail is no longer \"stopped checking in\"" do
      s = linked_site()
      {s, _} = check(s, %{})
      age(s, 3_600)
      :ok = Alerts.sweep(uptime: 100_000)
      assert %Alert{state: "firing"} = alert(s, Alerts.stale_key())

      # The heartbeat step committed; the payload step never reached checked_in/1.
      age(s, 0)
      :ok = Alerts.sweep(uptime: 100_000)
      assert %Alert{state: "ok"} = alert(s, Alerts.stale_key())
    end

    test "the sweep makes the rows an armed item is missing" do
      s = linked_site()
      {s, _} = check(s, %{})
      Repo.delete_all(Alert)
      :ok = Alerts.sweep(uptime: 100_000)
      assert %Alert{state: "ok"} = alert(s)
    end

    test "never for an unlinked or forked site" do
      s = linked_site()
      age(s, 3_600)
      Repo.update_all(from(l in SiteLink, where: l.uuid == ^s.link_id), set: [status: "forked"])
      :ok = Alerts.sweep(uptime: 100_000)
      refute alert(s, Alerts.stale_key())

      s2 = linked_site()
      age(s2, 3_600)
      Sites.unlink_site(s2.site_id, :site)
      :ok = Alerts.sweep(uptime: 100_000)
      refute alert(s2, Alerts.stale_key())
    end

    test "an online site whose notify item hasn't been reported, and being stale resolves no item alert" do
      s = fire(linked_site())
      old = DateTime.utc_now() |> DateTime.add(-3_600) |> DateTime.truncate(:second)

      Repo.update_all(from(a in Alert, where: a.site_uuid == ^s.site_id),
        set: [last_observed_at: old]
      )

      :ok = Alerts.sweep(uptime: 100_000)
      key = Alerts.unreported_key("app.shelly_sign_in")
      assert %Alert{state: "firing"} = alert(s, key)
      assert alert(s).state == "firing"

      # A successful reading ends it.
      {s, _} = check(s, %{"app.shelly_sign_in" => status("error")})
      assert %Alert{state: "ok"} = alert(s, key)

      age(s, 3_600)
      :ok = Alerts.sweep(uptime: 100_000)
      assert alert(s).state == "firing"
    end
  end

  describe "what deletes an alert" do
    test "pruning old snapshots (when switched on) leaves the alerts of declared items" do
      s = fire(linked_site())
      old = DateTime.utc_now() |> DateTime.add(-40 * 86_400) |> DateTime.truncate(:second)
      Repo.update_all(PhoenixKitConsole.Schemas.Snapshot, set: [updated_at: old])

      {:ok, _} =
        PhoenixKit.Settings.update_boolean_setting_with_module(
          "console_snapshot_prune_enabled",
          true,
          "console"
        )

      on_exit(fn ->
        PhoenixKit.Settings.update_boolean_setting_with_module(
          "console_snapshot_prune_enabled",
          false,
          "console"
        )
      end)

      assert Snapshots.prune() >= 1
      assert %Alert{state: "firing"} = alert(s)
    end
  end

  describe "migration V10" do
    test "the active links' manifest hashes are cleared, and the site sends its manifest again" do
      s = linked_site()
      {s, _} = check(s, %{"app.shelly_sign_in" => status("ok")})
      assert Repo.get!(SiteLink, s.link_id).manifest_hash

      for sql <- PhoenixKitConsole.Migrations.down_v10_statements("public"), do: Repo.query!(sql)
      for sql <- PhoenixKitConsole.Migrations.up_v10_statements("public"), do: Repo.query!(sql)
      assert Repo.get!(SiteLink, s.link_id).manifest_hash == nil

      hash = Items.manifest_hash(manifest())
      next = token()

      assert {200, %{"refused" => %{"manifest" => "needed"}}} =
               check_in(s.link_id, s.keys, s.token, next,
                 extra: %{"items" => %{}, "manifest_hash" => hash}
               )

      s = %{s | token: next}
      {_s, reply} = check(s, %{})
      refute Map.has_key?(reply, "refused")
    end

    test "retiring an organisation deletes its sites' alerts and mutes" do
      s = fire(linked_site())
      :ok = Alerts.set_muted(Repo.get!(Site, s.site_id), s.user, true)
      Repo.delete!(s.user)
      refute alert(s)
      assert Repo.aggregate(PhoenixKitConsole.Schemas.AlertMute, :count) == 0
    end
  end
end
