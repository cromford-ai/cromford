#!/bin/bash
# tests/mc-closed-probe-record.bh-11117-test.sh — the closed-unmerged probe of
# the merge conductor skips a candidate that the PR record's trusted open list
# holds (BH-11117, plan .harness/specs/BH-11117/plan-mc.md).
#
# THE COST THIS PINS. closed_unmerged_rows (bin/lib/mc/settle.sh) probes up to
# GH_PR_LIST_REST_PAGES candidates a tick with one `pulls/<n>` read each. A
# candidate is a PR of the harness's own records that is not on the tick's open
# list. That list is author-filtered, so on a repo with outside authors
# (project-9, project-4) every enrolled open PR is a candidate for ever, and each
# probe answers OPEN. Hub, 2026-12-01: 3,062 probes, 310 closed; project-9
# candidates=39 = its whole open list.
#
#   R1  4 candidates, the trusted record open list holds 3: only the 4th is
#       probed, it settles CLOSED, the 3 memos are not touched, the log line
#       ends `record_open=3`, deferred=0, one pr_record_list call
#   R2  the record list misses (rc 1): the probe of today (3 of 4, budget 3),
#       record_open=0
#   R3  MC_CLOSED_PROBE_RECORD=0: no pr_record_list call, the probe of today
#   R4  no pr_record_list function (no lib): the probe of today
#   R5  no candidate: no pr_record_list call, no CLOSED-PROBE line
#   R6  a record list that holds every candidate: 0 probes, deferred=0
#   R7  the knob row exists, default 1, read in bin/lib/mc/settle.sh
#   V1  0 network calls: every read went to a stub
#
# HOW. The conductor lib (bin/lib/mc/settle.sh) is sourced from a scratch
# harness (scratch_install_closure); mc_rest_pr_json and pr_record_list are
# stubs over fixture files.
# Run: HARNESS_TEST_SANDBOX=1 bash tests/mc-closed-probe-record.bh-11117-test.sh   (exit 0 = pass)
set -uo pipefail
. "$(dirname "$0")/lib/scratch.sh" || exit 1
DIR=$(cd "$(dirname "$0")/.." && pwd)
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); }
bad() { FAIL=$((FAIL+1)); echo "FAIL: mc-closed-probe-record: $1"; }
command -v jq >/dev/null || { echo "jq missing — skipping"; exit 0; }
command -v flock >/dev/null || { echo "FAIL: flock missing"; exit 1; }
unset GH_TOKEN GITHUB_TOKEN MC_CLOSED_PROBE_RECORD GH_PR_LIST_REST_PAGES

SLUG=example-org/demo-os
FX="$T/fx"
export HARNESS="$T/h"
mkdir -p "$T/h/logs" "$T/h/state" "$T/h/env" "$T/h/tmp" "$FX"
scratch_install_closure bin/lib/merge-conductor-lib.sh "$T/h" >/dev/null || { echo "closure install failed"; exit 1; }
# shellcheck source=/dev/null
. "$T/h/bin/lib/merge-conductor-lib.sh"; mc_init
declare -F closed_unmerged_rows >/dev/null || { echo "FAIL: closed_unmerged_rows did not load from bin/lib/mc/settle.sh"; exit 1; }
MC_CLOSED_WATCH_DIR="$MC_STATE_DIR/closed-watch"
LOG="$MC_LOG"

# Any GitHub read the stubs below do not plan is recorded.
gh_rest() { echo "$*" >> "$FX/unexpected"; GH_REST_STATUS=000; return 75; }
gh() { echo "gh $*" >> "$FX/unexpected"; return 75; }
curl() { echo "curl $*" >> "$FX/unexpected"; return 7; }

# mc_rest_pr_json <slug> <n>: the probe. FX/pr-<n> holds OPEN, CLOSED or MERGED.
mc_rest_pr_json() {
  echo "$2" >> "$FX/probes"
  local st; st=$(cat "$FX/pr-$2" 2>/dev/null) || { GH_REST_STATUS=000; return 75; }
  jq -nc --arg s "$st" --argjson n "$2" '{number: $n, STATE: $s, head: {ref: ("ticket/d-" + ($n|tostring))}, closed_at: "2026-12-01T10:00:00Z"}'
}
# pr_record_list <slug> <state> <out> ...: FX/rec-open.json is the trusted
# list (rc 0); FX/rec-miss holds the miss word (rc 1).
pr_record_list() {
  echo "$1 $2" >> "$FX/reclist"
  if [ -f "$FX/rec-miss" ]; then : > "$3"; cat "$FX/rec-miss"; return 1; fi
  cp "$FX/rec-open.json" "$3"
}
PRL_SAVE=$(declare -f pr_record_list)

probes() { if [ -f "$FX/probes" ]; then tr '\n' ' ' < "$FX/probes"; fi; }
reclists() { if [ -f "$FX/reclist" ]; then grep -c . "$FX/reclist"; else echo 0; fi; }
memo() { cut -f1,2 "$(closed_watch_dir "$SLUG")/$1" 2>/dev/null | tr '\t' ' '; }
seed_row() { printf '%s#%s\tWAIT_CI\t0\tabc\t-\t-\twait\thttps://github.com/%s/pull/%s\n' "$SLUG" "$1" "$SLUG" "$1" >> "$MC_ROWS"; }
rec_open() { jq -nc '[$ARGS.positional[] | {number: (. | tonumber), state: "open"}]' --args "$@" > "$FX/rec-open.json"; }
reset() {
  : > "$LOG"; : > "$MC_ROWS"
  rm -f "$FX/probes" "$FX/reclist" "$FX/rec-miss" "$FX"/pr-* "$FX/rec-open.json"
  scratch_rm "$MC_CLOSED_WATCH_DIR" 2>/dev/null
  unset MC_CLOSED_PROBE_RECORD
  eval "$PRL_SAVE"
}
four() { local n; for n in 101 102 103 104; do seed_row "$n"; echo OPEN > "$FX/pr-$n"; done; echo CLOSED > "$FX/pr-104"; }
lastline() { grep 'CLOSED-PROBE' "$LOG" | tail -1; }

