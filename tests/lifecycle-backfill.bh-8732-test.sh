#!/bin/bash
# tests/lifecycle-backfill.bh-8732-test.sh — BH-8732 (lifecycle 2/6): the
# per-project backfill bin/lifecycle-backfill.sh, driven in fixture mode on
# tests/fixtures/lifecycle-backfill/bh-8732/. Stub `gh` and `curl` on PATH exit
# 97 and fail the suite if anything calls them: 0 network.
#
#   B1  dry-run: would-abandon for exactly BH-8533 BH-8473 BH-8417 BH-8217
#       BH-7941 BH-7876, each with its closed PR; keep for an open PR, a queued
#       row and a train-landed member; would-close for a merged PR; would-triage
#       for a key with no row; would-abandon "no PR" for a done row whose only
#       look-alike PR is ticket/bh-87320 (prefix near miss). Summary counts.
#   B2  --apply with a stub jobs client (LIFECYCLE_BACKFILL_STUBS): the exact
#       call list and order; a failed issue close -> no `closed` move, failed=1;
#       a 409 -> refused=1 and the run goes on; an unreadable input -> exit 1
#       and 0 calls; --apply --fixture with no stub file -> exit 3.
#   B3  one AUDIT line per run, in both modes; job_ledger_put never called in
#       fixture mode.
#   B4  a non-GitHub board -> skip + AUDIT skipped; --limit 0, a bad flag and
#       no project -> exit 3; exactly --limit issues -> truncated=1.
#
# Run: HARNESS_TEST_SANDBOX=1 bash tests/lifecycle-backfill.bh-8732-test.sh   (exit 0 = all pass)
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
FIX_SRC="$REPO/tests/fixtures/lifecycle-backfill/bh-8732"
[ -f "$SCRIPT_SRC" ] || bad "missing source bin/lifecycle-backfill.sh"
[ -f "$FIX_SRC/issues.json" ] || bad "missing fixture issues.json"

