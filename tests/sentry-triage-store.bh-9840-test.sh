#!/bin/bash
# tests/sentry-triage-store.bh-9840-test.sh — BH-9840 T2/T3: the sentry-triage
# lane (bin/sentry-triage.sh) reads each registry project's Sentry key from the
# D1 signal-key store first (sk_read, hub mode, through ss_sentry) and falls
# back to the env-file value.
#
# Drives the real bin/sentry-triage.sh in a scratch harness with the real seed
# row catalog/signal-sources.d/project-6-os.json. The hub credentials are in
# the scratch env/global.env, which the lane loads. SENTRY_TRIAGE_FIXTURE stubs
# st_list_issues: it logs "<org> <slug> <token>" and answers []. The fake curl
# (tests/fixtures/bh-9840/fake-curl) answers the hub read. 0 network calls.
#
#   T1 a store row: the project-6-os pass lists with the store org and token;
#      summary line project=project-6-os issues=0
#   T2 the store answers 404, the token in $H/env/project-6-os.env: the env token
#   T3 neither: the log line "project=project-6-os: SENTRY_MK_API_TOKEN unset;
#      nothing read", 0 list calls
#
# Run: HARNESS_TEST_SANDBOX=1 bash tests/sentry-triage-store.bh-9840-test.sh
set -uo pipefail
. "$(dirname "$0")/lib/scratch.sh" || exit 1
DIR=$(cd "$(dirname "$0")/.." && pwd)
command -v jq >/dev/null 2>&1 || { echo "sentry-triage-store: jq is required"; exit 1; }
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); }
bad() { FAIL=$((FAIL+1)); echo "FAIL: $1"; }
check() { if eval "$2"; then ok; else bad "$1"; fi; }

H="$T/h"; export FX="$T/fx"
mkdir -p "$H/env" "$H/catalog/prompts" "$T/fakebin" "$FX"
scratch_install_closure bin/sentry-triage.sh "$H" >/dev/null || bad "closure install failed"
cp -r "$DIR/catalog/signal-sources.d" "$H/catalog/" 2>/dev/null
cp "$DIR/catalog/prompts/sentry-triage.md" "$H/catalog/prompts/" 2>/dev/null
cp "$DIR/tests/fixtures/bh-9840/fake-curl" "$T/fakebin/curl" && chmod +x "$T/fakebin/curl"
rm -f "$H/bin/agent-call.sh" "$H/bin/lane-alert.sh"
printf '#!/bin/bash\necho "agent-call $*" >> "$FX/ac.log"\nexit 1\n' > "$H/bin/agent-call.sh"
printf '#!/bin/bash\nprintf "%%s\\n" "$*" >> "$FX/alerts.log"\nexit 0\n' > "$H/bin/lane-alert.sh"
chmod +x "$H/bin/agent-call.sh" "$H/bin/lane-alert.sh"
check "the closure carries bin/lib/signal-keys.sh" '[ -f "$H/bin/lib/signal-keys.sh" ]'

STORE_TOK="sntryu_store-fixture-1"
ENV_TOK="mk-env-fixture-token-1"
HUB="hub-token-fixture-1"
printf 'JOBS_URL=https://jobs.example.com\nHARNESS_SECRET=harness-secret-fixture-1\nENVELOPE_HUB_TOKEN=%s\n' "$HUB" > "$H/env/global.env"

cat > "$T/fixture.sh" <<'SH'
st_list_issues() { printf '%s %s %s\n' "$ST_ORG" "$ST_PROJECT" "$ST_TOKEN" >> "$FX/list.log"; echo '[]' > "$1"; printf 200; return 0; }
job_ledger_row() { return 2; }
job_ledger_put() { return 0; }
lane_role_model() { echo stub-model; }
gh_rest_issue_list() { echo '[]'; }
SH
printf '%s\n' "# fixture fleet" "project-6-os  example-org/fixture-project-6  https://project-6.example.com  -  1  box-fixture 192.0.2.1" > "$T/fleet.conf"

