#!/bin/bash
# tests/pr-stale-queue-ladder.bh-11379-test.sh — BH-11379 W2 (#9557 item 6):
# READY and QUEUED rows enter the stale ladder (bin/lib/pr-owner/stale.sh ->
# bin/lib/pr-owner/stale-queue.sh).
#
#   L1  READY 31 min -> one stalerdy row, the key joins the sweep's keyed spawn
#   L2  the same head next tick -> nothing; a new head -> one more
#   L3  READY 10 min -> nothing, no GitHub read
#   L4  QUEUED 7 h -> one requeue, 0 pushes, 0 rebases, 0 transitions
#   L5  ticks 2-3 requeue, tick 4 -> one alert and no 4th requeue, tick 5 ->
#       nothing; a new head starts at 1 again
#   L6  the sweep's own knob reads (bin/pr-owner-sweep.sh, ph_knob): a row at
#       0 for a kill flag or a threshold -> READY/QUEUED skipped as before
#       BH-11379; no row -> the defaults act; the seed fragment holds the 5 rows
#   plus the negative list: hold label, held, CONFLICTING, draft, MERGING,
#   repo-scoped run, rungs unset (= the ladder before BH-11379).
#
# The hook is sourced the way bin/pr-owner-sweep.sh calls it; every
# collaborator is a recording stub (no GitHub, no jobs worker, no vendor).
set -uo pipefail
. "$(dirname "$0")/lib/scratch.sh" || exit 1
DIR=$(cd "$(dirname "$0")/.." && pwd)
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); }
bad() { FAIL=$((FAIL+1)); echo "FAIL: $1"; }
command -v jq >/dev/null || { echo "jq missing — skipping"; exit 0; }
[ -r "$DIR/bin/lib/pr-owner/stale.sh" ] || { echo "FAIL: bin/lib/pr-owner/stale.sh missing"; exit 1; }
[ -r "$DIR/bin/lib/pr-owner/stale-queue.sh" ] || { echo "FAIL: bin/lib/pr-owner/stale-queue.sh missing"; exit 1; }

NOW0=1790000000; NOW=$NOW0
MN=60; HR=3600; DY=86400
iso() { date -u -d "@$1" +%Y-%m-%dT%H:%M:%SZ; }
UH="$T/uh"; CALLS="$T/calls.log"; SAYF="$T/say.log"
mkdir -p "$UH/bin" "$UH/logs" "$T/fakebin" "$T/att"
SLUG=o/tq
HEAD1=1111111111111111111111111111111111111111
HEAD2=2222222222222222222222222222222222222222
printf '#!/bin/bash\nprintf "%%s\\n" "$*" >> "%s/lane-alert.txt"\nexit 0\n' "$T" > "$UH/bin/lane-alert.sh"
printf '#!/bin/bash\nprintf "GIT %%s\\n" "$*" >> "%s"\nexit 0\n' "$CALLS" > "$T/fakebin/git"
chmod +x "$UH/bin/lane-alert.sh" "$T/fakebin/git"

