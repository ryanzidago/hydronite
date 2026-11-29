#!/bin/sh
set -eu

usage() {
  cat <<'USAGE'
Usage: worktree-copy-caches.sh <new worktree> <source worktree>

Clones into a new worktree the gitignored cache directories listed in
.worktreeinclude (/deps/, /_build/, /priv/plts/) using copy-on-write when supported.
USAGE
}

case "${1:-}" in
  -h|--help) usage; exit 0 ;;
esac
[ $# -eq 2 ] || { usage >&2; exit 2; }

dest=$(cd "$1" && pwd -P)
source=$(cd "$2" && pwd -P)
list=$dest/.worktreeinclude
[ -f "$list" ] || exit 0
[ "$dest" != "$source" ] || { echo "worktree-copy-caches: source is dest" >&2; exit 1; }

case $(uname) in
  Darwin) copy="cp -Rc" ;;
  *) copy="cp -R --reflink=auto" ;;
esac

copied=0
while IFS= read -r line || [ -n "$line" ]; do
  case $line in
    '' | '#'*) continue ;;
    /*/) ;;
    *) echo "worktree-copy-caches: $line: write an anchored directory like /deps/" >&2; exit 1 ;;
  esac
  path=${line#/}
  path=${path%/}
  git -C "$dest" check-ignore -q "$path/" || continue
  [ -d "$source/$path" ] || continue
  mkdir -p "$(dirname "$dest/$path")"
  if [ "$(basename "$path")" = _build ]; then
    [ ! -L "$dest/$path" ] || continue
    [ ! -e "$dest/$path" ] || [ -d "$dest/$path" ] || continue
    changed=0
    mkdir -p "$dest/$path"
    for entry in "$source/$path"/*; do
      [ -e "$entry" ] || continue
      name=$(basename "$entry")
      case $name in qa-*) continue ;; esac
      [ ! -e "$dest/$path/$name" ] && [ ! -L "$dest/$path/$name" ] || continue
      $copy "$entry" "$dest/$path/"
      changed=1
    done
    [ "$changed" = 1 ] || continue
  else
    [ ! -e "$dest/$path" ] && [ ! -L "$dest/$path" ] || continue
    $copy "$source/$path" "$dest/$path"
  fi
  copied=$((copied + 1))
done <"$list"
echo "worktree-copy-caches: copied $copied directories from $source"
