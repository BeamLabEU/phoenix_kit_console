defmodule PhoenixKitConsole.PruneWorkerTest do
  use ExUnit.Case, async: true

  alias PhoenixKitConsole.PruneWorker

  test "a step that fails doesn't stop the others, and the job still fails" do
    me = self()

    assert_raise RuntimeError, "first", fn ->
      PruneWorker.run_steps([
        fn -> raise "first" end,
        fn -> exit(:second) end,
        fn -> send(me, :ran) end
      ])
    end

    assert_received :ran
    assert PruneWorker.run_steps([fn -> :ok end]) == :ok
  end
end
