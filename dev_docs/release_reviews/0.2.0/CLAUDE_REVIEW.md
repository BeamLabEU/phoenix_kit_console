# 0.2.0 release preparation

The full reading of the features is the second section, below.

- **Date:** 2026-12-27
- **Range:** `v0.1.0..99763a9`, plus the preparation commit that adds this file
- **State:** prepared, not published and not tagged; waiting for a second reviewer

## Scope

This covers the version, the core requirement, the upgrade notes and the code that
changes with the new floor. It is **not** a second full reading of the features: those
were reviewed in PR #1 to #3 (`dev_docs/pull_requests/2026/`).

## What the preparation changed

1. **Core floor `>= 3.14.1 and < 4.0.0`.** 3.14 is the first core without its own
   `PhoenixKit.ConsoleAgent`; on 3.13 both site sides would work the same link row.
   3.14.1 rather than 3.14.0, because 3.14.0's optional `jason` requirement makes
   `mix deps.get` fail in a host that has `credo` as a dev/test dependency.
2. **`site_only_test.exs` always runs.** The `:needs_unreleased_core` exclusion is gone
   from `test_helper.exs`, as the released core has what those tests need.
3. **`encrypted_columns/0` is an `@impl PhoenixKit.Module`**, now that core has the callback.
4. **`Agent.Items` uses core's `PhoenixKit.Utils.Json.encode/1`** in place of a private
   copy. Both rescue the same two errors (`ErlangError`, `Protocol.UndefinedError`).
5. CHANGELOG entry with upgrade notes; README and AGENTS.md follow the new floor.

## Checks

| Check | Result |
|---|---|
| `mix test` with PostgreSQL, core 3.14.1 from Hex | 548 tests, 0 failures |
| `mix precommit` | passes |
| `mix hex.audit` | no retired or vulnerable packages |
| `mix hex.build` | builds |

## For the second reviewer

- The upgrade path is what matters most: a site linked through core 3.13 that moves to
  core 3.14.1 and this package together should keep its link, keys and scheduled
  check-ins. V12 adopts core's link table.
- An existing 0.1.0 console runs V8 to V12.
- Not checked here: a real 3.13 site and a real 0.1.0 console upgraded in a browser.

# 0.2.0: full reading of the release

- **Date:** 2026-12-27
- **Range:** `v0.1.0..a95bdc1`, every file under `lib/`, by three reviewers (site side; protocol
  and storage; organisations and pages), plus migrations and packaging. The fixes are in the
  commit that adds this section.
- **State:** ready, not published and not tagged; waiting for the maintainer.
- **Pull requests:** none open here (#1 to #3 are merged), no open issues, no other branches.

## Fixed

### BUG - HIGH
- **A moment's database trouble on a site could delete a module's history on the console.**
  `enabled?/0` answers `false` when it can't tell, and a module that raised declared nothing;
  the next check-in told the console those items were gone, and it deleted their history. An
  item that is on is now held back for 15 minutes, and for as long as its module raises
  (`Agent.Items.held/3`).

### BUG - MEDIUM
- **A database error while taking the lease ended a site's check-ins** until the watchdog ran,
  long enough for a false "stopped checking in". The job now snoozes.
- **A check-in that raised ran again every second, with no back-off** (a NUL in a console's
  reply was enough). It now counts as a failure, and a console's texts are cleaned.
- **`notify/2` in a long host transaction could stall all of the host's scheduled jobs**: it
  locked a row Oban's stager updates. It no longer touches `oban_jobs` there, so such a notice
  goes with the next ordinary check-in.
- **Switching hosting off and on raised false "stopped checking in" alerts** for every site.
- **One failing clean-up step stopped the alerts and held-back notices.**
- **A report that could not be renewed looked current.** It says what went wrong and from when
  it is; a report that never loaded has a "Try again" button.
- **A hold's end read "until just now"** for the whole hour.
- **"First report" and the Alerts panel closed by themselves** when the page updated.
- **HexDocs source links would all be 404**: `source_ref` had no `v`, the tags do.

### IMPROVEMENT
- History reads go down the index instead of over all of a site's points. On 300,000 points,
  one of the site page's queries took 208 ms; the whole read now takes 45 ms.
- A notice that gets worse while its site is held is told when the hold ends, not never.
- Chart axes read as the cards do (`1 234 567`, not `1234567.00`), and bars of numbers below 1
  use the whole height.
- A live connection that is accepted and dropped over and over is given up; a live view that
  can't start gives its lease back and says why in the log.
- Smaller: an invalid notice id, a forged organisation name or an odd `/console/link` query no
  longer raises; keyboard focus on the level picker; equal column titles in a plain report; no
  "stopped checking in" banner beside "Live"; two untranslated texts; one body limit; three
  broken references in the docs.

## Not fixed

- **IMPROVEMENT - MEDIUM: compaction can leave points behind a delete** that runs at the same
  moment. Only with compaction switched on (off by default), in a small window, not reproduced.
  A lock would make check-ins wait for compaction.
- **NITPICK:** a replayed check-in uses one of the link's 6 a minute; "Connected" shows on a site
  while its live client is retrying; inviting an account that an organisation manages shows its
  placeholder login; an item left on by a removed module takes one of the 200 places; a removed
  link can leave a harmless fragment (`:8080/a`) in a notification.

## Checks

| Check | Result |
|---|---|
| `mix test` with PostgreSQL (four partitions), core 3.14.1 | 568 tests, 0 failures |
| `mix precommit` | passes |
| A V7 (0.1.0) database with rows to V12, back to V7 and up again | links, tokens and roles kept |
| `mix docs` | no warnings |

Not checked: two real servers, and the pages in a browser (the panels that closed by themselves
are fixed the way the unlinked list was, but were not seen in one).

# 0.2.0: check of the second review's fixes

- **Date:** 2026-12-27
- **Range:** `c270fac..aa728ac` (`VIBE_REVIEW.md`). The fixes are in the commit that adds this
  section.

F1, F2, F3 and F5 hold, as do the small fixes. F3 (the accepted pair is checked whole) is safe:
a held site keeps its `chain_next` until it is acknowledged, so it resends the same pair. Three
gaps, each with a test that failed on `aa728ac`:

- **BUG - MEDIUM (F4): a rise that starts the hold itself was never told.** `held/2` got the site
  as read before the hold was written, so `notify_after` stayed empty and no sweep found it.
- **BUG - MEDIUM (F1): a personal item could be stored in the clear.** Without a manifest the
  console classes a value by the manifest it holds; an item marked personal since then would be
  stored unencrypted and in history. Such an item now waits for the next manifest.
- **NITPICK (F4): a rise that fell back during the hold was still announced** when it ended, as
  an escalation to a level people knew.

Also: `unlinks_per_minute` is in the README; the comment that a site retries an unlink notice was
wrong (it sends it once); two CHANGELOG entries about bugs no release had are gone.

Of the second review's open points, the one worth doing next is the time limit for
`console_items/0`: a callback that blocks stops the site's check-ins. The guide asks for static
data only, so it can follow in 0.2.1.
