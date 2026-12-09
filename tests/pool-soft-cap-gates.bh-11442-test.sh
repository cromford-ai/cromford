#!/bin/bash
# tests/pool-soft-cap-gates.bh-11442-test.sh — BH-11442: the pool soft cap
# (BH-9065) sent tickets round and round. This suite pins the machine side:
#
#   A1-A5  the cap is off once the last gate (the selection gate block of
#          bin/lib/rb/pr.sh) is green: the pre-open PR-body fix CC() past the
#          cap is bought, not CAPPED (the BH-11255 shape). A red gate exits 6
#          before the switch; an empty switch is no switch.
#   B1-B9  deterministic gate time (the pre-push gate run and the selection
#          gate run, timed by ps_gate_run into $BUILD/cap-gate-seconds.tsv) is
#          off the cap clock; knob POOL_CAP_EXCLUDE_GATES=0 puts it back.
#          B8 and B9 drive the real sg_block and the real _ppg_run.
#   P1-P7  a cap re-offer keeps the capped round's published plan when main
#          only moved in planned files (PREPLAN_HIT cap re-offer), so the split
#          execute resumes at the next session of the SAME plan hash. A normal
#          re-offer, an unpublished plan, a base sha it cannot judge, knob 0
#          and a moved thread still discard.
#   R1-R3  a CAPPED row is not a build round for round-escalate.
#   K1     the three knobs are in the fly-pool registry.
# Blocks are extracted verbatim from their files by their markers. No vendor is
# called: agent-call.sh, preplan_put and alert lines are stubs in scratch dirs.
# Run from anywhere: bash tests/pool-soft-cap-gates.bh-11442-test.sh   (exit 0 = pass)
set -uo pipefail
. "$(dirname "$0")/lib/scratch.sh" || exit 1
DIR=$(cd "$(dirname "$0")/.." && pwd)
PASS=0; FAIL=0
ok(){ PASS=$((PASS+1)); }
bad(){ FAIL=$((FAIL+1)); echo "FAIL: $1"; }
command -v jq >/dev/null || { echo "jq missing — skipping"; exit 0; }
command -v git >/dev/null || { echo "git missing — skipping"; exit 0; }
PSL="$DIR/bin/lib/pool-stage.sh"
gitc() { git -c user.email=t@t -c user.name=t "$@"; }

# ══ A: the cap is off after a green last gate ═══════════════════════════════
CCFN=$(sed -n '/^CC() {/,/^}/p' "$DIR/bin/lib/rb/plan.sh")
[ -n "$CCFN" ] && ok || bad "A0: CC() not found in bin/lib/rb/plan.sh"
awk '/^# >>> selection gate \(BH-8062\)$/{f=1} f{print} /^# <<< selection gate$/{exit}' "$DIR/bin/lib/rb/pr.sh" > "$T/sg-block.sh"
grep -q 'sg_block' "$T/sg-block.sh" && ok || bad "A0: the selection gate block was not extracted from bin/lib/rb/pr.sh"
# Two scratch harness roots: one whose selection-gate lib answers $SG_RC, one with no lib.
for h in sg nolib; do mkdir -p "$T/h-$h/bin/lib"
  printf '#!/bin/bash\necho "$1 $4" >> "%s/agent-calls"\nexit 0\n' "$T" > "$T/h-$h/bin/agent-call.sh"; chmod +x "$T/h-$h/bin/agent-call.sh"
