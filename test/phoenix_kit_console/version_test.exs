defmodule PhoenixKitConsole.VersionTest do
  @moduledoc """
  `version/0` reads `@version` from `mix.exs` at compile time, so a release bumps
  exactly one literal. This test pins that: it asserts the callback against
  `Mix.Project.config()[:version]`, and a literal left behind in
  `lib/phoenix_kit_console.ex` fails here instead of shipping a package that
  reports the previous number.

  Deliberately not a `DataCase`: the guard must also run in a DB-less smoke run,
  where every `:integration` test is excluded.
  """
  use ExUnit.Case, async: true

  test "version/0 is the version in mix.exs" do
    assert PhoenixKitConsole.version() == Mix.Project.config()[:version]
    assert Version.parse(PhoenixKitConsole.version()) != :error
  end
end
