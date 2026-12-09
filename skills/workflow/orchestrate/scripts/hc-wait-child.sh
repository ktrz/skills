#!/usr/bin/env bash
# Wait for one hc child to finish: its report's last line is END.
#
# Usage: hc-wait-child.sh <child> <report-path> [max-seconds]
#
# Run it in the background (Claude Code: run_in_background); its exit is the
# "child finished" signal. Child status is never taken as completion:
#   - a fresh child shows `idle` (turn 0) before its first turn,
#   - a child that backgrounds work ends its turn `done` before the report exists,
#   - some harnesses (opencode) never report status (`null`).
# Status alone ends the wait only when the child has sat stopped (done, or
# idle after turn 0) on one turn for HC_WAIT_DONE seconds with no END: that
# covers a report written under another name or a turn ended on a question,
# without trusting a short `done` while background work runs.
#
# A child that ends its turn on purpose while a background job runs (one that
# wakes it on exit) makes its report's last line `WAITING <N>[s|m|h] <what>`
# (no unit = minutes). Until N has passed since the report was last written,
# the stopped clock stays at zero; after that the HC_WAIT_DONE countdown runs.
#
# stdout: one line `hc-wait-child: <child> <result> ...`
# exit: 0 done (report ends in END) | 2 child exited, no END | 3 child unknown
#       | 4 blocked (dialog: tell the user, `hc attach <child>`) | 5 error status
#       | 6 never started: idle at turn 0 for HC_WAIT_UNSENT seconds (default 60),
#         so the brief likely sits unsent in its input box (still idle at
#         turn 0 in `hc get` and brief shown by `hc read` → `hc keys <child> enter`)
#       | 7 stopped, no END: status done (or idle after turn 0) on one turn for
#         HC_WAIT_DONE seconds (default 300, 0 = off); the line names the report
#         as missing, unfinished or past its WAITING time, lists files changed
#         near it around the wait (minutes, rounded up; up to 5, so a report under another
#         name usually shows up there; a hint, not a guarantee) and, for a local terminal, processes still running under
#         the child other than harness helpers (a long job shows up there)
#       | 124 max-seconds passed (default 1800, 0 = none); the line notes a live
#         WAITING hold, else the report state as for 7, plus running jobs as for 7 | 64 usage or jq missing
#
# A child with null status (opencode) never counts as stopped: only END, exit
# or max-seconds end its wait, so keep a limit.
set -uo pipefail

child=${1:-}
report=${2:-}
max=${3:-1800}
poll=${HC_WAIT_POLL:-10}
unsent=${HC_WAIT_UNSENT:-60}
done_after=${HC_WAIT_DONE:-300}

if [[ -z "$child" || -z "$report" || ! "$max" =~ ^[0-9]+$ || ! "$poll" =~ ^[0-9]+$ || ! "$unsent" =~ ^[0-9]+$ || ! "$done_after" =~ ^[0-9]+$ ]]; then
  echo "usage: hc-wait-child.sh <child> <report-path> [max-seconds]" >&2
  exit 64
