# Testing, Factories & Savepoints

Hydronite's PostgreSQL triggers fail closed: any `INSERT`, `UPDATE`, `DELETE`, or `TRUNCATE` on a covered table raises an error outside an active audited transaction. That protects production invariants, and it also means test factories, seeds, and partial rollbacks need explicit patterns.

## Test factories with `Hydronite.without_capture/3`

Wrap test setup helpers and factory inserts in `Hydronite.without_capture/3` so fixture creation does not require an audit scope or pollute `hydronite.changes`:

```elixir
defmodule MyApp.Factory do
  alias MyApp.Repo

  def insert!(schema_or_changeset) do
    Hydronite.without_capture(Repo, fn ->
      Repo.insert!(schema_or_changeset)
    end)
  end
end
```

`Hydronite.without_capture/3` restores the previous override mode when the function returns or raises. If you call `without_capture/3` inside an outer transaction where the callback may raise and be rescued by the caller, pass `savepoint: true` so PostgreSQL rolls back a savepoint instead of leaving the outer transaction aborted.

## Seeds, backfills, and `TRUNCATE` with `Hydronite.override_mode/2`

Use `Hydronite.override_mode/2` inside a transaction when a bulk script needs to suspend capture, force capture on an ignored table, or intentionally `TRUNCATE` a covered table:

```elixir
MyApp.Repo.transact(fn ->
  Hydronite.override_mode(MyApp.Repo, to: :ignore)
  MyApp.Repo.query!("TRUNCATE TABLE staging_imports RESTART IDENTITY")
  MyApp.Seeds.load_initial_catalogue()
  {:ok, :done}
end)
```

`:to` accepts three modes, scoped to the current transaction or savepoint:

| `:to` value | Effect on `:capture` tables | Effect on `:ignore` tables |
| --- | --- | --- |
| `:override` (default) | Disables capture | Enables capture (requires active `Hydronite.transact/3`) |
| `:ignore` | Disables capture | Keeps capture disabled |
| `:capture` | Keeps capture enabled | Enables capture (requires active `Hydronite.transact/3`) |

## Partial rollback with `savepoint: true`

By default (`savepoint: false`), nested `Hydronite.transact/3` calls share the enclosing PostgreSQL transaction and allocate zero subtransaction IDs. That keeps deep nesting safe from PostgreSQL's 64-slot `PGPROC_MAX_CACHED_SUBXIDS` limit, at the cost that returning `{:error, reason}` rolls back the whole transaction.

When an inner step should fail without aborting the outer checkout, pass `savepoint: true` with a 0-arity function:

```elixir
defmodule MyApp.Checkout do
  alias MyApp.Order
  alias MyApp.PromoCode
  alias MyApp.Repo

  def place_order(attrs, promo_code, actor) do
    Hydronite.transact(
      Repo,
      fn ->
        with {:ok, order} <- Repo.insert(Order.changeset(attrs)) do
          promo_result = maybe_apply_promo(order, promo_code)
          {:ok, %{order: order, promo: promo_result}}
        end
      end,
      meta: %{actor_id: actor.id, action: "place_order"}
    )
  end

  defp maybe_apply_promo(_order, nil), do: :none

  defp maybe_apply_promo(order, code) do
    case Hydronite.transact(
           Repo,
           fn -> PromoCode.redeem(order, code) end,
           savepoint: true,
           meta: %{action: "redeem_promo", code: code}
         ) do
      {:ok, redemption} -> {:applied, redemption}
      {:error, reason} -> {:skipped, reason}
    end
  end
end
```

If `PromoCode.redeem/2` returns `{:error, :expired}`, PostgreSQL rolls back to the savepoint: no promo rows, no nested `hydronite.transactions` row, and no promo `hydronite.changes` rows remain, while the outer `place_order` transaction commits cleanly.

> #### `savepoint: true` does not support `%Ecto.Multi{}` {: .info}
>
> `Ecto.Multi` calls `rollback/2` on step failure and marks `DBConnection` failed regardless of any savepoint. `Hydronite.transact/3` raises `ArgumentError` if you pass `savepoint: true` with an `%Ecto.Multi{}` struct.
