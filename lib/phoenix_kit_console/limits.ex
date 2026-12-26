defmodule PhoenixKitConsole.Limits do
  @moduledoc """
  The limits this console holds every site to, in one place. A site learns them from
  `GET /console/api/v1/hello` and from every acknowledged check-in (`"limits"`), so it can
  build check-ins that fit instead of being refused.

    * `body`: the largest request read, in bytes (anything larger is refused unread)
    * `items`: item values stored from one check-in (200; an operator may lower it with
      `config :phoenix_kit_console, items_per_check_in: n`)
    * `item`: the largest single item value kept, in bytes (JSON)
    * `manifest`: manifest entries accepted (a longer manifest is not stored)
  """

  @body 256 * 1024
  @items 200
  @item 64 * 1024
  @manifest 200

  @doc "The largest request body read, in bytes."
  @spec body() :: pos_integer()
  def body, do: @body

  @doc "Item values stored from one check-in."
  @spec items() :: pos_integer()
  # Never below 10: a site holds itself to at least that many whatever a console says, and
  # a console storing fewer would keep skipping the same keys of what it sent.
  def items,
    do: :phoenix_kit_console |> Application.get_env(:items_per_check_in, @items) |> max(10)

  @doc "The largest item value kept, in bytes of JSON."
  @spec item() :: pos_integer()
  def item, do: @item

  @doc "Manifest entries accepted."
  @spec manifest() :: pos_integer()
  def manifest, do: @manifest

  @doc """
  An operator's setting `config :phoenix_kit_console, key: n`, when it is a positive
  integer; anything else (missing, zero, negative, not a number) is `default`, so a typo
  can't switch a limit off or refuse everything.
  """
  @spec config(atom(), pos_integer()) :: pos_integer()
  def config(key, default) when is_atom(key) and is_integer(default) and default > 0 do
    case Application.get_env(:phoenix_kit_console, key, default) do
      n when is_integer(n) and n > 0 -> n
      _ -> default
    end
  end

  @doc "The limits as a site reads them."
  @spec to_map() :: %{String.t() => pos_integer()}
  def to_map,
    do: %{"body" => @body, "items" => items(), "item" => @item, "manifest" => @manifest}
end
