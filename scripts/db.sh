#!/bin/sh
set -eu

usage() {
  cat <<'USAGE'
Usage: db.sh start|stop

Manages the project-local Postgres on 127.0.0.1:$PGPORT (55433), storing data
in <primary>/.postgres (or $POSTGRES_DIR).
USAGE
}

case "${1:-}" in
  -h|--help) usage; exit 0 ;;
esac

root=$(dirname "$(git rev-parse --path-format=absolute --git-common-dir)")
db_dir="${POSTGRES_DIR:-$root/.postgres}"
data="$db_dir/data"
export PGPORT="${PGPORT:-55433}"
mkdir -p "$db_dir"
chmod 700 "$db_dir"

settings_as_show_prints_them='max_connections 400'
options="-h 127.0.0.1 -p $PGPORT -k $db_dir"

psql_admin() {
  psql -v ON_ERROR_STOP=1 -X -q -h 127.0.0.1 -p "$PGPORT" -U postgres -d postgres "$@"
}

write_settings() {
  printf '%s\n' "# Written by scripts/db.sh on every start; edit the settings there." \
    >"$data/hydronite.conf.tmp"
  printf '%s\n' "$settings_as_show_prints_them" | while read -r name value; do
    printf "%s = '%s'\n" "$name" "$value"
  done >>"$data/hydronite.conf.tmp"
  mv "$data/hydronite.conf.tmp" "$data/hydronite.conf"
  grep -qx "include_if_exists = 'hydronite.conf'" "$data/postgresql.conf" ||
    printf '\n%s\n' "include_if_exists = 'hydronite.conf'" >>"$data/postgresql.conf"
}

print_settings_drift() {
  printf '%s\n' "$settings_as_show_prints_them" | while read -r name value; do
    live=$(psql_admin -Atc "SHOW $name")
    [ "$live" = "$value" ] || printf '%s: %s -> %s\n' "$name" "$live" "$value"
  done
}

restart_once_if_settings_drifted() {
  changes=$(print_settings_drift)
  [ -n "$changes" ] || return 0
  pg_ctl -D "$data" -l "$db_dir/postgres.log" -o "$options" -m fast -w restart
  pg_isready -q -t 30 -h 127.0.0.1 -p "$PGPORT"
}

case "${1:-start}" in
  start)
    if [ ! -f "$data/PG_VERSION" ]; then
      initdb -D "$data" -U postgres --auth-local=trust --auth-host=trust --encoding=UTF8 --locale=C
    fi
    write_settings
    if ! pg_ctl -D "$data" status >/dev/null 2>&1; then
      pg_ctl -D "$data" -l "$db_dir/postgres.log" -o "$options" -w start
    else
      restart_once_if_settings_drifted
    fi
    ;;
  stop)
    if pg_ctl -D "$data" status >/dev/null 2>&1; then
      pg_ctl -D "$data" -m fast -w stop
    fi
    ;;
  *)
    usage >&2
    exit 1
    ;;
esac