fi
# Base 10: bash arithmetic reads 08 as bad octal and 010 as 8.
max=$(( 10#$max )) poll=$(( 10#$poll )) unsent=$(( 10#$unsent )) done_after=$(( 10#$done_after ))
command -v jq >/dev/null 2>&1 || { echo "hc-wait-child: jq not found" >&2; exit 64; }

start=$SECONDS
idle0_since=""
stopped_since=""
stopped_turn=""
finish() { echo "hc-wait-child: $child $1"; exit "$2"; }
# Cap a blocking duration by the seconds left before max (max=0: no cap).
capped() {
  local want=$1 left
  if (( max > 0 )); then
    left=$(( max - (SECONDS - start) ))
    (( left < 1 )) && left=1
    (( want > left )) && want=$left
  fi
  echo "$want"
}
# Last line with a non-space character, so trailing blank lines after END
# still count (LF or CRLF: awk's NF counts a lone \r as a field).
last_line() { awk '/[^[:space:]]/ { l = $0 } END { print l }' "$report"; }
has_end() { [[ -f "$report" ]] && [[ "$(last_line | tr -d '[:space:]')" == END ]]; }
# A well-formed WAITING line: duration (up to 6 digits) and optional unit.
waiting_re='^[[:space:]]*WAITING[[:space:]]+([0-9]{1,6})([smh]?)([[:space:]]|$)'
# Seconds left on a `WAITING <N>[s|m|h] <what>` last line, counted from the
# report's mtime; fails when there is none, it is malformed or it has expired.
waiting_left() {
  local line n unit secs mtime left
  [[ -f "$report" ]] || return 1
  line=$(last_line)
  [[ "$line" =~ $waiting_re ]] || return 1
  n=$(( 10#${BASH_REMATCH[1]} )) # 08 would be read as octal
  unit=${BASH_REMATCH[2]:-m}
  case "$unit" in
    s) secs=$n ;;
    h) secs=$(( n * 3600 )) ;;
    *) secs=$(( n * 60 )) ;;
  esac
  # GNU stat first: BSD rejects -c, while GNU accepts -f as something else.
  mtime=$(stat -c %Y "$report" 2>/dev/null || stat -f %m "$report" 2>/dev/null)
  [[ "$mtime" =~ ^[0-9]+$ ]] || return 1
  left=$(( mtime + secs - $(date +%s) ))
  (( left > 0 )) || return 1
  echo "$left"
}
# Harness processes and their own helpers, never a job the child started.
helpers='(^|/)(claude|codex|agy|opencode|cursor-agent|agent|caffeinate)( |$)'
# Leaf processes still running under a local child's terminal, minus helpers:
# a render or test run the child is waiting on shows up here. Skipped for a
# terminal on another machine, or one whose pid now names another program.
busy_hint() {
  local pid argv0 cmd found
  pid=$(jq -r '.pid // empty' <<<"$json")
  [[ "$pid" =~ ^[0-9]+$ ]] || return 0
  [[ -z "$(jq -r '.machine // empty' <<<"$json")" ]] || return 0
  argv0=$(jq -r '.argv[0] // empty' <<<"$json")
  cmd=$(ps -o command= -p "$pid" 2>/dev/null) || return 0
  [[ -z "$argv0" || "$cmd" == *"$(basename "$argv0")"* ]] || return 0
  found=$(ps -A -o pid=,ppid=,etime=,%cpu=,command= 2>/dev/null | awk -v root="$pid" -v skip="$helpers" '
    { pp[$1] = $2; et[$1] = $3; cpu[$1] = $4; c = $0
      sub(/^ *[0-9]+ +[0-9]+ +[^ ]+ +[^ ]+ +/, "", c); cmd[$1] = c; order[++n] = $1 }
    END {
      tree[root] = 1
      do { grew = 0
        for (i = 1; i <= n; i++) { p = order[i]
          if (!(p in tree) && (pp[p] in tree)) { tree[p] = 1; grew = 1 } }
      } while (grew)
      for (i = 1; i <= n; i++) { p = order[i]; if (p != root && p in tree) parent[pp[p]] = 1 }
      for (i = 1; i <= n; i++) { p = order[i]
        if (p == root || !(p in tree) || (p in parent) || cmd[p] ~ skip) continue
        printf "%s (%s, %s%% cpu), ", substr(cmd[p], 1, 60), et[p], cpu[p]
        if (++k == 3) break }
    }')
  [[ -n "$found" ]] && printf '; still running under it: %s' "${found%, }"
  return 0
}
# Why a stopped child has no END, plus files changed near the report since the
# waiter started: a report written under another name shows up here.
report_hint() {
  local dir mins found
  if [[ -f "$report" && "$(last_line)" =~ $waiting_re ]]; then
    printf 'report=%s says %s, past that time' "$report" "$(last_line | tr -d '\r')"
  elif [[ -f "$report" ]]; then
    printf 'report=%s exists, last line not END' "$report"
  else
    printf 'no report at %s' "$report"
  fi
  dir=$(dirname "$report")
  [[ -d "$dir" ]] || return 0
  mins=$(( (SECONDS - start) / 60 + 1 ))
  found=$(find "$dir" -maxdepth 1 -type f -mmin "-$mins" ! -name "$(basename "$report")" 2>/dev/null | head -n 5 | tr '\n' ' ')
  [[ -n "$found" ]] && printf '; changed near it: %s' "${found% }"
  return 0
}

while :; do
  has_end && finish "done report=$report" 0

  if ! json=$(hc get "$child" --json 2>/dev/null); then
    finish "unknown (hc get failed)" 3
  fi
  # Top-level .state is the terminal lifecycle (live, exited, ...);
  # .status.state is the agent's own status. Never grep: records.<id>.state also exists.
  life=$(jq -r '.state // empty' <<<"$json")
  status=$(jq -r '.status.state // "null"' <<<"$json")
  turn=$(jq -r '.turn // 0' <<<"$json")

  if [[ "$life" != live ]]; then
    has_end && finish "done report=$report" 0
    finish "exited without END (state=$life turn=$turn); hc read $child --lines 80" 2
  fi
  case "$status" in
    blocked) finish "blocked (turn=$turn); tell the user: hc attach $child" 4 ;;
    error) finish "error status (turn=$turn); hc read $child --lines 80" 5 ;;
  esac

  # Idle before its first turn: normal for a few seconds after launch, but one
  # that stays there never got its brief submitted (seen with parallel launches).
  if [[ "$status" == idle && "$turn" == 0 ]]; then
    [[ -z "$idle0_since" ]] && idle0_since=$SECONDS
    if (( unsent > 0 && SECONDS - idle0_since >= unsent )); then
      finish "never started (idle at turn 0 for ${unsent}s): brief likely unsent; only if hc get $child still shows idle at turn 0 and hc read $child --lines 20 shows the brief in its input box: hc keys $child enter" 6
    fi
  else
    idle0_since=""
  fi

  # Stopped on one turn with no END. A short `done` can mean background work
  # still running, so only a long one counts; a new turn or working resets it.
  if [[ "$status" == done || ( "$status" == idle && "$turn" != 0 ) ]]; then
    if [[ -z "$stopped_since" || "$turn" != "$stopped_turn" ]]; then
      stopped_since=$SECONDS
      stopped_turn=$turn
    fi
    # A live WAITING line starts the clock at the hold's end, so the grace
    # period runs after the hold, not from the last poll before it expired.
    if left=$(waiting_left) && (( SECONDS + left > stopped_since )); then
      stopped_since=$(( SECONDS + left ))
    fi
    if (( done_after > 0 && SECONDS - stopped_since >= done_after )); then
      # END may have landed while hc get ran, after the top-of-loop check.
      has_end && finish "done report=$report" 0
      finish "stopped without END ($status at turn=$turn for ${done_after}s): $(report_hint)$(busy_hint); hc read $child --lines 40" 7
    fi
  else
    stopped_since=""
  fi

  if (( max > 0 && SECONDS - start >= max )); then
    if left=$(waiting_left); then
      hint="report WAITING hold has $(( (left + 59) / 60 ))m left: the child is waiting on a job, start the waiter again"
    else
      hint=$(report_hint)
    fi
    finish "no END after ${max}s (status=$status turn=$turn): $hint$(busy_hint); hc read $child --lines 40" 124
  fi

  if [[ "$status" == working ]]; then
    # Returns when the child stops working; the loop then re-checks the report.
    # A failed wait falls back to a sleep, skipped once the deadline has passed.
    hc wait "$child" --timeout "$(capped 180)" >/dev/null 2>&1 ||
      { (( max > 0 && SECONDS - start >= max )) || sleep "$(capped "$poll")"; }
  else
    # idle/done/null: hc wait would return at once (or, for null, only on exit),
    # so poll: the report or a new turn can still arrive.
    sleep "$(capped "$poll")"
  fi
done
