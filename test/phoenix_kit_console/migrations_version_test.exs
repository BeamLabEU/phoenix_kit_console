defmodule PhoenixKitConsole.MigrationsVersionTest do
  @moduledoc """
  How the chain reads its installed version, through core's
  `PhoenixKit.Migrations.ModuleChain`: a missing table, each marker form, and a
  table without a marker. These are the answers the module's own reader gave
  before it moved to core, so an installed site reads the same version.

  Two answers changed on purpose, and neither reaches an install the chain
  wrote (it records a bare number of 1 or more): a marker of `"0"` read as 0
  and now reads as 1 (the table exists, so something installed it), and an
  invalid prefix was rescued into 0 and now raises.
  """
  use PhoenixKitConsole.DataCase, async: false

  alias PhoenixKitConsole.Migrations, as: Chain
  alias PhoenixKitConsole.Test.Repo, as: VersionRepo

  @moduletag :integration
  @moduletag :needs_unreleased_core

  @prefix "pk_mc_version_test"

  setup do
    VersionRepo.query!("CREATE SCHEMA #{@prefix}")
    :ok
  end

  defp create_version_table(comment) do
    VersionRepo.query!("CREATE TABLE #{@prefix}.#{Chain.version_table()} (id integer)")

    if comment do
      VersionRepo.query!("COMMENT ON TABLE #{@prefix}.#{Chain.version_table()} IS '#{comment}'")
    end
  end

  test "a schema without the version table reads 0" do
    assert Chain.migrated_version_runtime(prefix: @prefix) == 0
    assert Chain.migrated_version_runtime(%{prefix: @prefix}) == 0
  end

  for {comment, expected} <- [
        {nil, 1},
        {"12", 12},
        {"1", 1},
        {"0", 1},
        {"not a version", 1},
        {"12 ", 1}
      ] do
    test "a version table commented #{inspect(comment)} reads #{expected}" do
      create_version_table(unquote(comment))
      assert Chain.migrated_version_runtime(prefix: @prefix) == unquote(expected)
    end
  end

  test "the test database's own install reads the current version" do
    assert Chain.migrated_version_runtime() == Chain.current_version()
  end

  test "an invalid prefix raises instead of reading 0" do
    assert_raise ArgumentError, fn -> Chain.migrated_version_runtime(prefix: "bad prefix") end
  end
end
