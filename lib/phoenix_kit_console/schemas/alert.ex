defmodule PhoenixKitConsole.Schemas.Alert do
  @moduledoc """
  One alert of a site (`phoenix_kit_console_alerts`): an item the site marks `notify`
  (`source: "item"`, `alert_key` the item's key) or one the console raises itself
  (`source: "console"`: `"console.stale"`, `"console.unreported:<item key>"`), with its
  state and its current (or last) incident. `PhoenixKitConsole.Alerts` has the state
  machine.

  A row lives as long as what it is about: it goes with its item (switched off, no longer
  declared or no longer `notify`) and with the site's data. There is no log of past
  incidents, only `incidents_total`.
  """
  use Ecto.Schema
  use PhoenixKit.SchemaPrefix

  @type t :: %__MODULE__{}

  @primary_key {:uuid, UUIDv7, autogenerate: true}

  schema "phoenix_kit_console_alerts" do
    field(:link_uuid, UUIDv7)
    field(:alert_key, :string)
    field(:source, :string, default: "item")
    field(:threshold, :string, default: "error")
    field(:state, :string, default: "ok")
    field(:bad_count, :integer, default: 0)
    field(:good_count, :integer, default: 0)
    field(:generation, :integer, default: 0)
    field(:last_observed_at, :utc_datetime)
    field(:last_attempt_at, :utc_datetime)
    field(:opened_at, :utc_datetime)
    field(:confirmed_at, :utc_datetime)
    field(:closed_at, :utc_datetime)
    field(:close_reason, :string)
    field(:notified_at, :utc_datetime)
    field(:notified_generation, :integer)
    field(:pending_notice_after, :utc_datetime)
    field(:suppressed_count, :integer, default: 0)
    field(:incidents_total, :integer, default: 0)

    belongs_to(:site, PhoenixKitConsole.Schemas.Site,
      foreign_key: :site_uuid,
      references: :uuid,
      type: UUIDv7
    )

    timestamps(type: :utc_datetime)
  end
end
