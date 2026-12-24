# PhoenixKit Console

Link your PhoenixKit sites to one place and watch them together. This package is the
**console**: install it on the site people sign in to (phoenixkit.eu, or your own). The
**site** side ships in core: on any PhoenixKit site, Settings → Console → Connect.

Monitoring only for now: a console sees what each site chooses to share and can't change
anything on a site.

## What a person sees

All pages are in the admin area, behind the `console` permission:

- **Console** (`/admin/console`): a card per site with its state (online, live, needs
  attention, not checking in, copy detected, back from a restore) and an "Add site"
  card. Each site is also a subtab in the sidebar. Someone in several organisations sees
  the cards under each organisation's name, with a link to its Team page (a team
  organisation shows even before its first site). Unlinked sites (revoked, or forgotten
  by the site) are listed under their organisation, collapsed and read-only.
- **New organisation** (`/admin/console/orgs/new`): starts a team organisation (at most
  10 an hour per person), so a team can be set up before any site joins it. Its Team page
  is `/admin/console/orgs/:id/team`.
- **A site** (`/admin/console/sites/:id`):
  - **Overview:** a status line (Live, or the last check-in), the site's details (name,
    logo, address, time zone, sign-up), and what it shares from core (versions,
    migrations, failed jobs, job queues, users).
  - **A tab per module that shares something**, e.g. **Web Analytics**: the module's own
    report, asked from the site for the period you pick. When this console doesn't have
    that module installed, a plain view with a note to install it.
  - **Team:** the organisation's people and invitations.
  - **Settings:** details, key fingerprints, accepting a restored install, revoking.
- **Linking** (`/admin/console/link`): the approval page a site's admin is sent to.

### Teams

Sites belong to an organisation; everyone gets a personal one. Three levels:

| Level | Can |
|---|---|
| **Owner** | everything: the team, and linking and revoking sites |
| **Operator** | sees everything and can approve new sites into the organisation |
| **Viewer** | sees everything, changes nothing |

People are invited by email and join when they next open the console with that
(confirmed) address. Admins of the console's own site (Owner, or the Users permission)
pick people from a search; everyone else types an email and is never told whether it has
an account. Every check goes through `PhoenixKitConsole.Authz.can?/4`.

On a public console, give the role new accounts get the `console` permission.

Before deleting a team owner's account, make sure another owner can take over.
When account deletion removes the last owner, the console retires the organisation,
revokes its site links, clears its snapshots and cancels outstanding invitations
and approvals. A team with another owner keeps its sites.

## The protocol

At the root of the console's site, whatever its PhoenixKit URL prefix (`console` is a
reserved prefix):

| | |
|---|---|
| `GET /console/link?…` | where a site sends its admin; forwards to the approval page |
| `POST /console/api/v1/link/exchange` | the site trades the approved code for its link |
| `POST /console/api/v1/check-in` | the heartbeat plus the items the site shares |
| `POST /console/api/v1/unlink` | the site forgot its link |
| `GET /console/api/v1/live` | the WebSocket a site opens while someone watches it |

Every request but `GET /console/api/v1/hello` (unsigned: "a console answers here", the
protocols and the limits, asked by a site before it sends its admin to link) is signed
with the site's Ed25519 key (`PhoenixKit.ConsoleAgent.Envelope`) and sent as `application/octet-stream`, so the host's `Plug.Parsers` passes the body
through and the signature covers exactly the bytes received. The chain token in each
check-in lets the console tell a copied database (staging made from production) or a
restore from backup from the real site; only hashes of tokens are stored.

A site can declare up to 200 shared items in its manifest. A larger manifest is
refused on its own (`"refused": {"manifest": "too_large"}` in a 200 reply): the
heartbeat still counts, the values wait, and the console keeps the previous
manifest and snapshots until a manifest within the limit arrives.

**Live view.** Nothing stays open while nobody watches. When someone opens a site, the
console sends a signed wake-up to the site (`POST <site>/<prefix>/console/wake`, the path
the site reports in its check-ins), and
the site opens the WebSocket within about a second. A site the console can't reach (a dev
box, a firewall) goes live at its next check-in instead, and its admin can choose
"Always stay connected".

## Configuration

Linking requires working PhoenixKit integration encryption. Configure a stable
`config :phoenix_kit, :integrations_encryption_key` secret on every console node
or use core's `secret_key_base` fallback. Keep the same secret across deployments.
The console refuses to create its signing key in plaintext.

The following console settings are optional.

```elixir
config :phoenix_kit_console,
  # Sites with plain http:// addresses (development consoles). Otherwise only localhost.
  allow_http_sites: false,
  # Hosts the console may call even though they resolve to private addresses.
  egress_allow_hosts: [],
  # Encrypt every stored snapshot, not only personal data (needs PhoenixKit's encryption key).
  encrypt_snapshots: false,
  # Days before an item the site stopped sending is deleted.
  snapshot_retention_days: 30,
  # Extra report renderers, by name.
  renderers: %{}
```

## Installation

```elixir
{:phoenix_kit_console, "~> 0.1"}
```

Run `mix phoenix_kit.update` in the host, apply the generated migration with
`mix ecto.migrate` if prompted, then enable Console in Admin → Modules.

Disabling Console temporarily returns HTTP 503 on protocol routes and closes
live streams. Existing sites retry and can resume after re-enabling. To stop
a site permanently, revoke its link in the site's Settings tab.

## Development

Needs core 3.13.0 or later (the first release with the site side of the protocol), from
Hex. With PostgreSQL running:

```sh
mix deps.get
MIX_ENV=test mix test.setup
mix test
```

Set `PGDATABASE` to use an existing test database and skip the setup command. To build
against a local core checkout instead, export `PHOENIX_KIT_PATH=../phoenix_kit` first.

## License

MIT — see [LICENSE](LICENSE) for details.

## Links

- [GitHub](https://github.com/BeamLabEU/phoenix_kit_console)
- [PhoenixKit](https://github.com/BeamLabEU/phoenix_kit)
