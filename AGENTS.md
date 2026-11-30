# Hydronite

Nested-transaction PostgreSQL audit trails for Elixir and Ecto.

## Tooling and worktrees

- Run project tools through `mise` (`mise run <task>`, `mise exec -- <command>`) so pinned versions, PostgreSQL on port `55433`, and project-local agent/Mix homes are used.
- Keep the primary checkout clean on `main` (`git status --short` empty). Work in Worktrunk worktrees via `mise exec -- wt switch --create <branch> --yes` and remove merged or abandoned worktrees with `mise exec -- wt remove <branch>`. Never create worktrees with `git worktree add` by hand.
- `scripts/worktree-env.sh` isolates each worktree's PostgreSQL test database via `DB_SUFFIX`. Never reuse the primary database from a worktree.

## Code, docs, and verification

- Document what a module or function does, why it exists, its known limitations, and operational checklists in `@moduledoc` / `@doc` with executable `iex>` doctests wired into ExUnit tests. Never put code comments in Elixir files outside `# credo:` and `# async:` directives (`Bylaw.Credo.Check.Elixir.NoComments`).
- Keep `mise run qa` clean (`mix format --check-formatted`, `--warnings-as-errors`, `mix docs --warnings-as-errors`, `mix test`, `mix credo --strict`, `mix dialyzer --format short`).
- Maintain 100.0% Muta mutation score (`MIX_ENV=test mix mutate <file> --test <test_file>`) on library modules.
