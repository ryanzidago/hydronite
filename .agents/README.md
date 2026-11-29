# Antigravity in hydronite

- Install the Antigravity CLI (`agy`), then launch it from a trusted checkout or worktree with `mise exec -- agy` (or `agy` when mise is active).
- `scripts/bin/agy` passes repo-local settings via `--settings`, loading `.agents/settings.json` (which sets Turbo mode for this repository) merged with optional untracked overrides in `.agy-home/settings.json`, shared across worktrees.
- Workspace config lives under `.agents/` and takes precedence over global defaults.
