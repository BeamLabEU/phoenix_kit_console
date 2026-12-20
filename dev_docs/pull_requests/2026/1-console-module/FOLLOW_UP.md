# PR #1 — follow-up: how the open findings were resolved

- **Covers:** the findings `VIBE_REVIEW.md` left open (its 3 to 13), written against the
  work then uncommitted. That work landed first as `0c578ec` ("Fix stale-link races in
  live view, reports and team pages"), checked before committing: 148 tests and
  `mix precommit` green.
- **Resolved:** 2026-12-20, by Claude, at the maintainer's request.
- Finding numbers are `VIBE_REVIEW.md`'s. `CLAUDE_REVIEW.md`'s findings were all fixed or
  recorded there; its item "a quarantined installation that presented no token can't be
  accepted" is the same as finding 3 below and is fixed with it.

## Fixed

### 3. BUG - MEDIUM — a restore from before the first acknowledged check-in could never be accepted

Such an installation presents `""`, so it has no presented hash to accept. Its next
token is just as stable (a held site resends the same pair), so it is now accepted by
that: `Sites.accept_installation/2` records `SiteLink.no_token/0` in
`accepted_presented_hash` (a marker shorter than any hash, so it never equals one), and
`CheckIns.verdict/3` adopts the check-in that presents nothing and whose next matches
`candidate_next_hash`. The acceptance is a conditional update on the candidate the page
showed, so another installation arriving meanwhile gives `:changed`. No migration.

Test: "a restore from before the first acknowledged check-in can be accepted too"
(accept, a second restore stays held, a lost reply is acknowledged again, the chain then
moves on).

### 4. BUG - MEDIUM — live view could stay broken for hours after a site restore

The fence is the site's own counter, so a restore takes it back below the console's
high-water mark, and the site never retries a `4001`. Two changes:

- `Live.connected/2` takes a lower fence once the last socket has been quiet for 30 s
  (the same window `connected?/1` uses), and that fence becomes the one to beat. While a
  socket is still heard from, a lower fence is refused as before.
- An accepted restore (`:adopt`) resets `live_fence` to 0 and clears `live_seen_at`.

Tests: "a lower fence is taken once the last socket has gone quiet (a restored site)",
"an accepted restore starts the live fence again". AGENTS.md has a landmine entry.

### 5. IMPROVEMENT - MEDIUM — the "missing manifest entry counts as business" rule wasn't implemented

Fixed in both places that read it. A new manifest now re-stamps kept values: anything
stored as `ops` that the new manifest doesn't mark `ops` becomes `business`, so
`ops_attention` follows at once (never the other way: a business value turns `ops` with
the next one the site sends). `Items` also reads a value as `ops` only while the link's
manifest still says so. Test: "an item no longer declared operational is hidden from
members at once".

As the code stands every level (owner, operator, viewer) holds `:view_business`, so
nobody sees operations only today; the rule matters again the moment a level without it
exists.

### 6. IMPROVEMENT - MEDIUM — `Live.want/1` and `Live.query/3` checked no permission

Now `want/2` and `query/4`, both taking the actor. `want` answers `:unavailable` to
someone outside the team without touching the lease or waking the site. `query` asks
only for a report the link's current manifest declares, needing `:view` for an
operational report and `:view_business` for the others. Tests: "only a member extends
the lease or wakes the site", "a report question needs the right to see that report".

### 7. IMPROVEMENT - MEDIUM — authorization checked outside the lock that acts

`Orgs.with_lock/2` is now public (it was the private `locked/2` every team change uses).
`Sites.revoke/2` and `Sites.accept_installation/2` check the right and act inside it.
`Orgs.add_member/4` does too, and answers an existing member before inserting, since a
unique violation would abort the transaction. `unlink_site/2` was split so its events go
out only after the commit, inside or outside the lock. No race test: it would need two
connections stepping in lockstep; the existing tests show the behaviour is unchanged.

### 8. IMPROVEMENT - MEDIUM — page events crashed on nil assigns after access was lost

`TeamLive` and `SiteLive` answer any event with nothing to act on once `org` / `site` is
nil. `member_search` and `member_pick` take text only (a map rendered as a label would
raise). Test: "a late event after access is lost does nothing, and malformed input is
ignored".

### 9. IMPROVEMENT - MEDIUM — reads with no actor, and dead code

Removed `Sites.get_site/2` (it found any site of any organisation; its last caller was a
test, now on `get_for_user/2`) and `Context.assign_org/2` (no caller, and it quietly
swapped a foreign `?org=` for the caller's first organisation). `Orgs.members/1`,
`Orgs.invites/1` and `Sites.list_sites/1` keep taking an id only: each caller already
holds the organisation through the person's memberships, and an actor argument there
would only be passed through. Their docs and AGENTS.md now say they check nothing.

### 10. NITPICK — every list preloaded every link of a site

`newest_links/0` is `DISTINCT ON (site_uuid)`: only the link that speaks for the site
(`current_link/1` never read another). Test: "a site's lists load only its newest link".

### 11. NITPICK — a non-active link at upgrade was refused as "superseded"

`LiveSocket.init/1` now closes a link that isn't active with `4003 "link not active"`,
the same as later checks; `4001` is kept for a fence that loses. Test: "a link that isn't
active is refused as such, not as superseded".

### 12. NITPICK — the nonce prune margin assumed synchronized node clocks

Nonces are kept 5 minutes past twice the envelope window. Test: "a nonce is kept a
margin past twice the window, for nodes whose clocks differ".

## Not changed

### 13. NITPICK — unsigned requests can tell a known link from an unknown one

Inherent: the link's key has to be found before a signature can be checked. Ids are
UUIDv7, and the endpoints are rate-limited.

## Gate

Under `PHOENIX_KIT_PATH=../phoenix_kit` (core 3.13.0, not yet on Hex):

- `mix test`: 158 tests, 0 failures (148 before, 10 new).
- `mix precommit`: compile with warnings as errors, `deps.unlock --check-unused`,
  `hex.audit`, format, `credo --strict` (no issues), dialyzer (0 errors).
- Translation catalogues unchanged apart from line references.

Still open, as before: the release waits for core 3.13.0 on Hex, then the floor raised,
`PHOENIX_KIT_FLOOR=1 mix deps.update --all`, and the suite run without the override.
