defmodule PhoenixKitConsole.IdentityTest do
  use PhoenixKitConsole.DataCase, async: false

  alias PhoenixKit.ConsoleAgent.Crypto
  alias PhoenixKitConsole.Identity
  alias PhoenixKitConsole.Schemas.Key

  test "one key, created on first use, private half stored encrypted and readable" do
    public = Identity.public_key()
    assert Identity.public_key() == public
    assert [%Key{private_key: "enc:v1:" <> _}] = Repo.all(Key)

    assert {:ok, private} = Identity.private_key()
    {:ok, pub} = Crypto.decode_public_key(public)
    assert Crypto.verify("m", Crypto.sign("m", private), pub)
  end
end
