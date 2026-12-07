# AGENTS.md: phoenix_kit_console

The console half of PhoenixKit Console (the site half is `PhoenixKit.ConsoleAgent` in
core). Plan and decisions: the vault note "PhoenixKit Console — plan".

- **Reuse core's protocol code** (`PhoenixKit.ConsoleAgent.Crypto`, `Envelope`); never
  reimplement signing or hashing here.
- **Store hashes of chain tokens and codes, never the values.**
- **One permission function**: `PhoenixKitConsole.Authz.can?/4`. Context functions check
  it themselves; pages only hide what they can't do.
- **Only a structured `{"status": "revoked"}` reply stops a site.** Never answer a
  revoked or forked link with a bare 401/403.
- Protocol routes are at the root (`/console/...`), not under the PhoenixKit prefix
  (`PhoenixKitConsole.Routes`).
- Tests: `PHOENIX_KIT_PATH=../phoenix_kit mix test` against a real PostgreSQL;
  `test/support/protocol_helpers.ex` signs requests exactly as a site does.
