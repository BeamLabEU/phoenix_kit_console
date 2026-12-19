defmodule PhoenixKitConsole.Identity do
  @moduledoc """
  The console's own Ed25519 identity: the key a site pins at link time and, from live view
  on, the key the console signs what it sends to sites with.

  Generated on first use and kept in `phoenix_kit_console_keys`, the private key encrypted
  with `PhoenixKit.Integrations.Encryption`. The console's name is the console site's
  project title.
  """

  import Ecto.Query

  alias PhoenixKit.ConsoleAgent.Crypto
  alias PhoenixKit.Integrations.Encryption
  alias PhoenixKitConsole.Schemas.Key

  @lock_key 7_341_220_017

  @doc "The active key row, created on first use (once, across nodes)."
  @spec active_key() :: Key.t()
  def active_key do
    case repo().one(from(k in Key, where: k.status == "active")) do
      %Key{} = key -> key
      nil -> create_key()
    end
  end

  defp create_key do
    {:ok, key} =
      repo().transaction(fn ->
        repo().query!("SELECT pg_advisory_xact_lock($1)", [@lock_key])

        case repo().one(from(k in Key, where: k.status == "active")) do
          %Key{} = key ->
            key

          nil ->
            {public, private} = Crypto.generate_key_pair()

            repo().insert!(%Key{
              key_id: Crypto.key_id(public),
              public_key: Crypto.encode(public),
              private_key: Encryption.encrypt_value(Crypto.encode(private)),
              status: "active"
            })
        end
      end)

    key
  end

  @doc "The console's public key, base64url."
  @spec public_key() :: String.t()
  def public_key, do: active_key().public_key

  @doc "The fingerprint people compare on both sides."
  @spec fingerprint() :: String.t()
  def fingerprint do
    {:ok, key} = Crypto.decode_public_key(public_key())
    Crypto.fingerprint(key)
  end

  @doc "The console's private key, `{:ok, binary}` or `{:error, :key_unreadable}`."
  @spec private_key() :: {:ok, binary()} | {:error, :key_unreadable}
  def private_key do
    with {:ok, encoded} when is_binary(encoded) <-
           Encryption.decrypt_value(active_key().private_key),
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
