#!/bin/bash
# tests/hosted-board-seams.bh-8918-test.sh — BH-8918: the hosted Board API's
# sources, and the seams of wave 1 that later waves of BH-7913 filled.
#   S1 every source parses (node --check, bash -n, jq)
#   S2 each filled route file exports a non-empty `routes` list and has exactly
#      one test/route-table.d fragment
#   S3 the mirror screen parts: board/intake.js exports the four components, and
#      the board, its list and the ticket page each use theirs
#   S4 the board-intake lane: registered, gated, scheduled by one cron line; its
#      script answers its usage (rc 2) with no argument, and exits 0 silently
#      under its lane-off flag
#   S5 the jobs-client verb prints its usage, rc 2, on no subcommand
#
# TEST-CHANGE (BH-8922): wave 5 filled the last three seams, so S2, S3 and S4
# no longer pin them empty. S2 and S3 check what fills them, S4 the schedule.
# The lane-off check of S4 did not change.
#
# TEST-CHANGE (BH-8920): wave 3 fills the members seams. The route file
# hosted-board-members.js and the screen board/members.js move from
# ROUTE_SEAMS/UI_SEAMS to JS_SOURCES: S1 still parses them, and S2/S3 keep
# every check on the seams that were still empty then.
#
# Run from anywhere: HARNESS_TEST_SANDBOX=1 bash tests/hosted-board-seams.bh-8918-test.sh
set -uo pipefail
. "$(dirname "$0")/lib/scratch.sh" || exit 1
REPO=$(cd "$(dirname "$0")/.." && pwd)
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); }
bad() { FAIL=$((FAIL+1)); echo "FAIL: $1"; }
command -v node >/dev/null 2>&1 && command -v jq >/dev/null 2>&1 || { echo "SKIP: node or jq missing"; exit 0; }

JS_SOURCES=(
  "$REPO/worker/jobs/src/lib/hosted-board.js"
  "$REPO/worker/jobs/src/routes/hosted-board.js"
  "$REPO/worker/jobs/src/routes/hosted-board-admin.js"
  "$REPO/worker/jobs/src/routes/retention.d/bh-8918-hosted-board.js"
  "$REPO/worker/jobs/test/lib/d1-tx.bh-8918.js"
  "$REPO/tests/lib/hosted-board-worker.bh-8918.mjs"
  "$REPO/worker/jobs/src/routes/hosted-board-members.js"
  "$REPO/console-ui/src/screens/board/members.js"
)
ROUTE_FILES=(
  "$REPO/worker/jobs/src/routes/hosted-board-intake.js"
  "$REPO/worker/jobs/src/routes/hosted-board-webhooks.js"
)
UI_SOURCES=(
  "$REPO/console-ui/src/screens/Board.js"
  "$REPO/console-ui/src/screens/board/list-view.js"
  "$REPO/console-ui/src/screens/board/ticket-actions.js"
  "$REPO/console-ui/src/screens/board/intake.js"
)
SH_SOURCES=(
  "$REPO/bin/hosted-board-intake.sh"
  "$REPO/bin/jobs-client.d/bh-8918-hosted-board-token.sh"
  "$REPO/bin/lib/board-conformance/origin.sh"
)
LANE="$REPO/catalog/lanes.d/board-intake.json"

# S1
for f in "${JS_SOURCES[@]}" "${ROUTE_FILES[@]}" "${UI_SOURCES[@]}"; do
  [ -f "$f" ] || { bad "S1 missing $f"; continue; }
  node --check "$f" 2>"$T/err" && ok || bad "S1 node --check $f: $(cat "$T/err")"
done
for f in "${SH_SOURCES[@]}"; do
  [ -f "$f" ] || { bad "S1 missing $f"; continue; }
  bash -n "$f" 2>"$T/err" && ok || bad "S1 bash -n $f: $(cat "$T/err")"
done
python3 -c 'import ast,sys; ast.parse(open(sys.argv[1]).read())' "$REPO/bin/name-guard.py" && ok || bad "S1 bin/name-guard.py does not parse"
jq -e '.id == "board-intake"' "$LANE" >/dev/null && ok || bad "S1 $LANE is not the board-intake lane"

