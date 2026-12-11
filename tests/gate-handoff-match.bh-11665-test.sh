#!/bin/bash
# tests/gate-handoff-match.bh-11665-test.sh — BH-11665 ask 3: a gate re-offer
# goes to the gate, and the hub's CAP FORWARD line says what the next machine
# does.
#
# Before: the hub said "no execute round offered", but the next machine ran a
# paid PLAN (ps_cap_keep_plan could not read the gate brief's
# `- stopped at stage: gate (` line) and a paid EXECUTE (pcf_handover_due
# refused the hand-over when the adopted head was on a newer base, so its tree
# was not the capped tree). Each EXECUTE made a new work id, so the gate-retry
# park never reached its count (TK-696: 4 gate rounds, no park).
#
#   G1  gate directive, other tree, the SAME work (base moved) -> skip, the BH-11665 line
#   G1b-G1e (doubt) other work, unknown work, no gate-retry line, a line for
#       another tree -> EXECUTE runs
#   G2  lenses=review,security, other tree -> skip; no lens is carried on that tree
#   G3  + replan-on-branch -> EXECUTE runs.  G4  no diff -> EXECUTE runs.
#   G5  execute directive (no lenses=) + other tree -> EXECUTE runs (BH-9778 H2)
#   G5b directive on line 2, G5c lenses=all -> EXECUTE runs
#   G6  the REAL ps_gate_handoff brief -> ps_cap_keep_plan rc 0; a plan-stage cap
#       brief -> rc 1; POOL_CAP_KEEP_PLAN=0 -> rc 1
#   G7  driven hub reap (bin/fly-pool.sh, fake fly) of CAPPED stage=gate -> the
#       CAP FORWARD line names the gate, not "no execute round offered"
# Run: HARNESS_TEST_SANDBOX=1 bash tests/gate-handoff-match.bh-11665-test.sh  (exit 0 = pass)
set -uo pipefail
. "$(dirname "$0")/lib/scratch.sh" || exit 1
DIR=$(cd "$(dirname "$0")/.." && pwd)
PASS=0; FAIL=0
ok(){ PASS=$((PASS+1)); }
bad(){ FAIL=$((FAIL+1)); echo "FAIL: $1"; }
command -v jq >/dev/null || { echo "jq missing — skipping"; exit 0; }
command -v git >/dev/null || { echo "git missing — skipping"; exit 0; }
export HOME="$T/home"; mkdir -p "$HOME"
export GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=/dev/null
PCF="$DIR/bin/lib/pool-cap-forward.sh"
T1=1111111111111111111111111111111111111111
W2=bbbbbbbbbbbbbbbb
has() { grep -qF -- "$2" "$1" 2>/dev/null; }
. "$(dirname "$0")/lib/rb-execute-fixture.bh-9778.sh" || exit 1

# ══ G1-G5: pcf_handover_due on the next machine ═════════════════════════════
rbx_repo "$T/g"; GW="$T/g/wt"; GB="$T/g/build"; mkdir -p "$GB"
printf 'work\n' > "$GW/feature.txt"; rbx_git -C "$GW" add -A && rbx_git -C "$GW" commit -qm 'wip: checkpoint gate'
W1=$( cd "$GW" && . "$PCF" && pcf_work_id main )
[[ "$W1" =~ ^[0-9a-f]{16}$ ]] && ok || bad "G0: the branch has a work id: '$W1'"
HT=$(git -C "$GW" rev-parse 'HEAD^{tree}')
[ "$HT" != "$T1" ] || bad "G0b: the fixture tree must differ from the directive tree"
# brief <file> <line1> [gate-retry work] [gate-retry tree]
brief() {
  { printf '%s\n# Gate-retry brief — BH-7\n\n- stopped at stage: gate (builder gate could not run 2 time(s) on h: exit could-not-run: DATABASE_URL (suite rc 1))\n- plan published for the next machine: yes\n' "$2"
    [ -n "${3:-}" ] && printf -- '- gate-retry: step=builder_gate cause=DATABASE_URL_(suite_rc_1) tree=%s work=%s files=0/unknown lenses=none\n' "${4:-$T1}" "$3"
  } > "$1"
}
hd() { ( cd "$GW" && BUILD="$GB" BASE=main PROJECT=project-5 KEY=BH-7 && . "$PCF" && pcf_handover_due "$1" ); }
: > "$GB/pipeline.log"
brief "$T/g1.md" "cap-forward: gate tree=$T1 lenses=none" "$W1"
hd "$T/g1.md"; RC=$?
[ "$RC" = 0 ] && has "$GB/pipeline.log" "EXECUTE skipped: gate re-offer (BH-11665)" && has "$GB/pipeline.log" "the adopted head tree ${HT:0:12} is not the capped tree ${T1:0:12}" && ok \
  || bad "G1: gate directive, other tree, the same work -> rc 0 and the BH-11665 line (rc=$RC log=$(cat "$GB/pipeline.log"))"
