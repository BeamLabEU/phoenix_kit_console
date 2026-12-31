defmodule PhoenixKitConsole.ObanUniqueStatesTest do
  @moduledoc """
  Every unique worker names its states, without `:suspended`. Oban's default list has it,
  and an Oban schema older than version 14 doesn't: PostgreSQL then refuses every insert
  of the job ("invalid input value for enum"), so the job never runs on that host.
  """
  use ExUnit.Case, async: true

  {:ok, modules} = :application.get_key(:phoenix_kit_console, :modules)

  @workers Enum.filter(modules, fn mod ->
             Code.ensure_loaded?(mod) and function_exported?(mod, :__opts__, 0) and
               function_exported?(mod, :perform, 1)
           end)

  test "the cron workers are among the workers checked" do
    for {_schedule, worker} <- PhoenixKitConsole.oban_crons(), do: assert(worker in @workers)
  end

  for worker <- @workers do
    test "#{inspect(worker)} never asks for the :suspended state" do
      changeset = unquote(worker).new(%{link_uuid: "x"})

      case Ecto.Changeset.get_change(changeset, :unique) do
        nil -> :ok
        unique -> refute :suspended in unique.states
      end
    end
  end
end
