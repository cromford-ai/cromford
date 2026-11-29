#!/bin/bash
# tests/std-lock.bh-10658-test.sh — BH-10658: std_lock_fd (bin/lib/std/lock.sh)
# takes the lock with a timeout, and the body of a converted site does not run
# when the lock is not held.
#
#   1  lock held by another process, timeout 1: rc 75 in < 3 s, body absent
#   2  fake flock that exits 1: rc 69, body absent, one log line with the name
#   3  no flock on PATH: rc 69 reason=flock-missing, body absent
#   4  normal case: rc 0, the body ran once, no log line
#   5  settle.sh: mc_row_put and mc_transition refuse with the fake flock; the
#      row file is byte-identical and no ledger write happens
#   6  source check (presence pair): the ticket grep finds 0 sites in bin/, and
#      std_lock_fd is called in each converted file
#   7  locks.sh mc_attempt_clear: refused, file unchanged, no row delete
#   8  locks.sh mc_count_inc / mc_tick_budget_take: refused, empty value, rc != 0
#   9  timeout resolution: STD_LOCK_TIMEOUT_S, a junk value, fd junk, flock rc 64
#   10 no HARNESS and no H: stderr only, no logs/ dir anywhere
#   11 the real loader (bin/lib/mc/load.sh) defines std_lock_fd
#
# Each case has its own scratch dir. No vendor call, no $RANDOM.
# Run: HARNESS_TEST_SANDBOX=1 bash tests/std-lock.bh-10658-test.sh   (exit 0 = pass)
set -uo pipefail
# shellcheck source=tests/lib/scratch.sh
. "$(dirname "$0")/lib/scratch.sh" || exit 1
DIR=$(cd "$(dirname "$0")/.." && pwd)
LIB="$DIR/bin/lib/std/lock.sh"
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); }
bad() { FAIL=$((FAIL+1)); echo "FAIL: $1"; }
chk() { if eval "$2"; then ok; else bad "$1"; fi; }

# A fake flock that exits with <rc> at once.
fake_flock() { # fake_flock <dir> <rc>
  mkdir -p "$1"; printf '#!/bin/sh\nexit %s\n' "$2" > "$1/flock"; chmod +x "$1/flock"
}
# A PATH dir with the tools a case needs and no flock.
noflock_path() { # noflock_path <dir>
  local t p; mkdir -p "$1"
  for t in bash mkdir touch cat grep rm sh; do
    p=$(command -v "$t") && ln -sf "$p" "$1/$t"
  done
}
# wait_for <file> <deadline_s> — poll, never a fixed sleep.
wait_for() {
  local end=$((SECONDS + $2))
  while [ ! -e "$1" ]; do [ "$SECONDS" -lt "$end" ] || return 1; sleep 0.05; done
}

# ── 1. held lock, timeout 1 → 75, fast, body absent ─────────────────────────
C="$T/c1"; mkdir -p "$C/h"
( flock 9; touch "$C/held"; end=$((SECONDS + 20))
  while [ ! -e "$C/release" ] && [ "$SECONDS" -lt "$end" ]; do sleep 0.05; done
) 9>>"$C/l1" &
HOLDER=$!
if wait_for "$C/held" 5; then
  t0=$SECONDS
  ( export HARNESS="$C/h"; . "$LIB" || exit 99
    ( std_lock_fd 9 c1 1 || exit $?; touch "$C/m1" ) 9>>"$C/l1" ) 2>"$C/err"
  rc=$?; dt=$((SECONDS - t0))
  chk "1: rc 75 on a held lock (got $rc)" '[ "$rc" = 75 ]'
  chk "1: returned in < 3 s (took ${dt}s)" '[ "$dt" -lt 3 ]'
  chk "1: body did not run" '[ ! -e "$C/m1" ]'
  chk "1: one log line name=c1 reason=timeout" '[ "$(grep -c "name=c1 .*reason=timeout" "$C/h/logs/std-lock.log" 2>/dev/null)" = 1 ]'
  chk "1: the line carries rc=75 timeout=1s" 'grep -q "rc=75 .*timeout=1s" "$C/h/logs/std-lock.log" 2>/dev/null'
