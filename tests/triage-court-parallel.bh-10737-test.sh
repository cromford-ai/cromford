#!/bin/bash
# tests/triage-court-parallel.bh-10737-test.sh — BH-10737 (BH-10303 point 4).
#
# The client-court guard of a triage tick (bin/lib/rt/shards.sh, between the
# `# >>> client-court guard` markers) asks `triage-gate.sh <p> --buildable <tid>`
# once per shard unit. It now asks at the TRIAGE_SHARD_CONCURRENCY width, with
# the settings row TRIAGE_COURT_PARALLEL as its off switch (default 1 = on),
# and it keeps the units in input order. The TICK-STEPS boundaries
# shard_prepare and shard_start now sit after the parallel prepare and after
# the start loop.
#
# B1 pins the boundary placement. C1-C6 lift the guard block verbatim by its
# markers (the way tests/client-court-gate-test.sh fixture 5 does) and run it
# against a stub gate that sleeps and records how many calls are in flight.
# R1 runs the REAL bin/run-triage.sh in a scratch $HARNESS (the rig of
# tests/tick-steps.bh-10303-test.sh) and reads the TICK-STEPS line. K1 reads
# the knob row. No network, no jobs worker.
#
# Run from anywhere: tests/triage-court-parallel.bh-10737-test.sh  (exit 0 = all pass)
set -uo pipefail
. "$(dirname "$0")/lib/scratch.sh" || exit 1
DIR=$(cd "$(dirname "$0")/.." && pwd)
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); }
bad() { FAIL=$((FAIL+1)); echo "FAIL: $*"; }
SRC="$DIR/bin/lib/rt/shards.sh"

# ══ B1 the shard_prepare / shard_start boundaries ════════════════════════════
B_END=$(grep -n '^  # <<< shard prepare$' "$SRC" | head -1 | cut -d: -f1)
B_PREP=$(grep -n '^ *tick_step shard_prepare' "$SRC" | head -1 | cut -d: -f1)
B_FOR=$(awk -v s="${B_END:-0}" 'NR>s && /^  for K in \$SHARD_KEYS; do$/ {print NR; exit}' "$SRC")
B_DONE=$(awk -v s="${B_FOR:-0}" 'NR>s && /^  done$/ {print NR; exit}' "$SRC")
B_START=$(grep -n '^ *tick_step shard_start' "$SRC" | head -1 | cut -d: -f1)
if [ -n "$B_END" ] && [ -n "$B_PREP" ] && [ -n "$B_FOR" ] && [ -n "$B_DONE" ] && [ -n "$B_START" ]; then
  [ "$B_END" -lt "$B_PREP" ] && [ "$B_PREP" -lt "$B_FOR" ] && [ "$B_FOR" -lt "$B_DONE" ] && [ "$B_DONE" -lt "$B_START" ] && ok \
    || bad "B1 order: '# <<< shard prepare'=$B_END tick_step shard_prepare=$B_PREP for=$B_FOR done=$B_DONE tick_step shard_start=$B_START"
  IN=$(sed -n "${B_FOR},${B_DONE}p" "$SRC" | grep -c 'tick_step')
  [ "$IN" = 0 ] && ok || bad "B1 $IN tick_step line(s) inside the start loop ($B_FOR-$B_DONE)"
else
  bad "B1 a landmark is missing: end=$B_END prep=$B_PREP for=$B_FOR done=$B_DONE start=$B_START"
fi
[ "$(grep -c 'tick_step shard_prepare' "$SRC")" = 1 ] && [ "$(grep -c 'tick_step shard_start' "$SRC")" = 1 ] && ok \
  || bad "B1 want exactly one shard_prepare and one shard_start boundary"

# ══ C the guard block, lifted by its markers ════════════════════════════════
GUARD="$T/guard.sh"
sed -n "/# >>> client-court guard/,/# <<< client-court guard/p" "$SRC" | sed '1d;$d' > "$GUARD"
[ -s "$GUARD" ] && ok || bad "C the guard block could not be lifted from $SRC"

