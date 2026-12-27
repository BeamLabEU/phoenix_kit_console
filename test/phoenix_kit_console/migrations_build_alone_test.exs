defmodule PhoenixKitConsole.MigrationsBuildAloneTest do
  @moduledoc """
  V12 adopts core's `phoenix_kit_console_agent_links` (core V240): on a host where core's
  chain made it, V12 changes nothing (`IF NOT EXISTS`); where it didn't, V12 builds the
  same table (columns, indexes, constraints), which is what this check compares.
  """
  use ExUnit.Case, async: false

  alias PhoenixKit.TestSupport.ModuleChainCheck

  @moduletag :integration

  test "the chain builds the agent links table exactly as core's V240 does" do
    assert :ok =
             ModuleChainCheck.check(
               PhoenixKitConsole.Test.Repo,
               PhoenixKitConsole.Migrations,
               tables: ["phoenix_kit_console_agent_links"]
             )
  end
end
