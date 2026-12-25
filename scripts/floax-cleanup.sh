#!/bin/sh
# floax-cleanup.sh <outer-session> — reap the floax sessions owned by a
# session that just closed (session-closed hook). Numbers freed this way are
# reused by the next allocation. Known ceiling: an outer session renamed
# after allocation leaves @floax_owner stale, so its floax-N leaks here.
# shellcheck disable=SC1091
. "${0%/*}/_env.bash"

for s in $(tmux list-sessions -F '#{session_name}|#{@floax_owner}' 2>/dev/null |
  awk -F'|' -v o="${1:-}" '$2 == o { print $1 }'); do
  tmux kill-session -t "=$s" 2>/dev/null
done
exit 0
