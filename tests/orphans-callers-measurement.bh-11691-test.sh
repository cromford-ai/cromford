#!/bin/bash
# tests/orphans-callers-measurement.bh-11691-test.sh — BH-11691 (C1 of
# BH-10666): every measurement script that `bin/test-impact.sh orphans
# --callers` reported by name (`*-replay`, `*-report`, `*-audit`, `*-study`)
# is decided: deleted with its suite, or marked OPERATOR-TOOL with a reason.
#
#   S1  the REAL report on this checkout: rc 0, no C1-pattern row
#   S2  near misses left for C2/C3 are still reported, until a later slice
#       decides them (deleted, or kept with an OPERATOR-TOOL reason)
#   S3  the six kept scripts carry `# OPERATOR-TOOL: <reason>` and are not rows
#   S4  the three deleted scripts and their suite are gone, and no production
#       file names them
#   S5  bin/onboard-study.sh --help still ends at its "Exit codes" paragraph
#
# Read-only on the checkout. No network, no clock.
# Run from anywhere: HARNESS_TEST_SANDBOX=1 bash tests/orphans-callers-measurement.bh-11691-test.sh
set -uo pipefail
# shellcheck source=tests/lib/scratch.sh
. "$(dirname "$0")/lib/scratch.sh" || exit 1
DIR=$(cd "$(dirname "$0")/.." && pwd)
TI="$DIR/bin/test-impact.sh"
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); echo "  ok   $1"; }
bad() { FAIL=$((FAIL+1)); echo "  FAIL $1"; }
command -v git >/dev/null 2>&1 && command -v python3 >/dev/null 2>&1 \
  || { echo "SKIP: git or python3 missing"; exit 0; }

KEPT="bin/eject-clash-report.sh bin/group-findings-replay.sh bin/onboard-study.sh bin/patch-same-replay.sh bin/pr-owner-close-replay.sh bin/risk-tier-replay.sh"
GONE="bin/always-eject-report.sh bin/data-lane-rereview-report.sh bin/decompose-overlap-report.sh"

# ── S1: the report on the checkout has no C1-pattern row ─────────────────────
REPORT=$(bash "$TI" orphans --callers --root "$DIR" 2>"$T/s1.err"); rc=$?
if [ "$rc" -ne 0 ]; then
  bad "S1: orphans --callers rc $rc (an error is never an empty list): $(head -c 300 "$T/s1.err")"
else
  ok "S1: orphans --callers rc 0"
  hits=$(awk -F'\t' '$1 ~ /-(replay|report|audit|study)\.(sh|py|mjs)$/ {print $1}' <<<"$REPORT")
  [ -z "$hits" ] && ok "S1: no *-replay/-report/-audit/-study row" \
    || bad "S1: undecided measurement script(s): $(tr '\n' ' ' <<<"$hits")"
fi

# ── S2: C1 decided only its own set ──────────────────────────────────────────
for s in bin/mc-ready-latency.sh bin/cost-reprice-backfill.sh; do
  if [ ! -e "$DIR/$s" ]; then ok "S2: $s gone (a later slice decided it)"; continue; fi
  if grep -qxF "$s	no-caller" <<<"$REPORT"; then ok "S2: $s still reported no-caller"
  # TEST-CHANGE (BH-11693): a later slice may also decide the script by keeping
  # it as an operator tool. That is a decision too, so it is not C1 reaching out.
  elif grep -qE '^# OPERATOR-TOOL: .{20,}' < <(head -n 30 "$DIR/$s"); then ok "S2: $s kept as an operator tool with a reason (a later slice decided it)"
  else bad "S2: $s exists but is not reported no-caller and has no OPERATOR-TOOL reason (C1 touched a C2/C3 script?)"; fi
done

# ── S3: the six kept scripts are operator tools with a reason ────────────────
for s in $KEPT; do
  f="$DIR/$s"
  if [ ! -f "$f" ]; then bad "S3: $s missing"; continue; fi
  if grep -qE '^# OPERATOR-TOOL: .{20,}' < <(head -n 30 "$f"); then ok "S3: $s has an OPERATOR-TOOL reason"
  else bad "S3: $s has no '# OPERATOR-TOOL: <reason>' line (20+ chars) in its first 30 lines"; fi
  bash -n "$f" && ok "S3: $s parses" || bad "S3: $s does not parse"
  row=$(awk -F'\t' -v s="$s" '$1 == s' <<<"$REPORT")
  [ -z "$row" ] && ok "S3: $s is not a report row" || bad "S3: $s still reported: $row"
done

# ── S4: the deleted scripts are gone, and nothing in production names them ──
for s in $GONE tests/always-eject-report.bh-3865-test.sh; do
  [ ! -e "$DIR/$s" ] && ok "S4: $s deleted" || bad "S4: $s still exists"
done
for s in $GONE; do
  b=$(basename "$s")
  refs=$(cd "$DIR" && grep -rlF -- "$b" bin catalog config cron fly prompts rules worker mcp .github 2>/dev/null)
  [ -z "$refs" ] && ok "S4: no production file names $b" \
    || bad "S4: $b still named by: $(tr '\n' ' ' <<<"$refs")"
done

# ── S5: onboard-study --help keeps its last header paragraph ────────────────
HELP=$(bash "$DIR/bin/onboard-study.sh" --help 2>&1); rc=$?
[ "$rc" -eq 0 ] && ok "S5: onboard-study --help rc 0" || bad "S5: onboard-study --help rc $rc"
last=$(grep -v '^[[:space:]#]*$' <<<"$HELP" | tail -n 1)
case "$last" in
  *"jq missing"*) ok "S5: help ends at the Exit codes paragraph" ;;
  *) bad "S5: help last line is '$last', not the 'jq missing' line" ;;
esac
grep -q 'OPERATOR-TOOL' <<<"$HELP" && ok "S5: help prints the OPERATOR-TOOL line" \
  || bad "S5: help does not print the OPERATOR-TOOL line"

echo "orphans-callers-measurement (BH-11691): $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
