defmodule PhoenixKitConsole.Authz do
  @moduledoc """
  The one permission function of the console: `can?(actor, action, resource, context)`.
  Every page and context function asks it, so per-site grants, data sensitivity and services
  slot in later without a sweep.

  Roles (per organisation, `PhoenixKitConsole.Schemas.Membership`):

  | action | owner | admin | member |
  |---|---|---|---|
  | `:view` (the organisation, its sites) | ✓ | ✓ | ✓ |
  | `:approve_link` (link a site into the organisation) | ✓ | ✓ | |
  | `:manage_sites` (revoke a link, accept a restored installation) | ✓ | | |
  | `:manage_members` | ✓ | | |
  | `:view_business` (items a site marks business: revenue, user counts) | ✓ | ✓ | |

  A member sees a site's operational items only (versions, migrations, jobs, uptime).

  `actor` is a user (`%{uuid: …}`); `resource` an organisation or a site (by its
  `org_uuid`). The role is read from the database on every call, never cached.
  """

  alias PhoenixKitConsole.Orgs
  alias PhoenixKitConsole.Schemas.{Org, Site}

  @grants %{
    "owner" => [:view, :approve_link, :manage_sites, :manage_members, :view_business],
    "admin" => [:view, :approve_link, :view_business],
    "member" => [:view]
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
