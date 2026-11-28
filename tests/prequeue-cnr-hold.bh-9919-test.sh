#!/bin/bash
# tests/prequeue-cnr-hold.bh-9919-test.sh — BH-9919 (cause `first-run` of
# #9410): a could-not-run record is not a pass. A head whose pre-queue gate
# could not run for (PR, head, main) is not queue-ready: pq_gate answers hold,
# never proceed. Knob MC_PREQUEUE_CNR_HOLD (row
# lane.merge-conductor.mc_prequeue_cnr_hold, default 1); 0 is the old rule.
#
#   H1  cached `could-not-run <at> deadline alerted` for this key -> hold, the
#       why says `could not run` and `not queue-ready`
#   H2  cached `could-not-run <at> dispatch-refused alerted` -> hold
#   H2b a dispatch refused THIS call -> hold, 1 alert with the held tail
#   H3  the knob row 0 -> proceed (the old rule), the alert keeps the old tail
#   H4  pending entry, the run concluded failure -> settle writes
#       could-not-run alerted, word hold, 1 alert ending `held, not
#       queue-ready; asked again when main moves`, no `the batch is the backstop`
#   H5  a second gate call on the same key -> hold, 0 dispatch, still 1 alert
#   H6  an older main's could-not-run (fresh), the current main a miss -> 1
#       dispatch for the current main, hold, no reuse line naming it
#   H7  an older main's green (fresh) -> reused as before, proceed
#   H8  green / no-selection / conflict for this key -> proceed
#   H8b could-not-run for another head of the PR, green for this head -> proceed
#   H9  a refused group dispatch: the alert says held (knob 1) or keeps the old
#       tail (knob 0); the member's record then holds it
#   H10 a could-not-run older than MC_PREQUEUE_CNR_RETRY_S on an unmoved main
#       -> dispatched again for the same key, still hold, entry pending (H10b a
#       refused retry: new record, 1 alert; H10c a fresh one: 0 dispatch; H10d
#       the default retries; H10e the failed run is not adopted, a new run)
#   H11 a stale retry with the workflow probe unreadable -> hold, not proceed
#   H12 a stale retry whose pending write fails -> hold, not proceed
#   H13 the retry's run not listed yet -> settle skips the old failed run
#   H14 a stale record from a group -> the retry drops the old .group sidecar
#
# The real bin/lib/mc-prequeue.sh and its hook dir are sourced in a subshell
# per case. The network seams (gh_rest, gh, lane-alert.sh) are local fakes
# that record every call; the hooks that need a git tree (restamp, migration
# numbers, fast lints, groups, impact reuse) are switched off by their own
# *_wanted seams or knobs. The whole-conductor proof is in
# tests/mc/prequeue-dispatch.bh-4548-test.sh (L6-L9, E3) and
# tests/conductor-queue-on-prequeue.bh-6924-test.sh (Q6).
# Run from anywhere: HARNESS_TEST_SANDBOX=1 bash tests/prequeue-cnr-hold.bh-9919-test.sh
set -uo pipefail
. "$(dirname "$0")/lib/scratch.sh" || exit 1
DIR=$(cd "$(dirname "$0")/.." && pwd)
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); echo "ok: $1"; }
bad() { FAIL=$((FAIL+1)); echo "FAIL: prequeue-cnr-hold: $1"; }
command -v jq >/dev/null || { echo "jq missing — skipping"; exit 0; }
LIB="$DIR/bin/lib/mc-prequeue.sh"
[ -r "$LIB" ] || { bad "setup: bin/lib/mc-prequeue.sh is missing"; exit 1; }

SLUG=example-org/demo-os
NUM=77
URL="https://github.com/$SLUG/pull/$NUM"
HD=$(printf 'a%.0s' $(seq 40))
HX=$(printf 'e%.0s' $(seq 40))
M=$(printf 'c%.0s' $(seq 40))
MOLD=$(printf 'd%.0s' $(seq 40))
NOW=$(date +%s)
iso() { date -u -d "@$1" '+%Y-%m-%dT%H:%M:%SZ'; }

