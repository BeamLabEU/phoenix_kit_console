import Config

config :phoenix_kit_console, ecto_repos: [PhoenixKitConsole.Test.Repo]

# `PGDATABASE` points the suite at an existing database (a shared instance whose
# test role may not CREATE); `PGPOOL` bounds the pool. Same mechanism as core.
pg_test_db =
  case System.get_env("PGDATABASE") do
    value when is_binary(value) and value != "" -> String.trim(value)
    _ -> "phoenix_kit_console_test#{System.get_env("MIX_TEST_PARTITION")}"
  end

pg_test_pool =
  case System.get_env("PGPOOL") do
    value when is_binary(value) and value != "" ->
      case Integer.parse(String.trim(value)) do
        {size, ""} when size > 0 -> size
        _ -> raise "PGPOOL must be a positive integer, got: #{inspect(value)}"
      end

    _ ->
      System.schedulers_online() * 2
  end

config :phoenix_kit_console, PhoenixKitConsole.Test.Repo,
  username: System.get_env("PGUSER", "postgres"),
  password: System.get_env("PGPASSWORD", "postgres"),
  hostname: System.get_env("PGHOST", "localhost"),
  database: pg_test_db,
  pool: Ecto.Adapters.SQL.Sandbox,
  pool_size: pg_test_pool,
  priv: "test/support/postgres"

config :phoenix_kit, repo: PhoenixKitConsole.Test.Repo

# A dedicated key, so the console's private key is stored encrypted in tests as in
# production (and the suite proves it reads it back).
config :phoenix_kit, integrations_encryption_key: String.duplicate("k", 64)

config :phoenix_kit_console, PhoenixKitConsole.Test.Endpoint,
  secret_key_base: String.duplicate("t", 64),
  live_view: [signing_salt: "console-test-salt"],
  server: false,
  url: [host: "console.test"],
  render_errors: [formats: [html: PhoenixKitConsole.Test.Layouts]]

# The pages render bare in tests (no host dashboard layout to wrap them).
config :phoenix_kit_console, bare_layout: true

config :phoenix, :json_library, Jason

config :logger, level: :warning
