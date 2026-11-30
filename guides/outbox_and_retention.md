# Outbox Delivery & Retention

Hydronite can ship committed audit trees to downstream consumers—webhooks, message brokers, or analytical sinks—and prune old rows once every consumer has processed them.

## Creating an outbox

Register each named consumer in an Ecto migration with `Hydronite.Migrations.create_outbox/2`:

```elixir
defmodule MyApp.Repo.Migrations.AddWebhooksOutbox do
  use Ecto.Migration

  def up do
    Hydronite.Migrations.create_outbox(:webhooks)
  end

  def down do
    Hydronite.Migrations.drop_outbox(:webhooks)
  end
end
```

Each outbox row in `hydronite.outboxes` stores a composite `(last_xact_id, last_transaction_id)` watermark starting at `(0, 0)` plus a JSON `memo` map for consumer state.

## Delivering batches with `Hydronite.process/4`

`Hydronite.process/4` polls committed top-level (`parent_id IS NULL`) transactions in `(xact_id, id)` order, yields chunks to your callback, and updates the watermark after each `:cont` chunk.

Pass `tree: true` when the downstream sink needs nested child transactions alongside the root:

```elixir
defmodule MyApp.Audit.WebhookWorker do
  alias MyApp.Repo

  def drain do
    Hydronite.process(
      Repo,
      :webhooks,
      [
        chunk: 50,
        limit: 200,
        tree: true,
        filter: &filter_order_events/1
      ],
      fn trees, memo ->
        delivered_count = Map.get(memo, "delivered", 0)

        case MyApp.Webhooks.send_batch(trees) do
          :ok ->
            {:cont, memo: %{"delivered" => delivered_count + length(trees)}}

          {:partial_failure, last_ok_tx, _reason} ->
            {:halt,
             last_transaction: last_ok_tx,
             memo: %{"delivered" => delivered_count}}

          {:error, _reason} ->
            :halt
        end
      end
    )
  end

  defp filter_order_events(query) do
    import Ecto.Query

    where(query, [transaction: t], fragment("?->>'action' LIKE 'order_%'", t.meta))
  end
end
```

Because `Hydronite.process/4` defaults to `committed_only: true`, it checks `xact_id < pg_snapshot_xmin(pg_current_snapshot())`. Uncommitted concurrent transactions are skipped until they commit, so a fast writer with a higher `xact_id` never causes an outbox cursor to jump over a slower in-flight transaction.

Notice two operational details:

- If your `:filter` excludes some rows in a batch, advance with `:cont` only when you are happy for the cursor to move past the batch's last returned root, or return `{:halt, last_transaction: tx}` to stop at an exact transaction.
- `pg_snapshot_xmin` is cluster-wide in PostgreSQL, so a long-running write transaction in another database on the same server holds `xmin` back until it finishes.

## Pruning processed history with `Hydronite.purge/2`

Call `Hydronite.purge/2` from a periodic job to delete root transactions that every registered outbox has already passed. Foreign keys cascade deletes to child transactions and `hydronite.changes` rows in one statement:

```elixir
# Keep 30 days of history even after all outboxes have processed it.
{:ok, deleted_roots} = Hydronite.purge(MyApp.Repo, min_age: 30 * 86_400)
```

> #### Warning: `purge/2` when no outboxes exist {: .warning}
>
> `Hydronite.purge/2` delegates to `Hydronite.Query.outbox_done/1`. If `hydronite.outboxes` has zero rows, every committed root transaction matching `:min_age` is considered done and will be deleted. Register your outboxes before scheduling `purge/2`, or always supply `:min_age`.

## Testing outbox consumers in `Ecto.Adapters.SQL.Sandbox`

Inside `Ecto.Adapters.SQL.Sandbox`, test transactions have not committed yet, so their `xact_id` stays at or above `pg_snapshot_xmin`. Pass `committed_only: false` in tests so `Hydronite.process/4` and `Hydronite.Query.outbox_queue/2` see rows written in the same test transaction:

```elixir
Hydronite.transact(
  MyApp.Repo,
  fn -> MyApp.Orders.refund(order, actor, "damaged") end,
  meta: %{action: "order_refunded"}
)

{:ok, outbox} =
  Hydronite.process(
    MyApp.Repo,
    :webhooks,
    [committed_only: false, tree: true],
    fn trees, _memo ->
      send(self(), {:delivered, trees})
      :cont
    end
  )
```
