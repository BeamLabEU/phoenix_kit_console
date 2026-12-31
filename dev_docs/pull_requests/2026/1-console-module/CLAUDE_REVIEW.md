# PR #1 — Add the PhoenixKit Console module: sites, teams, check-ins and live view

- **Author:** Max Don (`mdon`)
- **State when reviewed:** open, 33 commits, head `74705c7`. The PR already merges
  `main`'s initial commit (`bd3632e`), so its head is the tree as it would land.
- **Companion:** core PR #1108 (`PhoenixKit.ConsoleAgent`, the site side). The contract
  checked here is local core `main` at `590ef7c4a`; `phoenix_kit_web_analytics` PR #15
  is the first module that shares items and a report through it.
- **Reviewed:** 2026-12-19, all of `lib/` (about 7,500 lines) read in full, not only
  the hunks: the whole package is new.

## What it does

1. **Linking** (`Linking`, `LinkLive`, `LinkRedirectController`): a site's admin sends
   the browser to this console with the site's public key; an owner or operator picks
   the organisation and approves; the site exchanges a one-time code for its link.
   Codes and chain tokens are stored as hashes.
2. **Check-ins** (`CheckIns`, `ApiController`, `Nonces`): Ed25519-signed envelopes
   verified with core's `Envelope` / `Crypto`, single-use nonces, and a chain token
   that turns a restored or copied database into a visible state (quarantined, forked)
   instead of two sites sharing one identity. A revoked link is answered with a
   structured `{"status": "revoked"}`.
3. **Live view** (`Live`, `LiveSocket`, `Egress`): while someone has a site open, a
   viewer lease asks the site to open a WebSocket; the console can wake the site with
   one signed call to an egress-checked public address.
4. **Organisations and teams** (`Orgs`, `Authz`, `TeamNotices`, `TeamLive`): owner,
   operator and viewer; invitations by email, joined on a confirmed address.
5. **Pages** (`SitesLive`, `SiteLive`, `AddSiteLive`, `ItemCards`, `CoreOverview`,
   `GenericReport`, `Renderers`): a card per site, what each site shares rendered by
   kind, and reports from modules installed on the console.
6. **Storage** (`Migrations` v1 to v6, `PruneWorker`): the module's own versioned
   chain, and an Oban job that prunes used nonces, links a site never confirmed, old
   link requests and snapshots past their retention.

## Verified, no change needed

- **Protocol.** The signature covers type, method, host, path, link id, key id,
  timestamp, nonce and body hash; a nonce is claimed only after the signature
  verifies, so an unsigned request can't burn one. The verdict table in
  `CheckIns.verdict/3` matches what core's `check_in.ex` sends: a site commits
  `chain_next` before sending and resends the same pair until acknowledged, held
  links included. Only the structured `revoked` reply stops a site; core treats any
  close code 4000..4099 as "don't retry", so the socket's 4003 on a superseded
  connection doesn't cause a reconnect loop.
- **Authorization.** One function, `Authz.can?/4`, and the context functions call it
  themselves; pages only hide. A site is looked up through the viewer's memberships,
  so another organisation's site redirects away. Removing the last owner is refused
  under a lock on the organisation row. An invitation joins only a confirmed email,
  in a transaction.
- **PubSub.** Topics are per organisation uuid and per link; nothing is broadcast on
  a shared topic.
- **Egress.** The wake-up call pins the address it resolved (public ranges only),
  port 443, with the hostname verified in TLS.
- **Untrusted data.** Everything a site sends is bounded and type-checked before it is
  stored (`Snapshots`, `Items`) and again before it is drawn; the renderers print
  text only, and a logo is taken only from the site's own https host. No `raw/1`, no
  `String.to_atom/1` on input, no inline `<script>`, `<style>`, `style=` or `on*=`.
- **Migrations.** Idempotent, prefix-aware, each version records itself. Core's chain
  creates none of these tables: the only console table it owns is the site side's
  `phoenix_kit_console_agent_links`.
