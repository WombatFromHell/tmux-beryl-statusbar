#!/usr/bin/env bash
# statusbar.sh — pull-model status-right provider for tmux's `#()`.
# tmux spawns it as a background job on every status draw (status ticks AND
# job-completion redraws — back-to-back), inserts the last output line into
# status-right verbatim, and redraws when it exits. We enforce "no pull
# faster than status-interval": at most one full pull per interval, and
# faster spawns emit the last composed output. State + lock live in
# TMUX_TMPDIR if set, else /tmp (`#()` children get no TMUX_TMPDIR).
# Output rules:
#   * single line, single % (tmux does not strftime `#()` output)
#   * no `#{}`; `#[...]` styles are honored
#   * the time block is composed here (static: rendered at pull time)
exec 2>/dev/null
# shellcheck disable=SC1091
source "${BASH_SOURCE[0]%/*}/_env.bash"
# shellcheck disable=SC1091
source "${BASH_SOURCE[0]%/*}/statusbar-lib.bash"

# tmux passes the session whose bar it is drawing and the width of the client
# looking at it (04-statusbar.conf puts '#{session_name}' and '#{client_width}'
# in the job text, expanded at draw time); the job's own current session is the
# client's, a different one when an observer is attached, so window queries
# must name the drawn session and the width has to come from the expansion.
sb_session="${1:-}"
sb_client_w="${2:-}"

# --- pacing: at most one pull per status-interval --------------------------
# State file: line 1 = last claim (epoch s), line 2 = last composed output.
_sb_state="${TMUX_TMPDIR:-/tmp}/sb-state"

_sb_cmd_max=15 # chip text budget in chars, the ellipsis included

# _sb_lock — exclusive flock so concurrent spawns (tick + completion redraw)
# serialize; skipped when flock is absent (stock macOS) -> rare double-work.
_sb_lock() {
  command -v flock >/dev/null && exec 9>"${_sb_state}.lock" && flock 9
  return 0
}

# _sb_interval -> status-interval read live from tmux (the conf stays the
# source of truth; runtime changes are followed); default 3 if unavailable.
_sb_interval() {
  local iv
  iv=$(tmux show-options -gv status-interval 2>/dev/null | awk '{print $NF}')
  [[ $iv =~ ^[1-9][0-9]*$ ]] || iv=3
  printf '%s' "$iv"
}

# _sb_read_state -> SB_LAST (claim ts) / SB_CACHE (last composed output).
_sb_read_state() {
  SB_LAST='' SB_CACHE=''
  {
    IFS= read -r SB_LAST
    IFS= read -r SB_CACHE
  } <"$_sb_state" 2>/dev/null
  [[ $SB_LAST =~ ^[0-9]+$ ]] || SB_LAST=0
}

# _sb_opts -> the one tmux read for everything the conf owns that the bar
# needs: the clock-format value, the two sizing knobs, and the palette the chips
# paint with (@c_*). The conf is the single owner of all three; the library stays
# tmux-free and takes them as inputs. The fallbacks are for a tmux-less caller
# (the unit tier) and match the values 04-statusbar.conf ships. sb_cmd_strip is
# read last because its value is a regex full of `|` and only the final field
# survives unsplit.
_sb_opts() {
  IFS='|' read -r clock_fmt sb_tab_budget sb_title_floor _sb_s0 _sb_o2 _sb_t1 _sb_m sb_cmd_strip < <(
    tmux display -p \
      '#{E:@clock-format}|#{E:@sl_tab_budget}|#{E:@sl_title_floor}|#{E:@c_s0}|#{E:@c_o2}|#{E:@c_t1}|#{E:@c_m}|#{@sl_cmd_strip}' \
      2>/dev/null
  )
  [[ $sb_tab_budget =~ ^[0-9]+$ ]] || sb_tab_budget=3
  [[ $sb_title_floor =~ ^[0-9]+$ ]] || sb_title_floor=24
}

# _sb_out_w TEXT -> publish TEXT as @sb_out (scratch) and echo the CELLS TEXT
# occupies on the status line. tmux's own width primitive is the measure: it
# strips the #[...] style markers `wc -m` cannot see, and it already counts the
# private-use nf-icons as one cell each (tmux 3.8). Adding a cell back per glyph
# double-counts: the bar drew 5 cells short of the client, a sliver of bar colour
# between the last tab chip and the right block.
_sb_out_w() {
  tmux set -g @sb_out "$1"
  local w
  w=$(tmux display -p '#{w:#{E:@sb_out}}' 2>/dev/null)
  [[ $w =~ ^[0-9]+$ ]] || w=0
  echo "$w"
}

