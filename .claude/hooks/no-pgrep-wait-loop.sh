#!/usr/bin/env bash
cmd=$(jq -r '.tool_input.command // ""')
if printf '%s' "$cmd" | grep -Eq '(^|[^[:alnum:]_-])git[[:space:]]+commit([[:space:]]|$)'; then
  exit 0
fi
if printf '%s\n' "$cmd" | grep -Eq '(^|[^[:alnum:]_-])(while|until)[[:space:]][^;]*pgrep[[:space:]]+([^;[:space:]]+[[:space:]]+)*(-[a-zA-Z]*f[a-zA-Z]*|--full)([[:space:]]|$)'; then
  echo "Do not wait in a loop on \`pgrep -f\`: it matches the loop's own shell, so the loop never ends. Background commands notify when they exit, so do not poll; run a long command in the foreground with a long timeout, or in the background and wait for its completion notice." >&2
  exit 2
fi
exit 0
