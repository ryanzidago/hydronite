defmodule Hydronite.MultiTest do
  use Hydronite.DataCase, async: true

  doctest Hydronite.Multi

  alias Ecto.Multi
  alias Hydronite.Query
  alias Hydronite.Test.IgnoredItem
  alias Hydronite.Test.Item

  test "Hydronite.transact/3 executes Ecto.Multi, attributes writes, and handles rollback and pruning" do
    multi =
      Multi.new()
      |> Multi.insert(:first, %Item{name: "multi_one"})
      |> Multi.update(:updated, fn changes ->
        Ecto.Changeset.change(changes.first, name: "multi_updated")
      end)

    {:ok, %{first: first, updated: updated}} =
      Hydronite.transact(TestRepo, multi, meta: %{action: "multi_create"})

    assert first.name == "multi_one"
    assert updated.name == "multi_updated"

    [tx] = TestRepo.all(Query.transactions(preload: true))
    assert tx.meta == %{"action" => "multi_create"}
    assert Enum.map(tx.changes, & &1.op) == [:insert, :update]

    {:ok, %{pruned: :ok}} =
      Hydronite.transact(
        TestRepo,
        Multi.run(Multi.new(), :pruned, fn _repo, _changes -> {:ok, :ok} end),
        meta: %{action: "noop"},
        empty: :prune
      )

    assert Enum.count(TestRepo.all(Query.transactions())) == 1

    failing_multi =
      Multi.new()
      |> Multi.insert(:will_rollback, %Item{name: "rolled_back_multi"})
      |> Multi.run(:fail_step, fn _repo, _changes -> {:error, :boom_step} end)

    {:error, :fail_step, :boom_step, %{will_rollback: %Item{}}} =
      Hydronite.transact(TestRepo, failing_multi, meta: %{action: "will_fail"})

    assert_raise ArgumentError, ~r/savepoint: true is not supported with Ecto.Multi/, fn ->
      Hydronite.transact(TestRepo, multi, savepoint: true)
    end
  end

  test "Hydronite.transact/3 supports nested Ecto.Multi inside an outer audited transaction" do
    {:ok, {:ok, %{inner_item: inner_item}}} =
      Hydronite.transact(
        TestRepo,
        fn ->
          TestRepo.insert!(%Item{name: "outer_before"})

          nested =
            Multi.new()
            |> Multi.insert(:inner_item, %Item{name: "nested_multi_item"})

          {:ok, Hydronite.transact(TestRepo, nested, meta: %{step: "nested_multi"})}
        end,
        meta: %{step: "outer_fn"}
      )

    assert inner_item.name == "nested_multi_item"

    [outer_tx, inner_tx] =
      Query.transactions(preload: true)
      |> order_by([transaction: t], asc: t.id)
      |> TestRepo.all()

    assert outer_tx.meta == %{"step" => "outer_fn"}
    assert inner_tx.meta == %{"step" => "nested_multi"}
    assert inner_tx.parent_id == outer_tx.id
    assert Enum.map(inner_tx.changes, & &1.data["name"]) == ["nested_multi_item"]
  end

  test "Hydronite.Multi.transact/4 nests 2-arity functions and Multi structs with dynamic meta" do
    child_multi =
      Multi.new()
      |> Multi.insert(:child_item, %Item{name: "child_via_multi"})

    pipeline =
      Multi.new()
      |> Multi.insert(:root_item, %Item{name: "root_via_multi"})
      |> Hydronite.Multi.transact(
        :fn_step,
        fn repo, changes ->
          inserted = repo.insert!(%Item{name: "child_of_#{changes.root_item.id}"})
          {:ok, inserted}
        end,
        meta: fn changes -> %{step: "fn", parent_item_id: changes.root_item.id} end
      )
      |> Hydronite.Multi.transact(
        :nested_multi_step,
        child_multi,
        meta: %{step: "multi"}
      )
      |> Hydronite.Multi.transact(
        :pruned_step,
        fn _repo, _changes -> {:ok, :skipped} end,
        empty: :prune
      )
      |> Hydronite.Multi.put_meta(:tag_root, fn changes ->
        %{child_id: changes.nested_multi_step.child_item.id}
      end)
      |> Hydronite.Multi.fetch_changes(name: :recorded_root_changes)

    {:ok, result} = Hydronite.transact(TestRepo, pipeline, meta: %{step: "outer_pipeline"})

    assert Enum.map(result.recorded_root_changes, & &1.data["name"]) == ["root_via_multi"]

    [outer_tx, fn_tx, multi_tx] =
      Query.transactions(preload: true)
      |> order_by([transaction: t], asc: t.id)
      |> TestRepo.all()

    assert outer_tx.meta == %{
             "step" => "outer_pipeline",
             "child_id" => result.nested_multi_step.child_item.id
           }

    assert fn_tx.parent_id == outer_tx.id
    assert fn_tx.meta == %{"step" => "fn", "parent_item_id" => result.root_item.id}
    assert multi_tx.parent_id == outer_tx.id
    assert multi_tx.meta == %{"step" => "multi"}
  end

  test "Hydronite.Multi.transact/4 normalizes nested Multi errors and savepoint failures" do
    bad_nested =
      Multi.new()
      |> Multi.insert(:temp, %Item{name: "discarded"})
      |> Multi.run(:broken, fn _repo, _changes -> {:error, :bad_child} end)

    outer_with_bad_multi =
      Multi.new()
      |> Hydronite.Multi.transact(:nested, bad_nested, meta: %{step: "bad"})

    assert {:error, :nested, {:broken, :bad_child, %{temp: %Item{}}}, %{}} =
             Hydronite.transact(TestRepo, outer_with_bad_multi, meta: %{step: "outer"})

    assert Enum.empty?(TestRepo.all(Query.transactions()))

    recoverable =
      Multi.new()
      |> Multi.insert(:kept, %Item{name: "kept_in_multi"})
      |> Hydronite.Multi.transact(
        :optional_step,
        fn repo, _changes ->
          repo.insert!(%Item{name: "savepoint_discarded"})
          {:error, :soft_fail}
        end,
        savepoint: true,
        meta: %{step: "soft"}
      )

    assert {:error, :optional_step, :soft_fail, %{kept: %Item{}}} =
             Hydronite.transact(TestRepo, recoverable, meta: %{step: "outer"})

    assert Enum.empty?(TestRepo.all(Query.transactions()))

    assert_raise ArgumentError, ~r/expected :meta to be a map or 1-arity function/, fn ->
      Hydronite.Multi.transact(Multi.new(), :bad, fn _r, _c -> {:ok, :x} end, meta: :invalid)
    end
  end

  test "Hydronite.Multi put_meta/4, fetch_changes/2, and override_mode/2 work in Multi" do
    {:error, :meta_step, :no_active_transaction, %{}} =
      Multi.new()
      |> Hydronite.Multi.put_meta(:meta_step, %{nope: true})
      |> TestRepo.transact()

    {:error, :hydronite_changes, :no_active_transaction, %{}} =
      Multi.new()
      |> Hydronite.Multi.fetch_changes()
      |> TestRepo.transact()

    {:ok, res} =
      Hydronite.transact(
        TestRepo,
        Multi.new()
        |> Multi.insert(:ignored_before, %IgnoredItem{label: "skip"})
        |> Hydronite.Multi.override_mode(to: :capture)
        |> Multi.insert(:captured_ignored, %IgnoredItem{label: "capture_me"})
        |> Hydronite.Multi.override_mode(name: :disable_again, to: :ignore)
        |> Multi.insert(:ignored_after, %IgnoredItem{label: "skip_again"})
        |> Hydronite.Multi.put_meta(:tag_static, %{final: true})
        |> Hydronite.Multi.fetch_changes(),
        meta: %{action: "override_multi"}
      )

    assert res.disable_again == :ok
    assert res.hydronite_override_mode == :ok
    assert Enum.map(res.hydronite_changes, & &1.data["label"]) == ["capture_me"]
    assert res.tag_static.meta == %{"action" => "override_multi", "final" => true}
  end
end
