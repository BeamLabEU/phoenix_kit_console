defmodule PhoenixKitConsole.EgressTest do
  @moduledoc """
  The port and scheme rules of `PhoenixKitConsole.Egress.check/1`, which need no
  database and no DNS: every case here fails or passes before any resolution.
  The address-pinning cases live in `live_test.exs` beside the wake-up tests.
  """
  use ExUnit.Case, async: false

  alias PhoenixKitConsole.Egress

  setup do
    previous = Application.get_env(:phoenix_kit_console, :egress_allow_hosts)

    on_exit(fn ->
      if previous,
        do: Application.put_env(:phoenix_kit_console, :egress_allow_hosts, previous),
        else: Application.delete_env(:phoenix_kit_console, :egress_allow_hosts)
    end)

    :ok
  end

  test "only https, whichever host is asked for" do
    Application.put_env(:phoenix_kit_console, :egress_allow_hosts, ["intranet.example"])

    assert {:error, :not_https} = Egress.check("http://intranet.example/w")
  end

  test "only port 443, an operator's allowed host included" do
    Application.put_env(:phoenix_kit_console, :egress_allow_hosts, ["intranet.example"])

    # The allow list names hosts, not ports: a wake-up must not become a way to probe
    # other ports on an allowed host.
    assert {:error, :port} = Egress.check("https://intranet.example:8443/w")

    assert {:ok, %{address: "intranet.example", hostname: "intranet.example", port: 443}} =
             Egress.check("https://intranet.example/w")
  end

  test "the port is refused before any resolution, allowed host or not" do
    Application.delete_env(:phoenix_kit_console, :egress_allow_hosts)

    assert {:error, :port} = Egress.check("https://93.184.215.14:8443/w")
  end
end