# case_dir <name>: a fresh $HARNESS with a stub gate. The stub sleeps 0.1*(9-n)
# s for ticket tN (the last unit answers first), records the number of calls in
# flight (one mkdir slot per call), and answers from env:
#   STUB_BLOCK="<tid> ..." -> BLOCKED waitingOn=client; STUB_DEAD=<tid> -> exit 1,
#   no output; STUB_ISH=<tid> -> "OK BLOCKED-ish".
case_dir() {
  local c="$T/c-$1"
  mkdir -p "$c/bin" "$c/state" "$c/logs" "$c/inflight"
  : > "$c/inflight.n"
  cat > "$c/bin/triage-gate.sh" <<STUB
#!/bin/bash
TID="\${3:-}"
mkdir "$c/inflight/\$TID.\$\$"
ls "$c/inflight" | wc -l | tr -d ' ' >> "$c/inflight.n"
case "\$TID" in t[1-8]) s=\$(( 9 - \${TID#t} )) ;; *) s=1 ;; esac
sleep "0.\$s"
rmdir "$c/inflight/\$TID.\$\$"
[ "\$TID" = "\${STUB_DEAD:-}" ] && exit 1
[ "\$TID" = "\${STUB_ISH:-}" ] && { echo "OK BLOCKED-ish"; exit 0; }
case " \${STUB_BLOCK:-} " in *" \$TID "*) echo "BLOCKED waitingOn=client" ;; *) echo "OK" ;; esac
STUB
  chmod +x "$c/bin/triage-gate.sh"
  # the 8 units: 6 board units t1-t6, 2 queue units TK-7/TK-8 resolved through the keymap
  printf '{"TK-7":"t7","TK-8":"t8"}\n' > "$c/state/x-os.keymap.json"
  { for n in 1 2 3 4 5 6; do printf 't%s\tboard\tboard b1: CHANGED t%s "u%s"\n' "$n" "$n" "$n"; done
    printf 'TK-7\tqueue\tPB-7 (target main, attempt 0, queued 2026-11-28T00:00:00Z)\n'
    printf 'TK-8\tqueue\tPB-8 (target main, attempt 0, queued 2026-11-28T00:00:00Z)\n'; } > "$c/units"
  cp "$c/units" "$c/units.in"
  printf '%s' "$c"
}
# run_guard <case dir> [VAR=VAL ...]: runs the lifted block under `set -u` (the
# driver's mode). FN_WIDTH=<n> defines triage_shard_concurrency (echo n);
# NO_MKTEMP_D=1 makes `mktemp -d` fail. Prints SHARD_ON; the units file is
# rewritten in place.
run_guard() {
  local c="$1"; shift
  env HARNESS="$c" PROJECT=x-os STAMP=TS LOG="$c/logs/run-triage.log" SHARD_UNITS="$c/units" SHARD_ON=1 \
      GUARD="$GUARD" "$@" bash -c '
    set -u
    [ -n "${FN_WIDTH:-}" ] && triage_shard_concurrency() { echo "$FN_WIDTH"; }
    [ "${NO_MKTEMP_D:-0}" = 1 ] && mktemp() { [ "${1:-}" = -d ] && return 1; command mktemp "$@"; }
    . "$GUARD"
    printf "SHARD_ON=%s\n" "$SHARD_ON"
  ' > "$c/out" 2> "$c/err"
}
max_inflight() { sort -n "$1/inflight.n" | tail -1; }
EXPECT="$T/expect.units"
grep -vE $'^(t2|t5|TK-8)\t' "$(case_dir expect)/units" > "$EXPECT"
EXPECT_LOG="TS [x-os] triage shards: client-court skipped t2 (BLOCKED waitingOn=client) t5 (BLOCKED waitingOn=client) TK-8 (BLOCKED waitingOn=client)"

# C1 width 8, row unset: in parallel, the BLOCKED units dropped, the rest in input order
C=$(case_dir c1)
run_guard "$C" FN_WIDTH=8 STUB_BLOCK="t2 t5 t8"
M=$(max_inflight "$C")
[ "${M:-0}" -gt 1 ] && ok || bad "C1 width 8: max in flight $M, want > 1 (the guard asked one ticket at a time)"
diff "$EXPECT" "$C/units" >/dev/null && ok || bad "C1 surviving units are wrong or out of order: $(diff "$EXPECT" "$C/units" | tr '\n' ' ')"
[ "$(cat "$C/logs/run-triage.log" 2>/dev/null)" = "$EXPECT_LOG" ] && ok || bad "C1 log line: '$(cat "$C/logs/run-triage.log" 2>/dev/null)'"
grep -qx 'SHARD_ON=1' "$C/out" && ok || bad "C1 SHARD_ON: $(cat "$C/out")"
[ ! -s "$C/err" ] && ok || bad "C1 the guard wrote to stderr: $(head -3 "$C/err")"
cp "$C/units" "$T/c1.units"

