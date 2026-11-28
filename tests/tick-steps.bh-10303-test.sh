#!/bin/bash
# tests/tick-steps.bh-10303-test.sh — BH-10303 point 1. Every triage tick that
# took the project lock writes ONE line to the project log:
#   <UTC> [<project>] TICK-STEPS <project> total=<s> <step>=<s> ... rest=<s>
# one field per step that ran, in the order it first ran, the fields summing to
# total. bin/lib/tick-steps.sh holds the clock; bin/run-triage.sh and its stage
# files under bin/lib/rt/ call tick_step at each boundary.
#
# U1-U4 drive the lib. R1-R4 and G1 run the REAL bin/run-triage.sh against a
# scratch $HARNESS, built the way tests/rt-split-layout-test.sh builds it (the
# driver and bin/lib/rt/*.sh with their roots repointed, stubs for the gate,
# the model call and the two in-app lanes). K1 reads the knob registry, G2 pins
# the guards this change must not touch. No network, no jobs worker.
#
# Run from anywhere: tests/tick-steps.bh-10303-test.sh  (exit 0 = all pass)
set -uo pipefail
. "$(dirname "$0")/lib/scratch.sh" || exit 1
DIR=$(cd "$(dirname "$0")/.." && pwd)
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); }
bad() { FAIL=$((FAIL+1)); echo "FAIL: $*"; }
LIB="$DIR/bin/lib/tick-steps.sh"

# fields <log> <project> -> the TICK-STEPS fields of the project's lines, one line per tick
steps_lines() { grep -F "] TICK-STEPS $2 total=" "$1" 2>/dev/null; }
names_of() { sed -E 's/.* TICK-STEPS [^ ]+ //' | tr ' ' '\n' | sed 's/=.*//' | tr '\n' ' ' | sed 's/ $//'; }
field() { sed -E 's/.* TICK-STEPS [^ ]+ //' | tr ' ' '\n' | awk -F= -v k="$1" '$1==k{print $2}'; }

# ══ U — the lib ══════════════════════════════════════════════════════════════
U="$T/u"; mkdir -p "$U"
# U1 no armed file: a no-op, rc 0, no output
OUT=$( . "$LIB" && TICK_STEPS_FILE="" && tick_step gate; echo "rc=$?" )
[ "$OUT" = "rc=0" ] && ok || bad "U1 tick_step with no armed file printed or failed: '$OUT'"

# U2 each mark appends one line; after exit the tmp file is gone and the log has one line
( export TMPDIR="$U"; PROJECT=u2; LOG="$U/u2.log"
  . "$LIB" || exit 9
  tick_steps_begin u2 "$EPOCHREALTIME"
  tick_step alpha; tick_step beta
  printf '%s\n' "$TICK_STEPS_FILE" > "$U/u2.path"
  wc -l < "$TICK_STEPS_FILE" | tr -d ' ' > "$U/u2.n"
  exit 3 ); RC=$?
[ "$RC" = 3 ] && ok || bad "U2 the EXIT trap changed the exit code: $RC, want 3"
[ "$(cat "$U/u2.n" 2>/dev/null)" = 4 ] && ok || bad "U2 start + setup + 2 marks should be 4 lines, got '$(cat "$U/u2.n" 2>/dev/null)'"
P2=$(cat "$U/u2.path" 2>/dev/null)
[ -n "$P2" ] && [ ! -e "$P2" ] && ok || bad "U2 the tmp file '$P2' is still there after exit"
[ "$(steps_lines "$U/u2.log" u2 | wc -l | tr -d ' ')" = 1 ] && ok || bad "U2 want exactly one TICK-STEPS line: $(cat "$U/u2.log" 2>/dev/null)"
[ "$(steps_lines "$U/u2.log" u2 | names_of)" = "total setup alpha beta rest" ] && ok \
  || bad "U2 fields: '$(steps_lines "$U/u2.log" u2 | names_of)'"
steps_lines "$U/u2.log" u2 | grep -qE '^[0-9]{4}-[0-9]{2}-[0-9]{2} [0-9:]{8}Z \[u2\] TICK-STEPS u2 total=[0-9]+\.[0-9]( [a-z_]+=[0-9]+\.[0-9])+$' && ok \
  || bad "U2 line shape: $(steps_lines "$U/u2.log" u2)"

