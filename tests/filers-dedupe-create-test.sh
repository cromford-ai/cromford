#!/bin/bash
# tests/filers-dedupe-create-test.sh — BH-7923 (wave 5 of #7916): every filer
# moved onto the filer seam (bin/lib/trk-file.sh, trk_file_once) searches its
# project's tracker FIRST and creates ONCE, and a second run creates nothing.
# Each filer runs against the stateful Linear stub
# (tests/lib/linear-stub.bh-7923.sh): its target repo maps to a fleet project
# whose settings row tracker_adapter.<p> is `linear`.
#
#   F-PMV  bin/lib/post-merge-verify.sh pmv_act, ticket step (sourced, called)
#   F-OC   bin/outcome-check.sh (the script, from a scratch tree)
#   F-HS   bin/hotspot-split-ticket.sh (the script, from a scratch tree)
# Per filer:
#   run 1  exactly 1 TrkSearch before exactly 1 TrkCreate; one stored issue;
#          the filer's own record names that key
#   run 2  TrkSearch again, 0 new TrkCreate; still one stored issue; the
#          filer's own record names the same key (reuse)
#   gh     the gh CLI stub of the Linear world is never called, and no GitHub
#          call a script filer makes (its PR or contents read) touches issues
#          or search. No request leaves the stubs.
# C1 of #7923 adds its filers here, one case each (the archie-fm-watch levers
# filer among them).
#   HARNESS_TEST_SANDBOX=1 bash tests/filers-dedupe-create-test.sh
set -uo pipefail
. "$(dirname "$0")/lib/scratch.sh" || exit 1
. "$(dirname "$0")/lib/linear-stub.bh-7923.sh" || exit 1
DIR=$(cd "$(dirname "$0")/.." && pwd)
command -v jq >/dev/null 2>&1 || { echo "filers-dedupe-create: jq is required"; exit 1; }
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); }
bad() { FAIL=$((FAIL+1)); echo "FAIL: $1"; }
check() { if eval "$2"; then ok; else bad "$1"; fi; }

LKEY=lin-api-fixture-sentinel-7923f
export TRK_LINEAR_API=https://linear.example/graphql LS_KEY_EXPECT="$LKEY" GH_ETAG=0
unset HARNESS_ENV_DIR REGISTRY_SOURCE TRK_DRY GH_TOKEN 2>/dev/null || true
# columns: project repo prod board_prefix offset box
printf 'linproj acme/lin-repo - - 0 box-a\ncromford acme/harness-lin - - 0 box-a\n' > "$T/fleet.conf"
export FLEET_CONF="$T/fleet.conf"
l7923_setup "$T" "$DIR/tests/fixtures/linear-stub.bh-7923" || { echo "stub setup failed"; exit 1; }
l7923_set tracker_adapter.linproj linear
l7923_set tracker_adapter.cromford linear

