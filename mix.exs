defmodule Hydronite.MixProject do
  use Mix.Project

  @spec project() :: keyword()
  def project do
    [
      app: :hydronite,
      name: "Hydronite",
      version: "0.1.0",
      elixir: "~> 1.17",
      elixirc_paths: elixirc_paths(Mix.env()),
      elixirc_options: [check_cwd: false],
      start_permanent: Mix.env() == :prod,
      aliases: aliases(),
      deps: deps(),
      cli: cli(),
      dialyzer: dialyzer(),
      ex_fuzz: ex_fuzz(Mix.env()),
      source_url: "https://github.com/ryanzidago/hydronite",
      docs: docs()
    ]
  end

  @spec application() :: keyword()
  def application do
    [
      extra_applications: [:logger]
    ]
  end

  @spec cli() :: keyword()
  def cli do
    [
      preferred_envs: [dialyzer: :test, mutate: :test]
    ]
  end

  defp elixirc_paths(:test), do: ["lib", "test/support"]
  defp elixirc_paths(_env), do: ["lib"]

  defp dialyzer do
    [
      plt_core_path: "priv/plts",
      plt_local_path: "priv/plts",
      plt_add_apps: [:ex_unit],
      flags: [
        :unmatched_returns,
        :error_handling,
        :extra_return,
        :missing_return,
        :underspecs,
        :overlapping_contract
      ]
    ]
  end

  defp ex_fuzz(:prod), do: []

  defp ex_fuzz(_env) do
    [corpus_dir: System.get_env("EX_FUZZ_CORPUS_DIR") || "_build/ex_fuzz/no-replay"]
  end

  defp deps do
    [
      {:ecto_sql, "~> 3.13"},
      {:postgrex, ">= 0.0.0"},
      {:jason, "~> 1.2"},
      {:stream_data, "~> 1.4", only: [:dev, :test]},
      {:ex_fuzz, "== 0.1.0", only: [:dev, :test]},
      {:muta,
       git: "https://github.com/ryanzidago/muta.git",
       ref: "ee2161c52c7f753a42bc88bbe950a0a1e9b46f65",
       only: [:dev, :test],
       runtime: false},
      {:credo, "~> 1.7", only: [:dev, :test], runtime: false},
      {:bylaw_credo,
       github: "ryanzidago/bylaw",
       sparse: "packages/bylaw_credo",
       ref: "41fe7797f8eeb7d8711da19176f79db1c4f418bf",
       only: [:dev, :test],
       runtime: false},
      {:dialyxir, "~> 1.4", only: [:dev, :test], runtime: false},
      {:ex_doc, "~> 0.40", only: :dev, runtime: false}
    ]
  end

  defp docs do
    [
      main: "readme",
      source_ref: "main",
      extras: [
        "README.md",
        "guides/outbox_and_retention.md",
        "guides/testing_and_factories.md",
        "LICENSE",
        "NOTICE"
      ],
      groups_for_extras: [
        Guides: [
          "guides/outbox_and_retention.md",
          "guides/testing_and_factories.md"
        ],
        Legal: ["LICENSE", "NOTICE"]
      ],
      groups_for_modules: [
        Core: [
          Hydronite,
          Hydronite.Multi,
          Hydronite.Query
        ],
        Schemas: [
          Hydronite.Transaction,
          Hydronite.Change,
          Hydronite.Outbox
        ],
        Migrations: [
          Hydronite.Migrations
        ]
      ]
    ]
  end

  defp aliases do
    [
      test: ["ecto.create --quiet", "ecto.migrate --quiet", "test"]
    ]
  end
end
