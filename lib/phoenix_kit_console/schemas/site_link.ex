defmodule PhoenixKitConsole.Schemas.SiteLink do
  @moduledoc """
  One link of a site (`phoenix_kit_console_site_links`): a revocable credential. Holds the
  site's public key, the address it was linked as, and the chain token state, as **hashes
  only** (`head_hash`: the token the next check-in must present; `prev_head_hash`: the one
  before, to recognise a resent check-in whose reply was lost).

  A quarantined link records the token pair of the installation that came back
  (`candidate_*`); when the owner accepts it, `accepted_presented_hash` lets the next
  check-in presenting that token become the head again. An installation restored from a
  backup taken before its first check-in was acknowledged presents no token at all; its
  acceptance is recorded as `no_token/0` in `accepted_presented_hash` (never a real hash,
  which is longer), and then the check-in whose next matches `candidate_next_hash` is
  adopted.
  """
  use Ecto.Schema
  use PhoenixKit.SchemaPrefix

  @type t :: %__MODULE__{}

  @no_token "none"

  @doc "What `accepted_presented_hash` holds when the accepted installation presented no token."
  @spec no_token() :: String.t()
  def no_token, do: @no_token

  @primary_key {:uuid, UUIDv7, autogenerate: true}

  schema "phoenix_kit_console_site_links" do
    field(:public_key, :string)
    field(:key_id, :string)
    field(:bound_url, :string)
    field(:status, :string, default: "pending")
    field(:head_hash, :string)
    field(:prev_head_hash, :string)
    field(:candidate_presented_hash, :string)
    field(:candidate_next_hash, :string)
    field(:accepted_presented_hash, :string)
    field(:fork_detected_at, :utc_datetime)
    field(:quarantined_at, :utc_datetime)
    field(:last_check_in_at, :utc_datetime)
    field(:last_ip, :string)
    field(:last_delay, :integer, default: 60)
    field(:capabilities, :map, default: %{})
    field(:site_info, :map, default: %{})
    field(:manifest, {:array, :map}, default: [])
    field(:manifest_hash, :string)
    field(:payload_note, :string)
    field(:payload_note_at, :utc_datetime)
    field(:activated_at, :utc_datetime)
    field(:revoked_at, :utc_datetime)
    field(:wake_sent_at, :utc_datetime)
    field(:wake_ok_at, :utc_datetime)
    field(:wake_failures, :integer, default: 0)
    field(:live_connected_at, :utc_datetime)
    field(:live_seen_at, :utc_datetime)
    field(:live_fence, :integer, default: 0)

    belongs_to(:site, PhoenixKitConsole.Schemas.Site,
      foreign_key: :site_uuid,
      references: :uuid,
      type: UUIDv7
    )

    timestamps(type: :utc_datetime)
  end
end
