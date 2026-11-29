#!/bin/bash
# tests/repair-suite-guard.bh-10204-test.sh — the fix-round full-suite hook, driven.
#
# BH-10204. bin/repair-suite-guard.py is a PreToolUse Bash hook. In a fix round
# (HARNESS_LANE=fix or HARNESS_REPAIR_ROUND=1) it refuses a full-suite command
# (rc 2, stderr names bin/verify-repair.sh) and allows a command that names test
# files. This suite feeds the REAL hook real PreToolUse payloads, one case per
# row of the plan's Failure modes (1) (H1-H25), plus the knob, crash, custom
# script list and production-path (rules/settings.json) cases.
set -uo pipefail
. "$(dirname "$0")/lib/scratch.sh" || exit 1
DIR=$(cd "$(dirname "$0")/.." && pwd)
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); }
bad() { FAIL=$((FAIL+1)); echo "FAIL: $1"; }

# A scratch harness root with the hook and its registry fragment.
H="$T/rsg-harness"; mkdir -p "$H/bin" "$H/catalog/lanes.d" "$T/rsg-work"
cp "$DIR/bin/repair-suite-guard.py" "$H/bin/repair-suite-guard.py" && chmod +x "$H/bin/repair-suite-guard.py"
cp "$DIR/catalog/lanes.d/_lib.repair-tests.json" "$H/catalog/lanes.d/_lib.repair-tests.json" \
  || bad "setup: catalog/lanes.d/_lib.repair-tests.json missing"
GUARD="$H/bin/repair-suite-guard.py"
ERR="$T/rsg-stderr.txt"

payload() { jq -nc --arg c "$1" --arg d "$T/rsg-work" '{hook_event_name:"PreToolUse",cwd:$d,tool_name:"Bash",tool_input:{command:$c}}'; }

# run <guard> <payload> [VAR=val ...] -> echoes rc; stderr to $ERR.
run() {
  local g="$1" p="$2"; shift 2
  printf '%s' "$p" | timeout 15 env -u HARNESS_LANE -u HARNESS_REPAIR_ROUND -u REPAIR_SELECT \
    -u REPAIR_SUITE_GUARD -u REPAIR_GUARD_FULL_SCRIPTS HARNESS="$H" "$@" "$g" >/dev/null 2>"$ERR"
  echo $?
}

# deny <id> <command> [VAR=val ...]: rc exactly 2, stderr names verify-repair.sh.
deny() {
  local id="$1" c="$2"; shift 2
  local rc; rc=$(run "$GUARD" "$(payload "$c")" "$@")
  if [ "$rc" = 2 ] && grep -q 'verify-repair.sh' "$ERR" && grep -q "\"$H/bin/verify-repair.sh\" --build" "$ERR"; then ok
  else bad "$id DENY expected for [$c] ($*): rc=$rc stderr=$(cat "$ERR")"; fi
}
# allow <id> <command> [VAR=val ...]: rc 0, empty stderr.
allow() {
  local id="$1" c="$2"; shift 2
  local rc; rc=$(run "$GUARD" "$(payload "$c")" "$@")
  if [ "$rc" = 0 ] && [ ! -s "$ERR" ]; then ok
  else bad "$id ALLOW expected for [$c] ($*): rc=$rc stderr=$(cat "$ERR")"; fi
}

FIX=HARNESS_LANE=fix
# --- DENY rows in a fix round ---------------------------------------------------
deny H1  'pnpm test:unit'                        $FIX
deny H2  'npm run build'                         $FIX
deny H3  'npx vitest run'                        $FIX
deny H4  'cd app && npm run build'               $FIX
deny H5  'timeout 900 npm run test:unit'         $FIX
deny H6  'CI=1 npx vitest run --reporter=dot'    $FIX
deny H7  'pnpm -r test'                          $FIX
deny H8  'npx playwright test'                   $FIX
deny H9  'yarn test'                             $FIX
deny H10 'npm t'                                 $FIX
# lead NOTE lr-10287: a test tool named straight after pnpm / yarn (no script).
deny H10b 'pnpm vitest'                          $FIX
deny H10c 'yarn vitest run'                      $FIX
deny H10d 'npm exec -- vitest'                   $FIX
allow H10e 'pnpm vitest run tests/a.test.ts'     $FIX
# The repair-round flag alone turns it on (an execute-lane CI repair round).
deny H11 'npm run build'                         HARNESS_LANE=execute HARNESS_REPAIR_ROUND=1

# --- ALLOW rows in a fix round ---------------------------------------------------
allow H12 'pnpm test:unit tests/a.test.ts'       $FIX
allow H13 'npx vitest run src/x.test.ts'         $FIX
allow H14 'npm test -- tests/a.test.ts'          $FIX
allow H15 'npm run typecheck'                    $FIX
allow H16 'npm run lint'                         $FIX
allow H17 'npm install'                          $FIX
allow H18 'git commit -m "npm run build"'        $FIX
allow H19 'echo npm run build'                   $FIX
allow H20 'grep -rn "npm run build" .'           $FIX
# The heredoc marker is built from parts so the sourcing lint does not read
# this quoted fixture as a real heredoc in the suite.
HD='<''<'
allow H21 "$(printf "cat > rsg-fixture-notes.txt %s'EOF'\nnpm run build\nEOF" "$HD")" $FIX
allow H22 'bash "$HARNESS/bin/verify-repair.sh"' $FIX

