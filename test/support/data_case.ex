defmodule PhoenixKitConsole.DataCase do
  @moduledoc """
  Test case for tests requiring database access.

  Uses PhoenixKitConsole.Test.Repo with SQL Sandbox for isolation.
  Tests using this case are tagged `:integration` and will be
  automatically excluded when the database is unavailable.

  ## Usage

      defmodule MyModule.Integration.SomeTest do
        use PhoenixKitConsole.DataCase, async: true

        test "creates a record" do
          # Repo is available, transactions are isolated
        end
      end
  """

  use ExUnit.CaseTemplate

  using do
    quote do
      @moduletag :integration

      alias PhoenixKitConsole.Test.Repo

      import Ecto
      import Ecto.Changeset
      import Ecto.Query
      import PhoenixKitConsole.DataCase
    end
  end

  alias Ecto.Adapters.SQL.Sandbox
  alias PhoenixKitConsole.Test.Repo, as: TestRepo

  setup tags do
    pid = Sandbox.start_owner!(TestRepo, shared: not tags[:async])

    on_exit(fn -> Sandbox.stop_owner(pid) end)
    enable_console()

    :ok
  end

  @doc false
  # Long ago: the alert sweep waits out the time since hosting was switched on.
  def enable_console(at \\ ~U[2020-01-01 00:00:00Z]) do
    TestRepo.insert!(
      %PhoenixKit.Settings.Setting{
        key: "console_enabled",
        value: "true",
        module: "console",
        date_added: at,
        date_updated: at
      },
      on_conflict: {:replace, [:value, :date_added, :date_updated]},
      conflict_target: :key
    )

    :ok
  end

  @doc """
  Translates changeset errors into a `%{field => [message]}` map. Used
  by tests that assert on changeset error messages.
  """
  def errors_on(changeset) do
    Ecto.Changeset.traverse_errors(changeset, fn {message, opts} ->
      Regex.replace(~r"%{(\w+)}", message, fn _, key ->
        opts |> Keyword.get(String.to_existing_atom(key), key) |> to_string()
      end)
    end)
  end
end