done
printf 'sg_block() { SG_MARKER=""; return "${SG_RC:-0}"; }\n' > "$T/h-sg/bin/lib/selection-gate.sh"
# gate_case <name> <harness: sg|nolib> [VAR=val ...] -> runs the gate block, then
# the pre-open body fix CC; prints rc|RESULT|agent calls. The build dir is $T/a-<name>.
gate_case() {
  local n="$1" h="$2" b="$T/a-$1"; shift 2
  mkdir -p "$b"; : > "$T/agent-calls"; : > "$b/pipeline.log"
  ( HARNESS="$T/h-$h"; BUILD="$b"; WT=""; BRANCH=""; BASE=main; PROJECT=project-5; KEY=BH-7; FIX_MODEL=m
    export POOL_SOFT_CAP_S=7200 PS_UPTIME_S=7300 PS_MAIN_PID="$BASHPID"
    [ "$#" -gt 0 ] && export "$@"
    CG_ORIENT=""; VMAP_ORIENT=""; PREPR_SECTION=""
    STAMP() { echo now; }; RESULT() { echo "$*" > "$BUILD/RESULT"; }; BB() { :; }
    . "$PSL"; eval "$CCFN"
    . "$T/sg-block.sh"
    CC fix m 900 "$BUILD/pr-body-fix-run.txt" "write the missing sections" )
  echo "$?|$(cat "$b/RESULT" 2>/dev/null)|$(paste -sd, "$T/agent-calls")"
}
r=$(gate_case a1 sg)
[ "$r" = "0||fix 900" ] && ok \
  || bad "A1: a green selection gate at 7300 s of a 7200 s cap: the body fix CC must run, not CAP: '$r'"
grep -q 'SOFT CAP off: the last gate is green' "$T/a-a1/pipeline.log" && ok \
  || bad "A1b: pipeline.log names the cap switched off: $(cat "$T/a-a1/pipeline.log")"
r=$(gate_case a2 nolib)
[ "$r" = "0||fix 900" ] && ok || bad "A2: the lib-missing arm also ends the gates: '$r'"
# A3: an open PR (BH-9065 G6) is still off, with no gate block at all.
r=$( b="$T/a-a3"; mkdir -p "$b"; : > "$T/agent-calls"
  ( HARNESS="$T/h-nolib"; BUILD="$b"; WT=""; BASE=main; PROJECT=project-5; KEY=BH-7; RB_PR_OPEN=1
    export POOL_SOFT_CAP_S=7200 PS_UPTIME_S=7300 PS_MAIN_PID="$BASHPID"
    CG_ORIENT=""; VMAP_ORIENT=""; STAMP() { echo now; }; RESULT() { echo "$*" > "$BUILD/RESULT"; }; BB() { :; }
    . "$PSL"; eval "$CCFN"; CC fix m 900 "$b/out.txt" p ); echo "$?|$(cat "$b/RESULT" 2>/dev/null)" )
[ "$r" = "0|" ] && ok || bad "A3: RB_PR_OPEN still turns the cap off: '$r'"
r=$(gate_case a4 sg SG_RC=6)
[ "${r%%|*}" = 6 ] && ok || bad "A4: a red selection gate exits 6 before the switch: '$r'"
grep -q 'SOFT CAP off' "$T/a-a4/pipeline.log" && bad "A4b: a red gate must not switch the cap off" || ok
[ ! -s "$T/agent-calls" ] && ok || bad "A4c: a red gate buys no body fix: $(cat "$T/agent-calls")"
cd_() { env -i PATH="$PATH" "$@" bash -c '. "$1"; ps_cap_due && echo due || echo no' _ "$PSL"; }
[ "$(cd_ POOL_SOFT_CAP_S=7200 PS_UPTIME_S=7300 RB_CAP_GATES_GREEN=)" = due ] && ok \
  || bad "A5: an empty RB_CAP_GATES_GREEN is no switch: the cap is still due"
[ "$(cd_ POOL_SOFT_CAP_S=7200 PS_UPTIME_S=7300 RB_CAP_GATES_GREEN=1)" = no ] && ok \
  || bad "A5b: RB_CAP_GATES_GREEN=1 turns ps_cap_due off"
cl() { env -i PATH="$PATH" "$@" bash -c '. "$1"; ps_cap_clamp 3600' _ "$PSL"; }
[ "$(cl POOL_SOFT_CAP_S=7200 PS_UPTIME_S=6000 RB_CAP_GATES_GREEN=1)" = 3600 ] && ok \
  || bad "A5c: RB_CAP_GATES_GREEN=1 turns ps_cap_clamp off: '$(cl POOL_SOFT_CAP_S=7200 PS_UPTIME_S=6000 RB_CAP_GATES_GREEN=1)'"

