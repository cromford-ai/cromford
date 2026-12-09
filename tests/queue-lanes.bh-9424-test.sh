#!/bin/bash
# tests/queue-lanes.bh-9424-test.sh — BH-9424 slice C0: measure the merge
# queue's impact lanes before the flip.
#
#   S1-S3  the real qp_enqueue_step (bin/lib/queue-partition.sh) logs one
#          PARTITION-SCOPES line with the scope names for a scoped PR, none for
#          a serial PR, and leaves the PARTITION decision line byte for byte
#   L1-L3  the real bin/ci-batch-ledger.sh logs one `batch run=` line per
#          recorded run (wall_s = completed - started), none on a failed PUT,
#          none on --dry-run
#   R1-R10 the real bin/queue-lanes-report.sh on the fixture logs in
#          tests/fixtures/queue-lanes.bh-9424/ and on the logs S1 and L1 wrote
#   A1-A2  an unmapped path and risk_tier high upload the all_scopes barrier
#
# No vendor: gh is a stub on PATH (L), the PR read is a shell stub (S), the
# report reads files only. Every case writes under its own $T dir.
#
# Run from anywhere: HARNESS_TEST_SANDBOX=1 bash tests/queue-lanes.bh-9424-test.sh
set -uo pipefail
. "$(dirname "$0")/lib/scratch.sh" || exit 1
DIR=$(cd "$(dirname "$0")/.." && pwd)
# TEST-CHANGE (direct lane scopes, 2026-12-05): this suite pins the impact-mode scopes (a scope is a suite);
# the default is now QP_SCOPE_MODE=direct, tested in tests/queue-lanes-direct.bh-11464-test.sh.
export QP_SCOPE_MODE=impact
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); }
bad() { FAIL=$((FAIL+1)); echo "FAIL: $1"; }
command -v jq >/dev/null || { echo "jq missing — skipping"; exit 0; }

QP_LIB="$DIR/bin/lib/queue-partition.sh"
REPORT="$DIR/bin/queue-lanes-report.sh"
FX="$DIR/tests/fixtures/queue-lanes.bh-9424"
SLUG=example-org/cromford
TAB=$'\t'

# ============================================================================
# The fixture harness root: its own bin/test-impact.sh, a hand-written map and
# the cromford conf, so the lane each PR takes is exactly what a case says.
# ============================================================================
H="$T/h"; mkdir -p "$H/bin" "$H/tests" "$H/config/mergify/repos" "$H/logs" "$T/tmp"
cp "$DIR/bin/test-impact.sh" "$H/bin/test-impact.sh"
scratch_install_closure bin/test-impact.sh "$H" >/dev/null
MAP="$T/map"
{
  printf 'tests/always-test.sh\t*\n'
  printf 'tests/a-test.sh\tbin/a.sh\n'
  printf 'tests/b-test.sh\tbin/b.sh\n'
  printf 'tests/mergify-test.sh\t.mergify.yml\n'
} | LC_ALL=C sort > "$MAP"
for s in always a b mergify; do printf '#!/bin/bash\n:\n' > "$H/tests/$s-test.sh"; done
for f in a b; do printf '#!/bin/bash\n:\n' > "$H/bin/$f.sh"; done
touch "$H/.mergify.yml"
sed 's/^queue_mode=.*/queue_mode=serial/' "$DIR/config/mergify/repos/cromford.conf" > "$H/config/mergify/repos/cromford.conf"

# step <log> <pr> <head> <changed-file>... — the real qp_enqueue_step in mode
# shadow. mc_log writes a fixed stamp so the report's window is deterministic.
step() { local log="$1" num="$2" head="$3"; shift 3
  printf '%s\n' "$@" > "$T/files.$num"
  ( export HARNESS="$H" TMPDIR="$T/tmp" QP_MAP="$MAP"; unset H
    . "$QP_LIB"
    mc_log() { echo "2026-11-02 10:00:00Z $*" >> "$log"; }
    setting_get() { [ "$1" = queue_partition.mode ] && { printf shadow; return 0; }; return 2; }
    gh_rest_var() { printf -v "$1" '%s' '{"title":"BH-1: a change","head":{"ref":"ticket/bh-1"},"labels":[]}'; }
    mc_pr_files() { cat "$T/files.$num"; }
    qp_enqueue_step "$SLUG" "$num" "$head" ) 2>"$T/step.err"
}
HEAD41=4141414141414141414141414141414141414141
HEAD42=4242424242424242424242424242424242424242
HEAD43=4343434343434343434343434343434343434343

