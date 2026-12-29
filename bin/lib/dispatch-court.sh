#!/bin/bash
# bin/lib/dispatch-court.sh — may this queued job start a build, and which jobs
# does this tick ask about? (BH-12021, docs/HOSTED-BOARD-AGENTS.md)
#
# Sourced by bin/fly-dispatch.sh. A job that the client-court gate refuses is
# skipped like a HOLD: it stays queued, and the next job is asked. Each ticket is
# read at most once per tick, and a tick makes at most FLY_DISPATCH_COURT_READS
# gate runs. A tick that stops there leaves a cursor, and the next tick starts
# after it, so N jobs are asked within ceil(N / limit) ticks. Hotfix jobs do not
# follow the cursor: they are asked first in each tick, and use its reads.
#
# The state below is per process: the dispatcher runs each project in its own
# subshell, once per tick. The caller has `say`, STATE_DIR and BIN.

declare -gA COURT_ANS=()   # ticket id -> the gate's answer in this tick
COURT_READS=0              # gate runs in this tick
COURT_STOP=0               # 1 = the limit left a job unasked

# court_limit — the settings row lane.fly-dispatch.fly_dispatch_court_reads (knob
# file catalog/lanes.d/fly-dispatch.knobs.d/), code fallback 10. A value that is
# not a whole number from 1 to 9999 reads as 10.
court_limit() {
  local n="${FLY_DISPATCH_COURT_READS:-10}"
  [[ "$n" =~ ^[1-9][0-9]{0,3}$ ]] || n=10
  printf '%s\n' "$n"
}

# court_ask <project> <ticket-id> <KEY> — rc 0 = go; rc 1 = refused, with one log
# line; rc 2 = the read limit is reached and this job was not asked. Never call
# it in $( ): the answers would be lost.
# A read that failed is a go, as in every dispatcher guard. The gate answers
# unreadable only when no other check of the ticket blocks. A repair row of an
# open PR has no assignee question (assign_refused, bin/lib/assign-gate.sh).
court_ask() {
  local p="$1" t="${2:-}" key="$3" g
  [ -n "$t" ] || return 0
  if [ -z "${COURT_ANS[$t]+x}" ]; then
    [ "$COURT_READS" -lt "$(court_limit)" ] || { COURT_STOP=1; return 2; }
    COURT_READS=$((COURT_READS + 1))
    g=$("$BIN/triage-gate.sh" "$p" --buildable-strict "$t" 2>/dev/null </dev/null) || g=""
    COURT_ANS[$t]="$g"
  fi
  g="${COURT_ANS[$t]}"
  case "$g" in
    "BLOCKED unreadable") return 0 ;;
    "BLOCKED not-assigned-to-builder")
      case "$key" in RB-*|RR-*|LR-*|CP-*|OG-*|FXR-*-*) return 0 ;; esac
      say "$p" "not assigned to a builder agent, skipping $key — it stays queued"; return 1 ;;
    BLOCKED*) say "$p" "client-court, skipping $key ($g) — it stays queued"; return 1 ;;
  esac
  return 0
}

# court_order <project> — job lines on stdin, printed from the one after the
# cursor and then from the start. The key of a line is its first tab field,
# without a directory and `.json`. No cursor, or one that is not in the list:
# list order.
court_order() {
  local cur=""
  [ -r "$STATE_DIR/$1.court" ] && IFS= read -r cur < "$STATE_DIR/$1.court"
  CUR="$cur" awk -F '\t' '
    { k = $1; sub(/.*\//, "", k); sub(/\.json$/, "", k); l[NR] = $0
      if (!at && k == ENVIRON["CUR"]) at = NR }
    END { for (i = 1; i <= NR; i++) print l[(at + i - 1) % NR + 1] }'
}

# court_end <project> <last KEY refused in list order, or empty> — after a pick
# loop: write the cursor when the limit stopped it, else remove it. With no key
# (hotfix jobs used every read) the old cursor stays.
court_end() {
  if [ "$COURT_STOP" = 1 ]; then
    say "$1" "client-court: stopped at the limit after $COURT_READS ticket reads — the next tick goes on from there"
    [ -z "${2:-}" ] || printf '%s\n' "$2" > "$STATE_DIR/$1.court"
  else
    rm -f "${STATE_DIR:?}/$1.court"
  fi
}
