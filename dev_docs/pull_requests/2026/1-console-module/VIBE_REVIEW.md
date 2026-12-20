# PR #1 follow-up review — landed state, family-standard gaps, and a fresh pass

- **Author of the PR:** Max Don (`mdon`). **Reviewer:** Mistral Vibe.
- **Reviewed:** 2026-12-20. The landed state of PR #1 (merge `1bbda37` plus the fix
  commit `60a0516`), then a fresh pass over the whole working tree with two
  read-only subagents (protocol layer, web/authz layer), each cross-checked against
  core's `PhoenixKit.ConsoleAgent` as the source of truth.
- **Working-tree note:** the tree carries ~880 lines of uncommitted work-in-progress
  (a live-socket row-locking refactor, README and gettext updates) that predates this
  review. Findings below were verified against that tree; per the maintainer's
  decision the WIP is left uncommitted and the findings that land in its files are
  recorded here without fixes.
- **Previous review:** `CLAUDE_REVIEW.md` in this directory. Its findings were
  verified as landed and are not re-reported.

## Verified: the previous review's fixes are in, the gate is green

All of `60a0516` is in the tree (catalogue, site rename, link-request cleaning,
daisyUI classes, Team page events, `Services.dispatch` catch, mint dep, core pin
test). Baseline before this review's changes: 139 tests, 0 failures under
`PHOENIX_KIT_PATH=../phoenix_kit`. One repair was needed first: `mix.lock` pinned
`etcher 0.31.0` while local core `main` now requires `>= 0.33.0`; bumped to 0.33.0
(plus `lazy_html 0.1.17`), no path-dep pollution.

## Family-standard gaps found and fixed

Compared against the sibling `phoenix_kit_*` modules and the standard in
`phoenix_kit_hello_world/dev_docs/guides/agents-md-skeleton.md`:

1. **`CLAUDE.md` missing — fixed.** The family standard is a committed symlink to
   `AGENTS.md` (mode 120000); ~33 siblings have it. Created.
2. **`AGENTS.md` was a 20-line stub — rewritten** to the family's eleven-heading
   skeleton (Overview → TODOs), with the Versioning & releases and Pull requests &
   commits blocks byte-identical to `phoenix_kit_hello_world`'s (verified by diff).
   All facts checked against the code, not the old file.
3. **No guard that `version/0` matches `mix.exs` — fixed.** The skeleton requires a
   behaviour test asserting `Mix.Project.config()[:version]`; two siblings once
   shipped releases reporting the previous number. Added
   `test/phoenix_kit_console/version_test.exs`, deliberately DB-free so the guard
   also runs when `:integration` tests are excluded.
4. **No CSP inline-tag guard — fixed.** `test/csp_inline_tags_test.exs` exists in 19
   siblings but not here, and this module renders site-supplied data into HTML. Added
   a console-appropriate copy of the template's checks (no inline `<script>`/`<style>`
   without a nonce, no inline event handlers or `javascript:` URLs, no JS bundle);
   the current tree passes all of them.
5. **README had no License/Links sections — fixed** (appended, family wording).
   `mix.exs` itself is aligned with the family (the `pk_dep`/`_PATH`/`_FLOOR`
   machinery, precommit alias, core pin test); the only diffs against the template
   are legitimate (mint, websock_adapter, the higher core floor).

## Findings fixed in this review

### 1. BUG - MEDIUM — invalid UTF-8 in a link request reaches the approve insert — **fixed**

`Linking.validate_request/1` checked control characters but never UTF-8 validity.
Plug's query decoder percent-decodes `%FF` to `<<255>>` without validation, and
`origin/1`'s regex, `URI.parse`, `String.trim/downcase` all pass invalid bytes through
(verified on this Elixir). `GET /console/link?…&site_url=https://exa%FFmple.com&…`
therefore validated, and the admin's **Approve** raised `Postgrex.Error` (invalid byte
sequence for UTF8) inside `insert!` — a crashed LiveView on untrusted input at a
public endpoint. A `state` with invalid bytes had the same class of problem on the
redirect, and a `name` with invalid bytes came back as `{:ok, nil}`.

Fixed: `origin/1` and `short_text/2` now require `String.valid?/1`; a name that is
not valid UTF-8 counts as no name and falls back to the address, like a blank one.
Test in `linking_test.exs` ("invalid UTF-8 is refused…"), proven red on the unfixed
code and green with the fix.

### 2. IMPROVEMENT - MEDIUM — `egress_allow_hosts` skipped the port-443 check — **fixed**

In `Egress.check/1` the allow-list clause sat before the port check, so a wake-up to
an operator-allowed host could target any port, contradicting the moduledoc's "only
port 443" (the clause order looks unintended — the port comment sat immediately
after). Operator opt-in, so low exposure, but the invariant is now unconditional:
the port check comes first, and the moduledoc states that allow-listed hosts connect
by name (a second DNS answer can move them) but still only to port 443. Regression
tests in the new DB-free `test/phoenix_kit_console/egress_test.exs` (the existing
egress tests live in `live_test.exs`, which the WIP touches).

## Findings left open (in files the uncommitted WIP touches)

Recorded for the author; each was verified against the producing and consuming code,
not just the hunk.

### 3. BUG - MEDIUM — a quarantined installation presenting an empty token can never be accepted

`CheckIns.verdict/3` requires a non-nil presented hash for `:adopt`, and
`Sites.accept_installation/2` guards `when is_binary(candidate)`. A restore from a
backup taken before the first check-in was acknowledged presents `""`, so the
candidate hash stays nil forever (the site resends the same pair while held) and the
owner can never accept it — the Settings page shows "nothing to accept", and the only
way out is revoke + re-link, losing the site's history. Quarantine+accept exists
precisely for restores, and a pre-first-ack backup is a legitimate restore source.
(`check_ins.ex` verdict/apply_verdict, `sites.ex` accept_installation.)

