#!/bin/bash
# tests/mc-prequeue-cnr-cap.bh-10645-test.sh — BH-10645: THE COULD-NOT-RUN TRY
# CAP. BH-9919 holds a head whose pre-queue gate could not run and asks again
# after MC_PREQUEUE_CNR_RETRY_S. This ticket caps the tries per (PR, head):
# after MC_PREQUEUE_CNR_RETRY_MAX (default 3) retries, the next could-not-run
# answers proceed, adds the queue-solo label and sends ONE warn keyed
# `pqcnr:<slug>#<n>@<head12>`. Each hold under the cap writes one
# `PREQUEUE_CNR` log line. Knob 0 = BH-9919 as on main.
#
#   C1  1st could-not-run, empty ledger -> hold, 1 PREQUEUE_CNR hold line, 1
#       try in the ledger, no label, no alert
#   C1b the same record read on a 2nd tick -> hold, still 1 try (one record
#       counts once), a 2nd PREQUEUE_CNR line
#   C2  the cap boundary: 2 earlier tries + this one (3 = MC_PREQUEUE_CNR_RETRY_MAX,
#       2 retries spent) -> hold
#   C3  3 earlier tries + this one (3 retries spent) -> proceed, exactly 1
#       queue-solo label call, exactly 1 warn with id
#       pqcnr:example-org/demo-os#77@<head12>, a PREQUEUE_CNR proceed-solo line
#   C3b a 2nd gate call at the cap -> proceed, still 1 label call, still 1 warn
#   C3c the knob row 1: 1 earlier try + this one -> proceed solo
#   C4  knob 0 with 10 earlier tries -> hold (BH-9919), no PREQUEUE_CNR line,
#       no label, no alert, the ledger untouched
#   C5  an unreadable ledger (a directory where the file is) -> hold, a
#       PREQUEUE_CNR line with ledger=unreadable, no label, no alert
#   C5b a ledger with a line it cannot parse -> hold (fail closed)
#   C6  at the cap, the label write refused -> hold, no alert, no capped mark;
#       the next call with the label working -> proceed, 1 alert
#   C7  a stale record under the cap -> dispatched again (BH-9919 retry), hold
#   C7b a stale record at the cap -> proceed solo, no new dispatch
#   C8  at the cap on a non-mergify project -> proceed, no label, 1 warn
#   C9  a green record for the head, with tries in the ledger -> proceed, no
#       label, no alert, no PREQUEUE_CNR line
#
# The real bin/lib/mc-prequeue.sh and its hook dir are sourced in a subshell
# per case; the network seams (gh_rest, gh, lane-alert.sh, mc_label_add) are
# local fakes that record every call (the tests/prequeue-cnr-hold.bh-9919-test.sh
# pattern).
# Run from anywhere: HARNESS_TEST_SANDBOX=1 bash tests/mc-prequeue-cnr-cap.bh-10645-test.sh
set -uo pipefail
. "$(dirname "$0")/lib/scratch.sh" || exit 1
DIR=$(cd "$(dirname "$0")/.." && pwd)
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); echo "ok: $1"; }
bad() { FAIL=$((FAIL+1)); echo "FAIL: mc-prequeue-cnr-cap: $1"; }
command -v jq >/dev/null || { echo "jq missing — skipping"; exit 0; }
LIB="$DIR/bin/lib/mc-prequeue.sh"
[ -r "$LIB" ] || { bad "setup: bin/lib/mc-prequeue.sh is missing"; exit 1; }
[ -r "$DIR/bin/lib/mc-prequeue.d/cnr-cap.sh" ] || bad "setup: bin/lib/mc-prequeue.d/cnr-cap.sh is missing"

SLUG=example-org/demo-os
NUM=77
URL="https://github.com/$SLUG/pull/$NUM"
HD=$(printf 'a%.0s' $(seq 40))
M=$(printf 'c%.0s' $(seq 40))
NOW=$(date +%s)
OLD=$((NOW - 4000))
WANT_ID="pqcnr:$SLUG#$NUM@${HD:0:12}"

