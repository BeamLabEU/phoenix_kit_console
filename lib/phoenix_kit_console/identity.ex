defmodule PhoenixKitConsole.Identity do
  @moduledoc """
  The console's own Ed25519 identity: the key a site pins at link time and, from live view
  on, the key the console signs what it sends to sites with.

  Generated on first use and kept in `phoenix_kit_console_keys`, the private key encrypted
  with `PhoenixKit.Integrations.Encryption`. The console's name is the console site's
  project title.
  """

  import Ecto.Query

  alias PhoenixKit.Integrations.Encryption
  alias PhoenixKitConsole.Crypto
  alias PhoenixKitConsole.Schemas.Key

  @lock_key 7_341_220_017

  @doc "The active key row, created on first use (once, across nodes)."
  @spec active_key() :: Key.t() | {:error, :encryption_unavailable}
  def active_key do
    case current_key() do
      %Key{private_key: "enc:v1:" <> _} = key -> key
      _ -> ensure_encrypted_key()
    end
  end

  defp current_key, do: repo().one(from(k in Key, where: k.status == "active"))

  defp ensure_encrypted_key do
    case repo().transaction(fn ->
           repo().query!("SELECT pg_advisory_xact_lock($1)", [@lock_key])
           protect(current_key())
         end) do
      {:ok, result} -> result
      # A rollback inside (encryption unavailable) is the answer, not a MatchError.
      {:error, reason} -> {:error, reason}
    end
  end

  defp protect(nil) do
    {public, private} = Crypto.generate_key_pair()

    protect(%Key{
      key_id: Crypto.key_id(public),
      public_key: Crypto.encode(public),
      private_key: Crypto.encode(private),
      status: "active"
    })
  end

  # Core can return its input unchanged. Require ciphertext before writing,
  # including when upgrading an existing plaintext key without changing its identity.
  defp protect(%Key{private_key: "enc:v1:" <> _} = key), do: key

  defp protect(%Key{} = key) do
    case Encryption.encrypt_value(key.private_key) do
      "enc:v1:" <> _ = encrypted ->
        key |> Ecto.Changeset.change(private_key: encrypted) |> repo().insert_or_update!()

      _ ->
        {:error, :encryption_unavailable}
    end
  end

  @doc "The console's public key, base64url."
  @spec public_key() :: String.t() | {:error, :encryption_unavailable}
  def public_key do
    with %Key{} = key <- active_key(), do: key.public_key
  end

  @doc "The fingerprint people compare on both sides."
  @spec fingerprint() :: String.t() | {:error, :encryption_unavailable}
  def fingerprint do
    with public when is_binary(public) <- public_key() do
      {:ok, key} = Crypto.decode_public_key(public)
      Crypto.fingerprint(key)
    end
  end

  @doc "The public key for a new link, only when we can sign with its private half."
  @spec linking_key() :: {:ok, String.t()} | {:error, :encryption_unavailable}
  def linking_key do
    with %Key{} = key <- active_key(), {:ok, _} <- read_private(key) do
      {:ok, key.public_key}
    else
      _ -> {:error, :encryption_unavailable}
    end
  end

  @doc "The console's private key, `{:ok, binary}` or `{:error, :key_unreadable}`."
  @spec private_key() :: {:ok, binary()} | {:error, :key_unreadable}
  def private_key do
    case active_key() do
      %Key{} = key -> read_private(key)
      {:error, _} -> {:error, :key_unreadable}
    end
  end

  defp read_private(row) do
    with {:ok, encoded} when is_binary(encoded) <- Encryption.decrypt_value(row.private_key),
         {:ok, key} when byte_size(key) == 32 <- Crypto.decode(encoded) do
      {:ok, key}
    else
      _ -> {:error, :key_unreadable}
    end
  end

  @doc "The name a site shows for this console: its project title."
  @spec console_name() :: String.t()
  def console_name do
    PhoenixKit.Settings.get_project_title()
  rescue
    _ -> "PhoenixKit Console"
  end

  defp repo, do: PhoenixKit.RepoHelper.repo()
end
