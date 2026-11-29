defmodule Hydronite.Outbox do
  @moduledoc """
  Tracks the committed watermark processed by a named downstream consumer.

  ## Why a composite (last_xact_id, last_transaction_id) cursor on roots

  Outboxes advance in `(last_xact_id, last_transaction_id)` order over top-level
  (`parent_id IS NULL`) `Hydronite.Transaction` rows, paired with
  `Hydronite.Query.outbox_queue/2` and `Hydronite.Query.outbox_done/1`.

  A single `last_transaction_id` cursor breaks in two ways under nesting and
  PostgreSQL concurrency: two roots written inside one PostgreSQL transaction
  share `xact_id`, and an out-of-order lower `id` can commit after a higher `id`
  has already been polled. Tracking `(last_xact_id, last_transaction_id)` on
  root rows preserves exact batch limits (`limit`) without ever skipping a root
  or splitting a parent transaction from its nested children.
  """

  use Hydronite.Schema

  import Ecto.Changeset

  alias Hydronite.Transaction

  @primary_key false

  @typedoc "Unique consumer name identifying an outbox cursor."
  @type name :: String.t()

  @typedoc "Arbitrary JSON-serialisable consumer state stored alongside the cursor."
  @type memo :: %{optional(String.t()) => term()}

  @typedoc "A persisted outbox cursor row."
  @type t :: %__MODULE__{
          name: name() | nil,
          last_xact_id: non_neg_integer(),
          last_transaction_id: non_neg_integer(),
          memo: memo(),
          inserted_at: DateTime.t() | nil,
          updated_at: DateTime.t() | nil
        }

  schema "outboxes" do
    field(:name, :string, primary_key: true)
    field(:last_xact_id, :integer, default: 0)
    field(:last_transaction_id, :integer, default: 0)
    field(:memo, :map, default: %{})

    timestamps()
  end

  @doc """
  Builds an update changeset for an outbox cursor and memo.

      iex> outbox = %Hydronite.Outbox{name: "webhooks", last_xact_id: 0, last_transaction_id: 0, memo: %{}}
      iex> Hydronite.Outbox.changeset(outbox, %{last_xact_id: 42, last_transaction_id: 7, memo: %{"k" => 1}}).valid?
      true

      iex> outbox = %Hydronite.Outbox{name: "webhooks", last_xact_id: 0, last_transaction_id: 0, memo: %{}}
      iex> Hydronite.Outbox.changeset(outbox, %{last_xact_id: -1}).valid?
      false

      iex> outbox = %Hydronite.Outbox{name: "webhooks", last_xact_id: 0, last_transaction_id: 0, memo: %{}}
      iex> Hydronite.Outbox.changeset(outbox, %{memo: nil}).valid?
      false
  """
  @spec changeset(outbox :: t(), params :: %{optional(atom() | String.t()) => term()}) ::
          Ecto.Changeset.t()
  def changeset(outbox, params) when is_struct(outbox, __MODULE__) and is_map(params) do
    outbox
    |> cast(params, [:last_xact_id, :last_transaction_id, :memo])
    |> validate_required([:last_xact_id, :last_transaction_id, :memo])
    |> validate_number(:last_xact_id, greater_than_or_equal_to: 0)
    |> validate_number(:last_transaction_id, greater_than_or_equal_to: 0)
  end

  @doc """
  Advances `outbox` to the watermark of `transaction` or the last transaction in a
  non-empty list, optionally updating `memo`.

      iex> outbox = %Hydronite.Outbox{name: "webhooks", last_xact_id: 0, last_transaction_id: 0, memo: %{}}
      iex> t1 = %Hydronite.Transaction{id: 101, xact_id: 84_219}
      iex> t2 = %Hydronite.Transaction{id: 105, xact_id: 84_220}
      iex> cs = Hydronite.Outbox.advance_changeset(outbox, [t1, t2], %{"batch" => 1})
      iex> {
      ...>   Ecto.Changeset.get_change(cs, :last_xact_id),
      ...>   Ecto.Changeset.get_change(cs, :last_transaction_id),
      ...>   Ecto.Changeset.get_change(cs, :memo)
      ...> }
      {84_220, 105, %{"batch" => 1}}
  """
  @spec advance_changeset(
          outbox :: t(),
          transaction_or_list :: Transaction.t() | nonempty_list(Transaction.t()),
          memo :: memo() | nil
        ) :: Ecto.Changeset.t()
  def advance_changeset(outbox, transaction_or_list, memo \\ nil)
      when is_struct(outbox, __MODULE__) do
    case transaction_or_list do
      %Transaction{} = transaction ->
        params =
          %{last_xact_id: transaction.xact_id, last_transaction_id: transaction.id}
          |> maybe_put_memo(memo)

        changeset(outbox, params)

      [_ | _] = transactions ->
        advance_changeset(outbox, List.last(transactions), memo)
    end
  end

  defp maybe_put_memo(params, nil), do: params
  defp maybe_put_memo(params, memo) when is_map(memo), do: Map.put(params, :memo, memo)
end
