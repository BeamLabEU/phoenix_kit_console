# The site side moves into this package (2026-12-27)

Part of the #1118 split. Core's `PhoenixKit.ConsoleAgent` (the site half of the console
protocol) moves here, so this package carries both halves and core carries none.

## Why one package with two jobs

The review of #1118 worried that every watched site would have to install the whole
console. The two ways out were a third package (site side only) or one package whose
console half is a switch. We took the switch:

- The two halves share the protocol: `Crypto`, `Envelope`, the message types, the
  capabilities. In one package they can't drift, and a protocol change is one PR.
- The site side is small next to the console, and most of what it needs (Req, Mint,
  WebSockex, Oban) already comes with core.
- A third package would be one more release to keep in step for no user-visible gain.

**Hosting is the module's `enabled?/0`** (`console_enabled`, off by default). With it off
a site is "site only":

| | site only (hosting off) | hosting on |
|---|---|---|
| Settings → Console (Connect, items, notices) | works | works |
| Check-ins, notices, live client, `POST /console/wake` | works | works |
| Admin → Console pages | hidden (the `console` permission's feature check) | shown |
| Protocol routes `/console/api/v1/*`, `/console/link`, live socket | `503 console_disabled` | answer |
| `PruneWorker` (5-minute cron) | returns at once | runs |
| Tables | created, empty | used |

What a site-only install still carries: this package's code, its deps (`mint`,
`websock_adapter`, `req`, `websockex`, `gettext`; all but `websock_adapter` come with core
anyway), the console's tables (one chain builds both halves; splitting the chain would
make switching hosting on a migration), and the cron entry.

## What moved, and what changed on the way

Ported from core's `main` with every console change since 3.13.0 (notices, host items,
the probe, the review fixes):

| core | here |
|---|---|
| `PhoenixKit.ConsoleAgent` | `PhoenixKitConsole.Agent` (`PhoenixKitConsole.notify/2`, `resolve/2` for host code) |
| `PhoenixKit.ConsoleAgent.{CheckIn, CheckInWorker, Client, CoreItems, Items, Link, Live, LiveClient, Notices, WatchdogWorker}` | `PhoenixKitConsole.Agent.*` |
| `PhoenixKit.ConsoleAgent.{Crypto, Envelope}` | `PhoenixKitConsole.{Crypto, Envelope}` |
| `PhoenixKitWeb.ConsoleWakeController` | `PhoenixKitConsole.Web.WakeController`, same path `POST /console/wake` |
| `PhoenixKitWeb.Live.Settings.Console` | `PhoenixKitConsole.Web.ConnectLive`, same path Settings → Console |
| config `:phoenix_kit, console_url / console_items / console_agent_*` | config `:phoenix_kit_console, …` |
| core's supervisor children | `PhoenixKitConsole.children/0` |
| core's watchdog cron | `oban_crons/0` |
| core's key rotation of the link key | `encrypted_columns/0` |

The console's own settings page moved from Settings → Console to Settings → Console
hosting (`/admin/settings/console/hosting`), because Settings → Console is the site's
Connect page, the same address it had in core.

## The link table

`phoenix_kit_console_agent_links` was core's V240. V12 here re-declares it with
`IF NOT EXISTS` and the same definition, so it is a no-op on every existing host and the
builder where core one day stops creating it; `test/phoenix_kit_console/migrations_build_alone_test.exs`
proves the two builds are identical. V12's down keeps the table: it holds the site's key.

Core 3.13 scheduled check-ins as `PhoenixKit.ConsoleAgent.CheckInWorker`. The watchdog
(every 15 minutes) renames the waiting ones to this package's worker, keeping their time,
and schedules any due link with no job at all (core's job ran and was discarded before the
first tick), so a linked site checks in again within 15 minutes of the upgrade.

In site-only mode the console's notification workers (`AlertNotifyWorker`,
`NoticeNotifyWorker`) return at once too: a job queued while hosting was on and run after
it was switched off sends nothing.

## The review findings (#1118, CLAUDE_REVIEW.md)

- **M1, a refused notice could roll back the host's transaction.** `enqueue/2` threw
  through `repo.transaction` for "not shared", "unchanged" and "outbox full", and a throw
  out of a nested transaction marks the host's outer one failed. It now returns values
  under the row lock and writes only when there is something to write. Inside the host's
  transaction the work runs under a SAVEPOINT and never through `repo.transaction`, so a
  database error (a lock timeout) is rolled back to the savepoint, not into the host's
  transaction; `notify/2` / `resolve/2` rescue and catch everything into
  `{:error, :unavailable}`.
- **M2, a refused notice was re-sent for ever.** A refused key was marked unknown, so the
  next identical call queued it again and brought the check-in forward. The refused text
  is now remembered with a one-hour back-off: the same text is "unchanged" until then, new
  text goes at once.
- **M10, exits escaped item declaration.** `Items.declare/0`, `module_items/1` and
  `safe_key/1` rescued raises only; they now catch exits and throws too.
- **L1, the key cache grew without bound.** `remember/3` dropped only closed keys past
  200; it now drops, oldest first, resolved, then refused, then unknown, then open keys,
  never the key just written, on every write (`discard/1` too). It remembers when an open
  or unknown key had to go (`notice_keys_overflow`), so a resolve of such a key still
  reaches the console. Past 200 keys refused for good the back-off of the oldest is
  forgotten too: bounded by the outbox caps, not by the cache.

Each has a test in `test/phoenix_kit_console/agent/review_findings_test.exs` that fails on
core's code.

## Versions

- Floor: stays `>= 3.13.0 and < 4.0.0` in this PR (a floor names only released cores).
  It must move to the core release without `PhoenixKit.ConsoleAgent` when that is cut:
  on core 3.13 both site sides would run on the same link row. The test that proves the
  new core is the one this runs on is tagged `:needs_unreleased_core`.
- The released console 0.1.0 accepts core `< 4.0` and calls
  `PhoenixKit.ConsoleAgent.Crypto` / `Envelope`, so it breaks on the new core: console 0.2
  ships together with that core release. Retiring 0.1.0 on Hex is Max's call.
- Sites still on core 3.13 (its own site side) link to and check in with this console as
  before: the protocol did not change.
