# 0.2.0: second review

- **Date:** 2026-12-27
- **Range:** `v0.1.0..c270fac` (the prepared release: version bump, core 3.14.1 floor,
  CHANGELOG, and the first review's fixes). Reviewed by three area readers (the site
  side; the protocol half and storage; organisations and pages) plus a separate pass over
  packaging, migrations and the docs. The fixes are in the commit that adds this file.
- **State:** ready, not published and not tagged; waiting for the maintainer.
- **Reviewer:** Vibe (Mistral). First review: `CLAUDE_REVIEW.md` in this folder.

## Verified: the first review's fixes

Every fix the first review claims was re-checked in the code and its tests, and all hold —
with two exceptions, which had gaps and are fixed below (F1, F2, F4):

- The held-back item (`Agent.Items.held/3`): 15-minute hold, hold while the module raises,
  heartbeat-only on `:failed`, tombstones excluding held keys — correct for keys with an
  acknowledged entry or a sent mark. **Gap:** keys with neither (F1, F2).
- Check-in failure counting, back-off and the lease snooze; `notify/2` / `resolve/2` not
  touching `oban_jobs` inside a host transaction (savepoint + `in_transaction?` guard);
  the live client giving up after repeated drops and releasing its lease.
- The alerts sweep counting quiet time from when the console came back
  (`later(hosting_since())`) — no false "stopped checking in" after hosting off/on.
- `PruneWorker.run_steps/1` running every step and re-raising the first failure at the end.
- History reads down the index (lateral join, recursive CTE, SQL folding).
- The page fixes: report renewal state, hold-end text, self-closing `<details>`
  (`phx-mounted={JS.ignore_attributes("open")}`), invalid notice id, forged org name, odd
  `/console/link` query, keyboard focus, equal column titles, the stale banner beside
  "Live", chart axis formatting, both untranslated texts (all 23 `translatable_labels/0`
  entries present in `et` and `ru`).
- Packaging: `source_ref: "v#{@version}"` (tags are v-prefixed), core floor
  `>= 3.14.1 and < 4.0.0`, `encrypted_columns/0` as `@impl`.
- Migrations V7–V12: schema-qualified statements, prefix validated, existence checks
  anchored to the target schema, the retire trigger one shared text, V12's table matching
  core's V240 column-for-column (verified against core's reference SQL), `down 12` an
  explicit no-op that keeps the table.
- Protocol invariants: signature before nonce claim in all four entry points, per-link
  check-in limit counted after verification, the two-transaction check-in (payload
  re-locks and requires active at the same head; failures defer everything, never ack),
  notices once per `(link_uuid, event_id)` under a savepoint, caps neither acked nor
  refused, history and retention opt-in and default-off.

Baseline before any change: `mix test` with PostgreSQL, core 3.14.1 from Hex —
**568 tests, 0 failures**, matching the first review's claim.

## Fixed in this review

### BUG - HIGH

- **F1 — The held-item fix's unknown-entry path silenced the whole check-in, indefinitely.**
  On a site upgraded from core 3.13 (whose agent kept `settings["sent"]` but never
  `settings["manifest"]`), an item that is on but not declared and whose module **raises**
  (`:partial` bypasses the 15-minute window) had no known entry, so `add_to_body/3` sent
  the heartbeat alone — no manifest, no items, for every key. No manifest is ever sent, so
  no entry is ever kept, so the condition self-locks: all sharing stops silently for as
  long as that module raises, on the exact upgrade path this release moves sites along.
  The console still sees heartbeats, so no alert fires; the data just freezes.
  **Fix:** `held/3` returns the unknown keys explicitly; while any exists, no manifest goes
  (storing one would drop the key and delete its data) but the other items keep flowing,
  classified by the manifest the console holds, and every held key stays out of the
  tombstones. When the module declares again the manifest goes out as usual.
  (`agent/items.ex`: `held/3`, `add_items_without_manifest/6`, `preview/1`.)

### BUG - MEDIUM

- **F2 — A key in a sent-but-unacknowledged manifest was withdrawn immediately.** The
  console stores the payload *before* answering; a lost reply leaves it holding keys the
  site has no record of (`sent`/entries are written only on ack). A module blip in that
  window dropped the key from the next manifest, and the console deleted its snapshot and
  history — the same harm class as the first review's HIGH, in the window its bookkeeping
  could not see. **Fix:** `Items.record_sent_manifest/2` records the keys of a manifest
  actually sent (before the post); `held/3` treats them as unknown and holds them. A key
  never sent and in no sent manifest still does not freeze the manifest (pinned by test).
- **F3 — Quarantine `:adopt` did not verify the next token.** The tokenless clause checks
  `hn == candidate_next_hash`; the token-presenting clause checked only the presented
  hash. A copy holding the accepted *presented* token but another *next* (its own
  `chain_next` never committed, so it minted its own) was adopted, took the head, and the
  owner's accepted installation was then forked out — the exact copy/restore threat the
  flow exists for. **Fix:** the clause now requires the accepted pair whole
  (`check_ins.ex` `verdict/3`); safe because a held site resends the same pair
  (`commit_next/1` sets it once, held replies never rotate). Regression test in
  `check_ins_test.exs`.
- **F4 — Notices: rises during a hold were never told, contradicting the first review's
  claimed fix.** Three holes: (a) a rise of an already-told incident while held left the
  row untouched — never told, ever; (b) a cooldown notice that rose while held had its
  `notify_after` cleared and was never swept; (c) only plain cooldown notices survived.
  **Fix:** `held/2` records both to go out at the hold's end (`delivery "cooldown"`,
  `notify_after = notices_held_until`); the sweep already re-runs `decide`, so the
  flooding re-check keeps it self-limiting. A resolve normalizes the delivery back to
  `sent`. The page label distinguishes "told already; the rise goes out when the hold
  ends" (new gettext string, `et`/`ru` filled). New incidents during a hold remain
  page-only — see "Not fixed".