# ── S1: a scoped PR logs its scope names ────────────────────────────────────
L41="$T/s41.log"; : > "$L41"
step "$L41" 41 "$HEAD41" bin/a.sh; RC=$?
[ "$RC" = 0 ] && ok || bad "S1 qp_enqueue_step rc 0 (rc $RC, err $(cat "$T/step.err"))"
NAMES=$(grep "PARTITION-SCOPES " "$L41")
[ "$NAMES" = "2026-11-02 10:00:00Z PARTITION-SCOPES $SLUG#41@${HEAD41:0:12} tests_a-test.sh" ] && ok \
  || bad "S1 a scoped PR logs PARTITION-SCOPES with the scope names: $(cat "$L41")"
printf 'lane=scoped\ntests/a-test.sh\n' > "$T/s1.impact"
WANT=$( ( . "$QP_LIB"; qp_scopes_json "$T/s1.impact" ) | jq -r '.scopes | join(",")')
[ "${NAMES##* }" = "$WANT" ] && ok || bad "S1 the logged names equal qp_scopes_json's .scopes ($WANT): $NAMES"
# a second scoped PR with a disjoint scope, for the R6 round trip
L42="$T/s42.log"; : > "$L42"
step "$L42" 42 "$HEAD42" bin/b.sh
grep -qx "2026-11-02 10:00:00Z PARTITION-SCOPES $SLUG#42@${HEAD42:0:12} tests_b-test.sh" "$L42" && ok \
  || bad "S1 PR 42 logs its own scope: $(cat "$L42")"

# ── S2: a serial PR logs the decision and no names line ─────────────────────
L43="$T/s43.log"; : > "$L43"
step "$L43" 43 "$HEAD43" .mergify.yml
grep -q "PARTITION $SLUG#43@${HEAD43:0:12} lane=serial scopes=0 reason=serial path (.mergify.yml)" "$L43" && ok \
  || bad "S2 the serial decision line is logged: $(cat "$L43")"
grep -q 'PARTITION-SCOPES' "$L43" && bad "S2 a serial PR logs no PARTITION-SCOPES line: $(cat "$L43")" || ok

# ── S3: the existing decision line is unchanged byte for byte ───────────────
grep -c '' "$L41" | grep -qx 2 && ok || bad "S3 a shadow scoped enqueue logs exactly 2 lines: $(cat "$L41")"
[ "$(head -1 "$L41")" = "2026-11-02 10:00:00Z PARTITION $SLUG#41@${HEAD41:0:12} lane=scoped scopes=1 reason=1 impact suite(s)" ] && ok \
  || bad "S3 the PARTITION decision line is byte-identical to its pre-change form: $(head -1 "$L41")"
[ "$(sed -n 2p "$L41" | cut -d' ' -f3)" = PARTITION-SCOPES ] && ok || bad "S3 the names line comes after the decision line: $(cat "$L41")"

