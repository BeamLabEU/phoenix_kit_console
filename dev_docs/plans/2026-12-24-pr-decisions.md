# Decisions on the open questions of PR #2 (2026-12-24)

Put to the external panel (kimi K3.1 Pro on the brief, codex on the diff) and decided
on the arguments.

## 1. Organisations can't be deleted or left

**Decided: add both, for team organisations.**

- **Leave** (`Orgs.leave/2`, the Team page's "Leave the organisation"): anyone removes
  their own membership, except the last owner (`:last_owner`: make someone else owner, or
  delete it). The owner of a personal organisation can't leave it; someone invited into
  another person's personal organisation can.
- **Delete** (`Orgs.delete_org/2`, "Delete the organisation", owners only): only an empty
  one, with no site that is not `unlinked` (`:has_sites`, the same test as
  `Sites.count_linked/1`) and no link approved into it in the last hour
  (`:recent_approvals`, see 2). It deletes the memberships in one statement under the
  organisation's lock, and the V7 trigger (row-level, after delete, fires when the last
  owner goes) retires it as it does on account deletion: `deleted_at`, invitations and
  link requests gone. A personal organisation can't be deleted.

## 2. The limits on new organisations and on approvals

**Decided: count what was started, keep approvals for the hour, serialize approvals per
person.**

- New organisations were counted through the starter's current owner membership, so a
  person could hand ten to a second account, step down or be removed, and start ten more.
  V9 adds `orgs.created_by_uuid` (set by `create_org/2`, no foreign key, never cast) and
  the limit counts by it, deleted organisations included. V9 credits each existing team
  organisation to its uninvited owner (what the count used before), so an upgrade does
  not reopen the hour (found in kimi's diff review).
- An approval that was never exchanged was pruned two to seven minutes after it was
  made, which took it out of the 30-per-hour count. `Linking.expire_pending/0` now keeps
  an approved request an hour after it was made.
- kimi found two more ways round: deleting an organisation deletes its link requests
  (hence Delete waits an hour after the last approval into it), and two approvals at
  once into two organisations could both read 29 (the organisation's lock orders only
  one organisation): `approve/3` now takes a per-person advisory lock around the count
  and the insert. An in-memory rate bucket was rejected: per node and lost on a restart.
