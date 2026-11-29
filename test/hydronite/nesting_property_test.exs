defmodule Hydronite.NestingPropertyTest do
  # async: false because TRUNCATE RESTART IDENTITY acquires AccessExclusiveLock
  use Hydronite.DataCase, async: false
  use ExUnitProperties

  alias Hydronite.Query
  alias Hydronite.Test.Item

  defp action_gen(max_depth) do
    base_actions = [
      StreamData.constant(:insert),
      StreamData.constant(:update),
      StreamData.constant(:noop_update),
      StreamData.constant(:without_capture),
      StreamData.constant(:delete),
      StreamData.tuple({StreamData.constant(:put_meta), StreamData.integer(1..50)})
    ]

    leaf_list = StreamData.list_of(StreamData.one_of(base_actions), min_length: 0, max_length: 4)

    if max_depth <= 0 do
      leaf_list
    else
      nested =
        StreamData.fixed_map(%{
          tag: StreamData.integer(1..1_000),
          empty: StreamData.member_of([:keep, :prune]),
          savepoint: StreamData.member_of([false, true]),
          outcome: StreamData.frequency([{5, :commit}, {2, :rollback}, {1, :raise}]),
          steps: action_gen(max_depth - 1)
        })

      StreamData.list_of(
        StreamData.frequency([{3, StreamData.one_of(base_actions)}, {2, nested}]),
        min_length: 0,
        max_length: 4
      )
    end
  end

  test "random trees of nested transactions, mutations, and rollbacks match the reference model" do
    check all(
            root_empty <- StreamData.member_of([:keep, :prune]),
            steps <- action_gen(3),
            max_runs: 60
          ) do
      Hydronite.without_capture(TestRepo, fn ->
        TestRepo.query!("TRUNCATE public.items, hydronite.transactions RESTART IDENTITY CASCADE")
      end)

      model = %{
        next_item_id: 1,
        next_seq: 1,
        items: %{},
        next_tx_id: 1,
        transactions: %{},
        changes: []
      }

      root_spec = %{tag: 0, empty: root_empty, savepoint: false, outcome: :commit, steps: steps}

      {:ok, model} = run_both(root_spec, nil, nil, 0, model)

      persisted_txs =
        Query.transactions(preload: true)
        |> order_by([transaction: t], asc: t.id)
        |> TestRepo.all()

      expected_txs =
        model.transactions
        |> Map.values()
        |> Enum.sort_by(& &1.id)

      assert Enum.map(persisted_txs, &{&1.id, &1.parent_id, &1.root_id, &1.depth, &1.meta}) ==
               Enum.map(expected_txs, &{&1.id, &1.parent_id, &1.root_id, &1.depth, &1.meta})

      persisted_changes =
        from(c in Hydronite.Change, prefix: "hydronite", as: :change)
        |> order_by([change: c], asc: c.id)
        |> TestRepo.all()
        |> Enum.map(&{&1.transaction_id, &1.op, &1.data["name"]})

      assert persisted_changes == model.changes

      persisted_items =
        from(i in Item, as: :item)
        |> order_by([item: i], asc: i.id)
        |> TestRepo.all()
        |> Map.new(&{&1.id, &1.name})

      assert persisted_items == model.items

      roots = TestRepo.all(Query.roots())

      trees =
        roots
        |> Enum.map(& &1.id)
        |> Query.tree(preload: true)
        |> TestRepo.all()
        |> Query.nest()

      assert flatten_tree_ids(trees) == Enum.map(expected_txs, & &1.id)
    end
  end

  defp flatten_tree_ids(nodes) do
    Enum.flat_map(nodes, fn node ->
      [node.id | flatten_tree_ids(node.children)]
    end)
  end

  defp run_both(
         %{tag: _, empty: _, outcome: _, steps: _} = spec,
         parent_id,
         root_id,
         depth,
         model
       ) do
    %{tag: tag, empty: empty, steps: steps} = spec
    tx_id = model.next_tx_id
    actual_root_id = root_id || tx_id

    tx_entry = %{
      id: tx_id,
      parent_id: parent_id,
      root_id: actual_root_id,
      depth: depth,
      meta: %{"tag" => tag}
    }

    snapshot = model

    tx_model = %{
      model
      | next_tx_id: tx_id + 1,
        transactions: Map.put(model.transactions, tx_id, tx_entry)
    }

    result =
      execute_tx_spec(steps, tx_id, actual_root_id, depth, tx_model, spec)

    apply_outcome(result, tx_id, empty, snapshot)
  end

  defp execute_tx_spec(steps, tx_id, actual_root_id, depth, tx_model, %{outcome: :raise} = spec) do
    assert_raise RuntimeError, "property_abort", fn ->
      Hydronite.transact(
        TestRepo,
        fn ->
          _final = run_steps(steps, tx_id, actual_root_id, depth + 1, tx_model)
          # credo:disable-for-next-line Bylaw.Credo.Check.Elixir.NoRaise
          raise "property_abort"
        end,
        meta: %{tag: spec.tag},
        empty: spec.empty,
        savepoint: true
      )
    end

    {:error, {:abort, tx_model}}
  end

  defp execute_tx_spec(steps, tx_id, actual_root_id, depth, tx_model, spec) do
    use_savepoint =
      if spec.outcome == :rollback do
        true
      else
        spec.savepoint
      end

    Hydronite.transact(
      TestRepo,
      fn ->
        final_model = run_steps(steps, tx_id, actual_root_id, depth + 1, tx_model)

        if spec.outcome == :commit do
          {:ok, final_model}
        else
          {:error, {:abort, final_model}}
        end
      end,
      meta: %{tag: spec.tag},
      empty: spec.empty,
      savepoint: use_savepoint
    )
  end

  defp apply_outcome({:ok, final_model}, tx_id, :prune, _snapshot) do
    has_changes = Enum.any?(final_model.changes, fn {tid, _op, _name} -> tid == tx_id end)

    has_children =
      Enum.any?(final_model.transactions, fn {_id, tx} -> tx.parent_id == tx_id end)

    updated =
      if has_changes or has_children do
        final_model
      else
        %{final_model | transactions: Map.delete(final_model.transactions, tx_id)}
      end

    {:ok, updated}
  end

  defp apply_outcome({:ok, final_model}, _tx_id, :keep, _snapshot) do
    {:ok, final_model}
  end

  defp apply_outcome({:error, {:abort, _ignored_model}}, _tx_id, _empty, snapshot) do
    actual_next_item_id =
      case TestRepo.query!("SELECT COALESCE(MAX(id), 0) + 1 FROM public.items").rows do
        [[next_id]] -> next_id
      end

    actual_next_tx_id =
      case TestRepo.query!(
             "SELECT last_value + CASE WHEN is_called THEN 1 ELSE 0 END FROM hydronite.transactions_id_seq"
           ).rows do
        [[next_tx]] -> next_tx
      end

    rolled_back = %{
      snapshot
      | next_item_id: max(snapshot.next_item_id, actual_next_item_id),
        next_tx_id: max(snapshot.next_tx_id, actual_next_tx_id)
    }

    {:ok, rolled_back}
  end

  defp run_steps([], _tx_id, _root_id, _depth, model), do: model

  defp run_steps([step | rest], tx_id, root_id, depth, model) do
    updated_model = apply_step(step, tx_id, root_id, depth, model)
    run_steps(rest, tx_id, root_id, depth, updated_model)
  end

  defp apply_step(:insert, tx_id, _root_id, _depth, model) do
    name = "item_#{model.next_item_id}"
    item = TestRepo.insert!(%Item{name: name, count: 1})

    %{
      model
      | next_item_id: max(model.next_item_id, item.id + 1),
        items: Map.put(model.items, item.id, name),
        changes: model.changes ++ [{tx_id, :insert, name}]
    }
  end

  defp apply_step(:without_capture, _tx_id, _root_id, _depth, model) do
    name = "uncaptured_#{model.next_item_id}"

    item =
      Hydronite.without_capture(TestRepo, fn ->
        TestRepo.insert!(%Item{name: name, count: 1})
      end)

    %{
      model
      | next_item_id: max(model.next_item_id, item.id + 1),
        items: Map.put(model.items, item.id, name)
    }
  end

  defp apply_step(:noop_update, _tx_id, _root_id, _depth, model) do
    case Map.keys(model.items) do
      [] ->
        model

      keys ->
        id = Enum.min(keys)
        current_name = Map.fetch!(model.items, id)

        from(i in Item, as: :item)
        |> where([item: i], i.id == ^id)
        |> TestRepo.update_all(set: [name: current_name])

        model
    end
  end

  defp apply_step(:update, tx_id, _root_id, _depth, model) do
    case Map.keys(model.items) do
      [] ->
        model

      keys ->
        id = Enum.max(keys)
        new_name = "upd_#{tx_id}_#{id}_#{model.next_seq}"
        item = TestRepo.get!(Item, id)
        changeset = Ecto.Changeset.change(item, name: new_name)
        TestRepo.update!(changeset)

        %{
          model
          | next_seq: model.next_seq + 1,
            items: Map.put(model.items, id, new_name),
            changes: model.changes ++ [{tx_id, :update, new_name}]
        }
    end
  end

  defp apply_step(:delete, tx_id, _root_id, _depth, model) do
    case Map.keys(model.items) do
      [] ->
        model

      keys ->
        id = Enum.min(keys)
        old_name = Map.fetch!(model.items, id)
        item = TestRepo.get!(Item, id)
        TestRepo.delete!(item)

        %{
          model
          | items: Map.delete(model.items, id),
            changes: model.changes ++ [{tx_id, :delete, old_name}]
        }
    end
  end

  defp apply_step({:put_meta, n}, tx_id, _root_id, _depth, model) do
    {:ok, _updated} = Hydronite.put_meta(TestRepo, %{extra: n})

    update_in(model, [:transactions, tx_id, :meta], fn meta ->
      Map.put(meta, "extra", n)
    end)
  end

  defp apply_step(%{steps: _} = nested_spec, tx_id, root_id, depth, model) do
    {:ok, next_model} = run_both(nested_spec, tx_id, root_id, depth, model)
    next_model
  end
end
