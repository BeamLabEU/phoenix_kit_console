defmodule PhoenixKitConsole.IdentityTest do
  use PhoenixKitConsole.DataCase, async: false

  alias PhoenixKit.ConsoleAgent.Crypto
  alias PhoenixKitConsole.Identity
  alias PhoenixKitConsole.Schemas.Key

  test "linking refuses to create a plaintext identity when encryption is off" do
    user = PhoenixKitConsole.ProtocolHelpers.user_fixture()
    org = PhoenixKitConsole.Orgs.ensure_personal_org(user)
    Application.put_env(:phoenix_kit, :integration_encryption_enabled, false)
    on_exit(fn -> Application.delete_env(:phoenix_kit, :integration_encryption_enabled) end)

    assert {:error, :encryption_unavailable} = Identity.public_key()
    assert {:error, :key_unreadable} = Identity.private_key()
    assert {:error, :encryption_unavailable} = PhoenixKitConsole.Linking.approve(%{}, org, user)
    refute Repo.exists?(Key)
    refute Repo.exists?(PhoenixKitConsole.Schemas.LinkRequest)
  end

  test "a pre-release plaintext key is encrypted on use without rotating it" do
    {public, private} = Crypto.generate_key_pair()

    row =
      Repo.insert!(%Key{
        key_id: Crypto.key_id(public),
        public_key: Crypto.encode(public),
        private_key: Crypto.encode(private),
        status: "active"
      })

    assert Identity.public_key() == row.public_key
    assert {:ok, ^private} = Identity.private_key()
    assert %Key{private_key: "enc:v1:" <> _} = Repo.get!(Key, row.uuid)
  end

  test "one key, created on first use, private half stored encrypted and readable" do
    public = Identity.public_key()
    assert Identity.public_key() == public
    assert [%Key{private_key: "enc:v1:" <> _}] = Repo.all(Key)

    assert {:ok, private} = Identity.private_key()
    {:ok, pub} = Crypto.decode_public_key(public)
    assert Crypto.verify("m", Crypto.sign("m", private), pub)
  end
end
