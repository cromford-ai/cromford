#!/bin/bash
# tests/posthog-lookup-store.bh-9840-test.sh — BH-9840 T2/T3: bin/posthog-lookup.sh
# <project> --report web-vitals reads the project's PostHog key from the D1
# signal-key store first (sk_read through ss_posthog) and falls back to the
# env-file value. The registry filter is kept.
#
# Drives the real bin/posthog-lookup.sh with the real seed row
# catalog/signal-sources.d/project-6-os.json and the hub credentials in the
# environment. tests/fixtures/bh-9840/fake-curl answers the hub read and
# PostHog. 0 real network calls.
#
#   P1 store only: POST to the store host / project id with the store key; the
#      registry filter properties.app = 'project-6' is in the query
#   P2 store and env: the store key and project id win
#   P3 neither: exactly the one-line notice, rc 0
#   P4 a store host on http://: the env key and the registry host
#   P5 the store key is on no argv (the watchdog_curl fd config) and in no output
#   P6 no hub credentials: 0 store calls, the env key (the #9799 path)
#
# Run: HARNESS_TEST_SANDBOX=1 bash tests/posthog-lookup-store.bh-9840-test.sh
set -uo pipefail
. "$(dirname "$0")/lib/scratch.sh" || exit 1
DIR=$(cd "$(dirname "$0")/.." && pwd)
command -v jq >/dev/null 2>&1 || { echo "posthog-lookup-store: jq is required"; exit 1; }
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); }
bad() { FAIL=$((FAIL+1)); echo "FAIL: $1"; }
check() { if eval "$2"; then ok; else bad "$1"; fi; }

H="$T/h"; export FX="$T/fx"
mkdir -p "$H/env" "$H/catalog" "$T/fakebin" "$FX"
scratch_install_closure bin/posthog-lookup.sh "$H" >/dev/null || bad "closure install failed"
cp -r "$DIR/catalog/signal-sources.d" "$H/catalog/" 2>/dev/null
cp "$DIR/tests/fixtures/bh-9840/fake-curl" "$T/fakebin/curl" && chmod +x "$T/fakebin/curl"
check "the closure carries bin/lib/signal-keys.sh" '[ -f "$H/bin/lib/signal-keys.sh" ]'

STORE_KEY="phx_store-fixture-key-1"
ENV_KEY="ph-env-fixture-key-1"
HUB="hub-token-fixture-1"

