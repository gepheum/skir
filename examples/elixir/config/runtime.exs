import Config

if config_env() != :test do
  port = String.to_integer(System.get_env("PORT", "8787"))
  if port not in 1..65_535, do: raise("PORT must be between 1 and 65535")
  config :skir_elixir_example, port: port
end
