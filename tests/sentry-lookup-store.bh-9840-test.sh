#!/bin/bash
# tests/sentry-lookup-store.bh-9840-test.sh — BH-9840 T2/T3: bin/sentry-lookup.sh
# "<terms>" <project> reads the project's Sentry key from the D1 signal-key
# store first (bin/lib/signal-keys.sh sk_read, through ss_sentry in
# bin/lib/signal-source.sh) and falls back to the env-file value.
#
# Drives the real bin/sentry-lookup.sh with the real seed row
# catalog/signal-sources.d/project-6-os.json. The hub credentials are in the
# environment. tests/fixtures/bh-9840/fake-curl answers the hub read and Sentry.
# 0 real network calls.
#
#   S1 store only: the Sentry call carries the store token, org project-6-llc
#   S2 store and env: the store org and token win
#   S3 neither (hub read 404, env unset): the one-line notice, rc 0, 0 Sentry calls
#   S4 the store refuses (403) and the env token is set: the env token
#   S5 a slug with no registry row (project-5): 0 store calls, the global token
#   S6 a store org "Bad Org": the env token, one stderr line that names org
#   S7 no hub credentials at all: 0 store calls, the env token (the #9799 path)
#
# Run: HARNESS_TEST_SANDBOX=1 bash tests/sentry-lookup-store.bh-9840-test.sh
set -uo pipefail
. "$(dirname "$0")/lib/scratch.sh" || exit 1
DIR=$(cd "$(dirname "$0")/.." && pwd)
command -v jq >/dev/null 2>&1 || { echo "sentry-lookup-store: jq is required"; exit 1; }
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); }
bad() { FAIL=$((FAIL+1)); echo "FAIL: $1"; }
check() { if eval "$2"; then ok; else bad "$1"; fi; }

H="$T/h"; export FX="$T/fx"
mkdir -p "$H/env" "$H/catalog" "$T/fakebin" "$FX"
scratch_install_closure bin/sentry-lookup.sh "$H" >/dev/null || bad "closure install failed"
cp -r "$DIR/catalog/signal-sources.d" "$H/catalog/" 2>/dev/null
cp "$DIR/tests/fixtures/bh-9840/fake-curl" "$T/fakebin/curl" && chmod +x "$T/fakebin/curl"
check "the closure carries bin/lib/signal-keys.sh" '[ -f "$H/bin/lib/signal-keys.sh" ]'

STORE_TOK="sntryu_store-fixture-1"
ENV_TOK="mk-env-fixture-token-1"
GL_TOK="global-sentry-fixture-token-1"
HUB="hub-token-fixture-1"

