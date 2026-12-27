defmodule PhoenixKitConsole.Schemas.Org do
  @moduledoc """
  A console organisation (`phoenix_kit_console_orgs`): the owner of sites and the entity
  billing will attach to later. `org_uuid` is the public id (never the row key); `slug` is
  unique; `type` is `personal` (made for every account on first visit) or `team`.
  """
  use Ecto.Schema
  use PhoenixKit.SchemaPrefix

  import Ecto.Changeset

  @type t :: %__MODULE__{}

  @primary_key {:uuid, UUIDv7, autogenerate: true}

  schema "phoenix_kit_console_orgs" do
    field(:org_uuid, UUIDv7, read_after_writes: true)
    field(:slug, :string)
    field(:name, :string)
    field(:type, :string, default: "team")
    field(:status, :string, default: "active")
    field(:billing_email, :string)
    field(:deleted_at, :utc_datetime)
    # Who started it (V9); set by `Orgs.create_org/2`, never cast.
    field(:created_by_uuid, UUIDv7)

    timestamps(type: :utc_datetime)
  end

  @doc false
  def changeset(org, attrs) do
    org
    |> cast(attrs, [:slug, :name, :type, :status, :billing_email])
    |> validate_required([:slug, :name, :type, :status])
    # `varchar(200)` counts code points, not graphemes (invite.ex does the same).
    |> validate_length(:name, min: 1, max: 200, count: :codepoints)
    |> validate_format(:slug, ~r/^[a-z0-9][a-z0-9-]{0,78}[a-z0-9]?$/)
    |> validate_inclusion(:type, ~w(personal team))
    |> validate_inclusion(:status, ~w(active suspended))
    |> unique_constraint(:slug, name: :phoenix_kit_console_orgs_slug_index)
  end
end