store() { # store <code> <json>
  printf '%s' "$2" > "$FX/hub-read.answer"; printf '%s' "$1" > "$FX/hub-read.code"
}
store_row() { # store_row <host> <project_id>
  store 200 "$(jq -nc --arg h "$1" --arg p "$2" --arg v "$STORE_KEY" '{kind: "posthog", fields: {host: $h, project_id: $p}, value: $v}')"
}
reset() {
  rm -f "$FX"/*.answer "$FX"/*.code "$FX"/*.rc
  jq -nc '{columns: ["route", "p75_lcp_ms", "p75_cls", "p75_inp_ms", "samples"], results: [["/dashboard", 1800, 0.02, 120, 40]]}' > "$FX/posthog.answer"
}
run() { # run <env...> -- <args...>
  local -a e=()
  while [ "$1" != -- ]; do e+=("$1"); shift; done; shift
  rm -f "$FX/curl.log"
  env -u POSTHOG_MK_PERSONAL_API_KEY -u HARNESS_ENV_DIR -u POSTHOG_LOOKUP_TIMEOUT_S -u POSTHOG_LOOKUP_MAX_ROWS \
    -u POSTHOG_REPORT_API_FAILURES_H -u POSTHOG_REPORT_WEB_VITALS_D -u POSTHOG_REPORT_API_FAILURE_EVENT \
    -u ENVELOPE_HUB_TOKEN -u LANE_RUN_ID -u WEB_VAULT_RUN_TOKEN -u WEB_VAULT_MACHINE -u FLY_MACHINE_ID -u SIGNAL_KEYS_TIMEOUT_S \
    HARNESS="$H" PATH="$T/fakebin:$PATH" HARNESS_TEST_SANDBOX=1 \
    JOBS_URL=https://jobs.example.com HARNESS_SECRET=harness-secret-fixture-1 "${e[@]}" \
    bash "$H/bin/posthog-lookup.sh" "$@" > "$T/out" 2> "$T/err"
  echo $? > "$T/rc"
}
n()     { if [ -f "$FX/curl.log" ]; then grep -c "^CALL $1 " "$FX/curl.log"; else echo 0; fi; }
purl()  { sed -n 's/^CALL posthog POST //p' "$FX/curl.log" 2>/dev/null | head -1; }
pauth() { awk '/^CALL /{s=($2=="posthog")} s && /^HDR Authorization: /{sub(/^HDR Authorization: /,""); print; exit}' "$FX/curl.log" 2>/dev/null; }
pq()    { awk '/^CALL /{s=($2=="posthog")} s && /^BODY /{sub(/^BODY /,""); print; exit}' "$FX/curl.log" 2>/dev/null | jq -r '.query.query' 2>/dev/null; }

# ── P1: the store only ──────────────────────────────────────────────────────
reset; store_row https://eu.posthog.com 777001
run ENVELOPE_HUB_TOKEN="$HUB" -- project-6-os --report web-vitals
check "P1 rc 0 [$(cat "$T/rc")] [$(cat "$T/err")]" '[ "$(cat "$T/rc")" = 0 ]'
check "P1 one hub read for posthog" '[ "$(n hub-read)" = 1 ] && [ "$(sed -n "s/^BODY //p" "$FX/curl.log" | head -1 | jq -r .kind)" = posthog ]'
check "P1 POST to the store host and project id [$(purl)]" '[ "$(purl)" = "https://eu.posthog.com/api/projects/777001/query/" ]'
check "P1 the store key [$(pauth)]" '[ "$(pauth)" = "Bearer $STORE_KEY" ]'
check "P1 the registry filter is kept [$(pq)]" 'grep -qF "AND properties.app = '"'"'project-6'"'"'" <<<"$(pq)"'
check "P1 the rows print" '[ "$(head -1 "$T/out")" = "$(printf "route\tp75_lcp_ms\tp75_cls\tp75_inp_ms\tsamples")" ]'

# ── P2: the store and the env: the store key and project id win ────────────
reset; store_row https://us.posthog.com 777002
run ENVELOPE_HUB_TOKEN="$HUB" POSTHOG_MK_PERSONAL_API_KEY="$ENV_KEY" -- project-6-os --report web-vitals
check "P2 the store project id [$(purl)]" '[ "$(purl)" = "https://us.posthog.com/api/projects/777002/query/" ]'
check "P2 the store key [$(pauth)]" '[ "$(pauth)" = "Bearer $STORE_KEY" ]'
check "P2 the env key is not sent" '! grep -qF "$ENV_KEY" "$FX/curl.log"'

# ── P3: neither ─────────────────────────────────────────────────────────────
reset; store 404 '{"error":"refused","why":"no_entry"}'
run ENVELOPE_HUB_TOKEN="$HUB" -- project-6-os --report web-vitals
check "P3 rc 0" '[ "$(cat "$T/rc")" = 0 ]'
check "P3 exactly the notice [$(cat "$T/out")]" '[ "$(cat "$T/out")" = "(posthog lookup unavailable — POSTHOG_MK_PERSONAL_API_KEY unset for project-6-os)" ]'
check "P3 0 PostHog calls" '[ "$(n posthog)" = 0 ]'

# ── P4: a store host on http:// ────────────────────────────────────────────
reset; store_row http://evil.example 777003
run ENVELOPE_HUB_TOKEN="$HUB" POSTHOG_MK_PERSONAL_API_KEY="$ENV_KEY" -- project-6-os --report web-vitals
check "P4 the registry host and project id [$(purl)]" '[ "$(purl)" = "https://us.posthog.com/api/projects/598179/query/" ]'
check "P4 the env key [$(pauth)]" '[ "$(pauth)" = "Bearer $ENV_KEY" ]'
check "P4 the store key is not sent" '! grep -qF "$STORE_KEY" "$FX/curl.log"'
check "P4 one stderr line names host [$(cat "$T/err")]" '[ "$(wc -l < "$T/err")" = 1 ] && grep -q "store row has a bad host" "$T/err"'
reset; store_row https://us.posthog.com 77x
run ENVELOPE_HUB_TOKEN="$HUB" POSTHOG_MK_PERSONAL_API_KEY="$ENV_KEY" -- project-6-os --report web-vitals
check "P4 a bad store project id: the env key" '[ "$(pauth)" = "Bearer $ENV_KEY" ] && grep -q "bad project_id" "$T/err"'

# ── P5: the store key on no argv and in no output ──────────────────────────
reset; store_row https://us.posthog.com 598179
run ENVELOPE_HUB_TOKEN="$HUB" -- project-6-os --report web-vitals
ARGV=$(sed -n 's/^ARGV //p' "$FX/curl.log")
check "P5 the store key is used" '[ "$(pauth)" = "Bearer $STORE_KEY" ]'
check "P5 the store key and the hub token are on no argv" '! grep -qF "$STORE_KEY" <<<"$ARGV" && ! grep -qF "$HUB" <<<"$ARGV"'
check "P5 the store key is in no output" '! grep -qF "$STORE_KEY" "$T/out" "$T/err"'

# ── P6: no hub credentials ─────────────────────────────────────────────────
reset; store_row https://eu.posthog.com 777001
run POSTHOG_MK_PERSONAL_API_KEY="$ENV_KEY" -- project-6-os --report web-vitals
check "P6 0 store calls, the env key, the registry host" '[ "$(n hub-read)" = 0 ] && [ "$(pauth)" = "Bearer $ENV_KEY" ] && [ "$(purl)" = "https://us.posthog.com/api/projects/598179/query/" ]'

echo "posthog-lookup-store: $PASS passed, $FAIL failed"
[ "$FAIL" = 0 ]
