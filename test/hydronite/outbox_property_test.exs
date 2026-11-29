defmodule Hydronite.OutboxPropertyTest do
  # async: false because TRUNCATE RESTART IDENTITY acquires AccessExclusiveLock
  use Hydronite.DataCase, async: false
  use ExUnitProperties

  alias Hydronite.Outbox
  alias Hydronite.Query
  alias Hydronite.Test.Item
  alias Hydronite.Transaction

  test "process/4 and purge/2 preserve order, exact-once delivery, trees, and watermarks" do
    check all(
            root_specs <-
              StreamData.list_of(StreamData.integer(0..2), min_length: 1, max_length: 8),
            limit <- StreamData.integer(1..5),
            chunk <- StreamData.integer(1..4),
            load_tree <- StreamData.boolean(),
            halt_steps <-
              StreamData.list_of(StreamData.member_of([:cont, :halt_none, :halt_partial]),
                max_length: 6
              ),
            extra_progress <-
              StreamData.list_of(StreamData.integer(0..8), min_length: 0, max_length: 2),
            max_runs: 40
          ) do
      Hydronite.without_capture(TestRepo, fn ->
        TestRepo.query!(
          "TRUNCATE public.items, hydronite.transactions, hydronite.outboxes RESTART IDENTITY CASCADE"
        )
      end)

      TestRepo.query!("INSERT INTO hydronite.outboxes (name) VALUES ('prop_main')")

      expected_roots = Enum.map(root_specs, &create_root_tree/1)
      {:ok, agent} = Agent.start_link(fn -> %{halts: halt_steps, delivered: [], batches: 0} end)

      opts = [committed_only: false, limit: limit, chunk: chunk, tree: load_tree]
      final_outbox = drain_outbox(opts, load_tree, agent)

      delivered = Agent.get(agent, & &1.delivered)
      Agent.stop(agent)

      assert Enum.map(delivered, &elem(&1, 0)) == Enum.map(expected_roots, &elem(&1, 0))

      if load_tree do
        assert delivered == expected_roots
      end

      assert Enum.empty?(TestRepo.all(Query.outbox_queue(final_outbox, committed_only: false)))

      root_count = Enum.count(expected_roots)

      extra_counts =
        extra_progress
        |> Enum.with_index()
        |> Enum.map(fn {progress, idx} ->
          name = "prop_extra_#{idx}"
          TestRepo.query!("INSERT INTO hydronite.outboxes (name) VALUES ($1)", [name])
          clamped = min(progress, root_count)

          if clamped > 0 do
            target_id =
              expected_roots
              |> Enum.at(clamped - 1)
              |> elem(0)

            target_tx = TestRepo.get!(Transaction, target_id, prefix: "hydronite")

            name
            |> Query.outbox()
            |> TestRepo.one!()
            |> Outbox.advance_changeset(target_tx)
            |> TestRepo.update!()
          end

          clamped
        end)

      min_done = Enum.min([root_count | extra_counts])
      assert {:ok, ^min_done} = Hydronite.purge(TestRepo, committed_only: false)

      surviving_root_ids =
        Query.roots()
        |> order_by([transaction: t], asc: t.id)
        |> select([transaction: t], t.id)
        |> TestRepo.all()

      expected_surviving_ids =
        expected_roots
        |> Enum.drop(min_done)
        |> Enum.map(&elem(&1, 0))

      assert surviving_root_ids == expected_surviving_ids

      surviving_parent_ids =
        Query.transactions()
        |> where([transaction: t], not is_nil(t.parent_id))
        |> select([transaction: t], t.parent_id)
        |> TestRepo.all()

      assert Enum.all?(surviving_parent_ids, &(&1 in surviving_root_ids))
    end
  end

  defp create_root_tree(child_count) do
    {:ok, {root_id, child_ids}} =
      Hydronite.transact(
        TestRepo,
        fn ->
          root_tx = TestRepo.one!(Query.current_transaction())
          TestRepo.insert!(%Item{name: "root_#{root_tx.id}"})
          {:ok, {root_tx.id, create_children(child_count)}}
        end,
        meta: %{kind: "root"}
      )

    {root_id, child_ids}
  end

  defp create_children(0), do: []

  defp create_children(child_count) when child_count > 0 do
    Enum.map(1..child_count, &create_child/1)
  end

  defp create_child(idx) do
    {:ok, child_id} =
      Hydronite.transact(
        TestRepo,
        fn ->
          child_tx = TestRepo.one!(Query.current_transaction())
          TestRepo.insert!(%Item{name: "child_#{child_tx.id}_#{idx}"})
          {:ok, child_tx.id}
        end,
        meta: %{kind: "child", idx: idx}
      )

    child_id
  end

  defp drain_outbox(opts, load_tree, agent) do
    result =
      Hydronite.process(TestRepo, "prop_main", opts, fn chunk, _memo ->
        handle_chunk(chunk, load_tree, agent)
      end)

    case result do
      {:ok, outbox} -> outbox
      {:halt, _outbox} -> drain_outbox(opts, load_tree, agent)
    end
  end

  defp handle_chunk(chunk, load_tree, agent) do
    step =
      Agent.get_and_update(agent, fn state ->
        case state.halts do
          [] -> {:cont, state}
          [next | rest] -> {next, %{state | halts: rest}}
        end
      end)

    case step do
      :cont ->
        entries = Enum.map(chunk, &extract_entry(&1, load_tree))

        Agent.update(agent, fn state ->
          %{state | delivered: state.delivered ++ entries, batches: state.batches + 1}
        end)

        {:cont, memo: %{"batches" => Agent.get(agent, & &1.batches)}}

      :halt_none ->
        :halt

      :halt_partial ->
        [first | _rest] = chunk
        entry = extract_entry(first, load_tree)

        Agent.update(agent, fn state ->
          %{state | delivered: state.delivered ++ [entry]}
        end)

        {:halt, last_transaction: first, memo: %{"partial" => first.id}}
    end
  end

  defp extract_entry(tx, false), do: {tx.id, []}
  defp extract_entry(tx, true), do: {tx.id, Enum.map(tx.children, & &1.id)}
end