fresh() {
  cp "$DIR/tests/fixtures/linear-stub.bh-7923/issues.json" "$LS_STATE/issues.json"
  rm -f "$LS_STATE/reqs" "$LS_STATE/issue-seq" "$LS_STATE"/arm-*
}
# searched_then_created — the first TrkSearch comes before the first TrkCreate.
searched_then_created() {
  local s c
  s=$(awk '$2 == "TrkSearch" {print $1; exit}' "$LS_STATE/reqs" 2>/dev/null)
  c=$(awk '$2 == "TrkCreate" {print $1; exit}' "$LS_STATE/reqs" 2>/dev/null)
  [ -n "$s" ] && [ -n "$c" ] && [ "$s" -lt "$c" ]
}
# env_for <root> <project> — a Linear key and team for <project> under <root>/env.
env_for() { mkdir -p "$1/env"; printf 'LINEAR_API_KEY=%s\nLINEAR_TEAM=CRO\n' "$LKEY" > "$1/env/$2.env"; }
# A jobs client for a scratch tree: setting_get answers the stub's settings
# rows (rc 2 for none), the ledgers are files, _jobs_req serves the hotspot
# ticket rows.
jobs_stub() {
  cat > "$1/bin/jobs-client.sh" <<'SH'
jobs_configured() { [ -n "${JOBS_URL:-}" ]; }
JOBS_HTTP=""
setting_get() {
  local f="$LS_STATE/setting-$1"
  [ -r "$f" ] || return 2
  sed -n '2,$p' "$f" | jq -r '.setting.value'
}
job_ledger_list() {
  case "$1" in
    merge) [ -f "$HARNESS/merge.tsv" ] && cat "$HARNESS/merge.tsv"; return 0 ;;
    outcome-check)
      [ -f "$HARNESS/oc-store.json" ] || return 0
      jq -r 'to_entries[] | [.key, .value.status, "-", "2026-10-13T00:00:00Z"] | @tsv' "$HARNESS/oc-store.json"; return 0 ;;
  esac
  return 0
}
job_ledger_row() {
  local f="$HARNESS/ledger/$(printf '%s|%s' "$1" "$2" | sha1sum | cut -c1-40)"
  [ -f "$f" ] || return 2
  cat "$f"
}
job_ledger_put() {
  if [ "$1" = outcome-check ]; then
    local S="$HARNESS/oc-store.json"
    [ -f "$S" ] || echo '{}' > "$S"
    jq --arg k "$2" --arg s "$3" --arg d "${4:-}" '.[$k] = {status: $s, detail: $d}' "$S" > "$S.n" && mv "$S.n" "$S"
    return 0
  fi
  mkdir -p "$HARNESS/ledger"
  jq -nc --arg s "$3" --arg d "${4:-}" '{status:$s,detail:$d}' > "$HARNESS/ledger/$(printf '%s|%s' "$1" "$2" | sha1sum | cut -c1-40)"
}
_jobs_req() {
  echo "REQ $1 $2" >> "$HARNESS/jobs-calls.txt"
  case "$1 $2" in
    "GET /api/hotspot-tickets"*) JOBS_HTTP=200; echo '{"tickets":[],"truncated":false}'; return 0 ;;
    "PUT /api/hotspot-tickets"*) JOBS_HTTP=200; echo '{"ok":true}'; return 0 ;;
  esac
  JOBS_HTTP=404; return 2
}
SH
}
# A gh for the script filers' own GitHub reads (a PR, a contents read). Every
# call is logged to $GHLOG; issues and search are never answered.
ghstub() {
  mkdir -p "$1"
  cat > "$1/gh" <<'SH'
#!/bin/bash
printf '%s\n' "$*" >> "$GHLOG"
case "$*" in
  "auth token"*) echo faketoken; exit 0 ;;
  "api rate_limit"*) echo '{"resources":{"core":{"remaining":5000,"limit":5000,"reset":2000000000}}}'; exit 0 ;;
  "api -i -X GET repos/acme/lin-repo/pulls/102"*)
    printf 'HTTP/1.1 200 OK\r\n\r\n'
    jq -nc '{number: 102, title: "Tune the queue", body: "Target metric: mq-full-share from 0.92 to 0.30", state: "closed",
      labels: [], merged_at: "2026-10-13T05:00:00Z", html_url: "https://github.com/acme/lin-repo/pull/102"}'
    exit 0 ;;
  "api -i -X GET repos/acme/lin-repo/contents/"*) printf 'HTTP/1.1 200 OK\r\n\r\n{"type":"file"}'; exit 0 ;;
esac
printf 'HTTP/1.1 404 Not Found\r\n\r\n{"message":"no route"}'
exit 0
SH
  chmod +x "$1/gh"
}

