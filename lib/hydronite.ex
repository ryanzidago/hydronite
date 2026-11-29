defmodule Hydronite do
  @moduledoc """
  Runs database work inside nested audited transactions and controls capture mode.

  Every audited table mutation must occur inside an audited transaction so the
  database always knows who acted and why. Transactions can nest arbitrarily:
  each nested `transact/3` call runs inside a PostgreSQL savepoint, records its
  own metadata, links to its parent and root transaction, and owns only the row
  changes written while it is active. Rolling back a nested transaction
  discards its audit row and changes without affecting the enclosing
  transaction.

  This module owns audited transaction lifecycle and capture overrides. It does
  not own migrations (`Hydronite.Migrations`), history queries
  (`Hydronite.Query`), or application-specific tenancy policies.
  """

  import Ecto.Query

  alias Hydronite.Prefix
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
          | {:timeout, timeout()}

  @type override_option :: prefix_option() | {:to, mode()}

  @doc """
  Returns the default PostgreSQL schema prefix (`"hydronite"`, or
  `Application.get_env(:hydronite, :default_prefix)`).
  """
  @spec default_prefix() :: prefix()
  def default_prefix, do: Prefix.default_prefix()

  @doc """
  Runs `fun` inside an audited transaction on `repo`.

  Matches `Ecto.Repo.transact/2`: `fun` must return `{:ok, result}` or
  `{:error, reason}`. When called inside an existing audited or plain Ecto
  transaction, it opens a savepoint for the nested transaction and restores the
  previous transaction on exit or rollback.

  ## Options

  - `:meta` — JSON-serialisable map of metadata attached to this transaction
    (defaults to `%{}`).
  - `:empty` — `:keep` (default) or `:prune` to delete the audit row when no
    changes or surviving child transactions occurred inside it.
  - `:prefix` — PostgreSQL schema where Hydronite lives (defaults to `"hydronite"`).
  - `:timeout` — passed to `repo.transact/2` for outermost transactions.
  """
  @spec transact(
          repo :: repo(),
          fun :: (-> {:ok, result} | {:error, reason}),
          opts :: list(transact_option())
        ) ::
          {:ok, result} | {:error, reason}
        when result: term(), reason: term()
  def transact(repo, fun, opts \\ [])
      when is_atom(repo) and is_function(fun, 0) and is_list(opts) do
    prefix = Prefix.require_valid(Keyword.get(opts, :prefix, default_prefix()))
    meta = require_meta(Keyword.get(opts, :meta, %{}))
    empty_policy = require_empty_policy(Keyword.get(opts, :empty, :keep))
    transact_opts = Keyword.take(opts, [:timeout])

    if repo.in_transaction?() do
      run_in_savepoint(repo, prefix, empty_policy, meta, fun)
    else
      repo.transact(
        fn -> run_in_transaction(repo, prefix, empty_policy, meta, fun) end,
        transact_opts
      )
    end
  end

  @doc """
  Shallow-merges `meta` into the currently active innermost audited transaction.

  Use this when outcome metadata (such as counts or derived identifiers) is only
  known after part of the transaction has run. Returns
  `{:error, :no_active_transaction}` when called outside any `transact/3`.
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

  Use this in migrations or test setup when writes should bypass or force
  capturing. Reverts automatically if the enclosing savepoint rolls back.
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
  """
  @spec without_capture(repo :: repo(), fun :: (-> result), opts :: list(prefix_option())) ::
          result
        when result: term()
  def without_capture(repo, fun, opts \\ [])
      when is_atom(repo) and is_function(fun, 0) and is_list(opts) do
    prefix = Prefix.require_valid(Keyword.get(opts, :prefix, default_prefix()))
    setting_key = "#{prefix}.override_mode"

    if repo.in_transaction?() do
      run_without_capture_savepoint(repo, setting_key, fun)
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

  defp run_in_transaction(repo, prefix, empty_policy, meta, fun) do
    with {:ok, previous_id} <- active_transaction_id(repo, prefix),
         {:ok, tx_id} <- insert_transaction(repo, prefix, previous_id, meta),
         :ok <- set_transaction_id(repo, prefix, Integer.to_string(tx_id)),
         {:ok, value} <- run_transact_callback(fun),
         :ok <- maybe_prune_if_empty(repo, prefix, tx_id, empty_policy),
         :ok <- set_transaction_id(repo, prefix, encode_transaction_id(previous_id)) do
      {:ok, value}
    else
      {:error, reason} -> {:error, reason}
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

    with {:ok, previous_id} <- active_transaction_id(repo, prefix),
         :ok <- exec_query(repo, "SAVEPOINT #{savepoint}", []),
         {:ok, tx_id} <-
           insert_transaction_in_savepoint(repo, savepoint, prefix, previous_id, meta),
         :ok <- set_transaction_id_in_savepoint(repo, savepoint, prefix, tx_id) do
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
    with :ok <- maybe_prune_if_empty(repo, prefix, tx_id, empty_policy),
         :ok <- set_transaction_id(repo, prefix, encode_transaction_id(previous_id)),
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

  defp insert_transaction_in_savepoint(repo, savepoint, prefix, previous_id, meta) do
    case insert_transaction(repo, prefix, previous_id, meta) do
      {:ok, tx_id} ->
        {:ok, tx_id}

      {:error, error} ->
        rollback_savepoint(repo, savepoint)
        {:error, error}
    end
  end

  defp set_transaction_id_in_savepoint(repo, savepoint, prefix, tx_id) do
    case set_transaction_id(repo, prefix, Integer.to_string(tx_id)) do
      :ok ->
        :ok

      {:error, error} ->
        rollback_savepoint(repo, savepoint)
        {:error, error}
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

  defp active_transaction_id(repo, prefix) do
    with {:ok, previous_id} when is_integer(previous_id) <-
           current_setting_bigint(repo, "#{prefix}.transaction_id"),
         {:ok, %{rows: [[1]]}} <-
           repo.query(
             """
             SELECT 1
             FROM "#{prefix}".transactions
             WHERE id = $1 AND xact_id = pg_current_xact_id()
             """,
             [previous_id]
           ) do
      {:ok, previous_id}
    else
      {:ok, nil} -> {:ok, nil}
      {:ok, %{rows: []}} -> {:error, :invalid_active_transaction}
      {:error, error} -> {:error, error}
    end
  end

  defp current_setting_bigint(repo, key) do
    case repo.query("SELECT NULLIF(current_setting($1, true), '')::bigint", [key]) do
      {:ok, %{rows: [[value]]}} -> {:ok, value}
      {:error, error} -> {:error, error}
    end
  end

  defp insert_transaction(repo, prefix, parent_id, meta) do
    case repo.query(
           """
           INSERT INTO "#{prefix}".transactions (parent_id, meta)
           VALUES ($1, $2)
           RETURNING id
           """,
           [parent_id, meta]
         ) do
      {:ok, %{rows: [[tx_id]]}} -> {:ok, tx_id}
      {:error, error} -> {:error, error}
    end
  end

  defp set_transaction_id(repo, prefix, value) do
    exec_query(repo, "SELECT set_config($1, $2, true)", ["#{prefix}.transaction_id", value])
  end

  defp encode_transaction_id(nil), do: ""
  defp encode_transaction_id(id), do: Integer.to_string(id)

  defp maybe_prune_if_empty(_repo, _prefix, _tx_id, :keep), do: :ok

  defp maybe_prune_if_empty(repo, prefix, tx_id, :prune) do
    exec_query(
      repo,
      """
      DELETE FROM "#{prefix}".transactions
      WHERE id = $1
        AND NOT EXISTS (SELECT 1 FROM "#{prefix}".changes WHERE transaction_id = $1)
        AND NOT EXISTS (SELECT 1 FROM "#{prefix}".transactions WHERE parent_id = $1)
      """,
      [tx_id]
    )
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
