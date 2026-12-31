# The console on core 3.15.0: PRs #1 to #4

- **Reviewer:** Claude, 2026-12-31
- **Scope:** PR #4 (open, merged with this review) and the merged PRs #1, #2 and #3, for what
  core 3.15.0 changes under them. Not a second full review of #1 to #3.
- **How:** core's 3.15.0 changelog, and the diff `v3.14.1..v3.15.0` of the core modules this
  package calls.

## Found and fixed

| Severity | PR | What |
|---|---|---|
| BUG - MEDIUM | #4 | An unreadable module version was shared as "Up to date" |
| BUG - MEDIUM | #3 | `WatchdogWorker` can't be inserted on an Oban schema older than 14 |
| BUG - MEDIUM | #1 | `PruneWorker`, the same |
| IMPROVEMENT - MEDIUM | #1, #2 | Whole errors in the log (one of the three `TeamNotices` warnings is #2's) |
| NITPICK | #4 | `test_helper.exs` blamed the connection for a failed migration |

Details are in each PR's `CLAUDE_REVIEW.md`; #2 has nothing of its own beyond that log line.

## Checked, nothing to change

- **`Activity.log/1` can now answer `{:error, :rollback}`** inside a transaction that takes no
  more queries. The two notice workers match `{:ok, _}` and are retried by Oban; the other
  callers ignore the answer.
- **The rate limiter's changes** are about referral codes only.
- **The lock.** `PHOENIX_KIT_FLOOR=1 mix deps.update --all`, as AGENTS.md says: core 3.15.0,
  mint 1.12.2 (a security advisory), bcrypt_elixir 4.0.0 (core accepts it since 3.15.0) and
  routine updates; `comeonin` is no longer needed.

## Verification

With core 3.15.0 from Hex:

| What | Result |
|---|---|
| `mix test` with PostgreSQL, four partitions on fresh databases | 596 tests, 0 failures |
| The parts of `mix precommit`, run separately: compile with warnings as errors, unused dependencies, `hex.audit`, format, credo, dialyzer | pass |

Not checked: a real database with an Oban schema older than 14 (the test proves that no worker
asks for `:suspended`), and the pages in a browser.