# A fresh fixture dir per case: H is the harness root (lane-alert.sh fake),
# FX holds the fake's answers and the call logs.
setup() {
  C="$T/$1"; H="$C/h"; FX="$C/fx"; MCD="$H/state/merge-conductor"
  mkdir -p "$H/bin" "$H/locks" "$MCD" "$FX"
  printf '#!/bin/bash\nprintf "%%s\\n" "$*" >> "%s/alerts"\n' "$FX" > "$H/bin/lane-alert.sh"; chmod +x "$H/bin/lane-alert.sh"
  : > "$FX/alerts"; : > "$FX/dispatch"; : > "$FX/log"
  echo '{"workflow_runs":[]}' > "$FX/runs.json"
}
# put <head> <main> <state> <at> <run|-> [suites] — a cache line in pq_cache_put's own format.
put() {
  ( MC_STATE_DIR="$MCD"; . "$LIB" >/dev/null 2>&1
    p=$(pq_key "$SLUG" "$NUM" "$1" "$2")
    pq_cache_put "$p" "$3" "$4" "$5" "${6:-}" $([ "$3" = could-not-run ] && echo alerted) ) || bad "fixture: pq_cache_put $*"
}
entry() { cat "$MCD/prequeue/${SLUG//\//_}_${NUM}_$1_$2" 2>/dev/null; }
# gate [knob=value ...] — one pq_gate call on (#77, HD) in a subshell. Prints
# `<verdict>|<PQ_WHY>`.
gate() {
  local kv
  for kv in "$@"; do echo "${kv#*=}" > "$FX/knob.${kv%%=*}"; done
  (
    set +u
    export MC_H="$H" MC_STATE_DIR="$MCD" P=demo PROVIDER=mergify
    unset MC_TICK_ID MC_TICK_DIR HARNESS_REPO MC_MAIN_RED_LABEL
    lane_knob() { [ -f "$FX/knob.$2" ] && cat "$FX/knob.$2"; return 0; }
    mc_log() { printf '%s\n' "$*" >> "$FX/log"; }
    mc_safe_name() { printf '%s' "${1//[^A-Za-z0-9._-]/_}"; }
    mc_use_token() { :; }
    mc_attempt_has() { return 1; }
    mc_attempt_put() { :; }
    mc_rest_var() { local __v="$1" __o __rc=0; shift; __o=$("$@") || __rc=$?; printf -v "$__v" '%s' "$__o"; return "$__rc"; }
    # gh_rest GET <path> — the main tip, the workflow probe, the run list, jobs, annotations, compare.
    gh_rest() {
      printf '%s\n' "$2" >> "$FX/reads"
      case "$2" in
        "repos/$SLUG/commits/main") printf '{"sha":"%s"}' "$(cat "$FX/main")" ;;
        "repos/$SLUG/actions/workflows/prequeue-gate.yml") [ -e "$FX/wfbad" ] && return 1; echo '{"id":5}' ;;
        "repos/$SLUG/actions/workflows/prequeue-gate.yml/runs?"*) cat "$FX/runs.json" ;;
        "repos/$SLUG/actions/runs/"*"/jobs") echo '{"jobs":[]}' ;;
        "repos/$SLUG/compare/"*) echo '{"status":"ahead","ahead_by":1}' ;;
        *) return 44 ;;
      esac
    }
    gh() { printf '%s\n' "$*" >> "$FX/dispatch"; [ ! -e "$FX/refuse" ]; }
    . "$LIB" >/dev/null 2>&1 || exit 97
    # The hooks that need a git tree or labels do not act here.
    pq_restamp_wanted() { return 1; }
    pq_mignum_wanted() { return 1; }
    pq_fastlint_wanted() { return 1; }
    pq_hotfix_skip() { return 1; }
    pq_dispatch_veto() { return 1; }
    pq_merge_test() { return 0; }
    unset -f pq_group_join pq_impact_reuse
    # NOCACHE: a pending write cannot land (a full disk, a read-only state dir).
    [ -e "$FX/nocache" ] && pq_cache_put() { [ "$2" != pending ]; }
    # FLUSH=1: the group flush of this conductor run instead of a gate call.
    if [ "${FLUSH:-0}" = 1 ]; then MC_TICK_ID=t9919; pq_group_flush "$SLUG"; echo "flushed|"; exit 0; fi
    pq_gate "$SLUG" "$NUM" "$URL" "$HD" main >/dev/null
    printf '%s|%s\n' "$PQ_VERDICT" "$PQ_WHY"
  )
}
n() { if [ -s "$1" ]; then grep -c . "$1"; else echo 0; fi; }
# Defaults for every case: the plain gate, no call budget, no main-runs read.
DEF=(MC_PREQUEUE_CALL_BUDGET_S=0 MC_PREQUEUE_MAIN_RUNS=0)

