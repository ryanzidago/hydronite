import Config

config :hydronite, Hydronite.TestRepo,
  username: System.get_env("PGUSER", "postgres"),
  password: System.get_env("PGPASSWORD", "postgres"),
  hostname: System.get_env("PGHOST", "127.0.0.1"),
  port: String.to_integer(System.get_env("PGPORT", "55433")),
  database: "hydronite_test#{System.get_env("DB_SUFFIX")}#{System.get_env("MIX_TEST_PARTITION")}",
  pool: Ecto.Adapters.SQL.Sandbox,
  pool_size: String.to_integer(System.get_env("TEST_POOL_SIZE", "10"))

config :hydronite, ecto_repos: [Hydronite.TestRepo]

config :logger, level: :warning
