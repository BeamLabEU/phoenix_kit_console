defmodule PhoenixKitConsole.Renderers do
  @moduledoc """
  Who draws a site's report on this console. A report names its renderer
  (`"web_analytics.overview"`); a module installed here offers renderers with an optional
  `console_renderers/0` returning `%{name => module}`, the module exporting:

    * `decode(answer) :: {:ok, assigns} | {:error, reason}` — the site's answer back into
      what its component draws, refusing an answer it can't read (another version);
    * `report(assigns)` — a function component given `report` (the decoded map) and
      `loading`. Form events it sends as `"filter"` become the report's next params.

  The module needs to be installed, not enabled: drawing a site's report tracks nothing
  here. A report whose renderer isn't installed shows a note instead. More can be named with
  `config :phoenix_kit_console, renderers: %{name => module}`.
  """

  alias PhoenixKit.ModuleRegistry

  require Logger

  @doc "The module drawing `name`, or nil."
  @spec find(String.t() | nil) :: module() | nil
  def find(name) when is_binary(name), do: Map.get(all(), name)
  def find(_name), do: nil

  @doc "Every renderer offered by an installed module."
  @spec all() :: %{String.t() => module()}
  def all do
    ModuleRegistry.all_modules()
    |> Enum.filter(&function_exported?(&1, :console_renderers, 0))
    |> Enum.flat_map(fn mod ->
      try do
        for {name, renderer} <- mod.console_renderers(),
            is_binary(name) and is_atom(renderer),
            Code.ensure_loaded?(renderer),
            function_exported?(renderer, :decode, 1) and function_exported?(renderer, :report, 1),
            do: {name, renderer}
      rescue
        e ->
          Logger.warning(
            "[Console] #{inspect(mod)}.console_renderers/0 failed: #{inspect(e.__struct__)}"
          )

          []
      end
    end)
    |> Map.new()
    |> Map.merge(Application.get_env(:phoenix_kit_console, :renderers, %{}))
  end
end
