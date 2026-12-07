defmodule PhoenixKitConsole.Schemas.LinkRequest do
  @moduledoc """
  A linking request a person approved (`phoenix_kit_console_link_requests`): the single-use
  code (hashed) the site exchanges, with the key, address and callback it was approved for.
  `status`: `approved` until exchanged, then `exchanged` with `link_uuid` set (a repeated
  exchange returns the same result).
  """
  use Ecto.Schema
  use PhoenixKit.SchemaPrefix

  @type t :: %__MODULE__{}

  @primary_key {:uuid, UUIDv7, autogenerate: true}

  schema "phoenix_kit_console_link_requests" do
    field(:approved_by_uuid, UUIDv7)
    field(:code_hash, :string)
    field(:public_key, :string)
    field(:site_url, :string)
    field(:callback, :string)
    field(:name, :string)
    field(:status, :string, default: "approved")
    field(:link_uuid, UUIDv7)
    field(:expires_at, :utc_datetime)

    belongs_to(:org, PhoenixKitConsole.Schemas.Org,
      foreign_key: :org_uuid,
      references: :uuid,
      type: UUIDv7
    )

    timestamps(type: :utc_datetime)
  end
end
