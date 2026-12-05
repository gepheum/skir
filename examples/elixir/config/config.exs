import Config

config :skir_elixir_example, serve: config_env() != :test, port: 8787