else
  bad "1: the holder never took the lock"
fi
touch "$C/release"; wait "$HOLDER" 2>/dev/null

# ── 2. fake flock exits 1 → 69, body absent, one line ───────────────────────
C="$T/c2"; mkdir -p "$C/h"; fake_flock "$C/fb" 1
( export HARNESS="$C/h" PATH="$C/fb:$PATH"; . "$LIB" || exit 99
  ( std_lock_fd 9 c2 || exit $?; touch "$C/m2" ) 9>>"$C/l2" ) 2>"$C/err"
rc=$?
chk "2: rc 69 with a failing flock (got $rc)" '[ "$rc" = 69 ]'
chk "2: body did not run" '[ ! -e "$C/m2" ]'
chk "2: exactly one log line name=c2" '[ "$(grep -c "name=c2" "$C/h/logs/std-lock.log" 2>/dev/null)" = 1 ]'
chk "2: reason=flock-failed rc=1" 'grep -q "name=c2 .*reason=flock-failed" "$C/h/logs/std-lock.log" 2>/dev/null'
chk "2: the line also went to stderr" 'grep -q "name=c2" "$C/err"'

# ── 3. flock missing → 69 flock-missing, body absent ────────────────────────
C="$T/c3"; mkdir -p "$C/h"; noflock_path "$C/np"
( export HARNESS="$C/h" PATH="$C/np"; . "$LIB" || exit 99
  ( std_lock_fd 9 c3 || exit $?; touch "$C/m3" ) 9>>"$C/l3" ) 2>"$C/err"
rc=$?
chk "3: rc 69 with no flock on PATH (got $rc)" '[ "$rc" = 69 ]'
chk "3: body did not run" '[ ! -e "$C/m3" ]'
chk "3: one line name=c3 reason=flock-missing" '[ "$(grep -c "name=c3 .*reason=flock-missing" "$C/h/logs/std-lock.log" 2>/dev/null)" = 1 ]'

# ── 4. normal case → 0, body once, no line ──────────────────────────────────
C="$T/c4"; mkdir -p "$C/h"; echo 0 > "$C/n"
( export HARNESS="$C/h"; . "$LIB" || exit 99
  ( std_lock_fd 9 c4 || exit $?; n=$(cat "$C/n"); echo $((n + 1)) > "$C/n" ) 9>>"$C/l4" ) 2>"$C/err"
rc=$?
chk "4: rc 0 on a free lock (got $rc)" '[ "$rc" = 0 ]'
chk "4: body ran exactly once" '[ "$(cat "$C/n")" = 1 ]'
chk "4: no log line for c4" '! grep -q "name=c4" "$C/h/logs/std-lock.log" 2>/dev/null'