# ══ B: gate seconds are off the cap clock ═══════════════════════════════════
# bd <name> <tsv text> -> a build dir holding that cap-gate-seconds.tsv
bd() { local b="$T/b-$1"; mkdir -p "$b"; printf '%b' "$2" > "$b/cap-gate-seconds.tsv"; printf '%s' "$b"; }
B1=$(bd b1 ''); B2=$(bd b2 'prepush\t1800\nselection\t1800\n'); B5=$(bd b5 'selection\tabc\nprepush\t3600\n'); B5B=$(bd b5b 'selection\tabc\n')
[ "$(cd_ POOL_SOFT_CAP_S=7200 PS_UPTIME_S=7300 BUILD="$B1")" = due ] && ok || bad "B1: 7300 s up, 0 gate s: due"
[ "$(cd_ POOL_SOFT_CAP_S=7200 PS_UPTIME_S=7300 BUILD="$B2")" = no ] && ok || bad "B2: 7300 s up, 3600 gate s: not due"
[ "$(cd_ POOL_SOFT_CAP_S=7200 PS_UPTIME_S=10800 BUILD="$B2")" = due ] && ok || bad "B3: 10800 s up, 3600 gate s (7200 = cap): due"
[ "$(cd_ POOL_SOFT_CAP_S=7200 PS_UPTIME_S=10799 BUILD="$B2")" = no ] && ok || bad "B3b: 10799 s up, 3600 gate s: not due"
[ "$(cd_ POOL_SOFT_CAP_S=7200 PS_UPTIME_S=7300 BUILD="$B2" POOL_CAP_EXCLUDE_GATES=0)" = due ] && ok \
  || bad "B4: knob POOL_CAP_EXCLUDE_GATES=0 counts gate time again: due"
[ "$(cd_ POOL_SOFT_CAP_S=7200 PS_UPTIME_S=7300 BUILD="$B5")" = no ] && [ "$(cd_ POOL_SOFT_CAP_S=7200 PS_UPTIME_S=7300 BUILD="$B5B")" = due ] && ok \
  || bad "B5: a malformed tsv line is ignored, the good line still counts"
r=$(cl POOL_SOFT_CAP_S=7200 PS_UPTIME_S=6000 BUILD="$(bd b6 'selection\t1800\n')")
# TEST-CHANGE (BH-11583): the premise "the clamp cuts a session to the time left
# on the cap clock" changes to "no session is cut"; the gate seconds are still
# off the clock that ps_cap_due reads (B1 to B5).
[ "$r" = 3600 ] && ok || bad "B6: clamp 6000 up, 1800 gate, cap 7200, timeout 3600 -> 3600, no cut (BH-11583): '$r'"
# B7: ps_gate_run keeps the command's rc and records its seconds (PS_NOW steps).
b="$T/b-b7"; mkdir -p "$b"
r=$( BUILD="$b"; PS_NOW=1000; . "$PSL"
  slow() { PS_NOW=$((PS_NOW + 1800)); return 1; }
  ps_gate_run selection slow; echo "rc=$? sum=$(ps_gate_s)" )
[ "$r" = "rc=1 sum=1800" ] && [ "$(cat "$b/cap-gate-seconds.tsv")" = "$(printf 'selection\t1800')" ] && ok \
  || bad "B7: ps_gate_run keeps rc 1 and writes 'selection<TAB>1800': '$r' / $(cat "$b/cap-gate-seconds.tsv" 2>/dev/null)"
