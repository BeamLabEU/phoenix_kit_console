defmodule PhoenixKitConsole.Test.Migration do
  @moduledoc false
  # What `mix phoenix_kit.update` generates in a host: a migration calling the coordinator.
  use Ecto.Migration

  def up, do: PhoenixKitConsole.Migrations.up(prefix: "public")
  def down, do: PhoenixKitConsole.Migrations.down(prefix: "public", version: 0)
end
