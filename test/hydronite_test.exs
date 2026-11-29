defmodule HydroniteTest do
  use Hydronite.DataCase, async: true

  doctest Hydronite

  alias Hydronite.Query
  alias Hydronite.Test.IgnoredItem
  alias Hydronite.Test.Item

  test "default_prefix/0 returns hydronite" do
    assert Hydronite.default_prefix() == "hydronite"
  end

  test "transact/2 records empty metadata and links writes to the created transaction" do
    {:ok, item} =
      Hydronite.transact(TestRepo, fn ->
        {:ok, TestRepo.insert!(%Item{name: "soup"})}
      end)

    [tx] = TestRepo.all(Query.transactions(preload: true))
    assert tx.meta == %{}
    assert tx.parent_id == nil
    assert tx.root_id == tx.id
    assert tx.depth == 0
    assert [change] = tx.changes
    assert change.op == :insert
    assert change.table_pk == [Integer.to_string(item.id)]
  end

  test "transact/3 records metadata and links all writes in the transaction" do
    {:ok, {item1, item2}} =
      Hydronite.transact(
        TestRepo,
        fn ->
          first = TestRepo.insert!(%Item{name: "bread"})
          second = TestRepo.insert!(%Item{name: "butter"})
          {:ok, {first, second}}
        end,
        meta: %{actor: %{type: "user", id: 7}, action: "create_pair"},
        timeout: 15_000
      )

    [tx] = TestRepo.all(Query.transactions(preload: true))
    assert tx.meta == %{"actor" => %{"type" => "user", "id" => 7}, "action" => "create_pair"}
    assert Enum.map(tx.changes, & &1.table_pk) == [[to_string(item1.id)], [to_string(item2.id)]]
  end

  test "refuses an insert, update, or delete on an audited table outside an audited transaction" do
    item =
      Hydronite.without_capture(TestRepo, fn ->
        TestRepo.insert!(%Item{name: "seed"})
      end)

    insert_error =
      assert_raise Postgrex.Error, fn ->
        TestRepo.insert!(%Item{name: "unscoped"})
      end

    assert Exception.message(insert_error) =~
             "without active transaction in hydronite.transactions"

    update_error =
      assert_raise Postgrex.Error, fn ->
        changeset = Ecto.Changeset.change(item, name: "mutated")
        TestRepo.update!(changeset)
      end

    assert Exception.message(update_error) =~
             "without active transaction in hydronite.transactions"

    delete_error =
      assert_raise Postgrex.Error, fn ->
        TestRepo.delete!(item)
      end

    assert Exception.message(delete_error) =~
             "without active transaction in hydronite.transactions"
  end

  test "attributes writes inside a nested transact/3 to the inner metadata and restores outer" do
    {:ok, _result} =
      Hydronite.transact(
        TestRepo,
        fn ->
          TestRepo.insert!(%Item{name: "outer_before"})

          {:ok, :inner_done} =
            Hydronite.transact(
              TestRepo,
              fn ->
                TestRepo.insert!(%Item{name: "inner_item"})
                {:ok, :inner_done}
              end,
              meta: %{step: "inner"},
              savepoint: true
            )

          TestRepo.insert!(%Item{name: "outer_after"})
          {:ok, :done}
        end,
        meta: %{step: "outer"}
      )

    [outer_tx, inner_tx] =
      Query.transactions(preload: true)
      |> order_by([transaction: t], asc: t.id)
      |> TestRepo.all()

    assert outer_tx.meta == %{"step" => "outer"}
    assert inner_tx.meta == %{"step" => "inner"}
    assert inner_tx.parent_id == outer_tx.id
    assert inner_tx.root_id == outer_tx.id
    assert inner_tx.depth == 1

    assert Enum.map(outer_tx.changes, & &1.data["name"]) == ["outer_before", "outer_after"]
    assert Enum.map(inner_tx.changes, & &1.data["name"]) == ["inner_item"]
  end

  test "supports three or more levels of nesting with accurate parent_id, root_id, and depth" do
    {:ok, :ok} =
      Hydronite.transact(
        TestRepo,
        fn ->
          TestRepo.insert!(%Item{name: "l0"})

          Hydronite.transact(
            TestRepo,
            fn ->
              TestRepo.insert!(%Item{name: "l1"})

              Hydronite.transact(
                TestRepo,
                fn ->
                  TestRepo.insert!(%Item{name: "l2"})
                  {:ok, :ok}
                end,
                meta: %{level: 2}
              )
            end,
            meta: %{level: 1}
          )
        end,
        meta: %{level: 0}
      )

    [t0, t1, t2] =
      Query.transactions(preload: true)
      |> order_by([transaction: t], asc: t.id)
      |> TestRepo.all()

    assert {t0.parent_id, t0.root_id, t0.depth} == {nil, t0.id, 0}
    assert {t1.parent_id, t1.root_id, t1.depth} == {t0.id, t0.id, 1}
    assert {t2.parent_id, t2.root_id, t2.depth} == {t1.id, t0.id, 2}
    assert Enum.map(t2.changes, & &1.data["name"]) == ["l2"]
  end

  test "rolls back a nested transaction on {:error, reason} while keeping outer writes" do
    {:ok, :outer_ok} =
      Hydronite.transact(
        TestRepo,
        fn ->
          TestRepo.insert!(%Item{name: "kept_before"})

          {:error, :inner_failed} =
            Hydronite.transact(
              TestRepo,
              fn ->
                TestRepo.insert!(%Item{name: "rolled_back"})
                {:error, :inner_failed}
              end,
              meta: %{step: "inner"},
              savepoint: true
            )

          TestRepo.insert!(%Item{name: "kept_after"})
          {:ok, :outer_ok}
        end,
        meta: %{step: "outer"}
      )

    [tx] = TestRepo.all(Query.transactions(preload: true))
    assert tx.meta == %{"step" => "outer"}
    assert Enum.map(tx.changes, & &1.data["name"]) == ["kept_before", "kept_after"]

    names =
      from(i in Item, as: :item)
      |> select([item: i], i.name)
      |> TestRepo.all()

    assert names == ["kept_before", "kept_after"]
  end

  test "rolls back a nested transaction on exception while keeping outer writes" do
    {:ok, :caught} =
      Hydronite.transact(
        TestRepo,
        fn ->
          TestRepo.insert!(%Item{name: "kept"})

          assert_raise RuntimeError, "boom", fn ->
            Hydronite.transact(
              TestRepo,
              fn ->
                TestRepo.insert!(%Item{name: "discarded"})
                raise "boom"
              end,
              meta: %{step: "inner"},
              savepoint: true
            )
          end

          TestRepo.insert!(%Item{name: "still_outer"})
          {:ok, :caught}
        end,
        meta: %{step: "outer"}
      )

    [tx] = TestRepo.all(Query.transactions(preload: true))
    assert tx.meta == %{"step" => "outer"}
    assert Enum.map(tx.changes, & &1.data["name"]) == ["kept", "still_outer"]
  end

  test "keeps an empty transaction by default" do
    {:ok, :nothing} =
      Hydronite.transact(TestRepo, fn -> {:ok, :nothing} end, meta: %{action: "noop"})

    [tx] = TestRepo.all(Query.transactions(preload: true))
    assert tx.meta == %{"action" => "noop"}
    assert Enum.empty?(tx.changes)
  end

  test "prunes an empty leaf transaction when empty: :prune is passed" do
    {:ok, :nothing} =
      Hydronite.transact(
        TestRepo,
        fn -> {:ok, :nothing} end,
        meta: %{action: "pruned"},
        empty: :prune
      )

    assert Enum.empty?(TestRepo.all(Query.transactions()))
  end

  test "keeps an outer transaction with no direct writes when empty: :prune is passed and a child wrote" do
    {:ok, :ok} =
      Hydronite.transact(
        TestRepo,
        fn ->
          Hydronite.transact(
            TestRepo,
            fn ->
              TestRepo.insert!(%Item{name: "inside_child"})
              {:ok, :ok}
            end,
            meta: %{action: "child"}
          )
        end,
        meta: %{action: "group"},
        empty: :prune
      )

    [outer, inner] =
      Query.transactions(preload: true)
      |> order_by([transaction: t], asc: t.id)
      |> TestRepo.all()

    assert outer.meta == %{"action" => "group"}
    assert Enum.empty?(outer.changes)
    assert inner.parent_id == outer.id
    assert Enum.count(inner.changes) == 1
  end

  test "gives sequential transact/3 calls inside an Ecto SQL sandbox separate rows and metadata" do
    {:ok, _first} =
      Hydronite.transact(
        TestRepo,
        fn -> {:ok, TestRepo.insert!(%Item{name: "one"})} end,
        meta: %{actor: "fixture"}
      )

    {:ok, _second} =
      Hydronite.transact(
        TestRepo,
        fn -> {:ok, TestRepo.insert!(%Item{name: "two"})} end,
        meta: %{actor: "user"}
      )

    [tx1, tx2] =
      Query.transactions(preload: true)
      |> order_by([transaction: t], asc: t.id)
      |> TestRepo.all()

    assert tx1.meta == %{"actor" => "fixture"}
    assert tx2.meta == %{"actor" => "user"}
    assert tx1.parent_id == nil
    assert tx2.parent_id == nil
    assert Enum.map(tx1.changes, & &1.data["name"]) == ["one"]
    assert Enum.map(tx2.changes, & &1.data["name"]) == ["two"]
  end

  test "put_meta/3 merges keys into the active innermost transaction and leaves outer untouched" do
    {:ok, :ok} =
      Hydronite.transact(
        TestRepo,
        fn ->
          Hydronite.transact(
            TestRepo,
            fn ->
              {:ok, updated} = Hydronite.put_meta(TestRepo, %{count: 3, done: true})
              assert updated.meta == %{"step" => "inner", "count" => 3, "done" => true}
              {:ok, :ok}
            end,
            meta: %{step: "inner", count: 0}
          )
        end,
        meta: %{step: "outer"}
      )

    [outer, inner] =
      Query.transactions()
      |> order_by([transaction: t], asc: t.id)
      |> TestRepo.all()

    assert outer.meta == %{"step" => "outer"}
    assert inner.meta == %{"step" => "inner", "count" => 3, "done" => true}
  end

  test "put_meta/3 returns {:error, :no_active_transaction} outside any audited transaction" do
    assert Hydronite.put_meta(TestRepo, %{a: 1}) == {:error, :no_active_transaction}
  end

  test "without_capture/3 skips capturing without an audited transaction and restores capture afterwards" do
    inserted =
      Hydronite.without_capture(TestRepo, fn ->
        TestRepo.insert!(%Item{name: "bypassed"})
      end)

    assert inserted.name == "bypassed"
    assert Enum.empty?(TestRepo.all(Query.transactions()))

    assert_raise Postgrex.Error, fn ->
      TestRepo.insert!(%Item{name: "must_fail"})
    end
  end

  test "without_capture/3 skips capturing inside an audited transaction and restores mode normally" do
    result =
      Hydronite.transact(
        TestRepo,
        fn ->
          skipped =
            Hydronite.without_capture(
              TestRepo,
              fn ->
                TestRepo.insert!(%Item{name: "inner_bypassed"})
              end,
              savepoint: true
            )

          inline_skipped =
            Hydronite.without_capture(TestRepo, fn ->
              TestRepo.insert!(%Item{name: "inner_bypassed_inline"})
            end)

          captured = TestRepo.insert!(%Item{name: "inner_captured_after"})
          {:ok, {skipped, inline_skipped, captured}}
        end,
        meta: %{step: "outer_without_capture"}
      )

    {:ok, {skipped, inline_skipped, captured}} = result
    assert skipped.name == "inner_bypassed"
    assert inline_skipped.name == "inner_bypassed_inline"
    assert captured.name == "inner_captured_after"
    [tx] = TestRepo.all(Query.transactions(preload: true))
    assert Enum.map(tx.changes, & &1.data["name"]) == ["inner_captured_after"]
  end

  test "without_capture/3 restores previous override mode on exception inside an audited transaction" do
    {:ok, :outer_survived} =
      Hydronite.transact(
        TestRepo,
        fn ->
          assert_raise RuntimeError, "inner_boom", fn ->
            Hydronite.without_capture(TestRepo, fn ->
              TestRepo.insert!(%Item{name: "rolled_back_untracked"})
              raise "inner_boom"
            end)
          end

          TestRepo.insert!(%Item{name: "captured_after_boom"})
          {:ok, :outer_survived}
        end,
        meta: %{step: "outer"}
      )

    [tx] = TestRepo.all(Query.transactions(preload: true))
    assert Enum.map(tx.changes, & &1.data["name"]) == ["captured_after_boom"]

    assert_raise Postgrex.Error, fn ->
      TestRepo.insert!(%Item{name: "still_enforced"})
    end
  end

  test "override_mode/2 forces or toggles capturing per transaction or savepoint" do
    Hydronite.transact(
      TestRepo,
      fn ->
        TestRepo.insert!(%IgnoredItem{label: "skipped"})
        :ok = Hydronite.override_mode(TestRepo, to: :capture)
        TestRepo.insert!(%IgnoredItem{label: "captured"})
        :ok = Hydronite.override_mode(TestRepo, to: :ignore)
        TestRepo.insert!(%IgnoredItem{label: "ignored_again"})
        :ok = Hydronite.override_mode(TestRepo, to: :override)
        TestRepo.insert!(%IgnoredItem{label: "flipped_to_capture"})
        TestRepo.insert!(%Item{name: "flipped_to_ignore"})
        {:ok, :done}
      end,
      meta: %{action: "ignored_by_default"}
    )

    [tx] = TestRepo.all(Query.transactions(preload: true))
    assert Enum.map(tx.changes, & &1.data["label"]) == ["captured", "flipped_to_capture"]
  end

  test "raises ArgumentError on invalid meta, empty policy, savepoint option, override mode, or callback return value" do
    assert_raise ArgumentError, ~r/expected :meta to be a map/, fn ->
      Hydronite.transact(TestRepo, fn -> {:ok, :x} end, meta: :not_a_map)
    end

    assert_raise ArgumentError, fn ->
      Hydronite.transact(TestRepo, fn -> {:ok, :x} end, empty: :invalid)
    end

    assert_raise ArgumentError, ~r/expected :savepoint to be a boolean/, fn ->
      Hydronite.transact(TestRepo, fn -> {:ok, :x} end, savepoint: :yes)
    end

    assert_raise ArgumentError, ~r/expected :savepoint to be a boolean/, fn ->
      Hydronite.without_capture(TestRepo, fn -> :ok end, savepoint: :yes)
    end

    assert_raise ArgumentError, fn ->
      Hydronite.override_mode(TestRepo, to: :invalid)
    end

    {:ok, :outer_ok} =
      Hydronite.transact(
        TestRepo,
        fn ->
          assert_raise ArgumentError, fn ->
            Hydronite.transact(
              TestRepo,
              fn ->
                TestRepo.insert!(%Item{name: "rolled_back_on_bad_return"})
                :not_a_tuple
              end,
              meta: %{step: "bad_return"},
              savepoint: true
            )
          end

          TestRepo.insert!(%Item{name: "kept_after_bad_return"})
          {:ok, :outer_ok}
        end,
        meta: %{step: "outer"}
      )

    [tx] = TestRepo.all(Query.transactions(preload: true))
    assert Enum.map(tx.changes, & &1.data["name"]) == ["kept_after_bad_return"]
  end

  test "recovers outer transaction from Postgres 25P02 aborted subtransaction errors" do
    {:ok, kept_after} =
      Hydronite.transact(
        TestRepo,
        fn ->
          TestRepo.insert!(%Item{name: "before_sql_error"})

          db_error =
            assert_raise Postgrex.Error, fn ->
              Hydronite.transact(
                TestRepo,
                fn ->
                  TestRepo.insert!(%Item{name: "aborted_inner_write"})
                  TestRepo.query!("INSERT INTO public.items (name) VALUES (NULL)")
                  {:ok, :unreachable}
                end,
                meta: %{step: "failing_sql"},
                savepoint: true
              )
            end

          assert db_error.postgres.code == :not_null_violation
          {:ok, TestRepo.insert!(%Item{name: "after_sql_error"})}
        end,
        meta: %{step: "outer_survivor"}
      )

    assert kept_after.name == "after_sql_error"

    [tx] = TestRepo.all(Query.transactions(preload: true))
    assert tx.meta == %{"step" => "outer_survivor"}
    assert Enum.map(tx.changes, & &1.data["name"]) == ["before_sql_error", "after_sql_error"]

    names =
      from(i in Item, as: :item)
      |> order_by([item: i], asc: i.id)
      |> select([item: i], i.name)
      |> TestRepo.all()

    assert names == ["before_sql_error", "after_sql_error"]
  end

  test "throw and exit inside nested transact/3 and without_capture/3 roll back savepoints cleanly" do
    {:ok, :survived} =
      Hydronite.transact(
        TestRepo,
        fn ->
          TestRepo.insert!(%Item{name: "before_throw"})

          thrown =
            catch_throw(
              Hydronite.transact(
                TestRepo,
                fn ->
                  TestRepo.insert!(%Item{name: "thrown_item"})
                  throw(:bailout)
                end,
                meta: %{step: "throws"},
                savepoint: true
              )
            )

          assert thrown == :bailout

          exited =
            catch_exit(
              Hydronite.without_capture(
                TestRepo,
                fn ->
                  TestRepo.insert!(%Item{name: "exited_untracked"})
                  exit(:halt_now)
                end,
                savepoint: true
              )
            )

          assert exited == :halt_now

          TestRepo.insert!(%Item{name: "still_captured"})
          {:ok, :survived}
        end,
        meta: %{step: "outer"}
      )

    [tx] = TestRepo.all(Query.transactions(preload: true))
    assert tx.meta == %{"step" => "outer"}
    assert Enum.map(tx.changes, & &1.data["name"]) == ["before_throw", "still_captured"]
  end

  test "supports 15 levels of nesting, 20 siblings, and cascading empty ancestor pruning" do
    {:ok, deep_root_id} =
      Hydronite.transact(
        TestRepo,
        fn ->
          nest_levels(14)
        end,
        meta: %{depth: 0}
      )

    [tree] =
      deep_root_id
      |> Query.tree(preload: true)
      |> TestRepo.all()
      |> Query.nest()

    assert collect_depths(tree) == Enum.to_list(0..14)

    {:ok, sibling_root_id} =
      Hydronite.transact(
        TestRepo,
        fn ->
          Enum.each(1..20, fn idx ->
            run_sibling_case(idx)
          end)

          {:ok, TestRepo.one!(Query.current_transaction()).id}
        end,
        meta: %{batch: "siblings"}
      )

    [sibling_tree] =
      sibling_root_id
      |> Query.tree(preload: true)
      |> TestRepo.all()
      |> Query.nest()

    assert Enum.count(sibling_tree.children) == 10

    {:ok, :all_pruned} =
      Hydronite.transact(
        TestRepo,
        fn ->
          Hydronite.transact(
            TestRepo,
            fn ->
              {:error, :aborted} =
                Hydronite.transact(
                  TestRepo,
                  fn ->
                    TestRepo.insert!(%Item{name: "will_abort"})
                    {:error, :aborted}
                  end,
                  meta: %{lvl: 2},
                  savepoint: true
                )

              {:ok, :middle_done}
            end,
            meta: %{lvl: 1},
            empty: :prune
          )

          {:ok, :all_pruned}
        end,
        meta: %{lvl: 0},
        empty: :prune
      )

    surviving_zero_roots =
      Query.roots()
      |> where([transaction: t], fragment("(? ->> 'lvl')::int = 0", t.meta))
      |> TestRepo.all()

    assert Enum.empty?(surviving_zero_roots)
  end

  defp nest_levels(0) do
    TestRepo.insert!(%Item{name: "leaf_14"})
    {:ok, TestRepo.one!(Query.current_transaction()).root_id}
  end

  defp nest_levels(remaining) when remaining > 0 do
    depth = 15 - remaining

    Hydronite.transact(
      TestRepo,
      fn -> nest_levels(remaining - 1) end,
      meta: %{depth: depth}
    )
  end

  defp collect_depths(node) do
    [node.depth | Enum.flat_map(node.children, &collect_depths/1)]
  end

  defp run_sibling_case(idx) do
    case rem(idx, 4) do
      0 ->
        Hydronite.transact(
          TestRepo,
          fn ->
            TestRepo.insert!(%Item{name: "sib_#{idx}"})
            {:ok, idx}
          end,
          meta: %{sib: idx}
        )

      1 ->
        Hydronite.transact(
          TestRepo,
          fn ->
            TestRepo.insert!(%Item{name: "sib_abort_#{idx}"})
            {:error, :rolled_back}
          end,
          meta: %{sib: idx},
          savepoint: true
        )

      2 ->
        Hydronite.transact(
          TestRepo,
          fn -> {:ok, :noop} end,
          meta: %{sib: idx},
          empty: :prune
        )

      3 ->
        Hydronite.transact(
          TestRepo,
          fn -> {:ok, :kept_empty} end,
          meta: %{sib: idx},
          empty: :keep
        )
    end
  end

  defmodule FailingRepo do
    @moduledoc false

    @spec configure(
            in_transaction :: boolean(),
            query_fun :: (String.t() -> term()) | (String.t(), list() -> term())
          ) :: :ok
    def configure(in_transaction, query_fun) do
      Process.put({__MODULE__, :in_transaction}, in_transaction)
      Process.put({__MODULE__, :query_fun}, query_fun)
      :ok
    end

    @spec in_transaction?() :: boolean()
    def in_transaction?, do: Process.get({__MODULE__, :in_transaction}, false)

    @spec last_transact_opts() :: list({:timeout, timeout()}) | nil
    def last_transact_opts, do: Process.get({__MODULE__, :transact_opts})

    @spec transact(
            fun_or_multi :: (-> term()) | Ecto.Multi.t(),
            opts :: list({:timeout, timeout()})
          ) :: term()
    def transact(fun_or_multi, opts \\ [])

    def transact(%Ecto.Multi{} = multi, _opts) do
      {:ok, Map.new(Ecto.Multi.to_list(multi), fn {name, _op} -> {name, :ok} end)}
    end

    def transact(fun, opts) do
      Process.put({__MODULE__, :transact_opts}, opts)
      fun.()
    end

    @spec query(sql :: String.t(), params :: list()) :: term()
    def query(sql, params) do
      query_fun = Process.get({__MODULE__, :query_fun})

      if is_function(query_fun, 2) do
        query_fun.(sql, params)
      else
        query_fun.(sql)
      end
    end
  end

  defmodule SimulatedDbError do
    @moduledoc false
    defexception [:message]
  end

  test "propagates database query errors cleanly across put_meta, override_mode, without_capture, and savepoints" do
    err = %SimulatedDbError{message: "db failure"}

    FailingRepo.configure(false, fn _sql -> {:error, err} end)

    assert_raise SimulatedDbError, "db failure", fn ->
      Hydronite.put_meta(FailingRepo, %{a: 1})
    end

    assert_raise SimulatedDbError, "db failure", fn ->
      Hydronite.override_mode(FailingRepo, to: :ignore)
    end

    assert_raise SimulatedDbError, "db failure", fn ->
      Hydronite.without_capture(FailingRepo, fn -> :ok end)
    end

    FailingRepo.configure(false, fn sql ->
      cond do
        String.starts_with?(sql, "SELECT COALESCE") -> {:ok, %{rows: [["capture"]]}}
        String.contains?(sql, "'ignore'") -> {:ok, %{rows: []}}
        String.starts_with?(sql, "SELECT set_config") -> {:error, err}
      end
    end)

    assert_raise SimulatedDbError, "db failure", fn ->
      Hydronite.without_capture(FailingRepo, fn -> :ok end)
    end

    FailingRepo.configure(true, fn _sql -> {:error, err} end)

    assert_raise SimulatedDbError, "db failure", fn ->
      Hydronite.without_capture(FailingRepo, fn -> :ok end)
    end

    FailingRepo.configure(true, fn sql ->
      cond do
        String.starts_with?(sql, "SELECT COALESCE") -> {:ok, %{rows: [[""]]}}
        String.contains?(sql, "'ignore'") -> {:ok, %{}}
        String.starts_with?(sql, "SELECT set_config") -> {:error, err}
      end
    end)

    assert_raise SimulatedDbError, "db failure", fn ->
      Hydronite.without_capture(FailingRepo, fn -> :ok end)
    end

    FailingRepo.configure(true, fn _sql -> {:error, err} end)

    assert_raise SimulatedDbError, "db failure", fn ->
      Hydronite.without_capture(FailingRepo, fn -> :ok end, savepoint: true)
    end

    FailingRepo.configure(true, fn sql ->
      cond do
        String.starts_with?(sql, "SAVEPOINT") -> {:ok, %{}}
        String.starts_with?(sql, "SELECT COALESCE") -> {:ok, %{rows: [[""]]}}
        String.contains?(sql, "'ignore'") -> {:ok, %{}}
        String.starts_with?(sql, "SELECT set_config") -> {:ok, %{}}
        String.starts_with?(sql, "RELEASE SAVEPOINT") -> {:error, err}
      end
    end)

    assert_raise SimulatedDbError, "db failure", fn ->
      Hydronite.without_capture(FailingRepo, fn -> :ok end, savepoint: true)
    end

    FailingRepo.configure(true, fn _sql -> {:error, err} end)
    assert Hydronite.transact(FailingRepo, fn -> {:ok, :x} end, savepoint: true) == {:error, err}

    FailingRepo.configure(true, fn sql ->
      cond do
        String.starts_with?(sql, "SAVEPOINT") -> {:ok, %{}}
        String.contains?(sql, "begin_transaction") -> {:error, err}
        String.starts_with?(sql, "ROLLBACK TO SAVEPOINT") -> {:ok, %{}}
        String.starts_with?(sql, "RELEASE SAVEPOINT") -> {:ok, %{}}
      end
    end)

    assert Hydronite.transact(FailingRepo, fn -> {:ok, :x} end, savepoint: true) == {:error, err}

    FailingRepo.configure(true, fn sql ->
      cond do
        String.starts_with?(sql, "SAVEPOINT") -> {:ok, %{}}
        String.contains?(sql, "begin_transaction") -> {:ok, %{rows: [[nil, nil]]}}
        String.starts_with?(sql, "ROLLBACK TO SAVEPOINT") -> {:ok, %{}}
        String.starts_with?(sql, "RELEASE SAVEPOINT") -> {:ok, %{}}
      end
    end)

    assert Hydronite.transact(FailingRepo, fn -> {:ok, :x} end, savepoint: true) ==
             {:error, :invalid_active_transaction}

    FailingRepo.configure(true, fn sql ->
      cond do
        String.starts_with?(sql, "SAVEPOINT") -> {:ok, %{}}
        String.contains?(sql, "begin_transaction") -> {:ok, %{rows: [[99, nil]]}}
        String.contains?(sql, "end_transaction") -> {:error, err}
      end
    end)

    assert_raise SimulatedDbError, "db failure", fn ->
      Hydronite.transact(FailingRepo, fn -> {:ok, :x} end, savepoint: true)
    end

    FailingRepo.configure(true, fn sql ->
      cond do
        String.starts_with?(sql, "SAVEPOINT") -> {:ok, %{}}
        String.contains?(sql, "begin_transaction") -> {:ok, %{rows: [[99, nil]]}}
        String.contains?(sql, "end_transaction") -> {:ok, %{}}
        String.starts_with?(sql, "RELEASE SAVEPOINT") -> {:error, err}
      end
    end)

    assert_raise SimulatedDbError, "db failure", fn ->
      Hydronite.transact(FailingRepo, fn -> {:ok, :x} end, savepoint: true)
    end

    FailingRepo.configure(true, fn sql ->
      cond do
        String.starts_with?(sql, "SAVEPOINT") -> {:ok, %{}}
        String.contains?(sql, "begin_transaction") -> {:ok, %{rows: [[99, nil]]}}
        String.starts_with?(sql, "ROLLBACK TO SAVEPOINT") -> {:error, err}
      end
    end)

    assert_raise SimulatedDbError, "db failure", fn ->
      Hydronite.transact(FailingRepo, fn -> {:error, :inner_abort} end, savepoint: true)
    end

    FailingRepo.configure(false, fn sql, params ->
      cond do
        String.contains?(sql, "begin_transaction") ->
          {:ok, %{rows: [[99, nil]]}}

        String.contains?(sql, "end_transaction") and params == [99, nil, false] ->
          {:error, err}
      end
    end)

    assert Hydronite.transact(FailingRepo, fn -> {:ok, :x} end) == {:error, err}
    assert Hydronite.transact(FailingRepo, Ecto.Multi.new()) == {:error, err}

    FailingRepo.configure(false, fn sql, params ->
      cond do
        String.contains?(sql, "begin_transaction") ->
          {:ok, %{rows: [[99, nil]]}}

        String.contains?(sql, "end_transaction") and params == [99, nil, true] ->
          {:error, err}
      end
    end)

    assert Hydronite.transact(FailingRepo, fn -> {:ok, :x} end, empty: :prune) == {:error, err}
    assert Hydronite.transact(FailingRepo, Ecto.Multi.new(), empty: :prune) == {:error, err}

    FailingRepo.configure(true, fn sql, params ->
      cond do
        String.starts_with?(sql, "SAVEPOINT") ->
          {:ok, %{}}

        String.contains?(sql, "begin_transaction") ->
          {:ok, %{rows: [[99, 50]]}}

        String.contains?(sql, "end_transaction") and params == [99, 50, true] ->
          {:ok, %{}}

        String.starts_with?(sql, "RELEASE SAVEPOINT") ->
          {:ok, %{}}
      end
    end)

    assert Hydronite.transact(FailingRepo, fn -> {:ok, :x} end, savepoint: true, empty: :prune) ==
             {:ok, :x}
  end

  test "fetch_changes/2 returns active transaction changes and errors outside an audited transaction" do
    assert Hydronite.fetch_changes(TestRepo) == {:error, :no_active_transaction}

    {:ok, changes} =
      Hydronite.transact(TestRepo, fn ->
        first = TestRepo.insert!(%Item{name: "first"})
        second = TestRepo.insert!(%Item{name: "second"})
        assert {:ok, fetched} = Hydronite.fetch_changes(TestRepo)
        assert Enum.map(fetched, & &1.table_pk) == [[to_string(first.id)], [to_string(second.id)]]
        {:ok, fetched}
      end)

    assert Enum.count(changes) == 2
  end

  test "forwards :timeout option to repo.transact/2 for savepoint: false, savepoint: true, and Multi" do
    FailingRepo.configure(false, fn sql ->
      cond do
        String.contains?(sql, "begin_transaction") -> {:ok, %{rows: [[10, nil]]}}
        String.contains?(sql, "end_transaction") -> {:ok, %{}}
      end
    end)

    assert Hydronite.transact(FailingRepo, fn -> {:ok, :ok} end,
             savepoint: false,
             timeout: 12_345
           ) ==
             {:ok, :ok}

    assert FailingRepo.last_transact_opts() == [timeout: 12_345]

    assert Hydronite.transact(FailingRepo, fn -> {:ok, :ok} end, savepoint: true, timeout: 12_345) ==
             {:ok, :ok}

    assert FailingRepo.last_transact_opts() == [timeout: 12_345]

    assert Hydronite.transact(FailingRepo, Ecto.Multi.new(), timeout: 12_345) == {:ok, %{}}
    assert FailingRepo.last_transact_opts() == [timeout: 12_345]
  end
end