# ── 5. settle.sh: mc_row_put / mc_transition refuse, rows byte-identical ────
C="$T/c5"; mkdir -p "$C/h" "$C/st"; fake_flock "$C/fb" 1
(
  export HARNESS="$C/h"
  MC_STATE_DIR="$C/st"; MC_ROWS="$C/st/pr-state.tsv"
  . "$LIB" || exit 99
  . "$DIR/bin/lib/mc/settle.sh" || exit 98
  mc_log() { printf '%s\n' "$*" >> "$C/mclog"; }
  mc_now() { printf '%s' 1700000000; }
  mc_ledger_put() { echo "ledger $*" >> "$C/ledger"; }
  mc_ledger_row_put() { echo "ledgerrow $*" >> "$C/ledger"; }
  mc_handoff_owns() { return 0; }
  mc_handoff_record() { echo "handoff $*" >> "$C/ledger"; }
  # BH-9581 human-gate writes: the reason stub echoes the reason, so a
  # same-state re-reason (why2 -> why8) would ask the gate if the row write
  # did not stop it.
  mc_human_gate_ask() { echo "gate $*" >> "$C/ledger"; }
  mc_human_gate_reason() { printf '%s' "$2"; }
  mc_human_gate_file() { printf '%s' "$C/gate-$1"; }
  # Two rows written by the real writer under the real flock.
  mc_row_put "o/r#1" OPEN 100 h1 r1 - why1 u1 || exit 11
  mc_row_put "o/r#2" OPEN 200 h2 r2 - why2 u2 || exit 12
  [ "$(wc -l < "$MC_ROWS")" = 2 ] || exit 13
  before=$(cksum < "$MC_ROWS")
  PATH="$C/fb:$PATH"
  mc_row_put "o/r#2" MERGED 300 h3 r3 - why3 u3; echo "put=$?" > "$C/rc"
  [ "$(cksum < "$MC_ROWS")" = "$before" ] && echo same >> "$C/rc"
  : > "$C/ledger"
  since=$(mc_transition "o/r#1" BLOCKED_HUMAN why9 h9 r9 u9 v ms rec); echo "trans=$? since=$since" >> "$C/rc"
  since=$(mc_transition "o/r#2" OPEN why8 h8 r8 u8 v ms rec); echo "same=$? since=$since" >> "$C/rc"
  [ "$(cksum < "$MC_ROWS")" = "$before" ] && echo same2 >> "$C/rc"
) 2>"$C/err"
rc=$?
chk "5: fixture ran (rc $rc)" '[ "$rc" = 0 ]'
chk "5: mc_row_put returns non-zero on a refused lock" 'grep -qE "^put=(69|75)$" "$C/rc"'
chk "5: row file byte-identical after mc_row_put" 'grep -qx same "$C/rc"'
chk "5: mc_transition (state change) returns non-zero" 'grep -qE "^trans=(69|75) " "$C/rc"'
chk "5: mc_transition (same state) returns non-zero" 'grep -qE "^same=(69|75) since=200$" "$C/rc"'
chk "5: mc_transition still prints since" 'grep -q "^trans=.* since=1700000000$" "$C/rc"'
chk "5: row file byte-identical after mc_transition" 'grep -qx same2 "$C/rc"'
chk "5: no ledger/hand-off/gate write on a refused row" '[ ! -s "$C/ledger" ]'
chk "5: a std-lock line names mc-rows" 'grep -q "name=mc-rows" "$C/h/logs/std-lock.log" 2>/dev/null'
chk "5: mc_log says the row write was refused" 'grep -q "row write refused" "$C/mclog" 2>/dev/null'

# ── 6. source check: presence pair ──────────────────────────────────────────
hits=$(grep -rnE '\(\s*flock [0-9]+ 2>/dev/null' "$DIR/bin" | wc -l)
chk "6: the ticket grep finds 0 sites in bin/ (found $hits)" '[ "$hits" = 0 ]'
for f in bin/merge-conductor.sh bin/lib/mc-ci-timeout-budget.sh bin/lib/mc/settle.sh \
         bin/lib/mc/locks.sh bin/lib/mc/classify.sh bin/lib/mc/rebase.sh; do
  chk "6: std_lock_fd is called on a code line in $f" \
    '[ "$(grep -vE "^[[:space:]]*#" "$DIR/$f" | grep -cE "\( std_lock_fd [0-9]+ [a-z-]+ .*\|\| exit \\\$\?")" -gt 0 ]'
done
chk "6: settle.sh carries the converted form for mc-rows" 'grep -qF "( std_lock_fd 9 mc-rows || exit \$?" "$DIR/bin/lib/mc/settle.sh"'
chk "6: the conductor fragment exports the std-lock knobs" \
  'bash -n "$DIR/bin/merge-conductor.d/bh-10658-std-lock.sh" && grep -vE "^[[:space:]]*#" "$DIR/bin/merge-conductor.d/bh-10658-std-lock.sh" | grep -qF "lib_env_apply std-lock"'
