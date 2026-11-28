#!/bin/bash
# tests/lifecycle-backfill-pr-limit.bh-8732-test.sh — BH-8732 lead-review fix:
# bin/lifecycle-backfill.sh reads a bounded PR list per key, and a full list
# moves nothing. `gh pr list --search head:ticket/<key>` is a PREFIX search
# with a default cut of 30, so for ticket/bh-1 the rows of ticket/bh-10..19 can
# fill the answer and hide BH-1's own merged PR. The old script then said
# "abandon: no PR". Fixture mode only; stub `gh` and `curl` exit 97 and fail
# the suite if anything calls them: 0 network. Each case writes its own
# fixture dir under the scratch tree.
#
#   P1  a full raw answer (>= --pr-limit rows) -> keep pr_list_truncated, no
#       would-abandon, pr_truncated=1; one more row of room -> would-close
#   P2  a full answer that holds an open PR of the key -> keep pr_open
#   P3  a queued row with a full answer -> keep owned (no PR read decides)
#   P4  no queue row with a full answer -> keep pr_list_truncated (no triage)
#   P5  the code fallback is 200: 200 prefix rows truncate, 199 do not
#   P6  --pr-limit 0, 1001 and x -> exit 3; 1000 is accepted
#   P7  --apply: a truncated key makes no lifecycle, PR record or queue call
#   P8  the live read passes --limit "$PR_LIMIT", the knob row is read, and
#       the schema fragment seeds lifecycle.backfill.pr_limit = 200
#
# Run: HARNESS_TEST_SANDBOX=1 bash tests/lifecycle-backfill-pr-limit.bh-8732-test.sh   (exit 0 = all pass)
set -uo pipefail
# shellcheck source=tests/lib/scratch.sh
. "$(dirname "$0")/lib/scratch.sh" || exit 1
REPO=$(cd "$(dirname "$0")/.." && pwd)
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); echo "  ok   $1"; }
bad() { FAIL=$((FAIL+1)); echo "  FAIL $1"; }
eq()  { if [ "$2" = "$3" ]; then ok "$1"; else bad "$1: got [$2] want [$3]"; fi; }
has() { if grep -qxF -- "$2" <<<"$3"; then ok "$1"; else bad "$1: no line [$2] in:"; printf '%s\n' "$3" | sed 's/^/        /'; fi; }
command -v jq >/dev/null || { echo "jq missing — skipping"; exit 0; }

SCRIPT_SRC="$REPO/bin/lifecycle-backfill.sh"
SQL_SRC="$REPO/worker/jobs/schema.d/202611020312-bh-8732-lifecycle-pr-close.sql"
[ -f "$SCRIPT_SRC" ] || bad "missing source bin/lifecycle-backfill.sh"
[ -f "$SQL_SRC" ] || bad "missing schema fragment"

H="$T/h"
mkdir -p "$H/prompts" "$H/logs" "$H/env" "$T/stub" || exit 1
: > "$H/env/global.env"
scratch_install_closure bin/lifecycle-backfill.sh "$H" >/dev/null || { bad "closure install failed"; echo "FAILED: $FAIL"; exit 1; }
scratch_install_closure bin/fleet-conf.sh "$H" >/dev/null || { bad "closure install failed"; echo "FAILED: $FAIL"; exit 1; }
cat > "$T/fleet.conf" <<'EOF'
fixture-gh     example-org/fixture-gh     -                          -                    3
EOF
echo 'run-build.sh fixture-gh <issue-number> BH-<issue-number>' > "$H/prompts/fixture-gh.md"

for c in gh curl; do
  printf '#!/bin/bash\necho "%s $*" >> "%s/forbidden"\nexit 97\n' "$c" "$T" > "$T/stub/$c"
  chmod +x "$T/stub/$c"
done
: > "$T/forbidden"

cat > "$T/stubs.sh" <<'SH'
# shellcheck shell=bash
lifecycle_transition() { printf 'lifecycle_transition %s\n' "$*" >> "$LB_CALLS"; printf '{"ok":true}'; return 0; }
job_ledger_put()  { printf 'job_ledger_put %s\n' "$*" >> "$LB_CALLS"; return 0; }
pr_record_put()   { printf 'pr_record_put %s\n' "$*" >> "$LB_CALLS"; printf '{"row":{}}\n'; }
issue_close_shipped() { printf 'issue_close_shipped %s\n' "$*" >> "$LB_CALLS"; printf 'stripped\n'; }
_jobs_req() { printf '_jobs_req %s\n' "$*" >> "$LB_CALLS"; printf '{"queued":{"status":"ready"}}'; return 0; }
SH

