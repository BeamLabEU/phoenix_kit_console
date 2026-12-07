defmodule PhoenixKitConsole.Schemas.Snapshot do
  @moduledoc """
  The latest value of one item a site shares (`phoenix_kit_console_snapshots`, V2), one row
  per site and item key. `body` is the item's JSON as the site sent it, stored as
  `encoding`: `"json"` (plain) or `"enc:v1"` (encrypted with
  `PhoenixKit.Integrations.Encryption`; always for items the manifest marks as personal
  data). Read it through `PhoenixKitConsole.Snapshots.decode/1`.
  """
  use Ecto.Schema
  use PhoenixKit.SchemaPrefix

  @type t :: %__MODULE__{}

  @primary_key {:uuid, UUIDv7, autogenerate: true}

  schema "phoenix_kit_console_snapshots" do
    field(:item_key, :string)
    field(:kind, :string)
    field(:encoding, :string, default: "json")
    field(:body, :string, redact: true)
    field(:attention, :string)
    field(:sensitivity, :string, default: "business")
    field(:error, :string)
    field(:collected_at, :utc_datetime)

    belongs_to(:site, PhoenixKitConsole.Schemas.Site,
      foreign_key: :site_uuid,
      references: :uuid,
      type: UUIDv7
    )

    timestamps(type: :utc_datetime)
  end
end