setup() {
  C="$T/$1"; H="$C/h"; FX="$C/fx"; MCD="$H/state/merge-conductor"
  mkdir -p "$H/bin" "$MCD" "$FX"
  printf '#!/bin/bash\nprintf "%%s\\n" "$*" >> "%s/alerts"\n' "$FX" > "$H/bin/lane-alert.sh"; chmod +x "$H/bin/lane-alert.sh"
  : > "$FX/alerts"; : > "$FX/dispatch"; : > "$FX/log"; : > "$FX/labels"
  echo '{"workflow_runs":[]}' > "$FX/runs.json"
  echo "$M" > "$FX/main"
  LEDGER="$MCD/prequeue/cnr-tries/${SLUG//\//_}_${NUM}_$HD"
  REC="$MCD/prequeue/${SLUG//\//_}_${NUM}_${HD}_$M"
}
# put <state> <at> <token> — the cache line for (#77, HD, M), in pq_cache_put's format.
put() {
  ( MC_STATE_DIR="$MCD"; . "$LIB" >/dev/null 2>&1
    pq_cache_put "$(pq_key "$SLUG" "$NUM" "$HD" "$M")" "$1" "$2" "$3" "" $([ "$1" = could-not-run ] && echo alerted) ) || bad "fixture: pq_cache_put $*"
}
# tries <n> — n earlier could-not-run records in the ledger (older mains).
tries() {
  local i; mkdir -p "${LEDGER%/*}"
  for i in $(seq "$1"); do printf 'try %s_%s_%s_%040d %s\n' "${SLUG//\//_}" "$NUM" "$HD" "$i" "$((NOW - 9000 + i))" >> "$LEDGER"; done
}
gate() {
  local kv
  for kv in "$@"; do echo "${kv#*=}" > "$FX/knob.${kv%%=*}"; done
  (
    set +u
    export MC_H="$H" MC_STATE_DIR="$MCD" P=demo PROVIDER="${PROV:-mergify}" MERGES=1
    unset MC_TICK_ID MC_TICK_DIR HARNESS_REPO MC_MAIN_RED_LABEL
    lane_knob() { [ -f "$FX/knob.$2" ] && cat "$FX/knob.$2"; return 0; }
    mc_log() { printf '%s\n' "$*" >> "$FX/log"; }
    mc_safe_name() { printf '%s' "${1//[^A-Za-z0-9._-]/_}"; }
    mc_use_token() { :; }
    mc_attempt_has() { return 1; }
    mc_attempt_put() { :; }
    mc_label_add() { printf '%s %s %s\n' "$1" "$2" "$3" >> "$FX/labels"; [ ! -e "$FX/labelfail" ]; }
    mc_rest_var() { local __v="$1" __o __rc=0; shift; __o=$("$@") || __rc=$?; printf -v "$__v" '%s' "$__o"; return "$__rc"; }
    gh_rest() {
      case "$2" in
        "repos/$SLUG/commits/main") printf '{"sha":"%s"}' "$(cat "$FX/main")" ;;
        "repos/$SLUG/actions/workflows/prequeue-gate.yml") echo '{"id":5}' ;;
        "repos/$SLUG/actions/workflows/prequeue-gate.yml/runs?"*) cat "$FX/runs.json" ;;
        "repos/$SLUG/actions/runs/"*"/jobs") echo '{"jobs":[]}' ;;
        "repos/$SLUG/compare/"*) echo '{"status":"ahead","ahead_by":1}' ;;
        *) return 44 ;;
      esac
    }
    gh() { printf '%s\n' "$*" >> "$FX/dispatch"; return 0; }
    . "$LIB" >/dev/null 2>&1 || exit 97
    pq_restamp_wanted() { return 1; }
    pq_mignum_wanted() { return 1; }
    pq_fastlint_wanted() { return 1; }
    pq_hotfix_skip() { return 1; }
    pq_dispatch_veto() { return 1; }
    pq_merge_test() { return 0; }
    unset -f pq_group_join pq_impact_reuse
    pq_gate "$SLUG" "$NUM" "$URL" "$HD" main >/dev/null
    printf '%s|%s\n' "$PQ_VERDICT" "$PQ_WHY"
  )
}
n() { if [ -s "$1" ]; then grep -c . "$1"; else echo 0; fi; }
cnrlines() { grep -c 'PREQUEUE_CNR' "$FX/log" 2>/dev/null || true; }
ntry() { if [ -f "$LEDGER" ]; then grep -c '^try ' "$LEDGER"; else echo 0; fi; }
DEF=(MC_PREQUEUE_CALL_BUDGET_S=0 MC_PREQUEUE_MAIN_RUNS=0)

