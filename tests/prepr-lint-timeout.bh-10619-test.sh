#!/bin/bash
# tests/prepr-lint-timeout.bh-10619-test.sh — BH-10619: prepr_scan
# (bin/lib/prepr-gate.sh) runs bin/checks-run.sh and
# bin/test-determinism-lint.sh under a time limit. That limit was a literal
# `timeout 300` no caller could change, so a suite on a loaded 2-vCPU host
# (tests/fixround-closure-lint.bh-5064-test.sh L5) saw determinism-lint end
# rc 124 and prepr_scan return 2. The limit is now the fly-pool knob
# PREPR_LINT_TIMEOUT_S (default 300), read through prepr_lint_timeout.
#
# The fixture is a scratch git repo with stub gates: checks-run and
# determinism-lint each sleep a scripted number of seconds, then exit 0. A 1 s
# knob against a 3 s stub must time out (rc 124); a 30 s knob must not.
# Run from anywhere: tests/prepr-lint-timeout.bh-10619-test.sh (exit 0 = all pass)
set -uo pipefail
. "$(dirname "$0")/lib/scratch.sh" || exit 1
DIR=$(cd "$(dirname "$0")/.." && pwd)
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); }
bad() { FAIL=$((FAIL+1)); echo "FAIL: $1"; }
unset PREPR_LINT_TIMEOUT_S CHECKS_SLEEP DET_SLEEP

LIB="$DIR/bin/lib/prepr-gate.sh"
KNOB="$DIR/catalog/lanes.d/fly-pool.knobs.d/PREPR_LINT_TIMEOUT_S.json"

# The scratch repo: base commit on origin/main, one branch commit over it.
R="$T/repo"
mkdir -p "$R/bin" "$T/lh" "$T/no-harness"
cat > "$R/bin/checks-run.sh" <<'SH'
#!/bin/bash
sleep "${CHECKS_SLEEP:-0}"
exit 0
SH
cat > "$R/bin/test-determinism-lint.sh" <<'SH'
#!/bin/bash
sleep "${DET_SLEEP:-0}"
exit 0
SH
chmod +x "$R/bin/checks-run.sh" "$R/bin/test-determinism-lint.sh"
(
  cd "$R" || exit 1
  git init -q -b main . && git config user.email t@example.invalid && git config user.name t
  echo base > a.txt && git add -A && git commit -qm base
  git update-ref refs/remotes/origin/main HEAD
  git checkout -qb ticket/x && echo change > a.txt && git commit -qam change
) || { echo "FAIL: could not build the scratch repo"; exit 1; }

# scan <out-name> [VAR=val ...] — prepr_scan on the scratch repo; prints its rc.
scan() {
  local o="$T/$1"; shift
  ( cd "$R" && env HARNESS="$T/lh" HARNESS_ROOT_OVERRIDE="$T/no-harness" CI_LOCAL_GATE=0 PROJECT= "$@" \
      bash -c '. "$0" || exit 9; prepr_scan "$1" origin/main "$2"' "$LIB" "$R" "$o" ) >/dev/null 2>&1
  echo $?
}

# T-a: knob 1 s, determinism-lint takes 3 s -> rc 124, scan rc 2 (could-not-run).
rc=$(scan pa PREPR_LINT_TIMEOUT_S=1 DET_SLEEP=3)
[ "$rc" = 2 ] && ok || bad "T-a: prepr_scan rc $rc, want 2 with PREPR_LINT_TIMEOUT_S=1 and a 3 s determinism-lint"
grep -qx 'determinism-lint rc=124' "$T/pa/prepr-scan.txt" 2>/dev/null && ok \
  || bad "T-a: no 'determinism-lint rc=124' in prepr-scan.txt [$(tr '\n' ' ' < "$T/pa/prepr-scan.txt" 2>/dev/null)]"

# T-b: knob 30 s, the same 3 s lint finishes -> rc=0, no timeout line.
rc=$(scan pb PREPR_LINT_TIMEOUT_S=30 DET_SLEEP=3)
grep -qx 'determinism-lint rc=0' "$T/pb/prepr-scan.txt" 2>/dev/null && ok \
  || bad "T-b: no 'determinism-lint rc=0' in prepr-scan.txt (scan rc $rc) [$(tr '\n' ' ' < "$T/pb/prepr-scan.txt" 2>/dev/null)]"
grep -q 'rc=124' "$T/pb/prepr-scan.txt" 2>/dev/null \
  && bad "T-b: a gate timed out under a 30 s knob [$(tr '\n' ' ' < "$T/pb/prepr-scan.txt")]" || ok

# T-c: the same knob bounds checks-run.
rc=$(scan pc PREPR_LINT_TIMEOUT_S=1 CHECKS_SLEEP=3)
grep -qx 'checks-run rc=124' "$T/pc/prepr-scan.txt" 2>/dev/null && ok \
  || bad "T-c: no 'checks-run rc=124' in prepr-scan.txt (scan rc $rc) [$(tr '\n' ' ' < "$T/pc/prepr-scan.txt" 2>/dev/null)]"

# T-d: the decision rule. A whole number >= 1 is used; anything else is 300.
lt() {
  env HARNESS="$T/lh" PROJECT= "$@" bash -c '. "$0" || exit 9; prepr_lint_timeout' "$LIB" 2>/dev/null
}
v=$(env -u PREPR_LINT_TIMEOUT_S HARNESS="$T/lh" PROJECT= bash -c '. "$0" || exit 9; prepr_lint_timeout' "$LIB" 2>/dev/null)
[ "$v" = 300 ] && ok || bad "T-d: unset knob gives '$v', want 300"
for x in 0 abc -5 '' 1.5; do
  v=$(lt PREPR_LINT_TIMEOUT_S="$x")
  [ "$v" = 300 ] && ok || bad "T-d: PREPR_LINT_TIMEOUT_S='$x' gives '$v', want 300"
done
for x in 1 45 600; do
  v=$(lt PREPR_LINT_TIMEOUT_S="$x")
  [ "$v" = "$x" ] && ok || bad "T-d: PREPR_LINT_TIMEOUT_S=$x gives '$v', want $x"
done

# T-e: the knob row exists, default 300, read in prepr-gate.sh.
if [ -r "$KNOB" ]; then
  [ "$(jq -r '.env' "$KNOB")" = PREPR_LINT_TIMEOUT_S ] && ok || bad "T-e: knob fragment env is not PREPR_LINT_TIMEOUT_S"
  [ "$(jq -r '.default' "$KNOB")" = 300 ] && ok || bad "T-e: knob default is $(jq -r '.default' "$KNOB"), want 300"
  [ "$(jq -r '.read_in' "$KNOB")" = bin/lib/prepr-gate.sh ] && ok || bad "T-e: knob read_in is $(jq -r '.read_in' "$KNOB")"
else
  bad "T-e: no knob fragment $KNOB"
fi

# T-f: no literal 300 s limit came back.
n=$(grep -c 'timeout 300' "$LIB")
[ "$n" = 0 ] && ok || bad "T-f: bin/lib/prepr-gate.sh still has $n 'timeout 300' literal(s)"

echo "prepr-lint-timeout: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