# H1 — a cached could-not-run (deadline) for this key holds.
setup h1; echo "$M" > "$FX/main"; put "$HD" "$M" could-not-run $((NOW - 600)) deadline
OUT=$(gate "${DEF[@]}")
case "$OUT" in
  hold\|*"could not run"*"not queue-ready"*) ok "H1 cached could-not-run (deadline) holds" ;;
  *) bad "H1 cached could-not-run (deadline): want hold with 'could not run ... not queue-ready', got '$OUT'" ;;
esac
case "$OUT" in *"(deadline)"*) ok "H1 the why names the entry's token" ;; *) bad "H1 the why names deadline: '$OUT'" ;; esac
[ "$(n "$FX/dispatch")" = 0 ] && [ "$(n "$FX/alerts")" = 0 ] && ok "H1 no dispatch, no new alert" || bad "H1 no dispatch ($(n "$FX/dispatch")), no alert ($(n "$FX/alerts"))"

# H2 — a cached could-not-run (dispatch-refused) holds.
setup h2; echo "$M" > "$FX/main"; put "$HD" "$M" could-not-run $((NOW - 600)) dispatch-refused
OUT=$(gate "${DEF[@]}")
case "$OUT" in hold\|*"(dispatch-refused)"*) ok "H2 cached could-not-run (dispatch-refused) holds" ;; *) bad "H2 want hold (dispatch-refused), got '$OUT'" ;; esac

# H2b — a dispatch refused in this call: recorded could-not-run, held, one alert.
setup h2b; echo "$M" > "$FX/main"; touch "$FX/refuse"
OUT=$(gate "${DEF[@]}")
case "$OUT" in hold\|*) ok "H2b a refused dispatch holds this tick" ;; *) bad "H2b a refused dispatch: want hold, got '$OUT'" ;; esac
case "$(entry "$HD" "$M")" in "could-not-run "*" dispatch-refused alerted"*) ok "H2b the entry is could-not-run dispatch-refused alerted" ;; *) bad "H2b entry: '$(entry "$HD" "$M")'" ;; esac
[ "$(n "$FX/alerts")" = 1 ] && grep -qF ": held, not queue-ready; asked again when main moves: $URL" "$FX/alerts" \
  && ok "H2b one alert with the held tail" || bad "H2b one alert with the held tail: $(cat "$FX/alerts")"

# H3 — the knob row 0: the old rule, proceed; a refused dispatch keeps the old tail.
setup h3; echo "$M" > "$FX/main"; put "$HD" "$M" could-not-run $((NOW - 600)) deadline
OUT=$(gate "${DEF[@]}" MC_PREQUEUE_CNR_HOLD=0)
case "$OUT" in proceed\|*) ok "H3 knob 0: cached could-not-run proceeds" ;; *) bad "H3 knob 0: want proceed, got '$OUT'" ;; esac
setup h3b; echo "$M" > "$FX/main"; touch "$FX/refuse"
OUT=$(gate "${DEF[@]}" MC_PREQUEUE_CNR_HOLD=0)
case "$OUT" in proceed\|*) ok "H3 knob 0: a refused dispatch proceeds" ;; *) bad "H3 knob 0 refused: want proceed, got '$OUT'" ;; esac
grep -qF ": enqueued without it, the batch is the backstop: $URL" "$FX/alerts" && ok "H3 knob 0: the old alert tail" || bad "H3 knob 0 alert: $(cat "$FX/alerts")"

# H4 — a pending entry whose run concluded failure: settle -> could-not-run, hold, one alert.
setup h4; echo "$M" > "$FX/main"; put "$HD" "$M" pending $((NOW - 300)) 9401
jq -n -c --arg t "prequeue pr=$NUM head=$HD main=$M" --arg at "$(iso $((NOW - 300)))" \
  '{workflow_runs:[{id:9401, display_title:$t, status:"completed", conclusion:"failure", created_at:$at}]}' > "$FX/runs.json"
OUT=$(gate "${DEF[@]}")
case "$OUT" in hold\|*"could not run"*"not queue-ready"*) ok "H4 a failed run settles to hold" ;; *) bad "H4 a failed run: want hold, got '$OUT'" ;; esac
case "$(entry "$HD" "$M")" in "could-not-run $((NOW - 300)) failure alerted"*) ok "H4 the entry is could-not-run failure alerted" ;; *) bad "H4 entry: '$(entry "$HD" "$M")'" ;; esac
[ "$(n "$FX/alerts")" = 1 ] && ok "H4 one alert" || bad "H4 one alert (got $(n "$FX/alerts"))"
A=$(cat "$FX/alerts")
case "$A" in *"prequeue gate could-not-run on head ${HD:0:12} main ${M:0:12} (failure, run 9401): held, not queue-ready; asked again when main moves: $URL") ok "H4 the alert prefix and the held tail" ;;
  *) bad "H4 alert text: '$A'" ;; esac
