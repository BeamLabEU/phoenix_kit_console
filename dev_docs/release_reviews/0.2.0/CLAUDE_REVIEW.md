# 0.2.0 release preparation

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
