defmodule PhoenixKitConsole.Schemas.Key do
  @moduledoc """
  The console's own Ed25519 signing key (`phoenix_kit_console_keys`). One `active` row; the
  private key is stored encrypted (`PhoenixKit.Integrations.Encryption`). Read it only
  through `PhoenixKitConsole.Identity`. Rotation (phase 5) retires a row and adds one.
  """
  use Ecto.Schema
  use PhoenixKit.SchemaPrefix

  @type t :: %__MODULE__{}

  @primary_key {:uuid, UUIDv7, autogenerate: true}

  schema "phoenix_kit_console_keys" do
    field(:key_id, :string)
    field(:public_key, :string)
    field(:private_key, :string, redact: true)
    field(:status, :string, default: "active")

    timestamps(type: :utc_datetime)
  end
end
