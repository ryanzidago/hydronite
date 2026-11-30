defmodule Hydronite.Migrations do
  @moduledoc """
  Installs, removes, and configures Hydronite's PostgreSQL schema, outboxes, and
  triggers in Ecto migrations.

  ## Ownership boundary

  Hydronite owns the `transactions`, `changes`, `triggers`, and `outboxes`
  tables, their indexes, and the row capture trigger functions. Host
  applications own tenant columns, row-level security policies, custom
  indexes, and database role grants on those tables.

  ## Bespoke columns and naming

  `Hydronite.transact/3` takes no bespoke column arguments and `changes` rows are
  written by the PostgreSQL trigger, so host-added columns receive values inside
  PostgreSQL rather than as explicit parameters from Elixir. Because both
  `transactions` and `changes` use explicit column lists on insert, you can
  extend either table with columns that allow `NULL`, declare a `DEFAULT` (such
  as a transaction-local `current_setting(...)` or `now()`), use
  `GENERATED ALWAYS AS (...) STORED` (from `meta` on `transactions` or `data` on
  `changes`), or are set by a host `BEFORE INSERT` trigger. This enables direct
  row-level security on `changes`, PostgreSQL B-tree indexes over extracted
  metadata, and flat columns for analytical sinks such as ClickHouse without
  joining back to `transactions`.

  `Hydronite.Transaction` and `Hydronite.Change` only declare Hydronite's own
  fields, so filter bespoke columns with `Ecto.Query.API.fragment/1` or map them
  with a host-defined Ecto schema using `@schema_prefix`.

  Hydronite reserves unprefixed generic column names for future releases.
  Namespace bespoke columns (for example `app_actor_id`, or a clear domain
  column such as `organisation_id`) so future Hydronite migrations never collide
  with existing columns. If only PostgreSQL indexing is needed without a
  physical column, add an expression index on `meta` or `data` instead.

  ## Adding or changing an audited table

  1. Call `create_trigger/2` in the migration creating the table (or immediately
     after creating it) so writes never bypass capture.
  2. When adding columns containing credentials, tokens, or high-churn blobs,
     update `excluded_columns` or `filtered_columns` via `put_trigger_config/4`.
  3. Call `drop_trigger/2` for every covered table before calling `down/1`.

  ## Known limitation: dropping and recreating schemas on pooled connections

  Recreating a Hydronite schema in the same database process (`down/1` followed
  by `up/1`) assigns new PostgreSQL OIDs to custom enum types such as
  `change_op`. Subsequent queries reusing cached prepared statements on pooled
  connections will raise `ERROR 0A000 (feature_not_supported): cached plan must
  not change result type` unless run with `prepare: :unnamed` or recycled
  connections.
  """

  use Ecto.Migration

  alias Hydronite.Prefix

  @type prefix :: Hydronite.prefix()
  @type table_name :: atom() | String.t()
  @type outbox_name :: atom() | String.t()

  @type up_option :: {:prefix, prefix()}
  @type down_option :: {:prefix, prefix()} | {:drop_schema, boolean()}

  @type trigger_config_key ::
          :primary_key_columns
          | :excluded_columns
          | :filtered_columns
          | :store_changed_from
          | :mode

  @type trigger_option ::
          {:prefix, prefix()}
          | {:table_prefix, String.t()}
          | {:primary_key_columns, list(String.t())}
          | {:excluded_columns, list(String.t())}
          | {:filtered_columns, list(String.t())}
          | {:store_changed_from, boolean()}
          | {:mode, :capture | :ignore}

  @type trigger_target_option :: {:prefix, prefix()} | {:table_prefix, String.t()}

  @doc """
  Creates Hydronite's schema, tables, indexes (including foreign-key indexes), and
  trigger functions. Uses `timestamptz` for timestamps.
  """
  @spec up(opts :: list(up_option())) :: :ok
  def up(opts \\ []) do
    prefix = Prefix.require_valid(Keyword.get(opts, :prefix, Prefix.default_prefix()))

    execute("CREATE SCHEMA IF NOT EXISTS \"#{prefix}\"")
    execute("CREATE TYPE \"#{prefix}\".change_op AS ENUM('insert', 'update', 'delete')")
    execute("CREATE TYPE \"#{prefix}\".trigger_mode AS ENUM('capture', 'ignore')")

    create_transactions_table(prefix)
    create_changes_table(prefix)
    create_triggers_table(prefix)
    create_outboxes_table(prefix)
    create_helper_functions(prefix)
    create_set_transaction_defaults_trigger(prefix)
    create_transaction_helpers(prefix)
    create_capture_changes_procedure(prefix)
    create_prevent_truncate_procedure(prefix)

    :ok
  end

  @doc """
  Drops Hydronite's tables, functions, and (unless `drop_schema: false`) schema.
  Call after dropping all table triggers.
  """
  @spec down(opts :: list(down_option())) :: :ok
  def down(opts \\ []) do
    prefix = Prefix.require_valid(Keyword.get(opts, :prefix, Prefix.default_prefix()))
    drop_schema = Keyword.get(opts, :drop_schema, true)

    execute("DROP FUNCTION IF EXISTS \"#{prefix}\".end_transaction(BIGINT, BIGINT, BOOLEAN)")
    execute("DROP FUNCTION IF EXISTS \"#{prefix}\".begin_transaction(JSONB)")
    execute("DROP FUNCTION IF EXISTS \"#{prefix}\".prevent_truncate()")
    execute("DROP FUNCTION IF EXISTS \"#{prefix}\".capture_changes()")
    execute("DROP TABLE IF EXISTS \"#{prefix}\".outboxes")
    execute("DROP TABLE IF EXISTS \"#{prefix}\".triggers")
    execute("DROP TYPE IF EXISTS \"#{prefix}\".trigger_mode")
    execute("DROP TABLE IF EXISTS \"#{prefix}\".changes")
    execute("DROP TYPE IF EXISTS \"#{prefix}\".change_op")
    execute("DROP TABLE IF EXISTS \"#{prefix}\".transactions")
    execute("DROP FUNCTION IF EXISTS \"#{prefix}\".set_transaction_defaults()")
    execute("DROP FUNCTION IF EXISTS \"#{prefix}\".jsonb_redact_keys(JSONB, VARCHAR[])")

    if drop_schema do
      execute("DROP SCHEMA IF EXISTS \"#{prefix}\"")
    end

    :ok
  end

  @doc """
  Installs an immediate `AFTER INSERT OR UPDATE OR DELETE` capture trigger and
  a `BEFORE TRUNCATE` guard trigger on `table`, and registers its configuration
  (`store_changed_from: true`, `primary_key_columns: ["id"]`, `mode: :capture`
  by default). Blocking `TRUNCATE` while capture is enabled ensures table rows
  cannot be wiped without an audit record; use `Hydronite.without_capture/3` or
  `Hydronite.override_mode/2` when intentional truncation is required.

  ## Options

  - `:prefix` — PostgreSQL schema where Hydronite lives (defaults to `"hydronite"`).
  - `:table_prefix` — PostgreSQL schema containing `table` (defaults to `"public"`).
  - `:primary_key_columns` — list of primary key column names as strings
    (defaults to `["id"]`; pass `[]` for keyless tables or multiple column
    names for composite keys).
  - `:excluded_columns` — columns omitted from `data`, `changed`, and
    `changed_from` (defaults to `[]`).
  - `:filtered_columns` — columns stored as `"[FILTERED]"` in `data` and
    `changed_from` (defaults to `[]`).
  - `:store_changed_from` — `true` (default) to record prior values on `UPDATE`,
    or `false` to leave `changed_from` as `NULL`.
  - `:mode` — `:capture` (default) or `:ignore`.

  ## Examples

  ```elixir
  Hydronite.Migrations.create_trigger(:users,
    filtered_columns: ["password_hash", "totp_secret"],
    excluded_columns: ["updated_at"]
  )

  Hydronite.Migrations.create_trigger(:order_items,
    table_prefix: "billing",
    primary_key_columns: ["order_id", "line_no"],
    store_changed_from: false
  )
  ```
  """
  @spec create_trigger(table :: table_name(), opts :: list(trigger_option())) :: :ok
  def create_trigger(table, opts \\ []) do
    prefix = Prefix.require_valid(Keyword.get(opts, :prefix, Prefix.default_prefix()))
    table_prefix = Prefix.require_valid_ident(Keyword.get(opts, :table_prefix, "public"))
    table_name = Prefix.require_valid_ident(table)
    pk_cols = require_string_list(Keyword.get(opts, :primary_key_columns, ["id"]))
    excluded_cols = require_string_list(Keyword.get(opts, :excluded_columns, []))
    filtered_cols = require_string_list(Keyword.get(opts, :filtered_columns, []))
    store_changed_from = require_boolean(Keyword.get(opts, :store_changed_from, true))
    mode = require_trigger_mode(Keyword.get(opts, :mode, :capture))

    run_migration_query(
      """
      INSERT INTO "#{prefix}".triggers (
        table_prefix,
        table_name,
        primary_key_columns,
        excluded_columns,
        filtered_columns,
        store_changed_from,
        mode
      )
      VALUES ($1, $2, $3, $4, $5, $6, $7::"#{prefix}".trigger_mode)
      """,
      [
        table_prefix,
        table_name,
        pk_cols,
        excluded_cols,
        filtered_cols,
        store_changed_from,
        mode
      ]
    )

    execute("""
    CREATE TRIGGER "#{prefix}_capture_trigger"
    AFTER INSERT OR UPDATE OR DELETE
    ON "#{table_prefix}"."#{table_name}"
    FOR EACH ROW
    EXECUTE FUNCTION "#{prefix}".capture_changes()
    """)

    execute("""
    CREATE TRIGGER "#{prefix}_prevent_truncate_trigger"
    BEFORE TRUNCATE
    ON "#{table_prefix}"."#{table_name}"
    FOR EACH STATEMENT
    EXECUTE FUNCTION "#{prefix}".prevent_truncate()
    """)

    :ok
  end

  @doc "Removes the capture and truncate guard triggers and configuration row for `table`."
  @spec drop_trigger(table :: table_name(), opts :: list(trigger_target_option())) :: :ok
  def drop_trigger(table, opts \\ []) do
    prefix = Prefix.require_valid(Keyword.get(opts, :prefix, Prefix.default_prefix()))
    table_prefix = Prefix.require_valid_ident(Keyword.get(opts, :table_prefix, "public"))
    table_name = Prefix.require_valid_ident(table)

    execute(
      ~s|DROP TRIGGER IF EXISTS "#{prefix}_prevent_truncate_trigger" ON "#{table_prefix}"."#{table_name}"|
    )

    execute(
      ~s|DROP TRIGGER IF EXISTS "#{prefix}_capture_trigger" ON "#{table_prefix}"."#{table_name}"|
    )

    run_migration_query(
      "DELETE FROM \"#{prefix}\".triggers WHERE table_prefix = $1 AND table_name = $2",
      [table_prefix, table_name]
    )

    :ok
  end

  @doc """
  Updates one configuration field for an existing table trigger.

  Accepts `:prefix` and `:table_prefix` in `opts`.

  ## Example

  ```elixir
  Hydronite.Migrations.put_trigger_config(
    :users,
    :filtered_columns,
    ["password_hash", "totp_secret", "recovery_codes"]
  )

  Hydronite.Migrations.put_trigger_config(:events, :store_changed_from, false)
  ```
  """
  @spec put_trigger_config(
          table :: table_name(),
          key :: trigger_config_key(),
          value :: term(),
          opts :: list(trigger_target_option())
        ) :: :ok
  def put_trigger_config(table, key, value, opts \\ []) do
    prefix = Prefix.require_valid(Keyword.get(opts, :prefix, Prefix.default_prefix()))
    table_prefix = Prefix.require_valid_ident(Keyword.get(opts, :table_prefix, "public"))
    table_name = Prefix.require_valid_ident(table)
    config = encode_trigger_config(prefix, key, value)

    execute(fn ->
      sql = """
      UPDATE "#{prefix}".triggers
      SET #{config.column} = $1#{config.cast}, updated_at = now()
      WHERE table_prefix = $2 AND table_name = $3
      """

      case repo().query(sql, [config.value, table_prefix, table_name]) do
        {:ok, %{num_rows: 1}} ->
          nil

        {:ok, %{num_rows: 0}} ->
          raise_argument_error(
            "no trigger record for #{table_prefix}.#{table_name} in #{prefix}.triggers"
          )

        {:error, error} ->
          raise_migration_error(error)
      end
    end)

    :ok
  end

  @doc """
  Creates a named outbox cursor row starting at `(0, 0)`.

  ## Example

  ```elixir
  Hydronite.Migrations.create_outbox(:webhooks)
  ```
  """
  @spec create_outbox(name :: outbox_name(), opts :: list(up_option())) :: :ok
  def create_outbox(name, opts \\ []) do
    prefix = Prefix.require_valid(Keyword.get(opts, :prefix, Prefix.default_prefix()))
    outbox_name = require_outbox_name(name)

    run_migration_query(
      "INSERT INTO \"#{prefix}\".outboxes (name) VALUES ($1)",
      [outbox_name]
    )

    :ok
  end

  @doc "Deletes a named outbox cursor row."
  @spec drop_outbox(name :: outbox_name(), opts :: list(up_option())) :: :ok
  def drop_outbox(name, opts \\ []) do
    prefix = Prefix.require_valid(Keyword.get(opts, :prefix, Prefix.default_prefix()))
    outbox_name = require_outbox_name(name)

    run_migration_query(
      "DELETE FROM \"#{prefix}\".outboxes WHERE name = $1",
      [outbox_name]
    )

    :ok
  end

  defp run_migration_query(sql, params) do
    execute(fn ->
      case repo().query(sql, params) do
        {:ok, _result} -> nil
        {:error, error} -> raise_migration_error(error)
      end
    end)
  end

  defp create_transactions_table(prefix) do
    execute("""
    CREATE TABLE "#{prefix}".transactions (
      id BIGSERIAL PRIMARY KEY,
      parent_id BIGINT NULL REFERENCES "#{prefix}".transactions(id) ON DELETE CASCADE,
      root_id BIGINT NOT NULL REFERENCES "#{prefix}".transactions(id) ON DELETE CASCADE,
      depth INTEGER NOT NULL DEFAULT 0,
      xact_id xid8 NOT NULL DEFAULT pg_current_xact_id(),
      meta JSONB NOT NULL DEFAULT '{}'::jsonb,
      inserted_at TIMESTAMPTZ NOT NULL DEFAULT now(),
      CONSTRAINT transactions_tree_consistency CHECK (
        (parent_id IS NULL AND depth = 0 AND root_id = id) OR
        (parent_id IS NOT NULL AND depth > 0 AND root_id <> id)
      )
    )
    """)

    execute("CREATE INDEX transactions_parent_id_index ON \"#{prefix}\".transactions (parent_id)")

    execute(
      "CREATE INDEX transactions_root_id_id_index ON \"#{prefix}\".transactions (root_id, id)"
    )

    execute(
      "CREATE INDEX transactions_inserted_at_index ON \"#{prefix}\".transactions (inserted_at)"
    )

    execute("""
    CREATE INDEX transactions_outbox_roots_index
    ON "#{prefix}".transactions (xact_id, id)
    WHERE parent_id IS NULL
    """)
  end

  defp create_changes_table(prefix) do
    execute("""
    CREATE TABLE "#{prefix}".changes (
      id BIGSERIAL PRIMARY KEY,
      transaction_id BIGINT NOT NULL REFERENCES "#{prefix}".transactions(id) ON DELETE CASCADE,
      xact_id xid8 NOT NULL,
      op "#{prefix}".change_op NOT NULL,
      table_prefix VARCHAR NOT NULL,
      table_name VARCHAR NOT NULL,
      table_pk VARCHAR[] NULL,
      data JSONB NOT NULL,
      changed VARCHAR[] NOT NULL DEFAULT '{}',
      changed_from JSONB NULL
    )
    """)

    execute("CREATE INDEX changes_transaction_id_index ON \"#{prefix}\".changes (transaction_id)")

    execute(
      "CREATE INDEX changes_table_record_index ON \"#{prefix}\".changes (table_prefix, table_name, table_pk)"
    )
  end

  defp create_triggers_table(prefix) do
    execute("""
    CREATE TABLE "#{prefix}".triggers (
      id BIGSERIAL PRIMARY KEY,
      table_prefix VARCHAR NOT NULL,
      table_name VARCHAR NOT NULL,
      primary_key_columns VARCHAR[] NOT NULL DEFAULT ARRAY['id']::varchar[],
      excluded_columns VARCHAR[] NOT NULL DEFAULT '{}'::varchar[],
      filtered_columns VARCHAR[] NOT NULL DEFAULT '{}'::varchar[],
      store_changed_from BOOLEAN NOT NULL DEFAULT TRUE,
      mode "#{prefix}".trigger_mode NOT NULL DEFAULT 'capture',
      inserted_at TIMESTAMPTZ NOT NULL DEFAULT now(),
      updated_at TIMESTAMPTZ NOT NULL DEFAULT now()
    )
    """)

    execute("""
    CREATE UNIQUE INDEX triggers_table_index
    ON "#{prefix}".triggers (table_prefix, table_name)
    INCLUDE (primary_key_columns, excluded_columns, filtered_columns, store_changed_from, mode)
    """)
  end

  defp create_outboxes_table(prefix) do
    execute("""
    CREATE TABLE "#{prefix}".outboxes (
      name VARCHAR PRIMARY KEY,
      last_xact_id xid8 NOT NULL DEFAULT '0'::xid8,
      last_transaction_id BIGINT NOT NULL DEFAULT 0,
      memo JSONB NOT NULL DEFAULT '{}'::jsonb,
      inserted_at TIMESTAMPTZ NOT NULL DEFAULT now(),
      updated_at TIMESTAMPTZ NOT NULL DEFAULT now()
    )
    """)
  end

  defp create_helper_functions(prefix) do
    execute("""
    CREATE OR REPLACE FUNCTION "#{prefix}".jsonb_redact_keys(source JSONB, keys VARCHAR[])
    RETURNS JSONB AS
    $body$
    DECLARE
      col_name VARCHAR;
      result JSONB := source;
    BEGIN
      FOREACH col_name IN ARRAY keys LOOP
        IF result ? col_name THEN
          result := jsonb_set(result, ARRAY[col_name], to_jsonb('[FILTERED]'::text));
        END IF;
      END LOOP;

      RETURN result;
    END;
    $body$
    LANGUAGE plpgsql IMMUTABLE;
    """)
  end

  defp create_set_transaction_defaults_trigger(prefix) do
    execute("""
    CREATE OR REPLACE FUNCTION "#{prefix}".set_transaction_defaults() RETURNS TRIGGER AS
    $body$
    DECLARE
      parent_row RECORD;
    BEGIN
      NEW.id := COALESCE(NEW.id, nextval('"#{prefix}".transactions_id_seq'));
      NEW.xact_id := COALESCE(NEW.xact_id, pg_current_xact_id());

      IF NEW.parent_id IS NULL THEN
        NEW.root_id := NEW.id;
        NEW.depth := 0;
      ELSE
        SELECT root_id, depth
        INTO parent_row
        FROM "#{prefix}".transactions
        WHERE id = NEW.parent_id;

        IF NOT FOUND THEN
          RAISE '(hydronite) parent transaction % does not exist in #{prefix}.transactions',
            NEW.parent_id USING ERRCODE = 'foreign_key_violation';
        END IF;

        NEW.root_id := parent_row.root_id;
        NEW.depth := parent_row.depth + 1;
      END IF;

      RETURN NEW;
    END;
    $body$
    LANGUAGE plpgsql;
    """)

    execute("""
    CREATE TRIGGER set_transaction_defaults_trigger
    BEFORE INSERT
    ON "#{prefix}".transactions
    FOR EACH ROW
    EXECUTE FUNCTION "#{prefix}".set_transaction_defaults()
    """)
  end

  defp create_transaction_helpers(prefix) do
    execute("""
    CREATE OR REPLACE FUNCTION "#{prefix}".begin_transaction(
      tx_meta JSONB DEFAULT '{}'::jsonb
    ) RETURNS TABLE(tx_id BIGINT, previous_id BIGINT) AS
    $body$
    DECLARE
      prev_text TEXT;
      prev_id BIGINT := NULL;
      new_id BIGINT;
    BEGIN
      prev_text := NULLIF(current_setting('#{prefix}.transaction_id', TRUE), '');

      IF prev_text IS NOT NULL THEN
        IF prev_text !~ '^[0-9]+$' THEN
          RETURN QUERY SELECT NULL::BIGINT, NULL::BIGINT;
          RETURN;
        END IF;

        prev_id := prev_text::BIGINT;

        IF NOT EXISTS (
          SELECT 1
          FROM "#{prefix}".transactions
          WHERE id = prev_id AND xact_id = pg_current_xact_id()
        ) THEN
          RETURN QUERY SELECT NULL::BIGINT, NULL::BIGINT;
          RETURN;
        END IF;
      END IF;

      INSERT INTO "#{prefix}".transactions (parent_id, meta)
      VALUES (prev_id, COALESCE(tx_meta, '{}'::jsonb))
      RETURNING id INTO new_id;

      PERFORM set_config('#{prefix}.transaction_id', new_id::TEXT, TRUE);

      RETURN QUERY SELECT new_id, prev_id;
    END;
    $body$
    LANGUAGE plpgsql;
    """)

    execute("""
    CREATE OR REPLACE FUNCTION "#{prefix}".end_transaction(
      target_tx_id BIGINT,
      previous_id BIGINT,
      prune BOOLEAN DEFAULT FALSE
    ) RETURNS VOID AS
    $body$
    BEGIN
      IF prune THEN
        DELETE FROM "#{prefix}".transactions
        WHERE id = target_tx_id
          AND NOT EXISTS (SELECT 1 FROM "#{prefix}".changes WHERE transaction_id = target_tx_id)
          AND NOT EXISTS (SELECT 1 FROM "#{prefix}".transactions WHERE parent_id = target_tx_id);
      END IF;

      PERFORM set_config('#{prefix}.transaction_id', COALESCE(previous_id::TEXT, ''), TRUE);
    END;
    $body$
    LANGUAGE plpgsql;
    """)
  end

  defp create_capture_changes_procedure(prefix) do
    execute("""
    CREATE OR REPLACE FUNCTION "#{prefix}".capture_changes() RETURNS TRIGGER AS
    $body$
    DECLARE
      trigger_row RECORD;
      pk_col VARCHAR;
      override_mode TEXT;
      active_tx_text TEXT;
      active_tx_id BIGINT;
      raw_jsonb JSONB;
      old_jsonb JSONB;
      change_table_pk VARCHAR[] := NULL;
      change_data JSONB;
      change_changed VARCHAR[] := '{}';
      change_changed_from JSONB := NULL;
    BEGIN
      override_mode := NULLIF(current_setting('#{prefix}.override_mode', TRUE), '');

      SELECT
        primary_key_columns,
        excluded_columns,
        filtered_columns,
        CASE
          WHEN override_mode = 'override' AND mode = 'ignore' THEN 'capture'
          WHEN override_mode = 'override' AND mode = 'capture' THEN 'ignore'
          ELSE COALESCE(override_mode, mode::text)
        END AS mode,
        store_changed_from
      INTO trigger_row
      FROM "#{prefix}".triggers
      WHERE table_prefix = TG_TABLE_SCHEMA AND table_name = TG_TABLE_NAME;

      IF trigger_row IS NULL THEN
        RAISE '(hydronite) % on table %.% has no trigger record in #{prefix}.triggers',
          TG_OP, TG_TABLE_SCHEMA, TG_TABLE_NAME USING ERRCODE = 'no_data_found';
      END IF;

      IF trigger_row.mode = 'ignore' THEN
        RETURN NULL;
      END IF;

      active_tx_text := NULLIF(current_setting('#{prefix}.transaction_id', TRUE), '');

      IF active_tx_text IS NULL THEN
        RAISE '(hydronite) % on table %.% without active transaction in #{prefix}.transactions',
          TG_OP, TG_TABLE_SCHEMA, TG_TABLE_NAME USING ERRCODE = 'foreign_key_violation';
      END IF;

      IF active_tx_text !~ '^[0-9]+$' THEN
        RAISE '(hydronite) % on table %.% with invalid active transaction % in #{prefix}.transactions',
          TG_OP, TG_TABLE_SCHEMA, TG_TABLE_NAME, active_tx_text
          USING ERRCODE = 'foreign_key_violation';
      END IF;

      active_tx_id := active_tx_text::BIGINT;

      IF NOT EXISTS (
        SELECT 1
        FROM "#{prefix}".transactions
        WHERE id = active_tx_id AND xact_id = pg_current_xact_id()
      ) THEN
        RAISE '(hydronite) % on table %.% with invalid or stale transaction % in #{prefix}.transactions',
          TG_OP, TG_TABLE_SCHEMA, TG_TABLE_NAME, active_tx_id
          USING ERRCODE = 'foreign_key_violation';
      END IF;

      IF TG_OP IN ('INSERT', 'UPDATE') THEN
        raw_jsonb := to_jsonb(NEW.*);
      ELSE
        raw_jsonb := to_jsonb(OLD.*);
      END IF;

      IF trigger_row.primary_key_columns != '{}' THEN
        change_table_pk := '{}';
        FOREACH pk_col IN ARRAY trigger_row.primary_key_columns LOOP
          IF NOT (raw_jsonb ? pk_col) THEN
            RAISE '(hydronite) primary key column % does not exist on table %.%',
              pk_col, TG_TABLE_SCHEMA, TG_TABLE_NAME USING ERRCODE = 'undefined_column';
          END IF;
          change_table_pk := change_table_pk || (raw_jsonb ->> pk_col)::VARCHAR;
        END LOOP;
      END IF;

      IF trigger_row.excluded_columns != '{}' THEN
        change_data := raw_jsonb - trigger_row.excluded_columns;
      ELSE
        change_data := raw_jsonb;
      END IF;

      IF TG_OP = 'UPDATE' THEN
        old_jsonb := to_jsonb(OLD.*);

        IF trigger_row.excluded_columns != '{}' THEN
          old_jsonb := old_jsonb - trigger_row.excluded_columns;
        END IF;

        IF change_data = old_jsonb THEN
          RETURN NULL;
        END IF;

        IF trigger_row.store_changed_from THEN
          SELECT
            array_agg(before.key ORDER BY before.key),
            jsonb_object_agg(before.key, before.value)
          FROM jsonb_each(old_jsonb) AS before
          WHERE (change_data -> before.key) IS DISTINCT FROM before.value
          INTO change_changed, change_changed_from;
        ELSE
          SELECT array_agg(before.key ORDER BY before.key)
          FROM jsonb_each(old_jsonb) AS before
          WHERE (change_data -> before.key) IS DISTINCT FROM before.value
          INTO change_changed;
        END IF;

        IF change_changed IS NULL THEN
          RETURN NULL;
        END IF;
      END IF;

      IF trigger_row.filtered_columns != '{}' THEN
        change_data := "#{prefix}".jsonb_redact_keys(change_data, trigger_row.filtered_columns);

        IF change_changed_from IS NOT NULL THEN
          change_changed_from :=
            "#{prefix}".jsonb_redact_keys(change_changed_from, trigger_row.filtered_columns);
        END IF;
      END IF;

      INSERT INTO "#{prefix}".changes (
        transaction_id,
        xact_id,
        op,
        table_prefix,
        table_name,
        table_pk,
        data,
        changed,
        changed_from
      ) VALUES (
        active_tx_id,
        pg_current_xact_id(),
        LOWER(TG_OP::TEXT)::"#{prefix}".change_op,
        TG_TABLE_SCHEMA::TEXT,
        TG_TABLE_NAME::TEXT,
        change_table_pk,
        change_data,
        change_changed,
        change_changed_from
      );

      RETURN NULL;
    END;
    $body$
    LANGUAGE plpgsql;
    """)
  end

  defp create_prevent_truncate_procedure(prefix) do
    execute("""
    CREATE OR REPLACE FUNCTION "#{prefix}".prevent_truncate() RETURNS TRIGGER AS
    $body$
    DECLARE
      override_mode TEXT;
      trigger_mode_val TEXT;
    BEGIN
      override_mode := NULLIF(current_setting('#{prefix}.override_mode', TRUE), '');

      SELECT
        CASE
          WHEN override_mode = 'override' AND mode = 'ignore' THEN 'capture'
          WHEN override_mode = 'override' AND mode = 'capture' THEN 'ignore'
          ELSE COALESCE(override_mode, mode::text)
        END
      INTO trigger_mode_val
      FROM "#{prefix}".triggers
      WHERE table_prefix = TG_TABLE_SCHEMA AND table_name = TG_TABLE_NAME;

      IF trigger_mode_val IS NULL THEN
        RAISE '(hydronite) TRUNCATE on table %.% has no trigger record in #{prefix}.triggers',
          TG_TABLE_SCHEMA, TG_TABLE_NAME USING ERRCODE = 'no_data_found';
      END IF;

      IF trigger_mode_val = 'ignore' THEN
        RETURN NULL;
      END IF;

      RAISE '(hydronite) TRUNCATE on table %.% is not allowed while capture is enabled; use DELETE inside an audited transaction or without_capture/3',
        TG_TABLE_SCHEMA, TG_TABLE_NAME USING ERRCODE = 'restrict_violation';
    END;
    $body$
    LANGUAGE plpgsql;
    """)
  end

  defp encode_trigger_config(_prefix, key, value)
       when key in [:primary_key_columns, :excluded_columns, :filtered_columns] do
    %{column: Atom.to_string(key), cast: "::varchar[]", value: require_string_list(value)}
  end

  defp encode_trigger_config(_prefix, :store_changed_from, value) do
    %{column: "store_changed_from", cast: "::boolean", value: require_boolean(value)}
  end

  defp encode_trigger_config(prefix, :mode, value) do
    %{
      column: "mode",
      cast: "::\"#{prefix}\".trigger_mode",
      value: require_trigger_mode(value)
    }
  end

  defp encode_trigger_config(_prefix, key, _value) do
    raise_argument_error("unknown trigger config key: #{inspect(key)}")
  end

  defp require_string_list(list) when is_list(list) do
    if Enum.all?(list, &is_binary/1) do
      list
    else
      raise_argument_error("expected a list of strings, got: #{inspect(list)}")
    end
  end

  defp require_string_list(other) do
    raise_argument_error("expected a list of strings, got: #{inspect(other)}")
  end

  defp require_boolean(value) when is_boolean(value), do: value

  defp require_boolean(other) do
    raise_argument_error("expected a boolean, got: #{inspect(other)}")
  end

  defp require_trigger_mode(:capture), do: "capture"
  defp require_trigger_mode(:ignore), do: "ignore"

  defp require_trigger_mode(other) do
    raise_argument_error("expected :capture or :ignore, got: #{inspect(other)}")
  end

  defp require_outbox_name(name) when is_atom(name) do
    if name in [nil, true, false] do
      raise_argument_error("expected a non-empty outbox name, got: #{inspect(name)}")
    else
      Atom.to_string(name)
    end
  end

  defp require_outbox_name(name) when is_binary(name) do
    if byte_size(name) > 0 do
      name
    else
      raise_argument_error("expected a non-empty outbox name, got: #{inspect(name)}")
    end
  end

  defp require_outbox_name(other) do
    raise_argument_error("expected a non-empty outbox name, got: #{inspect(other)}")
  end

  @spec raise_argument_error(message :: String.t()) :: no_return()
  defp raise_argument_error(message) do
    # credo:reason Invalid migration trigger options are developer configuration mistakes.
    # credo:disable-for-next-line Bylaw.Credo.Check.Elixir.NoRaise
    raise ArgumentError, message
  end

  @spec raise_migration_error(error :: Exception.t()) :: no_return()
  defp raise_migration_error(error) do
    # credo:reason Database migration errors must abort the running migration.
    # credo:disable-for-next-line Bylaw.Credo.Check.Elixir.NoRaise
    raise error
  end
end
