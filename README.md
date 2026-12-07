# PhoenixKit Console

Link your PhoenixKit sites to one place and see them together. This package is the
**console**: install it on the site that people sign in to (phoenixkit.eu, or your own).
The **site** side ships in core: on any PhoenixKit site, Settings → Console → Connect.

## What a person sees

- `/dashboard/console`: their organisations (everyone gets a personal one), each
  organisation's sites with their state (online, not checking in, waiting for the first
  check-in, copy detected, came back from a restore, revoked, unlinked), a site's page, and
  the members.
- `/dashboard/console/link`: the approval page a site's admin is sent to when linking.

Roles per organisation: **owner** (everything: members, revoking a site, accepting a
restored installation), **admin** (links sites, sees everything), **member** (sees).
Several owners are allowed; the last owner can't be removed. All checks go through
`PhoenixKitConsole.Authz.can?/4`.

## The protocol

At the root of the console's site, whatever its PhoenixKit URL prefix:

| | |
|---|---|
| `GET /console/link?…` | where a site sends its admin; forwards to the approval page |
| `POST /console/api/v1/link/exchange` | the site trades the approved code for its link |
| `POST /console/api/v1/check-in` | the heartbeat (and, later, everything else) |
| `POST /console/api/v1/unlink` | the site forgot its link |

Every request is signed with the site's Ed25519 key (`PhoenixKit.ConsoleAgent.Envelope`)
and sent as `application/octet-stream`, so the host's `Plug.Parsers` passes the body
through and the signature covers exactly the bytes received. The chain token in each
check-in lets the console tell a copied database (staging made from production) or a
restore from backup from the real site; only hashes of tokens are stored.

Sites with plain `http://` addresses can link only from `localhost`, unless
`config :phoenix_kit_console, allow_http_sites: true` (development consoles).

## Installation

```elixir
{:phoenix_kit_console, "~> 0.1"}
```

then `mix phoenix_kit.update` (creates the tables) and switch the module on in Admin →
Modules.

## Development

Against a local core: `PHOENIX_KIT_PATH=../phoenix_kit mix test`. The suite needs
PostgreSQL (`PGDATABASE` to point it at an existing database).
