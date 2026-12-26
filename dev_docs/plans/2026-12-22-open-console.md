# Opening the console to any site — plan (2026-12-22)

Context: the console was built for one owner's own sites (both sides trusted). The goal now
is a console hosted on phoenixkit.eu that **any** PhoenixKit site can link to, with paid
services later. So every site is untrusted, possibly hostile, and the console must keep
working for everyone else when one site misbehaves. Also asked for: never lose the
heartbeat, prioritise what a site sends, and keep **history** (users, visitors… over time)
without storing millions of identical points.

Two repos: `phoenix_kit_console` (the console) and core's `PhoenixKit.ConsoleAgent` (the
site side, `phoenix_kit/lib/phoenix_kit/console_agent/`). Protocol version stays 1; every
change below is additive and an old site / old console keeps working.

## What exists today (verified in the code)

- Signed envelopes (Ed25519, core `Envelope`), nonces claimed after verification, hashed
  chain tokens with fork/quarantine detection, row lock per link. Sound.
- Per-IP limit 600 req/min on the API (`ApiController.with_body/2`), body read capped at
  256 KB before anything is parsed, protocol routes outside the session pipeline.
- Egress guard for the wake-up call (`Egress.check/1`: https, port 443, public addresses
  only, pinned IP, no redirects). The SSRF worry is already handled for the only call the
  console starts.
- Snapshots: latest value per item (`(site_uuid, item_key)` unique). Limits: 100 items per
  check-in (`@max_items`), 200 stored keys per site (`@max_per_site`, new keys past it
  silently skipped in map order), 200 manifest entries (`@max_manifest`; **more rolls back
  the whole check-in, including the chain advance and last-seen**), 64 KB per item body
  (stored as "not stored: larger than 64 KB"), 256 KB per kept report.
- Site side: at most 200 items enabled (`Items.@max_enabled`), items marked "sent" only
  after the console acks (`Items.after_ack/3`), tombstones for switched-off items.
- No history: nothing older than the latest value is kept.

## Problems

1. **Heartbeat can be lost.** (a) A manifest over 200 entries rolls back the check-in, so
   the site looks dead though it is alive. (b) A body over 256 KB is refused with 413 before
   it can be verified, and the site sends the same oversized body every minute: dark
   forever. The site builds the body with no size budget at all.
2. **Silent drops, no priority.** Items past 100 per check-in or past 200 keys per site are
   dropped in map order. The site still marks them sent, so an hourly/daily item is gone
   until its next period, and nobody is told.
3. **Untrusted-site gaps** (to be confirmed by the pass): no per-link rate limit (a leaked
   or hostile but valid key can check in 600×/min from one IP, each doing a locked
   transaction and up to 200 upserts); no limit on how much a single org/site can store
   over time once history exists; snapshot keys from items not in the manifest are stored
   (the manifest is the declaration, but values for undeclared keys are kept with
   `personal?: false` — a site that "forgets" to declare `personal_data` gets plaintext);
   reply/limit numbers are constants the site can't learn.
4. **No history.**

## Design

### 1. Heartbeat first (console)

Split the check-in into two steps inside the same request:

1. **Chain + heartbeat** — verify, claim nonce, lock link, decide the verdict, rotate the
   chain, write `last_check_in_at`/site status/version/name. Commit.
2. **Payload** — manifest, tombstones, items, history. Its own transaction. A failure here
   (bad manifest, too many items, a constraint, anything raised) is caught, logged as a
   short reason, recorded on the link (`payload_error`, `payload_error_at`) and reported in
   the reply; it never undoes step 1 and never turns the reply into an error.

