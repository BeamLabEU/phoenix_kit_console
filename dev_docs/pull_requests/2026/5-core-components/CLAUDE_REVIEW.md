# PR #5: use core components in place of hand-built ones

- **Author:** Max Don (@mdon)
- **Reviewed at:** `b68758b`, open, on top of `main` at `9fa2570`
- **Reviewer:** Claude, 2026-12-31
- **Verdict:** ready to merge. No bugs found.

One change in code: the notices tab's "No notices yet" panel is drawn by core's
`<.empty_state>`. The rest of the diff (four gettext files) is line references only.

Read: the diff, the whole of `notices_tab/1`, core 3.15.0's `EmptyState`, and this package's
other two uses of it (`site_live.ex`, `sites_live.ex`).

## Checked

- **The padding isn't doubled.** In the `compact` variant `class` replaces the default `py-16`,
  so `p-8` has nothing to compete with, and the dashed border lands on the same element.
- **The id stays on the page.** `empty_state` takes no `id` and no other extra attributes, so the
  wrapper `<div id="notices-empty">` is needed.
- **The code sample survives.** Rendered: it is still escaped, its line breaks are kept, and
  `text-left` undoes the centring it would inherit.
- **No site text goes through the component.** Title, description and sample are all the console's own.
- **Translations are untouched.** No `msgid` or `msgstr` changed, and
  `mix gettext.extract --check-up-to-date` is clean.

## Findings

### NITPICK: the instructions are smaller and fainter than before (not changed)
The sentence that says how to send a notice went from `text-sm` at 70% to core's `text-xs` at 50%,
and it ends in a colon that leads into the sample. It is the one thing to read on an empty tab.
This is core's style and the overview's "Nothing shared yet" looks the same, so overriding it here
would undo the point of the PR. If it reads too faint, core's component is the place to change it.

### NITPICK: the test didn't look inside the panel (fixed on `main`)
"an empty tab says how a site sends one" looked for `notices-empty` and the sample anywhere in the
page, so a title or description lost in a swap like this one would have passed. It now checks the
title, the sentence and the sample inside `#notices-empty`. It passes on the old markup and on this
PR's.

### NITPICK: the title promises more than the PR does
One component was swapped; the description says what was skipped and why, and those reasons hold.
For the CHANGELOG, name the notices panel, not "core components".

## Verification

On the Hex lock (core 3.15.0), in a worktree of `b68758b` with its own database:

| What | Result |
|---|---|
| `mix test`, whole suite | 596 tests, 0 failures |
| `notices_live_test.exs` with the tightened test, on `main` and on the PR | passes on both |
| `mix gettext.extract --check-up-to-date` | clean |
| `mix precommit` | passes, dialyzer included |

Not checked: the panel in a browser; the markup was read, not seen.