# _sb_room TEXT -> the CELLS the client has left for the window-list chrome once
# TEXT (the job's whole right block) is drawn. Negative means the chips themselves
# no longer fit; empty when there is no client to measure, so an unmeasured bar
# never grows. Every input is measured in cells, not hand-counted: left block,
# this job's own output, per-window chip chrome (" #I ", optional " dot", the
# active chip's two title margins), the @sl_gap_pad the format opens each chip
# with, the lock chip when the leader is locked, and the format spaces.
_sb_room() {
  local lw rows idx bell act lock=0 n=0 chrome=0 vis
  [[ $sb_client_w =~ ^[0-9]+$ ]] || return 0 # no client -> keep the shipped field
  # the left block as tmux renders it, in cells (see _sb_out_w)
  lw=$(_sb_out_w "$(tmux display -t "$sb_session" -p '#{E:status-left}' 2>/dev/null)")
  [[ $lw =~ ^[0-9]+$ ]] || lw=0
  # `|` separators: a space-separated read collapses an empty #{@bell} and slides
  # window_active into bell, which counted 2 phantom columns for every window.
  rows=$(tmux list-windows -t "$sb_session" -F \
    '#{window_index}|#{@bell}|#{window_active}' 2>/dev/null)
  while IFS='|' read -r idx bell act; do
    [[ $idx =~ ^[0-9]+$ ]] || continue
    n=$((n + 1))
    chrome=$((chrome + ${#idx} + 2))          # " #I " chip
    [[ -n $bell ]] && chrome=$((chrome + 2))  # " dot" on a window that rang
    [[ $act == 1 ]] && chrome=$((chrome + 2)) # " " before the title + trailing " "
    chrome=$((chrome + 1))                    # @sl_gap_pad: the format opens each chip with one
    ((n >= sb_tab_budget)) && break           # past the budget, tmux owns the cut
  done <<<"$rows"
  ((n)) || return 1 # no windows to measure -> say so, like the no-client path
  # the session chip's #() job is not part of the format's width term, so the
  # lock glyph's cells are asked from autolock.sh, the single owner of lock state
  # (the same door lockchip.sh uses): without them the list is 3 cells too wide
  # and tmux clips the row.
  "${BASH_SOURCE[0]%/*}/autolock.sh" locked && lock=3
  # the job's own output, measured by tmux's own width primitive (see above)
  vis=$(_sb_out_w "$1")
  [[ $vis =~ ^[0-9]+$ ]] || vis=0
  # 3 = the two spaces the format puts around the list, plus the cell tmux 3.8
  # spends on the list's own edge: without that cell the budget draws one cell
  # wide and tmux marks the first chip. Measured on the shipped config: a 200-cell
  # client with a wide title keeps 1-3 chips flush and marks at 4; the same holds
  # at 120 cells.
  echo "$((sb_client_w - lw - vis - lock - 3 - chrome))"
}

# _sb_sl_tw — publish @sl_tw, the active chip's title field (cells) for the next
# draw, from _sb_room's measurement. The field is budgeted for the first
# @sl_tab_budget chips, never for the live count: the chip past that budget makes
# the list wider than the space, so tmux trims the tail chips and draws its < >
# markers (04-statusbar.conf owns those marker screens), and the active chip
# survives the trim because it carries list=focus. @sl_title_floor keeps that
# active title readable instead of letting the field collapse; a title shorter
# than the field keeps its own width, so more chips stay visible and nothing is
# marked. 0 means "no room for a title": the conf's guard then drops the whole
# title group.
_sb_sl_tw() {
  local field
  field=$(_sb_room "$1") || return 0 # no client -> keep the shipped field
  if ((field >= 4)); then
    # keep the accent readable: the list overflows instead, and tmux marks it
    ((field < sb_title_floor)) && field=$sb_title_floor
  else
    # under 4 columns a title is a fragment: publish 0 and the conf's
    # #{?#{@sl_tw},...} guard drops the whole title group. 0 is never tmux's
    # "no limit" here, because the guard sits outside the truncation term it
    # would disable.
    field=0
  fi
  tmux set -g @sl_tw "$field"
}

# _sb_cmd — publish @sl_cmd / @sl_cmd_for for the command chip.
# tmux's pane_current_command is only argv[0]. Ask the pane's tty for its foreground
# process group instead (pgid == tpgid), prefer the group leader, and publish its args.
_sb_cmd() {
  local tty name pid pgid tpgid args best='' t b out=''
  local -a w
  read -r tty name < <(tmux display -t "$sb_session" -p \
    '#{pane_tty} #{pane_current_command}' 2>/dev/null)
  tty=${tty#/dev/}
  if [[ -n $tty ]]; then
    while read -r pid pgid tpgid args; do
      [[ $pid =~ ^[0-9]+$ && $pgid == "$tpgid" ]] || continue
      if [[ $pid == "$pgid" ]]; then
        best=$args
        break
      fi                           # the leader
      [[ -n $best ]] || best=$args # else first group member
    done < <(ps -t "$tty" -o pid=,pgid=,tpgid=,args= 2>/dev/null)
  fi
  if [[ -z $best ]]; then
    best=$name # resolver miss: bare name, never blank
  else
    best=${best#-} # login shell "-fish" -> "fish"
  fi
  best=$(_sb_strip "$sb_cmd_strip" "$best") # 1. drop the wrappers
  read -r -a w <<<"$best"                   # 2. path-like words keep their basename
  for t in "${w[@]}"; do
    case $t in
    /* | ./* | ../* | \~/*)
      b=${t%/}
      b=${b##*/}
      [[ -n $b ]] && t=$b
      ;;
    esac
    out+="${out:+ }$t"
  done
  best=${out:-$name}
  ((${#best} > _sb_cmd_max)) && best="${best:0:_sb_cmd_max-1}…" # 3. cap at 15
  best=${best//\#/##}                                           # argv must not be parsed as #[styles]
  tmux set -g @sl_cmd "$best" \; set -g @sl_cmd_for "$name"
}

# _sb_stamp -> the time strings. The conf-owned inputs are read at the top level,
# before the detached fetch forks. The lib's _sb_time takes DATE/CLOCK as
# arguments, so nothing here is a cross-file global.
_sb_stamp() {
  date_str=$(date +%m.%d)
  clock=$(date +"$(_sb_clock_fmt "$clock_fmt")")
}

# _sb_pull -> the slow part: fills gpu/vram/cpu/ram/swap/batt.
_sb_pull() {
  gpu_read
  if [[ $(uname -s) == Darwin ]]; then
    cpu_darwin "$(LC_ALL=C top -l 2 -n 0 -s 1 2>/dev/null)"
    ram_darwin "$(vm_stat 2>/dev/null)" "$(sysctl -n hw.memsize 2>/dev/null)"
    batt_darwin "$(pmset -g batt 2>/dev/null)" || true
  else
    read -r _ u n s i w _ </proc/stat
    total=$((u + n + s + i + w)) idle=$((i + w))
    sleep 0.5 # keeps the pull's #() job under tmux's 1s in-flight window
    read -r _ u n s i w _ </proc/stat
    total2=$((u + n + s + i + w)) idle2=$((i + w))
    cpu_delta "$total" "$idle" "$total2" "$idle2"
    read -r mt ma st sf < <(awk '/^MemTotal:/{t=$2} /^MemAvailable:/{a=$2} /^SwapTotal:/{s=$2} /^SwapFree:/{f=$2} END{print t, a, s, f}' /proc/meminfo)
    ram_pct "$mt" "$ma"
    swap_pct "$st" "$sf"
    batt_linux || true
  fi
}

# _sb_write TS METRICS -> atomic state update (the renderer never sees a partial file).
# mktemp, not $$: the forked fetch inherits the parent's $$, so both writers would
# otherwise share one temp file and interleave into it before the rename.
_sb_write() {
  local tmp
  tmp=$(mktemp "$_sb_state.XXXXXX") || return 1
  printf '%s\n%s\n' "$1" "$2" >"$tmp" && mv "$tmp" "$_sb_state"
}

# _sb_fetch TS -> slow path, runs detached: pull, publish metrics, ask for a redraw.
# Swap rides only while the line it would grow into still leaves the window-list
# chrome room, so that candidate is measured before the segment is composed in;
# measuring the published @sl_tw instead would let a pull grow for the width of an
# earlier draw (a resize from wide to narrow) and flicker the segment on and off.
_sb_fetch() {
  _sb_pull
  sb_room=1 # force the segment into the candidate
  # @sb_out is one server-wide scratch option: measure only while holding the lock,
  # or a draw running at the same moment reads this job's text as its own.
  sb_room=$(
    _sb_lock
    _sb_room "$(compose_metrics)$(_sb_time 1 "$date_str" "$clock")"
  )
  [[ $sb_room =~ ^-?[0-9]+$ ]] || sb_room=
  _sb_write "$1" "$(compose_metrics)"
  tmux refresh-client -S
}

# Renderer: never waits on a pull.
_sb_lock
now=$(date +%s)
_sb_read_state
# read once, before the fork: the detached fetch composes the metric chips, so it
# needs the palette too, and a palette read only in the renderer leaves the cached
# line with empty #[bg=] terms, which tmux paints in the bar's own colour.
_sb_opts
_sb_stamp # the fetch measures the candidate right block, whose time term costs cells
ready=0
[[ -f $_sb_state ]] && ready=1
if ((now - SB_LAST >= $(_sb_interval))); then
  _sb_write "$now" "$SB_CACHE" # claim first so concurrent spawns don't double-fetch
  # stdio + lock fd closed so tmux sees this job exit now, not when the fetch ends
  _sb_fetch "$now" </dev/null >/dev/null 9>&- &
fi
out=$(printf '%s%s' "$SB_CACHE" "$(_sb_time "$ready" "$date_str" "$clock")")
_sb_cmd          # command text for the next draw
_sb_sl_tw "$out" # active-chip field for the next draw
printf '%s' "$out"
