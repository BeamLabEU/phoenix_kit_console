defmodule PhoenixKitConsole.CorePinConformanceTest do
  use ExUnit.Case, async: true

  @moduledoc """
  Guards the `:phoenix_kit` requirement against being re-narrowed to a single
  core MINOR, and against a local path override reaching a commit.

  The trap is the three-segment form: `~> 3.12.0` expands to
  `>= 3.12.0 and < 3.13.0`, so no later core minor satisfies it. The breakage
  lands on CONSUMERS, never here: a host depending on both this module and a
  newer core minor gets an unsolvable dependency set and `mix deps.get` fails
  outright. Nothing else in this repo's own test run would notice, which is
  why the check is a test rather than a convention.

  The requirement keeps the compound form `>= <floor> and < 4.0.0`:
  patch-precise at the bottom, open through every later 3.x minor at the top.
  The floor is the first core release that carries the console's site side
  (`PhoenixKit.ConsoleAgent`); the versions checked below are worked out from
  it, so raising the floor needs no change here.

  Modelled on `phoenix_kit_hello_world`'s test of the same name.
  """

  test "the :phoenix_kit requirement admits every core 3.x from its floor up, and nothing else" do
    requirement = core_requirement()

    assert match?({:ok, _parsed}, Version.parse_requirement(requirement)),
           "`:phoenix_kit` requirement #{inspect(requirement)} is not a valid requirement"

    floor = floor!(requirement)
    %Version{major: major, minor: minor, patch: patch} = Version.parse!(floor)
    assert major == 3, "the floor #{floor} is not a core 3.x release"

    for version <- [floor, "3.#{minor}.#{patch + 1}", "3.#{minor + 1}.0", "3.99.9"] do
      assert Version.match?(version, requirement),
             "`:phoenix_kit` requirement #{inspect(requirement)} rejects core #{version}. " <>
               "A pin that excludes a core minor breaks `mix deps.get` for every host " <>
               "running this module alongside that core. Keep the floor patch-precise " <>
               "and the ceiling open (`>= #{floor} and < 4.0.0`)."
    end

    for version <- ["1.7.236", "2.0.0", "2.99.4", "3.0.0", below(minor, patch), "4.0.0"] do
      refute Version.match?(version, requirement),
             "`:phoenix_kit` requirement #{inspect(requirement)} admits core #{version}, " <>
               "which is outside the range this module is verified against."
    end
  end

  # "The core floor is what the code may use" holds only while the suite runs on
  # the floor. A plain `mix deps.update --all` silently resolves the newest core,
  # after which a call into a newer core API passes here and crashes a host that
  # runs the floor. Skipped under PHOENIX_KIT_PATH, which is unreleased core.
  test "mix.lock resolves the core floor, so the suite proves the code against it" do
    if System.get_env("PHOENIX_KIT_PATH") do
      :ok
    else
      floor = floor!(committed_requirement())
      # Read as Mix reads it: a lock's keys are quoted strings, which Elixir 1.19 warns
      # about once per dependency unless told not to.
      {lock, _binding} =
        "mix.lock"
        |> File.read!()
        |> Code.string_to_quoted!(emit_warnings: false)
        |> Code.eval_quoted()

      locked =
        case lock[:phoenix_kit] do
          nil -> nil
          entry -> elem(entry, 2)
        end

      assert locked == floor, """
      mix.lock resolves phoenix_kit #{inspect(locked)}, not the floor #{floor}.

      Re-pin it with `PHOENIX_KIT_FLOOR=1 mix deps.get` (and update other deps
      with `PHOENIX_KIT_FLOOR=1 mix deps.update --all`), then run the suite.
      """
    end
  end

  # The release just below the floor.
  defp below(minor, 0), do: "3.#{max(minor - 1, 0)}.0"
  defp below(minor, patch), do: "3.#{minor}.#{patch - 1}"

  defp floor!(requirement) do
    case Regex.run(~r/>=\s*(\d+\.\d+\.\d+)/, requirement || "") do
      [_match, floor] ->
        floor

      nil ->
        flunk(
          "`:phoenix_kit` requirement #{inspect(requirement)} has no `>= x.y.z` floor: " <>
            "keep the compound form `>= <floor> and < 4.0.0`."
        )
    end
  end

  # Resolution order matters. `Mix.Project.config()` is exact, but it reports the
  # dep as it resolved THIS run, and `pk_dep/3` rewrites it to a `path:` tuple
  # whenever PHOENIX_KIT_PATH is exported, which is the workspace's sanctioned way
  # to run this suite against unreleased core. Reading the committed literal from
  # mix.exs as a fallback keeps the check meaningful under that override, and it
  # still fails when a path dep is COMMITTED, because then there is no literal
  # left to find.
  defp core_requirement do
    resolved_requirement() || committed_requirement() ||
      flunk("""
      No version requirement found for `:phoenix_kit`.

      Neither the resolved dep nor mix.exs carries one, which means a `path:`
      dep has been committed. That ships a broken package and breaks every
      other consumer's build: restore the published requirement.
      """)
  end

  defp resolved_requirement do
    Mix.Project.config()
    |> Keyword.get(:deps, [])
    |> Enum.find_value(fn
      {:phoenix_kit, requirement} when is_binary(requirement) -> requirement
      {:phoenix_kit, requirement, _opts} when is_binary(requirement) -> requirement
      _ -> nil
    end)
  end

  # First match wins, matching how every other tool in the workspace reads this
  # pin. Covers both the bare `{:phoenix_kit, "..."}` and the
  # `pk_dep(:phoenix_kit, "...")` forms, since the captured text is identical.
  defp committed_requirement do
    case Regex.run(~r/:phoenix_kit,\s*"([^"]+)"/, File.read!("mix.exs")) do
      [_full, requirement] -> requirement
      _ -> nil
    end
  end
end