### 4. BUG - MEDIUM — live-view fence desync after a site-side restore

The console's `live_fence` is written only by `Live.connected/2` (strictly
increasing, never reset on `:adopt` or revoke), while core's site-side counter
increments on every lease take and reconnect — including refused attempts. After a
site DB restore (the scenario finding 3's flow exists for) the site's counter rolls
back below the console's high-water mark: every upgrade is refused `4001
"superseded"`, which core never retries, and each refused upgrade counts as a failed
wake — after 3 the console stops waking for an hour at a time. Live view can stay
broken for hours with the page stuck on "connecting". (`live.ex` connected/2,
`check_ins.ex` apply_verdict, core `console_agent/live.ex`, `live_client.ex`.)

### 5. IMPROVEMENT - MEDIUM — `Items`' documented "safe side" sensitivity rule is not implemented

The moduledoc says an item whose manifest entry is missing counts as business, but
the sensitivity is read from the snapshot row, stamped from the manifest only at
store time. When a site removes an item from its manifest, the snapshot keeps its
last sensitivity for up to `snapshot_retention_days` (30): an item last shared as
`ops` stays visible to every viewer in that window. (`items.ex`, `snapshots.ex`.)

### 6. IMPROVEMENT - MEDIUM — `Live.want/1` and `Live.query/3` check no permission

Neither takes an actor, so neither calls `Authz.can?/4`, against the module's
invariant that context functions check it themselves. Not exploitable through the
existing pages (all callers arrive via `Context.assign_site`'s membership join), but
any code path holding a `%Site{}` can extend viewer leases and put report questions
to any site's socket. (`live.ex`; callers in `web/site_live.ex`.)

### 7. IMPROVEMENT - MEDIUM — authorization checked outside the lock that acts

`Sites.revoke/2`, `Sites.accept_installation/2` and `Orgs.add_member/4` read the role
in one query and write in a separate transaction with no re-check, while
`orgs.ex`'s own moduledoc states every team change checks the actor's right inside
the organisation's lock. Small window, requires precise racing;
`add_member` is documented internal/test-only. (`sites.ex`, `orgs.ex`.)

### 8. IMPROVEMENT - MEDIUM — LiveView event handlers crash on nil assigns

Once `Context.assign_site` fails it nils `org`/`site` and pushes a navigate; the
socket stays alive until the client completes navigation, and a crafted client can
send events meanwhile — `FunctionClauseError` in `team_live.ex` (org events,
`to_string(q)` on a map) and `site_live.ex` (revoke/accept on a nil site). Self-DoS
only (all real authorization is re-checked inside the context functions); the
`"filter"` handler at `site_live.ex` already shows the guard pattern.

### 9. IMPROVEMENT - MEDIUM — read context functions with no actor check, plus dead code

`Orgs.members/1`, `Orgs.invites/1`, `Sites.list_sites/1` and `Sites.get_site/2` take
no actor and check nothing (today reached only behind membership-scoped reads, so no
bypass now — `get_site/2` fetches any site of any org and is a loaded gun for a
future caller). `Sites.get_site/2` and `Context.assign_org/2` have zero callers, and
`assign_org`'s fallback silently maps a foreign `?org=<uuid>` to the caller's first
org instead of rejecting it.

### 10. NITPICK — unbounded `SiteLink` preload

`Sites.newest_links/0` orders but never limits, so every list preloads every
historical link row per site on each page load, 30 s tick and sidebar render. Latent
today (one link per site); the design anticipates several (key rotation).

### 11. NITPICK — wrong close code for a non-active link at upgrade

`LiveSocket.init` refuses a revoked/forked link with `4001 "superseded"` where
`current_link/2` and the moduledoc use `4003 "link not active"`. Site-side handling
is identical (both no-retry); only the reason misleads.

### 12. NITPICK — nonce prune margin assumes synchronized node clocks

`Nonces.prune/0` deletes rows older than twice the timestamp window on the pruning
node's clock; any positive skew between console nodes opens a small tail replay
window. Theoretical under NTP.

### 13. NITPICK — pre-verification lookup oracles

Unsigned requests can distinguish "exists" (401) from "not found" (404) at the
exchange, check-in and live endpoints. Inherent to the design (the key must be found
before it can verify), secrets are 256-bit/UUIDv7, endpoints rate-limited; noted for
completeness.

## Still open from the previous review

- **The core floor (its finding 5) remains the release blocker**: the suite only runs
  under `PHOENIX_KIT_PATH` until the first core release carrying
  `PhoenixKit.ConsoleAgent` is on Hex; `test/core_pin_conformance_test.exs` fails
  without the override on purpose. Before publishing: release core, raise the floor,
  re-pin with `PHOENIX_KIT_FLOOR=1 mix deps.update --all`, run the suite without the
  override.

## Gate

With this review's changes, under `PHOENIX_KIT_PATH=../phoenix_kit`:

- `mix format --check-formatted`: clean.
- `mix compile --force --warnings-as-errors`: clean.
- `mix credo --strict`: no issues.
- `mix deps.unlock --check-unused`: clean.
- `mix test`: 148 tests, 0 failures (139 baseline + 9 new: the UTF-8 linking cases,
  the egress port cases, the version guard, the CSP guard).
- `mix dialyzer`: 0 errors.

Not run: the suite without `PHOENIX_KIT_PATH` (the core floor blocker above).