# --- not a fix round, or a knob off ----------------------------------------------
allow H23 'npm run build'                        HARNESS_LANE=execute
allow H24 'npm run build'                        $FIX REPAIR_SELECT=0
allow H25 'npm run build'                        $FIX REPAIR_SUITE_GUARD=0
# A knob row set to 1 keeps it on.
deny  H25b 'npm run build'                       $FIX REPAIR_SELECT=1 REPAIR_SUITE_GUARD=1

# --- not a Bash call ---------------------------------------------------------------
rc=$(run "$GUARD" "$(jq -nc '{hook_event_name:"PreToolUse",tool_name:"Read",tool_input:{file_path:"rsg-fixture/package.json",command:"npm run build"}}')" $FIX)
[ "$rc" = 0 ] && [ ! -s "$ERR" ] && ok || bad "H-tool a Read call was not allowed: rc=$rc"

# --- H-crash: a non-JSON payload is rc 0 and one log line ---------------------------
LOG="$H/logs/repair-suite-guard.log"
before=0; [ -f "$LOG" ] && before=$(wc -l < "$LOG")
rc=$(run "$GUARD" 'rsg-fixture-not-json {' $FIX)
after=0; [ -f "$LOG" ] && after=$(wc -l < "$LOG")
[ "$rc" = 0 ] && ok || bad "H-crash non-JSON payload rc=$rc (want 0)"
[ $((after - before)) -eq 1 ] && ok || bad "H-crash want exactly 1 new log line, got $((after - before))"

# --- the full-script list is a knob ---------------------------------------------------
deny  H-knob1 'npm run custom' $FIX REPAIR_GUARD_FULL_SCRIPTS=custom
allow H-knob2 'npm run build'  $FIX REPAIR_GUARD_FULL_SCRIPTS=custom
# With the env unset, the default comes from the registry fragment: a fragment
# whose default is only "rsgfixture" makes `npm run rsgfixture` deny and `npm run
# build` allow. Without the fragment, the code fallback holds `build`.
cp "$H/catalog/lanes.d/_lib.repair-tests.json" "$T/rsg-registry.json"
jq '(.libs[].knobs[] | select(.env == "REPAIR_GUARD_FULL_SCRIPTS") | .default) = "rsgfixture"' \
  "$T/rsg-registry.json" > "$H/catalog/lanes.d/_lib.repair-tests.json"
deny  H-reg1 'npm run rsgfixture' $FIX
allow H-reg2 'npm run build'      $FIX
rm -f "$H/catalog/lanes.d/_lib.repair-tests.json"
deny  H-reg3 'npm run build'      $FIX
cp "$T/rsg-registry.json" "$H/catalog/lanes.d/_lib.repair-tests.json"

# --- production path: the command rules/settings.json registers --------------------
# rules/settings.json is what every box and builder runs. Read the registered
# command, repoint /root/harness at this checkout (what fly/builder-runner.sh
# does when $HARNESS is not /root/harness), and run it. Deleting the entry fails.
REG=$(jq -r '.hooks.PreToolUse[] | select(.matcher == "Bash") | .hooks[] | .command | select(endswith("/bin/repair-suite-guard.py"))' "$DIR/rules/settings.json" 2>/dev/null)
[ "$REG" = /root/harness/bin/repair-suite-guard.py ] && ok || bad "P1 rules/settings.json has no Bash PreToolUse repair-suite-guard entry (got [$REG])"
grep -q '"/root/harness/bin/repair-suite-guard.py" then .command = $cmd' "$DIR/fly/builder-runner.sh" \
  && ok || bad "P2 fly/builder-runner.sh does not repoint the repair-suite-guard command at \$HARNESS"
if [ "$REG" = /root/harness/bin/repair-suite-guard.py ]; then
  # A literal path (test-impact maps a computed $DIR/bin/... to every bin/ file).
  PROD="$DIR/bin/repair-suite-guard.py"
  rc=$(run "$PROD" "$(payload 'npm run build')" $FIX)
  [ "$rc" = 2 ] && ok || bad "P3 the registered hook did not deny npm run build in a fix round: rc=$rc"
  rc=$(run "$PROD" "$(payload 'npm run build')" HARNESS_LANE=review)
  [ "$rc" = 0 ] && ok || bad "P4 the registered hook did not allow npm run build in a review lane: rc=$rc"
else
  bad "P3 no registered command to run"
fi

echo "repair-suite-guard: $PASS pass, $FAIL fail"
[ "$FAIL" -eq 0 ]
