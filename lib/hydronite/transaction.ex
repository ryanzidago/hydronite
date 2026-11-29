defmodule Hydronite.Transaction do
  @moduledoc """
  One recorded audited transaction.

  Represents either a top-level audited transaction (`parent_id == nil`,
  `root_id == id`, `depth == 0`) or a nested audited transaction inside it. All
  audited transactions committed within the same PostgreSQL transaction share
  `xact_id`.

  Encodes `[:id, :parent_id, :root_id, :depth, :meta, :inserted_at]` with
  `JSON.Encoder` and `Jason.Encoder` so structs can be serialised safely whether
  or not associations are preloaded.

  Host applications may add columns (such as `organisation_id`) and row-level
  security policies to the underlying `transactions` table without modifying
  this schema.
  """

  use Hydronite.Schema

  alias Hydronite.Change

  @encodable_columns [:id, :parent_id, :root_id, :depth, :meta, :inserted_at]

  if Code.ensure_loaded?(JSON) do
    @derive {JSON.Encoder, only: @encodable_columns}
  end

  if Code.ensure_loaded?(Jason.Encoder) do
    @derive {Jason.Encoder, only: @encodable_columns}
  end

  @typedoc "Unique identifier of an audited transaction."
  @type id :: pos_integer()

  @typedoc """
  A persisted audited transaction.

  Invariants:
  - `parent_id` is `nil` if and only if `depth == 0` and `root_id == id`.
  - Every `Change` in `changes` occurred while this transaction was the
    innermost active transaction.
  - `children` holds direct child transactions when assembled via
    `Hydronite.Query.nest/1`.
  """
  @type t :: %__MODULE__{
          id: id() | nil,
          parent_id: id() | nil,
          root_id: id() | nil,
          depth: non_neg_integer() | nil,
          xact_id: pos_integer() | nil,
          meta: %{optional(String.t()) => term()},
          inserted_at: DateTime.t() | nil,
          parent: Ecto.Association.NotLoaded.t() | t() | nil,
          root: Ecto.Association.NotLoaded.t() | t() | nil,
          children: Ecto.Association.NotLoaded.t() | list(t()),
          changes: Ecto.Association.NotLoaded.t() | list(Change.t())
        }

  schema "transactions" do
    field(:parent_id, :integer)
    field(:root_id, :integer)
    field(:depth, :integer)
    field(:xact_id, :integer)
    field(:meta, :map, default: %{})

    timestamps(updated_at: false)

    belongs_to(:parent, __MODULE__, define_field: false, foreign_key: :parent_id)
    belongs_to(:root, __MODULE__, define_field: false, foreign_key: :root_id)
    has_many(:children, __MODULE__, foreign_key: :parent_id)
    has_many(:changes, Change, foreign_key: :transaction_id)
  end
end
