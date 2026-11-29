defmodule Hydronite.MigrationsTest do
  # async: false because DDL migrations run outside the SQL sandbox
  use Hydronite.DataCase, async: false, sandbox: false

  alias Hydronite.Query
  alias Hydronite.Test.AltItem
  alias Hydronite.Test.ChildItem
  alias Hydronite.Test.ParentItem
  alias Hydronite.Test.UniqueItem

  defmodule CustomPrefixMigration do
    use Ecto.Migration

    @spec up() :: :ok
    def up do
      :ok = Hydronite.Migrations.up(prefix: "hydronite_alt")

      create table(:alt_items, prefix: "public") do
        add(:title, :string, null: false)
        add(:secret, :string)
      end

      :ok =
        Hydronite.Migrations.create_trigger(:alt_items,
          prefix: "hydronite_alt",
          filtered_columns: ["secret"]
        )

      :ok =
        Hydronite.Migrations.put_trigger_config(:alt_items, :store_changed_from, false,
          prefix: "hydronite_alt"
        )

      :ok =
        Hydronite.Migrations.put_trigger_config(:alt_items, :excluded_columns, [],
          prefix: "hydronite_alt"
        )

      :ok =
        Hydronite.Migrations.put_trigger_config(:alt_items, :mode, :capture,
          prefix: "hydronite_alt"
        )

      :ok
    end

    @spec down() :: :ok
    def down do
      :ok = Hydronite.Migrations.drop_trigger(:alt_items, prefix: "hydronite_alt")
      drop(table(:alt_items, prefix: "public"))
      :ok = Hydronite.Migrations.down(prefix: "hydronite_alt")
      :ok
    end
  end

  defmodule ReservedKeywordsMigration do
    use Ecto.Migration

    @spec up() :: :ok
    def up do
      Hydronite.Migrations.up(prefix: "default")
      execute(~s|CREATE SCHEMA IF NOT EXISTS "order"|)

      execute("""
      CREATE TABLE "order"."user" (
        id BIGSERIAL PRIMARY KEY,
        name VARCHAR NOT NULL,
        note VARCHAR
      )
      """)

      Hydronite.Migrations.create_trigger(:user, prefix: "default", table_prefix: "order")

      Hydronite.Migrations.put_trigger_config(:user, :excluded_columns, ["note"],
        prefix: "default",
        table_prefix: "order"
      )

      :ok
    end

    @spec down() :: :ok
    def down do
      Hydronite.Migrations.drop_trigger(:user, prefix: "default", table_prefix: "order")
      execute(~s|DROP TABLE IF EXISTS "order"."user"|)
      execute(~s|DROP SCHEMA IF EXISTS "order"|)
      Hydronite.Migrations.down(prefix: "default", drop_schema: false)
      :ok
    end
  end

  defmodule MissingTriggerConfigMigration do
    use Ecto.Migration

    @spec up() :: :ok
    def up do
      Hydronite.Migrations.put_trigger_config(:does_not_exist, :mode, :ignore)
      :ok
    end

    @spec down() :: :ok
    def down, do: :ok
  end

  defmodule RlsMigration do
    use Ecto.Migration

    @spec up() :: :ok
    def up do
      Hydronite.Migrations.up(prefix: "hydronite_rls")

      execute("""
      ALTER TABLE "hydronite_rls".transactions
        ADD COLUMN organisation_id uuid NOT NULL DEFAULT NULLIF(current_setting('app.org_id', true), '')::uuid
      """)

      execute("""
      CREATE TABLE public.rls_items (
        id BIGSERIAL PRIMARY KEY,
        organisation_id uuid NOT NULL DEFAULT NULLIF(current_setting('app.org_id', true), '')::uuid,
        title VARCHAR NOT NULL
      )
      """)

      Hydronite.Migrations.create_trigger(:rls_items, prefix: "hydronite_rls")

      execute("ALTER TABLE \"hydronite_rls\".transactions ENABLE ROW LEVEL SECURITY")
      execute("ALTER TABLE \"hydronite_rls\".transactions FORCE ROW LEVEL SECURITY")
      execute("ALTER TABLE \"hydronite_rls\".changes ENABLE ROW LEVEL SECURITY")
      execute("ALTER TABLE \"hydronite_rls\".changes FORCE ROW LEVEL SECURITY")
      execute("ALTER TABLE public.rls_items ENABLE ROW LEVEL SECURITY")
      execute("ALTER TABLE public.rls_items FORCE ROW LEVEL SECURITY")

      execute("""
      CREATE POLICY tenant ON "hydronite_rls".transactions
        USING (organisation_id = NULLIF(current_setting('app.org_id', true), '')::uuid)
        WITH CHECK (organisation_id = NULLIF(current_setting('app.org_id', true), '')::uuid)
      """)

      execute("""
      CREATE POLICY tenant ON "hydronite_rls".changes
        USING (EXISTS (SELECT 1 FROM "hydronite_rls".transactions t WHERE t.id = changes.transaction_id))
        WITH CHECK (EXISTS (SELECT 1 FROM "hydronite_rls".transactions t WHERE t.id = changes.transaction_id))
      """)

      execute("""
      CREATE POLICY tenant ON public.rls_items
        USING (organisation_id = NULLIF(current_setting('app.org_id', true), '')::uuid)
        WITH CHECK (organisation_id = NULLIF(current_setting('app.org_id', true), '')::uuid)
      """)

      execute("""
      DO $$
      BEGIN
        IF NOT EXISTS (SELECT FROM pg_roles WHERE rolname = 'hydronite_rls_test_role') THEN
          CREATE ROLE hydronite_rls_test_role NOLOGIN NOSUPERUSER NOBYPASSRLS;
        END IF;
      END
      $$;
      """)

      execute("GRANT USAGE ON SCHEMA hydronite_rls TO hydronite_rls_test_role")

      execute(
        "GRANT SELECT, INSERT, UPDATE, DELETE ON hydronite_rls.transactions TO hydronite_rls_test_role"
      )

      execute("GRANT SELECT, INSERT ON hydronite_rls.changes TO hydronite_rls_test_role")
      execute("GRANT SELECT ON hydronite_rls.triggers TO hydronite_rls_test_role")

      execute(
        "GRANT USAGE, SELECT ON ALL SEQUENCES IN SCHEMA hydronite_rls TO hydronite_rls_test_role"
      )

      execute(
        "GRANT SELECT, INSERT, UPDATE, DELETE ON public.rls_items TO hydronite_rls_test_role"
      )

      execute(
        "GRANT USAGE, SELECT ON SEQUENCE public.rls_items_id_seq TO hydronite_rls_test_role"
      )

      :ok
    end

    @spec down() :: :ok
    def down do
      Hydronite.Migrations.drop_trigger(:rls_items, prefix: "hydronite_rls")
      execute("DROP TABLE IF EXISTS public.rls_items")
      Hydronite.Migrations.down(prefix: "hydronite_rls")
      :ok
    end
  end

  test "up/1 and down/1 run cleanly and support a custom prefix schema" do
    on_exit(fn ->
      TestRepo.query!("DROP TABLE IF EXISTS public.alt_items")
      TestRepo.query!("DROP SCHEMA IF EXISTS hydronite_alt CASCADE")
      TestRepo.query!("DELETE FROM schema_migrations WHERE version >= 20261128000002")
    end)

    Ecto.Migrator.up(TestRepo, 20_261_128_000_002, CustomPrefixMigration, log: false)

    {:ok, :ok} =
      Hydronite.transact(
        TestRepo,
        fn ->
          TestRepo.query!("INSERT INTO public.alt_items (title, secret) VALUES ('hi', 'shh')")
          {:ok, :ok}
        end,
        meta: %{source: "alt"},
        prefix: "hydronite_alt"
      )

    [tx] =
      TestRepo.all(Query.transactions(prefix: "hydronite_alt", preload: true), prepare: :unnamed)

    assert tx.meta == %{"source" => "alt"}
    assert [change] = tx.changes
    assert change.data["secret"] == "[FILTERED]"

    Ecto.Migrator.down(TestRepo, 20_261_128_000_002, CustomPrefixMigration, log: false)

    %{rows: [[exists?]]} =
      TestRepo.query!(
        "SELECT EXISTS (SELECT 1 FROM information_schema.schemata WHERE schema_name = 'hydronite_alt')"
      )

    refute exists?
  end

  test "supports SQL reserved keywords as schema, table, and prefix identifiers and drop_schema: false" do
    on_exit(fn ->
      TestRepo.query!(~s|DROP TABLE IF EXISTS "order"."user"|)
      TestRepo.query!(~s|DROP SCHEMA IF EXISTS "order" CASCADE|)
      TestRepo.query!(~s|DROP SCHEMA IF EXISTS "default" CASCADE|)
      TestRepo.query!("DELETE FROM schema_migrations WHERE version >= 20261128000002")
    end)

    Ecto.Migrator.up(TestRepo, 20_261_128_000_003, ReservedKeywordsMigration, log: false)

    {:ok, :ok} =
      Hydronite.transact(
        TestRepo,
        fn ->
          TestRepo.query!(~s|INSERT INTO "order"."user" (name, note) VALUES ('ada', 'skip')|)
          TestRepo.query!(~s|UPDATE "order"."user" SET name = 'grace', note = 'still_skip'|)

          Hydronite.transact(
            TestRepo,
            fn ->
              TestRepo.query!(~s|DELETE FROM "order"."user"|)
              {:ok, :ok}
            end,
            meta: %{step: "cleanup"},
            prefix: "default"
          )
        end,
        meta: %{actor: "admin"},
        prefix: "default"
      )

    [outer_tx, inner_tx] =
      Query.transactions(prefix: "default", preload: true)
      |> order_by([transaction: t], asc: t.id)
      |> TestRepo.all(prepare: :unnamed)

    assert Enum.map(outer_tx.changes, & &1.op) == [:insert, :update]
    refute Map.has_key?(hd(outer_tx.changes).data, "note")
    assert Enum.map(inner_tx.changes, & &1.op) == [:delete]

    Ecto.Migrator.down(TestRepo, 20_261_128_000_003, ReservedKeywordsMigration, log: false)

    %{rows: [[schema_exists?]]} =
      TestRepo.query!(
        "SELECT EXISTS (SELECT 1 FROM information_schema.schemata WHERE schema_name = 'default')"
      )

    %{rows: [[table_exists?]]} =
      TestRepo.query!(
        "SELECT EXISTS (SELECT 1 FROM information_schema.tables WHERE table_schema = 'default' AND table_name = 'transactions')"
      )

    %{rows: [[helpers_exist?]]} =
      TestRepo.query!("""
      SELECT EXISTS (
        SELECT 1
        FROM pg_proc p
        JOIN pg_namespace n ON n.oid = p.pronamespace
        WHERE n.nspname = 'default'
          AND p.proname IN ('begin_transaction', 'end_transaction', 'prevent_truncate')
      )
      """)

    assert schema_exists?
    refute table_exists?
    refute helpers_exist?
  end

  test "put_trigger_config/4 fails loudly when the target trigger does not exist" do
    error =
      assert_raise ArgumentError, fn ->
        Ecto.Migrator.up(TestRepo, 20_261_128_000_004, MissingTriggerConfigMigration, log: false)
      end

    assert Exception.message(error) =~ "no trigger record for public.does_not_exist"
  end

  test "works under non-superuser FORCE ROW LEVEL SECURITY with nested transactions and pruning" do
    on_exit(fn ->
      TestRepo.query!("DROP TABLE IF EXISTS public.rls_items")
      TestRepo.query!("DROP SCHEMA IF EXISTS hydronite_rls CASCADE")
      TestRepo.query!("DELETE FROM schema_migrations WHERE version >= 20261128000002")

      TestRepo.query!("""
      DO $$
      BEGIN
        IF EXISTS (SELECT FROM pg_roles WHERE rolname = 'hydronite_rls_test_role') THEN
          DROP OWNED BY hydronite_rls_test_role;
          DROP ROLE hydronite_rls_test_role;
        END IF;
      END
      $$;
      """)
    end)

    Ecto.Migrator.up(TestRepo, 20_261_128_000_005, RlsMigration, log: false)

    org_a = "11111111-1111-4111-8111-111111111111"
    org_b = "22222222-2222-4222-8222-222222222222"

    {:ok, _inner_tx} =
      TestRepo.transact(fn ->
        TestRepo.query!("SET LOCAL ROLE hydronite_rls_test_role")
        TestRepo.query!("SELECT set_config('app.org_id', $1, true)", [org_a])

        Hydronite.transact(
          TestRepo,
          fn ->
            TestRepo.query!("INSERT INTO public.rls_items (title) VALUES ('item_a')")

            Hydronite.transact(
              TestRepo,
              fn -> {:ok, :noop} end,
              meta: %{actor: "org_a_pruned"},
              prefix: "hydronite_rls",
              empty: :prune
            )

            Hydronite.transact(
              TestRepo,
              fn ->
                TestRepo.query!("UPDATE public.rls_items SET title = 'item_a2'")
                Hydronite.put_meta(TestRepo, %{updated: true}, prefix: "hydronite_rls")
              end,
              meta: %{actor: "org_a_inner"},
              prefix: "hydronite_rls"
            )
          end,
          meta: %{actor: "org_a_outer"},
          prefix: "hydronite_rls"
        )
      end)

    {:ok, org_a_txs} =
      TestRepo.transact(fn ->
        TestRepo.query!("SET LOCAL ROLE hydronite_rls_test_role")
        TestRepo.query!("SELECT set_config('app.org_id', $1, true)", [org_a])

        rows =
          Query.transactions(prefix: "hydronite_rls", preload: true)
          |> order_by([transaction: t], asc: t.id)
          |> TestRepo.all()

        {:ok, rows}
      end)

    assert Enum.map(org_a_txs, & &1.meta["actor"]) == ["org_a_outer", "org_a_inner"]
    assert Enum.at(org_a_txs, 1).meta["updated"] == true
    assert Enum.map(Enum.at(org_a_txs, 0).changes, & &1.op) == [:insert]
    assert Enum.map(Enum.at(org_a_txs, 1).changes, & &1.op) == [:update]

    {:ok, org_b_txs} =
      TestRepo.transact(fn ->
        TestRepo.query!("SET LOCAL ROLE hydronite_rls_test_role")
        TestRepo.query!("SELECT set_config('app.org_id', $1, true)", [org_b])
        {:ok, TestRepo.all(Query.transactions(prefix: "hydronite_rls"))}
      end)

    assert Enum.empty?(org_b_txs)

    Ecto.Migrator.down(TestRepo, 20_261_128_000_005, RlsMigration, log: false)
  end

  defmodule TriggerConfigMigration do
    use Ecto.Migration

    @spec up() :: :ok
    def up do
      Hydronite.Migrations.up(prefix: "hydronite_cfg")

      execute("""
      CREATE TABLE public.cfg_items (
        id BIGSERIAL PRIMARY KEY,
        code VARCHAR NOT NULL,
        note VARCHAR,
        secret VARCHAR
      )
      """)

      Hydronite.Migrations.create_trigger(:cfg_items, prefix: "hydronite_cfg")
      :ok
    end

    @spec down() :: :ok
    def down do
      Hydronite.Migrations.drop_trigger(:cfg_items, prefix: "hydronite_cfg")
      execute("DROP TABLE IF EXISTS public.cfg_items")
      Hydronite.Migrations.down(prefix: "hydronite_cfg")
      :ok
    end
  end

  defmodule UpdateAllTriggerConfigMigration do
    use Ecto.Migration

    @spec up() :: :ok
    def up do
      Hydronite.Migrations.put_trigger_config(:cfg_items, :primary_key_columns, ["code"],
        prefix: "hydronite_cfg"
      )

      Hydronite.Migrations.put_trigger_config(:cfg_items, :excluded_columns, ["note"],
        prefix: "hydronite_cfg"
      )

      Hydronite.Migrations.put_trigger_config(:cfg_items, :filtered_columns, ["secret"],
        prefix: "hydronite_cfg"
      )

      Hydronite.Migrations.put_trigger_config(:cfg_items, :store_changed_from, false,
        prefix: "hydronite_cfg"
      )

      Hydronite.Migrations.put_trigger_config(:cfg_items, :mode, :ignore, prefix: "hydronite_cfg")
      :ok
    end

    @spec down() :: :ok
    def down, do: :ok
  end

  defmodule AltSchemaMigration do
    use Ecto.Migration

    @spec up() :: :ok
    def up do
      Hydronite.Migrations.up(prefix: "hydronite_alt_full")

      execute("""
      CREATE TABLE public.alt_items (
        id BIGSERIAL PRIMARY KEY,
        title VARCHAR NOT NULL,
        secret VARCHAR,
        note VARCHAR
      )
      """)

      Hydronite.Migrations.create_trigger(:alt_items,
        prefix: "hydronite_alt_full",
        filtered_columns: ["secret"]
      )

      :ok
    end

    @spec down() :: :ok
    def down do
      Hydronite.Migrations.drop_trigger(:alt_items, prefix: "hydronite_alt_full")
      execute("DROP TABLE IF EXISTS public.alt_items")
      Hydronite.Migrations.down(prefix: "hydronite_alt_full")
      :ok
    end
  end

  defmodule CascadeAndUniqueMigration do
    use Ecto.Migration

    @spec up() :: :ok
    def up do
      execute("""
      CREATE TABLE public.parent_items (
        id BIGSERIAL PRIMARY KEY,
        name VARCHAR NOT NULL
      )
      """)

      execute("""
      CREATE TABLE public.child_items (
        id BIGSERIAL PRIMARY KEY,
        parent_item_id BIGINT NOT NULL REFERENCES public.parent_items(id) ON DELETE CASCADE,
        label VARCHAR NOT NULL
      )
      """)

      execute("""
      CREATE TABLE public.unique_items (
        id BIGSERIAL PRIMARY KEY,
        code VARCHAR NOT NULL
      )
      """)

      execute("CREATE UNIQUE INDEX unique_items_code_index ON public.unique_items (code)")

      Hydronite.Migrations.create_trigger(:parent_items)
      Hydronite.Migrations.create_trigger(:child_items)
      Hydronite.Migrations.create_trigger(:unique_items)
      :ok
    end

    @spec down() :: :ok
    def down do
      Hydronite.Migrations.drop_trigger(:unique_items)
      Hydronite.Migrations.drop_trigger(:child_items)
      Hydronite.Migrations.drop_trigger(:parent_items)
      execute("DROP TABLE IF EXISTS public.unique_items")
      execute("DROP TABLE IF EXISTS public.child_items")
      execute("DROP TABLE IF EXISTS public.parent_items")
      :ok
    end
  end

  defmodule InvalidKeyMigration do
    use Ecto.Migration

    @spec up() :: :ok
    def up do
      Hydronite.Migrations.put_trigger_config(:items, :unknown_key, true)
    end

    @spec down() :: :ok
    def down, do: :ok
  end

  defmodule InvalidListTypeMigration do
    use Ecto.Migration

    @spec up() :: :ok
    def up do
      Hydronite.Migrations.put_trigger_config(:items, :excluded_columns, "not_a_list")
    end

    @spec down() :: :ok
    def down, do: :ok
  end

  defmodule InvalidListElementMigration do
    use Ecto.Migration

    @spec up() :: :ok
    def up do
      Hydronite.Migrations.put_trigger_config(:items, :filtered_columns, [:atom_element])
    end

    @spec down() :: :ok
    def down, do: :ok
  end

  defmodule InvalidBoolMigration do
    use Ecto.Migration

    @spec up() :: :ok
    def up do
      Hydronite.Migrations.put_trigger_config(:items, :store_changed_from, "yes")
    end

    @spec down() :: :ok
    def down, do: :ok
  end

  defmodule InvalidModeMigration do
    use Ecto.Migration

    @spec up() :: :ok
    def up do
      Hydronite.Migrations.put_trigger_config(:items, :mode, :bogus)
    end

    @spec down() :: :ok
    def down, do: :ok
  end

  defmodule DuplicateTriggerMigration do
    use Ecto.Migration

    @spec up() :: :ok
    def up do
      Hydronite.Migrations.create_trigger(:items)
    end

    @spec down() :: :ok
    def down, do: :ok
  end

  defmodule MissingSchemaConfigMigration do
    use Ecto.Migration

    @spec up() :: :ok
    def up do
      Hydronite.Migrations.put_trigger_config(:cfg_items, :mode, :capture,
        prefix: "missing_schema"
      )
    end

    @spec down() :: :ok
    def down, do: :ok
  end

  test "put_trigger_config/4 applies all configuration keys and validates invalid options" do
    on_exit(fn ->
      TestRepo.query!("DROP TABLE IF EXISTS public.cfg_items")
      TestRepo.query!("DROP SCHEMA IF EXISTS hydronite_cfg CASCADE")
      TestRepo.query!("DELETE FROM schema_migrations WHERE version >= 20261128000002")
    end)

    Ecto.Migrator.up(TestRepo, 20_261_129_000_001, TriggerConfigMigration, log: false)

    {:ok, :default_checked} =
      Hydronite.transact(
        TestRepo,
        fn ->
          TestRepo.query!(
            "INSERT INTO public.cfg_items (code, note, secret) VALUES ('k0', 'n0', 's0')"
          )

          TestRepo.query!("UPDATE public.cfg_items SET secret = 's1' WHERE code = 'k0'")
          {:ok, :default_checked}
        end,
        meta: %{suite: "default_store_changed_from"},
        prefix: "hydronite_cfg"
      )

    [_ins, default_update] =
      Query.transactions(prefix: "hydronite_cfg", preload: true)
      |> TestRepo.one!()
      |> Map.fetch!(:changes)

    assert default_update.changed_from == %{"secret" => "s0"}

    Ecto.Migrator.up(TestRepo, 20_261_129_000_002, UpdateAllTriggerConfigMigration, log: false)

    {:ok, :ok} =
      Hydronite.transact(
        TestRepo,
        fn ->
          TestRepo.query!(
            "INSERT INTO public.cfg_items (code, note, secret) VALUES ('k1', 'drop_me', 'shh')"
          )

          Hydronite.override_mode(TestRepo, to: :capture, prefix: "hydronite_cfg")

          TestRepo.query!(
            "INSERT INTO public.cfg_items (code, note, secret) VALUES ('k2', 'skip_note', 'top_secret')"
          )

          TestRepo.query!("UPDATE public.cfg_items SET secret = 'next_secret' WHERE code = 'k2'")
          {:ok, :ok}
        end,
        meta: %{suite: "cfg"},
        prefix: "hydronite_cfg"
      )

    [default_tx, cfg_tx] =
      Query.transactions(prefix: "hydronite_cfg", preload: true)
      |> order_by([transaction: t], asc: t.id)
      |> TestRepo.all()

    assert default_tx.meta["suite"] == "default_store_changed_from"
    [insert_change, update_change] = cfg_tx.changes

    assert insert_change.table_pk == ["k2"]
    refute Map.has_key?(insert_change.data, "note")
    assert insert_change.data["secret"] == "[FILTERED]"

    assert update_change.changed == ["secret"]
    assert update_change.changed_from == nil
    assert update_change.data["secret"] == "[FILTERED]"

    Enum.each(
      [
        {20_261_129_000_003, InvalidKeyMigration, ~r/unknown trigger config key/},
        {20_261_129_000_004, InvalidListTypeMigration, ~r/expected a list of strings/},
        {20_261_129_000_005, InvalidListElementMigration, ~r/expected a list of strings/},
        {20_261_129_000_006, InvalidBoolMigration, ~r/expected a boolean/},
        {20_261_129_000_007, InvalidModeMigration, ~r/expected :capture or :ignore/}
      ],
      fn {version, mod, pattern} ->
        assert_raise ArgumentError, pattern, fn ->
          Ecto.Migrator.up(TestRepo, version, mod, log: false)
        end
      end
    )

    assert_raise Postgrex.Error, fn ->
      Ecto.Migrator.up(TestRepo, 20_261_129_000_008, DuplicateTriggerMigration, log: false)
    end

    assert_raise Postgrex.Error, fn ->
      Ecto.Migrator.up(TestRepo, 20_261_129_000_009, MissingSchemaConfigMigration, log: false)
    end

    Ecto.Migrator.down(TestRepo, 20_261_129_000_002, UpdateAllTriggerConfigMigration, log: false)
    Ecto.Migrator.down(TestRepo, 20_261_129_000_001, TriggerConfigMigration, log: false)
  end

  test "supports custom prefix across every Hydronite and Query API and isolates concurrent prefixes" do
    on_exit(fn ->
      Hydronite.without_capture(TestRepo, fn ->
        TestRepo.query!("TRUNCATE public.items, hydronite.transactions RESTART IDENTITY CASCADE")
      end)

      TestRepo.query!("DROP TABLE IF EXISTS public.alt_items")
      TestRepo.query!("DROP SCHEMA IF EXISTS hydronite_alt_full CASCADE")
      TestRepo.query!("DELETE FROM schema_migrations WHERE version >= 20261129000000")
    end)

    Ecto.Migrator.up(TestRepo, 20_261_129_000_010, AltSchemaMigration, log: false)

    {:ok, item} =
      Hydronite.transact(
        TestRepo,
        fn ->
          {:ok, outer_item} =
            Hydronite.transact(
              TestRepo,
              fn ->
                current = TestRepo.one!(Query.current_transaction(prefix: "hydronite_alt_full"))
                assert current.meta == %{"actor" => "alt_root"}

                inserted = TestRepo.insert!(%AltItem{title: "first", secret: "s1", note: "n1"})

                Hydronite.transact(
                  TestRepo,
                  fn ->
                    TestRepo.query!(
                      "INSERT INTO public.items (name) VALUES ('default_prefix_isolated')"
                    )

                    {:ok, default_cur} = {:ok, TestRepo.one!(Query.current_transaction())}
                    assert default_cur.meta == %{"actor" => "default_outer"}

                    alt_cur =
                      TestRepo.one!(Query.current_transaction(prefix: "hydronite_alt_full"))

                    assert alt_cur.meta == %{"actor" => "alt_root"}
                    :ok = Hydronite.override_mode(TestRepo, to: :ignore)

                    TestRepo.query!(
                      "INSERT INTO public.items (name) VALUES ('default_ignored_only')"
                    )

                    {:ok, :default_ok}
                  end,
                  meta: %{actor: "default_outer"}
                )

                alt_after_default = TestRepo.insert!(%AltItem{title: "second", secret: "s2"})

                {:ok, _pruned} =
                  Hydronite.transact(
                    TestRepo,
                    fn -> {:ok, :empty} end,
                    meta: %{actor: "alt_pruned"},
                    prefix: "hydronite_alt_full",
                    empty: :prune
                  )

                skipped =
                  Hydronite.without_capture(
                    TestRepo,
                    fn -> TestRepo.insert!(%AltItem{title: "bypassed", secret: "s3"}) end,
                    prefix: "hydronite_alt_full"
                  )

                assert skipped.title == "bypassed"

                {:ok, _child_ok} =
                  Hydronite.transact(
                    TestRepo,
                    fn ->
                      child_cur =
                        TestRepo.one!(Query.current_transaction(prefix: "hydronite_alt_full"))

                      assert child_cur.meta == %{"actor" => "alt_child"}
                      Hydronite.put_meta(TestRepo, %{done: true}, prefix: "hydronite_alt_full")

                      TestRepo.update!(Ecto.Changeset.change(inserted, title: "first_updated"))
                      {:ok, :child_done}
                    end,
                    meta: %{actor: "alt_child"},
                    prefix: "hydronite_alt_full"
                  )

                assert alt_after_default.title == "second"
                {:ok, inserted}
              end,
              meta: %{actor: "alt_root"},
              prefix: "hydronite_alt_full"
            )

          {:ok, outer_item}
        end,
        meta: %{actor: "alt_host_wrapper"}
      )

    assert TestRepo.one(Query.current_transaction(prefix: "hydronite_alt_full"),
             prepare: :unnamed
           ) ==
             nil

    roots =
      Query.roots(prefix: "hydronite_alt_full")
      |> order_by([transaction: t], asc: t.id)
      |> TestRepo.all(prepare: :unnamed)

    assert [alt_root] = roots
    assert alt_root.meta == %{"actor" => "alt_root"}

    [tree] =
      alt_root.id
      |> Query.tree(prefix: "hydronite_alt_full", preload: true)
      |> TestRepo.all(prepare: :unnamed)
      |> Query.nest()

    assert Enum.map(tree.changes, & &1.data["title"]) == ["first", "second"]
    assert [child] = tree.children
    assert child.meta == %{"actor" => "alt_child", "done" => true}
    assert Enum.map(child.changes, & &1.op) == [:update]

    alt_item_changes =
      item
      |> Query.changes(prefix: "hydronite_alt_full", preload: true)
      |> TestRepo.all(prepare: :unnamed)

    assert Enum.map(alt_item_changes, &{&1.op, &1.transaction.meta["actor"]}) == [
             {:insert, "alt_root"},
             {:update, "alt_child"}
           ]

    default_changes =
      Query.transactions(preload: true)
      |> order_by([transaction: t], asc: t.id)
      |> TestRepo.all()
      |> Enum.flat_map(& &1.changes)

    assert Enum.map(default_changes, & &1.data["name"]) == ["default_prefix_isolated"]

    Ecto.Migrator.down(TestRepo, 20_261_129_000_010, AltSchemaMigration, log: false)
  end

  test "enforces transaction constraints, cascades, and nested FK/unique savepoint recovery" do
    on_exit(fn ->
      Hydronite.without_capture(TestRepo, fn ->
        TestRepo.query!("TRUNCATE public.items, hydronite.transactions RESTART IDENTITY CASCADE")
      end)

      TestRepo.query!("DROP TABLE IF EXISTS public.unique_items")
      TestRepo.query!("DROP TABLE IF EXISTS public.child_items")
      TestRepo.query!("DROP TABLE IF EXISTS public.parent_items")

      TestRepo.query!(
        "DELETE FROM hydronite.triggers WHERE table_name IN ('parent_items', 'child_items', 'unique_items')"
      )

      TestRepo.query!("DELETE FROM schema_migrations WHERE version >= 20261129000000")
    end)

    Ecto.Migrator.up(TestRepo, 20_261_129_000_020, CascadeAndUniqueMigration, log: false)

    bad_parent_err =
      assert_raise Postgrex.Error, fn ->
        TestRepo.query!("INSERT INTO hydronite.transactions (parent_id) VALUES (999999999)")
      end

    assert bad_parent_err.postgres.code == :foreign_key_violation
    assert Exception.message(bad_parent_err) =~ "parent transaction 999999999 does not exist"

    {:ok, {parent, child}} =
      Hydronite.transact(
        TestRepo,
        fn ->
          parent = TestRepo.insert!(%ParentItem{name: "p1"})
          child = TestRepo.insert!(%ChildItem{parent_item_id: parent.id, label: "c1"})
          {:ok, {parent, child}}
        end,
        meta: %{step: "seed_family"}
      )

    {:ok, %UniqueItem{code: "uniq-2"}} =
      Hydronite.transact(
        TestRepo,
        fn ->
          Hydronite.transact(
            TestRepo,
            fn ->
              TestRepo.delete!(parent)
              {:ok, :deleted_parent}
            end,
            meta: %{step: "cascade_delete"}
          )

          TestRepo.insert!(%UniqueItem{code: "uniq-1"})

          {:error, :duplicate_changeset} =
            Hydronite.transact(
              TestRepo,
              fn ->
                changeset =
                  %UniqueItem{code: "uniq-1"}
                  |> Ecto.Changeset.change()
                  |> Ecto.Changeset.unique_constraint(:code, name: :unique_items_code_index)

                case TestRepo.insert(changeset) do
                  {:ok, row} -> {:ok, row}
                  {:error, _cs} -> {:error, :duplicate_changeset}
                end
              end,
              meta: %{step: "unique_changeset_abort"},
              savepoint: true
            )

          {:ok, TestRepo.insert!(%UniqueItem{code: "uniq-2"})}
        end,
        meta: %{step: "cascade_and_unique_outer"}
      )

    [parent_del] =
      from(c in Hydronite.Change, prefix: "hydronite", as: :change)
      |> where([change: c], c.table_name == "parent_items")
      |> where([change: c], c.op == :delete)
      |> preload([change: c], [:transaction])
      |> TestRepo.all()

    [child_del] =
      from(c in Hydronite.Change, prefix: "hydronite", as: :change)
      |> where([change: c], c.table_name == "child_items")
      |> where([change: c], c.op == :delete)
      |> preload([change: c], [:transaction])
      |> TestRepo.all()

    assert child_del.table_pk == [Integer.to_string(child.id)]
    assert parent_del.transaction.meta["step"] == "cascade_delete"
    assert child_del.transaction.meta["step"] == "cascade_delete"

    check_err =
      assert_raise Postgrex.Error, fn ->
        TestRepo.query!("UPDATE hydronite.transactions SET depth = 0 WHERE id = $1", [
          parent_del.transaction_id
        ])
      end

    assert check_err.postgres.code == :check_violation

    root_id =
      from(t in Hydronite.Transaction, prefix: "hydronite", as: :transaction)
      |> where([transaction: t], is_nil(t.parent_id))
      |> order_by([transaction: t], desc: t.id)
      |> limit(1)
      |> select([transaction: t], t.id)
      |> TestRepo.one!()

    {deleted_roots, nil} =
      from(t in Hydronite.Transaction, prefix: "hydronite", as: :transaction)
      |> where([transaction: t], t.id == ^root_id)
      |> TestRepo.delete_all()

    assert deleted_roots == 1

    surviving_children =
      from(t in Hydronite.Transaction, prefix: "hydronite", as: :transaction)
      |> where([transaction: t], t.root_id == ^root_id)
      |> TestRepo.all()

    assert Enum.empty?(surviving_children)

    Ecto.Migrator.down(TestRepo, 20_261_129_000_020, CascadeAndUniqueMigration, log: false)
  end

  defmodule AuditLogDefaultPrefixMigration do
    use Ecto.Migration

    @spec up() :: :ok
    def up do
      Hydronite.Migrations.up()

      execute("""
      CREATE TABLE public.audit_items (
        id BIGSERIAL PRIMARY KEY,
        title VARCHAR NOT NULL
      )
      """)

      Hydronite.Migrations.create_trigger(:audit_items)
      :ok
    end

    @spec down() :: :ok
    def down do
      Hydronite.Migrations.drop_trigger(:audit_items)
      execute("DROP TABLE IF EXISTS public.audit_items")
      Hydronite.Migrations.down()
      :ok
    end
  end

  test "configured :default_prefix applies across migrations, transact, and queries without prefix opts" do
    on_exit(fn ->
      # credo:reason Restores :default_prefix application env after end-to-end custom schema test.
      # credo:disable-for-next-line Bylaw.Credo.Check.Testing.NoGlobalStateInTests
      Application.delete_env(:hydronite, :default_prefix)
      TestRepo.query!("DROP TABLE IF EXISTS public.audit_items")
      TestRepo.query!("DROP SCHEMA IF EXISTS audit_log CASCADE")
      TestRepo.query!("DELETE FROM schema_migrations WHERE version >= 20261129000000")
    end)

    # credo:reason End-to-end check that Application.get_env(:hydronite, :default_prefix) drives every API call.
    # credo:disable-for-next-line Bylaw.Credo.Check.Testing.NoGlobalStateInTests
    Application.put_env(:hydronite, :default_prefix, "audit_log")

    assert Hydronite.default_prefix() == "audit_log"

    Ecto.Migrator.up(TestRepo, 20_261_129_000_030, AuditLogDefaultPrefixMigration, log: false)

    {:ok, :done} =
      Hydronite.transact(
        TestRepo,
        fn ->
          TestRepo.query!("INSERT INTO public.audit_items (title) VALUES ('configured_schema')")
          Hydronite.put_meta(TestRepo, %{custom_schema: true})
          {:ok, :done}
        end,
        meta: %{actor: "admin"}
      )

    [tx] = TestRepo.all(Query.transactions(preload: true), prepare: :unnamed)
    assert tx.meta == %{"actor" => "admin", "custom_schema" => true}
    assert [change] = tx.changes
    assert change.table_name == "audit_items"
    assert change.data["title"] == "configured_schema"

    %{rows: [[schema_row_count]]} = TestRepo.query!("SELECT count(*) FROM audit_log.transactions")
    assert schema_row_count == 1

    Ecto.Migrator.down(TestRepo, 20_261_129_000_030, AuditLogDefaultPrefixMigration, log: false)
  end

  defmodule OutboxMigration do
    use Ecto.Migration

    @spec up() :: :ok
    def up do
      :ok = Hydronite.Migrations.up(prefix: "hydronite_outbox_mig")
      :ok = Hydronite.Migrations.create_outbox(:webhook, prefix: "hydronite_outbox_mig")
      :ok = Hydronite.Migrations.create_outbox("search_index", prefix: "hydronite_outbox_mig")
      :ok = Hydronite.Migrations.create_outbox("a", prefix: "hydronite_outbox_mig")
      :ok
    end

    @spec down() :: :ok
    def down do
      :ok = Hydronite.Migrations.drop_outbox(:webhook, prefix: "hydronite_outbox_mig")
      :ok = Hydronite.Migrations.drop_outbox("search_index", prefix: "hydronite_outbox_mig")
      :ok = Hydronite.Migrations.drop_outbox("a", prefix: "hydronite_outbox_mig")
      :ok = Hydronite.Migrations.down(prefix: "hydronite_outbox_mig")
      :ok
    end
  end

  test "create_outbox/2 and drop_outbox/2 manage outboxes and validate names" do
    on_exit(fn ->
      TestRepo.query!("DROP SCHEMA IF EXISTS hydronite_outbox_mig CASCADE")
      TestRepo.query!("DELETE FROM schema_migrations WHERE version >= 20261129000000")
    end)

    assert_raise ArgumentError, ~r/expected a non-empty outbox name/, fn ->
      Hydronite.Migrations.create_outbox("")
    end

    assert_raise ArgumentError, ~r/expected a non-empty outbox name/, fn ->
      Hydronite.Migrations.create_outbox(nil)
    end

    assert_raise ArgumentError, ~r/expected a non-empty outbox name/, fn ->
      Hydronite.Migrations.create_outbox(true)
    end

    assert_raise ArgumentError, ~r/expected a non-empty outbox name/, fn ->
      Hydronite.Migrations.create_outbox(false)
    end

    assert_raise ArgumentError, ~r/expected a non-empty outbox name/, fn ->
      Hydronite.Migrations.drop_outbox(123)
    end

    Ecto.Migrator.up(TestRepo, 20_261_129_000_040, OutboxMigration, log: false)

    assert %Hydronite.Outbox{name: "webhook", last_xact_id: 0, last_transaction_id: 0, memo: %{}} =
             TestRepo.one!(Query.outbox(:webhook, prefix: "hydronite_outbox_mig"),
               prepare: :unnamed
             )

    assert %Hydronite.Outbox{name: "search_index"} =
             TestRepo.one!(Query.outbox("search_index", prefix: "hydronite_outbox_mig"),
               prepare: :unnamed
             )

    assert %Hydronite.Outbox{name: "a"} =
             TestRepo.one!(Query.outbox("a", prefix: "hydronite_outbox_mig"), prepare: :unnamed)

    Ecto.Migrator.down(TestRepo, 20_261_129_000_040, OutboxMigration, log: false)

    %{rows: [[exists?]]} =
      TestRepo.query!(
        "SELECT EXISTS (SELECT 1 FROM information_schema.schemata WHERE schema_name = 'hydronite_outbox_mig')"
      )

    refute exists?
  end

  defmodule CustomColumnsMigration do
    use Ecto.Migration

    @spec up() :: :ok
    def up do
      Hydronite.Migrations.up(prefix: "hydronite_ext")

      execute("""
      ALTER TABLE "hydronite_ext".transactions
        ADD COLUMN tenant_key VARCHAR NOT NULL DEFAULT NULLIF(current_setting('app.ext_tenant', true), ''),
        ADD COLUMN action TEXT GENERATED ALWAYS AS (meta->>'action') STORED
      """)

      execute("""
      ALTER TABLE "hydronite_ext".changes
        ADD COLUMN tenant_key VARCHAR NOT NULL DEFAULT NULLIF(current_setting('app.ext_tenant', true), ''),
        ADD COLUMN inserted_at TIMESTAMPTZ NOT NULL DEFAULT now(),
        ADD COLUMN item_title TEXT GENERATED ALWAYS AS (data->>'title') STORED
      """)

      execute("""
      CREATE TABLE public.ext_items (
        id BIGSERIAL PRIMARY KEY,
        title VARCHAR NOT NULL
      )
      """)

      Hydronite.Migrations.create_trigger(:ext_items, prefix: "hydronite_ext")
      :ok
    end

    @spec down() :: :ok
    def down do
      Hydronite.Migrations.drop_trigger(:ext_items, prefix: "hydronite_ext")
      execute("DROP TABLE IF EXISTS public.ext_items")
      Hydronite.Migrations.down(prefix: "hydronite_ext")
      :ok
    end
  end

  test "supports host-added DEFAULT and GENERATED ALWAYS STORED columns on transactions and changes" do
    on_exit(fn ->
      TestRepo.query!("DROP TABLE IF EXISTS public.ext_items")
      TestRepo.query!("DROP SCHEMA IF EXISTS hydronite_ext CASCADE")
      TestRepo.query!("DELETE FROM schema_migrations WHERE version >= 20261129000000")
    end)

    Ecto.Migrator.up(TestRepo, 20_261_129_000_050, CustomColumnsMigration, log: false)

    {:ok, :ext_done} =
      TestRepo.transact(fn ->
        TestRepo.query!("SELECT set_config('app.ext_tenant', 'acme', true)")

        Hydronite.transact(
          TestRepo,
          fn ->
            TestRepo.query!("INSERT INTO public.ext_items (title) VALUES ('v1')")
            TestRepo.query!("UPDATE public.ext_items SET title = 'v2'")
            TestRepo.query!("DELETE FROM public.ext_items")
            {:ok, :ext_done}
          end,
          meta: %{action: "ext_write"},
          prefix: "hydronite_ext"
        )
      end)

    %{rows: [[tx_tenant, tx_action]]} =
      TestRepo.query!("SELECT tenant_key, action FROM hydronite_ext.transactions")

    assert tx_tenant == "acme"
    assert tx_action == "ext_write"

    %{rows: change_rows} =
      TestRepo.query!(
        "SELECT op::text, tenant_key, inserted_at IS NOT NULL, item_title FROM hydronite_ext.changes ORDER BY id ASC"
      )

    assert change_rows == [
             ["insert", "acme", true, "v1"],
             ["update", "acme", true, "v2"],
             ["delete", "acme", true, "v2"]
           ]

    [tx] =
      TestRepo.all(Query.transactions(prefix: "hydronite_ext", preload: true), prepare: :unnamed)

    assert Enum.map(tx.changes, & &1.op) == [:insert, :update, :delete]

    Ecto.Migrator.down(TestRepo, 20_261_129_000_050, CustomColumnsMigration, log: false)
  end
end
