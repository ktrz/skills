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
# Status alone ends the wait only when the child has sat `done` on one turn
# for HC_WAIT_DONE seconds with no END: that
# covers a report written under another name or a turn ended on a question,
# without trusting a short `done` while background work runs.
#
# stdout: one line `hc-wait-child: <child> <result> ...`
# exit: 0 done (report ends in END) | 2 child exited, no END | 3 child unknown
#       | 4 blocked (dialog: tell the user, `hc attach <child>`) | 5 error status
#       | 6 never started: idle at turn 0 for HC_WAIT_UNSENT seconds (default 60),
#         so the brief likely sits unsent in its input box (still idle at
#         turn 0 in `hc get` and brief shown by `hc read` → `hc keys <child> enter`)
#       | 7 stopped, no END: status done on one turn for HC_WAIT_DONE seconds
#         (default 300, 0 = off); a prompt to look, not a finish. The line names
#         the report as missing or unfinished and lists up to 5 files changed
#         near it around the wait (minutes, rounded up), so a report under
#         another name usually shows up there: a hint, not a guarantee
#       | 124 max-seconds passed (default 1800, 0 = none) | 64 usage or jq missing
#
# A child with null status (opencode), or one that reports idle rather than
# done after a turn, never counts as stopped: only END, exit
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
# Base 10: a leading zero (08, 010) would otherwise read as octal.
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
has_end() { [[ -f "$report" ]] && [[ "$(awk '/[^[:space:]]/ { l = $0 } END { print l }' "$report" | tr -d '[:space:]')" == END ]]; }
# Why a stopped child has no END, plus files changed near the report since the
# waiter started: a report written under another name shows up here.
report_hint() {
  local dir mins found
  if [[ -f "$report" ]]; then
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

  # Done on one turn with no END. A short `done` can mean background work
  # still running, so only a long one counts; a new turn or working resets it.
  if [[ "$status" == done ]]; then
    if [[ -z "$stopped_since" || "$turn" != "$stopped_turn" ]]; then
      stopped_since=$SECONDS
      stopped_turn=$turn
    fi
    if (( done_after > 0 && SECONDS - stopped_since >= done_after )); then
      # END may have landed while hc get ran, after the top-of-loop check.
      has_end && finish "done report=$report" 0
      finish "stopped without END (done at turn=$turn for ${done_after}s): $(report_hint); hc read $child --lines 40" 7
    fi
  else
    stopped_since=""
  fi

  if (( max > 0 && SECONDS - start >= max )); then
    finish "no END after ${max}s (status=$status turn=$turn); hc read $child --lines 40" 124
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