# ============================================================================
# L. bin/ci-batch-ledger.sh — the same stub pattern as
# tests/ci-batch-ledger.bh-4964-test.sh: a fake gh and a fake jobs-client.
# ============================================================================
HH="$T/ledger"; mkdir -p "$HH/bin/lib" "$HH/logs" "$HH/fx" "$T/stub"
cat > "$HH/bin/lib/lane-gate.sh" <<'SH'
lane_gate_or_exit() { :; }
lane_env_apply() { :; }
SH
cat > "$HH/bin/lib/gh-budget.sh" <<'SH'
gh_budget_low() { return 1; }
SH
cat > "$HH/bin/lib/gh-repo-token.sh" <<'SH'
gh_repo_use_token() { return 0; }
gh_repo_token_reset() { :; }
SH
cat > "$HH/bin/jobs-client.sh" <<'SH'
jobs_configured() { [ -n "${JOBS_URL:-}" ]; }
JOBS_HTTP=""; JOBS_BODY=""
_jobs_req() {
  local m="$1" b="${3:-}" S="$HARNESS/store.json"
  [ -f "$S" ] || echo '[]' > "$S"
  case "$m" in
    GET) JOBS_HTTP=200; jq -c '{rows: ., as_of: "x", truncated: false}' "$S" ;;
    PUT)
      if [ "${FAKE_PUT_FAIL:-}" = 1 ]; then JOBS_HTTP=503; return 1; fi
      jq -c --argjson r "$b" '[.[] | select(.run_id != $r.run_id)] + [$r]' "$S" > "$S.n" && mv "$S.n" "$S"
      JOBS_HTTP=200; printf '{"ok":true}' ;;
  esac
}
SH
scratch_install_closure bin/ci-batch-ledger.sh "$HH" >/dev/null || { echo "FAIL: cannot install the lane closure"; exit 1; }
cat > "$T/stub/gh" <<'SH'
#!/bin/bash
shift   # "api"
P=""
while [ $# -gt 0 ]; do
  case "$1" in -X|-q|--jq|-f) shift 2 ;; *) P="$1"; shift ;; esac