grep -qF 'the batch is the backstop' <<<"$A" && bad "H4 the old tail is gone with the knob on: '$A'" || ok "H4 no 'the batch is the backstop'"
# H5 — the next call on the same key: held, nothing dispatched, no second alert.
OUT=$(gate "${DEF[@]}")
case "$OUT" in hold\|*) ok "H5 the second call holds" ;; *) bad "H5 second call: want hold, got '$OUT'" ;; esac
[ "$(n "$FX/dispatch")" = 0 ] && [ "$(n "$FX/alerts")" = 1 ] && ok "H5 0 dispatch, still 1 alert" || bad "H5 dispatch $(n "$FX/dispatch"), alerts $(n "$FX/alerts")"

# H6 — an older main's could-not-run inside FRESH_S; the current main is a miss.
setup h6; echo "$M" > "$FX/main"; put "$HD" "$MOLD" could-not-run $((NOW - 300)) deadline
OUT=$(gate "${DEF[@]}")
case "$OUT" in hold\|*) ok "H6 not reused: held" ;; *) bad "H6 an older main's could-not-run: want hold, got '$OUT'" ;; esac
[ "$(n "$FX/dispatch")" = 1 ] && grep -q -- "-f main=$M" "$FX/dispatch" && ok "H6 one dispatch for the current main" || bad "H6 one dispatch for main $M: $(cat "$FX/dispatch")"
grep -q "PREQUEUE reuse #$NUM .*verdict=could-not-run" "$FX/log" && bad "H6 a reuse line names the could-not-run: $(grep 'PREQUEUE reuse' "$FX/log")" || ok "H6 no reuse line for the could-not-run"

# H7 — an older main's green inside FRESH_S: reused as before.
setup h7; echo "$M" > "$FX/main"; put "$HD" "$MOLD" green $((NOW - 300)) 555 tests/a.sh
OUT=$(gate "${DEF[@]}")
case "$OUT" in proceed\|*) ok "H7 an older main's green is reused: proceed" ;; *) bad "H7 want proceed, got '$OUT'" ;; esac
[ "$(n "$FX/dispatch")" = 0 ] && ok "H7 no dispatch" || bad "H7 no dispatch: $(cat "$FX/dispatch")"

# H8 — green, no-selection, conflict for this key proceed.
for v in green no-selection conflict; do
  setup "h8-$v"; echo "$M" > "$FX/main"; put "$HD" "$M" "$v" $((NOW - 300)) 555
  OUT=$(gate "${DEF[@]}")
  case "$OUT" in proceed\|*) ok "H8 $v proceeds" ;; *) bad "H8 $v: want proceed, got '$OUT'" ;; esac
done
# H8b — could-not-run for another head; green for this head.
setup h8b; echo "$M" > "$FX/main"; put "$HX" "$M" could-not-run $((NOW - 300)) deadline; put "$HD" "$M" green $((NOW - 300)) 555
OUT=$(gate "${DEF[@]}")
case "$OUT" in proceed\|*) ok "H8b another head's could-not-run does not hold this head" ;; *) bad "H8b want proceed, got '$OUT'" ;; esac

# H9 — a refused GROUP dispatch: the alert says held while the knob is on, the
# old tail with the knob 0; the member's could-not-run record then holds it.
for k in 1 0; do
  setup "h9-$k"; echo "$M" > "$FX/main"; touch "$FX/refuse"; echo "$k" > "$FX/knob.MC_PREQUEUE_CNR_HOLD"
  GD="$MCD/prequeue/groups"; mkdir -p "$GD"
  printf 'open %s t9919 %s\n%s %s\n' "$NOW" "$M" "$NUM" "$HD" > "$GD/${SLUG//\//_}_${M}_g1234abcd.open"
  put "$HD" "$M" pending "$NOW" -; echo g1234abcd > "$MCD/prequeue/${SLUG//\//_}_${NUM}_${HD}_$M.group"
  FLUSH=1 gate "${DEF[@]}" >/dev/null
  if [ "$k" = 1 ]; then
    grep -qF "(group-dispatch-refused) for #$NUM: held, not queue-ready; asked again when main moves" "$FX/alerts" \
      && ok "H9 a refused group dispatch: the alert says held" || bad "H9 knob 1 group alert: '$(cat "$FX/alerts")'"
    OUT=$(gate "${DEF[@]}")
    case "$OUT" in hold\|*"(group-dispatch-refused)"*) ok "H9 the member's could-not-run then holds" ;; *) bad "H9 the member after the refusal: want hold, got '$OUT'" ;; esac
  else
    grep -qF "(group-dispatch-refused) for #$NUM: enqueued without it, the batch is the backstop" "$FX/alerts" \
      && ok "H9 knob 0: the old group alert tail" || bad "H9 knob 0 group alert: '$(cat "$FX/alerts")'"
  fi
