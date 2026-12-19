defmodule PhoenixKitConsole.DaisyUIDeadClassesTest do
  @moduledoc """
  daisyUI 5 has no `form-control`, `label-text`, `label-text-alt`, `*-bordered` or
  `tabs-bordered`: they match nothing, and a label written with them is drawn by the one
  live `.label` rule, at 60% opacity. The workspace swept them out on 2026-08-13 (the
  umbrella's AGENTS.md, "daisyUI 5 dead classes"); this keeps them out of this module.

  Use `fieldset`, `fieldset-legend`, `fieldset-label`, a plain `input` / `select` (bordered
  by default) and `tabs-border`, or core's `<.input>` / `<.select>`, which carry none.
  """
  use ExUnit.Case, async: true

  @dead ~r/\b(form-control|label-text(-alt)?|(input|select|textarea|file-input)-bordered|tabs-bordered)\b/

  test "no daisyUI 4 class that daisyUI 5 dropped is written in lib/" do
    offenders =
      for path <- Path.wildcard("lib/**/*.{ex,heex}"),
          {line, number} <- path |> File.read!() |> String.split("\n") |> Enum.with_index(1),
          line =~ @dead,
          do: "#{path}:#{number}: #{String.trim(line)}"

    assert offenders == [], Enum.join(offenders, "\n")
  end
end
