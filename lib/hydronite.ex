defmodule Hydronite do
  @moduledoc """
  Runs database work inside nested audited transactions, manages capture mode,
  and drives outbox consumers.

  ## Explicit audited transactions

  PostgreSQL triggers on covered tables reject every `INSERT`, `UPDATE`, and
  `DELETE` executed without an active audited transaction (`transact/3`). Failing
  closed guarantees every recorded mutation explains who acted and why instead
  of silently writing unattributed rows. Use `without_capture/3` or
  `override_mode/2` for test factories and maintenance writes that intentionally
  bypass auditing.

  ## Auditing events without row changes

  `transact/3` defaults to `empty: :keep`, so compliance-relevant events that
  make no database writes—such as opening a customer's billing page, revealing a
  phone number or bank detail, exporting a VAT report, or signing in—are
  recorded through `transact/3` just like mutations. Wrap the real read or
  export check inside `transact/3`: if authorisation fails or raises, the
  transaction rolls back so no false access record is left behind; when it
  commits, the transaction row appears in `Hydronite.Query.roots/1` and
  `process/4` with an empty `changes` list. Pass `empty: :prune` when
  change-free scopes should be deleted on exit.

  ## Nesting and savepoints

  Calls to `transact/3` nest arbitrarily: each nested call records its own
  metadata, links to `parent_id` and `root_id`, and owns only the row changes
  written while it is active. By default (`savepoint: false`), nested calls
  reuse the enclosing transaction through `c:Ecto.Repo.transact/2`, allocating
  zero PostgreSQL subtransaction IDs so deep call stacks and batch loops never
  hit PostgreSQL's 64-slot `PGPROC_MAX_CACHED_SUBXIDS` overflow threshold. On
  `{:error, reason}`, the shared transaction enters rollback-only state so
  partial writes cannot commit.

  Pass `savepoint: true` with a 0-arity function only when an inner failure must
  roll back its own changes without aborting the outer transaction.

  ## Known limitation: savepoint: true with Ecto.Multi

  `Ecto.Multi` calls the repository adapter's `rollback/2` on step failure,
  which marks `DBConnection` failed regardless of any PostgreSQL `SAVEPOINT`.
  Calling `transact/3` with an `%Ecto.Multi{}` and `savepoint: true` therefore
  raises `ArgumentError` immediately instead of misleading callers:

      iex> Hydronite.transact(MyApp.Repo, Ecto.Multi.new(), savepoint: true)
      ** (ArgumentError) savepoint: true is not supported with Ecto.Multi; pass a 0-arity function instead

  ## Outbox delivery and snapshot visibility

  `process/4` polls top-level (`parent_id IS NULL`) roots ordered by
  `(xact_id, id)` and defaults to `committed_only: true`, filtering
  `xact_id < pg_snapshot_xmin(pg_current_snapshot())`. Filtering by
  `pg_snapshot_xmin` ensures the outbox never skips an in-flight lower-ID
  transaction without requiring a fixed 5-minute `min_age` delay. Because
  `pg_snapshot_xmin` is cluster-wide in PostgreSQL, a long-running write
  transaction in another database on the same server holds `xmin` back until it
  commits.

  ## Known limitation: transaction-local setting trust boundary

  Hydronite rejects writes and nested calls whenever `<prefix>.transaction_id` is
  missing, non-numeric, or belongs to another PostgreSQL transaction. Within
  the same database transaction, however, all sibling scopes share the same
  `pg_current_xact_id()`, so code executing raw `set_config('hydronite.*', ...)`
  can still point `hydronite.transaction_id` at a sibling scope or set
  `hydronite.override_mode` to `'ignore'`. Hydronite prevents accidental
  unattributed writes and cross-transaction spoofing, not deliberate session GUC
  tampering by trusted application SQL.
  """

  import Ecto.Query

  alias Hydronite.Change
  alias Hydronite.Outbox
  alias Hydronite.Prefix
  alias Hydronite.Query
  alias Hydronite.Transaction

  @typedoc "PostgreSQL schema where Hydronite's tables live."
  @type prefix :: String.t()

  @typedoc "Ecto repository module backed by PostgreSQL 13 or later."
  @type repo :: Ecto.Repo.t()

  @typedoc """
  Arbitrary JSON-serialisable metadata stored on an audited transaction (for
  example actor, action name, or reason). Keys are returned as strings when
  read back.
  """
  @type meta :: %{optional(atom() | String.t()) => term()}

  @typedoc """
  What to do when an audited transaction finishes with no direct row changes and
  no surviving child transactions. `:keep` retains the transaction row;
  `:prune` deletes it before exit.
  """
  @type empty_policy :: :keep | :prune

  @typedoc "Capture mode for a table or transaction-local override."
  @type mode :: :capture | :ignore | :override

  @type prefix_option :: {:prefix, prefix()}

  @type transact_option ::
          prefix_option()
          | {:meta, meta()}
          | {:empty, empty_policy()}
          | {:savepoint, boolean()}
          | {:timeout, timeout()}

  @type without_capture_option :: prefix_option() | {:savepoint, boolean()}

  @type override_option :: prefix_option() | {:to, mode()}

  @type process_option ::
          Query.outbox_queue_option()
          | {:chunk, pos_integer()}
          | {:tree, boolean()}
          | {:filter, (Ecto.Query.t() -> Ecto.Query.t()) | nil}

  @type process_result_option :: {:memo, Outbox.memo()} | {:last_transaction, Transaction.t()}

  @type process_return :: :cont | :halt | {:cont | :halt, list(process_result_option())}

  @type process_fun :: (list(Transaction.t()), Outbox.memo() -> process_return())

  @doc """
  Returns the default PostgreSQL schema prefix (`"hydronite"`, or
  `Application.get_env(:hydronite, :default_prefix)`).

      iex> Hydronite.default_prefix()
      "hydronite"
  """
  @spec default_prefix() :: prefix()
  def default_prefix, do: Prefix.default_prefix()

  @doc """
  Runs `fun_or_multi` inside an audited transaction on `repo`.

  Matches `c:Ecto.Repo.transact/2`: pass either a 0-arity function returning
  `{:ok, result}` or `{:error, reason}`, or an `%Ecto.Multi{}` struct. When
  called inside an existing audited or plain Ecto transaction, nested calls
  reuse the outer transaction by default (`savepoint: false`, allocating zero
  PostgreSQL subtransaction IDs) and restore the previous transaction on exit.
  Pass `savepoint: true` with a 0-arity function when partial rollback of the
  nested call is needed.

  ## Options

  - `:meta` — JSON-serialisable map of metadata attached to this transaction
    (defaults to `%{}`).
  - `:empty` — `:keep` (default) or `:prune` to delete the audit row when no
    changes or surviving child transactions occurred inside it.
  - `:savepoint` — `false` (default) or `true` to wrap a nested 0-arity
    function in a PostgreSQL savepoint. Not supported with `%Ecto.Multi{}`.
  - `:prefix` — PostgreSQL schema where Hydronite lives (defaults to `"hydronite"`).
  - `:timeout` — passed to `repo.transact/2` for outermost transactions.

  ## Examples

  Nested partial rollback with `savepoint: true`:

  ```elixir
  Hydronite.transact(
    MyApp.Repo,
    fn ->
      {:ok, order} = MyApp.Repo.insert(Order.changeset(attrs))

      promo =
        case Hydronite.transact(
               MyApp.Repo,
               fn -> MyApp.PromoCode.redeem(order, promo_code) end,
               savepoint: true,
               meta: %{action: "redeem_promo", code: promo_code}
             ) do
          {:ok, redemption} -> {:applied, redemption}
          {:error, reason} -> {:skipped, reason}
        end

      {:ok, %{order: order, promo: promo}}
    end,
    meta: %{actor_id: actor.id, action: "place_order"}
  )
  ```

  Running an `Ecto.Multi` pipeline:

  ```elixir
  multi =
    Ecto.Multi.new()
    |> Ecto.Multi.insert(:order, Order.changeset(attrs))
    |> Hydronite.Multi.transact(:restock, fn repo, %{order: order} ->
      repo.update(Product.reserve(order.product_id, order.quantity))
    end, meta: %{action: "reserve_stock"})

  Hydronite.transact(MyApp.Repo, multi, meta: %{action: "place_order"})
  ```
  """
  @spec transact(
          repo :: repo(),
          fun_or_multi :: (-> {:ok, result} | {:error, reason}) | Ecto.Multi.t(),
          opts :: list(transact_option())
        ) ::
          {:ok, result | %{optional(term()) => term()}}
          | {:error, reason}
          | {:error, Ecto.Multi.name(), term(), %{optional(Ecto.Multi.name()) => term()}}
        when result: term(), reason: term()
  def transact(repo, fun_or_multi, opts \\ [])
      when is_atom(repo) and (is_function(fun_or_multi, 0) or is_struct(fun_or_multi, Ecto.Multi)) and
             is_list(opts) do
    prefix = Prefix.require_valid(Keyword.get(opts, :prefix, default_prefix()))
    meta = require_meta(Keyword.get(opts, :meta, %{}))
    empty_policy = require_empty_policy(Keyword.get(opts, :empty, :keep))
    savepoint = require_boolean(:savepoint, Keyword.get(opts, :savepoint, false))
    transact_opts = Keyword.take(opts, [:timeout])

    execute_transact(repo, fun_or_multi, prefix, empty_policy, meta, savepoint, transact_opts)
  end

  defp execute_transact(
         repo,
         %Ecto.Multi{} = multi,
         prefix,
         empty_policy,
         meta,
         savepoint,
         transact_opts
       ) do
    if savepoint do
      # credo:reason Savepoint partial rollback is incompatible with Ecto.Multi rollback semantics.
      # credo:disable-for-next-line Bylaw.Credo.Check.Elixir.NoRaise
      raise ArgumentError,
            "savepoint: true is not supported with Ecto.Multi; pass a 0-arity function instead"
    end

    case repo.transact(
           fn -> run_multi_in_transaction(repo, prefix, empty_policy, meta, multi) end,
           transact_opts
         ) do
      {:error, {:__hydronite_multi_error__, op, val, changes}} ->
        {:error, op, val, changes}

      other ->
        other
    end
  end

  defp execute_transact(repo, fun, prefix, empty_policy, meta, true, transact_opts) do
    if repo.in_transaction?() do
      run_in_savepoint(repo, prefix, empty_policy, meta, fun)
    else
      repo.transact(
        fn -> run_in_transaction(repo, prefix, empty_policy, meta, fun) end,
        transact_opts
      )
    end
  end

  defp execute_transact(repo, fun, prefix, empty_policy, meta, false, transact_opts) do
    repo.transact(
      fn -> run_in_transaction(repo, prefix, empty_policy, meta, fun) end,
      transact_opts
    )
  end

  @doc """
  Shallow-merges `meta` into the currently active innermost audited transaction.

  Use this when outcome metadata (such as counts or derived identifiers) is only
  known after part of the transaction has run. Returns
  `{:error, :no_active_transaction}` when called outside any `transact/3`.

  ## Example

  ```elixir
  Hydronite.transact(
    MyApp.Repo,
    fn ->
      with {:ok, order} <- MyApp.Repo.insert(Order.changeset(attrs)),
           {:ok, charge_id} <- MyApp.Payments.charge(order),
           {:ok, _tx} <- Hydronite.put_meta(MyApp.Repo, %{charge_id: charge_id}) do
        {:ok, order}
      end
    end,
    meta: %{action: "checkout"}
  )
  ```
  """
  @spec put_meta(repo :: repo(), meta :: meta(), opts :: list(prefix_option())) ::
          {:ok, Transaction.t()} | {:error, :no_active_transaction}
  def put_meta(repo, meta, opts \\ [])
      when is_atom(repo) and is_map(meta) and is_list(opts) do
    prefix = Prefix.require_valid(Keyword.get(opts, :prefix, default_prefix()))

    case current_setting_bigint(repo, "#{prefix}.transaction_id") do
      {:ok, nil} ->
        {:error, :no_active_transaction}

      {:ok, active_id} ->
        apply_meta_update(repo, prefix, active_id, meta)

      {:error, error} ->
        raise_db_error(error)
    end
  end

  @doc """
  Returns the changes captured so far in the currently active audited transaction.

  Returns `{:error, :no_active_transaction}` when called outside any `transact/3`.

  ## Example

  ```elixir
  Hydronite.transact(MyApp.Repo, fn ->
    {:ok, order} = MyApp.Repo.update(Order.mark_refunded(order))
    {:ok, changes} = Hydronite.fetch_changes(MyApp.Repo)
    {:ok, {order, changes}}
  end)
  ```
  """
  @spec fetch_changes(repo :: repo(), opts :: list(prefix_option())) ::
          {:ok, list(Change.t())} | {:error, :no_active_transaction}
  def fetch_changes(repo, opts \\ []) when is_atom(repo) and is_list(opts) do
    prefix = Prefix.require_valid(Keyword.get(opts, :prefix, default_prefix()))

    case repo.one(Query.current_transaction(prefix: prefix, preload: true)) do
      nil -> {:error, :no_active_transaction}
      %Transaction{} = transaction -> {:ok, transaction.changes}
    end
  end

  @doc """
  Deletes root transactions already processed by every configured outbox.

  Cascades to child transactions and captured changes via foreign keys. Accepts
  the same options as `Hydronite.Query.outbox_done/1`.

  > #### Warning: empty outboxes table {: .warning}
  >
  > If no rows exist in `<prefix>.outboxes`, every committed root transaction
  > matching `:min_age` is treated as processed and deleted. Register your
  > outboxes before running `purge/2`, or pass `:min_age`.

  ## Options

  - `:prefix` — PostgreSQL schema where Hydronite lives (defaults to `"hydronite"`).
  - `:committed_only` — `true` (default) to avoid deleting transactions at or
    above `pg_snapshot_xmin`. Pass `false` inside `Ecto.Adapters.SQL.Sandbox`
    tests.
  - `:min_age` — minimum age in seconds (`inserted_at <= now() - interval`)
    required before deletion, or `nil` (default, no age floor).

  ## Example

  ```elixir
  {:ok, deleted_count} = Hydronite.purge(MyApp.Repo, min_age: 30 * 86_400)
  ```
  """
  @spec purge(repo :: repo(), opts :: list(Query.outbox_done_option())) ::
          {:ok, non_neg_integer()}
  def purge(repo, opts \\ []) when is_atom(repo) and is_list(opts) do
    deleted =
      opts
      |> Query.outbox_done()
      |> repo.delete_all()
      |> elem(0)

    {:ok, deleted}
  end

  @doc """
  Polls pending root transactions for `outbox_name` and delivers them in
  chunks to `process_fun`, advancing the outbox watermark as chunks succeed.

  Loops across batches until the outbox queue is empty (`{:ok, outbox}`) or
  `process_fun` returns `:halt` or `{:halt, opts}` (`{:halt, outbox}`). Pass
  `tree: true` to load each root's full nested tree (`Hydronite.Query.tree/2`
  + `Hydronite.Query.nest/1`) while preserving `(xact_id, id)` order.

  ## Options

  - `:prefix` — PostgreSQL schema where Hydronite lives (defaults to `"hydronite"`).
  - `:chunk` — number of transactions passed per `process_fun` call (defaults to `1`).
  - `:tree` — `false` (default) for flat root transactions, or `true` to load each
    root's full nested `children` tree and `changes`.
  - `:filter` — optional 1-arity function transforming the `Hydronite.Query.outbox_queue/2`
    query before execution.
  - `:preload` — `true` (default) to preload direct `changes`, or `false`.
  - `:limit` — batch size fetched per poll query (defaults to `100`).
  - `:committed_only` — `true` (default) to filter `xact_id < pg_snapshot_xmin`,
    or `false` inside `Ecto.Adapters.SQL.Sandbox` tests.
  - `:min_age` — minimum age in seconds before a transaction is eligible for
    processing, or `nil` (default).

  ## Callback return values

  `process_fun` receives `(chunk, memo)` and must return one of:

  - `:cont` — advance the outbox watermark to the last transaction in `chunk`
    and continue.
  - `{:cont, opts}` — advance and optionally set `:memo` or override
    `:last_transaction`.
  - `:halt` — stop without advancing the watermark for the current `chunk`.
  - `{:halt, opts}` — stop and optionally persist `:memo` and/or advance to
    `:last_transaction` (useful on partial chunk failure).

  ## Example

  ```elixir
  Hydronite.process(
    MyApp.Repo,
    :webhooks,
    [chunk: 50, tree: true],
    fn trees, memo ->
      delivered = Map.get(memo, "delivered", 0)

      case MyApp.Webhooks.send_batch(trees) do
        :ok ->
          {:cont, memo: %{"delivered" => delivered + length(trees)}}

        {:partial_failure, last_ok_tx, _reason} ->
          {:halt, last_transaction: last_ok_tx, memo: %{"delivered" => delivered}}

        {:error, _reason} ->
          :halt
      end
    end
  )
  ```
  """
  @spec process(
          repo :: repo(),
          outbox_name :: Outbox.name() | atom(),
          opts :: list(process_option()),
          process_fun :: process_fun()
        ) :: {:ok | :halt, Outbox.t()}
  def process(repo, outbox_name, opts \\ [], process_fun)
      when is_atom(repo) and is_list(opts) and is_function(process_fun, 2) do
    prefix = Prefix.require_valid(Keyword.get(opts, :prefix, default_prefix()))
    chunk_size = require_positive_integer(:chunk, Keyword.get(opts, :chunk, 1))
    load_tree = require_boolean(:tree, Keyword.get(opts, :tree, false))
    filter_fun = require_filter(Keyword.get(opts, :filter))
    preload = require_boolean(:preload, Keyword.get(opts, :preload, true))

    queue_opts = Keyword.drop(opts, [:chunk, :tree, :filter])
    outbox = fetch_outbox(repo, outbox_name, prefix)

    state = %{
      repo: repo,
      queue_opts: queue_opts,
      prefix: prefix,
      preload: preload,
      chunk_size: chunk_size,
      load_tree: load_tree,
      filter_fun: filter_fun,
      process_fun: process_fun
    }

    process_batches(outbox, state)
  end

  defp process_batches(outbox, state) do
    roots =
      outbox
      |> Query.outbox_queue(state.queue_opts)
      |> apply_filter(state.filter_fun)
      |> state.repo.all()

    if Enum.empty?(roots) do
      {:ok, outbox}
    else
      items = resolve_batch_items(roots, state)
      chunks = Enum.chunk_every(items, state.chunk_size)

      case process_chunks(chunks, outbox, state) do
        {:cont, updated_outbox} -> process_batches(updated_outbox, state)
        {:halt, updated_outbox} -> {:halt, updated_outbox}
      end
    end
  end

  defp resolve_batch_items(roots, %{load_tree: false}), do: roots

  defp resolve_batch_items(roots, %{load_tree: true} = state) do
    trees =
      roots
      |> Enum.map(& &1.id)
      |> Query.tree(prefix: state.prefix, preload: state.preload)
      |> state.repo.all()
      |> Query.nest()
      |> Map.new(&{&1.id, &1})

    Enum.map(roots, &Map.get(trees, &1.id))
  end

  defp process_chunks([], outbox, _state), do: {:cont, outbox}

  defp process_chunks([chunk | rest], outbox, state) do
    case normalize_process_return(state.process_fun.(chunk, outbox.memo)) do
      {:cont, res_opts} ->
        target_tx = Keyword.get(res_opts, :last_transaction, List.last(chunk))
        memo = Keyword.get(res_opts, :memo)

        updated_outbox =
          outbox
          |> Outbox.advance_changeset(target_tx, memo)
          |> update_outbox(state.repo)

        process_chunks(rest, updated_outbox, state)

      {:halt, res_opts} ->
        updated_outbox = apply_halt_update(outbox, res_opts, state.repo)
        {:halt, updated_outbox}
    end
  end

  defp apply_halt_update(outbox, res_opts, repo) do
    memo = Keyword.get(res_opts, :memo)

    case Keyword.fetch(res_opts, :last_transaction) do
      {:ok, last_tx} ->
        outbox
        |> Outbox.advance_changeset(last_tx, memo)
        |> update_outbox(repo)

      :error when is_nil(memo) ->
        outbox

      :error ->
        outbox
        |> Outbox.changeset(%{memo: memo})
        |> update_outbox(repo)
    end
  end

  defp fetch_outbox(repo, outbox_name, prefix) do
    outbox_query = Query.outbox(outbox_name, prefix: prefix)

    case repo.one(outbox_query) do
      %Outbox{} = outbox ->
        outbox

      nil ->
        # credo:reason Missing configured outbox is a caller/migration mistake.
        # credo:disable-for-next-line Bylaw.Credo.Check.Elixir.NoRaise
        raise ArgumentError, "outbox #{inspect(outbox_name)} does not exist in #{prefix}.outboxes"
    end
  end

  defp update_outbox(changeset, repo) do
    case repo.update(changeset) do
      {:ok, updated_outbox} -> updated_outbox
    end
  end

  defp normalize_process_return(:cont), do: {:cont, []}
  defp normalize_process_return(:halt), do: {:halt, []}

  defp normalize_process_return({action, res_opts})
       when action in [:cont, :halt] and is_list(res_opts) do
    {action, res_opts}
  end

  defp normalize_process_return(other) do
    # credo:reason Invalid process callback returns are developer errors.
    # credo:disable-for-next-line Bylaw.Credo.Check.Elixir.NoRaise
    raise ArgumentError,
          "expected :cont, :halt, {:cont, opts}, or {:halt, opts}, got: #{inspect(other)}"
  end

  defp apply_filter(query, nil), do: query
  defp apply_filter(query, filter_fun), do: filter_fun.(query)

  defp apply_meta_update(repo, prefix, active_id, meta) do
    query =
      from(t in Transaction, prefix: ^prefix, as: :transaction)
      |> where([transaction: t], t.id == ^active_id)
      |> where([transaction: t], t.xact_id == fragment("pg_current_xact_id()"))
      |> update([transaction: t],
        set: [meta: fragment("? || ?", t.meta, type(^meta, :map))]
      )
      |> select([transaction: t], t)

    case repo.update_all(query, []) do
      {1, [transaction]} -> {:ok, transaction}
      {0, []} -> {:error, :no_active_transaction}
    end
  end

  @doc """
  Overrides capture mode for the remainder of the current transaction or
  savepoint.

  Use this in migrations, seeds, backfills, or intentional `TRUNCATE` blocks.
  Reverts automatically if the enclosing transaction or savepoint rolls back.

  ## Options

  - `:to` — override behaviour (defaults to `:override`):
    - `:override` — flips each table's configured trigger mode (`:capture`
      tables become ignored; `:ignore` tables become captured).
    - `:ignore` — disables capture and unblocks `TRUNCATE` on all covered
      tables.
    - `:capture` — forces capture on all covered tables (requires an active
      `transact/3`).
  - `:prefix` — PostgreSQL schema where Hydronite lives (defaults to `"hydronite"`).

  ## Example

  ```elixir
  MyApp.Repo.transact(fn ->
    Hydronite.override_mode(MyApp.Repo, to: :ignore)
    MyApp.Repo.query!("TRUNCATE TABLE staging_imports RESTART IDENTITY")
    MyApp.Seeds.load_initial_catalogue()
    {:ok, :done}
  end)
  ```
  """
  @spec override_mode(repo :: repo(), opts :: list(override_option())) :: :ok
  def override_mode(repo, opts \\ []) when is_atom(repo) and is_list(opts) do
    prefix = Prefix.require_valid(Keyword.get(opts, :prefix, default_prefix()))
    mode_str = encode_override_mode(Keyword.get(opts, :to, :override))

    case repo.query("SELECT set_config($1, $2, true)", ["#{prefix}.override_mode", mode_str]) do
      {:ok, _result} -> :ok
      {:error, error} -> raise_db_error(error)
    end
  end

  @doc """
  Runs `fun` with change capture disabled, then restores the previous mode.

  Use this for test factories or internal maintenance writes that should not
  require an audited transaction or pollute history.

  ## Options

  - `:prefix` — PostgreSQL schema where Hydronite lives (defaults to `"hydronite"`).
  - `:savepoint` — `false` (default) restores the session setting inline; pass
    `true` when running inside an outer transaction if `fun` may raise and be
    rescued by the caller.

  ## Example

  ```elixir
  defmodule MyApp.Factory do
    def insert!(schema_or_changeset) do
      Hydronite.without_capture(MyApp.Repo, fn ->
        MyApp.Repo.insert!(schema_or_changeset)
      end)
    end
  end
  ```
  """
  @spec without_capture(
          repo :: repo(),
          fun :: (-> result),
          opts :: list(without_capture_option())
        ) ::
          result
        when result: term()
  def without_capture(repo, fun, opts \\ [])
      when is_atom(repo) and is_function(fun, 0) and is_list(opts) do
    prefix = Prefix.require_valid(Keyword.get(opts, :prefix, default_prefix()))
    savepoint = require_boolean(:savepoint, Keyword.get(opts, :savepoint, false))
    setting_key = "#{prefix}.override_mode"

    if repo.in_transaction?() do
      if savepoint do
        run_without_capture_savepoint(repo, setting_key, fun)
      else
        run_without_capture_inline(repo, setting_key, fun)
      end
    else
      run_without_capture_tx(repo, setting_key, fun)
    end
  end

  defp run_without_capture_tx(repo, setting_key, fun) do
    case repo.transact(fn -> run_without_capture_body(repo, setting_key, fun) end) do
      {:ok, result} -> result
      {:error, error} -> raise_db_error(error)
    end
  end

  defp run_without_capture_inline(repo, setting_key, fun) do
    with {:ok, %{rows: [[previous_mode]]}} <-
           repo.query("SELECT COALESCE(current_setting($1, true), '')", [setting_key]),
         {:ok, _set} <- repo.query("SELECT set_config($1, 'ignore', true)", [setting_key]) do
      result = invoke_with_mode_restore(repo, setting_key, previous_mode, fun)

      case repo.query("SELECT set_config($1, $2, true)", [setting_key, previous_mode]) do
        {:ok, _restored} -> result
        {:error, error} -> raise_db_error(error)
      end
    else
      {:error, error} -> raise_db_error(error)
    end
  end

  # credo:reason Override mode must be restored if the callback raises without a savepoint.
  # credo:disable-for-next-line Bylaw.Credo.Check.Elixir.NoTryRescue
  defp invoke_with_mode_restore(repo, setting_key, previous_mode, fun) do
    fun.()
  catch
    kind, reason ->
      _ignored = repo.query("SELECT set_config($1, $2, true)", [setting_key, previous_mode])
      :erlang.raise(kind, reason, __STACKTRACE__)
  end

  defp run_in_transaction(repo, prefix, empty_policy, meta, fun) do
    with {:ok, {tx_id, previous_id}} <- begin_transaction(repo, prefix, meta),
         {:ok, value} <- run_transact_callback(fun),
         :ok <- end_transaction(repo, prefix, tx_id, previous_id, empty_policy == :prune) do
      {:ok, value}
    else
      {:error, reason} -> {:error, reason}
    end
  end

  defp run_multi_in_transaction(repo, prefix, empty_policy, meta, multi) do
    with {:ok, {tx_id, previous_id}} <- begin_transaction(repo, prefix, meta),
         {:ok, values} <- run_multi(repo, multi),
         :ok <- end_transaction(repo, prefix, tx_id, previous_id, empty_policy == :prune) do
      {:ok, values}
    else
      {:error, reason} -> {:error, reason}
    end
  end

  defp run_multi(repo, multi) do
    case repo.transact(multi) do
      {:ok, values} ->
        {:ok, values}

      {:error, failed_op, failed_value, changes_so_far} ->
        {:error, {:__hydronite_multi_error__, failed_op, failed_value, changes_so_far}}
    end
  end

  defp run_transact_callback(fun) do
    case fun.() do
      {:ok, value} -> {:ok, value}
      {:error, reason} -> {:error, reason}
      other -> raise_invalid_transact_return(other)
    end
  end

  defp run_in_savepoint(repo, prefix, empty_policy, meta, fun) do
    savepoint = "hydronite_sp_#{System.unique_integer([:positive, :monotonic])}"

    with :ok <- exec_query(repo, "SAVEPOINT #{savepoint}", []),
         {:ok, {tx_id, previous_id}} <-
           begin_transaction_in_savepoint(repo, savepoint, prefix, meta) do
      result = invoke_in_savepoint(repo, savepoint, fun)
      handle_savepoint_result(repo, savepoint, prefix, empty_policy, previous_id, tx_id, result)
    else
      {:error, reason} -> {:error, reason}
    end
  end

  defp handle_savepoint_result(
         repo,
         savepoint,
         prefix,
         empty_policy,
         previous_id,
         tx_id,
         {:ok, value}
       ) do
    with :ok <- end_transaction(repo, prefix, tx_id, previous_id, empty_policy == :prune),
         :ok <- exec_query(repo, "RELEASE SAVEPOINT #{savepoint}", []) do
      {:ok, value}
    else
      {:error, error} -> raise_db_error(error)
    end
  end

  defp handle_savepoint_result(
         repo,
         savepoint,
         _prefix,
         _empty_policy,
         _previous_id,
         _tx_id,
         {:error, reason}
       ) do
    case rollback_savepoint(repo, savepoint) do
      :ok -> {:error, reason}
    end
  end

  defp handle_savepoint_result(
         repo,
         savepoint,
         _prefix,
         _empty_policy,
         _previous_id,
         _tx_id,
         other
       ) do
    case rollback_savepoint(repo, savepoint) do
      :ok -> raise_invalid_transact_return(other)
    end
  end

  defp begin_transaction_in_savepoint(repo, savepoint, prefix, meta) do
    case begin_transaction(repo, prefix, meta) do
      {:ok, ids} ->
        {:ok, ids}

      {:error, reason} ->
        rollback_savepoint(repo, savepoint)
        {:error, reason}
    end
  end

  defp run_without_capture_savepoint(repo, setting_key, fun) do
    savepoint = "hydronite_sp_#{System.unique_integer([:positive, :monotonic])}"

    with :ok <- exec_query(repo, "SAVEPOINT #{savepoint}", []),
         {:ok, result} <-
           invoke_in_savepoint(repo, savepoint, fn ->
             run_without_capture_body(repo, setting_key, fun)
           end),
         :ok <- exec_query(repo, "RELEASE SAVEPOINT #{savepoint}", []) do
      result
    else
      {:error, error} -> raise_db_error(error)
    end
  end

  defp run_without_capture_body(repo, setting_key, fun) do
    with {:ok, %{rows: [[previous_mode]]}} <-
           repo.query("SELECT COALESCE(current_setting($1, true), '')", [setting_key]),
         {:ok, _set} <- repo.query("SELECT set_config($1, 'ignore', true)", [setting_key]) do
      result = fun.()

      case repo.query("SELECT set_config($1, $2, true)", [setting_key, previous_mode]) do
        {:ok, _restored} -> {:ok, result}
        {:error, error} -> {:error, error}
      end
    else
      {:error, error} -> {:error, error}
    end
  end

  # credo:reason Savepoints must roll back on exception without poisoning the outer transaction.
  # credo:disable-for-next-line Bylaw.Credo.Check.Elixir.NoTryRescue
  defp invoke_in_savepoint(repo, savepoint, fun) do
    fun.()
  catch
    kind, reason ->
      rollback_savepoint(repo, savepoint)
      :erlang.raise(kind, reason, __STACKTRACE__)
  end

  defp rollback_savepoint(repo, savepoint) do
    with :ok <- exec_query(repo, "ROLLBACK TO SAVEPOINT #{savepoint}", []),
         :ok <- exec_query(repo, "RELEASE SAVEPOINT #{savepoint}", []) do
      :ok
    else
      {:error, error} -> raise_db_error(error)
    end
  end

  defp exec_query(repo, sql, params) do
    case repo.query(sql, params) do
      {:ok, _result} -> :ok
      {:error, error} -> {:error, error}
    end
  end

  defp begin_transaction(repo, prefix, meta) do
    case repo.query(~s|SELECT tx_id, previous_id FROM "#{prefix}".begin_transaction($1)|, [meta]) do
      {:ok, %{rows: [[nil, nil]]}} -> {:error, :invalid_active_transaction}
      {:ok, %{rows: [[tx_id, previous_id]]}} -> {:ok, {tx_id, previous_id}}
      {:error, error} -> {:error, error}
    end
  end

  defp end_transaction(repo, prefix, tx_id, previous_id, prune) do
    exec_query(
      repo,
      ~s|SELECT "#{prefix}".end_transaction($1, $2, $3)|,
      [tx_id, previous_id, prune]
    )
  end

  defp current_setting_bigint(repo, key) do
    case repo.query("SELECT NULLIF(current_setting($1, true), '')::bigint", [key]) do
      {:ok, %{rows: [[value]]}} -> {:ok, value}
      {:error, error} -> {:error, error}
    end
  end

  defp require_meta(meta) when is_map(meta), do: meta

  defp require_meta(other) do
    # credo:reason Invalid transaction options are developer configuration mistakes.
    # credo:disable-for-next-line Bylaw.Credo.Check.Elixir.NoRaise
    raise ArgumentError, "expected :meta to be a map, got: #{inspect(other)}"
  end

  defp require_empty_policy(:keep), do: :keep
  defp require_empty_policy(:prune), do: :prune

  defp require_empty_policy(other) do
    # credo:reason Invalid transaction options are developer configuration mistakes.
    # credo:disable-for-next-line Bylaw.Credo.Check.Elixir.NoRaise
    raise ArgumentError, "expected :empty to be :keep or :prune, got: #{inspect(other)}"
  end

  defp require_boolean(_name, value) when is_boolean(value), do: value

  defp require_boolean(name, other) do
    # credo:reason Invalid boolean options are developer configuration mistakes.
    # credo:disable-for-next-line Bylaw.Credo.Check.Elixir.NoRaise
    raise ArgumentError, "expected #{inspect(name)} to be a boolean, got: #{inspect(other)}"
  end

  defp require_positive_integer(_name, value) when is_integer(value) and value > 0, do: value

  defp require_positive_integer(name, other) do
    # credo:reason Invalid positive integer options are developer configuration mistakes.
    # credo:disable-for-next-line Bylaw.Credo.Check.Elixir.NoRaise
    raise ArgumentError,
          "expected #{inspect(name)} to be a positive integer, got: #{inspect(other)}"
  end

  defp require_filter(nil), do: nil
  defp require_filter(filter_fun) when is_function(filter_fun, 1), do: filter_fun

  defp require_filter(other) do
    # credo:reason Invalid filter options are developer configuration mistakes.
    # credo:disable-for-next-line Bylaw.Credo.Check.Elixir.NoRaise
    raise ArgumentError,
          "expected :filter to be a 1-arity function or nil, got: #{inspect(other)}"
  end

  defp encode_override_mode(:capture), do: "capture"
  defp encode_override_mode(:ignore), do: "ignore"
  defp encode_override_mode(:override), do: "override"

  defp encode_override_mode(other) do
    # credo:reason Invalid override mode is a developer configuration mistake.
    # credo:disable-for-next-line Bylaw.Credo.Check.Elixir.NoRaise
    raise ArgumentError,
          "expected :to to be :capture, :ignore, or :override, got: #{inspect(other)}"
  end

  @spec raise_invalid_transact_return(other :: term()) :: no_return()
  defp raise_invalid_transact_return(other) do
    # credo:reason Matches Ecto.Repo.transact/2 contract for transact callbacks.
    # credo:disable-for-next-line Bylaw.Credo.Check.Elixir.NoRaise
    raise ArgumentError, "expected to return {:ok, _} or {:error, _}, got: #{inspect(other)}"
  end

  @spec raise_db_error(error :: Exception.t()) :: no_return()
  defp raise_db_error(error) do
    # credo:reason Unexpected Postgrex errors outside transactional scopes propagate as exceptions.
    # credo:disable-for-next-line Bylaw.Credo.Check.Elixir.NoRaise
    raise error
  end
end
