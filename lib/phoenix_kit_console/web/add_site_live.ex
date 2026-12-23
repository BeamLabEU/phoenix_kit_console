defmodule PhoenixKitConsole.Web.AddSiteLive do
  @moduledoc """
  "Add site" (`/admin/console/add`): how to link a PhoenixKit site to this console. A site
  is always linked from its own admin (it holds its key and decides what it shares), so
  this page gives the steps and this console's address to paste there.
  """
  use PhoenixKitWeb, :live_view
  use Gettext, backend: PhoenixKitConsole.Gettext

  alias PhoenixKit.Utils.Routes
  alias PhoenixKitConsole.Web.Context

  @impl true
  def mount(_params, _session, socket) do
    {:ok,
     socket
     |> assign(user: Context.current_user(socket), address: console_address())
     |> Context.trail(gettext("Add a site"))}
  end

  # This console's origin, as a site's admin types it.
  defp console_address do
    uri = URI.parse(Routes.url("/"))
    URI.to_string(%{uri | path: nil, query: nil, fragment: nil, userinfo: nil})
  rescue
    _ -> ""
  end

  @impl true
  def render(assigns) do
    ~H"""
    <div class="container flex flex-col mx-auto px-4 py-6" id="console-add-site-page">
    <div class="w-full max-w-2xl mx-auto space-y-6">
      <p class="text-sm text-base-content/70">
        {gettext(
          "A site is linked from its own admin: it keeps its own key and decides what it shares. It takes a minute."
        )}
      </p>

      <div class="card bg-base-100 shadow-sm">
        <div class="card-body gap-5">
          <.step n="1" title={gettext("Open the site's console settings")}>
            {gettext("In the site you want to add, go to its admin, then Settings → Console.")}
          </.step>

          <.step n="2" title={gettext("Enter this console's address")}>
            <div class="flex items-center gap-2 mt-2">
              <code
                id="console-address"
                class="font-mono text-sm bg-base-200 rounded px-3 py-2 break-all"
              >{@address}</code>
              <button
                type="button"
                class="btn btn-sm btn-outline"
                data-pk-copy-from="console-address"
                id="console-address-copy"
              >
                <.icon name="hero-clipboard" class="w-4 h-4" /> {gettext("Copy")}
              </button>
            </div>
          </.step>

          <.step n="3" title={gettext("Press Connect, then approve here")}>
            {gettext(
              "The site sends you back to this console to approve it (you choose which organisation it joins), then back to the site to confirm. It appears in your list as soon as you are back on the site, as \"Waiting for first check-in\", and shows online once you confirm there and it checks in."
            )}
          </.step>
        </div>
      </div>

      <div>
        <.link navigate={Context.sites_path()} class="btn btn-ghost btn-sm">
          <.icon name="hero-arrow-left" class="w-4 h-4" /> {gettext("Back to sites")}
        </.link>
      </div>
    </div>
    </div>
    """
  end

  attr(:n, :string, required: true)
  attr(:title, :string, required: true)
  slot(:inner_block, required: true)

  defp step(assigns) do
    ~H"""
    <div class="flex gap-4">
      <div class="flex-none w-8 h-8 rounded-full bg-primary text-primary-content flex items-center justify-center font-semibold">
        {@n}
      </div>
      <div class="flex-1 min-w-0">
        <h3 class="font-medium">{@title}</h3>
        <div class="text-sm text-base-content/70">{render_slot(@inner_block)}</div>
      </div>
    </div>
    """
  end
end
