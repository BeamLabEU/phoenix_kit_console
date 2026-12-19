defmodule PhoenixKitConsole.Services do
  @moduledoc """
  The installed console services (`PhoenixKitConsole.Service`): the modules listed in
  `config :phoenix_kit_console, :services`. Discovery by beam scan comes with the first real
  service; the list is the contract until then.
  """

  require Logger

  @doc "The configured service modules that implement the behaviour."
  @spec list() :: [module()]
  def list do
    :phoenix_kit_console
    |> Application.get_env(:services, [])
    |> Enum.filter(fn mod ->
      Code.ensure_loaded?(mod) and function_exported?(mod, :key, 0) and
        function_exported?(mod, :permissions, 0)
    end)
  end

  @doc "Hands a lifecycle event to every service that handles events. Never raises."
  @spec dispatch(atom(), map()) :: :ok
  def dispatch(event, payload) do
    for mod <- list(), function_exported?(mod, :handle_event, 2) do
      try do
        mod.handle_event(event, payload)
      rescue
        e ->
          Logger.warning(
            "PhoenixKitConsole: service #{inspect(mod)} failed on #{event}: #{inspect(e.__struct__)}"
          )
      catch
        # A throw or an exit (a `GenServer.call` that timed out) must not fail the check-in
        # that announced the event either.
        kind, _reason ->
          Logger.warning("PhoenixKitConsole: service #{inspect(mod)} failed on #{event}: #{kind}")
      end
    end

    :ok
  end
end