# ── F-PMV: pmv_act's ticket step ────────────────────────────────────────────────
fresh
PH="$T/pmv"; mkdir -p "$PH/bin" "$PH/logs"; env_for "$PH" cromford; jobs_stub "$PH"
cp "$DIR/bin/fleet-conf.sh" "$PH/bin/"; printf '#!/bin/bash\nexit 0\n' > "$PH/bin/alert-line.sh"; chmod +x "$PH/bin/"*.sh
MERGED=deadbeefdeadbeefdeadbeefdeadbeefdeadbeef; SERVED=0123456789abcdef0123456789abcdef01234567
PKEY="tproj:app@$MERGED"
pmv_run() {
  ( export HARNESS="$PH"
    . "$DIR/bin/lib/post-merge-verify.sh" || exit 9
    pmv_act tproj app "$MERGED" "$SERVED" mismatch "$PH/logs/pmv.log" ) 2>>"$T/pmv.err"
}
pmv_status() { HARNESS="$PH" bash -c '. "$HARNESS/bin/jobs-client.sh"; job_ledger_row post_merge_verify "$1"' _ "$PKEY" | jq -c '{status, issue: (.detail | fromjson? | .issue)}'; }
pmv_run
check "F-PMV run 1: ticketed with the Linear key CRO-1 (got $(pmv_status))" '[ "$(pmv_status)" = "{\"status\":\"ticketed\",\"issue\":\"CRO-1\"}" ]'
check "F-PMV run 1: one TrkSearch before one TrkCreate, one issue with the infra label" \
  '[ "$(l7923_count TrkSearch)" = 1 ] && [ "$(l7923_count TrkCreate)" = 1 ] && searched_then_created && [ "$(l7923_issue CRO-1 | jq -c .labels)" = "[\"infra\"]" ] && [ "$(l7923_issue CRO-1 | jq -r .title)" = "post-merge verify: $PKEY not served" ]'
check "F-PMV run 1: the log names the key" 'grep -q "MISMATCH: $PKEY ticketed CRO-1" "$PH/logs/pmv.log"'
# Run 2: the ledger write and the marker of run 1 are lost (status back to
# paged). Only the tracker search can stop a second ticket now.
scratch_rm "$PH/ledger" || exit 1; scratch_rm "$PH/state" || exit 1
HARNESS="$PH" bash -c '. "$HARNESS/bin/jobs-client.sh"; job_ledger_put post_merge_verify "$1" paged "{}"' _ "$PKEY"
pmv_run
check "F-PMV run 2: ticketed CRO-1 again from the search (got $(pmv_status))" '[ "$(pmv_status)" = "{\"status\":\"ticketed\",\"issue\":\"CRO-1\"}" ]'
check "F-PMV run 2: a second TrkSearch, no new TrkCreate, still one issue" \
  '[ "$(l7923_count TrkSearch)" = 2 ] && [ "$(l7923_count TrkCreate)" = 1 ] && [ "$(l7923_issue_count)" = 1 ]'

