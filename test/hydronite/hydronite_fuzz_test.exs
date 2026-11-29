defmodule Hydronite.HydroniteFuzzTest do
  use ExUnit.Case, async: true
  use ExFuzz

  alias Hydronite.Prefix
  alias Hydronite.Query
  alias Hydronite.Transaction

  @prefix_seeds [
    "hydronite",
    "a",
    "_",
    "hydronite_123",
    "",
    "BadPrefix",
    "123abc",
    "foo; DROP TABLE",
    "foo.bar",
    String.duplicate("a", 63),
    String.duplicate("a", 64)
  ]

  @nest_seeds [
    <<>>,
    <<1, 0, 2, 1, 3, 1, 4, 2>>,
    <<1, 0, 2, 99, 3, 2, 4, 0>>
  ]

  fuzz "Prefix.validate/1 never raises and accepts only safe 1..63 byte lowercase SQL identifiers",
       data <- binary(),
       seeds: @prefix_seeds do
    case Prefix.validate(data) do
      {:ok, valid} ->
        assert valid == data
        assert byte_size(valid) in 1..63
        assert valid =~ ~r/^[a-z_][a-z0-9_]*$/

      {:error, :invalid_identifier} ->
        refute byte_size(data) in 1..63 and data =~ ~r/^[a-z_][a-z0-9_]*$/
    end
  end

  fuzz "Prefix.validate_ident/1 handles arbitrary binary inputs safely",
       data <- binary(),
       seeds: @prefix_seeds do
    assert Prefix.validate_ident(data) == Prefix.validate(data)
  end

  fuzz "Query.nest/1 never raises and preserves node count, parent links, and id ordering",
       data <- binary(),
       seeds: @nest_seeds do
    txs = decode_acyclic_transactions(data)
    trees = Query.nest(txs)

    flattened = flatten_trees(trees)
    assert Enum.count(flattened) == Enum.count(txs)
    assert Enum.sort(Enum.map(flattened, & &1.id)) == Enum.sort(Enum.map(txs, & &1.id))
    assert_tree_invariants(trees)
  end

  fuzz "Query.nest/1 terminates cleanly on arbitrary cyclic or self-referential parent links",
       data <- binary(),
       seeds: @nest_seeds do
    txs = decode_cyclic_transactions(data)
    trees = Query.nest(txs)

    flattened = flatten_trees(trees)
    ids = Enum.map(flattened, & &1.id)
    assert Enum.count(ids) == Enum.count(Enum.uniq(ids))
    assert Enum.all?(flattened, &is_list(&1.children))
  end

  defp decode_cyclic_transactions(data) do
    pairs = for <<a, b <- data>>, do: {a, b}
    total = max(Enum.count(pairs), 1)

    pairs
    |> Enum.with_index(1)
    |> Enum.map(fn {{_a, b}, id} ->
      parent_id =
        if rem(b, 5) == 0 do
          nil
        else
          rem(b, total) + 1
        end

      %Transaction{id: id, parent_id: parent_id, meta: %{}}
    end)
  end

  defp decode_acyclic_transactions(data) do
    pairs = for <<a, b <- data>>, do: {a, b}

    pairs
    |> Enum.with_index(1)
    |> Enum.map(fn {{_a, b}, id} ->
      parent_id =
        if id == 1 or rem(b, 4) == 0 do
          nil
        else
          rem(b, id - 1) + 1
        end

      %Transaction{id: id, parent_id: parent_id, meta: %{}}
    end)
    |> Enum.reverse()
  end

  defp flatten_trees(nodes) do
    Enum.flat_map(nodes, fn node ->
      [node | flatten_trees(node.children)]
    end)
  end

  defp assert_tree_invariants(nodes) do
    ids = Enum.map(nodes, & &1.id)
    assert ids == Enum.sort(ids)

    Enum.each(nodes, fn node ->
      Enum.each(node.children, fn child ->
        assert child.parent_id == node.id
      end)

      assert_tree_invariants(node.children)
    end)
  end
end