NOW=1793606400   # 2026-11-02T08:00:00Z
lb() {
  : > "$T/calls"
  OUT=$(env PATH="$T/stub:$PATH" HARNESS="$H" FLEET_CONF="$T/fleet.conf" REGISTRY_SOURCE=file \
    LIFECYCLE_BACKFILL_NOW="$NOW" LB_CALLS="$T/calls" \
    bash "$H/bin/lifecycle-backfill.sh" "$@" 2>"$T/err")
  RC=$?
}

# mkfix <dir> <issues JSON> <queue rows JSON> <prs JSON> — one fixture dir.
mkfix() {
  mkdir -p "$1" || exit 1
  printf '%s\n' "$2" > "$1/issues.json"
  jq -nc --argjson q "$3" '{queue: $q}' > "$1/queue.json"
  printf '%s\n' "$4" > "$1/prs.json"
  printf '{}\n' > "$1/ledger.json"
}
qrow() { jq -nc --arg k "$1" --arg s "$2" '{project: "fixture-gh", ticket_key: $k, status: $s}'; }
# pr <number> <state> <head> — one gh pr list row.
pr() {
  jq -nc --argjson n "$1" --arg s "$2" --arg h "$3" '{number: $n, state: $s, headRefName: $h,
    mergedAt: (if $s == "MERGED" then "2026-10-30T10:00:00Z" else null end),
    createdAt: "2026-10-29T09:00:00Z", url: "https://github.com/example-org/fixture-gh/pull/\($n)"}'
}

# ============================================================================
# P1 — the bug: three look-alike branches fill a cut of 3, BH-1's merged PR is 4th.
# ============================================================================
F1="$T/f1"
mkfix "$F1" '[{"number": 1, "title": "t"}]' "[$(qrow BH-1 done)]" \
  "[$(pr 110 CLOSED ticket/bh-10),$(pr 111 CLOSED ticket/bh-11),$(pr 112 CLOSED ticket/bh-12),$(pr 101 MERGED ticket/bh-1)]"
lb fixture-gh --fixture "$F1" --pr-limit 3
eq "P1 exit 0" "$RC" 0
has "P1 full answer -> keep pr_list_truncated" "$(printf 'BH-1\tkeep\tpr_list_truncated\t-')" "$OUT"
eq "P1 no would-abandon line" "$(grep -c 'would-abandon' <<<"$OUT")" 0
has "P1 summary counts the truncated keep" \
  "lifecycle-backfill fixture-gh mode=dry-run seen=1 abandon=0 close=0 triage=0 keep=1 refused=0 failed=0 truncated=0 pr_truncated=1" "$OUT"
lb fixture-gh --fixture "$F1" --pr-limit 4
has "P1 raw answer of exactly --pr-limit rows is still truncated" "$(printf 'BH-1\tkeep\tpr_list_truncated\t-')" "$OUT"
lb fixture-gh --fixture "$F1" --pr-limit 5
has "P1 one row of room -> would-close the merged PR" "$(printf 'BH-1\twould-close\tPR #101 merged\t101')" "$OUT"
has "P1 room -> pr_truncated=0" \
  "lifecycle-backfill fixture-gh mode=dry-run seen=1 abandon=0 close=1 triage=0 keep=0 refused=0 failed=0 truncated=0 pr_truncated=0" "$OUT"

# ============================================================================
# P2-P4 — the rows that come before the cut check, and the no-row case.
# ============================================================================
F2="$T/f2"
mkfix "$F2" '[{"number": 2, "title": "t"}, {"number": 3, "title": "t"}, {"number": 4, "title": "t"}]' \
  "[$(qrow BH-2 done),$(qrow BH-3 queued)]" \
  "[$(pr 201 OPEN ticket/bh-2-r2),$(pr 220 CLOSED ticket/bh-20),$(pr 221 CLOSED ticket/bh-21),
    $(pr 330 CLOSED ticket/bh-30),$(pr 331 CLOSED ticket/bh-31),$(pr 332 CLOSED ticket/bh-32),
    $(pr 440 CLOSED ticket/bh-40),$(pr 441 CLOSED ticket/bh-41),$(pr 442 CLOSED ticket/bh-42)]"