# B2b: the brief names the gate seconds, and the RESULT keeps the real uptime.
b="$T/b-b2b"; mkdir -p "$b"; printf 'prepush\t1800\nselection\t1800\n' > "$b/cap-gate-seconds.tsv"; : > "$b/pipeline.log"
( HARNESS="$T/h-nolib"; BUILD="$b"; WT=""; BRANCH=""; BASE=main; PROJECT=project-5; KEY=BH-7
  export POOL_SOFT_CAP_S=7200 PS_UPTIME_S=10900 PS_MAIN_PID="$BASHPID"
  STAMP() { echo now; }; RESULT() { echo "$*" > "$BUILD/RESULT"; }
  . "$PSL"; ps_cap_due && ps_cap_fire execute ) >/dev/null 2>&1
[ "$(cat "$b/RESULT" 2>/dev/null)" = "CAPPED stage=execute after=10900s" ] && grep -qx -- '- gate seconds off the cap clock: 3600' "$b/brief.md" 2>/dev/null && ok \
  || bad "B2b: RESULT keeps after=<uptime> and brief.md has the gate seconds 3600: '$(cat "$b/RESULT" 2>/dev/null)' / $(cat "$b/brief.md" 2>/dev/null)"
# B8: the real sg_block times its gate run (a stub bin/selection-gate.sh in the tree).
R8="$T/b8-tree"; mkdir -p "$R8/bin"; b="$T/b-b8"; mkdir -p "$b"
cat > "$R8/bin/selection-gate.sh" <<'EOF'
#!/bin/bash
while [ $# -gt 0 ]; do case "$1" in --out) o=$2; shift ;; esac; shift; done
mkdir -p "$o"; printf 'rc: 0\nsuites: 1\nred: -\n' > "$o/gate.txt"; exit 0
EOF
chmod +x "$R8/bin/selection-gate.sh"
r=$( cd "$R8" && BUILD="$b"; BASE=main; PROJECT=project-5; KEY=BH-7; HARNESS="$T/h-nolib"
  STAMP() { echo now; }; RESULT() { echo "$*" > "$BUILD/RESULT"; }
  . "$PSL"; . "$DIR/bin/lib/selection-gate.sh"; sg_block; echo "rc=$?" )
[ "$r" = "rc=0" ] && grep -qE '^selection	[0-9]+$' "$b/cap-gate-seconds.tsv" 2>/dev/null && ok \
  || bad "B8: the real sg_block records a 'selection' gate line: '$r' / $(cat "$b/cap-gate-seconds.tsv" 2>/dev/null)"
# B9: the real _ppg_run of bin/lib/rb/pr.sh times the pre-push gate.
PPG=$(sed -n '/^  _ppg_run() {/,/^  }/p' "$DIR/bin/lib/rb/pr.sh")
R9="$T/b9-tree"; mkdir -p "$R9/bin"; b="$T/b-b9"; mkdir -p "$b"
printf '#!/bin/bash\necho gate ran\nexit 0\n' > "$R9/bin/prepush-gate.sh"; chmod +x "$R9/bin/prepush-gate.sh"
r=$( cd "$R9" && BUILD="$b"; BASE=main; _PPG="$b/prepush-gate"; . "$PSL"; eval "$PPG"; _ppg_run; echo "rc=$?" )
[ -n "$PPG" ] && [ "$r" = "rc=0" ] && grep -q 'gate ran' "$b/prepush-gate.txt" 2>/dev/null && grep -qE '^prepush	[0-9]+$' "$b/cap-gate-seconds.tsv" 2>/dev/null && ok \
  || bad "B9: the real _ppg_run records a 'prepush' gate line: '$r' / $(cat "$b/cap-gate-seconds.tsv" 2>/dev/null)"

# ══ P: a cap re-offer keeps the capped round's plan ═════════════════════════
mkdir -p "$T/ph/bin/lib" "$T/ph/plans" "$T/ph/flags"
scratch_install_closure bin/lib/preplan-lib.sh "$T/ph" >/dev/null || { echo "closure install of bin/lib/preplan-lib.sh failed"; exit 1; }
awk '/^# >>> preplan adopt$/{f=1} f{print} /^# <<< preplan adopt$/{exit}' "$DIR/bin/lib/rb/plan.sh" > "$T/adopt.sh"
grep -q 'preplan_check' "$T/adopt.sh" && ok || bad "P0: the preplan adopt block was not extracted from bin/lib/rb/plan.sh"
R="$T/prepo"; mkdir -p "$R/src"
git -C "$R" init -q -b main; echo a > "$R/src/a.sh"; echo b > "$R/src/b.sh"
git -C "$R" add -A; gitc -C "$R" commit -qm one; PBASE=$(git -C "$R" rev-parse main)
echo a2 > "$R/src/a.sh"; gitc -C "$R" commit -qam "main moves in a planned file"
# The capped round's plan: 8 tasks, so a split of 8 sessions.
PLAN="$T/capped-plan.md"
{ echo '# AB-1 plan'; echo; echo '## Tasks'; echo
  for i in 1 2 3 4 5 6 7 8; do echo "### T$i — part $i"; echo "- edit src/a.sh"; echo "VALIDATE: bash tests/t$i.sh"; echo; done
} > "$PLAN"
FP='2026-12-05T10:00:00Z|2026-12-05T10:00:00Z||3'
mkpre() { # the published pre-plan, as ps_plan_publish leaves it on the hub plans/ path
  local d="$T/ph/plans/proj-AB-1"; scratch_rm "$d"; mkdir -p "$d"
  cp "$PLAN" "$d/plan.md"; printf '%s\n' "$PBASE" > "$d/base-sha"; printf 'src/a.sh\n' > "$d/planned-files.txt"
  printf 'AB-1\n' > "$d/key"; printf '%s\n' "$FP" > "$d/ticket-fp"
  [ "${1:-}" = nosha ] && printf 'deadbeefdeadbeef\n' > "$d/base-sha"; return 0
}
mkbrief() { # mkbrief <file> <stage> <published yes|no> — the brief ps_cap_fire writes
  { echo "# Soft-cap brief — AB-1"; echo; echo "- capped at stage: $2, after 7300s (cap 7200s)"
    echo "- branch: ticket/ab-1 at abc (3 wip checkpoint commit(s), pushed)"
    echo "- plan published for the next machine: $3"; echo "- build dir on this machine: x"; } > "$1"
}
PN=0
adopt() { # adopt <brief file or ''> <fp-before> [VAR=val ...] -> $BLD
  PN=$((PN+1)); BLD="$T/pb-$PN"; mkdir -p "$BLD"
  ( HARNESS="$T/ph"; PROJECT=proj; KEY=AB-1; BUILD="$BLD"; WT="$R"; BASE=main
    RB_CAP_BRIEF_FILE="$1"; FP_BEFORE="$2"; shift 2
    export PREPLAN_RELAY_DIR="$T/relay-none"
    [ $# -gt 0 ] && export "$@"
    STAMP() { printf 'now'; }; BB() { :; }
    . "$PSL"; . "$T/adopt.sh" ) >/dev/null 2>&1
}
outc() { cat "$BLD/preplan-outcome" 2>/dev/null; }
mkpre; mkbrief "$T/brief-exec.md" execute yes; adopt "$T/brief-exec.md" "$FP"
case "$(outc)" in "HIT cap re-offer: the capped round's plan is kept (main moved in planned files"*) ok ;;
  *) bad "P1: an execute cap re-offer whose planned file moved on main keeps the plan: '$(outc)'" ;; esac
