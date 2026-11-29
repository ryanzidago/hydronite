#!/bin/sh
set -eu

usage() {
  cat <<'USAGE'
Usage: worktree-env.sh <worktree-path> <sanitized-branch>

Writes <worktree>/.worktree.env with DB_SUFFIX so each worktree isolates its own
test database on PostgreSQL.
USAGE
}

case "${1:-}" in
  -h|--help) usage; exit 0 ;;
esac

[ $# -eq 2 ] || { usage >&2; exit 1; }
worktree=$1
name=$2
file="$worktree/.worktree.env"

if [ -f "$file" ]; then
  echo "Keeping $file"
  exit 0
fi

branch_chars_that_keep_db_names_under_postgres_63_bytes=20
hash=${name##*_}
slug=$(printf '%s' "${name%_*}" | cut -c1-"$branch_chars_that_keep_db_names_under_postgres_63_bytes" | sed 's/_*$//')
suffix="_${slug}_${hash}"

cat >"$file.tmp" <<EOF
DB_SUFFIX=$suffix
EOF
mv "$file.tmp" "$file"
echo "Wrote $file (DB_SUFFIX=$suffix)"