: > "$GB/pipeline.log"
brief "$T/g1b.md" "cap-forward: gate tree=$T1 lenses=none" "$W2"
hd "$T/g1b.md"; RC=$?
[ "$RC" = 1 ] && has "$GB/pipeline.log" "EXECUTE runs: gate hand-over refused" && ok || bad "G1b (doubt): other work than the capped round -> EXECUTE runs (rc=$RC log=$(cat "$GB/pipeline.log"))"
brief "$T/g1c.md" "cap-forward: gate tree=$T1 lenses=none" unknown
hd "$T/g1c.md"; RC=$?; [ "$RC" = 1 ] && ok || bad "G1c (doubt): work=unknown -> EXECUTE runs (rc=$RC)"
brief "$T/g1d.md" "cap-forward: gate tree=$T1 lenses=none"
hd "$T/g1d.md"; RC=$?; [ "$RC" = 1 ] && ok || bad "G1d (doubt): no gate-retry line -> EXECUTE runs (rc=$RC)"
brief "$T/g1e.md" "cap-forward: gate tree=$T1 lenses=none" "$W1" 2222222222222222222222222222222222222222
hd "$T/g1e.md"; RC=$?; [ "$RC" = 1 ] && ok || bad "G1e (doubt): a gate-retry line for another tree than the directive -> EXECUTE runs (rc=$RC)"
brief "$T/g2.md" "cap-forward: gate tree=$T1 lenses=review,security" "$W1"
hd "$T/g2.md"; RC=$?; [ "$RC" = 0 ] && ok || bad "G2: lenses=review,security, other tree, the same work -> rc 0 (rc=$RC)"
( cd "$GW" && BUILD="$GB" RB_CAP_BRIEF_FILE="$T/g2.md" && . "$PCF" && pcf_lens_carried review ); RC=$?
[ "$RC" = 1 ] && ok || bad "G2b: on another tree no lens is carried: the review lens runs (rc=$RC)"
: > "$GB/replan-on-branch"
hd "$T/g1.md"; RC=$?; [ "$RC" = 1 ] && ok || bad "G3: gate directive + replan-on-branch -> EXECUTE runs (rc=$RC)"
rm -f "$GB/replan-on-branch"
( cd "$GW" && git checkout -q main ); hd "$T/g1.md"; RC=$?; ( cd "$GW" && git checkout -q ticket/bh-7 )
[ "$RC" = 1 ] && ok || bad "G4: gate directive + no diff against the base -> EXECUTE runs (rc=$RC)"
brief "$T/g5.md" "cap-forward: gate tree=$T1" "$W1"
hd "$T/g5.md"; RC=$?; [ "$RC" = 1 ] && ok || bad "G5: the execute directive (no lenses=) on another tree -> EXECUTE runs, BH-9778 H2 kept (rc=$RC)"
{ printf '# brief\n'; cat "$T/g1.md"; } > "$T/g5b.md"
hd "$T/g5b.md"; RC=$?; [ "$RC" = 1 ] && ok || bad "G5b (doubt): the directive on line 2 -> EXECUTE runs (rc=$RC)"
brief "$T/g5c.md" "cap-forward: gate tree=$T1 lenses=all" "$W1"
hd "$T/g5c.md"; RC=$?; [ "$RC" = 1 ] && ok || bad "G5c (doubt): a malformed lens list -> EXECUTE runs (rc=$RC)"
# The same tree keeps the BH-9778 skip.
brief "$T/g5d.md" "cap-forward: gate tree=$HT lenses=none" "$W1"
: > "$GB/pipeline.log"; hd "$T/g5d.md"; RC=$?
[ "$RC" = 0 ] && has "$GB/pipeline.log" "EXECUTE skipped: gate hand-over from a capped round (BH-9778)" && ok || bad "G5d: the same tree -> the BH-9778 skip (rc=$RC)"
# The production entry point: the real rb_execute makes 0 execute calls on G1.
rbx_run "$GW" "$T/g-rbx" "$T/g1.md"
[ ! -e "$T/g-rbx/cc-calls" ] && [ -e "$T/g-rbx/rbx-returned" ] && ok \
  || bad "G1f: the real rb_execute on a gate re-offer whose base moved makes 0 execute calls: calls=$(cat "$T/g-rbx/cc-calls" 2>/dev/null) $(cat "$T/g-rbx/pipeline.log")"
