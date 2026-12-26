defmodule PhoenixKitConsole.Web.SettingsLive do
  @moduledoc """
  Admin → Settings → Console: how the console stores history and what it removes on its
  own (`PhoenixKitConsole.Retention`). By default every change is kept at full precision
  and nothing is grouped, compacted or deleted; four switches, each off unless ticked here,
  save space: grouping, compaction, deleting old history, deleting old snapshots.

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
      on: Map.new(Retention.switches(), &{&1, Retention.enabled?(&1)}),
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

  attr(:name, :string, required: true)
  attr(:on, :boolean, required: true)
  attr(:label, :string, required: true)
  attr(:help, :string, required: true)

  # One opt-in switch: unticked (the hidden "false") unless the admin ticks it.
  defp switch(assigns) do
    ~H"""
    <label class="flex items-start gap-3 cursor-pointer">
      <input type="hidden" name={@name} value="false" />
      <input
        type="checkbox"
        name={@name}
        value="true"
        checked={@on}
        class="checkbox checkbox-sm mt-0.5"
        id={"retention-#{@name}"}
      />
      <span class="space-y-0.5">
        <span class="block text-sm font-medium">{@label}</span>
        <span class="block text-xs text-base-content/60">{@help}</span>
      </span>
    </label>
    """
  end

  @impl true
  def render(assigns) do
    ~H"""
    <div class="container flex flex-col mx-auto px-4 py-6" id="console-settings">
      <form id="console-retention-form" phx-submit="save" class="w-full max-w-2xl mx-auto space-y-6">
        <.form_section title={gettext("History")} icon="hero-chart-bar" body_class="space-y-4">
          <p class="text-sm text-base-content/70" id="retention-precision-note">
            {gettext(
              "By default every change is kept at full precision: a number is stored only when it changes (and once a day while it doesn't), so one that changes at every check-in grows by one row per check-in. Nothing is grouped, made coarser or deleted unless ticked here."
            )}
          </p>

          <.switch
            name="grouping"
            on={@on.grouping}
            label={gettext("Group changes into 5-minute points")}
            help={
              gettext(
                "Off by default. Changes within the same 5 minutes become one point (last value, minimum, maximum, average). Applies to new points."
              )
            }
          />

          <.switch
            name="compaction"
            on={@on.compaction}
            label={gettext("Make old history coarser")}
            help={
              gettext(
                "Off by default. Points older than the first age become hourly ones, hourly ones older than the second become daily ones, keeping the last value, minimum, maximum and average. Charts show the same lines, with less detail for old periods."
              )
            }
          />
          <div class="grid gap-3 sm:grid-cols-2 pl-8">
            <label class="fieldset">
              <span class="fieldset-legend mb-1">{gettext("Hourly after (days)")}</span>
              <input type="number" name="raw_days" min="1" max="36500" value={@raw_days} class="input w-full" />
            </label>
            <label class="fieldset">
              <span class="fieldset-legend mb-1">{gettext("Daily after (days)")}</span>
              <input type="number" name="hourly_days" min="1" max="36500" value={@hourly_days} class="input w-full" />
            </label>
          </div>

          <.switch
            name="history_delete"
            on={@on.history_delete}
            label={gettext("Delete daily points older than this")}
            help={gettext("Off by default: nothing is deleted unless ticked.")}
          />
          <label class="fieldset pl-8">
            <span class="fieldset-legend mb-1">{gettext("Days")}</span>
            <input type="number" name="daily_days" min="1" max="36500" value={@daily_days} class="input w-32" />
          </label>
        </.form_section>

        <.form_section title={gettext("Old snapshots")} icon="hero-archive-box" body_class="space-y-3">
          <.switch
            name="snapshots"
            on={@on.snapshots}
            label={gettext("Delete an item a site stopped sending once it is this old")}
            help={gettext("Off by default: nothing is deleted unless ticked.")}
          />
          <label class="fieldset pl-8">
            <span class="fieldset-legend mb-1">{gettext("Days")}</span>
            <input type="number" name="snapshot_days" min="1" max="36500" value={@snapshot_days} class="input w-32" />
          </label>
          <p class="text-xs text-base-content/60">
            {gettext("Deleting a site's data by hand stays on the site's page.")}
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
