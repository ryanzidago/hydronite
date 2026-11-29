defmodule Hydronite.Change do
  @moduledoc """
  One row-level `INSERT`, `UPDATE`, or `DELETE` captured by a PostgreSQL trigger.

  Always belongs to the exact innermost `Hydronite.Transaction` active when the
  statement ran. On `UPDATE`, `changed` lists the modified column names and
  `changed_from` holds their previous values (when enabled for the table, which
  is the default).
  """

  use Hydronite.Schema

  alias Hydronite.Transaction

  @encodable_columns [
    :id,
    :transaction_id,
    :op,
    :table_prefix,
    :table_name,
    :table_pk,
    :data,
    :changed,
    :changed_from
  ]

  if Code.ensure_loaded?(JSON) do
    @derive {JSON.Encoder, only: @encodable_columns}
  end

  if Code.ensure_loaded?(Jason.Encoder) do
    @derive {Jason.Encoder, only: @encodable_columns}
  end

  @type op :: :insert | :update | :delete

  @typedoc """
  A captured row mutation.

  Invariants:
  - `data` holds the new row on `:insert` and `:update`, and the old row on `:delete`.
  - `excluded_columns` never appear in `data`, `changed`, or `changed_from`.
  - `filtered_columns` appear as `"[FILTERED]"` in `data` and `changed_from`.
  - Updates that touch only excluded columns or change no values produce no row.
  """
  @type t :: %__MODULE__{
          id: pos_integer() | nil,
          transaction_id: Transaction.id() | nil,
          xact_id: pos_integer() | nil,
          op: op() | nil,
          table_prefix: String.t() | nil,
          table_name: String.t() | nil,
          table_pk: list(String.t()) | nil,
          data: %{optional(String.t()) => term()} | nil,
          changed: list(String.t()),
          changed_from: %{optional(String.t()) => term()} | nil,
          transaction: Ecto.Association.NotLoaded.t() | Transaction.t()
        }

  schema "changes" do
    field(:transaction_id, :integer)
    field(:xact_id, :integer)
    field(:op, Ecto.Enum, values: [:insert, :update, :delete])
    field(:table_prefix, :string)
    field(:table_name, :string)
    field(:table_pk, {:array, :string})
    field(:data, :map)
    field(:changed, {:array, :string}, default: [])
    field(:changed_from, :map)

    belongs_to(:transaction, Transaction, define_field: false, foreign_key: :transaction_id)
  end
end