done

# H10 — a could-not-run is not held forever (lead BLOCK on #10061): main never
# moves (an Actions outage), so a record older than MC_PREQUEUE_CNR_RETRY_S
# (row lane.merge-conductor.mc_prequeue_cnr_retry_s) is asked again: one new
# dispatch for the same (PR, head, main), and the answer is still hold.
OLD=$((NOW - 4000))
setup h10; echo "$M" > "$FX/main"; put "$HD" "$M" could-not-run "$OLD" dispatch-refused
touch -d "@$OLD" "$MCD/prequeue/${SLUG//\//_}_${NUM}_${HD}_$M"
OUT=$(gate "${DEF[@]}" MC_PREQUEUE_CNR_RETRY_S=1800)
case "$OUT" in hold\|*"dispatched for main ${M:0:12}"*) ok "H10 a stale could-not-run on an unmoved main is dispatched again, held" ;; *) bad "H10 stale could-not-run: want hold with a new dispatch, got '$OUT'" ;; esac
[ "$(n "$FX/dispatch")" = 1 ] && grep -q -- "-f main=$M" "$FX/dispatch" && ok "H10 one dispatch for the same main" || bad "H10 one dispatch for main $M: '$(cat "$FX/dispatch")'"
case "$(entry "$HD" "$M")" in "pending "*) ok "H10 the entry is pending again" ;; *) bad "H10 entry: '$(entry "$HD" "$M")'" ;; esac
# H10b — the retry refused again: a new could-not-run record, held, one alert.
setup h10b; echo "$M" > "$FX/main"; put "$HD" "$M" could-not-run "$OLD" deadline; touch "$FX/refuse"
touch -d "@$OLD" "$MCD/prequeue/${SLUG//\//_}_${NUM}_${HD}_$M"
OUT=$(gate "${DEF[@]}" MC_PREQUEUE_CNR_RETRY_S=1800)
case "$OUT" in hold\|*"(dispatch-refused)"*) ok "H10b a refused retry holds" ;; *) bad "H10b refused retry: want hold (dispatch-refused), got '$OUT'" ;; esac
[ "$(n "$FX/dispatch")" = 1 ] && [ "$(n "$FX/alerts")" = 1 ] && ok "H10b 1 dispatch, 1 alert" || bad "H10b dispatch $(n "$FX/dispatch"), alerts $(n "$FX/alerts")"
# H10c — a fresh could-not-run (younger than the retry age) still holds, no dispatch.
setup h10c; echo "$M" > "$FX/main"; put "$HD" "$M" could-not-run $((NOW - 600)) dispatch-refused
OUT=$(gate "${DEF[@]}" MC_PREQUEUE_CNR_RETRY_S=1800)
case "$OUT" in hold\|*"(dispatch-refused)"*) ok "H10c a fresh could-not-run still holds" ;; *) bad "H10c want hold, got '$OUT'" ;; esac
[ "$(n "$FX/dispatch")" = 0 ] && ok "H10c no dispatch" || bad "H10c no dispatch: '$(cat "$FX/dispatch")'"
# H10d — the default (no row) retries too: a stale record is never held for good.
setup h10d; echo "$M" > "$FX/main"; put "$HD" "$M" could-not-run "$OLD" deadline
touch -d "@$OLD" "$MCD/prequeue/${SLUG//\//_}_${NUM}_${HD}_$M"
OUT=$(gate "${DEF[@]}")
[ "$(n "$FX/dispatch")" = 1 ] && ok "H10d the default retry age dispatches a stale record again" || bad "H10d default: want 1 dispatch, got '$OUT' dispatch '$(cat "$FX/dispatch")'"
# H10e — the run that failed is still in the run list under the same title: the
# retry does not adopt it (that would only write could-not-run again), it pays
# for a new run.
setup h10e; echo "$M" > "$FX/main"; put "$HD" "$M" could-not-run $((OLD - 100)) failure
touch -d "@$OLD" "$MCD/prequeue/${SLUG//\//_}_${NUM}_${HD}_$M"
jq -n -c --arg t "prequeue pr=$NUM head=$HD main=$M" --arg at "$(iso $((OLD - 100)))" \
  '{workflow_runs:[{id:9402, display_title:$t, status:"completed", conclusion:"failure", created_at:$at}]}' > "$FX/runs.json"