# C2 the off switch: TRIAGE_COURT_PARALLEL=0 -> one at a time, the same output
C=$(case_dir c2)
run_guard "$C" FN_WIDTH=8 STUB_BLOCK="t2 t5 t8" TRIAGE_COURT_PARALLEL=0
M=$(max_inflight "$C")
[ "$M" = 1 ] && ok || bad "C2 TRIAGE_COURT_PARALLEL=0: max in flight $M, want 1"
cmp -s "$T/c1.units" "$C/units" && ok || bad "C2 the serial output differs from C1's"
[ "$(cat "$C/logs/run-triage.log" 2>/dev/null)" = "$EXPECT_LOG" ] && ok || bad "C2 log line: '$(cat "$C/logs/run-triage.log" 2>/dev/null)'"

# C3 a dead worker and a near miss are kept; the BLOCKED units still go
C=$(case_dir c3)
run_guard "$C" FN_WIDTH=8 STUB_BLOCK="t2 t5 t8" STUB_DEAD=t3 STUB_ISH=t4
diff "$EXPECT" "$C/units" >/dev/null && ok || bad "C3 a dead worker (t3) or 'OK BLOCKED-ish' (t4) changed the output: $(diff "$EXPECT" "$C/units" | tr '\n' ' ')"
grep -q $'^t3\t' "$C/units" && grep -q $'^t4\t' "$C/units" && ok || bad "C3 t3 or t4 was dropped"
[ "$(cat "$C/logs/run-triage.log" 2>/dev/null)" = "$EXPECT_LOG" ] && ok || bad "C3 log line: '$(cat "$C/logs/run-triage.log" 2>/dev/null)'"

# C4 the queue row names its own ticket (BH-1042): it wins over the keymap at width 4
C=$(case_dir c4)
mkdir -p "$C/state/build-queue/x-os"
printf '{"ticket_id":"tclient","key":"TK-7"}\n' > "$C/state/build-queue/x-os/TK-7.json"
run_guard "$C" FN_WIDTH=4 STUB_BLOCK="tclient"
grep -q $'^TK-7\t' "$C/units" && bad "C4 TK-7 kept: its queue row names the client-court ticket tclient (the keymap's t7 is clean)" || ok
[ "$(wc -l < "$C/units" | tr -d ' ')" = 7 ] && ok || bad "C4 want 7 units left, got $(wc -l < "$C/units")"
M=$(max_inflight "$C")
[ "${M:-0}" -gt 1 ] && [ "${M:-0}" -le 4 ] && ok || bad "C4 width 4: max in flight $M, want 2..4"

# C5 the rig's shape (no shard lib): serial, the same output; and no temp dir: serial
C=$(case_dir c5)
run_guard "$C" STUB_BLOCK="t2 t5 t8"
M=$(max_inflight "$C")
[ "$M" = 1 ] && ok || bad "C5 no triage_shard_concurrency: max in flight $M, want 1"
cmp -s "$T/c1.units" "$C/units" && ok || bad "C5 the no-lib output differs from C1's"
C=$(case_dir c5b)
run_guard "$C" FN_WIDTH=8 NO_MKTEMP_D=1 STUB_BLOCK="t2 t5 t8"
M=$(max_inflight "$C")
[ "$M" = 1 ] && ok || bad "C5 mktemp -d failed: max in flight $M, want 1 (the serial path)"
cmp -s "$T/c1.units" "$C/units" && ok || bad "C5 the no-temp-dir output differs from C1's"