gh_rest() {
  printf 'GH %s %s\n' "$1" "$2" >> "$CALLS"
  case "$2" in
    repos/*/commits/*) printf '{"commit":{"committer":{"date":"%s"}},"parents":[]}\n' "$(iso $((NOW - 7 * DY)))" ;;
    repos/*/pulls/*)   printf '{"state":"open","updated_at":"%s","head":{"ref":"ticket/tq-9"},"labels":%s}\n' "$(iso $((NOW - DY)))" "${F_LABELS:-[]}" ;;
    *) return 75 ;;
  esac
}
gh_rest_comment() { printf 'COMMENT %s %s\n' "$1" "$2" >> "$CALLS"; }
gh_rest_close()   { printf 'CLOSE %s %s\n' "$1" "$2" >> "$CALLS"; }
_jobs_req() {
  printf 'JOBS %s %s\n' "$1" "$2" >> "$CALLS"
  case "$2" in /api/verdicts\?*) printf '{"rows":[],"standing":null}' ;; /api/verdict\?*) return 2 ;; *) return 1 ;; esac
}
akey() { printf '%s' "$*" | tr ' /' '__'; }
pr_attempt_has() { printf 'ATT_HAS %s\n' "$*" >> "$CALLS"; [ -n "${F_ATT_RC:-}" ] && return "$F_ATT_RC"; [ -e "$T/att/$(akey "$@")" ] && return 0; return 2; }
pr_attempt_put() { printf 'ATT_PUT %s\n' "$*" >> "$CALLS"; : > "$T/att/$(akey "$@")"; }
pr_attempt_del() { printf 'ATT_DEL %s\n' "$*" >> "$CALLS"; rm -f "$T/att/$(akey "$@")"; }
pr_attempt_list() { return 2; }
mc_row_get() {
  [ -n "${F_STATE:-}" ] || return 0
  printf '%s\t%s\t%s\t%s\tdef\t-\t%s\thttps://github.com/%s/pull/%s\n' "$1" "$F_STATE" "$((NOW - F_STATE_AGE))" "${F_HEAD:-$HEAD1}" "${F_WHY:--}" "$SLUG" "${1##*#}"
}
mc_handoff_owns() { return 1; }
mc_transition() { printf 'TRANSITION %s\n' "$*" >> "$CALLS"; }
mc_rebase()     { printf 'MC_REBASE %s\n' "$*" >> "$CALLS"; }
mc_requeue_mergify() { printf 'MC_REQUEUE %s\n' "$*" >> "$CALLS"; return "${F_RQ_RC:-0}"; }
hold_check()    { printf 'HOLD %s %s\n' "$1" "$2" >> "$CALLS"; return "${F_HOLD:-0}"; }
say() { printf '%s\n' "$*" >> "$SAYF"; }
# shellcheck source=bin/lib/pr-owner/stale.sh
. "$DIR/bin/lib/pr-owner/stale.sh" || exit 1

RESET() {
  : > "$CALLS"; : > "$SAYF"; : > "$T/lane-alert.txt"; : > "$T/keys"
  rm -f "$T/att/"*
  unset F_KNOBS_SWEEP F_ROWS F_CREATED_AGE F_LABELS F_ATT_RC F_HOLD F_RQ_RC F_HEAD F_DRAFT F_MERGEABLE F_LIVE F_KNOBS_OFF F_WHY
  NOW=$NOW0; F_STATE=READY; F_STATE_AGE=$((31 * MN))
}
TICK() { : > "$CALLS"; : > "$SAYF"; : > "$T/keys"; }
# HOOK — one per-PR call, the way bin/pr-owner-sweep.sh makes it, in a
# subshell; PO_ENROLLED_KEYS (the sweep's keyed spawn list) lands in $T/keys.
HOOK() { (
  PO_PROJECT=tq PO_SLUG=$SLUG PO_NUM=9 PO_HEAD="${F_HEAD:-$HEAD1}" PO_AUTHOR=harness-bot
  PO_CLASS=OWNED PO_KEY=TQ-9 PO_CREATED="$(iso $((NOW - ${F_CREATED_AGE:-$((2 * DY))})))"
  PO_DRAFT="${F_DRAFT:-0}" PO_MERGEABLE="${F_MERGEABLE:-MERGEABLE}" PO_OWNED=1
  PO_STALE_REBASE_H=24 PO_STALE_REPLAN_D=5 PO_STALE_CLOSE_D=10
  if [ -n "${F_KNOBS_SWEEP:-}" ]; then
    LOG="$T/sweep-knobs.log"; eval "$F_KNOBS_SWEEP"
  elif [ -z "${F_KNOBS_OFF:-}" ]; then
    PO_STALE_READY_RUNG=1 PO_STALE_QUEUED_RUNG=1 PO_STALE_READY_MIN=30 PO_STALE_QUEUED_H=6 PO_STALE_QUEUED_MAX=3
  fi
  PO_ENROLL_LIVE="${F_LIVE:-1}" PO_ENROLLED_KEYS=""
  PO_STALE_NOW=$NOW MAX_ACTIONS=5 DRY=0 H="$UH" HARNESS="$UH"
  PATH="$T/fakebin:$PATH"
  po_stale </dev/null; rc=$?
  printf '%s' "$PO_ENROLLED_KEYS" > "$T/keys"
  exit "$rc"
); }
N() { grep -c -- "$1" "$CALLS" 2>/dev/null || true; }
LOGHAS() { grep -q -- "$1" "$SAYF" 2>/dev/null; }
NALERT() { grep -c . "$T/lane-alert.txt" 2>/dev/null || true; }

# ---- L1 READY 31 min -> one keyed run --------------------------------------
RESET; HOOK; rc=$?
[ "$rc" = 0 ] && ok || bad "L1 rc 0 (acted), got $rc (log: $(cat "$SAYF"))"
[ "$(N "ATT_PUT $SLUG 9 stalerdy $HEAD1")" = 1 ] && ok || bad "L1 one stalerdy row (calls: $(cat "$CALLS"))"
[ "$(cat "$T/keys")" = "$SLUG#9" ] && ok || bad "L1 the PR joins the keyed spawn (keys '$(cat "$T/keys")')"
LOGHAS "STALE_RUNG ready-kick $SLUG#9" && ok || bad "L1 ready-kick line (log: $(cat "$SAYF"))"
[ "$(N MC_REQUEUE)$(N TRANSITION)$(N MC_REBASE)$(N CLOSE)$(N COMMENT)" = 00000 ] && ok || bad "L1 no requeue/transition/rebase/close/comment (calls: $(cat "$CALLS"))"

# ---- L2 the same head next tick -> nothing; a new head -> one more ---------
TICK; HOOK; rc=$?
[ "$rc" = 2 ] && [ "$(N ATT_PUT)" = 0 ] && [ -z "$(cat "$T/keys")" ] && ok || bad "L2 same head: declined, no row, no key (rc $rc, calls: $(cat "$CALLS"))"
TICK; F_HEAD=$HEAD2; HOOK; rc=$?
[ "$rc" = 0 ] && [ "$(N "ATT_PUT $SLUG 9 stalerdy $HEAD2")" = 1 ] && [ "$(cat "$T/keys")" = "$SLUG#9" ] && ok || bad "L2 new head: one more kick (rc $rc, calls: $(cat "$CALLS"))"

# ---- L3 READY 10 min -> nothing, no GitHub read ----------------------------
RESET; F_STATE_AGE=$((10 * MN)); HOOK; rc=$?
[ "$rc" = 2 ] && [ "$(N ATT_PUT)" = 0 ] && [ "$(N 'GH ')" = 0 ] && [ -z "$(cat "$T/keys")" ] && ok || bad "L3 READY 10 min: nothing (rc $rc, calls: $(cat "$CALLS"))"

# ---- L4 QUEUED 7 h -> one requeue, no push ---------------------------------
RESET; F_STATE=QUEUED; F_STATE_AGE=$((7 * HR)); HOOK; rc=$?
[ "$rc" = 0 ] && ok || bad "L4 rc 0, got $rc (log: $(cat "$SAYF"))"
[ "$(N "MC_REQUEUE $SLUG https://github.com/$SLUG/pull/9 $HEAD1")" = 1 ] && ok || bad "L4 one mc_requeue_mergify (calls: $(cat "$CALLS"))"
[ "$(N "ATT_PUT $SLUG 9 staleq $HEAD1 1")" = 1 ] && ok || bad "L4 staleq row n=1 (calls: $(cat "$CALLS"))"
[ "$(N 'GIT ')$(N MC_REBASE)$(N TRANSITION)$(N CLOSE)" = 0000 ] && ok || bad "L4 0 pushes, rebases, transitions, closes (calls: $(cat "$CALLS"))"
[ -z "$(cat "$T/keys")" ] && [ "$(NALERT)" = 0 ] && ok || bad "L4 no keyed spawn, no alert"
LOGHAS "STALE_RUNG queued-requeue $SLUG#9 ${HEAD1:0:12} state=QUEUED age=7h n=1/3" && ok || bad "L4 queued-requeue line (log: $(cat "$SAYF"))"
RESET; F_STATE=QUEUED; F_STATE_AGE=$((5 * HR)); HOOK; rc=$?
[ "$rc" = 2 ] && [ "$(N MC_REQUEUE)" = 0 ] && ok || bad "L4 QUEUED 5 h: nothing (rc $rc)"

# ---- L5 at most 3 requeues a head, then one alert --------------------------
RESET; F_STATE=QUEUED; F_STATE_AGE=$((7 * HR))
HOOK; TICK; HOOK; TICK; HOOK
[ -e "$T/att/$(akey "$SLUG" 9 staleq "$HEAD1 3")" ] && ok || bad "L5 three requeues on one head"
TICK; HOOK; rc=$?
[ "$rc" = 0 ] && [ "$(N MC_REQUEUE)" = 0 ] && [ "$(NALERT)" = 1 ] && ok || bad "L5 tick 4: one alert, no 4th requeue (rc $rc, alerts $(NALERT), calls: $(cat "$CALLS"))"
grep -q -- "--id stale-queued-o-tq-9 pr-owner-sweep/stale" "$T/lane-alert.txt" && ok || bad "L5 alert id (got: $(cat "$T/lane-alert.txt"))"
LOGHAS "STALE_RUNG queued-alert $SLUG#9" && ok || bad "L5 queued-alert line"
TICK; HOOK; rc=$?
[ "$rc" = 2 ] && [ "$(N MC_REQUEUE)" = 0 ] && [ "$(NALERT)" = 1 ] && ok || bad "L5 tick 5: nothing more (rc $rc, alerts $(NALERT))"
TICK; F_HEAD=$HEAD2; HOOK
[ "$(N "ATT_PUT $SLUG 9 staleq $HEAD2 1")" = 1 ] && [ "$(N MC_REQUEUE)" = 1 ] && ok || bad "L5 a new head starts at 1 (calls: $(cat "$CALLS"))"
RESET; F_STATE=QUEUED; F_STATE_AGE=$((7 * HR)); F_RQ_RC=1; HOOK
[ -e "$T/att/$(akey "$SLUG" 9 staleq "$HEAD1 1")" ] && LOGHAS "rc=1" && ok || bad "L5 a refused requeue still spends its row (log: $(cat "$SAYF"))"

# ---- the negative list -----------------------------------------------------
for st in READY QUEUED; do
  RESET; F_STATE=$st; F_STATE_AGE=$((7 * HR)); F_LABELS='[{"name":"Hold"}]'; HOOK; rc=$?
  [ "$rc" = 2 ] && [ "$(N ATT_PUT)$(N MC_REQUEUE)" = 00 ] && LOGHAS "labelled hold/parked" && ok || bad "N1 $st labelled hold: skipped (rc $rc, log: $(cat "$SAYF"))"
  RESET; F_STATE=$st; F_STATE_AGE=$((7 * HR)); F_HOLD=1; HOOK; rc=$?
  [ "$rc" = 2 ] && [ "$(N ATT_PUT)$(N MC_REQUEUE)" = 00 ] && ok || bad "N2 $st held: skipped (rc $rc)"
  RESET; F_STATE=$st; F_STATE_AGE=$((7 * HR)); F_MERGEABLE=CONFLICTING; HOOK; rc=$?
  [ "$rc" = 2 ] && [ "$(N ATT_PUT)$(N MC_REQUEUE)" = 00 ] && ok || bad "N3 $st conflicting: skipped (rc $rc)"
  RESET; F_STATE=$st; F_STATE_AGE=$((7 * HR)); F_ATT_RC=1; HOOK; rc=$?
  [ "$rc" = 2 ] && [ "$(N ATT_PUT)$(N MC_REQUEUE)" = 00 ] && ok || bad "N4 $st unreadable ledger: nothing (rc $rc)"
  RESET; F_STATE=$st; F_STATE_AGE=$((7 * HR)); F_KNOBS_OFF=1; HOOK; rc=$?
  [ "$rc" = 2 ] && [ "$(N ATT_PUT)$(N MC_REQUEUE)$(N TRANSITION)" = 000 ] && ok || bad "N5 $st rungs unset: skipped as before BH-11379 (rc $rc, calls: $(cat "$CALLS"))"
done
RESET; F_STATE=MERGING; F_STATE_AGE=$((7 * DY)); HOOK; rc=$?
[ "$rc" = 2 ] && [ "$(N ATT_PUT)$(N MC_REQUEUE)$(N TRANSITION)" = 000 ] && ok || bad "N6 MERGING: nothing (rc $rc)"
RESET; F_LIVE=0; HOOK; rc=$?
[ "$rc" = 2 ] && [ "$(N ATT_PUT)" = 0 ] && [ -z "$(cat "$T/keys")" ] && ok || bad "N7 repo-scoped run: no row, no key (rc $rc)"
RESET; F_STATE=WAIT_REVIEW; F_STATE_AGE=$((31 * MN)); HOOK; rc=$?
[ "$(N stalerdy)$(N staleq)" = 00 ] && ok || bad "N8 a WAIT_REVIEW row never takes a queue rung"

# N9: the queue rungs lower the cheap gate only to the local row read. A
# WAIT_REVIEW PR 2 h old (rebase_hours=24) still makes no GitHub or jobs read.
RESET; F_STATE=WAIT_REVIEW; F_CREATED_AGE=$((2 * HR)); HOOK; rc=$?
[ "$rc" = 2 ] && [ "$(N 'GH ')$(N 'JOBS ')$(N ATT_)" = 000 ] && ok || bad "N9 a young WAIT_REVIEW PR: no read (rc $rc, calls: $(cat "$CALLS"))"
RESET; F_CREATED_AGE=$((2 * HR)); HOOK; rc=$?
[ "$rc" = 0 ] && [ "$(N "ATT_PUT $SLUG 9 stalerdy $HEAD1")" = 1 ] && ok || bad "N9 control: a READY PR 2 h old still takes its rung (rc $rc)"

# ---- L6 the sweep's knob reads: a row at 0 = the ladder before BH-11379 ----
# The knob lines are read out of bin/pr-owner-sweep.sh itself and run against a
# stub setting_get, so this pins the production read, not a copy of it.
SEED=$(ls "$DIR"/worker/jobs/schema.d/*-bh-11379-stale-queue-knobs.sql 2>/dev/null | head -1)
if [ -n "$SEED" ]; then
  for kv in ready_rung:1 queued_rung:1 ready_merge_minutes:30 queued_hours:6 queued_requeue_max:3; do
    grep -q "('pr_stale\.${kv%%:*}','${kv#*:}'" "$SEED" && ok || bad "L6 seed row pr_stale.${kv%%:*}=${kv#*:} in $SEED"
  done
  grep -qi "INSERT OR IGNORE INTO settings" "$SEED" && ok || bad "L6 the seed is INSERT OR IGNORE"
else
  bad "L6 no worker/jobs/schema.d/*-bh-11379-stale-queue-knobs.sql seed fragment"
fi
KLINES=$(grep -E '^PO_STALE_(READY_RUNG|QUEUED_RUNG|READY_MIN|QUEUED_H|QUEUED_MAX)=\$\(ph_knob pr_stale\.' "$DIR/bin/pr-owner-sweep.sh")
[ "$(printf '%s\n' "$KLINES" | grep -c .)" = 5 ] && ok || bad "L6 five ph_knob reads in bin/pr-owner-sweep.sh (got: $KLINES)"
# shellcheck source=bin/lib/pr-health.sh
. "$DIR/bin/lib/pr-health.sh" || exit 1
# F_ROWS: space-separated key=value rows; a key not named answers rc 2 (no row).
setting_get() {
  local kv
  for kv in ${F_ROWS:-}; do [ "${kv%%=*}" = "$1" ] && { printf '%s\n' "${kv#*=}"; return 0; }; done
  return 2
}
L6CASE() { # <state> <age> <rows> <want rc> <label>
  RESET; F_STATE=$1; F_STATE_AGE=$2; F_ROWS=$3; F_KNOBS_SWEEP=$KLINES; HOOK; rc=$?
  if [ "$4" = 2 ]; then
    [ "$rc" = 2 ] && [ "$(N ATT_PUT)$(N MC_REQUEUE)$(N TRANSITION)$(N 'GH ')" = 0000 ] && [ -z "$(cat "$T/keys")" ] && ok \
      || bad "L6 $5: skipped as today (rc $rc, calls: $(cat "$CALLS"))"
  else
    [ "$rc" = 0 ] && [ "$(N "ATT_PUT $SLUG 9 stale")" = 1 ] && ok || bad "L6 $5: acts (rc $rc, calls: $(cat "$CALLS"), log: $(cat "$SAYF"))"
  fi
}
L6CASE READY  $((31 * MN)) "pr_stale.ready_rung=0"            2 "READY, ready_rung row 0"
L6CASE QUEUED $((7 * HR))  "pr_stale.queued_rung=0"           2 "QUEUED, queued_rung row 0"
L6CASE READY  $((31 * MN)) "pr_stale.ready_merge_minutes=0"   2 "READY, ready_merge_minutes row 0"
L6CASE QUEUED $((7 * HR))  "pr_stale.queued_hours=0"          2 "QUEUED, queued_hours row 0"
L6CASE QUEUED $((7 * HR))  "pr_stale.queued_requeue_max=0"    2 "QUEUED, queued_requeue_max row 0"
L6CASE READY  $((31 * MN)) ""                                 0 "READY, no rows (default on, 30 min)"
L6CASE QUEUED $((7 * HR))  ""                                 0 "QUEUED, no rows (default on, 6 h)"
L6CASE READY  $((31 * MN)) "pr_stale.ready_merge_minutes=45"  2 "READY 31 min, ready_merge_minutes row 45"
unset -f setting_get

# ---- L7 APPROVED_NOT_QUEUED: one line per tick from the PR record ---------
# The seeded record is the conductor detail rows the sweep already read this
# tick (po_mc_read: key state reason head since). 2 READY rows (45 min, 12 min),
# one READY row with no since, and rows that are not READY.
REC="$T/anq.tsv"
{
  printf 'o/tq#7\tREADY\treviewed\t%s\t%s\n'   "$HEAD1" "$((NOW0 - 45 * MN))"
  printf 'o/tq#8\tREADY\treviewed\t%s\t%s\n'   "$HEAD2" "$((NOW0 - 12 * MN))"
  printf 'o/tq#9\tQUEUED\tenqueued\t%s\t%s\n'  "$HEAD1" "$((NOW0 - 9 * HR))"
  printf 'o/tq#10\tWAIT_REVIEW\t-\t%s\t%s\n'   "$HEAD1" "$((NOW0 - 3 * DY))"
  printf 'o/tq#11\tMERGED\tlanded\t%s\t%s\n'   "$HEAD1" "$((NOW0 - 2 * DY))"
} > "$REC"
command -v _po_stale_approved_not_queued >/dev/null 2>&1 && ok || bad "L7 _po_stale_approved_not_queued is not defined"
L7=$(_po_stale_approved_not_queued "$REC" "$NOW0" 30 0 2>&1)
[ "$L7" = "APPROVED_NOT_QUEUED n=2 oldest=o/tq#7:45m over_window=1 window=30m" ] && ok || bad "L7 line from the seeded record (got '$L7')"
printf 'o/tq#12\tREADY\treviewed\t%s\t-\n' "$HEAD1" >> "$REC"
L7=$(_po_stale_approved_not_queued "$REC" "$NOW0" 30 0 2>&1)
[ "$L7" = "APPROVED_NOT_QUEUED n=3 oldest=o/tq#7:45m over_window=1 window=30m no_since=1" ] && ok || bad "L7 a READY row with no since counts, has no age (got '$L7')"
: > "$T/anq-empty.tsv"
L7=$(_po_stale_approved_not_queued "$T/anq-empty.tsv" "$NOW0" 30 0 2>&1)
[ "$L7" = "APPROVED_NOT_QUEUED n=0 oldest=- over_window=0 window=30m" ] && ok || bad "L7 empty record: n=0 (got '$L7')"
L7=$(_po_stale_approved_not_queued "$T/anq-empty.tsv" "$NOW0" 30 2 2>&1)
[ "$L7" = "APPROVED_NOT_QUEUED n=0 oldest=- over_window=0 window=30m unread_repos=2" ] && ok || bad "L7 an unread record is named, not read as 0 (got '$L7')"
L7=$(_po_stale_approved_not_queued "$T/no-such-file" "$NOW0" 30 0 2>&1)
[ "$L7" = "APPROVED_NOT_QUEUED n=0 oldest=- over_window=0 window=30m" ] && ok || bad "L7 a missing file is an empty record (got '$L7')"
# The production call: bin/pr-owner-sweep.sh appends each repo's detail rows
# (no new read) and says the line once, after the tick totals.
SW="$DIR/bin/pr-owner-sweep.sh"
grep -q 'cat "\$TD/mc-detail.tsv" >> "\$TD/anq.tsv"' "$SW" && ok || bad "L7 the sweep keeps each repo's detail rows for the tick line"
[ "$(grep -c 'say "\$(_po_stale_approved_not_queued ' "$SW")" = 1 ] && ok || bad "L7 the sweep says the line once per tick"
awk '/say "tick totals:/{t=NR} /say "\$\(_po_stale_approved_not_queued /{a=NR} END{exit !(t && a > t)}' "$SW" && ok || bad "L7 the line follows the tick totals"

echo "pr-stale-queue-ladder.bh-11379: $PASS passed, $FAIL failed"
[ "$FAIL" = 0 ]