# ============================================================================
# R1 the trusted record open list holds 3 of 4 candidates
# ============================================================================
reset; four; rec_open 101 102 103 200
OUT=$(closed_unmerged_rows demo "$SLUG" "")
[ "$(probes)" = "104 " ] && ok || bad "R1: only the candidate the record list does not hold is probed (probes: $(probes))"
[ "$(cut -f1 <<<"$OUT")" = 104 ] && ok || bad "R1: #104 is printed as closed unmerged (got '$OUT')"
[ "$(memo 104)" != "" ] && [ "$(memo 104 | cut -d' ' -f1)" = closed ] && ok || bad "R1: #104 is memo'd closed (memo: $(memo 104))"
[ -z "$(memo 101)" ] && ok || bad "R1: a skipped candidate's memo is not written (memo 101: $(memo 101))"
lastline | grep -q 'candidates=4 probed=1 closed=1 deferred=0 budget=3 record_open=3' && ok \
  || bad "R1: the ledger line counts the record skips (got: $(lastline))"
[ "$(reclists)" = 1 ] && ok || bad "R1: one pr_record_list call a pass (got $(reclists))"
grep -qx "$SLUG open" "$FX/reclist" 2>/dev/null && ok || bad "R1: the call asks the open list of the slug ($(cat "$FX/reclist" 2>/dev/null))"

# ============================================================================
# R2 the record list misses: the probe of today
# ============================================================================
reset; four; echo stale > "$FX/rec-miss"
closed_unmerged_rows demo "$SLUG" "" >/dev/null
[ "$(probes)" = "104 103 102 " ] && ok || bad "R2: a record miss probes as before, newest first, budget 3 (probes: $(probes))"
lastline | grep -q 'candidates=4 probed=3 closed=1 deferred=1 budget=3 record_open=0' && ok \
  || bad "R2: the ledger line (got: $(lastline))"

# ============================================================================
# R3 the knob at 0
# ============================================================================
reset; four; rec_open 101 102 103
MC_CLOSED_PROBE_RECORD=0 closed_unmerged_rows demo "$SLUG" "" >/dev/null
[ "$(probes)" = "104 103 102 " ] && ok || bad "R3: MC_CLOSED_PROBE_RECORD=0 probes as before (probes: $(probes))"
[ "$(reclists)" = 0 ] && ok || bad "R3: MC_CLOSED_PROBE_RECORD=0 makes no record call (got $(reclists))"

# ============================================================================
# R4 no lib: the probe of today
# ============================================================================
reset; four; rec_open 101 102 103
unset -f pr_record_list
closed_unmerged_rows demo "$SLUG" "" >/dev/null
[ "$(probes)" = "104 103 102 " ] && ok || bad "R4: no pr_record_list probes as before (probes: $(probes))"
eval "$PRL_SAVE"

# ============================================================================
# R5 no candidate
# ============================================================================
reset; seed_row 300; echo OPEN > "$FX/pr-300"; rec_open 300
closed_unmerged_rows demo "$SLUG" "300" >/dev/null
[ "$(reclists)" = 0 ] && ok || bad "R5: no candidate, no record call (got $(reclists))"
[ -z "$(lastline)" ] && ok || bad "R5: no candidate logs no CLOSED-PROBE line ($(lastline))"

# ============================================================================
# R6 the record holds every candidate
# ============================================================================
reset; four; rec_open 101 102 103 104
closed_unmerged_rows demo "$SLUG" "" >/dev/null
[ -z "$(probes)" ] && ok || bad "R6: every candidate open in the record: 0 probes (probes: $(probes))"
lastline | grep -q 'candidates=4 probed=0 closed=0 deferred=0 budget=3 record_open=4' && ok \
  || bad "R6: the ledger line (got: $(lastline))"

# ============================================================================
# R7 the knob row
# ============================================================================
K="$DIR/catalog/lanes.d/merge-conductor.knobs.d/MC_CLOSED_PROBE_RECORD.json"
if jq -e '.env == "MC_CLOSED_PROBE_RECORD" and .default == 1 and .min == 0 and .max == 1 and .read_in == "bin/lib/mc/settle.sh"' "$K" >/dev/null 2>&1; then ok
else bad "R7: knob row $K: env MC_CLOSED_PROBE_RECORD, default 1, 0..1, read in bin/lib/mc/settle.sh"; fi
grep -q 'MC_CLOSED_PROBE_RECORD' "$DIR/bin/lib/mc/settle.sh" && ok || bad "R7: bin/lib/mc/settle.sh reads MC_CLOSED_PROBE_RECORD"

[ ! -e "$FX/unexpected" ] && ok || bad "V1: a network call the stubs did not plan: $(cat "$FX/unexpected")"

echo "mc-closed-probe-record: $PASS passed, $FAIL failed"
[ "$FAIL" = 0 ]