store() { # store <code> <json>
  printf '%s' "$2" > "$FX/hub-read.answer"; printf '%s' "$1" > "$FX/hub-read.code"
}
reset() {
  rm -f "$FX"/*.answer "$FX"/*.code "$FX"/*.rc
  jq -nc '[{shortId: "project-6-os-24", count: "43", lastSeen: "2026-11-17T10:00:00Z", title: "URIError: URI malformed", permalink: "https://sentry.example.com/issues/24/"}]' > "$FX/sentry.answer"
}
run() { # run <env...> -- <args...>
  local -a e=()
  while [ "$1" != -- ]; do e+=("$1"); shift; done; shift
  rm -f "$FX/curl.log"
  env -u SENTRY_MK_API_TOKEN -u SENTRY_API_TOKEN -u SENTRY_ORG -u HARNESS_ENV_DIR \
    -u ENVELOPE_HUB_TOKEN -u LANE_RUN_ID -u WEB_VAULT_RUN_TOKEN -u WEB_VAULT_MACHINE -u FLY_MACHINE_ID -u SIGNAL_KEYS_TIMEOUT_S \
    HARNESS="$H" PATH="$T/fakebin:$PATH" HARNESS_TEST_SANDBOX=1 \
    JOBS_URL=https://jobs.example.com HARNESS_SECRET=harness-secret-fixture-1 "${e[@]}" \
    bash "$H/bin/sentry-lookup.sh" "$@" > "$T/out" 2> "$T/err"
  echo $? > "$T/rc"
}
n()    { if [ -f "$FX/curl.log" ]; then grep -c "^CALL $1 " "$FX/curl.log"; else echo 0; fi; }
surl() { sed -n 's/^CALL sentry GET //p' "$FX/curl.log" 2>/dev/null | head -1; }
sauth() { awk '/^CALL /{s=($2=="sentry")} s && /^HDR Authorization: /{sub(/^HDR Authorization: /,""); print; exit}' "$FX/curl.log" 2>/dev/null; }

# ── S1: the store only ──────────────────────────────────────────────────────
reset
store 200 "$(jq -nc --arg v "$STORE_TOK" '{kind: "sentry", fields: {org: "project-6-llc", project: "project-6-os"}, value: $v}')"
run ENVELOPE_HUB_TOKEN="$HUB" -- "URIError" project-6-os
check "S1 rc 0 [$(cat "$T/rc")]" '[ "$(cat "$T/rc")" = 0 ]'
check "S1 one hub read, one Sentry call ($(n hub-read)/$(n sentry))" '[ "$(n hub-read)" = 1 ] && [ "$(n sentry)" = 1 ]'
check "S1 the hub read asks project-6-os sentry" '[ "$(sed -n "s/^BODY //p" "$FX/curl.log" | head -1 | jq -c "{project, kind}")" = "{\"project\":\"project-6-os\",\"kind\":\"sentry\"}" ]'
check "S1 the store token [$(sauth)]" '[ "$(sauth)" = "Bearer $STORE_TOK" ]'
check "S1 org project-6-llc, project project-6-os [$(surl)]" '[[ "$(surl)" == https://sentry.io/api/0/organizations/project-6-llc/issues/\?*"&project=project-6-os" ]]'
check "S1 the output line [$(cat "$T/out")]" '[ "$(cat "$T/out")" = "project-6-os-24  events=43  last=2026-11-17T10:00:00Z  URIError: URI malformed  https://sentry.example.com/issues/24/" ]'
check "S1 no stderr [$(cat "$T/err")]" '[ ! -s "$T/err" ]'

# ── S2: the store and the env: the store wins as a whole ───────────────────
reset
store 200 "$(jq -nc --arg v "$STORE_TOK" '{kind: "sentry", fields: {org: "store-org-fixture", project: "store-app-fixture"}, value: $v}')"
run ENVELOPE_HUB_TOKEN="$HUB" SENTRY_MK_API_TOKEN="$ENV_TOK" -- "URIError" project-6-os
check "S2 the store org and slug [$(surl)]" '[[ "$(surl)" == https://sentry.io/api/0/organizations/store-org-fixture/issues/\?*"&project=store-app-fixture" ]]'
check "S2 the store token [$(sauth)]" '[ "$(sauth)" = "Bearer $STORE_TOK" ]'
check "S2 the env token is not sent" '! grep -qF "$ENV_TOK" "$FX/curl.log"'

# ── S3: neither ─────────────────────────────────────────────────────────────
reset
store 404 '{"error":"refused","why":"no_entry"}'
run ENVELOPE_HUB_TOKEN="$HUB" SENTRY_API_TOKEN="$GL_TOK" -- "URIError" project-6-os
check "S3 rc 0" '[ "$(cat "$T/rc")" = 0 ]'
check "S3 exactly the notice [$(cat "$T/out")]" '[ "$(cat "$T/out")" = "(sentry lookup unavailable — SENTRY_MK_API_TOKEN unset for project-6-os)" ]'
check "S3 0 Sentry calls ($(n sentry)), 1 hub read" '[ "$(n sentry)" = 0 ] && [ "$(n hub-read)" = 1 ]'
check "S3 a 404 is silent [$(cat "$T/err")]" '[ ! -s "$T/err" ]'

# ── S4: the store refuses, the env token is set ────────────────────────────
reset
store 403 '{"error":"refused","why":"bad_hub_token"}'
run ENVELOPE_HUB_TOKEN="$HUB" SENTRY_MK_API_TOKEN="$ENV_TOK" -- "URIError" project-6-os
check "S4 rc 0" '[ "$(cat "$T/rc")" = 0 ]'
check "S4 the env token [$(sauth)]" '[ "$(sauth)" = "Bearer $ENV_TOK" ]'
check "S4 the registry org [$(surl)]" '[[ "$(surl)" == */organizations/project-6-llc/issues/\?*"&project=project-6-os" ]]'
check "S4 one stderr line names the refusal [$(cat "$T/err")]" '[ "$(cat "$T/err")" = "signal-keys: refused bad_hub_token" ]'
check "S4 the output line" '[[ "$(cat "$T/out")" == project-6-os-24* ]]'

