import Config

config :hydronite, ecto_repos: []

if config_env() == :test do
  import_config "test.exs"
end
