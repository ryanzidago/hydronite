# Codex in hydronite

- Install the Codex CLI, then launch it from a trusted checkout or worktree with `mise exec -- codex`.
- Apps and plugins are disabled. Use `mise exec -- gh` for GitHub.
- Implementers use GPT-6.1 Terra with low reasoning effort (`implementer` agent role).
- Credentials and session state live in the gitignored `.codex-home`, shared across worktrees.
- Start a new session after changing the configuration.