# U3 a repeated name sums into one field at its first position (known deltas)
( PROJECT=u3; LOG="$U/u3.log"
  . "$LIB" || exit 9
  n=${EPOCHREALTIME//[!0-9]/}; t0=$((n - 10000000))
  TICK_STEPS_FILE="$U/u3.marks"
  printf 'start\t%s\na\t%s\nb\t%s\na\t%s\n' "$t0" $((t0 + 1000000)) $((t0 + 3000000)) $((t0 + 6000000)) > "$TICK_STEPS_FILE"
  tick_steps_end )
L3=$(steps_lines "$U/u3.log" u3)
[ "$(names_of <<<"$L3")" = "total a b rest" ] && ok || bad "U3 a repeated name did not fold into its first position: $L3"
[ "$(field a <<<"$L3")" = 4.0 ] && [ "$(field b <<<"$L3")" = 2.0 ] && ok || bad "U3 sums wrong (want a=4.0 b=2.0): $L3"
[ ! -e "$U/u3.marks" ] && ok || bad "U3 tick_steps_end left its file"

# U4 TICK_STEPS_ON=0: no line, no tmp file
( export TMPDIR="$U/u4"; mkdir -p "$TMPDIR"; PROJECT=u4; LOG="$U/u4.log"; TICK_STEPS_ON=0
  . "$LIB" || exit 9
  tick_steps_begin u4 "$EPOCHREALTIME"; tick_step alpha )
[ ! -s "$U/u4.log" ] && ok || bad "U4 TICK_STEPS_ON=0 still wrote: $(cat "$U/u4.log")"
[ -z "$(ls -A "$U/u4" 2>/dev/null)" ] && ok || bad "U4 TICK_STEPS_ON=0 still made a tmp file: $(ls -A "$U/u4")"

# ══ the scratch box ══════════════════════════════════════════════════════════
H="$T/h"
mkdir -p "$H/bin/lib/rt" "$H/logs" "$H/state" "$H/locks" "$H/env" "$H/flags" "$H/prompts" "$H/builds" "$H/fixture" "$T/calls" "$T/repos" "$T/tmp"
: > "$H/env/global.env"
cat > "$T/fleet.conf" <<'CONF'
tks-inapp  Fixture/tks-inapp  https://app.example.invalid  /api/board  1 box-fixture 192.0.2.10
tks-skip   Fixture/tks-skip   https://app.example.invalid  /api/board  1 box-fixture 192.0.2.10
tks-gh     Fixture/tks-gh     https://app.example.invalid  -           1 box-fixture 192.0.2.10
tks-route  Fixture/tks-route  https://app.example.invalid  /api/board  1 box-fixture 192.0.2.10
tks-lock   Fixture/tks-lock   https://app.example.invalid  /api/board  1 box-fixture 192.0.2.10
CONF
export FLEET_CONF="$T/fleet.conf"
for p in tks-inapp tks-skip tks-gh tks-route tks-lock; do echo "SOP for $p. Fetch the thread." > "$H/prompts/$p.md"; done
# the script under test and its stage files, roots repointed (tests/rt-split-layout-test.sh)
sed -e "s|/root/harness|$H|g" -e "s|/root/repos|$T/repos|g" "$DIR/bin/run-triage.sh" > "$H/bin/run-triage.sh"
chmod +x "$H/bin/run-triage.sh"
for s in "$DIR"/bin/lib/rt/*.sh; do
  sed -e "s|/root/harness|$H|g" -e "s|/root/repos|$T/repos|g" "$s" > "$H/bin/lib/rt/$(basename "$s")"
done
for s in bin/lib/tick-steps.sh bin/lib/triage-advance-skip.sh bin/lib/triage-shards-lib.sh; do
  scratch_install_closure "$s" "$H" >/dev/null || bad "scratch_install_closure $s did not install"
done
for s in fleet-conf.sh project-of.sh decision-log.sh queue-line-drop.sh; do ln -sf "$DIR/bin/$s" "$H/bin/$s"; done
printf '#!/bin/sh\necho box-fixture\n' > "$H/bin/box-name.sh"; chmod +x "$H/bin/box-name.sh"
cat > "$H/bin/triage-gate.sh" <<STUB
#!/bin/bash
P="\$1"; MODE="\${2:-}"
cp "$H/fixture/pending.json" "$H/state/\$P.gate.pending" 2>/dev/null
[ "\$MODE" = "--pending" ] && exit 0
cat "$H/fixture/gate-decision"
STUB
cat > "$H/bin/gate-diff.sh" <<STUB
#!/bin/bash
[ -s "$H/fixture/diff" ] || exit 2
cat "$H/fixture/diff"
STUB
for s in unblocked-children beat triage-shard overlap-guard; do printf '#!/bin/sh\nexit 0\n' > "$H/bin/$s.sh"; done
printf '#!/bin/sh\necho "CONTRACT: end with DECISION lines."\n' > "$H/bin/triage-contract.sh"
cat > "$H/bin/agent-call.sh" <<'STUB'
#!/bin/bash
echo "tickets=0" > "$5"
STUB
# the two in-app lanes: one second of work each, and their .last mark (the --cooled shape)
for L in merged-ticket-advance:merged-advance decompose-parent-close:parent-close; do
  cat > "$H/bin/${L%%:*}.sh" <<STUB
#!/bin/bash
sleep 1
date +%s > "\$HARNESS/state/${L#*:}-\$1.last"
STUB
done
chmod +x "$H"/bin/*.sh

FP='{"b1":[{"id":1,"key":"X-1","title":"a","status":"todo"}]}'
reset() { # reset <gate-decision> <diff-text>
  scratch_rm "$H/state"; scratch_rm "$H/locks"; mkdir -p "$H/state" "$H/locks"
  printf '%s' "$FP" > "$H/fixture/pending.json"
  printf '%s' "$FP" > "$H/state/old.json"
  echo "$1" > "$H/fixture/gate-decision"
  printf '%s' "$2" > "$H/fixture/diff"
  : > "$H/logs/READY-QUEUE.log"
}
run() { # run <project> [VAR=VAL ...]  -> the tick's exit code
  local p="$1"; shift
  cp "$H/state/old.json" "$H/state/$p.gate.json"
  env HARNESS="$H" TMPDIR="$T/tmp" TRIAGE_SHARDS=0 TRIAGE_MODEL=model-fixture "$@" "$H/bin/run-triage.sh" "$p" >/dev/null 2>&1
}

# ══ R1 a board-changed tick on an in-app board ═══════════════════════════════
reset "RUN board-changed" 'board b1: CHANGED 1 "a" (status: todo -> review)'
W0=${EPOCHREALTIME//[!0-9]/}
run tks-inapp; RC=$?
W1=${EPOCHREALTIME//[!0-9]/}
L1=$(steps_lines "$H/logs/tks-inapp.log" tks-inapp)
[ "$RC" = 0 ] && ok || bad "R1 the tick exited $RC"
[ "$(printf '%s\n' "$L1" | grep -c .)" = 1 ] && ok || bad "R1 want one TICK-STEPS line, got: ${L1:-none}"
N1=$(names_of <<<"$L1")
echo "R1 sample: $(sed "s|$H|/root/harness|g" <<<"$L1")"
case "$N1" in
  "total setup remote_results gate board_read claim overlap_schedule scope merged_ticket_advance parent_close "*" rest") ok ;;
  *) bad "R1 fields not in run order: '$N1'" ;;
esac
grep -qw session <<<"$N1" && ok || bad "R1 no session field on a single-session tick: '$N1'"
for f in merged_ticket_advance parent_close; do
  awk -v v="$(field $f <<<"$L1")" 'BEGIN{exit !(v+0 >= 1.0)}' && ok || bad "R1 $f=$(field $f <<<"$L1") is under the stub's 1 s of work"
done
SUM=$(sed -E 's/.* TICK-STEPS [^ ]+ //' <<<"$L1" | tr ' ' '\n' | awk -F= '$1!="total"{s+=$2} END{printf "%.1f", s}')
TOT=$(field total <<<"$L1")
awk -v a="$SUM" -v b="$TOT" 'BEGIN{d=a-b; if(d<0)d=-d; exit !(d<=2)}' && ok || bad "R1 the fields sum to $SUM, total is $TOT"
awk -v t="$TOT" -v w="$(( (W1 - W0) / 100000 ))" 'BEGIN{d=t-w/10; if(d<0)d=-d; exit !(d<=2)}' && ok \
  || bad "R1 total=$TOT is not within 2 s of the measured wall time $(( (W1 - W0) / 1000 ))ms"
[ -z "$(ls -A "$T/tmp" 2>/dev/null | grep tick-steps)" ] && ok || bad "R1 the marks file outlived the tick: $(ls -A "$T/tmp")"

# ══ R2 a gate SKIP tick still writes its line ═══════════════════════════════
reset "SKIP no-change (1 tickets)" ""
run tks-skip; RC=$?
[ "$RC" = 0 ] && ok || bad "R2 the SKIP tick exited $RC"
grep -qF "[tks-skip] rc=skip :: gate no-change" "$H/logs/tks-skip.log" && ok || bad "R2 no rc=skip line: $(cat "$H/logs/tks-skip.log")"
L2=$(steps_lines "$H/logs/tks-skip.log" tks-skip)
[ "$(printf '%s\n' "$L2" | grep -c .)" = 1 ] && ok || bad "R2 want one TICK-STEPS line on a SKIP tick, got: ${L2:-none}"
case "$(names_of <<<"$L2")" in "total setup remote_results gate board_read rest") ok ;; *) bad "R2 SKIP fields: '$(names_of <<<"$L2")'" ;; esac

# ══ R3 a shard dispatch tick: shard_prepare and shard_start, exit 0 ══════════
reset "RUN board-changed" 'board issues: CHANGED 561 "a" (comments: 1 -> 2)'
printf '%s' '{"issues":[{"number":561,"state":"OPEN","title":"a"}],"prs":[]}' > "$H/fixture/pending.json"
printf '%s' '{"issues":[{"number":561,"state":"OPEN","title":"a"}],"prs":[]}' > "$H/state/old.json"
run tks-gh TRIAGE_SHARDS=1; RC=$?
L3=$(steps_lines "$H/logs/tks-gh.log" tks-gh)
[ "$RC" = 0 ] && ok || bad "R3 the dispatch tick exited $RC"
[ -s "$H/state/triage-shards/tks-gh/561.prompt" ] && ok || bad "R3 fixture: no shard was dispatched (no 561.prompt) — $(tail -3 "$H/logs/tks-gh.log")"
N3=$(names_of <<<"$L3")
case " $N3 " in *" shard_prepare shard_start rest "*) ok ;; *) bad "R3 no shard_prepare / shard_start fields: '$N3'" ;; esac
grep -qw session <<<"$N3" && bad "R3 a shard tick has a session field: '$N3'" || ok

# ══ R4 no model route: rc 75 and the line is still written ══════════════════
reset "RUN board-changed" 'board b1: CHANGED 1 "a" (status: todo -> review)'
cp "$H/state/old.json" "$H/state/tks-route.gate.json"
env HARNESS="$H" TMPDIR="$T/tmp" TRIAGE_SHARDS=0 TRIAGE_MODEL= "$H/bin/run-triage.sh" tks-route >/dev/null 2>&1; RC=$?
[ "$RC" = 75 ] && ok || bad "R4 a no-route tick exited $RC, want 75"
[ "$(steps_lines "$H/logs/tks-route.log" tks-route | grep -c .)" = 1 ] && ok || bad "R4 no TICK-STEPS line on the rc 75 exit: $(cat "$H/logs/tks-route.log")"

# ══ G1 a tick that loses the lock writes no line ═════════════════════════════
reset "SKIP no-change (1 tickets)" ""
exec 7>"$H/locks/tks-lock.lock"; flock -n 7 || bad "G1 fixture: could not take the lock"
run tks-lock; RC=$?
exec 7>&-
grep -qF "[tks-lock] previous run still active" "$H/logs/tks-lock.log" && ok || bad "G1 no 'previous run still active' line: $(cat "$H/logs/tks-lock.log" 2>/dev/null)"
[ -z "$(steps_lines "$H/logs/tks-lock.log" tks-lock)" ] && ok || bad "G1 a tick that lost the lock wrote a TICK-STEPS line"

# ══ G2 the guards stay ═══════════════════════════════════════════════════════
while IFS='|' read -r f pin; do
  [ -n "$pin" ] || continue
  grep -qF -- "$pin" "$DIR/$f" && ok || bad "G2 $f lost the guard anchor: $pin"
done <<'PINS'
bin/run-triage.sh|exec 9>"$PLOCK"
bin/run-triage.sh|if ! flock -n 9; then
bin/run-triage.sh|JOB_CLAIM=$(job_open "$PROJECT" "" triage triage
bin/run-triage.sh|$HARNESS/bin/overlap-guard.sh
bin/lib/rt/shards.sh|triage_hour_record "$HARNESS" "$PROJECT" "$K"
bin/lib/rt/shards.sh|locks/triage-key-
PINS

# ══ K1 the off switches are registry rows with the stated defaults ══════════
kd() { jq -r --arg e "$2" 'if has("libs") then .libs[].knobs[] else . end | select(.env == $e) | .default' "$DIR/$1" 2>/dev/null; }
[ "$(kd catalog/lanes.d/run-triage.knobs.d/TICK_STEPS_ON.json TICK_STEPS_ON)" = 1 ] && ok || bad "K1 TICK_STEPS_ON row missing or default not 1"
[ "$(kd catalog/lanes.d/run-triage.knobs.d/TRIAGE_ADVANCE_SKIP.json TRIAGE_ADVANCE_SKIP)" = 1 ] && ok || bad "K1 TRIAGE_ADVANCE_SKIP row missing or default not 1"
[ "$(kd catalog/lanes.d/run-triage.knobs.d/TRIAGE_ADVANCE_MAX_GAP_MIN.json TRIAGE_ADVANCE_MAX_GAP_MIN)" = 30 ] && ok || bad "K1 TRIAGE_ADVANCE_MAX_GAP_MIN row missing or default not 30"
[ "$(kd catalog/lanes.d/_lib.parent-close.json PARENT_CLOSE_SEEN)" = 1 ] && ok || bad "K1 _lib.parent-close.json PARENT_CLOSE_SEEN missing or default not 1"

echo "tick-steps: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
