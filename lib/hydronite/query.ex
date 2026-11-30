defmodule Hydronite.Query do
  @moduledoc """
  Composable Ecto queries for reading audited transactions, nested transaction
  trees, per-record change history, and outbox queues.

  ## Composable queries and named bindings

  Every query uses named bindings (`:transaction`, `:change`, and `:outbox`) and
  returns an `Ecto.Query` struct so host applications can add tenant filters,
  metadata predicates, ordering, and pagination before querying their repo.

  ## Outbox visibility and SQL Sandbox tests

  `outbox_queue/2` and `outbox_done/1` default to `committed_only: true`,
  filtering `xact_id < pg_snapshot_xmin(pg_current_snapshot())`. In tests
  running inside `Ecto.Adapters.SQL.Sandbox`, writes happen inside an uncommitted
  transaction whose `xact_id` stays at or above `pg_snapshot_xmin`, so callers
  must pass `committed_only: false` when querying outboxes inside sandboxed tests.

  ## Why outbox_done/1 uses NOT EXISTS on roots

  Because `transactions.parent_id` and `changes.transaction_id` declare
  `ON DELETE CASCADE`, selecting completed top-level (`parent_id IS NULL`) roots
  with `not exists(...)` lets `Repo.delete_all/1` or `Hydronite.purge/2` clean up
  entire subtrees and their change rows in one statement.
  """

  import Ecto.Query

  alias Hydronite.Change
  alias Hydronite.Outbox
  alias Hydronite.Prefix
  alias Hydronite.Transaction

  @default_table_prefix "public"

  @type query_option :: {:prefix, Hydronite.prefix()} | {:preload, boolean()}
  @type changes_option ::
          query_option()
          | {:table_prefix, String.t()}
          | {:order_by, term()}
  @type outbox_queue_option ::
          query_option()
          | {:limit, pos_integer() | nil | false}
          | {:committed_only, boolean()}
          | {:min_age, non_neg_integer() | nil | false}
  @type outbox_done_option ::
          {:prefix, Hydronite.prefix()}
          | {:committed_only, boolean()}
          | {:min_age, non_neg_integer() | nil | false}

  @doc "Selects all audited transactions. Pass `preload: true` to preload direct `changes`."
  @spec transactions(opts :: list(query_option())) :: Ecto.Query.t()
  def transactions(opts \\ []) when is_list(opts) do
    prefix = Prefix.require_valid(Keyword.get(opts, :prefix, Prefix.default_prefix()))

    from(t in Transaction, prefix: ^prefix, as: :transaction)
    |> maybe_preload_changes(opts, prefix)
  end

  @doc """
  Selects only top-level audited transactions (`parent_id IS NULL`).

  Use this to paginate a top-level activity feed before loading full nested
  trees with `tree/2`.

  ```elixir
  import Ecto.Query

  Hydronite.Query.roots()
  |> where([transaction: t], fragment("?->>'action' = ?", t.meta, "refund_order"))
  |> order_by([transaction: t], desc: t.inserted_at)
  |> limit(20)
  |> MyApp.Repo.all()
  ```
  """
  @spec roots(opts :: list(query_option())) :: Ecto.Query.t()
  def roots(opts \\ []) when is_list(opts) do
    opts
    |> transactions()
    |> where([transaction: t], is_nil(t.parent_id))
  end

  @doc """
  Selects all audited transactions belonging to the given root transaction ID or
  IDs, ordered by `id` ascending. Pass the result to `nest/1` to build
  parent/child trees.

  ```elixir
  root_ids =
    Hydronite.Query.roots()
    |> Ecto.Query.select([transaction: t], t.id)
    |> Ecto.Query.limit(20)
    |> MyApp.Repo.all()

  trees =
    root_ids
    |> Hydronite.Query.tree(preload: true)
    |> MyApp.Repo.all()
    |> Hydronite.Query.nest()
  ```
  """
  @spec tree(
          root_ids :: Transaction.id() | list(Transaction.id()),
          opts :: list(query_option())
        ) :: Ecto.Query.t()
  def tree(root_ids, opts \\ []) when is_list(opts) do
    ids = List.wrap(root_ids)

    opts
    |> transactions()
    |> where([transaction: t], t.root_id in ^ids)
    |> order_by([transaction: t], asc: t.id)
  end

  @doc """
  Assembles a flat list of `Hydronite.Transaction` structs into nested trees by
  populating each struct's `children` field in `id` ascending order.

      iex> root = %Hydronite.Transaction{id: 1, parent_id: nil}
      iex> child = %Hydronite.Transaction{id: 2, parent_id: 1}
      iex> grandchild = %Hydronite.Transaction{id: 3, parent_id: 2}
      iex> [tree] = Hydronite.Query.nest([grandchild, child, root])
      iex> {tree.id, Enum.map(tree.children, & &1.id), Enum.map(hd(tree.children).children, & &1.id)}
      {1, [2], [3]}

      iex> orphan = %Hydronite.Transaction{id: 10, parent_id: 999}
      iex> [node] = Hydronite.Query.nest([orphan])
      iex> {node.id, node.children}
      {10, []}

      iex> Hydronite.Query.nest([])
      []
  """
  @spec nest(transactions :: list(Transaction.t())) :: list(Transaction.t())
  def nest([]), do: []

  def nest(transactions) when is_list(transactions) do
    sorted = Enum.sort_by(transactions, & &1.id)
    present_ids = Map.new(sorted, &{&1.id, :present})
    by_parent = Enum.group_by(sorted, & &1.parent_id)

    sorted
    |> Enum.filter(fn tx ->
      is_nil(tx.parent_id) or not Map.has_key?(present_ids, tx.parent_id)
    end)
    |> Enum.map(&build_node(&1, by_parent, %{}))
  end

  @doc """
  Selects the currently active innermost scope for the running transaction or
  savepoint. Returns no rows outside a scope.

  ```elixir
  Hydronite.transact(MyApp.Repo, fn ->
    current = MyApp.Repo.one(Hydronite.Query.current_transaction(preload: true))
    {:ok, current}
  end)
  ```
  """
  @spec current_transaction(opts :: list(query_option())) :: Ecto.Query.t()
  def current_transaction(opts \\ []) when is_list(opts) do
    prefix = Prefix.require_valid(Keyword.get(opts, :prefix, Prefix.default_prefix()))
    setting_key = "#{prefix}.transaction_id"

    opts
    |> transactions()
    |> where(
      [transaction: t],
      t.id == fragment("NULLIF(current_setting(?, true), '')::bigint", ^setting_key)
    )
    |> where([transaction: t], t.xact_id == fragment("pg_current_xact_id()"))
  end

  @doc """
  Selects all `Hydronite.Change` rows for an Ecto schema struct, ordered by `id`
  ascending by default. Pass `preload: true` to preload each change's exact
  innermost `transaction`.

  ```elixir
  import Ecto.Query

  order
  |> Hydronite.Query.changes(preload: true, order_by: [desc: :id])
  |> where([change: c], c.op == :update and "status" in c.changed)
  |> MyApp.Repo.all()
  ```
  """
  @spec changes(record :: Ecto.Schema.t(), opts :: list(changes_option())) :: Ecto.Query.t()
  def changes(record, opts \\ []) when is_struct(record) and is_list(opts) do
    schema = record.__struct__
    prefix = Prefix.require_valid(Keyword.get(opts, :prefix, Prefix.default_prefix()))

    table_prefix =
      Keyword.get_lazy(opts, :table_prefix, fn ->
        schema.__schema__(:prefix) || @default_table_prefix
      end)

    table_name = schema.__schema__(:source)

    table_pk =
      for pk_col <- schema.__schema__(:primary_key) do
        pk_string(record, pk_col)
      end

    from(c in Change, prefix: ^prefix, as: :change)
    |> where([change: c], c.table_prefix == ^table_prefix)
    |> where([change: c], c.table_name == ^table_name)
    |> where([change: c], c.table_pk == ^table_pk)
    |> maybe_preload_transaction(opts, prefix)
    |> maybe_order_by(opts)
  end

  @doc "Selects a persisted outbox cursor row by `name`."
  @spec outbox(name :: Outbox.name() | atom(), opts :: list({:prefix, Hydronite.prefix()})) ::
          Ecto.Query.t()
  def outbox(name, opts \\ [])
      when (is_binary(name) or (is_atom(name) and name not in [nil, true, false])) and
             is_list(opts) do
    prefix = Prefix.require_valid(Keyword.get(opts, :prefix, Prefix.default_prefix()))

    outbox_name =
      if is_atom(name) do
        Atom.to_string(name)
      else
        name
      end

    from(o in Outbox, prefix: ^prefix, as: :outbox)
    |> where([outbox: o], o.name == ^outbox_name)
  end

  @doc """
  Selects the next batch of committed root transactions (`parent_id IS NULL`)
  after `outbox`'s `(last_xact_id, last_transaction_id)` watermark, ordered by
  `(xact_id, id)` ascending.

  Pass the resulting root IDs to `tree/2 |> nest/1` to load each root's full
  nested transaction tree. Defaults to `preload: true`, `limit: 100`,
  `committed_only: true`, and `min_age: nil`.

  Pass `committed_only: false` when querying inside an uncommitted
  `Ecto.Adapters.SQL.Sandbox` test transaction:

  ```elixir
  outbox = MyApp.Repo.one!(Hydronite.Query.outbox(:webhooks))

  pending_roots =
    outbox
    |> Hydronite.Query.outbox_queue(limit: 50, committed_only: false)
    |> MyApp.Repo.all()
  ```
  """
  @spec outbox_queue(outbox :: Outbox.t(), opts :: list(outbox_queue_option())) :: Ecto.Query.t()
  def outbox_queue(outbox, opts \\ []) when is_struct(outbox, Outbox) and is_list(opts) do
    opts = Keyword.put_new(opts, :preload, true)
    last_xact_id = outbox.last_xact_id
    last_tx_id = outbox.last_transaction_id

    opts
    |> roots()
    |> where(
      [transaction: t],
      fragment("(?, ?) > (?::xid8, ?)", t.xact_id, t.id, ^last_xact_id, ^last_tx_id)
    )
    |> maybe_filter_committed_only(opts)
    |> maybe_filter_min_age(opts)
    |> order_by([transaction: t], asc: t.xact_id, asc: t.id)
    |> maybe_limit(opts)
  end

  @doc """
  Selects root transactions (`parent_id IS NULL`) already processed by all
  existing outboxes. Deleting these rows cascades to child transactions and
  changes.

  If no outboxes exist, matches all committed root transactions matching the
  age filter. Defaults to `committed_only: true` and `min_age: nil`.
  """
  @spec outbox_done(opts :: list(outbox_done_option())) :: Ecto.Query.t()
  def outbox_done(opts \\ []) when is_list(opts) do
    prefix = Prefix.require_valid(Keyword.get(opts, :prefix, Prefix.default_prefix()))

    unprocessed_outboxes =
      from(o in Outbox, prefix: ^prefix, as: :outbox)
      |> where(
        [outbox: o],
        fragment(
          "(?, ?) > (?, ?)",
          parent_as(:transaction).xact_id,
          parent_as(:transaction).id,
          o.last_xact_id,
          o.last_transaction_id
        )
      )
      |> select([outbox: _o], 1)

    opts
    |> roots()
    |> where([transaction: _t], not exists(subquery(unprocessed_outboxes)))
    |> maybe_filter_committed_only(opts)
    |> maybe_filter_min_age(opts)
  end

  defp pk_string(record, pk_col) do
    record
    |> Map.fetch(pk_col)
    |> unwrap_pk_value(pk_col)
    |> to_string()
  end

  defp unwrap_pk_value({:ok, value}, _pk_col), do: value

  defp unwrap_pk_value(:error, pk_col) do
    # credo:reason Missing primary key field on an Ecto schema struct is a caller error.
    # credo:disable-for-next-line Bylaw.Credo.Check.Elixir.NoRaise
    raise KeyError, key: pk_col
  end

  defp build_node(tx, by_parent, visited) do
    next_visited = Map.put(visited, tx.id, :present)

    children =
      by_parent
      |> Map.get(tx.id, [])
      |> Enum.reject(&Map.has_key?(next_visited, &1.id))
      |> Enum.map(&build_node(&1, by_parent, next_visited))

    %{tx | children: children}
  end

  defp maybe_preload_changes(query, opts, prefix) do
    if Keyword.get(opts, :preload, false) do
      changes_query =
        from(c in Change, prefix: ^prefix, as: :change)
        |> order_by([change: c], asc: c.id)

      preload(query, [transaction: _t], changes: ^changes_query)
    else
      query
    end
  end

  defp maybe_preload_transaction(query, opts, prefix) do
    if Keyword.get(opts, :preload, false) do
      tx_query = from(t in Transaction, prefix: ^prefix, as: :transaction)
      preload(query, [change: _c], transaction: ^tx_query)
    else
      query
    end
  end

  defp maybe_order_by(query, opts) do
    case Keyword.get(opts, :order_by, {:asc, :id}) do
      order when order in [false, nil] -> query
      order -> order_by(query, [change: c], ^order)
    end
  end

  defp maybe_filter_committed_only(query, opts) do
    case Keyword.get(opts, :committed_only, true) do
      true ->
        where(
          query,
          [transaction: t],
          t.xact_id < fragment("pg_snapshot_xmin(pg_current_snapshot())")
        )

      false ->
        query
    end
  end

  defp maybe_filter_min_age(query, opts) do
    case Keyword.get(opts, :min_age) do
      disabled when disabled in [nil, false] ->
        query

      min_age when is_integer(min_age) and min_age >= 0 ->
        where(
          query,
          [transaction: t],
          t.inserted_at <= fragment("now() - make_interval(secs => ?)", ^min_age)
        )
    end
  end

  defp maybe_limit(query, opts) do
    case Keyword.get(opts, :limit, 100) do
      disabled when disabled in [nil, false] ->
        query

      limit_value when is_integer(limit_value) and limit_value > 0 ->
        limit(query, ^limit_value)
    end
  end
end
