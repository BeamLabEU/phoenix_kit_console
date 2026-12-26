# PR #2: Open the console to any site: heartbeat first, limits, history, guide fixes

- **Author:** Max Don (@mdon)
- **Reviewed at:** `4a33c47`, before merge
- **Reviewer:** Claude, 2026-12-26

Read: all of `lib/` the PR touches, the V8–V11 migrations, and the protocol, link approval,
invitation and notices paths. The baseline as submitted: 355 tests, 0 failures (1 excluded).
No critical or high finding. The heartbeat/payload split, the savepoints, the chain check on
unlink notices and the invitation consent hold up.

## Fixed

### BUG - MEDIUM: one notice can cost seconds of CPU per recipient
`Notices.for_notification/2` looked for links with `\S*://\S*` and `\S+@\S+\.\S+`. On a long
word of `@` they backtrack: a valid 1,000-character message took 1 to 3.2 s, once for each
recipient, in a transaction holding the organisation's notification lock. Any linked site
could send it. Those two patterns are now a check per word, linear in its length.

### BUG - MEDIUM: an unlinked site's notices were kept but not offered for deletion
`Sites.shared_data?/1` looked at snapshots and history only. A site that shared notices alone
and unlinked itself read "what it shared is gone", with no delete button, while its notices
stayed. They count now, and the confirmation says notices go too (`delete_for_site/1` already
deleted them; the text didn't say so).

### BUG - MEDIUM: a retention switch was stored before its age
`Retention.save/2` turned the switches on, then stored the ages. The prune job running in
between would delete by the old age (30 days, say, when the admin had asked for 365), for
good. Switches going off are stored first now, then the ages, then switches going on. Not covered by a test: it is an ordering between processes.

### BUG - MEDIUM: rights checked outside the organisation's lock
`Notices.dismiss/3`, `delete/3`, `delete_closed/2` and `configure/3` checked the right and
then acted without `Orgs.with_lock/2`, which AGENTS.md asks for. An owner demoted meanwhile
could finish the change. All four go through one helper that takes the lock.

### BUG - MEDIUM: a rolled-back alert job reported success
`AlertNotifyWorker.perform/1` ignored the transaction's result, so a rollback without an
exception lost the notice instead of being retried. `NoticeNotifyWorker` had this right already.
Not covered by a test.

### IMPROVEMENT - MEDIUM: an escalation could hold the site
At the hourly limit, an incident people already knew of counted against itself when it rose
to critical, so the rise was swallowed and the site held. The moduledoc says a rising incident
counts once. It no longer counts itself.

### IMPROVEMENT - MEDIUM: the stale sweep locked every healthy link
Every 5 minutes each active link got its own transaction and `FOR UPDATE`, which check-ins
wait for. Only links quiet for 10 minutes (the shortest that can fire), or with a firing
alert to end, are taken now.

### NITPICK
- The Team page still said an invited person joins when they open the console; they must accept
  now. Corrected, with the Estonian and Russian texts.
- `notify` on items: V11 retired it and manifests no longer store it, but `Items` still read it
  and a card badge promised alerts. Removed.
- The V10/V11 notes said retired alert rows are deleted; they are kept, closed.

## Not fixed

- **IMPROVEMENT - MEDIUM: history key scan.** `History.allowed_keys/3` reads every key of the
  site's history whenever one sent key has no recent point. For a site sharing more than
  `history_max_keys` (50) numbers that is every check-in, over rows that by default are never
  compacted. A fix wants a per-site key list, which is a schema decision.
- **For the release notes: nothing is deleted by default any more.** Snapshots, personal data
  included, used to go after 30 days without an update. After this upgrade they stay until an
  admin turns the switch on. Deliberate (`dev_docs/plans/2026-12-26-design-decisions.md`), but
  an operator relying on the old behaviour has to act.
- Hosts need `mix phoenix_kit.update` (V8 to V11).

## Checks

- `mix test` on the merge with `main`: 358 tests, 0 failures (1 excluded), core 3.13.0 from Hex, in four partitions with
  a database each. The three new tests fail on the PR's own code.
- `mix precommit` passes on the merge with `main` (Hex lock). `main` itself failed it before this:
  "Lib upgrades" (`a2f13f6`) left `mdex_native` and `rustler_precompiled` unused in `mix.lock`;
  removed in a commit of its own.
