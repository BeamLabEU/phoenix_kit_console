defmodule PhoenixKitConsole.Routes do
  @moduledoc """
  The console's routes that are not admin pages: the protocol endpoints and the
  linking entry point. Returned from `PhoenixKitConsole.route_module/0`.

  They live at the **root** (`/console/...`), not under the host's PhoenixKit URL prefix: a
  site builds them from the console's origin alone (`<origin>/console/link`,
  `<origin>/console/api/v1/...`), and can't know another site's prefix. `console` is
  reserved (`reserved_route_prefixes/0`).

  The API scope pipes through nothing: no session, no CSRF, no `accepts` (a signed request
  is `application/octet-stream`). The signature is the authentication.

  One route belongs to the **site side** and is mounted under the host's PhoenixKit URL
  prefix instead: `POST <prefix>/console/wake`, the linked console's signed wake-up call
  (`PhoenixKitConsole.Web.WakeController`). The site tells its console that path in each
  check-in (`PhoenixKitConsole.Agent.CheckIn.wake_path/0`). It answers whether hosting is
  on or not.
  """

  @doc "Public routes."
  @spec generate(String.t()) :: Macro.t()
  def generate(url_prefix) do
    wake_scope = if url_prefix in ["", "/"], do: "/console", else: url_prefix <> "/console"

    quote do
      scope unquote(wake_scope) do
        post("/wake", PhoenixKitConsole.Web.WakeController, :wake)
      end

      scope "/console/api/v1" do
        post("/link/exchange", PhoenixKitConsole.Web.ApiController, :exchange)
        post("/check-in", PhoenixKitConsole.Web.ApiController, :check_in)
        post("/unlink", PhoenixKitConsole.Web.ApiController, :unlink)
        get("/live", PhoenixKitConsole.Web.LiveSocketController, :connect)
        get("/hello", PhoenixKitConsole.Web.ApiController, :hello)
      end

      scope "/console" do
        get("/link", PhoenixKitConsole.Web.LinkRedirectController, :show)
      end
    end
  end
end