done
case "$P" in
  */actions/workflows/harness-ci.yml/runs) F="$HARNESS/fx/runs.json" ;;
  */actions/runs/*/jobs*) F="$HARNESS/fx/jobs.json" ;;
  *) exit 1 ;;
esac
[ -r "$F" ] && cat "$F"
SH
chmod +x "$T/stub/gh"
cat > "$HH/fx/runs.json" <<'JSON'
{"total_count":1,"workflow_runs":[{"id":7001,"head_branch":"mergify/merge-queue/main/x","head_sha":"sha7001","conclusion":"success","status":"completed","event":"pull_request","run_attempt":1,"run_started_at":"2026-11-01T09:00:00Z","updated_at":"2026-11-01T09:31:40Z"}]}
JSON
cat > "$HH/fx/jobs.json" <<'JSON'
{"total_count":1,"jobs":[{"name":"test (0)","labels":["monkci-ubuntu-24.04-4"],"runner_name":"monkci-1","started_at":"2026-11-01T09:01:00Z","completed_at":"2026-11-01T09:21:00Z"}]}
JSON
NOWL=$(date -u -d '2026-11-01T10:00:00Z' +%s)
LLOG="$HH/logs/ci-batch-ledger.log"
ledger() { rm -f "$HH/store.json" "$LLOG"
  ( export HARNESS="$HH" NOW="$NOWL" PATH="$T/stub:$PATH" JOBS_URL=https://jobs.test HARNESS_SECRET=dummy-secret "$@"
    bash "$HH/bin/ci-batch-ledger.sh" ${DRYARG:-} ) >"$T/ledger.out" 2>&1; }

# ── L1: one batch line per recorded run, wall_s = completed - started ───────
ledger
BL=$(grep ' batch run=' "$LLOG" 2>/dev/null)
[ "$BL" = "2026-11-01 10:00:00Z batch run=7001 attempt=1 conclusion=success started=2026-11-01T09:00:00Z completed=2026-11-01T09:31:40Z wall_s=1900" ] && ok \
  || bad "L1 one batch line with wall_s=1900: '$BL' log: $(cat "$LLOG" 2>/dev/null) out: $(cat "$T/ledger.out")"
grep -q 'recorded=1 ' "$LLOG" && ok || bad "L1 the run was recorded: $(cat "$LLOG")"
cp "$LLOG" "$T/l1.log"

# ── L2: a failed PUT writes no batch line ───────────────────────────────────
ledger FAKE_PUT_FAIL=1
grep -q 'PUT failed run 7001' "$LLOG" && ok || bad "L2 the PUT failed line is logged: $(cat "$LLOG")"
grep -q ' batch run=' "$LLOG" && bad "L2 a failed PUT writes no batch line: $(cat "$LLOG")" || ok

# ── L3: --dry-run writes no batch line ──────────────────────────────────────
DRYARG=--dry-run ledger
grep -q 'dry run, nothing sent' "$LLOG" && ok || bad "L3 the dry run ran: $(cat "$LLOG")"
grep -q ' batch run=' "$LLOG" "$T/ledger.out" && bad "L3 a dry run writes no batch line: $(cat "$LLOG")" || ok

# ============================================================================
# R. bin/queue-lanes-report.sh
# ============================================================================
# r.conf carries the live max_parallel_checks (6); r1.conf caps drafts at 1 so
# the min(median_lanes, max_parallel_checks) cap is also proven.
CONF="$T/r.conf"
printf 'slug=%s\nbatch_size=3\nmax_parallel_checks=6\n' "$SLUG" > "$CONF"
CONF1="$T/r1.conf"
printf 'slug=%s\nbatch_size=3\nmax_parallel_checks=1\n' "$SLUG" > "$CONF1"
NOWR=$(date -u -d '2026-11-03T12:00:00Z' +%s)
# rep <args>... — the report with the fixed clock; stdout to $T/rep.out, RC set.
rep() { ( export NOW="$NOWR" HARNESS="$T/nowhere" PATH="/usr/bin:/bin"; bash "$REPORT" --conf "${RCONF:-$CONF}" "$@" ) >"$T/rep.out" 2>"$T/rep.err"; RC=$?; }
row() { awk -F'\t' -v d="$1" '$1 == d' "$T/rep.out"; }

FXSUM=$(cat "$FX"/* | sha256sum)
[ -x "$REPORT" ] && ok || bad "R0 $REPORT exists and is executable"
rep --log "$FX/merge-conductor.log" --ledger-log "$FX/ci-batch-ledger.log"
[ "$RC" = 0 ] && ok || bad "R0 the fixture report exits 0 (rc $RC): $(cat "$T/rep.err")"
grep -qx "day${TAB}prs${TAB}lanes${TAB}serial_prs${TAB}serial_share_pct${TAB}prs_per_lane${TAB}batches_serial${TAB}batches_lanes${TAB}unnamed" "$T/rep.out" && ok \
  || bad "R0 the TSV header: $(cat "$T/rep.out")"

# ── R1: day 1 ───────────────────────────────────────────────────────────────
[ "$(row 2026-11-01)" = "2026-11-01${TAB}5${TAB}3${TAB}2${TAB}40${TAB}p101:2,p103:1,serial:2${TAB}2${TAB}3${TAB}0" ] && ok \
  || bad "R1 day 1: prs 5, lanes 3, serial 2 (40%), p101:2,p103:1,serial:2, batches 2 vs 3: '$(row 2026-11-01)'"
# ── R2 + R3: day 2, a re-enqueue on a new head counts once (last wins), and
#    a transitive chain is one partition
[ "$(row 2026-11-02)" = "2026-11-02${TAB}4${TAB}2${TAB}1${TAB}25${TAB}p301:3,serial:1${TAB}2${TAB}2${TAB}0" ] && ok \
  || bad "R2/R3 day 2: PR 201 once as serial, 301-303 one partition p301:3: '$(row 2026-11-02)'"
# ── day 3: scoped lines from before the names line share one _unnamed bucket
[ "$(row 2026-11-03)" = "2026-11-03${TAB}2${TAB}1${TAB}0${TAB}0${TAB}p401:2,serial:0${TAB}1${TAB}1${TAB}2" ] && ok \
  || bad "R1 day 3: two unnamed scoped PRs are one lane, unnamed=2: '$(row 2026-11-03)'"
[ "$(row total)" = "total${TAB}11${TAB}6${TAB}3${TAB}27${TAB}-${TAB}5${TAB}6${TAB}2" ] && ok \
  || bad "R1 the total row over the window: '$(row total)'"
# ── R7: near misses change no count: other slug, slug prefix, a names-only
#    line, result lines, the mode line, a decision outside the window
grep -q -- '2026-10-20' "$T/rep.out" && bad "R7 a decision outside the window is not a day: $(cat "$T/rep.out")" || ok
[ "$(awk -F'\t' '$1 ~ /^2026-/' "$T/rep.out" | grep -c .)" = 3 ] && ok || bad "R7 exactly 3 days in the window: $(cat "$T/rep.out")"
grep -q 'p9\|p106\|project-5' "$T/rep.out" && bad "R7 no near-miss PR is counted: $(cat "$T/rep.out")" || ok
grep -q 'github/old.yml' "$T/rep.out" && bad "R7 a reason outside the window is not counted: $(cat "$T/rep.out")" || ok
# ── R8: the ceiling from the ledger log ─────────────────────────────────────
CL=$(grep '^ceiling:' "$T/rep.out")
[ "$CL" = "ceiling: batches=4 median_wall_s=2050 batch_size=3 max_parallel_checks=6 median_lanes=2 serial_prs_per_day=126 lanes_prs_per_day=252 no_wall=1" ] && ok \
  || bad "R8 median of {1800,2000,2100,2400}; cancelled, null and out-of-window excluded; re-run keeps the last: '$CL'"
# ── R10: the top serial reasons, default top 5, most first ──────────────────
grep -qx 'serial reasons (top 5):' "$T/rep.out" && ok || bad "R10 the default is top 5: $(cat "$T/rep.out")"
REASONS=$(sed -n '/^serial reasons/,/^ceiling:/p' "$T/rep.out" | sed '1d;$d')
[ "$REASONS" = "2${TAB}.mergify.yml"$'\n'"1${TAB}infra change" ] && ok || bad "R10 the reasons by path and by full: why: '$REASONS'"
grep -q 'last 7d' "$T/rep.out" && ok || bad "R4 the default window is last 7d: $(head -2 "$T/rep.out")"
rep --log "$FX/merge-conductor.log" --ledger-log "$FX/ci-batch-ledger.log" --top 1
REASONS=$(sed -n '/^serial reasons/,/^ceiling:/p' "$T/rep.out" | sed '1d;$d')
grep -qx 'serial reasons (top 1):' "$T/rep.out" && [ "$REASONS" = "2${TAB}.mergify.yml" ] && ok || bad "R10 --top 1 keeps the most common reason only: '$REASONS'"

# ── R4: a window with no decisions ──────────────────────────────────────────
rep --log "$FX/merge-conductor.log" --ledger-log "$FX/ci-batch-ledger.log" --last 0d
[ "$RC" = 64 ] && ok || bad "R9 --last 0d is a bad flag (rc $RC)"
( export NOW="$(date -u -d '2026-12-31T00:00:00Z' +%s)"; bash "$REPORT" --conf "$CONF" --log "$FX/merge-conductor.log" --ledger-log "$FX/ci-batch-ledger.log" --last 3d ) >"$T/rep.out" 2>&1; RC=$?
[ "$RC" = 0 ] && grep -qx "no PARTITION decisions for $SLUG in the last 3d" "$T/rep.out" && ok \
  || bad "R4 an empty window prints the no-decisions line, rc 0 (rc $RC): $(cat "$T/rep.out")"
grep -q '^ceiling: not measured' "$T/rep.out" && ok || bad "R4 an empty window has no measured ceiling: $(cat "$T/rep.out")"
grep -q $'^20[0-9-]*\t' "$T/rep.out" && bad "R4 an empty window prints no day row: $(cat "$T/rep.out")" || ok

# ── R5: no ledger log ───────────────────────────────────────────────────────
rep --log "$FX/merge-conductor.log" --ledger-log "$T/no-such.log"
[ "$RC" = 0 ] && grep -qx "ceiling: not measured (no batch wall time in $T/no-such.log for the window)" "$T/rep.out" && ok \
  || bad "R5 no ledger log is 'not measured', never 0 (rc $RC): $(grep ceiling "$T/rep.out")"

# ── R6: the round trip, the log S1 wrote through the real qp_enqueue_step ───
cat "$L41" "$L42" > "$T/rt.log"
RCONF="$CONF1" rep --log "$T/rt.log" --ledger-log "$T/l1.log" --last 7d
[ "$(row 2026-11-02)" = "2026-11-02${TAB}2${TAB}2${TAB}0${TAB}0${TAB}p41:1,p42:1,serial:0${TAB}1${TAB}2${TAB}0" ] && ok \
  || bad "R6 two disjoint scoped PRs from qp_enqueue_step are 2 lanes: '$(row 2026-11-02)' $(cat "$T/rep.err")"
# ... and the ledger line L1 wrote through the real lane feeds the ceiling;
# max_parallel_checks=1 caps the lanes multiplier at 1 (min(2, 1))
grep -qx 'ceiling: batches=1 median_wall_s=1900 batch_size=3 max_parallel_checks=1 median_lanes=2 serial_prs_per_day=135 lanes_prs_per_day=135 no_wall=0' "$T/rep.out" && ok \
  || bad "R8 the L1 ledger line round trip: $(grep ceiling "$T/rep.out")"

# ── R9: exit codes ──────────────────────────────────────────────────────────
rep --log "$T/no-such-conductor.log"
[ "$RC" = 2 ] && ok || bad "R9 an unreadable conductor log is rc 2 (rc $RC)"
rep --last x
[ "$RC" = 64 ] && ok || bad "R9 --last x is rc 64 (rc $RC)"
rep --bogus
[ "$RC" = 64 ] && ok || bad "R9 an unknown flag is rc 64 (rc $RC)"
rep --help
[ "$RC" = 0 ] && grep -q 'usage: queue-lanes-report.sh' "$T/rep.out" && ok || bad "R9 --help prints the usage, rc 0 (rc $RC)"
# the report writes nothing: the fixture dir is unchanged
[ "$(cat "$FX"/* | sha256sum)" = "$FXSUM" ] && [ "$(ls -A "$FX" | tr '\n' ' ')" = "ci-batch-ledger.log merge-conductor.log " ] && ok || bad "R9 the report writes nothing next to its inputs: $(ls -A "$FX")"

# ============================================================================
# A. the all_scopes barrier for an unmapped path and a high tier
# ============================================================================
printf 'bin/brand-new.sh\n' > "$T/a1.changed"
( HARNESS="$H"; unset H; . "$QP_LIB"; qp_impact "$T/a1.changed" "$MAP" ) > "$T/a1.impact" 2>/dev/null
J=$( ( . "$QP_LIB"; qp_scopes_json "$T/a1.impact" ) )
[ "$(head -1 "$T/a1.impact")" = 'lane=serial reason=full: unknown reach (bin/brand-new.sh)' ] && [ "$(jq -c . <<<"$J")" = '{"scopes":[],"all_scopes":true}' ] && ok \
  || bad "A1 an unmapped path uploads all_scopes: $(cat "$T/a1.impact") $J"
printf 'bin/a.sh\n' > "$T/a2.changed"
( HARNESS="$H"; unset H; . "$QP_LIB"; risk_tier() { echo high; }; qp_impact "$T/a2.changed" "$MAP" ) > "$T/a2.impact" 2>/dev/null
J=$( ( . "$QP_LIB"; qp_scopes_json "$T/a2.impact" ) )
[ "$(head -1 "$T/a2.impact")" = 'lane=serial reason=risk-tier high' ] && [ "$(jq -c . <<<"$J")" = '{"scopes":[],"all_scopes":true}' ] && ok \
  || bad "A2 risk_tier high uploads all_scopes: $(cat "$T/a2.impact") $J"
# control: the same file at a low tier is scoped, so A2 is the tier and not the path
( HARNESS="$H"; unset H; . "$QP_LIB"; risk_tier() { echo low; }; qp_impact "$T/a2.changed" "$MAP" ) > "$T/a2l.impact" 2>/dev/null
J=$( ( . "$QP_LIB"; qp_scopes_json "$T/a2l.impact" ) )
[ "$(jq -c . <<<"$J")" = '{"scopes":["tests_a-test.sh"],"all_scopes":false}' ] && ok || bad "A2 control: low tier is scoped: $J"

echo "PASS=$PASS FAIL=$FAIL"
[ "$FAIL" = 0 ]
