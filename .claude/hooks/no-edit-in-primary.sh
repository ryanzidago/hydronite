#!/usr/bin/env bash
path=$(jq -r '.tool_input.file_path // .tool_input.notebook_path // ""')
[ -n "$path" ] || exit 0
here=$(cd "$(dirname "$0")" && pwd -P)
common=$(git -C "$here" rev-parse --path-format=absolute --git-common-dir 2>/dev/null) || exit 0
primary=$(dirname "$common")
case "$path" in
  /*) ;;
  *) path="$PWD/$path" ;;
esac
case "$path" in
  "$primary"/.worktrees/* | "$primary"/.git/*) exit 0 ;;
  "$primary"/*) ;;
  *) exit 0 ;;
esac
if git -C "$primary" check-ignore -q -- "$path" 2>/dev/null; then
  exit 0
fi
echo "Do not edit $path: that is the primary checkout, which stays on main and clean. Work in a worktree: \`mise exec -- wt switch --create <branch> --yes\`, edit the same file under .worktrees/<branch>/, commit there, and land it with \`mise exec -- wt merge --no-squash --no-rebase --no-ff --yes\`. Gitignored local state (.claude-home/, .codex-home/, .agy-home/, .pi-home/, .postgres/, mise.local.toml) is still allowed here." >&2
exit 2