# ── S5: a slug with no registry row: no store call ─────────────────────────
reset
store 200 "$(jq -nc --arg v "$STORE_TOK" '{kind: "sentry", fields: {org: "store-org-fixture", project: "project-5"}, value: $v}')"
run ENVELOPE_HUB_TOKEN="$HUB" SENTRY_API_TOKEN="$GL_TOK" -- "x" project-5
check "S5 0 store calls ($(n hub-read))" '[ "$(n hub-read)" = 0 ]'
check "S5 the global org and token [$(surl)] [$(sauth)]" '[[ "$(surl)" == */organizations/operator/issues/\?*"&project=project-5" ]] && [ "$(sauth)" = "Bearer $GL_TOK" ]'

# ── S6: a bad store field: the env token ───────────────────────────────────
reset
store 200 "$(jq -nc --arg v "$STORE_TOK" '{kind: "sentry", fields: {org: "Bad Org", project: "project-6-os"}, value: $v}')"
run ENVELOPE_HUB_TOKEN="$HUB" SENTRY_MK_API_TOKEN="$ENV_TOK" -- "URIError" project-6-os
check "S6 the env token [$(sauth)]" '[ "$(sauth)" = "Bearer $ENV_TOK" ]'
check "S6 the registry org [$(surl)]" '[[ "$(surl)" == */organizations/project-6-llc/issues/* ]]'
check "S6 one stderr line names org, no value [$(cat "$T/err")]" '[ "$(wc -l < "$T/err")" = 1 ] && grep -q "store row has a bad org" "$T/err" && ! grep -qF "$STORE_TOK" "$T/err"'
store 200 '{"kind":"sentry","fields":{"org":"project-6-llc","project":"project-6-os"},"value":""}'
run ENVELOPE_HUB_TOKEN="$HUB" SENTRY_MK_API_TOKEN="$ENV_TOK" -- "URIError" project-6-os
check "S6 an empty store value: the env token [$(sauth)]" '[ "$(sauth)" = "Bearer $ENV_TOK" ]'

# ── S7: no hub credentials: the #9799 path, no store call ──────────────────
reset
run SENTRY_MK_API_TOKEN="$ENV_TOK" -- "URIError" project-6-os
check "S7 0 store calls, the env token" '[ "$(n hub-read)" = 0 ] && [ "$(n read)" = 0 ] && [ "$(sauth)" = "Bearer $ENV_TOK" ]'

# ── no store token on stdout or stderr ─────────────────────────────────────
reset
store 200 "$(jq -nc --arg v "$STORE_TOK" '{kind: "sentry", fields: {org: "project-6-llc", project: "project-6-os"}, value: $v}')"
run ENVELOPE_HUB_TOKEN="$HUB" -- "URIError" project-6-os
check "the store token and hub token are not printed" '! grep -qF "$STORE_TOK" "$T/out" "$T/err" && ! grep -qF "$HUB" "$T/out" "$T/err"'

echo "sentry-lookup-store: $PASS passed, $FAIL failed"
[ "$FAIL" = 0 ]
