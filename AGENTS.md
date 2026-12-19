# AGENTS.md: phoenix_kit_console

The console half of PhoenixKit Console (the site half is `PhoenixKit.ConsoleAgent` in
core). What it does and the protocol: README.md.

- **Reuse core's protocol code** (`PhoenixKit.ConsoleAgent.Crypto`, `Envelope`); never
  reimplement signing or hashing here.
- **Store hashes of chain tokens and codes, never the values.**
- **One permission function**: `PhoenixKitConsole.Authz.can?/4`. Context functions check
  it themselves; pages only hide what they can't do.
- **Only a structured `{"status": "revoked"}` reply stops a site.** Never answer a
  revoked or forked link with a bare 401/403.
- Protocol routes are at the root (`/console/...`), not under the PhoenixKit prefix
  (`PhoenixKitConsole.Routes`).
- **Strings**: the catalogue is `priv/gettext` (`en`, `et`, `ru`). After adding or changing
  one: `PHOENIX_KIT_PATH=../phoenix_kit mix gettext.extract --merge`, fill the new `msgstr`
  in `et` and `ru` (`en` stays empty), clear any `#, fuzzy`. A tab or permission label is
  data the extractor can't see: add it to `PhoenixKitConsole.translatable_labels/0`.
- Tests: `PHOENIX_KIT_PATH=../phoenix_kit mix test` against a real PostgreSQL;
  `test/support/protocol_helpers.ex` signs requests exactly as a site does.
