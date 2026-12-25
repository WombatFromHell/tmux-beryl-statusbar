#!/usr/bin/env bats
# floax-test.bats — tab-bar logic of the floax pseudo-floating popup
# (section 5, conf.d/05-floax.conf), on a throwaway server (see test_helper.bash).
#
# Each test starts from a fresh server + the real conf and builds its own
# floax-0 session. State is awaited with wait_until, never slept for.

load test_helper

setup() {
  start_server
  load_conf
}
teardown() {
  tmux kill-session -t floax-0 2>/dev/null
  stop_scratch_server
}

# new_floax N -> floax-0 session with windows tab1..tabN (tab1 selected).
# -n pins the names (and disables automatic-rename) so assertions are stable.
new_floax() {
  local i
  tmux new-session -d -s floax-0 -n tab1
  for ((i = 2; i <= $1; i++)); do tmux new-window -d -t floax-0 -n "tab$i"; done
}

status_is() { [[ "$(tmux show-options -qv -t floax-0 status)" == "$1" ]]; }
wait_status() { wait_until 5 status_is "$1"; }
bar_has() { [[ "$(tmux display -p -t floax-0:1 -F '#{E:@sl_windows_fmt}' | sed 's/#\[[^]]*\]//g')" == *"$1"* ]]; }
wait_bar() { wait_until 5 bar_has "$1"; }
top_row_has() { [[ "$(tmux capture-pane -p -t outer | sed -n 1p)" == *"$1"* ]]; }

# M-p modal path: the binding fires only through an attached client's key
# table — plain send-keys goes to the pane (window_pane_key drops the key when
# no client is attached), so drive it with send-keys -K -c <client>: the same
# server_client_handle_key dispatch a real keypress takes.
# display-popup blocks this command chain until the popup closes, so callers
# background obs_key and close the popup (kill floax-0) to release it.
observer_on_base() { [[ -n $(tmux list-clients -f '#{==:#{client_session},base}') ]]; }
modal_is() { [[ $(tmux list-panes -s -t base -f '#{==:#{pane_modal_flag},1}' | wc -l) -eq $1 ]]; }
floax_clients_is() { [[ $(tmux list-clients -f '#{==:#{client_session},floax-0}' | wc -l) -eq $1 ]]; }
floax_gone() { ! tmux has-session -t =floax-0 2>/dev/null; }
floax_tagged() { [[ $(tmux show-options -qv -t floax-0 @floax_owner 2>/dev/null) == base ]]; }
obs_key() { # fire M-p in WINDOW through the observer client's key table
  tmux send-keys -K -t "$1" \
    -c "$(tmux list-clients -f '#{==:#{client_session},base}' -F '#{client_name}')" M-p
}

@test "one window: tab bar hidden" {
  new_floax 1
  wait_status off
}

@test "adding a window shows the tab bar" {
  new_floax 2
  wait_status on
}

@test "closing back to one window hides the tab bar" {
  new_floax 2
  wait_status on
  tmux kill-window -t floax-0:2
  wait_status off
}

# Sentinel: force the bar off first, so only the window-closed hook can turn
# it back on (a malformed #{...} in the hook leaves it off -> red).
@test "closing a window with several left keeps the tab bar" {
  new_floax 3
  wait_status on
  tmux set -t floax-0 status off
  tmux kill-window -t floax-0:3
  wait_status on
}

# tmux aborts format expansion on an unbalanced #{...}; that renders as a
# blank tab bar, so assert the expansion itself, not just the option. The bar
# is the inherited @sl_windows_fmt list: active window = index + its title,
# inactive = index. The title is CWD-dependent, so assert the window indexes
# (proof the format expanded to a non-blank bar), not a literal name.
@test "tab bar expands to the active tab name and inactive index" {
  new_floax 2
  wait_bar " 1"
  wait_bar " 2"
}

# The active window renders as "index + title"; an inactive one is just its
# index. So once win1 is no longer active it renders adjacent to win2 as
# " 1   2" — a token that only appears when win2 is the active window.
@test "tab bar follows the active window" {
  new_floax 2
  tmux select-window -t floax-0:2
  wait_bar " 1   2"
}

# The real popup path: a nested client attached from inside a pane. Run as the
# pane's own command (no send-keys: no typing race, no shell startup).
# The nested client inherits the parent status bar, so its top row carries the
# floax window indexes (assert the inactive win2 index, not a literal name).
@test "a nested client renders the tab bar in its top row" {
  new_floax 2
  tmux new-session -d -s outer 'env -u TMUX tmux attach-session -t floax-0'
  wait_until 5 top_row_has " 2"
}

# The 3.9 modal pane is per-window (w->modal): M-p from a window without one
# opens a second nested client there while the first stays open. The prefix is
# captured while a modal is focused, so reach the second window with
# select-window (or the mouse), not C-s c.
@test "M-p from a second window opens a second modal pane" {
  tmux new-window -t base -n w2
  tmux new-session -d -s obs -x 100 -y 30 'env -u TMUX tmux attach-session -t base'
  wait_until 5 observer_on_base
  # display-popup opens in the client's current window (it ignores -t), and the
  # client attaches to the active window (w2), so park it on window 0 first.
  tmux select-window -t base:0
  # display-popup blocks the binding's command chain until the popup closes,
  # so each M-p runs backgrounded; killing floax-0 closes the popups and
  # releases them. New windows take the next free index (renumber-windows only
  # runs on removal), so w2 is base:1 and the first window stays base:0.
  obs_key base:0 &
  wait_until 5 modal_is 1
  # The open modal captures keys (PANE_CAPTUREALLKEYS forwards them to the
  # nested client, whose M-p would detach it), so move focus to w2 first.
  tmux select-window -t base:1
  obs_key base:1 &
  wait_until 5 modal_is 2
  wait_until 5 floax_clients_is 2
  tmux kill-session -t floax-0
}

# The binding path end to end: M-p allocates floax-0 for base (sticky
# @floax_id), tags it @floax_owner, and opens the modal on it.
@test "M-p allocates a per-session floax session" {
  tmux new-session -d -s obs -x 100 -y 30 'env -u TMUX tmux attach-session -t base'
  wait_until 5 observer_on_base
  obs_key base:0 & # backgrounded: display-popup blocks until the popup closes
  wait_until 5 modal_is 1
  wait_until 5 floax_tagged
  tmux has-session -t =floax-0
  [[ $(tmux show-options -qv -t base @floax_id) == 0 ]]
  tmux kill-session -t floax-0
}

# Killing floax-0 closes its modal (the nested client dies with the session);
# the next M-p recreates the same number for the same outer session.
@test "M-p after the floax session was killed recreates it" {
  tmux new-session -d -s obs -x 100 -y 30 'env -u TMUX tmux attach-session -t base'
  wait_until 5 observer_on_base
  obs_key base:0 &
  wait_until 5 modal_is 1
  tmux kill-session -t floax-0
  wait_until 5 modal_is 0
  obs_key base:0 &
  wait_until 5 modal_is 1
  wait_until 5 floax_tagged
  tmux kill-session -t floax-0
}

# Outer session death reaps its floax session (session-closed hook).
@test "killing the outer session kills its floax session" {
  tmux set -t base @floax_id 0
  tmux new-session -d -s floax-0
  tmux set -t floax-0 @floax_owner base
  tmux kill-session -t base
  wait_until 5 floax_gone
}

# 3.9 removed popup-border-style: popups are modal floating panes now, so the
# popup border follows pane-border-style, which the conf pins.
@test "pane border is pinned to the palette" {
  [[ "$(tmux show-options -gqv pane-border-style)" == "fg=#{@c_m}" ]]
}
