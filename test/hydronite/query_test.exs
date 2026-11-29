defmodule Hydronite.QueryTest do
  use Hydronite.DataCase, async: true

  doctest Hydronite.Query

  alias Hydronite.Query
  alias Hydronite.Test.CompositeItem
  alias Hydronite.Test.Item
  alias Hydronite.Transaction

  test "roots/1, tree/2, and nest/1 build multi-level parent/child trees in id order" do
    {:ok, :ok} =
      Hydronite.transact(
        TestRepo,
        fn ->
          TestRepo.insert!(%Item{name: "r1"})

          Hydronite.transact(
            TestRepo,
            fn ->
              TestRepo.insert!(%Item{name: "c_a"})

              Hydronite.transact(
                TestRepo,
                fn ->
                  TestRepo.insert!(%Item{name: "gc"})
                  {:ok, :ok}
                end,
                meta: %{action: "grandchild"}
              )
            end,
            meta: %{action: "child_a"}
          )

          Hydronite.transact(
            TestRepo,
            fn ->
              TestRepo.insert!(%Item{name: "c_b"})
              {:ok, :ok}
            end,
            meta: %{action: "child_b"}
          )

          {:ok, :ok}
        end,
        meta: %{action: "root_one"}
      )

    {:ok, :ok} =
      Hydronite.transact(
        TestRepo,
        fn ->
          TestRepo.insert!(%Item{name: "r2"})
          {:ok, :ok}
        end,
        meta: %{action: "root_two"}
      )

    roots =
      Query.roots()
      |> order_by([transaction: t], asc: t.id)
      |> TestRepo.all()

    assert Enum.map(roots, & &1.meta["action"]) == ["root_one", "root_two"]

    [tree1, tree2] =
      roots
      |> Enum.map(& &1.id)
      |> Query.tree(preload: true)
      |> TestRepo.all()
      |> Query.nest()

    assert tree1.meta["action"] == "root_one"
    assert [child_a, child_b] = tree1.children
    assert child_a.meta["action"] == "child_a"
    assert child_b.meta["action"] == "child_b"
    assert [grandchild] = child_a.children
    assert grandchild.meta["action"] == "grandchild"
    assert Enum.map(grandchild.changes, & &1.data["name"]) == ["gc"]
    assert Enum.empty?(child_b.children)

    assert tree2.meta["action"] == "root_two"
    assert Enum.empty?(tree2.children)
  end

  test "nest/1 handles empty lists, out-of-order nodes, and missing parent references" do
    assert Enum.empty?(Query.nest([]))

    orphan = %Transaction{id: 10, parent_id: 999}
    child = %Transaction{id: 12, parent_id: 10}
    root = %Transaction{id: 5, parent_id: nil}

    [nested_root, nested_orphan] = Query.nest([child, orphan, root])
    assert nested_root.id == 5
    assert Enum.empty?(nested_root.children)
    assert nested_orphan.id == 10
    assert Enum.map(nested_orphan.children, & &1.id) == [12]
  end

  test "current_transaction/1 returns the active innermost transaction and updates across nesting" do
    assert TestRepo.one(Query.current_transaction()) == nil

    {:ok, :ok} =
      Hydronite.transact(
        TestRepo,
        fn ->
          assert TestRepo.one!(Query.current_transaction()).meta == %{"step" => "outer"}

          Hydronite.transact(
            TestRepo,
            fn ->
              assert TestRepo.one!(Query.current_transaction()).meta == %{"step" => "inner"}
              {:ok, :ok}
            end,
            meta: %{step: "inner"}
          )

          assert TestRepo.one!(Query.current_transaction()).meta == %{"step" => "outer"}
          {:ok, :ok}
        end,
        meta: %{step: "outer"}
      )

    assert TestRepo.one(Query.current_transaction()) == nil
  end

  test "changes/2 returns record history with each change's exact innermost transaction" do
    {:ok, item} =
      Hydronite.transact(
        TestRepo,
        fn ->
          item = TestRepo.insert!(%Item{name: "alpha", count: 1})

          Hydronite.transact(
            TestRepo,
            fn ->
              changeset = Ecto.Changeset.change(item, count: 2)
              updated = TestRepo.update!(changeset)
              {:ok, updated}
            end,
            meta: %{step: "bump"}
          )
        end,
        meta: %{step: "create"}
      )

    [c1, c2] = TestRepo.all(Query.changes(item, preload: true))
    assert c1.op == :insert
    assert c1.transaction.meta == %{"step" => "create"}
    assert c2.op == :update
    assert c2.transaction.meta == %{"step" => "bump"}

    [raw_tx_outer, _raw_tx_inner] =
      Query.transactions()
      |> order_by([transaction: t], asc: t.id)
      |> TestRepo.all()

    assert match?(%Ecto.Association.NotLoaded{}, raw_tx_outer.changes)

    [raw_change | _rest] = TestRepo.all(Query.changes(item))
    assert match?(%Ecto.Association.NotLoaded{}, raw_change.transaction)

    assert_raise KeyError, fn ->
      Query.changes(Map.delete(item, :id))
    end

    [desc_first, desc_second] =
      TestRepo.all(Query.changes(item, order_by: {:desc, :id}))

    assert desc_first.id == c2.id
    assert desc_second.id == c1.id

    unordered = TestRepo.all(Query.changes(item, order_by: false))
    assert Enum.count(unordered) == 2
  end

  test "changes/2 supports composite primary keys and non-public schema prefixes" do
    {:ok, record} =
      Hydronite.transact(
        TestRepo,
        fn ->
          item = TestRepo.insert!(%CompositeItem{tenant_key: "acme", code: 9, label: "v1"})
          changeset = Ecto.Changeset.change(item, label: "v2")
          updated = TestRepo.update!(changeset)
          {:ok, updated}
        end,
        meta: %{step: "composite"}
      )

    changes = TestRepo.all(Query.changes(record, table_prefix: "custom_app", preload: true))
    assert Enum.map(changes, & &1.op) == [:insert, :update]
    assert Enum.all?(changes, &(&1.table_pk == ["acme", "9"]))
  end
end
