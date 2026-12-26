defmodule PhoenixKitConsole.Schemas.HistoryPoint do
  @moduledoc """
  One bucket of a numeric item's history (`phoenix_kit_console_history`, V8): the values a
  site reported for `item_key` within `bucket` (its start) at `resolution` 0 (5 minutes),
  1 (an hour) or 2 (a day). `last` is the latest value in the bucket; `min`, `max`, `sum`
  and `count` its spread (the average is `sum / count`). Written and read through
  `PhoenixKitConsole.History`.
  """
  use Ecto.Schema
  use PhoenixKit.SchemaPrefix

  @type t :: %__MODULE__{}

  @primary_key {:uuid, UUIDv7, autogenerate: true}

  schema "phoenix_kit_console_history" do
    field(:item_key, :string)
    field(:resolution, :integer)
    field(:bucket, :utc_datetime)
    field(:last, :float)
    field(:min, :float)
    field(:max, :float)
    field(:sum, :float)
    field(:count, :integer)
    field(:updated_at, :utc_datetime)

    belongs_to(:site, PhoenixKitConsole.Schemas.Site,
      foreign_key: :site_uuid,
      references: :uuid,
      type: UUIDv7
    )
  end
end
