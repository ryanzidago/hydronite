[
  import_deps: [:ecto, :ecto_sql, :stream_data],
  inputs: [
    "{mix,.formatter,.credo}.exs",
    "{config,lib,test}/**/*.{ex,exs}",
    "priv/*/migrations/*.exs"
  ]
]
