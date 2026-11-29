#!/bin/bash
# tests/cost-rollup-gh-calls.bh-9595-test.sh — GitHub calls per merged PR on
# /costs (BH-9595, T8 to T10).
#
# bin/cost-rollup.sh reads the 7-day gh_ledger REST calls per repo with ONE
# grouped read (GET /api/metrics/gh-ledger?since=<hour>&group=repo) and writes
# summary.json projects.<p>.gh_calls_per_merged_pr_7d = round(calls / merged).
# This suite runs the REAL bin/cost-rollup.sh (WINDOWS_ONLY=1) in a scratch
# $HARNESS. The stubs are the edges only: bin/jobs-client.sh answers
# _jobs_req from fixture files, and `gh` on PATH answers the merged-PR search.
#
#   G1 700 REST calls on the slug, 7 merged -> 100; the read is group=repo with
#      an hour-shaped since
#   G2 0 merged -> null
#   G3 a lower-case slug in the ledger matches a mixed-case fleet.conf slug
#   G4 the read answers 500 -> null for every project, plus the log line
#   G5 the read answers garbage -> null, plus the log line
#   G6 a truncated answer -> null (a capped sum is not the count)
#   G7 the console renders the key: console-ui/src/lib/spend.js maps it and
#      console-ui/src/screens/Costs.js shows the column (node suite)
#
# Run from anywhere: HARNESS_TEST_SANDBOX=1 bash tests/cost-rollup-gh-calls.bh-9595-test.sh
set -uo pipefail
. "$(dirname "$0")/lib/scratch.sh" || exit 1
DIR=$(cd "$(dirname "$0")/.." && pwd)
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); }
bad() { FAIL=$((FAIL+1)); printf 'FAIL: %s\n' "$*"; }
command -v jq >/dev/null && command -v python3 >/dev/null || { echo "cost-rollup-gh-calls: jq/python3 missing — skipping"; exit 0; }

ROLLUP="$DIR/bin/cost-rollup.sh"
SPEND_JS="$DIR/console-ui/src/lib/spend.js"
COSTS_JS="$DIR/console-ui/src/screens/Costs.js"
for f in "$ROLLUP" "$SPEND_JS" "$COSTS_JS"; do [ -f "$f" ] && ok || bad "missing $f"; done

NOWTS=$(date -u '+%Y-%m-%dT%H:%M:%SZ')
mkdir -p "$T/fakebin"
# gh: the merged-PR search. The count per slug is $FIX/merged.<owner_repo>.
cat > "$T/fakebin/gh" <<'STUB'
#!/bin/bash
q="$*"
case "$q" in *search/issues*) ;; *) exit 1 ;; esac
slug=${q#*repo:}; slug=${slug%%+*}
f="$FIX/merged.${slug//\//_}"
[ -f "$f" ] || exit 1
printf '{"total_count":%s}\n' "$(cat "$f")"
STUB
printf '#!/bin/bash\nexit 7\n' > "$T/fakebin/curl"
printf '#!/bin/bash\nexit 0\n' > "$T/fakebin/ssh"
chmod +x "$T/fakebin/gh" "$T/fakebin/curl" "$T/fakebin/ssh"

# crow <project> <cost> — one cost_rows row, so the project has a summary entry.
crow() {
  printf '{"ts":"%s","box":"b","host":"box","project":"%s","stage":"build","runner":"claude","model":"claude-opus-5","rc":0,"duration_s":60,"input_toks":10,"output_toks":20,"cache_read":0,"cache_write":0,"cost_usd":%s,"billing_mode":"subscription","auth_fp":"fp1","auth_account":"acct","run_id":"run-%s","row_hash":"h-%s"}\n' \
    "$NOWTS" "$1" "$2" "$1" "$1"
}

# setup <name> — a fresh scratch harness; sets H and FIX.
setup() {
  H="$T/$1/h"; FIX="$T/$1/fix"
  mkdir -p "$H/bin/lib" "$H/logs" "$H/builds" "$H/state/cost" "$H/env" "$FIX"
  # The stub client goes in first: scratch_install_closure skips a file that exists.
  cat > "$H/bin/jobs-client.sh" <<'JC'
# stub ledger client: _jobs_req answers from $FIX
job_artifact_feed() { return 0; }
_jobs_req() {
  printf '%s %s\n' "$1" "$2" >> "$FIX/req.log"
  case "$2" in
    /api/metrics/cost-rows*) cat "$FIX/cost-rows.json" ;;
    /api/metrics/gh-ledger*)
      JOBS_HTTP=$(cat "$FIX/ghl.http" 2>/dev/null || echo 200)
      [ "$JOBS_HTTP" = 200 ] || return 1
      cat "$FIX/ghl.json" ;;
    *) return 1 ;;
  esac
}
JC
  ( cd "$DIR" && scratch_install_closure bin/cost-rollup.sh "$H" ) >/dev/null \
    || { echo "FAIL: closure install failed for bin/cost-rollup.sh"; exit 1; }
  printf '# project slug\nalpha-os Fixture/Alpha-OS\nbeta-os Fixture/beta-os\ngamma-os Fixture/gamma-os\n' > "$H/fleet.conf"
  { crow alpha-os 1.00; crow beta-os 2.00; crow gamma-os 3.00; } | jq -sc '{cost_rows: .}' > "$FIX/cost-rows.json"
  printf '7\n' > "$FIX/merged.Fixture_Alpha-OS"
  printf '0\n' > "$FIX/merged.Fixture_beta-os"
  printf '4\n' > "$FIX/merged.Fixture_gamma-os"
  # Alpha's calls are split across two spellings of its slug (G3): 500 + 200.
  jq -nc '{group:"repo", truncated:false,
           rows:[{repo:"fixture/alpha-os",calls:500,counted:400},
                 {repo:"Fixture/Alpha-OS",calls:200,counted:150},
                 {repo:"Fixture/beta-os",calls:90,counted:90},
                 {repo:"Fixture/gamma-os",calls:11,counted:11},
                 {repo:"(no repo)",calls:999,counted:999}],
           totals:{rest_calls:1800,rest_counted:1650,graphql_calls:0,graphql_counted:0}}' > "$FIX/ghl.json"
}