chk "6: the driver does not call lib_env_apply std-lock itself" '! grep -qF "lib_env_apply std-lock" "$DIR/bin/merge-conductor.sh"'
chk "6: std_lock_fd is defined in bin/lib/std/lock.sh" 'grep -qE "^std_lock_fd\(\)" "$LIB"'

# ── 7. locks.sh mc_attempt_clear: refused, file unchanged, no row delete ────
C="$T/c7"; mkdir -p "$C/h" "$C/st"; fake_flock "$C/fb" 1
(
  export HARNESS="$C/h"
  MC_H="$C/h"; MC_STATE_DIR="$C/st"; MC_ATTEMPTS="$C/st/attempts.txt"
  . "$LIB" || exit 99
  . "$DIR/bin/lib/mc/locks.sh" || exit 98
  printf '%s\n' "rebase o/r#7 s1" "rebase o/r#7 s2" > "$MC_ATTEMPTS"
  before=$(cksum < "$MC_ATTEMPTS")
  pr_rows_on() { return 0; }
  pr_attempt_del() { echo called >> "$C/del"; }
  mc_attempt_pr_key() { echo called >> "$C/del"; return 1; }
  PATH="$C/fb:$PATH"
  mc_attempt_clear rebase "o/r#7" s1; echo "rc=$?" > "$C/rc"
  [ "$(cksum < "$MC_ATTEMPTS")" = "$before" ] && echo same >> "$C/rc"
) 2>"$C/err"
rc=$?
chk "7: fixture ran (rc $rc)" '[ "$rc" = 0 ]'
chk "7: mc_attempt_clear returns non-zero" 'grep -qE "^rc=(69|75)$" "$C/rc"'
chk "7: attempts file byte-identical" 'grep -qx same "$C/rc"'
chk "7: no memo/row delete after a refused clear" '[ ! -e "$C/del" ]'

# ── 8. mc_count_inc / mc_tick_budget_take: refused ──────────────────────────
C="$T/c8"; mkdir -p "$C/h" "$C/st"; fake_flock "$C/fb" 1
(
  export HARNESS="$C/h"
  MC_H="$C/h"; MC_STATE_DIR="$C/st"; MC_TICK_ID=t8
  . "$LIB" || exit 99
  . "$DIR/bin/lib/mc/locks.sh" || exit 98
  [ "$(mc_count_inc p8 reads)" = 1 ] || exit 11
  f=$(mc_count_file p8); before=$(cksum < "$f")
  PATH="$C/fb:$PATH"
  v=$(mc_count_inc p8 reads); echo "inc=$? v=[$v]" > "$C/rc"
  mc_tick_budget_take p8 rebase 5; echo "take=$?" >> "$C/rc"
  [ "$(cksum < "$f")" = "$before" ] && echo same >> "$C/rc"
) 2>"$C/err"
rc=$?
chk "8: fixture ran (rc $rc)" '[ "$rc" = 0 ]'
chk "8: mc_count_inc prints nothing and returns 69" 'grep -qx "inc=69 v=\[\]" "$C/rc"'
chk "8: mc_tick_budget_take returns non-zero" 'grep -qE "^take=(69|75)$" "$C/rc"'
chk "8: count file unchanged" 'grep -qx same "$C/rc"'

# ── 9. timeout resolution and the rc classifier ─────────────────────────────
C="$T/c9"; mkdir -p "$C/h"
( flock 9; touch "$C/held"; end=$((SECONDS + 20))
  while [ ! -e "$C/release" ] && [ "$SECONDS" -lt "$end" ]; do sleep 0.05; done
) 9>>"$C/l9" &
HOLDER=$!
if wait_for "$C/held" 5; then
  ( export HARNESS="$C/h" STD_LOCK_TIMEOUT_S=1; . "$LIB" || exit 99
    ( std_lock_fd 9 c9a || exit $?; touch "$C/m9" ) 9>>"$C/l9" ) 2>/dev/null
  rc=$?
  chk "9: STD_LOCK_TIMEOUT_S=1 with no arg 3 → 75 (got $rc)" '[ "$rc" = 75 ]'
  chk "9: the line says timeout=1s" 'grep -q "name=c9a .*timeout=1s" "$C/h/logs/std-lock.log" 2>/dev/null'
  chk "9: body did not run" '[ ! -e "$C/m9" ]'
