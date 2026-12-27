defmodule PhoenixKitConsole.Agent.ReviewFindingsTest do
  @moduledoc """
  The site side's answers to the #1118 review (M1, M2, M10, L1), each a test that fails on
  the code as it was in core.
  """
  use PhoenixKitConsole.DataCase, async: false

  import ExUnit.CaptureLog

  alias PhoenixKit.ModuleRegistry
  alias PhoenixKitConsole.Agent, as: ConsoleAgent
  alias PhoenixKitConsole.Agent.{CheckIn, Items, Link, Notices}
  alias PhoenixKitConsole.Crypto

  # A module whose console callbacks exit, the way a GenServer call that timed out does.
  defmodule ExitingItems do
    def module_key, do: "exiting_items"
    def enabled?, do: true
    def console_items, do: exit(:timeout)
  end

  defmodule ExitingKey do
    def module_key, do: exit(:noproc)
    def enabled?, do: true

    def console_items,
      do: [%{key: "unknown.x", kind: :stat, title: "X", collect: {__MODULE__, :x}}]

    def x, do: 1
  end

  # A repo whose every call exits, as one with a dead pool does.
  defmodule NoRepo do
    for {name, arity} <- [
          one: 1,
          one: 2,
          all: 1,
          all: 2,
          get: 2,
          get: 3,
          get_by: 2,
          get_by: 3,
          transaction: 1,
          transaction: 2,
          update: 1,
          update: 2,
          insert: 1,
          insert: 2,
          update_all: 2,
          update_all: 3,
          query: 2,
          query: 3
        ] do
      args = Macro.generate_arguments(arity, __MODULE__)
      def unquote(name)(unquote_splicing(args)), do: exit({:noproc, unquote(name)})
    end
  end

  defmodule PersonalItems do
    def console_items do
      [
        %{
          key: "app.people",
          kind: :stat,
          title: "People",
          personal_data: true,
          collect: {__MODULE__, :people}
        }
      ]
    end

    def people, do: 3
  end

  setup do
    {pub, priv} = Crypto.generate_key_pair()
    {:ok, refused} = Agent.start_link(fn -> %{} end)

    plug = fn conn ->
      {:ok, body, conn} = Plug.Conn.read_body(conn)
      decoded = JSON.decode!(body)
      refuse = Agent.get(refused, & &1)
      ids = Enum.map(decoded["notices"] || [], & &1["id"])

      reply = %{
        "status" => "ok",
        "ack" => Crypto.hash(decoded["next"]),
        "next_delay" => 60,
        "capabilities" => %{"items" => 1, "notices" => 1},
        "notices_ack" => Enum.reject(ids, &Map.has_key?(refuse, &1)),
        "notices_refused" => Map.take(refuse, ids)
      }

      conn
      |> Plug.Conn.put_resp_content_type("application/json")
      |> Plug.Conn.send_resp(200, JSON.encode!(reply))
    end

    Application.put_env(:phoenix_kit_console, :console_agent_req_options, plug: plug)
    on_exit(fn -> Application.delete_env(:phoenix_kit_console, :console_agent_req_options) end)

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
        settings: %{"notices" => true, "capabilities" => %{"items" => 1, "notices" => 1}}
      })

    %{link: link, refused: refused}
  end

  defp repo, do: PhoenixKit.RepoHelper.repo()
  defp reload(link), do: repo().get!(Link, link.uuid)
  defp outbox(link), do: Notices.waiting(reload(link))

  defp notice(message \\ "Boilers can't be controlled.") do
    ConsoleAgent.notify("shelly.signed_out",
      level: :critical,
      title: "Shelly signed out all accounts",
      message: message
    )
  end

  defp set_settings(link, fun) do
    link = reload(link)
    link |> Ecto.Changeset.change(settings: fun.(link.settings)) |> repo().update!()
  end

  # A row the host writes in its own transaction, so a test can see whether it committed.
  defp host_write(tag) do
    repo().query!("CREATE TEMP TABLE IF NOT EXISTS m1_host (tag text)")
    repo().query!("INSERT INTO m1_host (tag) VALUES ($1)", [tag])
  end

  defp host_row?(tag) do
    %{rows: [[n]]} = repo().query!("SELECT count(*) FROM m1_host WHERE tag = $1", [tag])
    n == 1
  end

  describe "M1: notify/2 inside the host's own transaction" do
    test "a notice that isn't sent leaves the host's transaction to commit", %{link: link} do
      :ok = notice()

      # Unchanged (the same notice again), then not shared (notices switched off), then an
      # outbox with no room: each answered inside the host's transaction.
      assert {:ok, :unchanged} =
               repo().transaction(fn ->
                 host_write("m1.unchanged")
                 :ok = notice()
                 :unchanged
               end)

      assert host_row?("m1.unchanged")

      set_settings(link, &Map.put(&1, "notices", false))

      assert {:ok, {:error, :not_shared}} =
               repo().transaction(fn ->
                 host_write("m1.not_shared")
                 notice("Something else")
               end)

      assert host_row?("m1.not_shared")

      set_settings(link, &Map.put(&1, "notices", true))

      for i <- 1..60, do: ConsoleAgent.notify("k.#{i}", title: "Notice #{i}")

      assert {:ok, {:error, :outbox_full}} =
               repo().transaction(fn ->
                 host_write("m1.full")
                 ConsoleAgent.notify("k.extra", title: "One too many")
               end)

      assert host_row?("m1.full")
    end

    test "a database error inside the host's transaction is rolled back to a savepoint" do
      # Every write to the link fails, as a lock timeout or a full disk does.
      repo().query!("""
      CREATE FUNCTION pkc_test_refuse() RETURNS trigger LANGUAGE plpgsql AS $$
      BEGIN RAISE EXCEPTION 'refused'; END $$
      """)

      repo().query!("""
      CREATE TRIGGER pkc_test_refuse BEFORE UPDATE ON phoenix_kit_console_agent_links
      FOR EACH ROW EXECUTE FUNCTION pkc_test_refuse()
      """)

      log =
        capture_log(fn ->
          assert {:ok, :committed} =
                   repo().transaction(fn ->
                     host_write("m1.db_error")
                     assert {:error, :unavailable} = notice()
                     # The host's transaction is still usable.
                     assert host_row?("m1.db_error")
                     :committed
                   end)
        end)

      assert log =~ "not queued"
      assert host_row?("m1.db_error")
    end

    test "a database that can't be read answers :unavailable, and never raises" do
      # A repo that isn't running: what a dead pool or a lost connection looks like.
      previous = Application.get_env(:phoenix_kit, :repo)
      Application.put_env(:phoenix_kit, :repo, NoRepo)
      on_exit(fn -> Application.put_env(:phoenix_kit, :repo, previous) end)

      log =
        capture_log(fn ->
          assert {:error, :unavailable} = notice()
          assert {:error, :unavailable} = ConsoleAgent.resolve("shelly.signed_out")
        end)

      assert log =~ "not queued"
    end
  end

  describe "M2: a refused notice is not re-sent for ever" do
    test "the same text waits out the back-off; new text goes at once", %{
      link: link,
      refused: refused
    } do
      :ok = notice()
      [a] = outbox(link)
      Agent.update(refused, &Map.put(&1, a["id"], "blocked"))
      {:ok, _} = CheckIn.run(reload(link))
      assert outbox(link) == []

      # The health check calls again with the same words: nothing queued, no early check-in.
      assert :ok = notice()
      assert outbox(link) == []

      # Something new to say goes at once.
      assert :ok = notice("Now the heating is off too.")
      assert [_] = outbox(link)
    end

    test "after the back-off, the same text is tried again", %{link: link, refused: refused} do
      :ok = notice()
      [a] = outbox(link)
      Agent.update(refused, &Map.put(&1, a["id"], "blocked"))
      {:ok, _} = CheckIn.run(reload(link))

      set_settings(link, fn settings ->
        update_in(settings, ["notice_keys", "shelly.signed_out", "until"], fn _ ->
          System.os_time(:second) - 1
        end)
      end)

      assert :ok = notice()
      assert [_] = outbox(link)
    end
  end

  describe "M10: an exit while declaring items" do
    setup do
      on_exit(fn ->
        ModuleRegistry.unregister(ExitingItems)
        ModuleRegistry.unregister(ExitingKey)
      end)
    end

    test "a module whose console_items/0 exits declares nothing; the others still do" do
      ModuleRegistry.register(ExitingItems)

      log =
        capture_log(fn ->
          assert {items, :partial} = Items.declare()
          assert Enum.any?(items, &String.starts_with?(&1.key, "core."))
          refute Enum.any?(items, &String.starts_with?(&1.key, "exiting_items."))
        end)

      assert log =~ "ExitingItems"
    end

    test "a module whose module_key/0 exits fails nothing" do
      ModuleRegistry.register(ExitingKey)

      # As for a module_key/0 that raises: its items are declared under "unknown", and
      # declaring goes on.
      capture_log(fn ->
        assert {items, :partial} = Items.declare()
        assert Enum.any?(items, &String.starts_with?(&1.key, "core."))
      end)
    end
  end

  describe "an item that is on but no longer declared" do
    @key "exiting_items.visitors"
    @entry %{"key" => @key, "kind" => "stat", "title" => "Visitors", "source" => "exiting_items"}

    setup %{link: link} do
      on_exit(fn -> ModuleRegistry.unregister(ExitingItems) end)

      set_settings(link, fn settings ->
        Map.merge(settings, %{
          "items" => %{@key => true, "core.failed_jobs" => true},
          "sent" => %{@key => 1},
          "manifest" => [@entry]
        })
      end)

      %{link: reload(link)}
    end

    defp body(link), do: Items.add_to_body(%{}, link)
    defp missing_since(link, at), do: set_settings(link, &Map.put(&1, "missing", %{@key => at}))

    test "is held back at first: still in the manifest, no tombstone, the rest goes", %{
      link: link
    } do
      body = body(link)
      assert @entry in body["manifest"]
      assert Map.keys(body["items"]) == ["core.failed_jobs"]
      refute Enum.any?(Map.keys(Items.outgoing(body)), &String.starts_with?(&1, "__"))
    end

    test "is withdrawn once it has been missing for 15 minutes, and stays withdrawn", %{
      link: link
    } do
      missing_since(link, System.system_time(:second) - 901)
      body = link |> reload() |> body()
      assert body["items"][@key] == %{"tombstone" => true}
      refute Enum.any?(body["manifest"], &(&1["key"] == @key))

      :ok = Items.after_ack(link, body, %{"manifest_ack" => body["manifest_hash"]})
      again = link |> reload() |> body()
      refute Map.has_key?(again, "manifest")
      refute Map.has_key?(again["items"], @key)
    end

    test "is held back for as long as its module raises", %{link: link} do
      ModuleRegistry.register(ExitingItems)
      missing_since(link, 1)

      capture_log(fn ->
        body = link |> reload() |> body()
        assert @entry in body["manifest"]
        refute Map.has_key?(body["items"], @key)
      end)
    end

    test "switched off by the admin, it is withdrawn at once", %{link: link} do
      {:ok, link} = Items.set_enabled(link, @key, false)
      assert body(link)["items"][@key] == %{"tombstone" => true}
    end

    test "with no entry known (sent before entries were kept), no manifest goes but the rest flows",
         %{
           link: link
         } do
      set_settings(link, &Map.delete(&1, "manifest"))
      body = link |> reload() |> body()
      outgoing = Items.outgoing(body)

      # No manifest (storing one would drop the key), but the heartbeat is not alone.
      refute Map.has_key?(outgoing, "manifest")
      refute Map.has_key?(outgoing, "manifest_hash")
      refute Map.has_key?(outgoing["items"] || %{}, @key)
      assert Map.has_key?(outgoing["items"] || %{}, "core.failed_jobs")

      # The time it went missing is kept, so the hold ends after 15 minutes.
      :ok = Items.after_ack(link, body, %{})
      assert is_integer(reload(link).settings["missing"][@key])
    end

    test "with no entry known and its module raising, the other items still flow", %{
      link: link
    } do
      # An upgraded site: core 3.13 kept "sent" but no manifest entries were kept, and
      # the module now raises. Before the fix the heartbeat went alone and nothing ever
      # changed: no manifest is sent, so no entry is ever kept, so the silence never ends.
      set_settings(link, &Map.delete(&1, "manifest"))
      ModuleRegistry.register(ExitingItems)
      missing_since(link, 1)

      capture_log(fn ->
        body = link |> reload() |> body()
        outgoing = Items.outgoing(body)

        # No manifest goes (storing one would drop the key and delete its data), but the
        # heartbeat is not alone: the other items flow, classified by the manifest the
        # console holds, and the key is held back, not tombstoned.
        refute Map.has_key?(outgoing, "manifest")
        refute Map.has_key?(outgoing, "manifest_hash")
        refute Map.has_key?(outgoing["items"] || %{}, @key)
        assert Map.has_key?(outgoing["items"] || %{}, "core.failed_jobs")

        # An acknowledged round does not lock the silence in.
        :ok = Items.after_ack(link, body, %{"manifest_ack" => "held-by-the-console"})

        again = link |> reload() |> body() |> Items.outgoing()
        assert Map.has_key?(again["items"] || %{}, "core.failed_jobs")
        refute Map.has_key?(again["items"] || %{}, @key)
      end)
    end

    test "with no entry known but a manifest sent whose reply was lost, the key is held", %{
      link: link
    } do
      # The console stored the payload, the reply was lost: the site has no acknowledgment
      # (no "sent" mark, no entries), but it recorded the manifest it sent.
      set_settings(link, fn settings ->
        settings
        |> Map.delete("manifest")
        |> Map.delete("sent")
        |> Map.put("manifest_sent", [@key])
      end)

      outgoing = link |> reload() |> body() |> Items.outgoing()

      refute Map.has_key?(outgoing, "manifest")
      refute Map.has_key?(outgoing["items"] || %{}, @key)
      assert Map.has_key?(outgoing["items"] || %{}, "core.failed_jobs")

      # After the hold window, withdrawal resumes.
      missing_since(link, System.system_time(:second) - 901)
      again = link |> reload() |> body() |> Items.outgoing()
      assert Map.has_key?(again, "manifest")
    end

    test "a key never sent and in no sent manifest does not hold the manifest back", %{
      link: link
    } do
      # Never acknowledged and never in a manifest sent: the console can't hold it, so its
      # miss must not freeze the manifest.
      set_settings(link, fn settings ->
        settings |> Map.delete("manifest") |> Map.delete("sent")
      end)

      outgoing = link |> reload() |> body() |> Items.outgoing()
      assert Map.has_key?(outgoing, "manifest")
      refute Map.has_key?(outgoing["items"] || %{}, @key)
    end
  end

  describe "without a manifest (a held key's entry isn't known)" do
    # The console would class the value by the manifest it holds, which may be from before
    # the item was marked personal: stored in the clear, and in history.
    test "a personal item waits, unless the console acknowledged it as personal", %{link: link} do
      %{key: key} = Enum.find(Items.declared(), &(&1.key == "core.failed_jobs"))
      Application.put_env(:phoenix_kit_console, :console_items, __MODULE__.PersonalItems)
      on_exit(fn -> Application.delete_env(:phoenix_kit_console, :console_items) end)

      set_settings(link, fn settings ->
        Map.merge(settings, %{
          "items" => %{"gone.x" => true, "app.people" => true, key => true},
          "sent" => %{"gone.x" => 1, "app.people" => 1}
        })
      end)

      body = Items.add_to_body(%{}, reload(link))
      refute Map.has_key?(body, "manifest")
      assert Map.keys(body["items"]) == [key]

      entry = %{"key" => "app.people", "kind" => "stat", "personal_data" => true}
      set_settings(link, &Map.put(&1, "manifest", [entry]))
      body = Items.add_to_body(%{}, reload(link))
      assert Enum.sort(Map.keys(body["items"])) == Enum.sort(["app.people", key])
    end
  end

  describe "what a console says is stored without a NUL" do
    test "in the settings: capabilities, deferred keys, the manifest's hash", %{link: link} do
      reply = %{
        "manifest_ack" => "a\0b",
        "deferred" => ["x\0y", "core.users"],
        "capabilities" => %{"n\0" => 1, "items" => 1}
      }

      assert :ok = Items.after_ack(link, %{"items" => %{}}, reply)
      settings = reload(link).settings
      assert settings["deferred"] == ["core.users"]
      assert settings["capabilities"] == %{"items" => 1}
    end
  end

  describe "L1: the cache of what each key last said is capped" do
    test "past 200 keys the oldest open ones go too, and a resolve of one still goes", %{
      link: link
    } do
      known = Map.new(1..200, fn i -> {"k.#{i}", %{"s" => "open", "h" => "h#{i}", "q" => i}} end)
      set_settings(link, &Map.merge(&1, %{"notice_keys" => known, "notice_seq" => 200}))

      :ok = ConsoleAgent.notify("k.new", title: "New")

      keys = reload(link).settings["notice_keys"]
      assert map_size(keys) == 200
      refute Map.has_key?(keys, "k.1")
      assert Map.has_key?(keys, "k.new")

      # "k.1" was open when it was forgotten: closing it still reaches the console.
      assert :ok = ConsoleAgent.resolve("k.1")
      assert Enum.any?(outbox(link), &(&1["key"] == "k.1" and &1["state"] == "resolved"))
    end

    test "closed keys are forgotten before open ones" do
      known =
        Map.new(1..201, fn i ->
          {"k.#{i}", %{"s" => if(i == 150, do: "resolved", else: "open"), "q" => i}}
        end)

      assert {capped, false} = Notices.cap_known(known)
      assert map_size(capped) == 200
      refute Map.has_key?(capped, "k.150")
      assert Map.has_key?(capped, "k.1")
    end

    test "with every other key open, the same resolve goes once, not on every call", %{
      link: link
    } do
      known = Map.new(1..200, fn i -> {"k.#{i}", %{"s" => "open", "h" => "h#{i}", "q" => i}} end)

      set_settings(
        link,
        &Map.merge(&1, %{
          "notice_keys" => known,
          "notice_seq" => 200,
          "notice_keys_overflow" => true
        })
      )

      assert :ok = ConsoleAgent.resolve("gone.1")
      assert :ok = ConsoleAgent.resolve("gone.1")
      assert Enum.count(outbox(link), &(&1["key"] == "gone.1")) == 1
      assert map_size(reload(link).settings["notice_keys"]) == 200
    end

    test "discarding the outbox keeps the cap, and an unknown key it forgets still resolves",
         %{link: link} do
      known = Map.new(1..199, fn i -> {"k.#{i}", %{"s" => "open", "h" => "h#{i}", "q" => i}} end)
      set_settings(link, &Map.merge(&1, %{"notice_keys" => known, "notice_seq" => 199}))

      :ok = ConsoleAgent.notify("k.200", title: "Two hundred")
      :ok = ConsoleAgent.notify("k.201", title: "One more")
      {:ok, _} = Notices.discard(reload(link))

      settings = reload(link).settings
      assert map_size(settings["notice_keys"]) <= 200
      assert settings["notice_keys_overflow"] == true
    end
  end
end
