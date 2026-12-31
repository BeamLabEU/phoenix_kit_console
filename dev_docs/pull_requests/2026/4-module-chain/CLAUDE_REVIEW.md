# PR #4: read the migration version through core's ModuleChain

- **Author:** Max Don (@mdon)
- **Reviewed at:** `dc08023`, open, on top of `main` at `ae409ef`
- **Reviewer:** Claude, 2026-12-30
- **Verdict:** the code is right. **Do not merge until core releases `ModuleChain`**; the merge
  has to raise the floor and drop the test tag with it (below).

Read: the diff, the rest of `migrations.ex`, core's `ModuleChain` (core PR #1162, merged on core's
`main`, not in Hex 3.14.1), and core's callers of `migrated_version_runtime/1`.

## Checked

- **Same version as before on every install the chain wrote.** The marker stays a bare number, and
  an existing table without a readable one still reads 1. The two changed answers (`'0'`, an
  invalid prefix) can't come from this chain: `record_version(_, 0)` writes nothing.
- **Raising is safe for the callers.** `PhoenixKit.Migrations.Modules` reports a raising
  coordinator as an error and writes no migration for it; `Repair` answers `:unknown`. Nothing in
  this package calls the runtime reader outside the tests. In a migration (`up/1`, `down/1`) a
  failed read now aborts it instead of running from V1.
- **`up/1` and `down/1` are otherwise unchanged.** `escaped_prefix` had no other reader, and the
  prefix is still validated before any SQL.

## Before merging

### BUG - HIGH if merged now: the module needs a core that isn't released
The requirement is `>= 3.14.1`, and 3.14.1 has no `ModuleChain`. `mix compile --warnings-as-errors`
fails on the Hex lock. A host on 3.14.1 would compile with warnings, then get an
`UndefinedFunctionError` from every version read: `mix phoenix_kit.update` would report the module
as unreadable, and its migrations would not run. The PR says it waits for the release.

In the merge, or in the same push:

1. `mix.exs`: floor to the core release that carries `ModuleChain`, and the comment above it.
2. `PHOENIX_KIT_FLOOR=1 mix deps.update phoenix_kit`, so `mix.lock` sits on the floor
   (`core_pin_conformance_test.exs` checks it).
3. The floor named in `AGENTS.md` and `README.md`.

### IMPROVEMENT - MEDIUM: `:needs_unreleased_core` protects nothing here
The tag is for a test of something only unreleased core has, while the rest of the suite runs on
the released one. Here the whole chain needs unreleased core, and `test_helper.exs` runs the chain
before any test. So on Hex 3.14.1 no integration test can run, tagged or not; and on a core that
has `ModuleChain` the tag only hides the nine new tests from the default run. Remove the
`@moduletag` and the `test_helper.exs` block when the floor moves. If they stay, the version tests
never run in the default suite and nothing says so.

## Not from this PR

### IMPROVEMENT - MEDIUM: a chain that fails to run leaves the suite green
`test_helper.exs` rescues everything after the connection check, a failed migration included,
prints "Could not connect to test database" and excludes every integration test. On Hex 3.14.1
with a working database this PR gives **47 tests, 0 failures (539 excluded)**, exit 0. The
connection was already proven by the preflight, so a failure after it should fail the run. Not
changed here: it would turn a skip into a failure for a role that may not run core's migrations,
and that is the maintainer's choice.

## Verification

On scratch databases, in worktrees of `dc08023`:

| Core | What | Result |
|---|---|---|
| local `main`, with #1162 | whole suite, `--include needs_unreleased_core`, two partitions | 586 tests, 0 failures |
| local `main`, with #1162 | `mix precommit` | passes |
| Hex 3.14.1 | `mix compile --warnings-as-errors` | fails, `ModuleChain` undefined |
| Hex 3.14.1 | `mix test` | 47 run, 539 excluded (above) |

Not run: the old reader against the new tests (the PR's table; compared by reading), and a role
without a privilege on the table (`ModuleChain` reads `pg_class`, which lists it regardless).

# Second review: on core 3.15.0, at the merge (2026-12-31)

The PR's head is unchanged (`dc08023`). Core 3.15.0 is on Hex with `ModuleChain`, so the
PR is merged and everything under "Before merging" is done in the merge: the floor is
`>= 3.15.0 and < 4.0.0`, the lock sits on it, and the `:needs_unreleased_core` tag and its
exclusion are gone, so the version tests run by default.

### BUG - MEDIUM: a module whose version can't be read was shared as "Up to date" (fixed)
The first review said raising is safe for the callers. It missed one, on the site side:
`Agent.CoreItems.migrations/0`, the `core.migrations` item a site shares with its console.
A failed read used to answer 0, which core lists as `:not_installed`, so the item said
"Pending". It now raises, core lists the module as `:error`, and `Modules.pending/1` leaves
that out: the site would have told its console "Up to date". Every module that moves to
`ModuleChain` has the same effect on this item. It now says "Could not read the version
of: …", with the module's name only (the error can carry the database's own words, and this
text leaves the site). Test: `test/phoenix_kit_console/agent/core_items_migrations_test.exs`.

### NITPICK: `test_helper.exs` blamed the connection for a failed migration (fixed)
It printed "Could not connect to test database" for any failure after the connection was
proven. The text now says that preparing the database failed. The run still passes with the
integration tests excluded; whether it should fail is still the maintainer's choice.