cmp -s "$PLAN" "$BLD/plan.md" && ok || bad "P1b: plan.md is byte-equal to the published plan"
grep -q 'PREPLAN_HIT.*cap re-offer' "$BLD/pipeline.log" 2>/dev/null && ! grep -q 'PREPLAN_STALE' "$BLD/pipeline.log" && ok \
  || bad "P1c: one PREPLAN_HIT cap re-offer line, no PREPLAN_STALE: $(cat "$BLD/pipeline.log" 2>/dev/null)"
# P1d: the same plan hash, and the resume point after 6 done sessions of 8 is 6 (next: 7).
P1B="$BLD"
h=$( . "$DIR/bin/lib/execute-steps.sh"
  es_steps "$PLAN" > "$T/steps-capped.tsv"; es_steps "$P1B/plan.md" > "$T/steps-adopted.tsv"
  a=$(es_plan_hash "$T/steps-capped.tsv" 8); b=$(es_plan_hash "$T/steps-adopted.tsv" 8)
  [ -n "$a" ] && [ "$a" = "$b" ] && printf '%s' "$a" )
[[ "$h" =~ ^[0-9a-f]{8}$ ]] && [ "$(grep -c . "$T/steps-adopted.tsv")" = 8 ] && ok \
  || bad "P1d: the adopted plan has the capped round's plan hash over 8 steps: '$h'"
