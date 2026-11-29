defmodule Hydronite.CaptureTriggerTest do
  # async: false because TRUNCATE acquires AccessExclusiveLock
  use Hydronite.DataCase, async: false

  alias Hydronite.Change
  alias Hydronite.Query
  alias Hydronite.Test.CompositeItem
  alias Hydronite.Test.IgnoredItem
  alias Hydronite.Test.Item
  alias Hydronite.Test.NoPkItem
  alias Hydronite.Transaction

  test "captures insert with full data and empty changed list" do
    {:ok, item} =
      Hydronite.transact(
        TestRepo,
        fn -> {:ok, TestRepo.insert!(%Item{name: "apple", count: 5})} end,
        meta: %{op: "insert"}
      )

    [change] = TestRepo.all(Query.changes(item))
    assert change.op == :insert
    assert change.table_prefix == "public"
    assert change.table_name == "items"
    assert change.table_pk == [Integer.to_string(item.id)]
    assert Enum.empty?(change.changed)
    assert change.changed_from == nil
    assert change.data["name"] == "apple"
    assert change.data["count"] == 5
  end

  test "captures update with changed column names and changed_from previous values by default" do
    {:ok, updated} =
      Hydronite.transact(
        TestRepo,
        fn ->
          item = TestRepo.insert!(%Item{name: "pear", count: 1})
          changeset = Ecto.Changeset.change(item, name: "pear_v2", count: 4)
          updated = TestRepo.update!(changeset)
          {:ok, updated}
        end,
        meta: %{op: "update"}
      )

    [_insert, update_change] = TestRepo.all(Query.changes(updated))
    assert update_change.op == :update
    assert update_change.changed == ["count", "name"]
    assert update_change.changed_from == %{"count" => 1, "name" => "pear"}
    assert update_change.data["name"] == "pear_v2"
    assert update_change.data["count"] == 4
  end

  test "detects array additions, removals, and reorderings accurately" do
    {:ok, item} =
      Hydronite.transact(
        TestRepo,
        fn ->
          item = TestRepo.insert!(%Item{name: "arr", tags: []})

          item =
            item
            |> Ecto.Changeset.change(tags: ["a", "b"])
            |> TestRepo.update!()

          item =
            item
            |> Ecto.Changeset.change(tags: ["a"])
            |> TestRepo.update!()

          item =
            item
            |> Ecto.Changeset.change(tags: ["a", "b"])
            |> TestRepo.update!()

          item =
            item
            |> Ecto.Changeset.change(tags: ["b", "a"])
            |> TestRepo.update!()

          {:ok, item}
        end,
        meta: %{op: "arrays"}
      )

    changes = TestRepo.all(Query.changes(item))
    assert Enum.map(changes, & &1.op) == [:insert, :update, :update, :update, :update]

    updates = Enum.drop(changes, 1)

    assert Enum.map(updates, &{&1.changed, &1.changed_from, &1.data["tags"]}) == [
             {["tags"], %{"tags" => []}, ["a", "b"]},
             {["tags"], %{"tags" => ["a", "b"]}, ["a"]},
             {["tags"], %{"tags" => ["a"]}, ["a", "b"]},
             {["tags"], %{"tags" => ["a", "b"]}, ["b", "a"]}
           ]
  end

  test "detects nested jsonb map additions, updates, and key removals" do
    {:ok, item} =
      Hydronite.transact(
        TestRepo,
        fn ->
          item = TestRepo.insert!(%Item{name: "meta", metadata: %{}})

          item =
            item
            |> Ecto.Changeset.change(metadata: %{"a" => 1, "nested" => %{"k" => "v1"}})
            |> TestRepo.update!()

          item =
            item
            |> Ecto.Changeset.change(metadata: %{"a" => 2, "nested" => %{"k" => "v1"}})
            |> TestRepo.update!()

          item =
            item
            |> Ecto.Changeset.change(metadata: %{})
            |> TestRepo.update!()

          {:ok, item}
        end,
        meta: %{op: "jsonb"}
      )

    [_insert, u1, u2, u3] = TestRepo.all(Query.changes(item))
    assert u1.changed == ["metadata"]
    assert u1.changed_from == %{"metadata" => %{}}
    assert u1.data["metadata"] == %{"a" => 1, "nested" => %{"k" => "v1"}}

    assert u2.changed == ["metadata"]
    assert u2.changed_from == %{"metadata" => %{"a" => 1, "nested" => %{"k" => "v1"}}}
    assert u2.data["metadata"] == %{"a" => 2, "nested" => %{"k" => "v1"}}

    assert u3.changed == ["metadata"]
    assert u3.changed_from == %{"metadata" => %{"a" => 2, "nested" => %{"k" => "v1"}}}
    assert u3.data["metadata"] == %{}
  end

  test "tracks NULL to value and value to NULL transitions including filtered columns" do
    {:ok, item} =
      Hydronite.transact(
        TestRepo,
        fn ->
          item = TestRepo.insert!(%Item{name: "nulls", label: nil, secret: nil})

          item =
            item
            |> Ecto.Changeset.change(label: "hello", secret: "s1")
            |> TestRepo.update!()

          item =
            item
            |> Ecto.Changeset.change(label: nil, secret: nil)
            |> TestRepo.update!()

          {:ok, item}
        end,
        meta: %{op: "nulls"}
      )

    [c_ins, c_set, c_clear] = TestRepo.all(Query.changes(item))
    assert c_ins.data["label"] == nil
    assert c_ins.data["secret"] == "[FILTERED]"

    assert c_set.changed == ["label", "secret"]
    assert c_set.changed_from == %{"label" => nil, "secret" => "[FILTERED]"}
    assert c_set.data["label"] == "hello"
    assert c_set.data["secret"] == "[FILTERED]"

    assert c_clear.changed == ["label", "secret"]
    assert c_clear.changed_from == %{"label" => "hello", "secret" => "[FILTERED]"}
    assert c_clear.data["label"] == nil
    assert c_clear.data["secret"] == "[FILTERED]"
  end

  test "tracks upserts only when ON CONFLICT DO UPDATE changes data" do
    {:ok, item} =
      Hydronite.transact(
        TestRepo,
        fn ->
          item = TestRepo.insert!(%Item{name: "upsert_base", count: 1})

          TestRepo.insert!(
            %Item{id: item.id, name: "ignored_conflict", count: 99},
            on_conflict: :nothing
          )

          TestRepo.insert!(
            %Item{id: item.id, name: "upsert_base", count: 1},
            on_conflict: {:replace, [:name, :count]},
            conflict_target: :id
          )

          TestRepo.insert!(
            %Item{id: item.id, name: "upsert_updated", count: 2},
            on_conflict: {:replace, [:name, :count]},
            conflict_target: :id
          )

          {:ok, item}
        end,
        meta: %{op: "upsert"}
      )

    [c_ins, c_upd] = TestRepo.all(Query.changes(item))
    assert c_ins.op == :insert
    assert c_upd.op == :update
    assert c_upd.changed == ["count", "name"]
    assert c_upd.changed_from == %{"count" => 1, "name" => "upsert_base"}
    assert c_upd.data["name"] == "upsert_updated"
    assert c_upd.data["count"] == 2
  end

  test "omits changed_from when store_changed_from is set to false" do
    {:ok, updated} =
      Hydronite.transact(
        TestRepo,
        fn ->
          TestRepo.query!(
            "UPDATE hydronite.triggers SET store_changed_from = false WHERE table_name = 'items'"
          )

          item = TestRepo.insert!(%Item{name: "plum", count: 1})
          changeset = Ecto.Changeset.change(item, count: 2)
          updated = TestRepo.update!(changeset)
          {:ok, updated}
        end,
        meta: %{op: "no_changed_from"}
      )

    [_insert, update_change] = TestRepo.all(Query.changes(updated))
    assert update_change.changed == ["count"]
    assert update_change.changed_from == nil
  end

  test "skips recording an update when no column values actually changed" do
    {:ok, item} =
      Hydronite.transact(
        TestRepo,
        fn ->
          item = TestRepo.insert!(%Item{name: "fig", count: 3})

          from(i in Item, as: :item)
          |> where([item: i], i.id == ^item.id)
          |> TestRepo.update_all(set: [name: "fig"])

          {:ok, item}
        end,
        meta: %{op: "noop_update"}
      )

    changes = TestRepo.all(Query.changes(item))
    assert Enum.map(changes, & &1.op) == [:insert]
  end

  test "omits excluded_columns and skips updates touching only excluded columns" do
    {:ok, item} =
      Hydronite.transact(
        TestRepo,
        fn ->
          item = TestRepo.insert!(%Item{name: "kiwi", ignored_note: "private_1"})
          changeset = Ecto.Changeset.change(item, ignored_note: "private_2")
          updated = TestRepo.update!(changeset)
          {:ok, updated}
        end,
        meta: %{op: "excluded"}
      )

    [insert_change] = TestRepo.all(Query.changes(item))
    refute Map.has_key?(insert_change.data, "ignored_note")
  end

  test "redacts filtered_columns and ignores unknown column names in filtered_columns" do
    {:ok, updated} =
      Hydronite.transact(
        TestRepo,
        fn ->
          TestRepo.query!(
            "UPDATE hydronite.triggers SET filtered_columns = ARRAY['secret', 'does_not_exist']::varchar[] WHERE table_name = 'items'"
          )

          item = TestRepo.insert!(%Item{name: "lime", secret: "s1"})
          changeset = Ecto.Changeset.change(item, secret: "s2")
          updated = TestRepo.update!(changeset)
          {:ok, updated}
        end,
        meta: %{op: "filtered"}
      )

    [insert_change, update_change] = TestRepo.all(Query.changes(updated))
    assert insert_change.data["secret"] == "[FILTERED]"
    refute Map.has_key?(insert_change.data, "does_not_exist")
    assert update_change.data["secret"] == "[FILTERED]"
    assert update_change.changed == ["secret"]
    assert update_change.changed_from == %{"secret" => "[FILTERED]"}
    refute Map.has_key?(update_change.changed_from, "does_not_exist")
  end

  test "captures delete and records table_pk across insert, update, and delete" do
    {:ok, item} =
      Hydronite.transact(
        TestRepo,
        fn ->
          item = TestRepo.insert!(%Item{name: "melon", count: 9})
          changeset = Ecto.Changeset.change(item, count: 10)
          updated = TestRepo.update!(changeset)
          TestRepo.delete!(updated)
          {:ok, updated}
        end,
        meta: %{op: "delete"}
      )

    pk = [Integer.to_string(item.id)]
    [insert_change, update_change, delete_change] = TestRepo.all(Query.changes(item))
    assert insert_change.op == :insert
    assert insert_change.table_pk == pk
    assert update_change.op == :update
    assert update_change.table_pk == pk
    assert delete_change.op == :delete
    assert delete_change.table_pk == pk
    assert delete_change.data["name"] == "melon"
    assert delete_change.data["count"] == 10
    assert Enum.empty?(delete_change.changed)
    assert delete_change.changed_from == nil
  end

  test "writes across multiple tables in nested transactions link accurately" do
    {:ok, :ok} =
      Hydronite.transact(
        TestRepo,
        fn ->
          item = TestRepo.insert!(%Item{name: "multi_item"})
          TestRepo.insert!(%NoPkItem{label: "multi_no_pk"})

          {:ok, :ok} =
            Hydronite.transact(
              TestRepo,
              fn ->
                comp = TestRepo.insert!(%CompositeItem{tenant_key: "m", code: 1, label: "v1"})
                changeset = Ecto.Changeset.change(comp, label: "v2")
                TestRepo.update!(changeset)
                TestRepo.delete!(item)
                {:ok, :ok}
              end,
              meta: %{step: "inner_multi"}
            )

          TestRepo.insert!(%NoPkItem{label: "multi_after"})
          {:ok, :ok}
        end,
        meta: %{step: "outer_multi"}
      )

    [outer_tx, inner_tx] =
      Query.transactions(preload: true)
      |> order_by([transaction: t], asc: t.id)
      |> TestRepo.all()

    assert Enum.map(outer_tx.changes, &{&1.table_name, &1.op}) == [
             {"items", :insert},
             {"no_pk_items", :insert},
             {"no_pk_items", :insert}
           ]

    assert Enum.map(inner_tx.changes, &{&1.table_name, &1.op}) == [
             {"composite_items", :insert},
             {"composite_items", :update},
             {"items", :delete}
           ]
  end

  test "copies composite and empty primary_key_columns into table_pk across custom schemas" do
    {:ok, composite} =
      Hydronite.transact(
        TestRepo,
        fn ->
          composite =
            TestRepo.insert!(%CompositeItem{tenant_key: "t1", code: 42, label: "first"})

          TestRepo.insert!(%NoPkItem{label: "no_pk"})
          {:ok, composite}
        end,
        meta: %{op: "pks"}
      )

    [tx] = TestRepo.all(Query.transactions(preload: true))
    [composite_change, no_pk_change] = tx.changes

    assert composite_change.table_prefix == "custom_app"
    assert composite_change.table_name == "composite_items"
    assert composite_change.table_pk == ["t1", "42"]

    assert no_pk_change.table_prefix == "public"
    assert no_pk_change.table_name == "no_pk_items"
    assert no_pk_change.table_pk == nil

    assert [loaded] = TestRepo.all(Query.changes(composite))
    assert loaded.id == composite_change.id
  end

  test "captures bulk Repo.insert_all and Repo.update_all statements" do
    {:ok, :done} =
      Hydronite.transact(
        TestRepo,
        fn ->
          TestRepo.insert_all(Item, [
            %{name: "b1", count: 1},
            %{name: "b2", count: 2}
          ])

          from(i in Item, as: :item)
          |> where([item: i], i.name == "b1")
          |> TestRepo.update_all(inc: [count: 10])

          {:ok, :done}
        end,
        meta: %{op: "bulk"}
      )

    [tx] = TestRepo.all(Query.transactions(preload: true))
    assert Enum.map(tx.changes, & &1.op) == [:insert, :insert, :update]
    assert List.last(tx.changes).changed_from == %{"count" => 1}
    assert List.last(tx.changes).data["count"] == 11
  end

  test "trigger fails clearly when trigger row is missing or transaction_id setting is non-numeric" do
    missing_trigger_err =
      assert_raise Postgrex.Error, fn ->
        Hydronite.transact(
          TestRepo,
          fn ->
            TestRepo.query!("DELETE FROM hydronite.triggers WHERE table_name = 'items'")
            {:ok, TestRepo.insert!(%Item{name: "boom"})}
          end,
          meta: %{op: "missing_trigger"}
        )
      end

    assert Exception.message(missing_trigger_err) =~ "has no trigger record in hydronite.triggers"

    invalid_tx_err =
      assert_raise Postgrex.Error, fn ->
        TestRepo.query!("SELECT set_config('hydronite.transaction_id', 'not_a_number', true)")
        TestRepo.insert!(%Item{name: "boom"})
      end

    assert Exception.message(invalid_tx_err) =~ "invalid active transaction not_a_number"
  end

  test "Transaction and Change structs encode cleanly with JSON and Jason" do
    {:ok, item} =
      Hydronite.transact(
        TestRepo,
        fn -> {:ok, TestRepo.insert!(%Item{name: "json_item", tags: ["t"]})} end,
        meta: %{actor: "user_1"}
      )

    [tx] = TestRepo.all(Query.transactions())
    [change] = TestRepo.all(Query.changes(item))

    decoded_tx_json =
      tx
      |> JSON.encode!()
      |> JSON.decode!()

    decoded_tx_jason =
      tx
      |> Jason.encode!()
      |> Jason.decode!()

    assert decoded_tx_json == decoded_tx_jason
    assert decoded_tx_json["id"] == tx.id
    assert decoded_tx_json["meta"] == %{"actor" => "user_1"}
    refute Map.has_key?(decoded_tx_json, "changes")

    decoded_ch_json =
      change
      |> JSON.encode!()
      |> JSON.decode!()

    decoded_ch_jason =
      change
      |> Jason.encode!()
      |> Jason.decode!()

    assert decoded_ch_json == decoded_ch_jason
    assert decoded_ch_json["op"] == "insert"
    assert decoded_ch_json["transaction_id"] == tx.id
    assert decoded_ch_json["table_pk"] == [Integer.to_string(item.id)]

    manual_change = %Change{
      id: 1,
      transaction_id: 2,
      op: :update,
      table_prefix: "public",
      table_name: "items",
      table_pk: ["1"],
      data: %{"name" => "new"},
      changed: ["name"],
      changed_from: %{"name" => "old"}
    }

    assert manual_change
           |> Jason.encode!()
           |> Jason.decode!() == %{
             "id" => 1,
             "transaction_id" => 2,
             "op" => "update",
             "table_prefix" => "public",
             "table_name" => "items",
             "table_pk" => ["1"],
             "data" => %{"name" => "new"},
             "changed" => ["name"],
             "changed_from" => %{"name" => "old"}
           }

    assert %Transaction{id: 2, parent_id: nil, root_id: 2, depth: 0, meta: %{}}
           |> JSON.encode!()
           |> JSON.decode!()
           |> Map.get("id") == 2
  end

  test "handles unicode, SQL punctuation, nil array entries, negative counts, and deep JSONB values" do
    unicode_name = "🍕 café 日本語 O'Brien \"quoted\" $$dollar$$ \\backslash"
    deep_meta = %{"nest" => %{"a" => [1, nil, true, "€"], "b" => %{"empty" => ""}}}

    {:ok, item} =
      Hydronite.transact(
        TestRepo,
        fn ->
          item =
            TestRepo.insert!(%Item{
              name: unicode_name,
              label: "",
              count: -42,
              tags: [nil, "first", "second"],
              metadata: deep_meta
            })

          changeset =
            Ecto.Changeset.change(item,
              name: "updated_" <> unicode_name,
              count: 0,
              tags: ["only"]
            )

          {:ok, TestRepo.update!(changeset)}
        end,
        meta: %{
          actor: %{"id" => 99, "roles" => ["admin", "owner"]},
          nested: %{"note" => unicode_name}
        }
      )

    [tx] = TestRepo.all(Query.transactions(preload: true))
    assert tx.meta["nested"]["note"] == unicode_name

    [insert_change, update_change] = TestRepo.all(Query.changes(item))
    assert insert_change.data["name"] == unicode_name
    assert insert_change.data["label"] == ""
    assert insert_change.data["count"] == -42
    assert insert_change.data["tags"] == [nil, "first", "second"]
    assert insert_change.data["metadata"] == deep_meta

    assert update_change.changed == ["count", "name", "tags"]

    assert update_change.changed_from == %{
             "count" => -42,
             "name" => unicode_name,
             "tags" => [nil, "first", "second"]
           }

    assert update_change.data["count"] == 0
    assert update_change.data["tags"] == ["only"]
  end

  test "captures sequential multi-step updates and bulk Repo.delete_all across nested transactions" do
    {:ok, item} =
      Hydronite.transact(
        TestRepo,
        fn ->
          item = TestRepo.insert!(%Item{name: "v1", label: "l1", count: 1})

          {:ok, v2} =
            Hydronite.transact(
              TestRepo,
              fn ->
                changeset = Ecto.Changeset.change(item, name: "v2", count: 2)
                {:ok, TestRepo.update!(changeset)}
              end,
              meta: %{stage: "step_one"}
            )

          {:ok, v3} =
            Hydronite.transact(
              TestRepo,
              fn ->
                changeset = Ecto.Changeset.change(v2, label: "l3", count: 3)
                {:ok, TestRepo.update!(changeset)}
              end,
              meta: %{stage: "step_two"}
            )

          {1, nil} =
            from(i in Item, as: :item)
            |> where([item: i], i.id == ^v3.id)
            |> TestRepo.delete_all()

          {:ok, v3}
        end,
        meta: %{stage: "root"}
      )

    [c1, c2, c3, c4] = TestRepo.all(Query.changes(item, preload: true))

    assert Enum.map([c1, c2, c3, c4], &{&1.op, &1.transaction.meta["stage"]}) == [
             {:insert, "root"},
             {:update, "step_one"},
             {:update, "step_two"},
             {:delete, "root"}
           ]

    assert c2.changed == ["count", "name"]
    assert c2.changed_from == %{"count" => 1, "name" => "v1"}
    assert c3.changed == ["count", "label"]
    assert c3.changed_from == %{"count" => 2, "label" => "l1"}
    assert c4.data["label"] == "l3"
    assert c4.data["count"] == 3
  end

  test "blocks TRUNCATE while capture is active and allows it only when ignored or bypassed" do
    Hydronite.transact(
      TestRepo,
      fn ->
        TestRepo.insert!(%Item{name: "keep_me"})
        TestRepo.insert!(%IgnoredItem{label: "ign_1"})
        {:ok, :seeded}
      end,
      meta: %{op: "seed"}
    )

    outside_err =
      assert_raise Postgrex.Error, fn ->
        TestRepo.query!("TRUNCATE public.items")
      end

    assert outside_err.postgres.code == :restrict_violation
    assert Exception.message(outside_err) =~ "TRUNCATE on table public.items is not allowed"

    inside_err =
      assert_raise Postgrex.Error, fn ->
        Hydronite.transact(
          TestRepo,
          fn ->
            TestRepo.query!("TRUNCATE public.items")
            {:ok, :unreachable}
          end,
          meta: %{op: "truncate_attempt"}
        )
      end

    assert inside_err.postgres.code == :restrict_violation

    TestRepo.query!("TRUNCATE public.ignored_items")
    assert TestRepo.aggregate(IgnoredItem, :count) == 0

    override_err =
      assert_raise Postgrex.Error, fn ->
        Hydronite.transact(
          TestRepo,
          fn ->
            Hydronite.override_mode(TestRepo, to: :capture)
            TestRepo.query!("TRUNCATE public.ignored_items")
            {:ok, :unreachable}
          end,
          meta: %{op: "truncate_override_capture"}
        )
      end

    assert override_err.postgres.code == :restrict_violation

    Hydronite.without_capture(TestRepo, fn ->
      TestRepo.query!("TRUNCATE public.items")
    end)

    assert TestRepo.aggregate(Item, :count) == 0

    missing_err =
      assert_raise Postgrex.Error, fn ->
        TestRepo.query!("DELETE FROM hydronite.triggers WHERE table_name = 'items'")
        TestRepo.query!("TRUNCATE public.items")
      end

    assert Exception.message(missing_err) =~ "has no trigger record in hydronite.triggers"
  end
end