# C6 the #10267 kill switch binds here too: width 1 -> one at a time
C=$(case_dir c6)
run_guard "$C" FN_WIDTH=1 STUB_BLOCK="t2 t5 t8"
M=$(max_inflight "$C")
[ "$M" = 1 ] && ok || bad "C6 triage_shard_concurrency=1: max in flight $M, want 1"
cmp -s "$T/c1.units" "$C/units" && ok || bad "C6 output differs from C1's"

# C7 every unit BLOCKED: SHARD_ON=0 at width 8, and no court temp dir is left behind
C=$(case_dir c7)
mkdir -p "$C/tmp"
run_guard "$C" FN_WIDTH=8 TMPDIR="$C/tmp" STUB_BLOCK="t1 t2 t3 t4 t5 t6 t7 t8"
grep -qx 'SHARD_ON=0' "$C/out" && ok || bad "C7 every unit blocked: $(cat "$C/out")"
[ -z "$(ls -A "$C/tmp")" ] && ok || bad "C7 the guard left files in TMPDIR: $(ls -A "$C/tmp")"

# ══ K1 the knob row ═════════════════════════════════════════════════════════
KF="$DIR/catalog/lanes.d/run-triage.knobs.d/TRIAGE_COURT_PARALLEL.json"
if [ -r "$KF" ]; then
  jq -e '.env=="TRIAGE_COURT_PARALLEL" and .default==1 and .min==0 and .max==1 and .read_in=="bin/lib/rt/shards.sh"' "$KF" >/dev/null \
    && ok || bad "K1 the knob row: $(jq -c . "$KF")"
else
  bad "K1 no knob row $KF"
fi
grep -qF 'TRIAGE_COURT_PARALLEL:-1' "$SRC" && ok || bad "K1 shards.sh has no TRIAGE_COURT_PARALLEL:-1 fallback"

