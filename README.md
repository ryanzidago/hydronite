# Hydronite

Nested-transaction PostgreSQL audit trails for Elixir and Ecto.

Hydronite records every `INSERT`, `UPDATE`, and `DELETE` on covered tables through PostgreSQL triggers and ties each change to an explicit audited transaction (`Hydronite.Transaction`). Calls to `Hydronite.transact/3` nest inside Ecto transactions with zero PostgreSQL savepoints by default (avoiding Postgres's 64-subtransaction overflow limit): each nested call keeps its own metadata, links to its `parent_id` and `root_id`, and opts into partial rollback with `savepoint: true` when needed.

## Installation

Add `hydronite` to your dependencies in `mix.exs`:

```elixir
def deps do
  [
    {:hydronite, github: "ryanzidago/hydronite"}
  ]
end
```

Run `Hydronite.Migrations.up/1` and install triggers on the tables you want to audit:

```elixir
defmodule MyApp.Repo.Migrations.InstallHydronite do
  use Ecto.Migration

  def up do
    Hydronite.Migrations.up()

    for table <- [:orders, :refunds, :products, :loyalty_accounts] do
      Hydronite.Migrations.create_trigger(table)
    end
  end

  def down do
    for table <- [:loyalty_accounts, :products, :refunds, :orders] do
      Hydronite.Migrations.drop_trigger(table)
    end

    Hydronite.Migrations.down()
  end
end
```

### Custom schema

By default Hydronite stores its tables in the `"hydronite"` PostgreSQL schema. To rename it app-wide:

```elixir
# config/config.exs
config :hydronite, default_prefix: "audit_log"
```

You can also pass `prefix: "audit_log"` per call to override the configured default.

### Add a helper on your Repo

Wrapping `Hydronite.transact/3` on your `Repo` gives your application a single entry point shaped like `c:Ecto.Repo.transact/2`:

```elixir
defmodule MyApp.Repo do
  use Ecto.Repo,
    otp_app: :my_app,
    adapter: Ecto.Adapters.Postgres

  # ...

  @doc "Runs `fun` inside an audited Hydronite transaction."
  @spec audit_transact((-> {:ok, result} | {:error, reason}), list(Hydronite.transact_option())) ::
          {:ok, result} | {:error, reason}
        when result: term(), reason: term()
  def audit_transact(fun, opts \\ []) do
    Hydronite.transact(__MODULE__, fun, opts)
  end

  # ...
end
```

## Example: refunding an order

Suppose support agent Maya Chen (`usr_42`) refunds order `#1042` because the parcel arrived damaged.

Refunding an order writes directly to `orders` and `refunds`, then triggers two side effects in other modules: returning the items to stock and revoking the loyalty points earned on the order. `Inventory.restock/1` and `Loyalty.revoke_points/1` each wrap their own writes in `Repo.audit_transact/2` because warehouse staff and admins also call them directly.

```elixir
defmodule MyApp.Orders do
  alias MyApp.Inventory
  alias MyApp.Loyalty
  alias MyApp.Order
  alias MyApp.Refund
  alias MyApp.Repo

  def refund(order, actor, reason) do
    Repo.audit_transact(
      fn ->
        with {:ok, order} <- Repo.update(Order.mark_refunded(order)),
             {:ok, refund} <- Repo.insert(Refund.new(order, reason)),
             {:ok, _product} <- Inventory.restock(order),
             {:ok, _account} <- Loyalty.revoke_points(order) do
          {:ok, %{order: order, refund: refund}}
        end
      end,
      meta: %{
        actor: %{type: "user", id: actor.id, name: actor.name},
        action: "refund_order",
        reason: reason
      }
    )
  end
end

defmodule MyApp.Inventory do
  alias MyApp.Product
  alias MyApp.Repo

  def restock(order) do
    Repo.audit_transact(
      fn -> Repo.update(Product.add_stock(order.product_id, order.quantity)) end,
      meta: %{action: "restock_items", warehouse: "berlin"}
    )
  end
end

defmodule MyApp.Loyalty do
  alias MyApp.LoyaltyAccount
  alias MyApp.Repo

  def revoke_points(order) do
    Repo.audit_transact(
      fn -> Repo.update(LoyaltyAccount.deduct_points(order.customer_id, order.points_earned)) end,
      meta: %{action: "revoke_points", delta: -order.points_earned}
    )
  end
end
```

Calling `MyApp.Orders.refund(order, %{id: "usr_42", name: "Maya Chen"}, "damaged_in_transit")` runs everything in a single PostgreSQL transaction (`xact_id = 84219`).

### What gets recorded

#### `hydronite.transactions`

| `id` | `parent_id` | `root_id` | `depth` | `xact_id` | `meta` |
| --- | --- | --- | --- | --- | --- |
| `101` | `NULL` | `101` | `0` | `84219` | `{"actor": {"type": "user", "id": "usr_42", "name": "Maya Chen"}, "action": "refund_order", "reason": "damaged_in_transit"}` |
| `102` | `101` | `101` | `1` | `84219` | `{"action": "restock_items", "warehouse": "berlin"}` |
| `103` | `101` | `101` | `1` | `84219` | `{"action": "revoke_points", "delta": -45}` |

#### `hydronite.changes`

| `id` | `transaction_id` | `op` | `table_name` | `table_pk` | `changed` | `changed_from` |
| --- | --- | --- | --- | --- | --- | --- |
| `501` | `101` | `update` | `orders` | `{"1042"}` | `{"status"}` | `{"status": "paid"}` |
| `502` | `101` | `insert` | `refunds` | `{"88"}` | `{}` | `NULL` |
| `503` | `102` | `update` | `products` | `{"7"}` | `{"stock"}` | `{"stock": 12}` |
| `504` | `103` | `update` | `loyalty_accounts` | `{"19"}` | `{"points"}` | `{"points": 350}` |

Each `hydronite.changes` row also stores the full row snapshot in `data` (post-write for `insert`/`update`, pre-delete for `delete`), `table_prefix`, and `xact_id`. Passing `savepoint: true` on a nested call wraps it in a PostgreSQL savepoint so returning `{:error, reason}` rolls back only that subtree while keeping the outer transaction intact.

Together, those rows form one transaction tree:

```text
#101 refund_order (depth: 0, actor: Maya Chen)
├── UPDATE orders/1042            status: "paid" -> "refunded"
├── INSERT refunds/88
├── #102 restock_items (depth: 1, warehouse: "berlin")
│   └── UPDATE products/7         stock: 12 -> 14
└── #103 revoke_points (depth: 1, delta: -45)
    └── UPDATE loyalty_accounts/19  points: 350 -> 305
```

## Querying history

Use `Hydronite.Query` to load top-level activity feeds, nested transaction trees, or the full change history of a single record:

```elixir
# Paginate top-level actions, then load their full nested trees with changes.
roots = MyApp.Repo.all(Hydronite.Query.roots())

trees =
  roots
  |> Enum.map(& &1.id)
  |> Hydronite.Query.tree(preload: true)
  |> MyApp.Repo.all()
  |> Hydronite.Query.nest()
```

`Hydronite.Query.nest/1` returns root `%Hydronite.Transaction{}` structs with each scope's own `changes` and recursive `children` ordered by `id`:

```elixir
[
  %Hydronite.Transaction{
    id: 101,
    parent_id: nil,
    root_id: 101,
    depth: 0,
    xact_id: 84219,
    meta: %{"action" => "refund_order", "actor" => %{"id" => "usr_42", ...}, "reason" => "damaged_in_transit"},
    changes: [
      %Hydronite.Change{id: 501, op: :update, table_name: "orders", table_pk: ["1042"], changed: ["status"], changed_from: %{"status" => "paid"}, ...},
      %Hydronite.Change{id: 502, op: :insert, table_name: "refunds", table_pk: ["88"], ...}
    ],
    children: [
      %Hydronite.Transaction{
        id: 102,
        parent_id: 101,
        root_id: 101,
        depth: 1,
        meta: %{"action" => "restock_items", "warehouse" => "berlin"},
        changes: [%Hydronite.Change{id: 503, op: :update, table_name: "products", table_pk: ["7"], ...}],
        children: []
      },
      %Hydronite.Transaction{
        id: 103,
        parent_id: 101,
        root_id: 101,
        depth: 1,
        meta: %{"action" => "revoke_points", "delta" => -45},
        changes: [%Hydronite.Change{id: 504, op: :update, table_name: "loyalty_accounts", table_pk: ["19"], ...}],
        children: []
      }
    ]
  }
]
```

```elixir
# Read every recorded change for one order, with each change's exact transaction.
order_history =
  order
  |> Hydronite.Query.changes(preload: true)
  |> MyApp.Repo.all()
```

## Auditing events without row changes

Compliance trails often need records of sensitive actions that write no database rows: viewing a customer's billing details, revealing masked contact information, or clicking to export a VAT report.

Because `Hydronite.transact/3` defaults to `empty: :keep`, wrapping the real read or export check in `Repo.audit_transact/2` records the transaction even when zero row changes occur. If authorisation or the underlying lookup returns `{:error, reason}`, the transaction rolls back so no false access record is saved; if it succeeds, the entry flows through `Hydronite.Query.roots/1` and outbox workers like any other transaction (`changes: []`).

```elixir
defmodule MyApp.Billing do
  alias MyApp.Repo

  def view_customer_billing(customer_id, actor) do
    Repo.audit_transact(
      fn -> fetch_customer_billing(customer_id, actor) end,
      meta: %{
        actor: %{type: "user", id: actor.id, name: actor.name},
        action: "viewed_customer_billing",
        customer_id: customer_id
      }
    )
  end
end
```

When support agent Maya Chen opens customer `#512`'s billing view, `hydronite.transactions` gets a root row (`parent_id = NULL`, `depth = 0`) with Maya's metadata and no `changes` rows. Pass `empty: :prune` for scopes that should disappear when nothing changes in the database.

## Extending tables with bespoke columns

`Hydronite.transact/3` does not accept bespoke column arguments, and Elixir never executes the `INSERT` into `changes`—the PostgreSQL row trigger does. Because both `transactions` and `changes` use explicit column lists on insert, you can add columns directly to either table in your own migrations and populate them inside PostgreSQL via:

1. **`GENERATED ALWAYS AS (...) STORED`** derived from Hydronite's own JSONB (`meta` on `transactions`, or `data` on `changes`),
2. **`DEFAULT`** populated from transaction-local settings (`current_setting(...)`) or built-ins (`now()`), or
3. **a host `BEFORE INSERT` trigger** for rare cases requiring another table lookup or non-immutable expression.

That makes it straightforward to enforce multi-tenant row-level security on `changes`, add typed B-tree indexes in PostgreSQL, or expose flat columns for analytical replicas such as ClickHouse.

```sql
-- Ambient tenant ownership on both tables from a transaction-local setting
ALTER TABLE hydronite.transactions
  ADD COLUMN organisation_id uuid NOT NULL
  DEFAULT NULLIF(current_setting('app.organisation_id', true), '')::uuid;

ALTER TABLE hydronite.changes
  ADD COLUMN organisation_id uuid NOT NULL
  DEFAULT NULLIF(current_setting('app.organisation_id', true), '')::uuid;

-- Per-action actor extracted from meta for indexing and flat analytical sinks
ALTER TABLE hydronite.transactions
  ADD COLUMN app_actor_id text
  GENERATED ALWAYS AS (meta->'actor'->>'id') STORED;

CREATE INDEX transactions_organisation_actor_inserted_at_index
  ON hydronite.transactions (organisation_id, app_actor_id, inserted_at);
```

### Passing values from Elixir

Your application populates those columns through transaction-local settings and `meta:`:

```elixir
MyApp.Repo.transact(fn ->
  MyApp.Repo.query!(
    "SELECT set_config('app.organisation_id', $1, true)",
    [organisation.id]
  )

  MyApp.Orders.refund(order, actor, "damaged_in_transit")
end)
```

PostgreSQL fills `organisation_id` on both `transactions` and `changes` via `DEFAULT` (failing closed with `not_null_violation` if `app.organisation_id` is unset), and fills `app_actor_id` (`"usr_42"`) on `transactions` from `meta`—recomputing it automatically if you later call `Hydronite.put_meta/3`. On `changes`, `GENERATED ALWAYS AS (data->>'...') STORED` works the same way whenever the column already lives on the audited business row.

### Querying bespoke columns in Elixir

`Hydronite.Transaction` and `Hydronite.Change` only declare Hydronite's own fields, so filter on bespoke columns with `Ecto.Query.API.fragment/1`—or define a thin host Ecto schema on `"transactions"` / `"changes"` with `@schema_prefix "hydronite"` if you want those columns hydrated onto structs:

```elixir
import Ecto.Query

Hydronite.Query.roots(preload: true)
|> where(
  [transaction: t],
  fragment(
    "?.organisation_id = ? AND ?.app_actor_id = ?",
    t,
    type(^organisation.id, Ecto.UUID),
    t,
    ^actor.id
  )
)
|> order_by([transaction: t], desc: t.inserted_at)
|> MyApp.Repo.all()
```

Hydronite reserves unprefixed generic column names for future releases. Namespace bespoke columns (such as `app_actor_id`, or clear domain identifiers like `organisation_id`) to avoid column-name collisions on future upgrades, or use expression indexes directly on `meta` and `data` when you only need faster PostgreSQL queries.

## Guides

- [Outbox Delivery & Retention](guides/outbox_and_retention.md) — delivering batches with `Hydronite.process/4`, pruning old history with `Hydronite.purge/2`, and testing in `Ecto.Adapters.SQL.Sandbox`.
- [Testing, Factories & Savepoints](guides/testing_and_factories.md) — bypassing capture in factories (`Hydronite.without_capture/3`), bulk overrides (`Hydronite.override_mode/2`), and partial rollback (`savepoint: true`).

## Acknowledgements & License

Hydronite is derived from [Carbonite](https://github.com/bitcrowd/carbonite) by [bitcrowd GmbH](https://bitcrowd.net/) (Apache-2.0) and extends that trigger model with nested audited transactions, tree queries, zero-savepoint nesting by default, `TRUNCATE` guards, and `pg_snapshot_xmin` outbox polling.

Licensed under the [Apache License, Version 2.0](LICENSE). See [NOTICE](NOTICE) for copyright and attribution notices.