rbx_run "$GW" "$T/g-rbx2" "$T/g1b.md"
[ "$(cat "$T/g-rbx2/cc-calls" 2>/dev/null)" = execute ] && ok || bad "G1g (doubt): other work -> the real rb_execute makes 1 execute call: $(cat "$T/g-rbx2/cc-calls" 2>/dev/null)"

# ══ G6: the gate brief keeps the published plan ═════════════════════════════
HC="$T/hc"; mkdir -p "$HC/logs"
scratch_install_closure bin/lane-checkpoint.sh "$HC" >/dev/null || { echo "closure install of bin/lane-checkpoint.sh failed"; exit 1; }
scratch_install_closure bin/lib/pool-stage.sh "$HC" >/dev/null || { echo "closure install of bin/lib/pool-stage.sh failed"; exit 1; }
rbx_repo "$T/m"; M="$T/m"
printf 'w\n' > "$M/wt/feature.txt"; rbx_git -C "$M/wt" add -A && rbx_git -C "$M/wt" commit -qm 'BH-7 step 1/1' && git -C "$M/wt" push -q origin ticket/bh-7 2>/dev/null
mkdir -p "$M/build"; : > "$M/build/pipeline.log"; printf '# Plan\n' > "$M/build/plan.md"
( cd "$M/wt" || exit 2
  HARNESS="$HC"; BUILD="$M/build"; WT="$M/wt"; BRANCH=ticket/bh-7; BASE=main; PROJECT=project-5; KEY=BH-7; BUILDER_EXEC=1
  export POOL_SOFT_CAP_S=7200 PS_UPTIME_S=5400 LANE_GATE_DISABLE=1 GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@t GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@t
  STAMP() { echo now; }; RESULT() { echo "$*" > "$BUILD/RESULT"; }
  preplan_record() { return 0; }; preplan_put() { return 0; }
  # shellcheck source=/dev/null
  . "$DIR/bin/lib/pool-stage.sh"
  ps_gate_handoff "builder gate" 2 "exit could-not-run: DATABASE_URL (suite rc 1)" "" )
has "$M/build/brief.md" "- stopped at stage: gate (" && has "$M/build/brief.md" "- plan published for the next machine: yes" && ok \
  || bad "G6a: the real ps_gate_handoff brief: $(cat "$M/build/brief.md" 2>/dev/null)"