# ── F-OC: bin/outcome-check.sh ─────────────────────────────────────────────────
fresh
OH="$T/oc"; mkdir -p "$OH/bin/lib/outcome-metrics.d" "$OH/logs" "$OH/catalog" "$T/tmp"
env_for "$OH" linproj; jobs_stub "$OH"
printf 'lane_gate_or_exit() { :; }\nlane_env_apply() { :; }\n' > "$OH/bin/lib/lane-gate.sh"
printf 'gh_budget_low() { return 1; }\n' > "$OH/bin/lib/gh-budget.sh"
printf '#!/bin/bash\necho "$*" >> "$HARNESS/logs/ALERTS.log"\n' > "$OH/bin/alert-line.sh"
printf 'om_mq_full_share() { echo "0.92 10"; }\n' > "$OH/bin/lib/outcome-metrics.d/mq-full-share.sh"
scratch_install_closure bin/outcome-check.sh "$OH" >/dev/null || bad "F-OC setup: the closure of bin/outcome-check.sh"
cp "$DIR/bin/project-of.sh" "$DIR/bin/fleet-conf.sh" "$OH/bin/" && chmod +x "$OH/bin/"*.sh
cp "$DIR/catalog/perf-ticket.tsv" "$OH/catalog/"
ghstub "$T/ocgh"
printf 'https://github.com/acme/lin-repo/pull/102\tmerged\t-\t2026-10-13T05:00:00Z\n' > "$OH/merge.tsv"
OCNOW=$(date -u -d '2026-10-13T12:00:00Z' +%s)
oc_run() {
  ( unset OUTCOME_CHECK_DELAY_H OUTCOME_CHECK_LOOKBACK_H OUTCOME_CHECK_MIN_SAMPLES OUTCOME_CHECK_MAX_WAIT_H OUTCOME_CHECK_MAX_PRS OUTCOME_CHECK_DEADLINE_S PERF_TICKET_CATALOG
    export HARNESS="$OH" NOW="$OCNOW" PATH="$T/ocgh:$PATH" GHLOG="$T/oc-gh.log" JOBS_URL=https://jobs.example HARNESS_SECRET=fixture-secret \
      TMPDIR="$T/tmp" HARNESS_REPO=acme/lin-repo
    bash "$OH/bin/outcome-check.sh" ) > "$T/oc.out" 2>&1
}
oc_row() { jq -c '.["https://github.com/acme/lin-repo/pull/102"] | {status, issue: (.detail | capture("issue=(?<i>[^ ]+)$").i? // null)}' "$OH/oc-store.json" 2>/dev/null; }
oc_run
check "F-OC run 1: the row is filed with issue CRO-1 (got $(oc_row); $(tail -3 "$OH/logs/outcome-check.log" 2>/dev/null))" \
  '[ "$(oc_row)" = "{\"status\":\"filed\",\"issue\":\"CRO-1\"}" ]'
check "F-OC run 1: one TrkSearch before one TrkCreate, one issue carrying the marker" \
  '[ "$(l7923_count TrkSearch)" = 1 ] && [ "$(l7923_count TrkCreate)" = 1 ] && searched_then_created && l7923_issue CRO-1 | jq -e ".description | contains(\"<!-- outcome-check: acme/lin-repo#102 -->\")" >/dev/null'
# Run 2: the terminal row is lost, so the PR is checked and filed again; the
# marker search on Linear must find CRO-1.
rm -f "$OH/oc-store.json"
oc_run
check "F-OC run 2: filed with the same CRO-1 (got $(oc_row))" '[ "$(oc_row)" = "{\"status\":\"filed\",\"issue\":\"CRO-1\"}" ]'
check "F-OC run 2: a second TrkSearch, no new TrkCreate, still one issue" \
  '[ "$(l7923_count TrkSearch)" = 2 ] && [ "$(l7923_count TrkCreate)" = 1 ] && [ "$(l7923_issue_count)" = 1 ]'
check "F-OC: GitHub saw only the PR read, never an issue or a search ($(cat "$T/oc-gh.log" 2>/dev/null | tr '\n' ';'))" \
  'grep -q "pulls/102" "$T/oc-gh.log" && ! grep -qE "issues|search" "$T/oc-gh.log"'

# ── F-HS: bin/hotspot-split-ticket.sh ───────────────────────────────────────────
fresh
HS="$T/hs"; mkdir -p "$HS/bin" "$HS/logs" "$HS/locks" "$HS/catalog" "$HS/prompts" "$HS/flags"
env_for "$HS" linproj; jobs_stub "$HS"
# The lane gate stub is written first: scratch_install_closure never clobbers it.
mkdir -p "$HS/bin/lib"; printf 'lane_gate_or_exit() { :; }\nlane_env_apply() { :; }\n' > "$HS/bin/lib/lane-gate.sh"
( cd "$DIR" && scratch_install_closure bin/hotspot-split-ticket.sh "$HS" ) >/dev/null || bad "F-HS setup: the closure of bin/hotspot-split-ticket.sh"
cp "$DIR/bin/project-of.sh" "$DIR/bin/fleet-conf.sh" "$HS/bin/"
printf '#!/bin/bash\nprintf "%%s\\n" "$*" >> "$HARNESS/alerts.log"\n' > "$HS/bin/lane-alert.sh"; chmod +x "$HS/bin/"*.sh
cp "$DIR/catalog/list-files.tsv" "$HS/catalog/" && cp "$DIR/prompts/hotspot-split-ticket.md" "$HS/prompts/"
ghstub "$T/hsgh"
jq -n '{run: {repo: "acme/lin-repo", last_ok_at: "2026-10-15T00:00:00Z", ref_sha: "abcdef123456", window_days: 30},
        hotspots: [{file: "bin/a.sh", conflicts: 14, rebases: 2, prs: "#1,#2"}]}' > "$T/hot.json"