lb fixture-gh --fixture "$F2" --pr-limit 3
eq "P2 exit 0" "$RC" 0
has "P2 open PR in a full answer -> keep pr_open" "$(printf 'BH-2\tkeep\tpr_open\t201')" "$OUT"
has "P3 queued row, full answer -> keep owned" "$(printf 'BH-3\tkeep\towned row=queued\t-')" "$OUT"
has "P4 no row, full answer -> keep pr_list_truncated" "$(printf 'BH-4\tkeep\tpr_list_truncated\t-')" "$OUT"
eq "P4 no would-triage line" "$(grep -c 'would-triage' <<<"$OUT")" 0
has "P2-P4 summary" \
  "lifecycle-backfill fixture-gh mode=dry-run seen=3 abandon=0 close=0 triage=0 keep=3 refused=0 failed=0 truncated=0 pr_truncated=1" "$OUT"

# ============================================================================
# P5 — no flag: the code fallback 200 (fixture mode reads no knob row).
# ============================================================================
many() { jq -nc --argjson c "$1" '[range($c) | {number: (5000 + .), state: "CLOSED",
  headRefName: "ticket/bh-5\(.)x", mergedAt: null, createdAt: "2026-10-29T09:00:00Z",
  url: "https://github.com/example-org/fixture-gh/pull/\(5000 + .)"}]'; }
F5="$T/f5"
mkfix "$F5" '[{"number": 5, "title": "t"}]' "[$(qrow BH-5 done)]" "$(many 200)"
lb fixture-gh --fixture "$F5"
has "P5 200 prefix rows, no flag -> keep pr_list_truncated" "$(printf 'BH-5\tkeep\tpr_list_truncated\t-')" "$OUT"
F5b="$T/f5b"
mkfix "$F5b" '[{"number": 5, "title": "t"}]' "[$(qrow BH-5 done)]" "$(many 199)"
lb fixture-gh --fixture "$F5b"
has "P5 199 prefix rows, no flag -> would-abandon no PR" "$(printf 'BH-5\twould-abandon\tno PR\t-')" "$OUT"

# ============================================================================
# P6 — the flag check.
# ============================================================================
for v in 0 1001 x 01; do
  lb fixture-gh --fixture "$F1" --pr-limit "$v"
  eq "P6 --pr-limit $v exits 3" "$RC" 3
done
lb fixture-gh --fixture "$F1" --pr-limit
eq "P6 --pr-limit with no value exits 3" "$RC" 3
lb fixture-gh --fixture "$F1" --pr-limit 1000
eq "P6 --pr-limit 1000 is accepted" "$RC" 0

# ============================================================================
# P7 — --apply moves nothing for a truncated key.
# ============================================================================
OUT=$(env PATH="$T/stub:$PATH" HARNESS="$H" FLEET_CONF="$T/fleet.conf" REGISTRY_SOURCE=file \
  LIFECYCLE_BACKFILL_NOW="$NOW" LB_CALLS="$T/calls" LIFECYCLE_BACKFILL_STUBS="$T/stubs.sh" \
  bash -c ': > "$LB_CALLS"; bash "$HARNESS/bin/lifecycle-backfill.sh" fixture-gh --fixture "$0" --pr-limit 3 --apply' "$F2" 2>"$T/err")
RC=$?
eq "P7 --apply exit 0" "$RC" 0
eq "P7 no call for the truncated, open and owned keys" "$(grep -c . "$T/calls")" 0
has "P7 --apply summary" \
  "lifecycle-backfill fixture-gh mode=apply seen=3 abandon=0 close=0 triage=0 keep=3 refused=0 failed=0 truncated=0 pr_truncated=1" "$OUT"

# ============================================================================
# P8 — the live path and the knob row (source pins: the live read needs gh).
# ============================================================================
grep -qF -- '--search "head:ticket/${key,,}" --limit "$PR_LIMIT"' "$SCRIPT_SRC" \
  && ok "P8 the live gh pr list passes --limit \"\$PR_LIMIT\"" || bad "P8 the live gh pr list has no --limit \"\$PR_LIMIT\""
grep -qF 'setting_get lifecycle.backfill.pr_limit' "$SCRIPT_SRC" \
  && ok "P8 the knob row is read" || bad "P8 no setting_get lifecycle.backfill.pr_limit"
grep -qE "^ *\('lifecycle\.backfill\.pr_limit','200'," "$SQL_SRC" \
  && ok "P8 the schema fragment seeds pr_limit = 200" || bad "P8 no lifecycle.backfill.pr_limit seed row of 200"

eq "gh and curl were never called" "$(grep -c . "$T/forbidden")" 0

echo
echo "passed: $PASS  failed: $FAIL"
[ "$FAIL" -eq 0 ]
