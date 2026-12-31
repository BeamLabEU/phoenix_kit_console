defmodule PhoenixKitConsole.Agent.CoreItemsMigrationsTest do
  @moduledoc "What the site says about its migrations (`core.migrations`)."
  use ExUnit.Case, async: true

  alias PhoenixKitConsole.Agent.CoreItems

  defp entry(name, status, error \\ nil) do
    %{
      name: name,
      module: __MODULE__,
      migration_module: __MODULE__,
      installed: 1,
      target: 2,
      status: status,
      error: error
    }
  end

  test "up to date when nothing is pending or unreadable" do
    assert {:ok, "Up to date (core V5)"} =
             CoreItems.migrations_status(5, 5, [entry("CRM", :up_to_date)])
  end

  test "names core and the modules that are behind" do
    assert {:warning, "Pending: core V4 → V5, CRM"} =
             CoreItems.migrations_status(4, 5, [entry("CRM", :needs_update)])
  end

  test "a module whose version could not be read is never up to date, and its error stays home" do
    unreadable = entry("Console", :error, "could not read … password authentication failed")

    assert {:warning, "Could not read the version of: Console"} =
             CoreItems.migrations_status(5, 5, [unreadable])

    assert {:warning, "Pending: CRM. Could not read the version of: Console"} =
             CoreItems.migrations_status(5, 5, [entry("CRM", :not_installed), unreadable])
  end

  test "a database newer than the code" do
    assert {:warning, "The database (V6) is newer than the code (V5)"} =
             CoreItems.migrations_status(6, 5, [])
  end
end