hs_run() {
  ( export HARNESS="$HS" PATH="$T/hsgh:$PATH" GHLOG="$T/hs-gh.log" JOBS_URL=https://jobs.example HARNESS_SECRET=fixture-secret \
      HARNESS_REPO=acme/lin-repo HOTSPOT_SPLIT_NOW="$(date -u -d '2026-10-16T00:00:00Z' +%s)" TMPDIR="$T/tmp"
    bash "$HS/bin/hotspot-split-ticket.sh" --hotspots "$T/hot.json" ) > "$T/hs.out" 2>&1
}
hs_run
check "F-HS run 1: filed CRO-1, the row skipped (not a GitHub number) ($(cat "$HS/logs/hotspot-split-ticket.log"))" \
  'grep -q "filed CRO-1: Split bin/a.sh: 14 conflicts in 30 days" "$HS/logs/hotspot-split-ticket.log" && grep -q "row skipped: CRO-1 is not a GitHub issue number" "$HS/logs/hotspot-split-ticket.log" && grep -q "filed=1 reused=0 written=0 failed=0" "$HS/logs/hotspot-split-ticket.log"'
check "F-HS run 1: one TrkSearch before one TrkCreate, one ai-build issue with the marker" \
  '[ "$(l7923_count TrkSearch)" = 1 ] && [ "$(l7923_count TrkCreate)" = 1 ] && searched_then_created && [ "$(l7923_issue CRO-1 | jq -c .labels)" = "[\"ai-build\"]" ] && l7923_issue CRO-1 | jq -e ".description | contains(\"<!-- harness-hotspot-split: bin/a.sh -->\")" >/dev/null'
check "F-HS run 1: no D1 row write for a Linear key" '! grep -q "^REQ PUT" "$HS/jobs-calls.txt"'
: > "$HS/logs/hotspot-split-ticket.log"
hs_run
check "F-HS run 2: reusing CRO-1, filed=0 ($(cat "$HS/logs/hotspot-split-ticket.log"))" \
  'grep -q "reusing CRO-1 for bin/a.sh" "$HS/logs/hotspot-split-ticket.log" && grep -q "filed=0 reused=1" "$HS/logs/hotspot-split-ticket.log"'
check "F-HS run 2: a second TrkSearch, no new TrkCreate, still one issue" \
  '[ "$(l7923_count TrkSearch)" = 2 ] && [ "$(l7923_count TrkCreate)" = 1 ] && [ "$(l7923_issue_count)" = 1 ]'
check "F-HS: GitHub saw only the contents read, never an issue or a search ($(cat "$T/hs-gh.log" 2>/dev/null | tr '\n' ';'))" \
  'grep -q "contents/bin/a.sh" "$T/hs-gh.log" && ! grep -qE "issues|search" "$T/hs-gh.log"'

# ── across every filer ───────────────────────────────────────────────────────────
check "X the Linear world's gh CLI was never called, and no request left the stubs" \
  '[ "$(l7923_gh_calls)" = 0 ] && [ ! -s "$LS_STATE/outside.log" ] && [ ! -s "$LS_STATE/authbad" ]'
leak=$(grep -rlF -- "$LKEY" "$T" 2>/dev/null | grep -v '/env/[a-z-]*\.env$')
check "X the Linear key is in no output, log or state file (found: $leak)" '[ -z "$leak" ]'

echo "filers-dedupe-create: $PASS passed, $FAIL failed"
[ "$FAIL" = 0 ]
