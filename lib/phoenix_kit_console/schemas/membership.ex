defmodule PhoenixKitConsole.Schemas.Membership do
  @moduledoc """
  A person's role in an organisation (`phoenix_kit_console_memberships`). Roles are stored
  as validated strings (`owner`, `operator`, `viewer`), so a role added later is not a
  migration. Several owners are allowed.
  """
  use Ecto.Schema
  use PhoenixKit.SchemaPrefix

  import Ecto.Changeset

  @type t :: %__MODULE__{}

  @roles ~w(owner operator viewer)

  @primary_key {:uuid, UUIDv7, autogenerate: true}

  schema "phoenix_kit_console_memberships" do
    field(:role, :string)
    field(:user_uuid, UUIDv7)
    field(:invited_by_uuid, UUIDv7)

    belongs_to(:org, PhoenixKitConsole.Schemas.Org,
      foreign_key: :org_uuid,
      references: :uuid,
      type: UUIDv7
    )

    timestamps(type: :utc_datetime)
  end

  @doc "The roles a membership can have, strongest first."
  @spec roles() :: [String.t()]
  def roles, do: @roles

  @doc false
  def changeset(membership, attrs) do
    membership
    |> cast(attrs, [:org_uuid, :user_uuid, :role, :invited_by_uuid])
    |> validate_required([:org_uuid, :user_uuid, :role])
    |> validate_inclusion(:role, @roles)
    |> unique_constraint([:org_uuid, :user_uuid],
      name: :phoenix_kit_console_memberships_org_user_index
    )
  end
end
