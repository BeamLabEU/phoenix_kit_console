defmodule PhoenixKitConsole.Schemas.Invite do
  @moduledoc """
  An invitation to an organisation's team (`phoenix_kit_console_invites`): an email and a
  level. It shows on the Team page as the email alone, and becomes a membership when the
  account with that confirmed email opens the console (`PhoenixKitConsole.Orgs.join_invites/1`).
  The email is stored trimmed and lower-cased.
  """
  use Ecto.Schema
  use PhoenixKit.SchemaPrefix

  import Ecto.Changeset

  alias PhoenixKitConsole.Schemas.Membership

  @type t :: %__MODULE__{}

  @primary_key {:uuid, UUIDv7, autogenerate: true}

  schema "phoenix_kit_console_invites" do
    field(:email, :string)
    field(:role, :string)
    field(:invited_by_uuid, UUIDv7)

    belongs_to(:org, PhoenixKitConsole.Schemas.Org,
      foreign_key: :org_uuid,
      references: :uuid,
      type: UUIDv7
    )

    timestamps(type: :utc_datetime)
  end

  @doc "An email as invitations store and compare it."
  @spec normalize(term()) :: String.t()
  # ASCII only: full Unicode lowercasing folds some letters onto others (the Kelvin sign
  # "K" becomes "k"), which would let a different address match.
  def normalize(email) when is_binary(email),
    do: email |> String.trim() |> String.downcase(:ascii)

  def normalize(_), do: ""

  @doc false
  def changeset(invite, attrs) do
    invite
    |> cast(attrs, [:org_uuid, :email, :role, :invited_by_uuid])
    |> update_change(:email, &normalize/1)
    |> validate_required([:org_uuid, :email, :role])
    |> validate_length(:email, max: 255, count: :codepoints)
    |> validate_format(:email, ~r/^[^\s@]+@[^\s@]+\.[^\s@]+$/)
    |> validate_inclusion(:role, Membership.roles())
    |> unique_constraint([:org_uuid, :email],
      name: :phoenix_kit_console_invites_org_email_index
    )
  end
end