# C1 — the first could-not-run holds, logs one PREQUEUE_CNR line, counts one try.
setup c1; put could-not-run $((NOW - 600)) deadline
OUT=$(gate "${DEF[@]}")
case "$OUT" in hold\|*"could not run"*) ok "C1 the 1st could-not-run holds" ;; *) bad "C1 want hold, got '$OUT'" ;; esac
[ "$(cnrlines)" = 1 ] && grep -q "$SLUG#$NUM PREQUEUE_CNR hold .*head=${HD:0:12}.*try=1 .*retry_max=3" "$FX/log" \
  && ok "C1 one PREQUEUE_CNR hold line names the head, try 1 and the cap" || bad "C1 PREQUEUE_CNR line: '$(cat "$FX/log")'"
[ "$(ntry)" = 1 ] && ok "C1 the ledger has 1 try" || bad "C1 ledger tries: $(ntry) ('$(cat "$LEDGER" 2>/dev/null)')"
[ "$(n "$FX/labels")" = 0 ] && [ "$(n "$FX/alerts")" = 0 ] && ok "C1 no label, no alert" || bad "C1 labels $(n "$FX/labels") alerts $(n "$FX/alerts")"
# C1b — the same record on the next tick: still one try, one more log line.
OUT=$(gate "${DEF[@]}")
case "$OUT" in hold\|*) ok "C1b the same record holds again" ;; *) bad "C1b want hold, got '$OUT'" ;; esac
[ "$(ntry)" = 1 ] && ok "C1b one record counts once" || bad "C1b ledger tries: $(ntry)"
[ "$(cnrlines)" = 2 ] && ok "C1b a PREQUEUE_CNR line per hold" || bad "C1b PREQUEUE_CNR lines: $(cnrlines)"

# C2 — the boundary: this is the 3rd could-not-run (2 retries spent of 3) -> hold.
setup c2; tries 2; put could-not-run $((NOW - 600)) deadline
OUT=$(gate "${DEF[@]}")
case "$OUT" in hold\|*) ok "C2 the 3rd could-not-run (2 retries spent) holds" ;; *) bad "C2 want hold, got '$OUT'" ;; esac
[ "$(ntry)" = 3 ] && grep -q 'PREQUEUE_CNR hold .*try=3 ' "$FX/log" && ok "C2 try 3 counted and logged" || bad "C2 tries $(ntry), log '$(cat "$FX/log")'"
[ "$(n "$FX/labels")" = 0 ] && [ "$(n "$FX/alerts")" = 0 ] && ok "C2 no label, no alert under the cap" || bad "C2 labels $(n "$FX/labels") alerts $(n "$FX/alerts")"

# C3 — the 4th could-not-run (3 retries spent) proceeds solo with one warn.
setup c3; tries 3; put could-not-run $((NOW - 600)) deadline
OUT=$(gate "${DEF[@]}")
case "$OUT" in proceed\|*solo*) ok "C3 at the cap: proceed, the why says solo" ;; *) bad "C3 want proceed (solo), got '$OUT'" ;; esac
[ "$(n "$FX/labels")" = 1 ] && grep -qx "$SLUG $NUM queue-solo" "$FX/labels" && ok "C3 exactly one queue-solo label call" || bad "C3 labels: '$(cat "$FX/labels")'"
[ "$(n "$FX/alerts")" = 1 ] && grep -q -- "--id $WANT_ID" "$FX/alerts" && grep -q -- '--severity warn' "$FX/alerts" \
  && ok "C3 exactly one warn keyed $WANT_ID" || bad "C3 alerts: '$(cat "$FX/alerts")'"
