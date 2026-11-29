#!/bin/sh
set -eu

path=$(jq -r '.worktree_path // empty')
[ -n "$path" ] || { echo "worktree-remove: no worktree_path in hook input" >&2; exit 1; }
[ -d "$path" ] || exit 0

primary_checkout=$(dirname "$(git -C "$path" rev-parse --path-format=absolute --git-common-dir)")
cd "$primary_checkout"
if ! mise exec -- wt remove "$path" --foreground --yes >&2; then
  echo "worktree-remove: Worktrunk refused to remove $path (uncommitted changes?); commit or discard them, then run: mise exec -- wt remove <branch>" >&2
  exit 1
fi
