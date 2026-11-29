%{
  configs: [
    %{
      name: "default",
      strict: true,
      files: %{
        included: [
          "lib/",
          "test/",
          "config/",
          "priv/",
          "mix.exs",
          ".formatter.exs",
          ".credo.exs"
        ],
        excluded: [~r"/_build/", ~r"/deps/"]
      },
      plugins: [
        {Bylaw.Credo.Plugin.DisableForNextDefinition, []}
      ],
      checks: %{
        extra: [
          {Bylaw.Credo.Check.Elixir.NoRaise, [excluded_paths: ["test/"]]},
          {Bylaw.Credo.Check.Elixir.NoTryRescue, []},
          {Bylaw.Credo.Check.Elixir.NoCatchAllInWithElse, []},
          {Bylaw.Credo.Check.Elixir.WithElseClause, []},
          {Bylaw.Credo.Check.Elixir.FloatUsage, []},
          {Bylaw.Credo.Check.Elixir.FullySpecifiedStructTypes, []},
          {Bylaw.Credo.Check.Elixir.FullyTypedOpts, []},
          {Bylaw.Credo.Check.Elixir.BooleanFieldsIsPrefix, []},
          {Bylaw.Credo.Check.Elixir.NoTestPathsInDocs, [files: %{included: ["lib/"]}]},
          {Bylaw.Credo.Check.Elixir.NamedSpecParams, []},
          {Bylaw.Credo.Check.Elixir.PreferListTypeSyntax, []},
          {Bylaw.Credo.Check.Elixir.PreferEmptyListChecks, []},
          {Bylaw.Credo.Check.Elixir.PreferEnumCount, []},
          {Bylaw.Credo.Check.Elixir.NoParamExtractionInFunctionHead, []},
          {Bylaw.Credo.Check.Elixir.PreferBlockIf, []},
          {Bylaw.Credo.Check.Elixir.NoComments, [allowed_directives: ["credo:", "async:"]]},
          {Bylaw.Credo.Check.Ecto.ErrorChangesetPatternMatch, []},
          {Bylaw.Credo.Check.Ecto.ExplicitAssociations,
           [
             ignore: [
               {Hydronite.Transaction, :xact_id},
               {Hydronite.Change, :xact_id},
               {Hydronite.Outbox, :last_xact_id},
               {Hydronite.Outbox, :last_transaction_id}
             ]
           ]},
          {Bylaw.Credo.Check.Ecto.PreferDateTimeOverDate, []},
          {Bylaw.Credo.Check.Ecto.UseTimestamptzInMigrations, [allow_bare_timestamps: true]},
          {Bylaw.Credo.Check.Ecto.UtcDatetimeUsecInSchemas, [allow_bare_timestamps: true]},
          {Bylaw.Credo.Check.Ecto.NoRepoTransaction, []},
          {Bylaw.Credo.Check.Ecto.TypeBeforeSchema, []},
          {Bylaw.Credo.Check.Ecto.NoAndInWhere, []},
          {Bylaw.Credo.Check.Ecto.PipeBasedQueries, []},
          {Bylaw.Credo.Check.Ecto.NamedBinding, []},
          {Bylaw.Credo.Check.Ecto.ComposablePreloadQueries, []},
          {Bylaw.Credo.Check.Ecto.NoRepoPreloadAfterQuery, []},
          {Bylaw.Credo.Check.Ecto.UseMyAppSchema,
           [files: %{excluded: ["test/support/schemas.ex"]}]},
          {Bylaw.Credo.Check.Ecto.PreferRepoOneOverAllFirst, []},
          {Bylaw.Credo.Check.Ecto.PreferOrderByOverRepoAllEnumSort, []},
          {Bylaw.Credo.Check.Testing.NoSleepInTests, []},
          {Bylaw.Credo.Check.Testing.NoUnseededRandomness, []},
          {Bylaw.Credo.Check.Testing.NoDescribeBlocks, []},
          {Bylaw.Credo.Check.Testing.NoSetupInTests,
           [excluded_paths: ["test/support/"], files: %{included: ["test/"]}]},
          {Bylaw.Credo.Check.Testing.RequireAsyncTests,
           [case_modules: [Hydronite.DataCase], files: %{excluded: ["test/support/"]}]},
          {Bylaw.Credo.Check.Testing.NoGlobalStateInAsyncTests, []},
          {Bylaw.Credo.Check.Testing.NoGlobalStateInTests, []},
          {Bylaw.Credo.Check.Testing.NoLiteralReceiveTimeout, []},
          {Credo.Check.Warning.MixEnv, [excluded_paths: ["mix.exs"]]},
          {Credo.Check.Warning.MapGetUnsafePass, []},
          {Credo.Check.Warning.UnsafeToAtom, []},
          {Credo.Check.Readability.ImplTrue, []},
          {Credo.Check.Readability.AliasAs, []},
          {Credo.Check.Readability.Specs, []},
          {Credo.Check.Readability.OnePipePerLine, []},
          {Credo.Check.Readability.MultiAlias, []},
          {Credo.Check.Consistency.MultiAliasImportRequireUse, []},
          {Credo.Check.Consistency.SpaceAroundOperators, []},
          {Credo.Check.Readability.StringSigils, []}
        ]
      }
    }
  ]
}