grep -q "PREQUEUE_CNR proceed-solo .*try=4 .*retry_max=3" "$FX/log" && ok "C3 a PREQUEUE_CNR proceed-solo line" || bad "C3 log: '$(cat "$FX/log")'"
# C3b — asked again before it is queued: proceed, no second label, no second warn.
OUT=$(gate "${DEF[@]}")
case "$OUT" in proceed\|*) ok "C3b a 2nd call at the cap proceeds" ;; *) bad "C3b want proceed, got '$OUT'" ;; esac
[ "$(n "$FX/labels")" = 1 ] && [ "$(n "$FX/alerts")" = 1 ] && ok "C3b still one label call, one warn" || bad "C3b labels $(n "$FX/labels") alerts $(n "$FX/alerts")"
# C3c — the knob row 1: the 2nd could-not-run is past the cap.
setup c3c; tries 1; put could-not-run $((NOW - 600)) deadline
OUT=$(gate "${DEF[@]}" MC_PREQUEUE_CNR_RETRY_MAX=1)
case "$OUT" in proceed\|*) ok "C3c knob 1: the 2nd could-not-run proceeds" ;; *) bad "C3c want proceed, got '$OUT'" ;; esac
[ "$(n "$FX/alerts")" = 1 ] && ok "C3c one warn" || bad "C3c alerts $(n "$FX/alerts")"

# C4 — knob 0 is BH-9919 as on main.
setup c4; tries 10; put could-not-run $((NOW - 600)) deadline
B4=$(cat "$LEDGER")
OUT=$(gate "${DEF[@]}" MC_PREQUEUE_CNR_RETRY_MAX=0)
case "$OUT" in hold\|*"could not run"*) ok "C4 knob 0: hold (BH-9919)" ;; *) bad "C4 want hold, got '$OUT'" ;; esac
[ "$(cnrlines)" = 0 ] && [ "$(n "$FX/labels")" = 0 ] && [ "$(n "$FX/alerts")" = 0 ] && ok "C4 knob 0: no PREQUEUE_CNR line, no label, no alert" \
  || bad "C4 knob 0: lines $(cnrlines) labels $(n "$FX/labels") alerts $(n "$FX/alerts")"
[ "$(cat "$LEDGER")" = "$B4" ] && ok "C4 knob 0: the ledger is untouched" || bad "C4 ledger changed"

# C5 — an unreadable ledger fails closed: hold.
setup c5; mkdir -p "$LEDGER"; put could-not-run $((NOW - 600)) deadline
OUT=$(gate "${DEF[@]}")
case "$OUT" in hold\|*) ok "C5 unreadable ledger: hold" ;; *) bad "C5 want hold, got '$OUT'" ;; esac
grep -q 'PREQUEUE_CNR hold .*ledger=unreadable' "$FX/log" && ok "C5 the line says ledger=unreadable" || bad "C5 log: '$(cat "$FX/log")'"
[ "$(n "$FX/labels")" = 0 ] && [ "$(n "$FX/alerts")" = 0 ] && ok "C5 no label, no alert" || bad "C5 labels $(n "$FX/labels") alerts $(n "$FX/alerts")"
# C5b — a line the ledger reader cannot parse fails closed too, even past the cap.
setup c5b; tries 5; echo 'garbage line' >> "$LEDGER"; put could-not-run $((NOW - 600)) deadline
OUT=$(gate "${DEF[@]}")
case "$OUT" in hold\|*) ok "C5b an unparsable ledger line: hold" ;; *) bad "C5b want hold, got '$OUT'" ;; esac
[ "$(n "$FX/alerts")" = 0 ] && ok "C5b no alert" || bad "C5b alerts $(n "$FX/alerts")"