RW="$T/resume-wt"; git init -q -b main "$RW"; gitc -C "$RW" commit -q --allow-empty -m base; git -C "$RW" checkout -q -b ticket/ab-1
rp=$( cd "$RW" && . "$DIR/bin/lib/execute-steps.sh"
  gi_git() { git -c user.name=t -c user.email=t@t "$@"; }
  for s in 1 2 3 4 5 6; do echo "s$s" > "f$s.txt"; KEY=AB-1 BASE=main es_commit_step "$s" 8 "T$s. part $s" 0 "$h" >/dev/null; done
  KEY=AB-1 BASE=main es_resume_point "$h" 8 )
[ "$rp" = 6 ] && ok || bad "P1e: es_resume_point on the resumed branch is 6 of 8 (next session 7): '$rp'"
mkpre; mkbrief "$T/brief-fix.md" fix yes; adopt "$T/brief-fix.md" "$FP"
case "$(outc)" in "HIT cap re-offer"*) ok ;; *) bad "P2: a fix-stage cap keeps the plan: '$(outc)'" ;; esac
mkpre; adopt "" "$FP"
case "$(outc)" in STALE*"main moved in planned files"*) ok ;; *) bad "P3: a normal re-offer (no brief) with a moved file is STALE as today: '$(outc)'" ;; esac
grep -q 'cap re-offer' "$BLD/pipeline.log" && bad "P3b: no cap re-offer line on a normal re-offer" || ok
[ ! -e "$BLD/plan.md" ] && ok || bad "P3c: a STALE pre-plan is not adopted"
mkpre; mkbrief "$T/brief-nopub.md" execute no; adopt "$T/brief-nopub.md" "$FP"
case "$(outc)" in STALE*) ok ;; *) bad "P4: a brief whose plan was not published discards: '$(outc)'" ;; esac
mkpre nosha; adopt "$T/brief-exec.md" "$FP"
case "$(outc)" in STALE*unreachable*) ok ;; *) bad "P5: a base sha it cannot judge (rc 2) is never kept: '$(outc)'" ;; esac
mkpre; adopt "$T/brief-exec.md" "$FP" POOL_CAP_KEEP_PLAN=0
case "$(outc)" in STALE*"main moved"*) ok ;; *) bad "P6: knob POOL_CAP_KEEP_PLAN=0 discards as today: '$(outc)'" ;; esac
mkpre; adopt "$T/brief-exec.md" '2026-12-05T11:00:00Z|2026-12-05T11:00:00Z||4'
case "$(outc)" in STALE*thread*) ok ;; *) bad "P7: a moved thread still discards the capped plan: '$(outc)'" ;; esac
mkbrief "$T/brief-plan.md" plan yes
r=$( . "$PSL"; ps_cap_keep_plan "$T/brief-plan.md" && echo keep || echo drop )
[ "$r" = drop ] && ok || bad "P8: a plan-stage cap never keeps (its plan is not done): '$r'"
r=$( . "$PSL"; ps_cap_keep_plan "$T/none.md" && echo keep || echo drop )
[ "$r" = drop ] && ok || bad "P8b: a missing brief file never keeps: '$r'"

