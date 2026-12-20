import Config

config :toscanini, Toscanini.Repo,
  database: "/tmp/toscanini_test.db",
  pool: Ecto.Adapters.SQL.Sandbox

# Sem filas nem plugins (Cron) a correr nos testes — enfileiramento é manual.
config :toscanini, Oban, testing: :manual

config :toscanini, ToscaniniWeb.Endpoint,
  http: [ip: {127, 0, 0, 1}, port: 4002],
  secret_key_base: "testsecretkey1234567890testsecretkey1234567890testsecretkey12345678"

# Sem espelho do SUBSCRIPTIONS.md nos testes (clone, commit e push no GitHub de produção).
# Os testes do SubscriptionsMirrorWorker ligam com um remote local temporário.
config :toscanini, :subscriptions_mirror_dir, nil

config :logger, level: :warning
config :phoenix, :plug_init_mode, :runtime

