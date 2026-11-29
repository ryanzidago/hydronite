defmodule Hydronite.Query do
  @moduledoc """
  Composable Ecto queries for reading audited transactions, nested transaction
  trees, and per-record change history.

  Returns `Ecto.Query` structs so host applications can add tenant filters,
  metadata predicates, ordering, and pagination before running them against
  their repo.
  """

  import Ecto.Query

  alias Hydronite.Change
  alias Hydronite.Prefix
  alias Hydronite.Transaction

  @default_table_prefix "public"

  @type query_option :: {:prefix, Hydronite.prefix()} | {:preload, boolean()}
  @type changes_option ::
          query_option()
          | {:table_prefix, String.t()}
          | {:order_by, term()}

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
end
