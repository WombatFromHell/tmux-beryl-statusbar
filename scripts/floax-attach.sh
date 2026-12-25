#!/bin/sh
# floax-attach.sh — the floax modal pane's nested client.
#
# Allocates the outer session's per-session floax session (floax-N) on the
# first M-p — the smallest free number, stored as sticky @floax_id on the
# outer session — and reattaches to it on every M-p, recreating it if it was
# killed. @floax_owner lets floax-cleanup.sh reap it when the outer session
# dies.
#
# Runs inside the popup pane with TMUX unset (the binding passes
# `env -u TMUX`): bare tmux resolves the server via TMUX_TMPDIR, and
# TMUX_PANE (set by tmux, not stripped by env -u) identifies the outer pane.
# shellcheck disable=SC1091
. "${0%/*}/_env.bash"

sess=$(tmux display -p -t "$TMUX_PANE" -F '#{session_name}') || exit 1
id=$(tmux show-options -qv -t "$sess" @floax_id 2>/dev/null)
if [ -z "$id" ]; then
  i=0
  while tmux has-session -t "=floax-$i" 2>/dev/null; do i=$((i + 1)); done
  id=$i
  tmux set -t "$sess" @floax_id "$id"
fi
if ! tmux has-session -t "=floax-$id" 2>/dev/null; then
  tmux new-session -d -s "floax-$id" \
    -c "$(tmux display -p -t "$TMUX_PANE" -F '#{pane_current_path}')"
  tmux set -t "floax-$id" @floax_owner "$sess"
fi
exec tmux attach-session -t "=floax-$id"
