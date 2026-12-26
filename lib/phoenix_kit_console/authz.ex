defmodule PhoenixKitConsole.Authz do
  @moduledoc """
  The one permission function of the console: `can?(actor, action, resource, context)`.
  Every page and context function asks it, so per-site grants, data sensitivity and services
  slot in later without a sweep.

  Three levels (per organisation, `PhoenixKitConsole.Schemas.Membership`):

  | action | owner | operator | viewer |
  |---|---|---|---|
  | `:view` (the organisation, its sites, everything they share) | ✓ | ✓ | ✓ |
  | `:view_business` (items a site marks business: revenue, user counts) | ✓ | ✓ | ✓ |
  | `:send_commands` (actions on a site, once there are any) | ✓ | ✓ | |
  | `:approve_link` (link a site into the organisation) | ✓ | ✓ | |
  | `:receive_alerts` (a site's alerts, `PhoenixKitConsole.Alerts`) | ✓ | ✓ | |
  | `:manage_sites` (revoke a link, accept a restored installation) | ✓ | | |
  | `:manage_alerts` (a site's alerts on or off for everyone) | ✓ | | |
  | `:manage_members` | ✓ | | |

  `:view_business` stays a separate action so a narrower level can be added later
  without touching the pages.

  `actor` is a user (`%{uuid: …}`); `resource` an organisation or a site (by its
  `org_uuid`). The role is read from the database on every call, never cached.
  """

  alias PhoenixKitConsole.Orgs
  alias PhoenixKitConsole.Schemas.{Org, Site}

  @grants %{
    "owner" => [
      :view,
      :view_business,
      :send_commands,
      :approve_link,
      :receive_alerts,
      :manage_sites,
      :manage_alerts,
      :manage_members
    ],
    "operator" => [:view, :view_business, :send_commands, :approve_link, :receive_alerts],
    "viewer" => [:view, :view_business]
  }

  @doc "Whether `actor` may do `action` on `resource`."
  @spec can?(map() | nil, atom(), Org.t() | Site.t() | map(), map()) :: boolean()
  def can?(actor, action, resource, context \\ %{})

  def can?(%{uuid: user_uuid}, action, resource, _context) when is_binary(user_uuid) do
    case org_uuid(resource) do
      nil -> false
      org_uuid -> action in Map.get(@grants, Orgs.role(org_uuid, user_uuid), [])
    end
  end

  def can?(_actor, _action, _resource, _context), do: false

  @doc "The actions a role grants."
  @spec grants(String.t()) :: [atom()]
  def grants(role), do: Map.get(@grants, role, [])

  defp org_uuid(%Org{uuid: uuid}), do: uuid
  defp org_uuid(%Site{org_uuid: uuid}), do: uuid
  defp org_uuid(%{org_uuid: uuid}) when is_binary(uuid), do: uuid
  defp org_uuid(_), do: nil
end