# ══ R1 the REAL bin/run-triage.sh: 8 tickets, a gate that takes 0.4 s each ══
H="$T/h"
mkdir -p "$H/bin/lib/rt" "$H/logs" "$H/state" "$H/locks" "$H/env" "$H/flags" "$H/prompts" "$H/builds" "$H/fixture" "$H/inflight" "$T/repos" "$T/tmp"
: > "$H/env/global.env"
printf 'tcp-gh  Fixture/tcp-gh  https://app.example.invalid  -  1 box-fixture 192.0.2.10\n' > "$T/fleet.conf"
export FLEET_CONF="$T/fleet.conf"
echo "SOP for tcp-gh. Fetch the thread." > "$H/prompts/tcp-gh.md"
sed -e "s|/root/harness|$H|g" -e "s|/root/repos|$T/repos|g" "$DIR/bin/run-triage.sh" > "$H/bin/run-triage.sh"
chmod +x "$H/bin/run-triage.sh"
for s in "$DIR"/bin/lib/rt/*.sh; do
  sed -e "s|/root/harness|$H|g" -e "s|/root/repos|$T/repos|g" "$s" > "$H/bin/lib/rt/$(basename "$s")"
done
for s in bin/lib/tick-steps.sh bin/lib/triage-advance-skip.sh bin/lib/triage-shards-lib.sh; do
  scratch_install_closure "$s" "$H" >/dev/null || bad "R1 scratch_install_closure $s did not install"
done
for s in fleet-conf.sh project-of.sh decision-log.sh queue-line-drop.sh; do ln -sf "$DIR/bin/$s" "$H/bin/$s"; done
printf '#!/bin/sh\necho box-fixture\n' > "$H/bin/box-name.sh"
# the gate: --buildable takes 0.4 s and records the calls in flight; the rest is the R3 stub
cat > "$H/bin/triage-gate.sh" <<STUB
#!/bin/bash
P="\$1"; MODE="\${2:-}"
if [ "\$MODE" = "--buildable" ]; then
  mkdir "$H/inflight/\$3.\$\$"; ls "$H/inflight" | wc -l | tr -d ' ' >> "$H/inflight.n"
  sleep 0.4; rmdir "$H/inflight/\$3.\$\$"; echo OK; exit 0
fi
cp "$H/fixture/pending.json" "$H/state/\$P.gate.pending" 2>/dev/null
[ "\$MODE" = "--pending" ] && exit 0
cat "$H/fixture/gate-decision"
STUB
printf '#!/bin/bash\n[ -s "%s/fixture/diff" ] || exit 2\ncat "%s/fixture/diff"\n' "$H" "$H" > "$H/bin/gate-diff.sh"
for s in unblocked-children beat triage-shard overlap-guard merged-ticket-advance decompose-parent-close; do printf '#!/bin/sh\nexit 0\n' > "$H/bin/$s.sh"; done
printf '#!/bin/sh\necho "CONTRACT: end with DECISION lines."\n' > "$H/bin/triage-contract.sh"
printf '#!/bin/bash\necho "tickets=0" > "$5"\n' > "$H/bin/agent-call.sh"
chmod +x "$H"/bin/*.sh
ISSUES=$(jq -nc '[range(561;569) | {number:., state:"OPEN", title:"a"}] | {issues:., prs:[]}')
# r1 <VAR=VAL ...>: one dispatch tick; prints "<max in flight> <client_court seconds> <rc>"
r1() {
  scratch_rm "$H/state"; scratch_rm "$H/locks"; mkdir -p "$H/state" "$H/locks"; : > "$H/inflight.n"
  : > "$H/logs/READY-QUEUE.log"; : > "$H/logs/tcp-gh.log"
  printf '%s' "$ISSUES" > "$H/fixture/pending.json"; printf '%s' "$ISSUES" > "$H/state/tcp-gh.gate.json"
  echo "RUN board-changed" > "$H/fixture/gate-decision"
  for n in 561 562 563 564 565 566 567 568; do printf 'board issues: CHANGED %s "a" (comments: 1 -> 2)\n' "$n"; done > "$H/fixture/diff"
  env HARNESS="$H" TMPDIR="$T/tmp" TRIAGE_SHARDS=1 TRIAGE_MODEL=model-fixture "$@" "$H/bin/run-triage.sh" tcp-gh >/dev/null 2>&1
  local rc=$? cc
  cc=$(grep -F '] TICK-STEPS tcp-gh total=' "$H/logs/tcp-gh.log" | tail -1 | sed -E 's/.* TICK-STEPS [^ ]+ //' | tr ' ' '\n' | awk -F= '$1=="client_court"{print $2}')
  printf '%s %s %s\n' "$(sort -n "$H/inflight.n" | tail -1)" "${cc:-none}" "$rc"
}
read -r RM RCC RRC <<<"$(r1 TRIAGE_SHARD_CONCURRENCY=8)"
echo "R1 sample (on, width 8): $(grep -F '] TICK-STEPS tcp-gh total=' "$H/logs/tcp-gh.log" | tail -1)"
[ "$RRC" = 0 ] && ok || bad "R1 the tick exited $RRC: $(tail -3 "$H/logs/tcp-gh.log")"
[ "$(grep -c '' "$H/inflight.n")" = 8 ] && ok || bad "R1 want 8 --buildable calls, got $(grep -c '' "$H/inflight.n")"
[ "${RM:-0}" -gt 1 ] && ok || bad "R1 the real tick asked the gate one ticket at a time (max in flight $RM)"
awk -v v="$RCC" 'BEGIN{exit !(v+0 > 0 && v+0 < 2.0)}' && ok || bad "R1 client_court=$RCC, want under 2.0 s (8 calls of 0.4 s serial = 3.2 s)"
[ -s "$H/state/triage-shards/tcp-gh/568.prompt" ] && ok || bad "R1 the last ticket was not dispatched after the guard (no 568.prompt)"
read -r RM RCC RRC <<<"$(r1 TRIAGE_SHARD_CONCURRENCY=8 TRIAGE_COURT_PARALLEL=0)"
echo "R1 sample (off): $(grep -F '] TICK-STEPS tcp-gh total=' "$H/logs/tcp-gh.log" | tail -1)"
[ "$RRC" = 0 ] && ok || bad "R1 off: the tick exited $RRC"
[ "$RM" = 1 ] && ok || bad "R1 TRIAGE_COURT_PARALLEL=0: max in flight $RM, want 1"
awk -v v="$RCC" 'BEGIN{exit !(v+0 >= 3.2)}' && ok || bad "R1 off: client_court=$RCC, want at least 3.2 s"

echo "$PASS passed, $FAIL failed"
[ "$FAIL" = 0 ]