# S2
for f in "${ROUTE_FILES[@]}"; do
  fam=$(basename "$f" .js)
  n=$(node --input-type=module -e "const m = await import('file://$f'); process.stdout.write(String(Array.isArray(m.routes) ? m.routes.length : -1));" 2>"$T/err")
  frag=$(shopt -s globstar dotglob nullglob; for p in "$REPO"/worker/jobs/test/route-table.d/**/*-"$fam".txt; do printf '%s\n' "$p"; done | wc -l)
  case "$n" in ''|*[!0-9]*) bad "S2 $fam: routes is not a list (got [$n] $(cat "$T/err"))" ;;
    *) [ "$n" -gt 0 ] && ok || bad "S2 $fam: its wave filled this seam, but routes is empty" ;; esac
  [ "$frag" -eq 1 ] && ok || bad "S2 $fam: expected 1 route-table fragment, got $frag"
done

# S3
INTAKE_UI="$REPO/console-ui/src/screens/board/intake.js"
if [ -d "$REPO/console-ui/node_modules/preact" ]; then
  for c in SourceBadge MirrorBanner AdoptAction WriteStatus; do
    got=$(node --input-type=module -e "const m = await import('file://$INTAKE_UI'); process.stdout.write(typeof m['$c']);" 2>"$T/err")
    [ "$got" = function ] && ok || bad "S3 board/intake.js: $c is [$got], not a component $(cat "$T/err")"
  done
else
  echo "SKIP: S3 exports: console-ui/node_modules has no preact (the console job runs console-ui/tests/board-intake.bh-8922.test.js)"
fi
# <file>:<component>: imported from board/intake.js and rendered (`<${Name}`).
for u in Board.js:MirrorBanner Board.js:AdoptAction board/list-view.js:SourceBadge board/ticket-actions.js:WriteStatus; do
  f="$REPO/console-ui/src/screens/${u%%:*}"; c=${u#*:}
  grep -qE "^import \{[^}]*\b$c\b[^}]*\} from '\./(board/)?intake\.js'" "$f" && grep -qF "<\${$c}" "$f" \
    && ok || bad "S3 ${u%%:*} does not import and render $c"
done

# S4
jq -e '.wired == true and .scope == "box" and .switch.name == "lane-off-board-intake" and .script == "bin/hosted-board-intake.sh" and .cadence == "*/10 * * * *"' "$LANE" >/dev/null \
  && ok || bad "S4 the lane fragment is not the gated board-intake lane of every box, each 10 minutes"
# cron/lanes only: the rendered crontabs of cron/ hold the same line again.
CRON=$(shopt -s dotglob nullglob; for p in "$REPO"/cron/lanes/*; do [ -f "$p" ] && grep -hE '^[^#].*hosted-board-intake\.sh' "$p"; done)
[ "$CRON" = '*/10 * * * * /root/harness/bin/hosted-board-intake.sh --box >/dev/null 2>&1' ] && ok || bad "S4 the cron line of board-intake: got [$CRON]"
[ -x "$REPO/bin/hosted-board-intake.sh" ] && ok || bad "S4 bin/hosted-board-intake.sh is not executable"
H="$T/h"; mkdir -p "$H/flags" "$H/logs" "$H/state" "$H/catalog"
( cd "$REPO" && scratch_install_closure bin/hosted-board-intake.sh "$H" ) >/dev/null || bad "S4 cannot install the lane closure"
OUT=$(env -i PATH="$PATH" HOME="$T" HARNESS="$H" bash "$H/bin/hosted-board-intake.sh" 2>&1); RC=$?
[ "$RC" -eq 2 ] && [ "$OUT" = "usage: hosted-board-intake.sh --box | <project>" ] && ok || bad "S4 lane on, no argument: rc $RC, out [$OUT]"
: > "$H/flags/lane-off-board-intake"
OUT=$(env -i PATH="$PATH" HOME="$T" HARNESS="$H" bash "$H/bin/hosted-board-intake.sh" 2>/dev/null); RC=$?
[ "$RC" -eq 0 ] && [ -z "$OUT" ] && ok || bad "S4 lane off: rc $RC, out [$OUT] (the gate must exit before the body)"

# S5
OUT=$(bash -c '. "$1"; jc_verb_hosted_board_token' _ "$REPO/bin/jobs-client.d/bh-8918-hosted-board-token.sh" 2>&1); RC=$?
[ "$RC" -eq 2 ] && case "$OUT" in usage:*) true ;; *) false ;; esac && ok || bad "S5 no subcommand: rc $RC, out [$OUT]"

echo "hosted-board-seams.bh-8918: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ] || { echo FAIL; exit 1; }
echo PASS
