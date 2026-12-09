#!/bin/bash
# tests/mc-prequeue-sq-say.bh-11606-test.sh — BH-11606: the quarantine-ticket
# hook _pq_sq_file (bin/lib/mc-prequeue.d/main-red-split.sh) takes its `say`
# from the standard bin/lib/std/log.sh, with LOG pointed at $MC_LOG. The file
# holds no hand definition of STAMP/log/say/die, so the BH-10698 ceiling ratchet
# (tests/std-log-bin-lib.bh-10698-test.sh case d) stays at 4.
#   S1 main-red-split.sh defines no STAMP/log/say/die (the 10698 regex)
#   S2 the hub lib's say line lands in $MC_LOG as "<STAMP> <msg>"; the caller's
#      say does not win
#   S3 MC_LOG unset: rc 0, nothing on the caller's stdout/stderr
#   S4 std/log.sh missing from the root: rc 0, sqh_file is not called
#   S5 the caller's say, LOG and log are unchanged after the call
. "$(dirname "$0")/lib/scratch.sh" || exit 1
REPO="$(cd "$(dirname "$0")/.." && pwd)"
LIB="$REPO/bin/lib/mc-prequeue.d/main-red-split.sh"
pass=0; fail=0
ok()  { pass=$((pass+1)); }
bad() { fail=$((fail+1)); echo "FAIL: $*"; }

# --- S1 -------------------------------------------------------------------------
h='STAMP|log|say|die'
defs=$(grep -nE "(^|[[:space:];&|(])($h)[[:space:]]*\(\)[[:space:]]*\{|(^|[[:space:];&|(])function[[:space:]]+($h)([[:space:]({]|$)" "$LIB" \
  | grep -vE '^[0-9]+:[[:space:]]*#')
[ -z "$defs" ] && ok || bad "S1 main-red-split.sh defines a std helper: $defs"

# mkroot <dir> <with-std:0|1> — a scratch harness root: the real std/log.sh
#   (when asked) and a stub hub lib whose sqh_file says one line and writes a marker.
# scratch-closure-allow: copies only the sourced std/log.sh into a stub root; the code under test is sourced from the checkout, no lane runs
mkroot() {
  mkdir -p "$1/bin/lib/std"
  [ "$2" = 1 ] && cp "$REPO/bin/lib/std/log.sh" "$1/bin/lib/std/log.sh"
  cat > "$1/bin/lib/suite-quarantine-hub.sh" <<'EOS'
sqh_read() { : > "$2"; return 0; }
sqh_file() { : > "$HARNESS/sqh-file-called"; say "suite-quarantine: filed #7 for tests/x.sh"; }
EOS
}

# shellcheck source=bin/lib/mc-prequeue.d/main-red-split.sh
. "$LIB" || { echo "FAIL: cannot source $LIB"; exit 1; }
mc_log() { echo "MC_LOG_CALLED $*" >> "$T/mclog-calls"; }
gh_rest_issue_list() { :; }
_pq_mrs_root() { printf '%s' "$ROOT"; }

# --- S2 + S5 ----------------------------------------------------------------------
ROOT="$T/r2"; mkroot "$ROOT" 1
say() { echo CALLER >> "$T/caller"; }
log() { echo CALLERLOG >> "$T/caller"; }
LOG="$T/caller-log"
say_before=$(declare -f say); log_before=$(declare -f log)
MC_LOG="$T/mc.log" _pq_sq_file own/repo 3; rc=$?
[ "$rc" = 0 ] && ok || bad "S2 rc $rc, want 0"
[ -f "$ROOT/sqh-file-called" ] && ok || bad "S2 sqh_file not called"
n=$(grep -cE '^[0-9]{4}-[0-9]{2}-[0-9]{2} [0-9:]{8}Z suite-quarantine: filed #7 for tests/x.sh$' "$T/mc.log" 2>/dev/null)
[ "$n" = 1 ] && [ "$(wc -l < "$T/mc.log")" = 1 ] && ok || bad "S2 mc.log: $(cat "$T/mc.log" 2>/dev/null)"
[ ! -e "$T/caller" ] && ok || bad "S2 the caller's say/log ran: $(cat "$T/caller")"
[ ! -e "$T/caller-log" ] && ok || bad "S2 the caller's LOG got a line"
[ "$(declare -f say)" = "$say_before" ] && [ "$(declare -f log)" = "$log_before" ] && ok || bad "S5 caller say/log changed"
[ "$LOG" = "$T/caller-log" ] && ok || bad "S5 caller LOG changed: $LOG"

# --- S3 ---------------------------------------------------------------------------
ROOT="$T/r3"; mkroot "$ROOT" 1
unset MC_LOG
mkdir -p "$T/cwd3"
out=$( (cd "$T/cwd3" && _pq_sq_file own/repo 3) 2>&1); rc=$?
[ "$rc" = 0 ] && [ -z "$out" ] && ok || bad "S3 rc $rc out '$out'"
[ -f "$ROOT/sqh-file-called" ] && ok || bad "S3 sqh_file not called"
[ -z "$(ls -A "$T/cwd3")" ] && ok || bad "S3 stray file in cwd: $(ls -A "$T/cwd3")"

# --- S4 ---------------------------------------------------------------------------
ROOT="$T/r4"; mkroot "$ROOT" 0
out=$(MC_LOG="$T/mc4.log" _pq_sq_file own/repo 3 2>&1); rc=$?
[ "$rc" = 0 ] && [ -z "$out" ] && ok || bad "S4 rc $rc out '$out'"
[ ! -e "$ROOT/sqh-file-called" ] && ok || bad "S4 sqh_file ran with no std/log.sh"
[ ! -s "$T/mc4.log" ] && ok || bad "S4 mc4.log got a line"

echo "mc-prequeue-sq-say.bh-11606: $pass passed, $fail failed"
[ "$fail" = 0 ]
