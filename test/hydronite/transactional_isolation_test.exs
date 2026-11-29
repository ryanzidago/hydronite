defmodule Hydronite.TransactionalIsolationTest do
  # async: false because it commits real transactions outside the SQL sandbox
  use Hydronite.DataCase, async: false, sandbox: false

  import ExUnit.CaptureLog

  alias Hydronite.Outbox
  alias Hydronite.Query
  alias Hydronite.Test.Item

  test "rolls back committed inner transactions when the outer transaction later returns {:error, reason}" do
    {:error, :outer_abort} =
      Hydronite.transact(
        TestRepo,
        fn ->
          TestRepo.insert!(%Item{name: "outer_item"})

          {:ok, :inner_ok} =
            Hydronite.transact(
              TestRepo,
              fn ->
                TestRepo.insert!(%Item{name: "inner_item"})
                {:ok, :inner_ok}
              end,
              meta: %{step: "inner"}
            )

          {:error, :outer_abort}
        end,
        meta: %{step: "outer"}
      )

    assert Enum.empty?(TestRepo.all(Query.transactions()))
    assert Enum.empty?(TestRepo.all(from(i in Item, as: :item)))
  end

  test "rolls back committed inner transactions when a plain outer Repo.transact returns {:error, reason}" do
    {:error, :outer_abort} =
      TestRepo.transact(fn ->
        {:ok, _item} =
          Hydronite.transact(
            TestRepo,
            fn -> {:ok, TestRepo.insert!(%Item{name: "aborted"})} end,
            meta: %{step: "inner_under_plain_tx"}
          )

        {:error, :outer_abort}
      end)

    assert Enum.empty?(TestRepo.all(Query.transactions()))
    assert Enum.empty?(TestRepo.all(from(i in Item, as: :item)))
  end

  test "concurrent nested transactions on separate connections isolate xact_ids and change attribution" do
    coordinator = self()

    worker = fn tag ->
      Hydronite.transact(
        TestRepo,
        fn ->
          TestRepo.insert!(%Item{name: "#{tag}_outer_before"})
          send(coordinator, {:outer_entered, tag, self()})

          receive do
            :proceed_inner -> :ok
          end

          {:ok, :ok} =
            Hydronite.transact(
              TestRepo,
              fn ->
                TestRepo.insert!(%Item{name: "#{tag}_inner"})
                {:ok, :ok}
              end,
              meta: %{worker: tag, phase: "inner"}
            )

          TestRepo.insert!(%Item{name: "#{tag}_outer_after"})
          {:ok, tag}
        end,
        meta: %{worker: tag, phase: "outer"}
      )
    end

    task_a = Task.async(fn -> worker.("a") end)
    task_b = Task.async(fn -> worker.("b") end)

    pid_a =
      receive do
        {:outer_entered, "a", pid} -> pid
      end

    pid_b =
      receive do
        {:outer_entered, "b", pid} -> pid
      end

    send(pid_a, :proceed_inner)
    send(pid_b, :proceed_inner)

    assert {:ok, "a"} = Task.await(task_a)
    assert {:ok, "b"} = Task.await(task_b)

    roots =
      Query.roots()
      |> order_by([transaction: t], asc: t.id)
      |> TestRepo.all()

    trees =
      roots
      |> Enum.map(& &1.id)
      |> Query.tree(preload: true)
      |> TestRepo.all()
      |> Query.nest()

    assert Enum.count(trees) == 2

    tree_by_worker = Map.new(trees, &{&1.meta["worker"], &1})
    tree_a = Map.fetch!(tree_by_worker, "a")
    tree_b = Map.fetch!(tree_by_worker, "b")

    refute tree_a.xact_id == tree_b.xact_id
    assert Enum.map(tree_a.changes, & &1.data["name"]) == ["a_outer_before", "a_outer_after"]
    assert Enum.map(tree_b.changes, & &1.data["name"]) == ["b_outer_before", "b_outer_after"]

    assert [inner_a] = tree_a.children
    assert [inner_b] = tree_b.children
    assert inner_a.xact_id == tree_a.xact_id
    assert inner_b.xact_id == tree_b.xact_id
    assert Enum.map(inner_a.changes, & &1.data["name"]) == ["a_inner"]
    assert Enum.map(inner_b.changes, & &1.data["name"]) == ["b_inner"]
  end

  test "rejects writes when the active transaction setting points to a row from another database transaction" do
    {:ok, _item} =
      Hydronite.transact(
        TestRepo,
        fn -> {:ok, TestRepo.insert!(%Item{name: "first"})} end,
        meta: %{step: "committed_tx"}
      )

    [committed_tx] = TestRepo.all(Query.transactions())

    error =
      assert_raise Postgrex.Error, fn ->
        TestRepo.transact(fn ->
          TestRepo.query!("SELECT set_config('hydronite.transaction_id', $1, true)", [
            Integer.to_string(committed_tx.id)
          ])

          {:ok, TestRepo.insert!(%Item{name: "forged"})}
        end)
      end

    assert Exception.message(error) =~ "invalid or stale transaction"

    {:error, :invalid_active_transaction} =
      TestRepo.transact(fn ->
        TestRepo.query!("SELECT set_config('hydronite.transaction_id', $1, true)", [
          Integer.to_string(committed_tx.id)
        ])

        Hydronite.transact(
          TestRepo,
          fn -> {:ok, :unreachable} end,
          meta: %{step: "nested_on_stale"}
        )
      end)
  end

  test "put_meta/3 returns {:error, :no_active_transaction} when setting points to a stale transaction" do
    {:ok, _item} =
      Hydronite.transact(
        TestRepo,
        fn -> {:ok, TestRepo.insert!(%Item{name: "first"})} end,
        meta: %{step: "committed_tx"}
      )

    [committed_tx] = TestRepo.all(Query.transactions())

    {:ok, result} =
      TestRepo.transact(fn ->
        TestRepo.query!("SELECT set_config('hydronite.transaction_id', $1, true)", [
          Integer.to_string(committed_tx.id)
        ])

        {:ok, Hydronite.put_meta(TestRepo, %{tamper: true})}
      end)

    assert result == {:error, :no_active_transaction}
  end

  test "without_capture/3 works outside any enclosing transaction and restores capture" do
    inserted =
      Hydronite.without_capture(TestRepo, fn ->
        TestRepo.insert!(%Item{name: "top_level_untracked"})
      end)

    assert inserted.name == "top_level_untracked"
    assert Enum.empty?(TestRepo.all(Query.transactions()))

    assert_raise Postgrex.Error, fn ->
      TestRepo.insert!(%Item{name: "must_be_enforced"})
    end
  end

  test "12 concurrent mixed commit and abort workers isolate trees, xact_ids, and rollbacks" do
    worker = fn idx ->
      if rem(idx, 4) == 0 do
        {:error, {:aborted_worker, idx}} =
          Hydronite.transact(
            TestRepo,
            fn ->
              TestRepo.insert!(%Item{name: "w#{idx}_leaked_outer"})

              Hydronite.transact(
                TestRepo,
                fn ->
                  TestRepo.insert!(%Item{name: "w#{idx}_leaked_inner"})
                  Hydronite.put_meta(TestRepo, %{aborted: true})
                  {:ok, :inner_ok}
                end,
                meta: %{worker: idx, step: "inner"}
              )

              {:error, {:aborted_worker, idx}}
            end,
            meta: %{worker: idx, step: "outer"}
          )

        {:aborted, idx}
      else
        {:ok, :committed} =
          Hydronite.transact(
            TestRepo,
            fn ->
              TestRepo.insert!(%Item{name: "w#{idx}_outer"})

              Hydronite.transact(
                TestRepo,
                fn -> {:ok, :pruned} end,
                meta: %{worker: idx, step: "pruned"},
                empty: :prune
              )

              {:error, :inner_fail} =
                Hydronite.transact(
                  TestRepo,
                  fn ->
                    TestRepo.insert!(%Item{name: "w#{idx}_inner_rolled_back"})
                    {:error, :inner_fail}
                  end,
                  meta: %{worker: idx, step: "inner_abort"},
                  savepoint: true
                )

              Hydronite.transact(
                TestRepo,
                fn ->
                  TestRepo.insert!(%Item{name: "w#{idx}_inner_ok"})
                  {:ok, :done}
                end,
                meta: %{worker: idx, step: "inner_commit"}
              )

              Hydronite.put_meta(TestRepo, %{finished: true})
              {:ok, :committed}
            end,
            meta: %{worker: idx, step: "outer"}
          )

        {:committed, idx}
      end
    end

    outcomes =
      1..12
      |> Enum.map(&Task.async(fn -> worker.(&1) end))
      |> Task.await_many(30_000)

    committed_ids = for {:committed, idx} <- outcomes, do: idx
    assert Enum.count(committed_ids) == 9

    roots =
      Query.roots()
      |> order_by([transaction: t], asc: t.id)
      |> TestRepo.all()

    trees =
      roots
      |> Enum.map(& &1.id)
      |> Query.tree(preload: true)
      |> TestRepo.all()
      |> Query.nest()

    assert Enum.count(trees) == 9
    assert Enum.count(Enum.uniq(Enum.map(trees, & &1.xact_id))) == 9

    Enum.each(trees, fn tree ->
      idx = tree.meta["worker"]
      refute rem(idx, 4) == 0
      assert tree.meta["finished"] == true
      assert Enum.map(tree.changes, & &1.data["name"]) == ["w#{idx}_outer"]
      assert [inner] = tree.children
      assert inner.xact_id == tree.xact_id
      assert Enum.map(inner.changes, & &1.data["name"]) == ["w#{idx}_inner_ok"]
    end)

    persisted_names =
      from(i in Item, as: :item)
      |> select([item: i], i.name)
      |> TestRepo.all()

    refute Enum.any?(persisted_names, &String.contains?(&1, "leaked"))
    refute Enum.any?(persisted_names, &String.contains?(&1, "rolled_back"))
    assert Enum.count(persisted_names) == 18
  end

  test "outermost transact/3 rolls back and raises ArgumentError on invalid return value" do
    assert_raise ArgumentError, ~r/expected to return \{:ok, _\} or \{:error, _\}/, fn ->
      Hydronite.transact(
        TestRepo,
        fn ->
          TestRepo.insert!(%Item{name: "bad_outer_return"})
          :not_a_tuple
        end,
        meta: %{step: "bad_outer"}
      )
    end

    assert Enum.empty?(TestRepo.all(Query.transactions()))
    assert Enum.empty?(TestRepo.all(from(i in Item, as: :item)))
  end

  test "70 deeply nested, 70 sibling, and 70 without_capture calls allocate zero subtransactions" do
    {:ok, {subxact_count, overflowed?}} =
      Hydronite.transact(
        TestRepo,
        fn ->
          {:ok, :deep_ok} = nest_without_savepoint(70)

          Enum.each(1..70, fn idx ->
            Hydronite.transact(
              TestRepo,
              fn ->
                if rem(idx, 2) == 0 do
                  TestRepo.insert!(%Item{name: "sib_#{idx}"})
                end

                {:ok, idx}
              end,
              meta: %{sib: idx},
              empty: :prune
            )

            Hydronite.without_capture(TestRepo, fn ->
              TestRepo.insert!(%Item{name: "uncaptured_#{idx}"})
            end)
          end)

          %{rows: [[count, overflow]]} =
            TestRepo.query!(
              """
              SELECT s.subxact_count, s.subxact_overflowed
              FROM pg_stat_get_backend_idset() AS beid,
                   LATERAL pg_stat_get_backend_subxact(beid) AS s
              WHERE pg_stat_get_backend_pid(beid) = pg_backend_pid()
              """,
              []
            )

          {:ok, {count, overflow}}
        end,
        meta: %{action: "bulk_no_savepoint"}
      )

    assert subxact_count == 0
    assert overflowed? == false
    assert TestRepo.aggregate(Item, :count) == 106
  end

  defp nest_without_savepoint(0) do
    TestRepo.insert!(%Item{name: "deep_leaf"})
    {:ok, :deep_ok}
  end

  defp nest_without_savepoint(remaining) when remaining > 0 do
    Hydronite.transact(
      TestRepo,
      fn -> nest_without_savepoint(remaining - 1) end,
      meta: %{depth: remaining},
      empty: :prune
    )
  end

  test "default savepoint: false taints the enclosing transaction and rolls back on nested error" do
    log =
      capture_log(fn ->
        {:error, %DBConnection.ConnectionError{message: "transaction rolling back"}} =
          Hydronite.transact(
            TestRepo,
            fn ->
              TestRepo.insert!(%Item{name: "outer_before_error"})

              {:error, :nested_abort} =
                Hydronite.transact(
                  TestRepo,
                  fn ->
                    TestRepo.insert!(%Item{name: "nested_wrote"})
                    {:error, :nested_abort}
                  end,
                  meta: %{step: "nested"}
                )

              {:ok, :ignored_by_db_connection}
            end,
            meta: %{step: "outer"}
          )

        assert_raise DBConnection.ConnectionError, ~r/transaction rolling back/, fn ->
          Hydronite.transact(
            TestRepo,
            fn ->
              Hydronite.transact(TestRepo, fn -> {:error, :nested_abort} end)
              TestRepo.insert!(%Item{name: "unreachable"})
              {:ok, :unreachable}
            end,
            meta: %{step: "outer_fail_on_write"}
          )
        end

        assert Enum.empty?(TestRepo.all(Query.transactions()))
        assert Enum.empty?(TestRepo.all(from(i in Item, as: :item)))
      end)

    assert log =~ "transaction rolling back"
  end

  test "outbox_queue blocks behind open lower-xact transactions and releases full trees once committed" do
    TestRepo.query!("INSERT INTO hydronite.outboxes (name) VALUES ('concurrent_worker')")
    coordinator = self()

    slow_task =
      Task.async(fn ->
        Hydronite.transact(
          TestRepo,
          fn ->
            TestRepo.insert!(%Item{name: "slow_a"})
            send(coordinator, {:slow_started, self()})

            receive do
              :commit_slow -> {:ok, :slow_committed}
            end
          end,
          meta: %{worker: "slow_a"}
        )
      end)

    slow_pid =
      receive do
        {:slow_started, pid} -> pid
      end

    {:ok, :fast_committed} =
      Hydronite.transact(
        TestRepo,
        fn ->
          TestRepo.insert!(%Item{name: "fast_root"})

          Hydronite.transact(
            TestRepo,
            fn ->
              TestRepo.insert!(%Item{name: "fast_child"})
              {:ok, :child_done}
            end,
            meta: %{worker: "fast_b_child"}
          )

          {:ok, :fast_committed}
        end,
        meta: %{worker: "fast_b"}
      )

    outbox = TestRepo.one!(Query.outbox(:concurrent_worker))
    assert Enum.empty?(TestRepo.all(Query.outbox_queue(outbox)))

    send(slow_pid, :commit_slow)
    assert {:ok, :slow_committed} = Task.await(slow_task)

    max_xact_id =
      Query.roots()
      |> select([transaction: t], max(t.xact_id))
      |> TestRepo.one!()

    assert :ok = wait_for_snapshot_past(max_xact_id, 5_000)

    queue = TestRepo.all(Query.outbox_queue(outbox))
    assert Enum.map(queue, & &1.meta["worker"]) == ["slow_a", "fast_b"]

    [_tree_a, tree_b] =
      queue
      |> Enum.map(& &1.id)
      |> Query.tree(preload: true)
      |> TestRepo.all()
      |> Query.nest()

    assert [child_b] = tree_b.children
    assert child_b.meta["worker"] == "fast_b_child"
    assert Enum.map(child_b.changes, & &1.data["name"]) == ["fast_child"]

    updated_outbox =
      outbox
      |> Outbox.advance_changeset(queue, %{batch: 1})
      |> TestRepo.update!()

    assert TestRepo.one!(Query.outbox(:concurrent_worker)).memo == %{"batch" => 1}
    assert Enum.empty?(TestRepo.all(Query.outbox_queue(updated_outbox)))

    {deleted_count, nil} = TestRepo.delete_all(Query.outbox_done())
    assert deleted_count == 2
    assert Enum.empty?(TestRepo.all(Query.transactions()))
  end

  test "inserting 100 rows in one transact/3 allocates zero subtransactions and never overflows" do
    {:ok, {subxact_count, overflowed?}} =
      Hydronite.transact(
        TestRepo,
        fn ->
          Enum.each(1..100, fn idx ->
            TestRepo.insert!(%Item{name: "bulk_subxact_#{idx}"})
          end)

          %{rows: [[count, overflow]]} =
            TestRepo.query!(
              """
              SELECT s.subxact_count, s.subxact_overflowed
              FROM pg_stat_get_backend_idset() AS beid,
                   LATERAL pg_stat_get_backend_subxact(beid) AS s
              WHERE pg_stat_get_backend_pid(beid) = pg_backend_pid()
              """,
              []
            )

          {:ok, {count, overflow}}
        end,
        meta: %{action: "bulk_100_rows"}
      )

    assert subxact_count == 0
    assert overflowed? == false
    assert TestRepo.aggregate(Item, :count) == 100
  end

  test "top-level empty: :prune, empty: :keep GUC clearing, and savepoint stale transaction rejection" do
    {:ok, :pruned} =
      Hydronite.transact(
        TestRepo,
        fn -> {:ok, :pruned} end,
        meta: %{action: "top_prune"},
        empty: :prune
      )

    assert Enum.empty?(TestRepo.all(Query.transactions()))

    {:ok, kept_item} =
      Hydronite.transact(
        TestRepo,
        fn -> {:ok, TestRepo.insert!(%Item{name: "top_keep"})} end,
        meta: %{action: "top_keep"},
        empty: :keep
      )

    assert kept_item.name == "top_keep"
    assert Enum.count(TestRepo.all(Query.transactions())) == 1

    post_commit_error =
      assert_raise Postgrex.Error, fn ->
        TestRepo.insert!(%Item{name: "after_top_keep_commit"})
      end

    assert Exception.message(post_commit_error) =~ "without active transaction"

    [committed_tx] = TestRepo.all(Query.transactions())

    {:ok, {stale_res, invalid_res, survived}} =
      TestRepo.transact(fn ->
        TestRepo.query!("SELECT set_config('hydronite.transaction_id', $1, true)", [
          Integer.to_string(committed_tx.id)
        ])

        stale_res =
          Hydronite.transact(
            TestRepo,
            fn -> {:ok, :unreachable} end,
            meta: %{step: "stale_sp"},
            savepoint: true
          )

        TestRepo.query!("SELECT set_config('hydronite.transaction_id', 'not_numeric', true)", [])

        invalid_res =
          Hydronite.transact(
            TestRepo,
            fn -> {:ok, :unreachable} end,
            meta: %{step: "invalid_sp"},
            savepoint: true
          )

        TestRepo.query!("SELECT set_config('hydronite.transaction_id', '', true)", [])

        {:ok, survived} =
          Hydronite.transact(
            TestRepo,
            fn -> {:ok, TestRepo.insert!(%Item{name: "recovered_after_stale_sp"})} end,
            meta: %{step: "recovered"}
          )

        {:ok, {stale_res, invalid_res, survived}}
      end)

    assert stale_res == {:error, :invalid_active_transaction}
    assert invalid_res == {:error, :invalid_active_transaction}
    assert survived.name == "recovered_after_stale_sp"
  end

  test "top-level transact/3 with savepoint: true runs inside a real outer transaction without SAVEPOINT" do
    {:ok, item} =
      Hydronite.transact(
        TestRepo,
        fn -> {:ok, TestRepo.insert!(%Item{name: "top_level_savepoint_opt"})} end,
        meta: %{step: "top_savepoint"},
        savepoint: true
      )

    assert item.name == "top_level_savepoint_opt"
    [tx] = TestRepo.all(Query.transactions(preload: true))
    assert tx.meta == %{"step" => "top_savepoint"}
    assert Enum.map(tx.changes, & &1.data["name"]) == ["top_level_savepoint_opt"]
  end

  defp wait_for_snapshot_past(_xact_id, 0), do: :timeout

  defp wait_for_snapshot_past(xact_id, attempts) when attempts > 0 do
    %{rows: [[passed?]]} =
      TestRepo.query!("SELECT pg_snapshot_xmin(pg_current_snapshot()) > $1::xid8", [xact_id])

    if passed? do
      :ok
    else
      :erlang.yield()
      wait_for_snapshot_past(xact_id, attempts - 1)
    end
  end
end
