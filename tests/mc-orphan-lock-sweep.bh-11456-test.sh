#!/bin/bash
# tests/mc-orphan-lock-sweep.bh-11456-test.sh — BH-11456: at a fleet-sweep
# tick the conductor reports a per-PR lock held only by processes whose cwd is
# a deleted prequeue fast-run work dir (bin/lib/mc/orphan-lock-sweep.sh). It
# logs and alerts; it never kills.
#   S1  one holder, cwd /tmp/prequeue-fast.XXXX/repo (deleted): reported
#   S2  four holders on one lock, all such: one line with the four pids
#   S3  cwd $MC_H/tmp/prequeue-fast/o_r_7.123/repo (deleted): reported
#       S1+S2+S3 in one tick: exactly one alert, id mc-orphan-pr-locks
#   S4  the same lock also held by a live holder with a normal cwd: no report
#   S5  cwd /tmp/prequeue-fast.XXXX/repo not deleted (a run in progress): none
#   S6  cwd /tmp/other.XXXX (deleted): none
#   S7  the lock is merge-conductor-o_r-merge.lock (not per-PR): none
#       S4-S7: no line; nothing open = no lane-alert call; the condition
#       open (state file, resolved_at unset) = exactly one --resolve
#   S8  knob MC_ORPHAN_LOCK_SWEEP=0: no line, no lane-alert call
#   S9  every holder is still alive after the sweep (no kill)
#   S10 no lock dir: rc 0, no line
#   S11 mc_tick_main_red runs the sweep on a fleet-sweep tick and not on a
#       keyed (MC_ONLY_KEYS) or one-project (MC_ONLY_PROJECT) tick
# Run from anywhere: HARNESS_TEST_SANDBOX=1 bash tests/mc-orphan-lock-sweep.bh-11456-test.sh
set -uo pipefail
. "$(dirname "$0")/lib/scratch.sh" || exit 1
. "$(dirname "$0")/lib/wait-for.sh" || exit 1
DIR=$(cd "$(dirname "$0")/.." && pwd)
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); }
bad() { FAIL=$((FAIL+1)); echo "FAIL: $1"; }
[ -d /proc/self/fd ] || { echo "/proc missing — skipping"; exit 0; }

