# Changelog

## 0.2.0 - 2026-12-27

This release holds both halves of PhoenixKit Console. The site side (Settings → Console,
check-ins, the live view) moved here from core.

### Upgrading

- **Needs PhoenixKit core 3.14.1 or later.** 0.1.0 doesn't work on core 3.14: move both
  together.
- **A linked site must add this package** (`{:phoenix_kit_console, "~> 0.2"}`); core 3.14 no
  longer checks in by itself. The link, its keys and the check-ins already scheduled carry
  over, and the site checks in again within 15 minutes.
- Run `mix phoenix_kit.update` (this package's migrations V8 to V12).
- On a site, `console_url`, `console_allow_http` and `console_items` moved from
  `config :phoenix_kit` to `config :phoenix_kit_console`.
- A site that only links to a console leaves the module switched off (Admin → Modules →
  Console). The console's pages, protocol and jobs then do nothing.

### Added

- **The site side**: connect from Settings → Console, signed check-ins, the choice of what
  to share, pause and resume, and the wake-up call that starts the live view.
- **Notices.** A site's own code tells its console that something happened
  (`PhoenixKitConsole.notify/2`) and that it is over (`resolve/2`). Owners and operators are
  told through core's notifications, with a type for each level. Owners can block a site's
  notices or set the lowest level that tells anyone.
- **An alert when a site stops checking in**, which each person can mute and an owner can
  switch off.
- **History**: sparklines and charts of a site's numbers, at full precision, for up to 50
  numbers per site.
- **A Custom tab** for the items a site's own application shares.
- **Organisation pages**: start a team before its first site, rename it, leave it, delete it.
- **Admin → Settings → Console**, with switches for deleting old data and making history
  coarser.
- **Any site can link**: `GET /console/api/v1/hello` tells a site what the console takes,
  and requests, links, invitations and new organisations have limits.
- Core re-encrypts the package's stored keys when the integration key is rotated
  (`encrypted_columns/0`).

### Changed

- **Nothing a site shared is deleted on a schedule** unless an admin switches it on.
- An invitation waits for Accept or Decline. Opening a page no longer joins an organisation.
- When a site unlinks itself, the console keeps what it shared until an owner deletes it.
  An unlink notice must continue the site's chain of tokens, so a copy of the database can't
  unlink the real site.
- JSON is handled by Elixir's built-in `JSON` module.
- The clean-up job runs every step even when one fails, alerts and notices first.
- An item whose module goes missing on a site is kept for 15 minutes before the console is
  told to delete it. Switching an item off still deletes it at once.

### Fixed

- An unlink notice from a forked or quarantined link no longer unlinks the site.
- The access-level picker shows where the keyboard focus is, and `GET /console/link`
  no longer fails on an odd query string.
- On a site upgraded from core 3.13, an item whose module raises and whose manifest entry
  was never kept silenced the whole check-in (only the heartbeat went, indefinitely). The
  other items now keep flowing, without a manifest, until the module declares again.
- A copy holding an accepted installation's presented token but another next token could
  take the head of a quarantined link; only the accepted pair is adopted now.
- A notice that rose while its site was held (over its notification limit) was never told
  of the rise; it goes out when the hold ends now, as a cooldown notice does.

## 0.1.0 - 2026-12-20

- Link PhoenixKit sites, monitor signed check-ins and detect copies and restores.
- View live updates, shared items and module reports from the admin console.
- Manage organisations, team invitations and owner, operator and viewer roles.
- Use the console in English, Estonian and Russian.
