# Hydronite

Nested-transaction PostgreSQL audit trails for Elixir and Ecto.

Hydronite records every `INSERT`, `UPDATE`, and `DELETE` on covered tables via PostgreSQL triggers and ties each change to an explicit audited transaction (`Hydronite.Transaction`). Calls to `Hydronite.transact/3` nest inside Ecto transactions and savepoints: each nested call keeps its own metadata, points to its `parent_id` and `root_id`, and rolls back cleanly if its savepoint fails.

## Installation

Add `hydronite` to your dependencies in `mix.exs`:

```elixir
def deps do
  [
    {:hydronite, github: "ryanzidago/hydronite"}
  ]
end
```

Then run `Hydronite.Migrations.up/1` and `Hydronite.Migrations.create_trigger/2` in an Ecto migration:

```elixir
def up do
  Hydronite.Migrations.up()
  Hydronite.Migrations.create_trigger(:orders)
end

def down do
  Hydronite.Migrations.drop_trigger(:orders)
  Hydronite.Migrations.down()
end
```

### Custom schema

By default Hydronite stores its tables in the `"hydronite"` PostgreSQL schema. To rename it app-wide:

```elixir
# config/config.exs
config :hydronite, default_prefix: "audit_log"
```

You can also pass `prefix: "audit_log"` per call to override the configured default.

## Usage

Wrap database writes in `Hydronite.transact/3` (shaped like `Ecto.Repo.transact/2`):

```elixir
Hydronite.transact(MyApp.Repo, fn ->
  # Writes here belong to the outer audited transaction.
  Hydronite.transact(MyApp.Repo, fn ->
    # Writes here belong to the nested transaction with parent_id = outer.id.
    {:ok, :applied}
  end, meta: %{action: "apply_voucher", code: "WELCOME"})
end, meta: %{actor: %{type: "user", id: user.id}, action: "checkout"})
```

Or define a thin wrapper on your `Repo`:

```elixir
defmodule MyApp.Repo do
  use Ecto.Repo, otp_app: :my_app, adapter: Ecto.Adapters.Postgres

  @doc "Runs `fun` inside an audited Hydronite transaction."
  @spec audit_transact((-> {:ok, result} | {:error, reason}), list(Hydronite.transact_option())) ::
          {:ok, result} | {:error, reason}
        when result: term(), reason: term()
  def audit_transact(fun, opts \\ []) do
    Hydronite.transact(__MODULE__, fun, opts)
  end
end
```

Read nested transaction trees or record history with `Hydronite.Query`:

```elixir
roots = MyApp.Repo.all(Hydronite.Query.roots())
tree = roots |> Enum.map(& &1.id) |> Hydronite.Query.tree(preload: true) |> MyApp.Repo.all() |> Hydronite.Query.nest()
```