- **Oban.** `PruneWorker` lets errors raise and is unique for 240 s.
- **Suspected and refuted** (each checked by running it or reading the producer):
  an organisation name longer than its column is refused by the changeset, not
  raised (Ecto's `validate_length` counts code points, as PostgreSQL does);
  `last_ip varchar(64)` can't overflow, core parses forwarded addresses with
  `:inet.parse_address`; `Module`, `Tab` and `Scope` functions the module calls all
  exist in core `main`.

## Findings

### 1. BUG - MEDIUM — no translation catalogue at all — **fixed**

212 `gettext` calls and seven labels declared as data, but no `priv/gettext`: no
`.pot`, no locale. Every string on every page, and the sidebar, stayed English in
every language, while `mix.exs` listed a `priv` that didn't exist in `files:`.

Fixed: `priv/gettext/default.pot` extracted (187 strings); `en`, `et` and `ru`
catalogues as the template module ships them, with `et` and `ru` translated in full,
using core's wording where core has the same term (Konsool / Консоль, Seaded /
Настройки, Saidi võti / Ключ сайта). `PhoenixKitConsole.translatable_labels/0` pins
the tab and permission labels for the extractor. `test/phoenix_kit_console/gettext_test.exs`
fails on a label that isn't pinned or a string with no `et` / `ru` translation.

The translations were written by me, not by a native speaker; worth a read by one
before release, the longer explanatory paragraphs first.

### 2. BUG - MEDIUM — a site renamed in its own admin kept its old name here — **fixed**

Every check-in carries the site's current name (its project title), and `CheckIns.seen/3`
stored it in the link's `site_info`, which nothing reads. `Site.name` was written once,
at linking. The Settings page says the name "is set on the site itself", so the page
described behaviour the code didn't have.

Fixed in `CheckIns.touch_site/3`: a non-blank text name replaces the stored one, cleaned
and cut to the column's 200 code points; a site that sends none keeps the name it was
linked with. Test: "a site renamed in its own admin shows the new name here; a blank
one keeps the old".

### 3. BUG - MEDIUM — a link request could raise on approval — **fixed**

`Linking.validate_request/1` cut the name to 200 graphemes, but `varchar(200)` counts
code points, and a NUL was left in; `approve/3` then failed inside `insert!` with a
500. The site address and return address also accepted control characters, which
reached PostgreSQL (NUL) or a redirect. The request comes from a browser redirect, so
anyone can craft one; the damage is an error page for the person approving, nothing
more.

Fixed: the name goes through `Snapshots.clean/2` (code points, no NUL), and
`Linking.origin/1` refuses any URL with a control character, which makes both
addresses `:invalid_site_url` / `:invalid_callback`. Two tests in `linking_test.exs`.

### 4. BUG - MEDIUM — daisyUI 4 classes that don't exist in daisyUI 5 — **fixed**

Ten sites in `link_live.ex` and `team_live.ex` used `form-control`, `label-text` and
`input-bordered` / `select-bordered`, which the workspace swept out on 2026-08-13:
they match nothing, and the labels render at 60% opacity. Renamed per the workspace
mapping (`fieldset`, `fieldset-legend`, borders deleted); no tag or nesting changed.
`test/daisyui_dead_classes_test.exs` keeps them out.

### 5. IMPROVEMENT - HIGH — the core floor is a release that lacks the site side — not fixed, release blocker

`mix.exs` asks for core `>= 3.12.0 and < 4.0.0`, but Hex 3.12.0 has no
`PhoenixKit.ConsoleAgent`: the module compiles only against unreleased core
(`PHOENIX_KIT_PATH`), and `mix.lock` has no `phoenix_kit` entry. The author's PR text
flags this. It can't be fixed here: the floor has to be the first core release that
contains #1108, which doesn't exist yet.

Done instead, so it can't be forgotten: `test/core_pin_conformance_test.exs` (the
`mix.exs` comment referred to it, the PR didn't have it). It checks the requirement's
shape against whatever floor is written, and without `PHOENIX_KIT_PATH` it fails
until `mix.lock` resolves core at the floor. Before publishing: release core, raise
the floor, `PHOENIX_KIT_FLOOR=1 mix deps.get`, run the suite without the path
override.