# ══ R: a CAPPED row is not a round ══════════════════════════════════════════
r=$( . "$DIR/bin/lib/round-escalate.sh" 2>/dev/null
  for l in 'CAPPED stage=fix after=7356s' 'CAPPED stage=plan after=10s' 'CAPPED'; do _re_is_park "$l" && printf 'p' || printf 'r'; done
  printf ' '
  for l in 'CAPPEDX' 'CAPPED_X y' 'GATE_RED 1 red: tests/x.sh'; do _re_is_park "$l" && printf 'p' || printf 'r'; done )
[ "$r" = "ppp rrr" ] && ok || bad "R1: CAPPED rows are parks, near misses are rounds: '$r' (want 'ppp rrr')"
rows=""; for i in 1 2 3 4 5 6 7 8 9; do rows="$rows{\"id\":\"j$i\",\"ticket_id\":\"BH-90601\",\"kind\":\"build\",\"status\":\"done\",\"meta\":\"CAPPED stage=execute after=730${i}s\"},"; done
printf '{"jobs":[%s{"id":"j10","ticket_id":"BH-90601","kind":"build","status":"done","meta":"GATE_RED 1 red: tests/x.sh"}]}\n' "$rows" > "$T/jobs-r2.json"
r=$( . "$DIR/bin/lib/round-escalate.sh" 2>/dev/null; _re_job_builds BH-90601 < "$T/jobs-r2.json" | grep -c . )
[ "$r" = 1 ] && ok || bad "R2: 9 CAPPED rows + 1 GATE_RED row is 1 round: '$r'"
printf '{"jobs":[{"id":"j1","ticket_id":"BH-90602","kind":"build","status":"done","meta":{"result":"CAPPED stage=execute after=7300s"}}]}\n' > "$T/jobs-r3.json"
r=$( . "$DIR/bin/lib/round-escalate.sh" 2>/dev/null; _re_job_builds BH-90602 < "$T/jobs-r3.json" | grep -c . )
[ "$r" = 0 ] && ok || bad "R3: object meta with a CAPPED result is 0 rounds: '$r'"

# ══ K1: the knobs ═══════════════════════════════════════════════════════════
mkdir -p "$T/reg/catalog"; cp -r "$DIR/catalog/lanes.d" "$T/reg/catalog/"
bash "$DIR/bin/lanes-build.sh" --root "$T/reg" --write >/dev/null 2>&1 || bad "K0: lanes-build.sh --write failed on a scratch copy"
kf() { jq -r --arg e "$1" --arg f "$2" '.lanes[]? | select(.id=="fly-pool") | .knobs[]? | select(.env==$e) | .[$f] | tostring' "$T/reg/catalog/lanes.json" 2>/dev/null; }
[ "$(kf POOL_CAP_EXCLUDE_GATES type)/$(kf POOL_CAP_EXCLUDE_GATES default)/$(kf POOL_CAP_EXCLUDE_GATES min)/$(kf POOL_CAP_EXCLUDE_GATES max)" = int/1/0/1 ] && ok \
  || bad "K1: POOL_CAP_EXCLUDE_GATES int 1, 0..1"
[ "$(kf POOL_CAP_KEEP_PLAN type)/$(kf POOL_CAP_KEEP_PLAN default)/$(kf POOL_CAP_KEEP_PLAN min)/$(kf POOL_CAP_KEEP_PLAN max)" = int/1/0/1 ] && ok \
  || bad "K1: POOL_CAP_KEEP_PLAN int 1, 0..1"
[ "$(kf POOL_CAP_ALERT_ROUNDS type)/$(kf POOL_CAP_ALERT_ROUNDS default)/$(kf POOL_CAP_ALERT_ROUNDS min)" = int/4/0 ] && ok \
  || bad "K1: POOL_CAP_ALERT_ROUNDS int 4, min 0"

echo "pool-soft-cap-gates.bh-11442: $PASS passed, $FAIL failed"
[ "$FAIL" = 0 ]
