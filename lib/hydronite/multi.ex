defmodule Hydronite.Multi do
  @moduledoc """
  Composes audited nested transactions, metadata updates, change fetches, and
  capture overrides inside `Ecto.Multi` pipelines.

  ## Why scoped Multi steps

  Unlike flat audit logs that ignore subsequent inserts in the same transaction,
  Hydronite maintains a stack of active transactions in PostgreSQL session-local
  config (`hydronite.transaction_id`). Using `Hydronite.Multi.transact/4`
  instead of manual inserts guarantees every nested step attributes its own
  metadata, optionally evaluates dynamic metadata from earlier steps, and
  restores the parent transaction ID on exit.

  ## Example

  ```elixir
  multi =
    Ecto.Multi.new()
    |> Ecto.Multi.insert(:order, Order.changeset(attrs))
    |> Hydronite.Multi.transact(
      :reserve_stock,
      fn repo, %{order: order} ->
        repo.update(Product.reserve(order.product_id, order.quantity))
      end,
      meta: fn %{order: order} -> %{action: "reserve_stock", order_id: order.id} end
    )
    |> Hydronite.Multi.put_meta(:tag_total, fn %{order: order} ->
      %{total_cents: order.total_cents}
    end)

  Hydronite.transact(MyApp.Repo, multi, meta: %{actor_id: actor.id, action: "place_order"})
  ```
  """

  alias Ecto.Multi

  @typedoc "Accumulated results map passed to `Ecto.Multi` callbacks."
  @type changes :: %{optional(Multi.name()) => term()}

  @typedoc "Metadata map or 1-arity builder receiving prior Multi results."
  @type meta_spec :: Hydronite.meta() | (changes() -> Hydronite.meta())

  @type transact_option ::
          Hydronite.prefix_option()
          | {:meta, meta_spec()}
          | {:empty, Hydronite.empty_policy()}
          | {:savepoint, boolean()}
          | {:timeout, timeout()}

  @type step_name_option :: {:name, Multi.name()}
  @type fetch_changes_option :: step_name_option() | Hydronite.prefix_option()
  @type override_mode_option :: step_name_option() | Hydronite.override_option()

  @doc """
  Adds a step `name` that runs `fun_or_multi` inside an audited transaction.

  Pass either a 2-arity function `fn repo, changes -> {:ok, value} | {:error, reason} end`
  or a nested `%Ecto.Multi{}`. `:meta` may be a map or a 1-arity function that
  derives metadata from `changes` produced by preceding steps. When a nested
  `%Ecto.Multi{}` fails on step `op`, the error value is normalized to
  `{op, reason, nested_changes}`.

      iex> multi =
      ...>   Ecto.Multi.new()
      ...>   |> Hydronite.Multi.transact(:restock, fn _repo, _changes -> {:ok, :done} end,
      ...>     meta: %{action: "restock_items"}
      ...>   )
      iex> Keyword.keys(Ecto.Multi.to_list(multi))
      [:restock]

      iex> Hydronite.Multi.transact(Ecto.Multi.new(), :bad, fn _r, _c -> {:ok, :x} end, meta: :invalid)
      ** (ArgumentError) expected :meta to be a map or 1-arity function, got: :invalid
  """
  @spec transact(
          multi :: Multi.t(),
          name :: Multi.name(),
          fun_or_multi ::
            (Hydronite.repo(), changes() -> {:ok, term()} | {:error, term()}) | Multi.t(),
          opts :: list(transact_option())
        ) :: Multi.t()
  def transact(multi, name, fun_or_multi, opts \\ [])
      when is_struct(multi, Multi) and
             (is_function(fun_or_multi, 2) or is_struct(fun_or_multi, Multi)) and
             is_list(opts) do
    _meta = require_meta_spec(Keyword.get(opts, :meta, %{}))

    Multi.run(multi, name, fn repo, changes ->
      resolved_opts = resolve_transact_opts(opts, changes)
      run_nested_step(repo, fun_or_multi, changes, resolved_opts)
    end)
  end

  @doc """
  Adds a step `name` that merges metadata into the active audited transaction.

  `meta_or_fun` may be a map or a 1-arity function receiving the Multi `changes`
  map from preceding steps. See `Hydronite.put_meta/3`.

      iex> multi = Hydronite.Multi.put_meta(Ecto.Multi.new(), :tag, %{reason: "damaged"})
      iex> Keyword.keys(Ecto.Multi.to_list(multi))
      [:tag]
  """
  @spec put_meta(
          multi :: Multi.t(),
          name :: Multi.name(),
          meta_or_fun :: meta_spec(),
          opts :: list(Hydronite.prefix_option())
        ) :: Multi.t()
  def put_meta(multi, name, meta_or_fun, opts \\ [])
      when is_struct(multi, Multi) and
             (is_map(meta_or_fun) or is_function(meta_or_fun, 1)) and is_list(opts) do
    Multi.run(multi, name, fn repo, changes ->
      Hydronite.put_meta(repo, resolve_meta(meta_or_fun, changes), opts)
    end)
  end

  @doc """
  Adds a step that fetches changes captured in the active audited transaction.

  Defaults the step name to `:hydronite_changes`; pass `:name` to customise it.
  Returns `{:ok, changes}` on success, storing a `list(Hydronite.Change.t())`.

      iex> multi = Hydronite.Multi.fetch_changes(Ecto.Multi.new(), name: :audit_changes)
      iex> Keyword.keys(Ecto.Multi.to_list(multi))
      [:audit_changes]
  """
  @spec fetch_changes(multi :: Multi.t(), opts :: list(fetch_changes_option())) :: Multi.t()
  def fetch_changes(multi, opts \\ []) when is_struct(multi, Multi) and is_list(opts) do
    name = Keyword.get(opts, :name, :hydronite_changes)
    fetch_opts = Keyword.delete(opts, :name)

    Multi.run(multi, name, fn repo, _changes ->
      Hydronite.fetch_changes(repo, fetch_opts)
    end)
  end

  @doc """
  Adds a step that overrides capture mode for the remainder of the transaction.

  Defaults the step name to `:hydronite_override_mode`; pass `:name` to
  customise it. See `Hydronite.override_mode/2` for `:to` and `:prefix`.

      iex> multi = Hydronite.Multi.override_mode(Ecto.Multi.new(), to: :ignore)
      iex> Keyword.keys(Ecto.Multi.to_list(multi))
      [:hydronite_override_mode]
  """
  @spec override_mode(multi :: Multi.t(), opts :: list(override_mode_option())) :: Multi.t()
  def override_mode(multi, opts \\ []) when is_struct(multi, Multi) and is_list(opts) do
    name = Keyword.get(opts, :name, :hydronite_override_mode)
    override_opts = Keyword.delete(opts, :name)

    Multi.run(multi, name, fn repo, _changes ->
      {:ok, Hydronite.override_mode(repo, override_opts)}
    end)
  end

  defp run_nested_step(repo, fun, changes, resolved_opts) when is_function(fun, 2) do
    Hydronite.transact(repo, fn -> fun.(repo, changes) end, resolved_opts)
  end

  defp run_nested_step(repo, nested_multi, _changes, resolved_opts) do
    case Hydronite.transact(repo, nested_multi, resolved_opts) do
      {:ok, values} -> {:ok, values}
      {:error, op, val, nested_changes} -> {:error, {op, val, nested_changes}}
    end
  end

  defp resolve_transact_opts(opts, changes) do
    Keyword.update(opts, :meta, %{}, &resolve_meta(&1, changes))
  end

  defp resolve_meta(meta_fun, changes) when is_function(meta_fun, 1), do: meta_fun.(changes)
  defp resolve_meta(meta, _changes) when is_map(meta), do: meta

  defp require_meta_spec(meta) when is_map(meta) or is_function(meta, 1), do: meta

  defp require_meta_spec(other) do
    # credo:reason Invalid metadata option is a developer configuration mistake.
    # credo:disable-for-next-line Bylaw.Credo.Check.Elixir.NoRaise
    raise ArgumentError, "expected :meta to be a map or 1-arity function, got: #{inspect(other)}"
  end
end