OUT=$(gate "${DEF[@]}" MC_PREQUEUE_CNR_RETRY_S=1800)
[ "$(n "$FX/dispatch")" = 1 ] && ok "H10e the failed run is not adopted, one new dispatch" || bad "H10e want 1 dispatch, got '$OUT' dispatch '$(cat "$FX/dispatch")'"
grep -q "PREQUEUE adopt #$NUM .*run=9402" "$FX/log" && bad "H10e adopted the failed run: $(grep 'PREQUEUE adopt' "$FX/log")" || ok "H10e no adopt of the failed run"

# H11 — review BLOCK on the H10 repair: a stale could-not-run retried while
# the workflow probe is unreadable (a GitHub outage) keeps the hold; it never
# answers "enqueued without the gate".
STALE() { put "$HD" "$M" could-not-run "$OLD" "${1:-dispatch-refused}"; touch -d "@$OLD" "$MCD/prequeue/${SLUG//\//_}_${NUM}_${HD}_$M"; }
setup h11; echo "$M" > "$FX/main"; STALE; touch "$FX/wfbad"
OUT=$(gate "${DEF[@]}" MC_PREQUEUE_CNR_RETRY_S=1800)
case "$OUT" in hold\|*"could not run"*) ok "H11 stale could-not-run + unreadable probe: hold" ;; *) bad "H11 stale could-not-run + unreadable probe: want hold, got '$OUT'" ;; esac
[ "$(n "$FX/dispatch")" = 0 ] && ok "H11 no dispatch" || bad "H11 no dispatch: '$(cat "$FX/dispatch")'"
# H12 — the same retry when the pending entry cannot be written: hold, not proceed.
setup h12; echo "$M" > "$FX/main"; STALE; touch "$FX/nocache"
OUT=$(gate "${DEF[@]}" MC_PREQUEUE_CNR_RETRY_S=1800)
case "$OUT" in hold\|*"could not run"*) ok "H12 stale could-not-run + cache unwritable: hold" ;; *) bad "H12 stale could-not-run + cache unwritable: want hold, got '$OUT'" ;; esac
# H13 — the retry's run is not listed yet; the old failed run is: settle does
# not read the failed run again (no new could-not-run, no alert), it waits.
setup h13; echo "$M" > "$FX/main"; STALE failure
jq -n -c --arg t "prequeue pr=$NUM head=$HD main=$M" --arg at "$(iso $((OLD - 100)))" \
  '{workflow_runs:[{id:9403, display_title:$t, status:"completed", conclusion:"failure", created_at:$at}]}' > "$FX/runs.json"
gate "${DEF[@]}" MC_PREQUEUE_CNR_RETRY_S=1800 >/dev/null
OUT=$(gate "${DEF[@]}" MC_PREQUEUE_CNR_RETRY_S=1800)
case "$(entry "$HD" "$M")" in "pending "*) ok "H13 the retry's entry stays pending, the old failed run is not read" ;; *) bad "H13 entry: '$(entry "$HD" "$M")' (out '$OUT')" ;; esac
[ "$(n "$FX/alerts")" = 0 ] && ok "H13 no alert" || bad "H13 no alert: '$(cat "$FX/alerts")'"
# H14 — the stale record came from a group run: the retry drops the old .group
# sidecar, so settle never reads the old group's could-not-run again.
setup h14; echo "$M" > "$FX/main"; STALE group-dispatch-refused
echo g0dd0000 > "$MCD/prequeue/${SLUG//\//_}_${NUM}_${HD}_$M.group"
gate "${DEF[@]}" MC_PREQUEUE_CNR_RETRY_S=1800 >/dev/null
[ -e "$MCD/prequeue/${SLUG//\//_}_${NUM}_${HD}_$M.group" ] && bad "H14 the old .group sidecar is still there" || ok "H14 the retry drops the old .group sidecar"
[ "$(n "$FX/dispatch")" = 1 ] && ok "H14 one dispatch" || bad "H14 one dispatch: '$(cat "$FX/dispatch")'"

echo "prequeue-cnr-hold.bh-9919: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