kp() { ( HARNESS="$HC" PROJECT=project-5 LANE_GATE_DISABLE=1 && export POOL_CAP_KEEP_PLAN="${2:-1}" && . "$DIR/bin/lib/pool-stage.sh" && ps_cap_keep_plan "$1" ); }
{ printf 'cap-forward: gate tree=%s lenses=none\n' "$T1"; cat "$M/build/brief.md"; } > "$T/g6.md"
kp "$T/g6.md"; RC=$?; [ "$RC" = 0 ] && ok || bad "G6: the gate re-offer brief (directive + real brief) keeps the plan (rc=$RC)"
printf '# Soft-cap brief\n\n- capped at stage: plan, after 7300s (cap 7200s)\n- plan published for the next machine: yes\n' > "$T/g6b.md"
kp "$T/g6b.md"; RC=$?; [ "$RC" = 1 ] && ok || bad "G6b: a plan-stage cap brief does not keep the plan (rc=$RC)"
printf '# Soft-cap brief\n\n- capped at stage: execute, after 7300s (cap 7200s)\n- plan published for the next machine: yes\n' > "$T/g6c.md"
kp "$T/g6c.md"; RC=$?; [ "$RC" = 0 ] && ok || bad "G6c: an execute-stage cap brief still keeps the plan (rc=$RC)"
kp "$T/g6.md" 0; RC=$?; [ "$RC" = 1 ] && ok || bad "G6d: POOL_CAP_KEEP_PLAN=0 -> rc 1 (rc=$RC)"
printf -- '- stopped at stage: plan (x)\n- plan published for the next machine: yes\n' > "$T/g6e.md"
kp "$T/g6e.md"; RC=$?; [ "$RC" = 1 ] && ok || bad "G6e: a brief stopped at stage plan does not keep the plan (rc=$RC)"
grep -v 'plan published' "$T/g6.md" > "$T/g6f.md"
kp "$T/g6f.md"; RC=$?; [ "$RC" = 1 ] && ok || bad "G6f: a gate brief with no published plan does not keep it (rc=$RC)"

# ══ G7: the hub's CAP FORWARD line, driven reap ════════════════════════════
mkdir -p "$T/reg/catalog"; cp -r "$DIR/catalog/lanes.d" "$T/reg/catalog/"
bash "$DIR/bin/lanes-build.sh" --root "$T/reg" --write >/dev/null 2>&1 || bad "G7-0: lanes-build.sh --write failed on a scratch copy"
REG="$T/reg/catalog/lanes.json"
unset HARNESS P PDIR
. "$(dirname "$0")/lib/pool-stage-fixture.bh-9065.sh" || exit 1
. "$PCF"
MID=1234567890abcd
reset_case
machine "$MID" BH-2 compute "CAPPED stage=gate after=5400s" 4 1 2
{ printf '# Gate-retry brief — BH-2\n\n- stopped at stage: gate\n'
  pcf_sig_line gate 7200 "$T1" none
  pcf_gate_line "builder gate" "DATABASE_URL (suite rc 1)" "$T1" "$W1" 0 unknown none
} > "$T/brief/$MID"
run_pool POOL_SPAWN=0
[ "$(jq -r '.cap_brief' "$QD/BH-2.json" 2>/dev/null | head -1)" = "cap-forward: gate tree=$T1 lenses=none" ] && ok || bad "G7a: the gate try is re-offered with the gate directive: $(log)"
CFL=$(grep 'CAP FORWARD BH-2: no new work since the round before' "$H/logs/fly-pool.log")
[ -n "$CFL" ] && [[ "$CFL" == *"the next machine adopts the plan and goes to the gate"* ]] && ok \
  || bad "G7: the CAP FORWARD line says the next machine goes to the gate: '$CFL' / $(log)"
[[ "$CFL" != *"no execute round offered"* ]] && ok || bad "G7b: the old 'no execute round offered' text is gone: '$CFL'"

echo "gate-handoff-match.bh-11665: PASS=$PASS FAIL=$FAIL"
[ "$FAIL" = 0 ]
