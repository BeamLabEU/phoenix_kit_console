defmodule PhoenixKitConsole.Schemas.OrgService do
  @moduledoc """
  A console service an organisation's owner enabled (`phoenix_kit_console_org_services`):
  backups, hosting and the like, later. Nothing writes it in phase 1; the table is here so
  services plug in without a migration of the console's core tables.
  """
  use Ecto.Schema
  use PhoenixKit.SchemaPrefix

  @type t :: %__MODULE__{}

  @primary_key {:uuid, UUIDv7, autogenerate: true}

  schema "phoenix_kit_console_org_services" do
    field(:org_uuid, UUIDv7)
    field(:service_key, :string)
    field(:enabled_by_uuid, UUIDv7)
    field(:enabled_at, :utc_datetime)
    field(:config, :map, default: %{})

    timestamps(type: :utc_datetime)
  end
end