else
  bad "9: the holder never took the lock"
fi
touch "$C/release"; wait "$HOLDER" 2>/dev/null
fake_flock "$C/fb" 1
( export HARNESS="$C/h" STD_LOCK_TIMEOUT_S=abc PATH="$C/fb:$PATH"; . "$LIB" || exit 99
  ( std_lock_fd 9 c9b || exit $? ) 9>>"$C/l9b" ) 2>/dev/null
rc=$?
chk "9: junk knob, instant rc 1 → 69 (got $rc)" '[ "$rc" = 69 ]'
chk "9: junk knob falls back to timeout=30s" 'grep -q "name=c9b .*timeout=30s" "$C/h/logs/std-lock.log" 2>/dev/null'
fake_flock "$C/fb64" 64
( export HARNESS="$C/h" PATH="$C/fb64:$PATH"; . "$LIB" || exit 99
  ( std_lock_fd 9 c9c 5 || exit $? ) 9>>"$C/l9c" ) 2>/dev/null
rc=$?
chk "9b: flock rc 64 → 69 (got $rc)" '[ "$rc" = 69 ]'
chk "9b: the line says reason=flock-failed rc=64" 'grep -q "name=c9c .*reason=flock-failed rc=64" "$C/h/logs/std-lock.log" 2>/dev/null'
fake_flock "$C/fb0" 0
( export HARNESS="$C/h" PATH="$C/fb0:$PATH"; . "$LIB" || exit 99
  ( std_lock_fd x9 c9d || exit $?; touch "$C/m9d" ) 9>>"$C/l9d" ) 2>/dev/null
rc=$?
chk "9b: a non-digit fd → 69 (got $rc)" '[ "$rc" = 69 ]'
chk "9b: a non-digit fd never runs the body" '[ ! -e "$C/m9d" ]'

# ── 10. no root: stderr only, no logs/ dir ──────────────────────────────────
C="$T/c10"; mkdir -p "$C/cwd"; fake_flock "$C/fb" 1
( unset HARNESS H; export PATH="$C/fb:$PATH"; cd "$C/cwd" || exit 98; . "$LIB" || exit 99
  ( std_lock_fd 9 c10 || exit $?; touch "$C/m10" ) 9>>"$C/l10" ) 2>"$C/err"
rc=$?
chk "10: rc 69 with no root (got $rc)" '[ "$rc" = 69 ]'
chk "10: body did not run" '[ ! -e "$C/m10" ]'
chk "10: the line went to stderr" '[ "$(grep -c "name=c10" "$C/err")" = 1 ]'
chk "10: no logs/ dir under the cwd" '[ ! -e "$C/cwd/logs" ]'
chk "10: no /root/harness default in the lib" '! grep -q "/root/harness" "$LIB"'

# ── 11. the real mc loader defines std_lock_fd ──────────────────────────────
chk "11: bin/lib/mc/std-lock.sh resolves to bin/lib/std/lock.sh" \
  '[ "$(readlink -f "$DIR/bin/lib/mc/std-lock.sh")" = "$(readlink -f "$LIB")" ]'
chk "11: bin/lib/mc/load.sh sources std-lock.sh" \
  '[ "$(grep -vE "^[[:space:]]*#" "$DIR/bin/lib/mc/load.sh" | grep -cF "/std-lock.sh\"")" -gt 0 ]'
chk "11: bin/lib/mc-ci-timeout-budget.sh loads the lib when it is absent" \
  '[ "$(grep -vE "^[[:space:]]*#" "$DIR/bin/lib/mc-ci-timeout-budget.sh" | grep -cF "std/lock.sh")" -gt 0 ]'

echo "std-lock.bh-10658: $PASS passed, $FAIL failed"
[ "$FAIL" = 0 ]