# A scratch harness: the script's closure, fleet-conf.sh, a fleet.conf with one
# GitHub-issues project and one in-app project, and their prompts (the key prefix).
H="$T/h"
mkdir -p "$H/prompts" "$H/logs" "$H/env" "$T/stub" || exit 1
: > "$H/env/global.env"
scratch_install_closure bin/lifecycle-backfill.sh "$H" >/dev/null || { bad "closure install failed"; echo "FAILED: $FAIL"; exit 1; }
scratch_install_closure bin/fleet-conf.sh "$H" >/dev/null || { bad "closure install failed"; echo "FAILED: $FAIL"; exit 1; }
cat > "$T/fleet.conf" <<'EOF'
fixture-gh     example-org/fixture-gh     -                          -                    3
fixture-inapp  example-org/fixture-inapp  https://app.example.test   /api/feature-board   4
EOF
echo 'run-build.sh fixture-gh <issue-number> BH-<issue-number>' > "$H/prompts/fixture-gh.md"
echo 'run-build.sh fixture-inapp <issue-number> FI-<issue-number>' > "$H/prompts/fixture-inapp.md"
FIX="$T/fix"
mkdir -p "$FIX" && cp "$FIX_SRC"/*.json "$FIX/" || exit 1

# gh and curl must never run: each call is recorded and answers 97.
for c in gh curl; do
  printf '#!/bin/bash\necho "%s $*" >> "%s/forbidden"\nexit 97\n' "$c" "$T" > "$T/stub/$c"
  chmod +x "$T/stub/$c"
done
: > "$T/forbidden"

# The stub jobs client B2 loads through LIFECYCLE_BACKFILL_STUBS. Every call is
# one line in $LB_CALLS.
cat > "$T/stubs.sh" <<'SH'
# shellcheck shell=bash
lifecycle_transition() {
  printf 'lifecycle_transition %s\n' "$*" >> "$LB_CALLS"
  if [ "$2" = "${STUB_REFUSE_KEY:-}" ]; then
    printf '{"error":"illegal_transition","current":"merged"}'; return 9
  fi
  printf '{"ok":true}'; return 0
}
job_ledger_put()  { printf 'job_ledger_put %s\n' "$*" >> "$LB_CALLS"; return 0; }
pr_record_put()   { printf 'pr_record_put %s\n' "$*" >> "$LB_CALLS"; printf '{"row":{},"applied":["state"],"stale":[]}\n'; }
issue_close_shipped() {
  printf 'issue_close_shipped %s\n' "$*" >> "$LB_CALLS"
  [ "${STUB_CLOSE_FAIL:-0}" = 1 ] && { printf 'close-failed\n'; return 1; }
  printf 'stripped\n'
}
_jobs_req() { printf '_jobs_req %s\n' "$*" >> "$LB_CALLS"; printf '{"queued":{"status":"ready"}}'; return 0; }
SH

NOW=1793606400   # 2026-11-02T08:00:00Z
STAMP=2026-11-02T08:00:00Z
# lb <args...> — run the script; stdout in $OUT, rc in $RC.
lb() {
  : > "$T/calls"
  OUT=$(env PATH="$T/stub:$PATH" HARNESS="$H" FLEET_CONF="$T/fleet.conf" REGISTRY_SOURCE=file \
    LIFECYCLE_BACKFILL_NOW="$NOW" LB_CALLS="$T/calls" \
    bash "$H/bin/lifecycle-backfill.sh" "$@" 2>"$T/err")
  RC=$?
}
lines_with() { grep -cF -- "$1" <<<"$OUT"; }

# ============================================================================
# B1 — dry-run on the fixture.
# ============================================================================
lb fixture-gh --fixture "$FIX"
eq "B1 exit 0" "$RC" 0
for kv in BH-8533:8601 BH-8473:8480 BH-8417:8431 BH-8217:8230 BH-7941:7950 BH-7876:7890; do
  k=${kv%%:*} n=${kv#*:}
  has "B1 $k would-abandon with closed PR $n" "$(printf '%s\twould-abandon\tPR #%s closed unmerged\t%s' "$k" "$n" "$n")" "$OUT"
done
eq "B1 exactly six closed-PR abandons" \
  "$(awk -F'\t' '$2=="would-abandon" && $4!="-" {print $1}' <<<"$OUT" | sort | tr '\n' ' ')" \
  "BH-7876 BH-7941 BH-8217 BH-8417 BH-8473 BH-8533 "
has "B1 open PR -> keep pr_open" "$(printf 'BH-8300\tkeep\tpr_open\t8310')" "$OUT"
has "B1 queued row -> keep owned" "$(printf 'BH-8301\tkeep\towned row=queued\t-')" "$OUT"
has "B1 train-landed member -> keep merged_via_train" \
  "$(printf 'BH-8302\tkeep\tmerged_via_train merged_via=batch:1111111111111111111111111111111111111111\t8320')" "$OUT"
has "B1 merged newest PR -> would-close" "$(printf 'BH-8303\twould-close\tPR #8330 merged\t8330')" "$OUT"
has "B1 no row -> would-triage" "$(printf 'BH-8304\twould-triage\tno queue row\t-')" "$OUT"
has "B1 done row, only ticket/bh-87320 -> would-abandon no PR" "$(printf 'BH-8732\twould-abandon\tno PR\t-')" "$OUT"
eq "B1 the near-miss PR 8740 is on no line" "$(lines_with 8740)" 0
SUM="lifecycle-backfill fixture-gh mode=dry-run seen=12 abandon=7 close=1 triage=1 keep=3 refused=0 failed=0 truncated=0 pr_truncated=0"
has "B1 summary line" "$SUM" "$OUT"
eq "B1 one line per issue + summary + audit" "$(grep -c . <<<"$OUT")" 14

# ============================================================================
# B3 — the audit line, dry-run.
# ============================================================================
has "B3 dry-run AUDIT line" "AUDIT lifecycle_backfill fixture-gh $STAMP dry-run $SUM" "$OUT"
eq "B3 dry-run: one AUDIT line" "$(grep -c '^AUDIT ' <<<"$OUT")" 1

# ============================================================================
# B2 — apply with the stub jobs client.
# ============================================================================
U=https://github.com/example-org/fixture-gh/pull
CALLS_OK="lifecycle_transition fixture-gh BH-8533 abandoned reconcile backfill: PR #8601 closed unmerged 8601
lifecycle_transition fixture-gh BH-8473 abandoned reconcile backfill: PR #8480 closed unmerged 8480
lifecycle_transition fixture-gh BH-8417 abandoned reconcile backfill: PR #8431 closed unmerged 8431
lifecycle_transition fixture-gh BH-8217 abandoned reconcile backfill: PR #8230 closed unmerged 8230
lifecycle_transition fixture-gh BH-7941 abandoned reconcile backfill: PR #7950 closed unmerged 7950
lifecycle_transition fixture-gh BH-7876 abandoned reconcile backfill: PR #7890 closed unmerged 7890
pr_record_put example-org/fixture-gh 8330 github {\"state\":\"merged\",\"head_ref\":\"ticket/bh-8303-r2\",\"merged_at\":\"2026-10-26T14:00:00Z\"}
issue_close_shipped example-org/fixture-gh 8303 Merged in $U/8330. The lifecycle backfill closed this issue. $H $U/8330
lifecycle_transition fixture-gh BH-8303 closed reconcile backfill: PR #8330 merged 8330
_jobs_req POST /api/queue {\"project\":\"fixture-gh\",\"key\":\"BH-8304\",\"status\":\"ready\"}
lifecycle_transition fixture-gh BH-8304 triaged reconcile backfill: no queue row
lifecycle_transition fixture-gh BH-8732 abandoned reconcile backfill: no PR"
export LIFECYCLE_BACKFILL_STUBS="$T/stubs.sh"
lb fixture-gh --fixture "$FIX" --apply
eq "B2 exit 0" "$RC" 0
eq "B2 the exact call list and order" "$(cat "$T/calls")" "$CALLS_OK"
SUMA="lifecycle-backfill fixture-gh mode=apply seen=12 abandon=7 close=1 triage=1 keep=3 refused=0 failed=0 truncated=0 pr_truncated=0"
has "B2 apply summary" "$SUMA" "$OUT"
has "B2 an applied line has no would-" "$(printf 'BH-8303\tclose\tPR #8330 merged\t8330')" "$OUT"
eq "B2 no would- line in apply mode" "$(lines_with would-)" 0
has "B3 apply AUDIT line" "AUDIT lifecycle_backfill fixture-gh $STAMP applied $SUMA" "$OUT"
eq "B3 apply: one AUDIT line" "$(grep -c '^AUDIT ' <<<"$OUT")" 1
eq "B3 fixture mode never calls job_ledger_put" "$(grep -c '^job_ledger_put' "$T/calls")" 0

# A failed issue close: no `closed` move, failed=1, the run goes on to BH-8304.
STUB_CLOSE_FAIL=1 lb fixture-gh --fixture "$FIX" --apply
eq "B2 close-fail exit 0" "$RC" 0
CALLS_CF=$(grep -vxF "lifecycle_transition fixture-gh BH-8303 closed reconcile backfill: PR #8330 merged 8330" <<<"$CALLS_OK")
eq "B2 close-fail: the same calls minus the closed move" "$(cat "$T/calls")" "$CALLS_CF"
has "B2 close-fail summary" \
  "lifecycle-backfill fixture-gh mode=apply seen=12 abandon=7 close=0 triage=1 keep=3 refused=0 failed=1 truncated=0 pr_truncated=0" "$OUT"
eq "B2 close-fail: BH-8303 line says failed" "$(awk -F'\t' '$1=="BH-8303" {print $2}' <<<"$OUT")" failed

# A 409 on one move: refused with error and current, the run goes on.
STUB_REFUSE_KEY=BH-8533 lb fixture-gh --fixture "$FIX" --apply
eq "B2 refused exit 0" "$RC" 0
eq "B2 refused: every call still made" "$(cat "$T/calls")" "$CALLS_OK"
has "B2 refused line" "$(printf 'BH-8533\trefused\tillegal_transition current=merged\t8601')" "$OUT"
has "B2 refused summary" \
  "lifecycle-backfill fixture-gh mode=apply seen=12 abandon=6 close=1 triage=1 keep=3 refused=1 failed=0 truncated=0 pr_truncated=0" "$OUT"

# An unreadable input: exit 1, nothing written, no audit.
BADFIX="$T/badfix"
mkdir -p "$BADFIX" && cp "$FIX"/*.json "$BADFIX/" && echo '[{"number":' > "$BADFIX/prs.json"
lb fixture-gh --fixture "$BADFIX" --apply
eq "B2 bad input exit 1" "$RC" 1
eq "B2 bad input: 0 calls" "$(grep -c . "$T/calls")" 0
eq "B2 bad input: no AUDIT line" "$(grep -c '^AUDIT ' <<<"$OUT")" 0
rm -f "$BADFIX/prs.json"
lb fixture-gh --fixture "$BADFIX"
eq "B2 missing input file exit 1" "$RC" 1

unset LIFECYCLE_BACKFILL_STUBS
lb fixture-gh --fixture "$FIX" --apply
eq "B2 --apply --fixture with no stub file exits 3" "$RC" 3
eq "B2 ... and calls nothing" "$(grep -c . "$T/calls")" 0

# ============================================================================
# B4 — boards, arguments, truncation.
# ============================================================================
lb fixture-inapp --fixture "$FIX"
eq "B4 in-app board exit 0" "$RC" 0
has "B4 in-app board skip line" "skip fixture-inapp: not a GitHub-issues board" "$OUT"
has "B4 in-app board AUDIT skipped" \
  "AUDIT lifecycle_backfill fixture-inapp $STAMP skipped skip fixture-inapp: not a GitHub-issues board" "$OUT"
lb fixture-gh --fixture "$FIX" --limit 0;   eq "B4 --limit 0 exits 3" "$RC" 3
lb fixture-gh --fixture "$FIX" --limit x1;  eq "B4 --limit x1 exits 3" "$RC" 3
lb fixture-gh --fixture "$FIX" --bogus;     eq "B4 unknown flag exits 3" "$RC" 3
lb --fixture "$FIX";                        eq "B4 no project exits 3" "$RC" 3
lb fixture-gh other-gh --fixture "$FIX";    eq "B4 two projects exits 3" "$RC" 3
lb fixture-gh --fixture "$FIX" --limit 12
eq "B4 exactly --limit issues exit 0" "$RC" 0
has "B4 exactly --limit issues -> truncated=1" \
  "lifecycle-backfill fixture-gh mode=dry-run seen=12 abandon=7 close=1 triage=1 keep=3 refused=0 failed=0 truncated=1 pr_truncated=0" "$OUT"
lb fixture-gh --fixture "$FIX" --limit 13
has "B4 one under --limit -> truncated=0" \
  "lifecycle-backfill fixture-gh mode=dry-run seen=12 abandon=7 close=1 triage=1 keep=3 refused=0 failed=0 truncated=0 pr_truncated=0" "$OUT"
lb fixture-gh --fixture "$FIX" --limit 3
has "B4 --limit 3 reads 3 issues, truncated" \
  "lifecycle-backfill fixture-gh mode=dry-run seen=3 abandon=3 close=0 triage=0 keep=0 refused=0 failed=0 truncated=1 pr_truncated=0" "$OUT"

# 0 network over the whole suite.
eq "gh and curl were never called" "$(grep -c . "$T/forbidden")" 0

echo
echo "passed: $PASS  failed: $FAIL"
[ "$FAIL" -eq 0 ]
