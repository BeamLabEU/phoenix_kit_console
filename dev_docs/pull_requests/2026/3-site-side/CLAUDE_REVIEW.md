# PR #3: the console's site side, moved from core

- **Author:** Max Don (@mdon)
- **Reviewed at:** `c16d413`, before merge, together with core PR BeamLabEU/phoenix_kit#1127
- **Reviewer:** Claude, 2026-12-27

Read: the module's callbacks, V12, notices, items, check-in and watchdog workers, the wake
route, the linking changes, and the event handlers of the Connect page. The unchanged part of the
port was compared with core's code. Verdict: sound, one defect fixed.

## Findings of the core #1118 review

- **M1** (a notice could discard the host's writes): fixed in the PR for the notice itself, not
  for the step after it. See below, fixed now.
- **M2** (a refused notice was sent again for ever): fixed, one hour's back-off for the same text.
- **M10** (an exit in an item callback): fixed.
- **L1** (the key cache grew without bound): fixed, at most 200.

## Fixed

### BUG - MEDIUM: a failure in the last step of `notify/2` still lost the host's transaction
After queuing a notice, `Notices.hurry/1` brings the next check-in forward. It swallowed a
database error, so inside a host's transaction PostgreSQL had already aborted it: `notify/2`
answered `:ok` or `{:error, :unavailable}`, and the host's next write failed. `Oban.insert/1` in
the same step opens a nested transaction, which marks the host's as failed whatever is caught. A
host whose Oban tables are behind its Oban version fails every such insert.

The step now runs under a savepoint of its own, and inside a transaction the waiting job is moved
with one UPDATE (`CheckInWorker.move_waiting/1`) instead of `Oban.insert/1`. When it fails, the
notice stays and goes with the next ordinary check-in. Tests:
`test/phoenix_kit_console/agent/notice_transaction_test.exs` (the two failure tests fail on the PR as submitted).

### IMPROVEMENT - MEDIUM: the README named the old config key
`config :phoenix_kit, console_items:` is read nowhere now. It is `config :phoenix_kit_console`.

## Before publishing 0.2

- Raise the core floor to the release without `PhoenixKit.ConsoleAgent`. On core 3.13 both site
  sides would work the same link row.
- Publish it together with that core release: 0.1.0 accepts any core below 4.0 and breaks on it.
- CHANGELOG: `console_url` and `console_allow_http` moved from `config :phoenix_kit` to
  `config :phoenix_kit_console`.

## Checks

- On core with #1127: 548 tests, 0 failures. On the published core 3.13.0: 547 tests, 0 failures,
  1 excluded (it needs the new core).
- Compile with warnings as errors, unused dependencies, format, credo and dialyzer pass.
- Not checked: two real servers, and the pages in a browser.

## Second look, against core 3.15.0 (2026-12-31)

### BUG - MEDIUM: the watchdog never ran on a host with an Oban schema older than 14 (fixed)
`Agent.WatchdogWorker` was `unique: [period: 600]`. Oban's default states include
`:suspended`, which that schema's `oban_job_state` doesn't have, so PostgreSQL refuses every
insert and a site whose check-ins stopped is never restarted. Core fixed the same in its own
workers (core #1153). The states are now written out. `CheckInWorker` already named its own.
Test: `test/phoenix_kit_console/oban_unique_states_test.exs`, over every worker of the package.