HOLDERS=(); TMPS=()
_sweep_test_cleanup() {
  local p d
  for p in "${HOLDERS[@]}"; do kill -9 "$p" 2>/dev/null; done
  # The work dirs must sit under /tmp (the sweep matches /tmp/prequeue-fast.*),
  # so they are outside $T. They hold only empty subdirs: rmdir, never rm -r.
  for d in "${TMPS[@]}"; do rmdir -- "$d"/* "$d" 2>/dev/null; done
  __scratch_exit_trap
}
trap _sweep_test_cleanup EXIT

export MC_LOCK_DIR="$T/locks" MC_H="$T/h" ALERT_STATE_DIR="$T/alert-state"
mkdir -p "$MC_LOCK_DIR" "$MC_H/bin" "$MC_H/logs" "$MC_H/tmp/prequeue-fast"
LOG="$T/log"; ALERTS="$T/alerts"
printf '#!/bin/bash\necho "$*" >> "%s"\n' "$ALERTS" > "$MC_H/bin/lane-alert.sh"; chmod 755 "$MC_H/bin/lane-alert.sh"
mc_log() { echo "$*" >> "$LOG"; }
lane_knob() { [ "$2" = MC_ORPHAN_LOCK_SWEEP ] && printf '%s' "${SWEEP_KNOB:-}"; return 0; }

. "$DIR/bin/lib/mc/orphan-lock-sweep.sh" || { echo "FAIL: cannot source bin/lib/mc/orphan-lock-sweep.sh"; exit 1; }
declare -F mc_orphan_lock_sweep >/dev/null || { echo "FAIL: mc_orphan_lock_sweep is not defined"; exit 1; }

# hold <lock> <dir> <rm 0|1> — a background holder: cwd <dir>, fd 9 on <lock>.
# With rm=1 the dir is removed once the holder sits in it (cwd shows deleted).
hold() {
  local lk="$1" d="$2" rmit="$3" p
  mkdir -p "$d"
  bash -c 'cd "$1" || exit 1; exec 9>"$2"; exec "$3" 300' _ "$d" "$lk" "$WF_HOLD" < /dev/null > /dev/null 2>&1 &
  p=$!; HOLDERS+=("$p")
  for _ in $(seq 1 50); do [ -e "/proc/$p/fd/9" ] && [ "$(readlink "/proc/$p/cwd")" = "$d" ] && break; sleep 0.1; done
  [ "$rmit" = 1 ] && rmdir -- "$d"
  LASTPID=$p
}
reset() { : > "$LOG"; : > "$ALERTS"; }
PFX="merge-conductor-o_r"

# ── S1-S3: reported, one alert ──
T1=$(mktemp -d /tmp/prequeue-fast.XXXXXX); TMPS+=("$T1")
hold "$MC_LOCK_DIR/$PFX-101.lock" "$T1/repo" 1; S1P=$LASTPID
T2=$(mktemp -d /tmp/prequeue-fast.XXXXXX); TMPS+=("$T2")
S2P=()
for i in 1 2 3 4; do hold "$MC_LOCK_DIR/$PFX-102.lock" "$T2/repo$i" 1; S2P+=("$LASTPID"); done
hold "$MC_LOCK_DIR/$PFX-103.lock" "$MC_H/tmp/prequeue-fast/o_r_7.123/repo" 1; S3P=$LASTPID
reset; mc_orphan_lock_sweep; rc=$?
[ "$rc" = 0 ] && ok || bad "S1 rc must be 0, got $rc"
grep -qx "ORPHAN-LOCK $PFX-101.lock pids=$S1P cwd=$T1/repo (deleted) (alert only, nothing killed)" "$LOG" \
  && ok || bad "S1 one ORPHAN-LOCK line for $PFX-101.lock pids=$S1P (log: $(cat "$LOG"))"
L2=$(grep "^ORPHAN-LOCK $PFX-102.lock " "$LOG")
n2=0; for p in "${S2P[@]}"; do [[ "$L2" =~ pids=([0-9,]*,)?$p(,|\ ) ]] && n2=$((n2+1)); done
[ "$n2" = 4 ] && [ "$(grep -c "^ORPHAN-LOCK $PFX-102.lock " "$LOG")" = 1 ] && ok \
  || bad "S2 one line with the four holder pids ${S2P[*]} (got: $L2)"
grep -q "^ORPHAN-LOCK $PFX-103.lock pids=$S3P cwd=$MC_H/tmp/prequeue-fast/o_r_7.123/repo (deleted) " "$LOG" \
  && ok || bad "S3 the \$MC_H/tmp/prequeue-fast/* work dir form is reported (log: $(cat "$LOG"))"
[ "$(wc -l < "$ALERTS")" = 1 ] && grep -q '^--id mc-orphan-pr-locks merge-conductor conductor: 3 PR lock(s) ' "$ALERTS" \
  && ok || bad "S1-S3 exactly one alert with --id mc-orphan-pr-locks for 3 locks (alerts: $(cat "$ALERTS"))"
grep -q "killed nothing" "$ALERTS" && ok || bad "S1 the alert says nothing was killed"

# ── S9: nothing killed ──
dead=0; for p in "$S1P" "${S2P[@]}" "$S3P"; do kill -0 "$p" 2>/dev/null || dead=$((dead+1)); done
[ "$dead" = 0 ] && ok || bad "S9 the sweep must kill nothing; $dead holder(s) are gone"
# Clear S1-S3 for the negative cases.
for p in "$S1P" "${S2P[@]}" "$S3P"; do kill -9 "$p" 2>/dev/null; wait "$p" 2>/dev/null; done

# ── S4-S7: no report, one --resolve ──
T4=$(mktemp -d /tmp/prequeue-fast.XXXXXX); TMPS+=("$T4")
hold "$MC_LOCK_DIR/$PFX-104.lock" "$T4/repo" 1
hold "$MC_LOCK_DIR/$PFX-104.lock" "$T/live-worker" 0
T5=$(mktemp -d /tmp/prequeue-fast.XXXXXX); TMPS+=("$T5")
hold "$MC_LOCK_DIR/$PFX-105.lock" "$T5/repo" 0
T6=$(mktemp -d /tmp/other.XXXXXX); TMPS+=("$T6")
hold "$MC_LOCK_DIR/$PFX-106.lock" "$T6" 1
T7=$(mktemp -d /tmp/prequeue-fast.XXXXXX); TMPS+=("$T7")
hold "$MC_LOCK_DIR/$PFX-merge.lock" "$T7/repo" 1
reset; mc_orphan_lock_sweep
grep -q "ORPHAN-LOCK" "$LOG" && bad "S4-S7 no lock may be reported (log: $(cat "$LOG"))" || ok
[ ! -s "$ALERTS" ] && ok || bad "S4-S7 nothing open: no lane-alert call (alerts: $(cat "$ALERTS"))"
mkdir -p "$ALERT_STATE_DIR"; echo '{"count":1,"resolved_at":null}' > "$ALERT_STATE_DIR/mc-orphan-pr-locks.json"
reset; mc_orphan_lock_sweep
grep -q "ORPHAN-LOCK" "$LOG" && bad "S4-S7 open: no lock may be reported (log: $(cat "$LOG"))" || ok
[ "$(cat "$ALERTS")" = "--resolve --id mc-orphan-pr-locks merge-conductor conductor: no PR lock is held by an orphaned prequeue fast-run process" ] \
  && ok || bad "S4-S7 open: one --resolve and no alert (alerts: $(cat "$ALERTS"))"
rm -f "$ALERT_STATE_DIR/mc-orphan-pr-locks.json"

# ── S8: knob off ──
T8=$(mktemp -d /tmp/prequeue-fast.XXXXXX); TMPS+=("$T8")
hold "$MC_LOCK_DIR/$PFX-108.lock" "$T8/repo" 1; S8P=$LASTPID
SWEEP_KNOB=0; reset; mc_orphan_lock_sweep; unset SWEEP_KNOB
[ ! -s "$LOG" ] && [ ! -s "$ALERTS" ] && ok || bad "S8 MC_ORPHAN_LOCK_SWEEP=0: no line and no lane-alert call (log: $(cat "$LOG"); alerts: $(cat "$ALERTS"))"
reset; mc_orphan_lock_sweep
grep -q "^ORPHAN-LOCK $PFX-108.lock pids=$S8P " "$LOG" && ok || bad "S8 control: with the knob unset (default 1) the lock is reported"
kill -0 "$S8P" 2>/dev/null && ok || bad "S9 the S8 holder was killed by the sweep"

# ── S10: no lock dir ──
reset; MC_LOCK_DIR="$T/nolocks" mc_orphan_lock_sweep; rc=$?
[ "$rc" = 0 ] && [ ! -s "$LOG" ] && [ ! -s "$ALERTS" ] && ok || bad "S10 no lock dir: rc 0 and no line (rc $rc, log: $(cat "$LOG"))"

# ── S11: mc_tick_main_red calls the sweep on a fleet-sweep tick only ──
H="$T/noh"; MC_MAIN_RED_DETECT=0
. "$DIR/bin/lib/mc/tick-scope.sh" || { echo "FAIL: cannot source bin/lib/mc/tick-scope.sh"; exit 1; }
unset -f mc_orphan_lock_sweep
MC_ONLY_KEYS=""; MC_ONLY_PROJECT=""; reset; mc_tick_main_red
[ "$MC_FLEET_SWEEPS" = 1 ] && grep -q "^ORPHAN-LOCK $PFX-108.lock " "$LOG" && ok \
  || bad "S11 a fleet-sweep tick runs the sweep (MC_FLEET_SWEEPS=$MC_FLEET_SWEEPS, log: $(cat "$LOG"))"
MC_ONLY_KEYS=" o/r#1 "; reset; mc_tick_main_red
[ "$MC_FLEET_SWEEPS" = 0 ] && [ ! -s "$LOG" ] && [ ! -s "$ALERTS" ] && ok || bad "S11 a keyed tick must not run the sweep (log: $(cat "$LOG"))"
MC_ONLY_KEYS=""; MC_ONLY_PROJECT=proj; reset; mc_tick_main_red
[ ! -s "$LOG" ] && [ ! -s "$ALERTS" ] && ok || bad "S11 a one-project tick must not run the sweep (log: $(cat "$LOG"))"

echo "mc-orphan-lock-sweep: $PASS passed, $FAIL failed"
[ "$FAIL" = 0 ]
