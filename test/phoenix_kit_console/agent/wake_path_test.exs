defmodule PhoenixKitConsole.Agent.WakePathTest do
  # The wake route is mounted under the URL prefix only (`PhoenixKitConsole.Routes`), so the
  # path a check-in reports must never carry a locale segment, whatever the process's
  # Gettext locale. (Core's own suite held this against a multilingual site while the
  # site side lived there; here the route itself is checked against the router.)
  use ExUnit.Case, async: false

  alias PhoenixKit.Utils.Routes
  alias PhoenixKitConsole.Agent.CheckIn

  setup do
    previous = Gettext.get_locale(PhoenixKitWeb.Gettext)
    on_exit(fn -> Gettext.put_locale(PhoenixKitWeb.Gettext, previous) end)
    :ok
  end

  test "the wake path is the prefix's, with no locale, in any locale" do
    for locale <- ["en", "et"] do
      Gettext.put_locale(PhoenixKitWeb.Gettext, locale)
      assert CheckIn.wake_path() == Routes.path("/console/wake", locale: :none)
      refute CheckIn.wake_path() =~ "/#{locale}/"
    end
  end

  test "the router serves POST at the path a check-in reports" do
    assert %{plug: PhoenixKitConsole.Web.WakeController, plug_opts: :wake} =
             Phoenix.Router.route_info(
               PhoenixKitConsole.Test.Router,
               "POST",
               CheckIn.wake_path(),
               "www.example.com"
             )
  end
end
