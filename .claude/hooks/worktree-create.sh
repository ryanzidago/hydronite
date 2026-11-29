#!/bin/sh
set -eu

input=$(cat)
name=$(printf '%s' "$input" | jq -r '.name // empty')
cwd=$(printf '%s' "$input" | jq -r '.cwd // empty')
[ -n "$name" ] || { echo "worktree-create: no name in hook input" >&2; exit 1; }
[ -n "$cwd" ] || cwd=${CLAUDE_PROJECT_DIR:-$PWD}

primary=$(dirname "$(git -C "$cwd" rev-parse --path-format=absolute --git-common-dir)")
claude_worktree_flag_reports_primary_instead_of_launch_dir() {
  [ "$(cd "$cwd" && pwd -P)" = "$(cd "$primary" && pwd -P)" ] && [ -n "${CLAUDE_PROJECT_DIR:-}" ] && [ -d "$CLAUDE_PROJECT_DIR" ]
}
if claude_worktree_flag_reports_primary_instead_of_launch_dir; then
  cwd=$CLAUDE_PROJECT_DIR
fi
cd "$cwd"

branch="claude/$name"
session_branch_or_detached_commit=$(git branch --show-current)
[ -n "$session_branch_or_detached_commit" ] || session_branch_or_detached_commit=$(git rev-parse HEAD)

mise exec -- wt switch --create "$branch" --base "$session_branch_or_detached_commit" --no-cd --yes >&2

path=$(git worktree list --porcelain | awk -v ref="branch refs/heads/$branch" '
  /^worktree / { wt = substr($0, 10) }
  $0 == ref { print wt; exit }
')
[ -n "$path" ] || { echo "worktree-create: Worktrunk made no worktree for $branch" >&2; exit 1; }
printf '%s\n' "$path"