### IMPROVEMENT - MEDIUM

- **F5 — Unlink notices had no per-link rate limit.** Each takes the organisation's row
  lock; only the per-address caps bounded them. **Fix:** `unlinks_per_minute` (default 30,
  counted after the signature verifies, as check-ins do), test config raised, AGENTS.md
  updated.

### NITPICK (fixed)

- `CheckIn.backoff/1` raised `ArithmeticError` on `failures = 0` (`Integer.pow(2, -1)`);
  now `max(failures - 1, 0)`, spec widened, test added.
- `schemas/org.ex` validated the name length in graphemes while `varchar(200)` counts code
  points; now `count: :codepoints` (as `invite.ex` already did).
- `Orgs.update_role/2` ignored the `update_all` result and announced a role change for a
  membership deleted meanwhile; now answers `{:error, :not_found}` like `delete/2`.
- `Orgs.with_lock/2` and `Identity.ensure_encrypted_key/0` matched `{:ok, result}` on the
  transaction — a rollback inside the fun crashed with `MatchError`; both now return the
  error tuple.
- `Sites.short_url/1` hid ports 80 and 443 regardless of scheme (`http://host:443` showed
  as bare `host`); only the scheme's own default port is hidden now, with tests.
- `ConnectLive`'s linking callback runs in `handle_params`, which core's SecurityGate hook
  (handle_event only) does not cover; the callback now re-checks
  `SecurityGate.allowed?/1`.
- `up_v1_statements/1` was the only migration step without `Helpers.validate_prefix!/1`.
- AGENTS.md: the rate-limit paragraph now says the backend is per node (ETS), and the
  "no token values in the database" bullet is scoped to the console half (the site's own
  link row holds chain tokens in plaintext by protocol).
- CHANGELOG: a stray blank line split the Changed list; Fixed bullets added for F1, F3, F4.

## Not fixed (with reasons)

- **IMPROVEMENT - MEDIUM: declaration callbacks run with no timeout.**
  `console_items/0` / `module_key/0` are called directly in the check-in (or LiveView)
  process, unlike collectors (3–15 s under `Task`). A callback that *blocks* (a DB query
  waiting on a row lock) hangs the check-in past its 60 s lease; the watchdog reschedules
  every 15 min, each new job hangs identically, stuck rows accumulate, and the console
  raises a false "stopped checking in". Recommended: run each declaration callback under
  `Task.Supervisor.async_nolink` + bounded `Task.yield` (as `collect_all` does), treating a
  timeout as `:failed` (host) / `:partial` (module). Not fixed here: it touches the
  check-in path and the settings page and deserves its own careful change.
- **IMPROVEMENT - MEDIUM (design question): new incidents during a notification hold are
  never told.** They are stored, shown on the page, marked `held`, acked (the site forgets
  them) — and nobody is ever told of them; the owners get one "site notices held"
  notification. The moduledoc reads as deliberate ("marked `held`, and nobody is told"),
  and draining the backlog at the hold's end would burst up to the hourly limit. If the
  backlog should drain (self-limited by the flooding re-check), it is a one-clause change
  in `held/2`; maintainer's call.
- **NITPICK: `Agent.start_linking/3` check-then-act on `no_other_link`** — two concurrent
  starts can both pass and leave two `enrolling` rows. Needs a partial unique index (a
  migration) or a lock around check+insert; low impact (`current_link` prefers
  non-enrolling, the next start cleans up).
- **NITPICK: `Alerts.set_muted/4` checks no permission**, though the module's rule is that
  context functions check themselves (its moduledoc says "anyone who sees the site may").
  Impact is self-only and inert — a mute row for someone who is not a recipient changes
  nothing — but either the `Authz.can?(user, :view, site)` check or a moduledoc note is
  worth having.
- **NITPICK: `TeamLive`'s `can_search` is decided once at mount**; a right revoked
  mid-session persists until remount (invite-only impact; the invitee must still accept).
- **NITPICK: the 15-minute hold measures from the first miss** and the `missing` map is
  written only on ack, so an item that flaps (missing → declared → missing) across a
  reply-loss gap can be withdrawn without a fresh hold.
- **NITPICK: releasing a hold early does not accelerate** notices waiting for its end
  (`notify_after` still points at the original end) — pre-existing for sweep-extended
  cooldowns too.
- **NITPICK: rate limits are per node** (ETS backend), so they multiply by the node count
  on a multi-node console; now documented in AGENTS.md.

## Checks

| Check | Result |
|---|---|
| `mix test` with PostgreSQL, core 3.14.1 from Hex, after the fixes | 574 tests, 0 failures (baseline 568; +6 regression tests) |
| `mix precommit` (compile --warnings-as-errors, deps.unlock, hex.audit, format, credo --strict, dialyzer) | passes |
| New regression tests | `review_findings_test.exs` (unknown-entry silence, reply-loss hold, no-freeze), `check_ins_test.exs` (adopt only with the accepted pair; unlink per-link limit), `notices_test.exs` (rise told at hold end; cooldown rise told at hold end), `agent_flow_test.exs` (`backoff(0)`), `module_test.exs` (scheme-correct ports) |
| Gettext | new label extracted; `et` and `ru` `msgstr` filled, `en` empty, no fuzzy |

Not checked: two real servers and the pages in a browser (as with the first review); the
upgrade path was verified by code reading and unit/integration tests, not by upgrading a
real 3.13 site.