run() {
  env PATH="$T/fakebin:$PATH" HARNESS="$H" HARNESS_ENV_DIR="$H/env" FIX="$FIX" \
      COST_ROLLUP_TIMEBOXED=1 LANE_GATE_DISABLE=1 WINDOWS_ONLY=1 STAMP_DRY=1 \
      HARNESS_SECRET= bash "$H/bin/cost-rollup.sh" > "$H/run.out" 2>&1
  RC=$?
}
val() { jq -c --arg p "$1" '.projects[$p].gh_calls_per_merged_pr_7d' "$H/state/cost/summary.json" 2>/dev/null; }
has() { jq -e --arg p "$1" '.projects[$p] | has("gh_calls_per_merged_pr_7d")' "$H/state/cost/summary.json" >/dev/null 2>&1; }
LOGLINE='cost-rollup: /api/metrics/gh-ledger unreadable'

# --- G1 to G3: a usable read ------------------------------------------------
setup ok
run
[ "$RC" = 0 ] && ok || bad "G1 rc=$RC: $(cat "$H/run.out")"
[ "$(val alpha-os)" = 100 ] && ok || bad "G1/G3 700 calls / 7 merged must be 100, got $(val alpha-os)"
[ "$(val gamma-os)" = 3 ] && ok || bad "G1 11 calls / 4 merged must round to 3, got $(val gamma-os)"
has beta-os && [ "$(val beta-os)" = null ] && ok || bad "G2 0 merged must be null, got $(val beta-os)"
[ "$(grep -c '^GET /api/metrics/gh-ledger' "$FIX/req.log")" = 1 ] && ok \
  || bad "G1 want exactly one gh-ledger read: $(cat "$FIX/req.log")"
grep -qE '^GET /api/metrics/gh-ledger\?since=[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}&group=repo$' "$FIX/req.log" && ok \
  || bad "G1 the read must be since=YYYY-MM-DDTHH&group=repo: $(cat "$FIX/req.log")"
grep -q "$LOGLINE" "$H/logs/agent-rules.log" 2>/dev/null \
  && bad "G1 a usable read must not log unreadable" || ok

# --- G4: 500 ------------------------------------------------------------------
setup http500
echo 500 > "$FIX/ghl.http"
run
[ "$RC" = 0 ] && ok || bad "G4 rc=$RC: $(cat "$H/run.out")"
[ "$(val alpha-os)" = null ] && [ "$(val gamma-os)" = null ] && has alpha-os && ok \
  || bad "G4 an unreadable read must be null, got alpha=$(val alpha-os) gamma=$(val gamma-os)"
grep -q "$LOGLINE (http=500)" "$H/logs/agent-rules.log" 2>/dev/null && ok \
  || bad "G4 the unreadable read must log one line: $(cat "$H/logs/agent-rules.log" 2>/dev/null)"

# --- G5: garbage ------------------------------------------------------------
setup garbage
printf 'not json at all\n' > "$FIX/ghl.json"
run
[ "$RC" = 0 ] && ok || bad "G5 rc=$RC: $(cat "$H/run.out")"
[ "$(val alpha-os)" = null ] && has alpha-os && ok || bad "G5 a garbage read must be null, got $(val alpha-os)"
[ "$(grep -c "$LOGLINE" "$H/logs/agent-rules.log" 2>/dev/null)" = 1 ] && ok \
  || bad "G5 the garbage read must log one line: $(cat "$H/logs/agent-rules.log" 2>/dev/null)"

# --- G6: truncated ----------------------------------------------------------
setup truncated
jq -c '.truncated = true' "$FIX/ghl.json" > "$FIX/ghl.tmp" && mv "$FIX/ghl.tmp" "$FIX/ghl.json"
run
[ "$RC" = 0 ] && ok || bad "G6 rc=$RC: $(cat "$H/run.out")"
[ "$(val alpha-os)" = null ] && ok || bad "G6 a truncated read must be null, got $(val alpha-os)"

# --- G7: the console suite --------------------------------------------------
if ! command -v node >/dev/null 2>&1; then
  echo "cost-rollup-gh-calls: console suite SKIPPED — node is not installed on this box"
elif [ ! -d "$DIR/console-ui/node_modules/preact-render-to-string" ]; then
  echo "cost-rollup-gh-calls: console suite SKIPPED — console-ui dependencies are not installed (the console-ui CI job runs it)"
elif NOUT=$(cd "$DIR/console-ui" && node --test tests/costs-gh-calls.bh-9595.test.js 2>&1); then ok
else bad "console suite failed:"; printf '%s\n' "$NOUT" | grep -E '^not ok|Error' | head -20
fi

echo "cost-rollup-gh-calls: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
