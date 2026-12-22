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
  """

  @doc "Public routes."
  @spec generate(String.t()) :: Macro.t()
  def generate(_url_prefix) do
    quote do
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