### 6. IMPROVEMENT - MEDIUM — the Team page re-read everything on every event — **fixed**

`TeamLive` reloaded members, invitations and sites on any organisation event. A site
that streams sends `:site_live` once a second to every open page of its organisation,
so an open Team page re-ran all its queries every second for values it doesn't show.
It now ignores `:site_live` and `:site_checked_in`; nothing it draws comes from either
(the site's name in the trail is set in `handle_params`, as before). Test: "a check-in or a live value doesn't
re-read the team; a team change does".

### 7. NITPICK — `Services.dispatch/2` says "never raises" but only rescued — **fixed**

A service that throws or exits (a `GenServer.call` timeout) would have failed the
check-in that announced the event. Added a `catch`.

### 8. NITPICK — Mint is called directly but wasn't declared — **fixed**

`Live` opens a `Mint.HTTP1` connection; the dependency came only through core.
Declared `{:mint, "~> 1.11"}`, core's own requirement. `mix.lock` already had it.

### 9. NITPICK — docs out of step with the code — **fixed**

`Events`' moduledoc didn't list `:site_live`; a comment in `CheckIns` said an accepted
installation next presents the `next` it sent, when it presents the same token again
(which is why `:adopt` exists).

### 10. NITPICK — database queries in `mount` — not changed

`SitesLive.mount` and `LinkLive.mount` query. Moving them to `handle_params` saves
nothing: it also runs on both the dead and the connected render. The real fix is
`assign_async` or a `connected?/1` guard, which changes what the first paint shows;
not worth it for pages this light.

### 11. NITPICK — columns that are written and never read — not changed

`candidate_next_hash`, `fork_detected_at`, `last_ip`, `wake_ok_at`, and `site_info`
apart from the name. They read as groundwork for the fork and wake-up diagnostics the
pages don't show yet. Left for the author to use or drop.

### 12. NITPICK — smaller limits worth knowing — not changed

- The sidebar (`console_children/1`) lists every site the person sees, with no cap,
  and costs two queries per admin page. Fine for tens of sites.
- A quarantined installation that presented no token can't be accepted; the owner has
  to revoke and link again.
- `Live.want/1` drops a failed wake-up silently; the page's "can't start live view"
  text covers the visible case.
- `slug(@item.key)` can give two items the same DOM id when their keys differ only in
  characters the slug drops.

## Gate

Baseline on the PR head, against local core `main`:
`PHOENIX_KIT_PATH=../phoenix_kit mix test`: 116 tests, 0 failures.

With the fixes, same setup:

- `mix test`: 129 tests, 0 failures (13 new: the rename, the two linking cases, the
  Team page events, the catalogue, the core pin and the dead-class guard).
- `mix precommit` (compile with warnings as errors, `deps.unlock --check-unused`,
  `hex.audit`, format, `credo --strict`, dialyzer): passed, 0 dialyzer errors.
- `mix gettext.extract --check-up-to-date`: clean, no fuzzy entries.

Not run, and it can't pass yet: the suite without `PHOENIX_KIT_PATH`. That is finding 5;
the new lock check in `test/core_pin_conformance_test.exs` is what fails there.

## Second look, against core 3.15.0 (2026-12-31)

- **BUG - MEDIUM (fixed): `PruneWorker` never ran on a host with an Oban schema older than
  14.** The same missing `states:` as the watchdog's (see the second look in
  `../3-site-side/CLAUDE_REVIEW.md`): no clean-up of nonces and no "stopped checking in" alert.
- **IMPROVEMENT - MEDIUM (fixed): whole errors in the log.** Three warnings in `TeamNotices`
  and the sidebar's in `phoenix_kit_console.ex` inspected the exception, and a database error
  can print the value it refused (an invited person's email). They log the exception's module
  only, as the rest of the package and core 3.15.0 do.
