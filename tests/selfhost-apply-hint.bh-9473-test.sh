#!/bin/bash
# tests/selfhost-apply-hint.bh-9473-test.sh — BH-9473 T1: `--apply` is not
# built, so its refusal names where the SETTING rows are written today.
#
#   A1  --config <file> --apply: rc 2, stdout empty, stderr line 1 is the exact
#       BH-4081 C13 line (byte-identical)
#   A2  stderr line 2 names bin/load-project.sh --claude-auth and PROJECT ACCOUNTS
#   A3  nothing is created in the scratch dir; stderr holds no sk-ant-
#
# Run: HARNESS_TEST_SANDBOX=1 bash tests/selfhost-apply-hint.bh-9473-test.sh
set -uo pipefail
. "$(dirname "$0")/lib/scratch.sh" || exit 1
REPO=$(cd "$(dirname "$0")/.." && pwd)
SH="$REPO/bin/selfhost-install.sh"
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); }
bad() { FAIL=$((FAIL+1)); echo "FAIL: $1"; }

mkdir -p "$T/work"
cp "$REPO/env-templates/selfhost.conf.example" "$T/work/full.conf"
before=$(cd "$T/work" && ls -A | sort)

OUT=$(cd "$T/work" && bash "$SH" --config "$T/work/full.conf" --apply 2>"$T/err"); RC=$?
ERR=$(cat "$T/err")
L1=$(sed -n 1p "$T/err"); L2=$(sed -n 2p "$T/err")
NL=$(wc -l < "$T/err" | tr -d ' ')

# A1
[ "$RC" = 2 ] && ok || bad "A1 rc=$RC, want 2"
[ -z "$OUT" ] && ok || bad "A1 stdout not empty: $OUT"
[ "$L1" = 'selfhost-install: --apply is not built yet (BH-4081 slice C0 ships the dry-run); nothing was created' ] \
  && ok || bad "A1 line 1 changed: $L1"
[ "$NL" = 2 ] && ok || bad "A1 want 2 stderr lines, got $NL: $ERR"

# A2
grep -qF 'bin/load-project.sh --claude-auth' <<< "$L2" && ok || bad "A2 line 2 does not name bin/load-project.sh --claude-auth: $L2"
grep -qF 'PROJECT ACCOUNTS' <<< "$L2" && ok || bad "A2 line 2 does not name PROJECT ACCOUNTS: $L2"
grep -qF 'cost_ceiling.<project>' <<< "$L2" && ok || bad "A2 line 2 does not name cost_ceiling.<project>: $L2"

# A3
after=$(cd "$T/work" && ls -A | sort)
[ "$before" = "$after" ] && ok || bad "A3 --apply created files: $after"
grep -q 'sk-ant-' <<< "$ERR" && bad "A3 stderr holds sk-ant-" || ok

# The flag order does not matter: --apply before --config refuses the same way.
OUT=$(bash "$SH" --apply --config "$T/work/full.conf" 2>"$T/err2"); RC=$?
[ "$RC" = 2 ] && [ -z "$OUT" ] && [ "$(sed -n 2p "$T/err2")" = "$L2" ] && ok || bad "A1b --apply first: rc=$RC"

echo "selfhost-apply-hint.bh-9473: $PASS passed, $FAIL failed"
[ "$FAIL" = 0 ]