Manifest over the limit: not stored, not acknowledged (so the site keeps sending it), and
**no item values stored** for that check-in (we can't classify them without a manifest);
the reply says `"refused": {"manifest": "too_large", "limit": 200}` and the site card shows
"This site shares more items than this console accepts (N > 200): only its status is
shown." Keeps the existing rule "never ack a partial manifest".

### 2. Limits the site can learn, and a body budget (site + console)

- The console's ack reply gains `"limits": {"body": 262144, "items": 200, "item": 65536,
  "manifest": 200}` (its real constants). Core stores them on the link (`settings`), falls
  back to today's numbers for an older console.
- Core builds the check-in **within a byte budget** (`body` limit minus a margin, 90 %):
  the heartbeat fields first, then tombstones, then items in priority order until the
  budget or the item count is reached. Items left out are simply not in the body; because
  "sent" is only recorded for what was sent and acked, they stay due and go next time.
  An item whose own encoding is over the `item` limit is replaced by
  `%{"kind" => k, "attention" => "error", "error" => "too large to send (N KB)"}` so the
  card says why instead of the whole check-in failing.
- The manifest itself counts against the budget; if the manifest alone exceeds it the
  site sends the heartbeat without items or manifest (the card already shows the refusal).

### 3. Priority (site declares, both sides honour)

- Optional item field `priority: :high | :normal | :low` (default `:normal`; core's own
  status items `:high`). Order when cutting: tombstones (tiny, must go), core items, items
  whose last attention was `error`/`warning`, then `:high` → `:normal` → `:low`, then
  `check_in` cadence before `hourly`/`daily` (stale-sensitive first), then key (stable).
- Console applies the same order if it still has to cut (an older site, or a hostile one):
  it orders by the manifest's `priority` and core source, stores the first N, and replies
  `"deferred": [keys]` (at most 200 keys). Core treats deferred keys as **not sent**
  (`after_ack` excludes them), so they go again next check-in.
- The console counts what it deferred or refused per link (`skipped_items`,
  `skipped_at`) and the site card shows "12 items were held back last check-in".

### 4. Storage hygiene (console)

- Values only for keys the stored manifest declares (plus core's heartbeat-adjacent keys
  if any). A value for an undeclared key is skipped and counted, never stored as
  non-personal. (Old sites always send the manifest before or with items — check.)
- When a manifest is stored, snapshots for keys it no longer declares are deleted (today
  only reports are), so the 200-keys-per-site cap can't fill with orphans.

### 5. Hostile-site pass (console)

- **Per-link rate limit** after the signature verifies (so nobody can spend another site's
  budget by naming its link id): at most 6 check-ins a minute per link (the site's own
  clock asks for one a minute; "Check in now" adds a few). Over it: `429 rate_limited`
  with `next_delay`, no DB work. Same idea for `unlink` (cheap anyway) and `exchange`
  (already code-bound).
- **Per-org storage ceiling** for history (below) and a per-site points-per-day ceiling.
- Keep the per-IP limit; add a smaller per-IP limit for **unauthenticated failures**
  (bad signature / unknown link: 60/min) so a scanner can't make the console verify
  signatures at 600/min/IP.
- Review checklist (verify, fix what fails, add a test each): every string a site sends
  reaches a page only HEEx-escaped (grep `raw`, `Phoenix.HTML`), every href built from site
  data is http(s) only (site URL is validated at link time and never updated from a
  check-in — keep it that way), JSON nesting/size bombs inside the 256 KB (Jason handles
  depth; count map sizes before walking), a manifest entry or item with huge numbers or
  floats (NaN/inf in JSON are invalid, but 1e308 is not), `collected_at` bounds (done),
  live socket frame and message rate (256 KB, 4 pending — add a per-socket message rate),
  report answers (256 KB), org isolation (`Context.assign_site/2` + `Authz` on every page
  and event that takes a site id; tests with a second org), link-request flood (approval
  limit index exists — confirm the limit), nonce table growth (pruned every 5 min —
  confirm bound per link).

### 6. History (console)

New table `phoenix_kit_console_history` (migration V8), for numeric items only (`:stat`
values, and each point of an `:attention`-free gauge). One row is a **segment**:

| column | |
|---|---|
| `uuid` | UUIDv7 pk |
| `site_uuid` | FK sites, on delete cascade |
| `item_key` | varchar(120) |
| `resolution` | smallint: 0 raw, 1 hour, 2 day |
| `from_at`, `to_at` | timestamps (UTC, seconds) |
| `first`, `last`, `min`, `max` | double precision |
| `sum` | double precision, `count` integer (avg = sum / count) |

Unique index `(site_uuid, item_key, resolution, from_at)`; index `(site_uuid, item_key,
to_at)`; index `(resolution, to_at)` for compaction.

**Write (on change):** for each stored stat value `v` at `t`: read the key's latest raw
segment (one indexed query per key; batched per check-in). If `v == last` and
`min == max` (a constant run), extend it: `to_at = t, count += 1, sum += v`. Else if
`t` falls in the same 5-minute bucket as the segment's `from_at`, fold it in
(`last, min, max, sum, count`). Else insert a new raw segment. "5 users for half a year"
is one row; a busy gauge is at most one row per 5 minutes.

**Compaction (the 5-minute prune cron):** raw segments ending more than 7 days ago are
merged into hourly segments (consecutive rows within one hour → one row; a constant run
longer than an hour stays as one row); hourly segments ending more than 90 days ago into
daily ones; daily kept 2 years. All three ages are config (`history_raw_days`,
`history_hourly_days`, `history_daily_days`) — a per-org override column can come with paid
plans later (not built now). Done in bounded batches per run.

**Ceilings:** at most 200 keys per site (the manifest cap) and at most 600 new raw
segments per site per day (over it: fold into the current segment regardless of bucket,
count it in `skipped`), so one site can't grow the table without bound.

**Read:** `History.series(site_uuid, key, period)` picks the resolution that covers the
period (24 h → raw, 30 d → hour, longer → day, mixing the finer data for the recent part),
returns `[{t, value}]` points (segment `last` at `to_at`, plus `from_at` for a constant
run so the line is flat). The site's item card for a stat gets a sparkline
(`PhoenixKitWeb.Components.Core.Chart.sparkline/1`, no JS) and a period switch on the
item's detail (24 h / 7 d / 30 d / 1 y) drawn with `line_chart/1`.

Deleting: an unlinked site's history goes with its snapshots (purge), a switched-off item's
history goes with its tombstone. Personal-data items: no history (they're encrypted
snapshots; a number flagged personal is rare — skip it).

### 7. Connect checks a console answers (core + console)

- Console: `GET /console/api/v1/hello` (no auth, rate-limited like the API, answers only
  while the module is enabled): `{"console": "phoenix_kit_console", "protocols": [1],
  "limits": {...}}` plus a short cache header.
- Core: `ConsoleAgent.start_linking/3` first GETs `<console>/console/api/v1/hello` with a 5 s
  timeout through the existing `Client` (https only, no redirects, reply ≤ 16 KB). No
  answer, not JSON, or no protocol in common → `{:error, :no_console}` /
  `{:error, :protocol_mismatch}`, **before** the enrolling row is written. Settings →
  Console shows "No PhoenixKit Console answers at <address> (yet)" / "That console speaks
  a newer protocol: update PhoenixKit". The default address keeps working the day
  phoenixkit.eu installs the module.
- Not for `localhost`/dev: same rules as the existing `normalize_console_url` (it already
  allows http for localhost).

## Not doing (now)

Per-org plans/quotas UI, commands, services, key rotation, history for `:series`/`:table`
items (a series already carries its own window), a separate time-series database.

## Tests

Console: heartbeat survives a manifest of 201 and a payload that raises; per-link limit
after verification; failures-only per-IP limit; deferred keys in the reply and their order;
undeclared keys skipped; orphan snapshots dropped with a new manifest; hello endpoint;
history write (constant run → one row; changing → ≤1 per bucket; daily ceiling),
compaction (raw → hour → day, constant runs kept), read at each period; org isolation on
the new chart event. Core: body budget (big items deferred, tombstones always in, oversized
item replaced by an error entry), priority order, `after_ack` with `deferred`, limits from
the reply, `start_linking` refused with no console / old protocol, and still linking when
hello answers.

## Questions for reviewers

1. Is splitting the check-in into two transactions safe with the chain logic (any verdict
   where storing the heartbeat but not the payload is wrong)? Is a retry (`:retry`) after a
   payload failure handled?
2. Is "no item values when the manifest is refused" right, or should values for keys the
   *previously stored* manifest declares still be stored?
3. Is the segment design for history sound (write races between two check-ins of one site
   are serialised by the link lock — enough?), and is compaction safe to run concurrently
   with writes?
4. Per-link limit 6/min and failures-only per-IP 60/min: sensible? Anything in the hostile
   checklist missing?
5. Any simpler design that meets the same goals?

## Revision after the panel (codex, vibe; zai/agy pending) — 2026-12-22

What changed, and why:

1. **Two steps, one generation.** Step 2 (payload) re-takes the link's row lock and runs
   only if the link is still `active` and its `head_hash` is still the one step 1 wrote
   (codex: an unlink, or a later check-in, between the two steps must not be overwritten
   or resurrected). A `:retry` stores its payload again under the same check (idempotent
   upserts; history writes are idempotent too, see 4).
2. **Ack bookkeeping.** The ack stays (the chain moved), but the reply lists what was not
   stored: `"deferred": [keys]` (cut by limits, undeclared, or the whole payload when step
   2 failed or the manifest was refused) and `"refused": {...}` for a manifest. Core's
   `after_ack/3` marks as sent only keys **not** in `deferred` and keeps deferred
   tombstones queued. Old cores ignore the field: they can't exceed the limits anyway
   (core caps 200 enabled items).
3. **Manifest checks.** Refused (and not acknowledged) when it has more than 200 entries,
   duplicate keys, or a `personal_data` that is not a boolean, or when the body's
   `manifest_hash` differs from the stored one and no manifest came with it (values would
   be classified by a stale manifest). In each case: heartbeat stored, no values,
   everything deferred, and the site resends the manifest because it isn't acknowledged.
4. **History, simpler.** Fixed 5-minute buckets, one atomic upsert per value
   (`INSERT … ON CONFLICT (site_uuid, item_key, resolution, bucket) DO UPDATE` with
   `last`, `min`, `max`, `sum`, `count`), keyed by the **console's** receipt time. Written
   only when the value changed from the stored snapshot, or when the key has no point in
   the last 24 h (a daily keep-alive, so a constant value is one row a day, not 288).
   Compaction only touches buckets older than the raw window (closed, so no race with
   writes): raw → hourly after 7 days, hourly → daily after 90 days, daily dropped after 2
   years (config). One resolution per chart period. At most 50 history keys per site
   (config); keys the manifest no longer declares lose their history (key churn); unlink,
   purge and the owner-deletion trigger delete history too (V8 replaces the trigger
   function). Live-socket frames don't write history.
5. **Priority lives on the site only.** Core orders (tombstones in batches of 200, core
   items, items deferred last time, attention, declared priority, cadence); the console
   just cuts at its limits in the order received and reports `deferred`. Items deferred
   last time go first next time (fairness: nothing starves).
6. **Body budget measured, not estimated.** Core encodes each part and adds items while the
   encoded total stays under the console's `body` limit minus 4 KB; the manifest and a
   tombstone batch are counted too. A manifest that can't fit is reported locally on
   Settings → Console ("too many items shared for this console").
7. **Rate limits.** The live route (`GET /console/api/v1/live`) gets the same per-IP limit
   as the API, and a failures-only per-IP limit (60 failed authentications a minute,
   checked before any lookup) covers the API and the live route. Per-link check-in limit
   6/min after verification. Live-socket frames persist values at most every 15 s per site
   (the page still updates every second from memory).
8. **Kept, against vibe's advice:** the hello endpoint and the probe — the point is that
   phoenixkit.eu has no console yet, which the probe is for; old consoles are recognised by
   `/console/link` (codex's compatibility point). Dropped: the console-side priority sort,
   separate `skipped` counters (the link keeps only the last check-in's note: how many
   items were deferred and why, for the card).