# C6 — the label write refused: hold, no warn, no mark; then it works.
setup c6; tries 3; put could-not-run $((NOW - 600)) deadline; touch "$FX/labelfail"
OUT=$(gate "${DEF[@]}")
case "$OUT" in hold\|*) ok "C6 label refused: hold" ;; *) bad "C6 want hold, got '$OUT'" ;; esac
[ "$(n "$FX/alerts")" = 0 ] && ! grep -q '^capped ' "$LEDGER" && ok "C6 no warn, no capped mark" || bad "C6 alerts $(n "$FX/alerts"), ledger '$(cat "$LEDGER")'"
rm -f "$FX/labelfail"
OUT=$(gate "${DEF[@]}")
case "$OUT" in proceed\|*) ok "C6 the next call proceeds" ;; *) bad "C6 next: want proceed, got '$OUT'" ;; esac
[ "$(n "$FX/alerts")" = 1 ] && ok "C6 one warn after the label lands" || bad "C6 alerts $(n "$FX/alerts")"

# C7 — a stale record under the cap: the BH-9919 retry still dispatches.
setup c7; tries 1; put could-not-run "$OLD" deadline; touch -d "@$OLD" "$REC"
OUT=$(gate "${DEF[@]}")
case "$OUT" in hold\|*) ok "C7 stale under the cap: hold" ;; *) bad "C7 want hold, got '$OUT'" ;; esac
[ "$(n "$FX/dispatch")" = 1 ] && ok "C7 one retry dispatch" || bad "C7 dispatch: '$(cat "$FX/dispatch")'"
[ "$(ntry)" = 2 ] && ok "C7 the stale record counted before the retry" || bad "C7 tries $(ntry)"
# C7b — a stale record at the cap: no new dispatch, proceed solo.
setup c7b; tries 3; put could-not-run "$OLD" deadline; touch -d "@$OLD" "$REC"
OUT=$(gate "${DEF[@]}")
case "$OUT" in proceed\|*) ok "C7b stale at the cap: proceed" ;; *) bad "C7b want proceed, got '$OUT'" ;; esac
[ "$(n "$FX/dispatch")" = 0 ] && [ "$(n "$FX/labels")" = 1 ] && ok "C7b no new dispatch, one label" || bad "C7b dispatch $(n "$FX/dispatch") labels $(n "$FX/labels")"

# C8 — not a Mergify project: proceed, no label, one warn.
setup c8; tries 3; put could-not-run $((NOW - 600)) deadline
OUT=$(PROV=github gate "${DEF[@]}")
case "$OUT" in proceed\|*) ok "C8 non-mergify at the cap: proceed" ;; *) bad "C8 want proceed, got '$OUT'" ;; esac
[ "$(n "$FX/labels")" = 0 ] && [ "$(n "$FX/alerts")" = 1 ] && ok "C8 no label, one warn" || bad "C8 labels $(n "$FX/labels") alerts $(n "$FX/alerts")"

# C9 — a green after holds: the cap is not asked.
setup c9; tries 3; put green $((NOW - 600)) 123
OUT=$(gate "${DEF[@]}")
case "$OUT" in proceed\|) ok "C9 a green proceeds with no cap why" ;; *) bad "C9 want 'proceed|', got '$OUT'" ;; esac
[ "$(cnrlines)" = 0 ] && [ "$(n "$FX/labels")" = 0 ] && [ "$(n "$FX/alerts")" = 0 ] && ok "C9 no PREQUEUE_CNR line, no label, no alert" \
  || bad "C9 lines $(cnrlines) labels $(n "$FX/labels") alerts $(n "$FX/alerts")"

echo "mc-prequeue-cnr-cap: $PASS passed, $FAIL failed"
[ "$FAIL" = 0 ]
