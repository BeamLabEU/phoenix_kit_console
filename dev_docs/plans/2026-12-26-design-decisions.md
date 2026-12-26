# Design decisions (2026-12-26)

Leftovers from the earlier review rounds of PR #2, settled with the external AI panel.
Panel: codex (GPT-6.3-Astra), grok (Grok 4.7), vibe (Mistral Large 4), kimi (K3.1 Pro; its first run stopped after CS7 and was rerun on the rest), agy (Gemini 4 Neon; its first run was refused a tool permission and was rerun told to use no tools). Each seat gave a verdict per item on a brief with file:line context; decisions below follow the arguments, not the vote count. Items marked **Max** are not built: they are data-model, hard-to-undo or visible security/policy calls.

| # | Question | Decision | Why |
|---|---|---|---|
| C1 | Invitation becomes membership with no consent | **Max** (not built): every seat favours Accept/Decline and removing auto-join, and every seat flagged it as a visible product/consent change | Changes how invitations work for every user. |
| C2 | Unlink notice without a chain-token check | Console stopgap **built**: an unlink notice is refused while the link is forked or quarantined. **Max:** the chain token in the unlink body (core protocol addition) | Stopgap only refuses a destructive action; the protocol change is cross-repo. codex: a fresh clone may carry the current token too. |
| C3 | No limit on invitations | Caps built, **configurable** (defaults 50 open per org, 20 per inviter per hour, 5 notices per target per day across orgs) | Abuse bound; codex/kimi asked for owner sign-off on the numbers, so they are config with these defaults. |
| C4 | Forked link is terminal | **Wording only**: banner says stop the other installation first and that revoking removes snapshots and history | Accepting whichever copy checks in next cannot prove which one the owner trusts (codex). |
| C5 | Invitation to an unconfirmed account | Inviter text says they join once their email is confirmed | Honest, no enumeration. |
| C6 | Notices in the actor's language | Rendered in the recipient's language | Small, console-only. |
| C7 | Organisation cannot be renamed | `Orgs.rename/3` (owner only, under the org lock) + Team page field | Removes a destructive workaround. |
| C8 | leave/delete/create write no activity | Activity entries + notices (owners on leave, members on delete) | Workspace rule: mutating functions log. |
| C9 | Per-address failure limit blacks out shared egress | **No change**. Changing it is a DoS trade-off for **Max** if it ever bites | Unverified link ids would give attackers bucket cardinality (codex). |
| C10 | "The site sends it again" false on core 3.13.0 | Card text softened | Wording only. |
| C11 | Missing tests | Socket per-address limit, payload failure, :superseded | Coverage. |
| C12 | list_unlinked per organisation | One query for all organisations | Same order and results. |
| C13 | Hard-coded 600/min | Configurable, default 600 | Tuning. |
| C14 | History kept after a key stops being a stat | **No change** | A kind change that flips back would lose history; retention ends it (codex, grok). |
| C15 | 9 fuzzy flags in en | Cleared | Housekeeping. |
