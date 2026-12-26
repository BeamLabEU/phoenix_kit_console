defmodule PhoenixKitConsole.LinkingTest do
  use PhoenixKitConsole.DataCase, async: false

  import PhoenixKitConsole.ProtocolHelpers

  alias PhoenixKit.ConsoleAgent.Crypto
  alias PhoenixKitConsole.{Identity, Linking}
  alias PhoenixKitConsole.Schemas.{LinkRequest, Site, SiteLink}

  describe "validate_request/1" do
    test "accepts a well-formed request and shows the key's fingerprint" do
      keys = key_pair()
      assert {:ok, req} = Linking.validate_request(site_params(keys))
      assert req.fingerprint == Crypto.fingerprint(keys.public)
    end

    test "refuses a callback on another origin" do
      keys = key_pair()

      assert {:error, :callback_mismatch} =
               Linking.validate_request(
                 site_params(keys, %{"callback" => "https://evil.example/cb"})
               )

      assert {:error, :callback_mismatch} =
               Linking.validate_request(
                 site_params(keys, %{"callback" => "https://shop.example:8443/cb"})
               )
    end

    test "refuses plain http except for localhost, and a bad key" do
      keys = key_pair()

      assert {:error, :insecure_site_url} =
               Linking.validate_request(
                 site_params(keys, %{
                   "site_url" => "http://shop.example",
                   "callback" => "http://shop.example/cb"
                 })
               )

      assert {:ok, _} =
               Linking.validate_request(
                 site_params(keys, %{
                   "site_url" => "http://localhost:4001",
                   "callback" => "http://localhost:4001/cb"
                 })
               )

      assert {:error, :invalid_key} =
               Linking.validate_request(site_params(keys, %{"public_key" => "abc"}))
    end

    test "a name longer than the column, or with a NUL in it, is cut and cleaned, not a crash" do
      keys = key_pair()
      user = user_fixture()
      org = PhoenixKitConsole.Orgs.ensure_personal_org(user)

      # 150 letters, each with a combining accent: 150 graphemes, 300 code points.
      # varchar(200) counts code points.
      name = String.duplicate("e\u0301", 150) <> "\u0000"

      assert {:ok, req} = Linking.validate_request(site_params(keys, %{"name" => name}))
      assert req.name |> String.codepoints() |> length() == 200
      refute req.name =~ <<0>>
      assert {:ok, _url} = Linking.approve(req, org, user)
    end

    test "an address or return address with a control character is refused" do
      keys = key_pair()

      assert {:error, :invalid_site_url} =
               Linking.validate_request(
                 site_params(keys, %{"site_url" => "https://shop.example/\u0000"})
               )

      assert {:error, :invalid_callback} =
               Linking.validate_request(
                 site_params(keys, %{"callback" => "https://shop.example/cb?x=\u0000"})
               )

      assert {:error, :invalid_callback} =
               Linking.validate_request(
                 site_params(keys, %{"callback" => "https://shop.example/cb\nx"})
               )
    end

    test "invalid UTF-8 is refused in an address, a return address and the state, and a name falls back" do
      keys = key_pair()
      bad = <<255>>

      # What Plug's query decoder hands over for a %FF in the URL: no check downstream
      # catches it, and the approve insert would raise on the undecodable bytes.
      assert {:error, :invalid_site_url} =
               Linking.validate_request(
                 site_params(keys, %{"site_url" => "https://shop.example/" <> bad})
               )

      assert {:error, :invalid_callback} =
               Linking.validate_request(
                 site_params(keys, %{"callback" => "https://shop.example/cb?x=" <> bad})
               )

      assert {:error, :invalid_state} =
               Linking.validate_request(site_params(keys, %{"state" => bad}))

      # A name that is not valid UTF-8 counts as no name: the address is kept instead,
      # and approving stores a decidable string.
      assert {:ok, req} =
               Linking.validate_request(site_params(keys, %{"name" => "Shop" <> bad}))

      assert req.name == "https://shop.example"
    end
  end

  describe "exchange" do
    test "creates a pending site and link and answers with the console's key" do
      user = user_fixture()
      keys = key_pair()
      {code, request, org} = approved_code(user, keys)

      assert {200, reply} = exchange(code, keys, request)
      assert reply["status"] == "ok"
      assert reply["console_public_key"] == Identity.public_key()
      assert reply["org_name"] == org.name

      link = Repo.get!(SiteLink, reply["link_id"])
      assert link.status == "pending"
      assert link.public_key == keys.encoded
      assert Repo.get!(Site, reply["site_id"]).status == "pending"
      refute inspect(Repo.all(LinkRequest)) =~ code
    end

    test "a resent exchange (new nonce) returns the same answer" do
      user = user_fixture()
      keys = key_pair()
      {code, request, _org} = approved_code(user, keys)

      assert {200, first} = exchange(code, keys, request)
      assert {200, second} = exchange(code, keys, request)
      assert first == second
      assert Repo.aggregate(SiteLink, :count) == 1
    end

    test "the same request replayed (same nonce) is refused" do
      user = user_fixture()
      keys = key_pair()
      {code, request, _org} = approved_code(user, keys)

      assert {200, _} = exchange(code, keys, request, nonce: "fixed-nonce")
      assert {409, %{"reason" => "replay"}} = exchange(code, keys, request, nonce: "fixed-nonce")
    end

    test "a request signed by another key is refused" do
      user = user_fixture()
      keys = key_pair()
      other = key_pair()
      {code, request, _org} = approved_code(user, keys)

      body = %{
        "protocol_version" => 1,
        "code" => code,
        "public_key" => keys.encoded,
        "site_url" => request.site_url,
        "callback" => request.callback
      }

      assert {401, %{"reason" => "bad_signature"}} =
               signed_post("/console/api/v1/link/exchange", "link_exchange", body, other)

      assert Repo.aggregate(SiteLink, :count) == 0
    end

    test "a body changed after signing is refused" do
      user = user_fixture()
      keys = key_pair()
      {code, request, _org} = approved_code(user, keys)

      body = %{
        "protocol_version" => 1,
        "code" => code,
        "public_key" => keys.encoded,
        "site_url" => request.site_url,
        "callback" => request.callback
      }

      assert {401, _} =
               signed_post("/console/api/v1/link/exchange", "link_exchange", body, keys,
                 sign_body: "{}"
               )
    end

    test "an expired code is refused" do
      user = user_fixture()
      keys = key_pair()
      {code, request, _org} = approved_code(user, keys)

      Repo.update_all(LinkRequest,
        set: [expires_at: DateTime.add(DateTime.utc_now(), -10) |> DateTime.truncate(:second)]
      )

      assert {410, %{"reason" => "expired"}} = exchange(code, keys, request)
    end

    test "an unknown code and a mismatched callback are refused" do
      user = user_fixture()
      keys = key_pair()
      {code, request, _org} = approved_code(user, keys)

      assert {404, _} = exchange("nope", keys, request)

      assert {422, %{"reason" => "callback_mismatch"}} =
               exchange(code, keys, %{request | callback: "https://shop.example/other"})
    end
  end

  describe "approve/3" do
    test "an organisation member who is not an admin can't approve" do
      owner = user_fixture()
      member = user_fixture()
      org = PhoenixKitConsole.Orgs.ensure_personal_org(owner)
      {:ok, _} = PhoenixKitConsole.Orgs.add_member(org, member.email, "viewer", owner)
      {:ok, req} = Linking.validate_request(site_params(key_pair()))

      assert {:error, :forbidden} = Linking.approve(req, org, member)
    end
  end

  describe "expire_pending/0" do
    test "an expired, never exchanged approval is kept for the hour the approval limit counts" do
      user = user_fixture()
      keys = key_pair()
      {_code, _request, _org} = approved_code(user, keys)
      expired = DateTime.add(DateTime.utc_now(), -300) |> DateTime.truncate(:second)
      Repo.update_all(LinkRequest, set: [expires_at: expired, inserted_at: expired])

      Linking.expire_pending()
      assert [%LinkRequest{approved_by_uuid: by}] = Repo.all(LinkRequest)
      assert by == user.uuid

      hour_ago = DateTime.add(DateTime.utc_now(), -3_700) |> DateTime.truncate(:second)
      Repo.update_all(LinkRequest, set: [inserted_at: hour_ago])

      Linking.expire_pending()
      assert Repo.all(LinkRequest) == []
    end

    test "deletes a site never activated after 10 minutes, keeps an active one" do
      user = user_fixture()
      keys = key_pair()
      {code, request, _org} = approved_code(user, keys)
      {200, %{"site_id" => pending_site}} = exchange(code, keys, request)
      %{site_id: active_site} = linked_site(user)

      old = DateTime.add(DateTime.utc_now(), -700) |> DateTime.truncate(:second)
      Repo.update_all(Site, set: [inserted_at: old])

      Linking.expire_pending()
      refute Repo.get(Site, pending_site)
      assert Repo.get(Site, active_site)
    end
  end
end
