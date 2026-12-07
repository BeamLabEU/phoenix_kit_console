defmodule PhoenixKitConsole.Test.RouteMacros do
  @moduledoc false
  # Splices the module's real route table into the test router.
  defmacro console_routes, do: PhoenixKitConsole.Routes.generate("/")
end

defmodule PhoenixKitConsole.Test.Router do
  @moduledoc """
  Minimal router for the test suite: the protocol routes exactly as the host gets them
  (`PhoenixKitConsole.Routes.generate/1`), and the two dashboard pages at the paths
  `PhoenixKit.Utils.Routes.path/1` produces on a single-language test site.
  """

  use Phoenix.Router

  import Phoenix.LiveView.Router

  alias PhoenixKitConsole.Test.RouteMacros

  pipeline :browser do
    plug(:accepts, ["html"])
    plug(:fetch_session)
    plug(:fetch_live_flash)
    plug(:put_root_layout, {PhoenixKitConsole.Test.Layouts, :root})
    plug(:protect_from_forgery)
  end

  require RouteMacros
  RouteMacros.console_routes()

  scope "/dashboard", PhoenixKitConsole.Web do
    pipe_through(:browser)

    live_session :console_test,
      layout: {PhoenixKitConsole.Test.Layouts, :app},
      on_mount: {PhoenixKitConsole.Test.Hooks, :assign_scope} do
      live("/console", ConsoleLive, :index)
      live("/console/link", LinkLive, :index)
    end
  end
end
