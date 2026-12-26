# Pre-PR review of the local change set (2026-12-24)

Scope: `git diff upstream/main...main`: the console opened to any site (heartbeat
first, limits, priorities and deferred lists), history storage (V8), the hello
endpoint, and the guide fixes (organisation team pages, unlinked sites, local times).
A whole-change-set pass after the piecewise reviews. Seat: codex (GPT-6.3-Astra) from a
throwaway copy, with core's agent side beside it; the re-review of the fixes went to kimi (K3.1 Pro), which found them sound. Every finding checked in the code.

## Accepted and fixed

| Finding | Commit |
|---|---|
| `History.record/3` counted a value it would never write (over 1e15) against the per-site key cap, so `{"a", 1.0e16}, {"b", 5}` with one free slot wrote nothing. | `3c324fc` |
| The daily expiry in `History.compact/1` deleted every expired row in one statement (after an outage, or a shorter `history_daily_days`); it now goes in batches like the roll-ups. | `3c324fc` |
| An open history chart stayed after its number left the page (site revoked, item off, access lost), and its close button no longer reached it. A module tab's sparkline set the chart but the tab never drew it. | `e655424` |
| README said a 201-entry manifest is a 422 `manifest_too_large` (it is a 200 with `refused`); README and the API moduledoc said every request is signed (hello is not); AGENTS.md said history is written on change only (also once a day while a value holds); a test name said "beside 200 values" for 160. | `73c4b84` |

## Rejected, with the reason

- *A 64 KB item is acknowledged as sent.* It is stored and shown as an error card ("not stored: larger than 64 KB"); the agent side now also turns an item that can never fit into such an error (core `762debfab`).
- *A 121-byte module key is dropped silently.* No module declares such a key; the console drops it cleanly.
- *Compaction racing a tombstone keeps a few rolled-up points of a withdrawn key.* Needs the tombstone within the same transaction window as a roll-up of week-old rows; the rows are bounded.
- *A removed member can fetch a history series in the 500 ms before the reload.* They could see the same number half a second earlier.
- *Series timestamps shown as Unix numbers; organisation creation quota bypassed by demoting oneself.* Predate this change set / an hourly creation limiter, not an access rule.

## For Max

- Nothing to decide here.

## Tests and gate

`mix test`: 221 tests, 0 failures (1 excluded: the probe test that waits for core to ship `probe_console`). `mix precommit` on the Hex lock: passed.
