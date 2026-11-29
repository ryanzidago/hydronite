defmodule Hydronite.OutboxTest do
  use Hydronite.DataCase, async: true

  doctest Hydronite.Outbox

  alias Hydronite.Outbox
  alias Hydronite.Query
  alias Hydronite.Test.Item
  alias Hydronite.Transaction

  test "Outbox changeset/2 and advance_changeset/3 validate cursors and memo" do
    outbox = %Outbox{name: "webhooks", last_xact_id: 0, last_transaction_id: 0, memo: %{}}

    valid =
      Outbox.changeset(outbox, %{last_xact_id: 10, last_transaction_id: 4, memo: %{"k" => 1}})

    assert valid.valid?

    neg_xact = Outbox.changeset(outbox, %{last_xact_id: -1})
    refute neg_xact.valid?

    neg_tx = Outbox.changeset(outbox, %{last_transaction_id: -1})
    refute neg_tx.valid?

    nil_memo = Outbox.changeset(outbox, %{memo: nil})
    refute nil_memo.valid?

    tx1 = %Transaction{id: 12, xact_id: 500}
    tx2 = %Transaction{id: 15, xact_id: 501}

    cs_single = Outbox.advance_changeset(outbox, tx1)
    assert Ecto.Changeset.get_change(cs_single, :last_xact_id) == 500
    assert Ecto.Changeset.get_change(cs_single, :last_transaction_id) == 12
    assert Ecto.Changeset.get_field(cs_single, :memo) == %{}

    cs_list = Outbox.advance_changeset(outbox, [tx1, tx2], %{"page" => 2})
    assert Ecto.Changeset.get_change(cs_list, :last_xact_id) == 501
    assert Ecto.Changeset.get_change(cs_list, :last_transaction_id) == 15
    assert Ecto.Changeset.get_change(cs_list, :memo) == %{"page" => 2}
  end

  test "outbox_queue/2 returns roots in (xact_id, id) order without skipping same-xact roots" do
    TestRepo.query!("INSERT INTO hydronite.outboxes (name) VALUES ('feed'), ('other')")

    {:ok, _} =
      Hydronite.transact(
        TestRepo,
        fn ->
          TestRepo.insert!(%Item{name: "r1"})
          {:ok, :ok}
        end,
        meta: %{seq: 1}
      )

    {:ok, _} =
      Hydronite.transact(
        TestRepo,
        fn ->
          TestRepo.insert!(%Item{name: "r2"})

          Hydronite.transact(
            TestRepo,
            fn ->
              TestRepo.insert!(%Item{name: "r2_child"})
              {:ok, :ok}
            end,
            meta: %{seq: 21}
          )
        end,
        meta: %{seq: 2}
      )

    {:ok, _} =
      Hydronite.transact(
        TestRepo,
        fn ->
          TestRepo.insert!(%Item{name: "r3"})
          {:ok, :ok}
        end,
        meta: %{seq: 3}
      )

    feed_outbox = TestRepo.one!(Query.outbox("feed"))
    assert feed_outbox.name == "feed"

    Enum.each([nil, true, false, 123], fn bad_name ->
      assert_raise FunctionClauseError, fn -> Query.outbox(bad_name) end
    end)

    Enum.each([:invalid_opts], fn bad_opts ->
      assert_raise FunctionClauseError, fn -> Query.outbox(:feed, bad_opts) end
    end)

    Enum.each([0, :bad], fn bad_limit ->
      assert_raise CaseClauseError, fn -> Query.outbox_queue(feed_outbox, limit: bad_limit) end
    end)

    Enum.each([-1, :bad], fn bad_min_age ->
      assert_raise CaseClauseError, fn ->
        Query.outbox_queue(feed_outbox, min_age: bad_min_age)
      end
    end)

    assert Enum.empty?(TestRepo.all(Query.outbox_queue(feed_outbox)))

    assert Enum.count(
             TestRepo.all(Query.outbox_queue(feed_outbox, min_age: 0, committed_only: false))
           ) == 3

    assert Enum.count(
             TestRepo.all(Query.outbox_queue(feed_outbox, min_age: false, committed_only: false))
           ) == 3

    [first_tx] = TestRepo.all(Query.outbox_queue(feed_outbox, committed_only: false, limit: 1))
    assert first_tx.meta == %{"seq" => 1}
    assert Enum.map(first_tx.changes, & &1.data["name"]) == ["r1"]

    feed_outbox =
      feed_outbox
      |> Outbox.advance_changeset(first_tx)
      |> TestRepo.update!()

    remaining =
      TestRepo.all(
        Query.outbox_queue(feed_outbox, committed_only: false, limit: nil, preload: false)
      )

    assert Enum.map(remaining, & &1.meta["seq"]) == [2, 3]
    assert match?(%Ecto.Association.NotLoaded{}, hd(remaining).changes)

    unlimited =
      TestRepo.all(Query.outbox_queue(feed_outbox, committed_only: false, limit: false))

    assert Enum.count(unlimited) == 2

    future_filtered =
      TestRepo.all(Query.outbox_queue(feed_outbox, committed_only: false, min_age: 60))

    assert Enum.empty?(future_filtered)
  end

  test "outbox_done/1 respects minimum watermark across multiple outboxes and min_age" do
    TestRepo.query!("INSERT INTO hydronite.outboxes (name) VALUES ('fast'), ('slow')")

    {:ok, _} =
      Hydronite.transact(
        TestRepo,
        fn ->
          TestRepo.insert!(%Item{name: "a"})

          Hydronite.transact(
            TestRepo,
            fn ->
              TestRepo.insert!(%Item{name: "a_child"})
              {:ok, :ok}
            end,
            meta: %{name: "a_child"}
          )
        end,
        meta: %{name: "a"}
      )

    {:ok, _} =
      Hydronite.transact(
        TestRepo,
        fn ->
          TestRepo.insert!(%Item{name: "b"})
          {:ok, :ok}
        end,
        meta: %{name: "b"}
      )

    [tx_a, tx_b] =
      Query.roots()
      |> order_by([transaction: t], asc: t.id)
      |> TestRepo.all()

    fast = TestRepo.one!(Query.outbox(:fast))
    slow = TestRepo.one!(Query.outbox(:slow))
    assert fast.name == "fast"
    assert slow.name == "slow"

    fast
    |> Outbox.advance_changeset([tx_a, tx_b])
    |> TestRepo.update!()

    slow
    |> Outbox.advance_changeset(tx_a)
    |> TestRepo.update!()

    assert Enum.empty?(TestRepo.all(Query.outbox_done()))

    done = TestRepo.all(Query.outbox_done(committed_only: false))
    assert Enum.map(done, & &1.id) == [tx_a.id]

    assert Enum.empty?(TestRepo.all(Query.outbox_done(committed_only: false, min_age: 60)))

    assert Enum.map(TestRepo.all(Query.outbox_done(committed_only: false, min_age: 0)), & &1.id) ==
             [tx_a.id]

    {deleted, nil} = TestRepo.delete_all(Query.outbox_done(committed_only: false))
    assert deleted == 1

    [remaining_root] = TestRepo.all(Query.transactions())
    assert remaining_root.id == tx_b.id
  end

  test "outbox_done/1 matches all roots when no outboxes exist" do
    {:ok, _} =
      Hydronite.transact(
        TestRepo,
        fn ->
          TestRepo.insert!(%Item{name: "orphan"})
          {:ok, :ok}
        end,
        meta: %{name: "orphan"}
      )

    [done_tx] = TestRepo.all(Query.outbox_done(committed_only: false))
    assert done_tx.meta == %{"name" => "orphan"}

    assert {:ok, 1} = Hydronite.purge(TestRepo, committed_only: false)
    assert Enum.empty?(TestRepo.all(Query.transactions()))
  end

  test "process/4 polls in chunks, supports tree: true, filter, memo, halt, and validates opts" do
    TestRepo.query!("INSERT INTO hydronite.outboxes (name) VALUES ('worker')")

    {:ok, _} =
      Hydronite.transact(
        TestRepo,
        fn ->
          TestRepo.insert!(%Item{name: "p1"})
          {:ok, :ok}
        end,
        meta: %{seq: 1, tag: "keep"}
      )

    {:ok, _} =
      Hydronite.transact(
        TestRepo,
        fn ->
          TestRepo.insert!(%Item{name: "p2"})
          {:ok, :ok}
        end,
        meta: %{seq: 2, tag: "skip"}
      )

    {:ok, _} =
      Hydronite.transact(
        TestRepo,
        fn ->
          TestRepo.insert!(%Item{name: "p3"})

          Hydronite.transact(
            TestRepo,
            fn ->
              TestRepo.insert!(%Item{name: "p3_child"})
              {:ok, :ok}
            end,
            meta: %{seq: 31}
          )
        end,
        meta: %{seq: 3, tag: "keep"}
      )

    {:ok, _} =
      Hydronite.transact(
        TestRepo,
        fn ->
          TestRepo.insert!(%Item{name: "p4"})
          {:ok, :ok}
        end,
        meta: %{seq: 4, tag: "keep"}
      )

    filter_fun = fn query ->
      where(query, [transaction: t], fragment("? ->> 'tag' = 'keep'", t.meta))
    end

    assert {:halt, halted_memo_only} =
             Hydronite.process(
               TestRepo,
               :worker,
               [committed_only: false, limit: 2, filter: filter_fun],
               fn [tx], memo ->
                 assert memo == %{}
                 assert match?(%Ecto.Association.NotLoaded{}, tx.children)
                 {:halt, memo: %{"paused_on" => tx.meta["seq"]}}
               end
             )

    assert halted_memo_only.memo == %{"paused_on" => 1}
    assert halted_memo_only.last_transaction_id == 0

    assert {:halt, halted_plain} =
             Hydronite.process(TestRepo, :worker, [committed_only: false], fn _chunk, memo ->
               assert memo == %{"paused_on" => 1}
               :halt
             end)

    assert halted_plain.last_transaction_id == 0

    assert {:halt, halted_partial} =
             Hydronite.process(
               TestRepo,
               :worker,
               [committed_only: false, chunk: 2, filter: filter_fun],
               fn [tx1, _tx2], _memo ->
                 {:halt, last_transaction: tx1, memo: %{"step" => "partial"}}
               end
             )

    assert halted_partial.memo == %{"step" => "partial"}
    assert halted_partial.last_transaction_id > 0

    parent_pid = self()

    assert {:ok, done_outbox} =
             Hydronite.process(
               TestRepo,
               "worker",
               [committed_only: false, chunk: 1, limit: 1, tree: true, filter: filter_fun],
               fn [tree], memo ->
                 send(parent_pid, {:tree_seen, tree, memo})
                 next_count = Map.get(memo, "seen", 0) + 1
                 {:cont, memo: %{"seen" => next_count}}
               end
             )

    assert done_outbox.memo == %{"seen" => 2}

    assert_received {:tree_seen, tree3, %{"step" => "partial"}}
    assert tree3.meta["seq"] == 3
    assert [child3] = tree3.children
    assert child3.meta["seq"] == 31
    assert Enum.map(child3.changes, & &1.data["name"]) == ["p3_child"]

    assert_received {:tree_seen, tree4, %{"seen" => 1}}
    assert tree4.meta["seq"] == 4
    assert Enum.empty?(tree4.children)

    assert {:ok, _idle} =
             Hydronite.process(
               TestRepo,
               :worker,
               [committed_only: false, preload: false],
               fn _chunk, _memo -> flunk("unexpected chunk") end
             )

    assert_raise ArgumentError, ~r/outbox :missing does not exist/, fn ->
      Hydronite.process(TestRepo, :missing, [committed_only: false], fn _c, _m -> :cont end)
    end

    assert_raise ArgumentError, ~r/expected :chunk to be a positive integer/, fn ->
      Hydronite.process(TestRepo, :worker, [chunk: 0], fn _c, _m -> :cont end)
    end

    assert_raise ArgumentError, ~r/expected :tree to be a boolean/, fn ->
      Hydronite.process(TestRepo, :worker, [tree: :yes], fn _c, _m -> :cont end)
    end

    assert_raise ArgumentError, ~r/expected :filter to be a 1-arity function/, fn ->
      Hydronite.process(TestRepo, :worker, [filter: :bad], fn _c, _m -> :cont end)
    end

    assert_raise ArgumentError, ~r/expected :preload to be a boolean/, fn ->
      Hydronite.process(TestRepo, :worker, [preload: :yes], fn _c, _m -> :cont end)
    end

    Enum.each([123], fn bad_repo ->
      assert_raise FunctionClauseError, fn ->
        Hydronite.process(bad_repo, :worker, fn _c, _m -> :cont end)
      end
    end)

    Enum.each([nil, true, false, 123], fn bad_name ->
      assert_raise FunctionClauseError, fn ->
        Hydronite.process(TestRepo, bad_name, fn _c, _m -> :cont end)
      end
    end)

    Enum.each([:bad_opts], fn bad_opts ->
      assert_raise FunctionClauseError, fn ->
        Hydronite.process(TestRepo, :worker, bad_opts, fn _c, _m -> :cont end)
      end
    end)

    Enum.each([:bad_fun], fn bad_fun ->
      assert_raise FunctionClauseError, fn ->
        Hydronite.process(TestRepo, :worker, [], bad_fun)
      end
    end)

    Enum.each([:oops, {:cont, :not_a_list}, {:invalid, []}], fn bad_return ->
      assert_raise ArgumentError, ~r/expected :cont, :halt/, fn ->
        TestRepo.query!(
          "UPDATE hydronite.outboxes SET last_xact_id = '0'::xid8, last_transaction_id = 0"
        )

        Hydronite.process(TestRepo, :worker, [committed_only: false], fn _c, _m -> bad_return end)
      end
    end)

    TestRepo.query!(
      "UPDATE hydronite.outboxes SET last_xact_id = '0'::xid8, last_transaction_id = 0, memo = '{}'::jsonb"
    )

    {:ok, cont_outbox} =
      Hydronite.process(
        TestRepo,
        :worker,
        [committed_only: false, chunk: 2, limit: 2, filter: filter_fun],
        fn chunk, _memo ->
          send(parent_pid, {:cont_chunk, Enum.map(chunk, & &1.meta["seq"])})
          :cont
        end
      )

    assert_received {:cont_chunk, [1, 3]}
    assert_received {:cont_chunk, [4]}
    refute_received {:cont_chunk, [3, 4]}

    last_keep_root =
      Query.roots()
      |> where([transaction: t], fragment("? ->> 'tag' = 'keep'", t.meta))
      |> order_by([transaction: t], desc: t.xact_id, desc: t.id)
      |> limit(1)
      |> TestRepo.one!()

    assert cont_outbox.last_transaction_id == last_keep_root.id
  end
end
