#!/bin/sh
set -eu

usage() {
  cat <<'USAGE'
Usage: worktree-drop-dbs.sh <worktree-path>

Drops databases matching DB_SUFFIX from <worktree>/.worktree.env on
127.0.0.1:${PGPORT:-55433}.
USAGE
}

case "${1:-}" in
  -h|--help) usage; exit 0 ;;
esac

[ $# -eq 1 ] || { usage >&2; exit 1; }
file="$1/.worktree.env"
[ -f "$file" ] || exit 0

suffix=$(sed -n 's/^DB_SUFFIX=//p' "$file")
case "$suffix" in
  "") exit 0 ;;
  _*[!a-z0-9_]* | [!_]*)
    echo "Unexpected DB_SUFFIX '$suffix' in $file; not dropping anything" >&2
    exit 1
    ;;
esac

conn="-h 127.0.0.1 -p ${PGPORT:-55433} -U postgres"
export PGPASSWORD=postgres
pg_isready -q $conn || exit 0

databases=$(psql $conn -d postgres -Atq -v suffix="$suffix" <<'SQL'
SELECT datname FROM pg_database
WHERE right(datname, length(:'suffix')) = :'suffix'
   OR right(regexp_replace(datname, '_muta[0-9]+$', ''), length(:'suffix')) = :'suffix'
ORDER BY datname;
SQL
)
for database in $databases; do
  dropdb $conn --if-exists --force "$database"
  echo "Dropped $database"
done