NOW=1791676800
LOG="$H/logs/sentry-triage.log"
store() { printf '%s' "$2" > "$FX/hub-read.answer"; printf '%s' "$1" > "$FX/hub-read.code"; }
reset() { rm -f "$FX"/* "$LOG" "$H/env/project-6-os.env"; }
run() {
  env -u SENTRY_API_TOKEN -u SENTRY_MK_API_TOKEN -u HARNESS_ENV_DIR -u SIGNAL_SOURCES_DIR \
    -u ENVELOPE_HUB_TOKEN -u LANE_RUN_ID -u WEB_VAULT_RUN_TOKEN -u WEB_VAULT_MACHINE -u FLY_MACHINE_ID -u SIGNAL_KEYS_TIMEOUT_S \
    HARNESS="$H" PATH="$T/fakebin:$PATH" HARNESS_TEST_SANDBOX=1 SENTRY_TRIAGE_NOW="$NOW" \
    SENTRY_TRIAGE_FIXTURE="$T/fixture.sh" FLEET_CONF="$T/fleet.conf" HARNESS_REPO=example-org/harness-fixture \
    JOBS_BOX=box-fixture "$@" bash "$H/bin/sentry-triage.sh" > "$T/out" 2>&1
  echo $? > "$T/rc"
}
n()     { if [ -f "$FX/curl.log" ]; then grep -c "^CALL $1 " "$FX/curl.log"; else echo 0; fi; }
lists() { if [ -f "$FX/list.log" ]; then wc -l < "$FX/list.log"; else echo 0; fi; }

# ── T1: a store row ─────────────────────────────────────────────────────────
reset
store 200 "$(jq -nc --arg v "$STORE_TOK" '{kind: "sentry", fields: {org: "store-org-fixture", project: "project-6-os"}, value: $v}')"
run
check "T1 rc 0 [$(head -c 300 "$T/out")]" '[ "$(cat "$T/rc")" = 0 ]'
check "T1 one hub read for project-6-os sentry ($(n hub-read))" '[ "$(n hub-read)" = 1 ] && [ "$(sed -n "s/^BODY //p" "$FX/curl.log" | head -1 | jq -c "{project, kind}")" = "{\"project\":\"project-6-os\",\"kind\":\"sentry\"}" ]'
check "T1 the hub token from global.env" 'grep -qx "HDR x-envelope-hub-token: $HUB" "$FX/curl.log"'
check "T1 the list uses the store org and token [$(cat "$FX/list.log" 2>/dev/null)]" '[ "$(cat "$FX/list.log" 2>/dev/null)" = "store-org-fixture project-6-os $STORE_TOK" ]'
check "T1 the summary line [$(grep project=project-6-os "$LOG" 2>/dev/null)]" 'grep -q " sentry-triage project=project-6-os issues=0 " "$LOG"'

# ── T2: the store has no row, the env file has the token ───────────────────
reset
store 404 '{"error":"refused","why":"no_entry"}'
printf 'export SENTRY_MK_API_TOKEN="%s"\n' "$ENV_TOK" > "$H/env/project-6-os.env"
run
check "T2 rc 0" '[ "$(cat "$T/rc")" = 0 ]'
check "T2 one hub read ($(n hub-read))" '[ "$(n hub-read)" = 1 ]'
check "T2 the list uses the registry org and the env token [$(cat "$FX/list.log" 2>/dev/null)]" '[ "$(cat "$FX/list.log" 2>/dev/null)" = "project-6-llc project-6-os $ENV_TOK" ]'
check "T2 the summary line" 'grep -q " sentry-triage project=project-6-os issues=0 " "$LOG"'

# ── T3: neither ─────────────────────────────────────────────────────────────
reset
store 404 '{"error":"refused","why":"no_entry"}'
run
check "T3 rc 0" '[ "$(cat "$T/rc")" = 0 ]'
check "T3 the log line [$(grep project=project-6-os "$LOG" 2>/dev/null)]" 'grep -q " sentry-triage project=project-6-os: SENTRY_MK_API_TOKEN unset; nothing read$" "$LOG"'
check "T3 0 list calls ($(lists))" '[ "$(lists)" = 0 ]'
check "T3 no store token in the log" '! grep -qF "$STORE_TOK" "$LOG"'

echo "sentry-triage-store: $PASS passed, $FAIL failed"
[ "$FAIL" = 0 ]
