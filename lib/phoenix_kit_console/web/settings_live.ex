defmodule PhoenixKitConsole.Web.SettingsLive do
  @moduledoc """
  Admin → Settings → Console: whether the console deletes old snapshots and thins its
  history on its own, and after how long (`PhoenixKitConsole.Retention`). Both are off by
  default: nothing is deleted unless ticked here.

  For the console site's own admins only (Owner, or the Settings permission): on a public
  console every customer holds the `console` permission, and these switches act on every
  organisation's data. Anyone else is sent back to the console.
  """
  use PhoenixKitWeb, :live_view
  use Gettext, backend: PhoenixKitConsole.Gettext

  alias PhoenixKit.Users.Auth.Scope
  alias PhoenixKit.Utils.Routes
  alias PhoenixKitConsole.Retention
  alias PhoenixKitConsole.Web.Context

  @doc "Whether `scope` may change these settings: Owner, or the Settings permission."
  @spec allowed?(term()) :: boolean()
  def allowed?(scope), do: Scope.owner?(scope) or Scope.has_module_access?(scope, "settings")

  @impl true
  def mount(_params, _session, socket) do
    if allowed?(socket.assigns[:phoenix_kit_current_scope]) do
      {:ok,
       socket
       |> assign(page_title: gettext("Console settings"), user: Context.current_user(socket))
       |> assign_values()}
    else
      {:ok,
       socket
       |> put_flash(
         :error,
         gettext("Only an admin of this site can change the console's settings.")
       )
       |> push_navigate(to: Routes.path("/admin/console"))}
    end
  end

  defp assign_values(socket) do
    assign(socket,
      snapshots: Retention.snapshots_enabled?(),
      history: Retention.history_enabled?(),
      snapshot_days: Retention.days(:snapshots),
      raw_days: Retention.days(:raw),
      hourly_days: Retention.days(:hourly),
      daily_days: Retention.days(:daily)
    )
  end

  @impl true
  def handle_event("save", params, socket) do
    if allowed?(socket.assigns[:phoenix_kit_current_scope]) do
      case Retention.save(params, socket.assigns.user) do
        :ok ->
          {:noreply, socket |> assign_values() |> put_flash(:info, gettext("Settings saved."))}

        {:error, _field} ->
          {:noreply,
           put_flash(
             socket,
             :error,
             gettext("Each age is a whole number of days from 1 to 36500.")
           )}
      end
    else
      {:noreply, socket}
    end
  end

  def handle_event(_event, _params, socket), do: {:noreply, socket}

  @impl true
  def render(assigns) do
    ~H"""
    <div class="container flex flex-col mx-auto px-4 py-6" id="console-settings">
      <form id="console-retention-form" phx-submit="save" class="w-full max-w-2xl mx-auto space-y-6">
        <.form_section title={gettext("Old snapshots")} icon="hero-archive-box" body_class="space-y-3">
          <p class="text-sm text-base-content/70" id="retention-off-note">
            {gettext("Off by default: nothing is deleted unless ticked.")}
          </p>
          <label class="flex items-center gap-3 cursor-pointer">
            <input type="hidden" name="snapshots" value="false" />
            <input
              type="checkbox"
              name="snapshots"
              value="true"
              checked={@snapshots}
              class="checkbox checkbox-sm"
              id="retention-snapshots"
            />
            <span class="text-sm">
              {gettext("Delete an item a site stopped sending once it is this old")}
            </span>
          </label>
          <label class="fieldset">
            <span class="fieldset-legend mb-1">{gettext("Days")}</span>
            <input type="number" name="snapshot_days" min="1" max="36500" value={@snapshot_days} class="input w-32" />
          </label>
        </.form_section>

        <.form_section title={gettext("History")} icon="hero-chart-bar" body_class="space-y-3">
          <p class="text-sm text-base-content/70">
            {gettext("Off by default: nothing is deleted unless ticked.")}
          </p>
          <label class="flex items-center gap-3 cursor-pointer">
            <input type="hidden" name="history" value="false" />
            <input
              type="checkbox"
              name="history"
              value="true"
              checked={@history}
              class="checkbox checkbox-sm"
              id="retention-history"
            />
            <span class="text-sm">
              {gettext(
                "Thin old history (5-minute points to hourly, hourly to daily) and delete the oldest daily points"
              )}
            </span>
          </label>
          <div class="grid gap-3 sm:grid-cols-3">
            <label class="fieldset">
              <span class="fieldset-legend mb-1">{gettext("Hourly after (days)")}</span>
              <input type="number" name="raw_days" min="1" max="36500" value={@raw_days} class="input w-full" />
            </label>
            <label class="fieldset">
              <span class="fieldset-legend mb-1">{gettext("Daily after (days)")}</span>
              <input type="number" name="hourly_days" min="1" max="36500" value={@hourly_days} class="input w-full" />
            </label>
            <label class="fieldset">
              <span class="fieldset-legend mb-1">{gettext("Deleted after (days)")}</span>
              <input type="number" name="daily_days" min="1" max="36500" value={@daily_days} class="input w-full" />
            </label>
          </div>
          <p class="text-xs text-base-content/60">
            {gettext(
              "Charts read finer points at their own resolution, so they work with everything kept. Deleting a site's data by hand stays on the site's page."
            )}
          </p>
        </.form_section>

        <div>
          <button type="submit" class="btn btn-primary" id="retention-save">{gettext("Save")}</button>
        </div>
      </form>
    </div>
    """
  end
end
