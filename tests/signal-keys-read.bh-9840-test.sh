#!/bin/bash
# tests/signal-keys-read.bh-9840-test.sh — BH-9840 T1: sk_read <project> <kind>
# (bin/lib/signal-keys.sh) reads one signal key from the D1 store: the lane
# route with the run token on a lane-run machine, the hub route with the hub
# token on the hub, and no request at all otherwise.
#
# tests/fixtures/bh-9840/fake-curl is first on PATH: it logs the url, the
# header names and values, the body and the argv to $FX/curl.log and answers
# $FX/<route>.answer with $FX/<route>.code. 0 real network calls.
#
#   K1 hub mode: /api/signal-keys/hub-read, body {project, kind}, x-envelope-hub-token
#   K2 lane mode: /api/signal-keys/read, run_id 42, machine, x-web-vault-run-token
#   K3 lane AND hub credentials: the lane route wins
#   K4 no credentials, and the near misses: rc 3, 0 calls
#   K5 the hub credentials only in $H/env/global.env: the hub read is sent
#   K6 the answers: 404 no_entry rc 3 silent; 403/503 refused rc 1; 500; curl 7; value null
#   K7 the value and every token are on no argv, no stdout, no stderr
#   K8 SIGNAL_KEYS_TIMEOUT_S: 3 -> -m 3; 0 and abc -> -m 8
#   K9 a hub token with a quote: rc 3, 0 calls
#   R  the knob row in catalog/lanes.d/_lib.signal-keys.json
#
# Run: HARNESS_TEST_SANDBOX=1 bash tests/signal-keys-read.bh-9840-test.sh
set -uo pipefail
. "$(dirname "$0")/lib/scratch.sh" || exit 1
DIR=$(cd "$(dirname "$0")/.." && pwd)
command -v jq >/dev/null 2>&1 || { echo "signal-keys-read: jq is required"; exit 1; }
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); }
bad() { FAIL=$((FAIL+1)); echo "FAIL: $1"; }
check() { if eval "$2"; then ok; else bad "$1"; fi; }

for f in "$DIR/bin/lib/signal-keys.sh" "$DIR/catalog/lanes.d/_lib.signal-keys.json" "$DIR/tests/fixtures/bh-9840/fake-curl"; do
  [ -f "$f" ] && ok || bad "missing $f"
done

H="$T/h"; export FX="$T/fx"
mkdir -p "$H/env" "$T/fakebin" "$FX"
scratch_install_closure bin/lib/signal-keys.sh "$H" >/dev/null || bad "closure install failed"
cp "$DIR/tests/fixtures/bh-9840/fake-curl" "$T/fakebin/curl" && chmod +x "$T/fakebin/curl"

HUB="hub-token-fixture-1"
RUN="run-token-fixture-1"
SEC="harness-secret-fixture-1"
VAL="sntryu_store-fixture-value-1"
CONF=(JOBS_URL=https://jobs.example.com HARNESS_SECRET="$SEC")

ans() { # ans <route> <code> <json>
  printf '%s' "$3" > "$FX/$1.answer"; printf '%s' "$2" > "$FX/$1.code"
}
reset() {
  rm -f "$FX"/*.answer "$FX"/*.code "$FX"/*.rc "$H/env/global.env"
  ans hub-read 200 "$(jq -nc --arg v "$VAL" '{kind: "sentry", fields: {org: "example-org", project: "example-app"}, value: $v}')"
  ans read 200 "$(jq -nc --arg v "$VAL" '{kind: "sentry", fields: {org: "example-org", project: "example-app"}, value: $v}')"
}
sk() { # sk <env...> -- <project> <kind>
  local -a e=()
  while [ "$1" != -- ]; do e+=("$1"); shift; done; shift
  rm -f "$FX/curl.log" "$FX/v" "$FX/f"
  env -u ENVELOPE_HUB_TOKEN -u LANE_RUN_ID -u WEB_VAULT_RUN_TOKEN -u WEB_VAULT_MACHINE -u FLY_MACHINE_ID \
    -u JOBS_URL -u HARNESS_SECRET -u SIGNAL_KEYS_TIMEOUT_S -u HARNESS_ENV_DIR \
    HARNESS="$H" PATH="$T/fakebin:$PATH" HARNESS_TEST_SANDBOX=1 "${e[@]}" \
    bash -c '. "$HARNESS/bin/lib/signal-keys.sh" || exit 9
             rc=0; sk_read "$@" || rc=$?
             printf "%s" "${SK_VALUE-<unset>}" > "$FX/v"; printf "%s" "${SK_FIELDS-<unset>}" > "$FX/f"
             exit "$rc"' _ "$@" > "$T/out" 2> "$T/err"
  echo $? > "$T/rc"
}
rc()    { cat "$T/rc"; }
calls() { if [ -f "$FX/curl.log" ]; then grep -c '^CALL ' "$FX/curl.log"; else echo 0; fi; }
call()  { sed -n 's/^CALL //p' "$FX/curl.log" 2>/dev/null | head -1; }
body()  { sed -n 's/^BODY //p' "$FX/curl.log" 2>/dev/null | head -1; }
hdr()   { sed -n "s/^HDR $1: //p" "$FX/curl.log" 2>/dev/null | head -1; }
argv()  { sed -n 's/^ARGV //p' "$FX/curl.log" 2>/dev/null; }

# ── K1: hub mode ─────────────────────────────────────────────────────────────
reset
sk "${CONF[@]}" ENVELOPE_HUB_TOKEN="$HUB" -- project-6-os sentry
check "K1 rc 0 [$(rc)] [$(cat "$T/err")]" '[ "$(rc)" = 0 ]'
check "K1 one call ($(calls))" '[ "$(calls)" = 1 ]'
check "K1 POST hub-read [$(call)]" '[ "$(call)" = "hub-read POST https://jobs.example.com/api/signal-keys/hub-read" ]'
check "K1 body {project, kind} [$(body)]" '[ "$(body | jq -c "{project, kind}")" = "{\"project\":\"project-6-os\",\"kind\":\"sentry\"}" ] && [ "$(body | jq -r "has(\"run_id\")")" = false ]'
check "K1 x-envelope-hub-token header" '[ "$(hdr x-envelope-hub-token)" = "$HUB" ]'
check "K1 the bearer" '[ "$(hdr authorization)" = "Bearer $SEC" ]'
check "K1 no run-token header" '[ -z "$(hdr x-web-vault-run-token)" ]'
check "K1 SK_VALUE [$(cat "$FX/v")]" '[ "$(cat "$FX/v")" = "$VAL" ]'
check "K1 SK_FIELDS [$(cat "$FX/f")]" '[ "$(jq -r .org "$FX/f")" = example-org ] && [ "$(jq -r .project "$FX/f")" = example-app ]'

# ── K2: lane mode ────────────────────────────────────────────────────────────
reset
sk "${CONF[@]}" LANE_RUN_ID=42 WEB_VAULT_RUN_TOKEN="$RUN" WEB_VAULT_MACHINE=machine-fixture-1 -- project-6-os posthog
check "K2 rc 0 [$(rc)] [$(cat "$T/err")]" '[ "$(rc)" = 0 ]'
check "K2 POST read [$(call)]" '[ "$(call)" = "read POST https://jobs.example.com/api/signal-keys/read" ]'
check "K2 body run_id 42 + machine [$(body)]" '[ "$(body | jq -c "{project, kind, run_id, machine}")" = "{\"project\":\"project-6-os\",\"kind\":\"posthog\",\"run_id\":42,\"machine\":\"machine-fixture-1\"}" ]'
check "K2 x-web-vault-run-token header" '[ "$(hdr x-web-vault-run-token)" = "$RUN" ]'
check "K2 no hub header" '[ -z "$(hdr x-envelope-hub-token)" ]'
sk "${CONF[@]}" LANE_RUN_ID=42 WEB_VAULT_RUN_TOKEN="$RUN" FLY_MACHINE_ID=fly-fixture-2 -- project-6-os sentry
check "K2 FLY_MACHINE_ID is the machine" '[ "$(body | jq -r .machine)" = fly-fixture-2 ]'

# ── K3: lane AND hub credentials: the lane route wins ───────────────────────
reset
sk "${CONF[@]}" ENVELOPE_HUB_TOKEN="$HUB" LANE_RUN_ID=42 WEB_VAULT_RUN_TOKEN="$RUN" WEB_VAULT_MACHINE=machine-fixture-1 -- project-6-os sentry
check "K3 one call, the lane route [$(call)]" '[ "$(calls)" = 1 ] && [ "$(call)" = "read POST https://jobs.example.com/api/signal-keys/read" ]'
check "K3 the hub token is not sent" '[ -z "$(hdr x-envelope-hub-token)" ] && ! grep -qF "$HUB" "$FX/curl.log"'

# ── K4: no credentials, and the near misses ─────────────────────────────────
reset
sk "${CONF[@]}" -- project-6-os sentry
check "K4 none: rc 3, 0 calls [$(rc)/$(calls)]" '[ "$(rc)" = 3 ] && [ "$(calls)" = 0 ]'
check "K4 none: SK_VALUE empty" '[ -z "$(cat "$FX/v")" ]'
for miss in "LANE_RUN_ID=0" "LANE_RUN_ID=abc" "LANE_RUN_ID=12345678901234567"; do
  sk "${CONF[@]}" "$miss" WEB_VAULT_RUN_TOKEN="$RUN" WEB_VAULT_MACHINE=machine-fixture-1 -- project-6-os sentry
  check "K4 $miss: rc 3, 0 calls [$(rc)/$(calls)]" '[ "$(rc)" = 3 ] && [ "$(calls)" = 0 ]'
done
sk "${CONF[@]}" LANE_RUN_ID=42 WEB_VAULT_RUN_TOKEN="$RUN" -- project-6-os sentry
check "K4 run token but no machine: rc 3, 0 calls" '[ "$(rc)" = 3 ] && [ "$(calls)" = 0 ]'
sk "${CONF[@]}" LANE_RUN_ID=42 WEB_VAULT_MACHINE=machine-fixture-1 -- project-6-os sentry
check "K4 machine but no run token: rc 3, 0 calls" '[ "$(rc)" = 3 ] && [ "$(calls)" = 0 ]'
sk "${CONF[@]}" ENVELOPE_HUB_TOKEN="   " -- project-6-os sentry
check "K4 hub token of spaces: rc 3, 0 calls" '[ "$(rc)" = 3 ] && [ "$(calls)" = 0 ]'
sk JOBS_URL=https://jobs.example.com ENVELOPE_HUB_TOKEN="$HUB" -- project-6-os sentry
check "K4 no HARNESS_SECRET: rc 3, 0 calls" '[ "$(rc)" = 3 ] && [ "$(calls)" = 0 ]'
sk HARNESS_SECRET="$SEC" ENVELOPE_HUB_TOKEN="$HUB" -- project-6-os sentry
check "K4 no JOBS_URL: rc 3, 0 calls" '[ "$(rc)" = 3 ] && [ "$(calls)" = 0 ]'
sk "${CONF[@]}" ENVELOPE_HUB_TOKEN="$HUB" -- project-6-os
check "K4 one argument: rc 2, 0 calls" '[ "$(rc)" = 2 ] && [ "$(calls)" = 0 ]'
sk "${CONF[@]}" ENVELOPE_HUB_TOKEN="$HUB" -- "Bad Project" sentry
check "K4 a bad project name: rc 2, 0 calls" '[ "$(rc)" = 2 ] && [ "$(calls)" = 0 ]'

# ── K5: the hub credentials only in global.env ──────────────────────────────
reset
printf 'export JOBS_URL="https://jobs.example.com"\nHARNESS_SECRET=harness-secret-fixture-1\nexport ENVELOPE_HUB_TOKEN="hub-token-fixture-1"\nX=$(touch %s/sourced)\n' "$T" > "$H/env/global.env"
sk -- project-6-os sentry
check "K5 rc 0 [$(rc)] [$(cat "$T/err")]" '[ "$(rc)" = 0 ]'
check "K5 hub read sent with the file token [$(call)]" '[ "$(call)" = "hub-read POST https://jobs.example.com/api/signal-keys/hub-read" ] && [ "$(hdr x-envelope-hub-token)" = "$HUB" ] && [ "$(hdr authorization)" = "Bearer $SEC" ]'
check "K5 global.env is parsed, never sourced" '[ ! -e "$T/sourced" ]'
sk ENVELOPE_HUB_TOKEN=hub-env-fixture-2 -- project-6-os sentry
check "K5 the process env wins over the file" '[ "$(hdr x-envelope-hub-token)" = hub-env-fixture-2 ]'
rm -f "$H/env/global.env"

# ── K6: the answers ─────────────────────────────────────────────────────────
reset; ans hub-read 404 '{"error":"refused","why":"no_entry"}'
sk "${CONF[@]}" ENVELOPE_HUB_TOKEN="$HUB" -- project-6-os sentry
check "K6 404 no_entry: rc 3, empty stderr [$(rc)] [$(cat "$T/err")]" '[ "$(rc)" = 3 ] && [ ! -s "$T/err" ] && [ -z "$(cat "$FX/v")" ]'
ans hub-read 403 '{"error":"refused","why":"wrong_project"}'
sk "${CONF[@]}" ENVELOPE_HUB_TOKEN="$HUB" -- project-6-os sentry
check "K6 403: rc 1, refused wrong_project [$(cat "$T/err")]" '[ "$(rc)" = 1 ] && [ "$(cat "$T/err")" = "signal-keys: refused wrong_project" ]'
ans hub-read 503 '{"error":"refused","why":"decrypt_failed"}'
sk "${CONF[@]}" ENVELOPE_HUB_TOKEN="$HUB" -- project-6-os sentry
check "K6 503: rc 1, refused decrypt_failed" '[ "$(rc)" = 1 ] && [ "$(cat "$T/err")" = "signal-keys: refused decrypt_failed" ]'
ans hub-read 500 '{"error":"boom"}'
sk "${CONF[@]}" ENVELOPE_HUB_TOKEN="$HUB" -- project-6-os sentry
check "K6 500 with no why: rc 1, http 500 [$(cat "$T/err")]" '[ "$(rc)" = 1 ] && [ "$(cat "$T/err")" = "signal-keys: http 500" ]'
reset; echo 7 > "$FX/hub-read.rc"
sk "${CONF[@]}" ENVELOPE_HUB_TOKEN="$HUB" -- project-6-os sentry
check "K6 curl exit 7: rc 1, worker unreachable [$(cat "$T/err")]" '[ "$(rc)" = 1 ] && [ "$(cat "$T/err")" = "signal-keys: worker unreachable" ]'
reset; ans hub-read 200 '{"kind":"sentry","fields":{},"value":null}'
sk "${CONF[@]}" ENVELOPE_HUB_TOKEN="$HUB" -- project-6-os sentry
check "K6 200 value null: rc 1, no value [$(cat "$T/err")]" '[ "$(rc)" = 1 ] && [ "$(cat "$T/err")" = "signal-keys: answer has no value" ] && [ -z "$(cat "$FX/v")" ]'
ans hub-read 200 '{"kind":"sentry","fields":"x","value":"v-fixture"}'
sk "${CONF[@]}" ENVELOPE_HUB_TOKEN="$HUB" -- project-6-os sentry
check "K6 200 fields not an object: rc 1" '[ "$(rc)" = 1 ]'

# ── K7: no value and no token on any argv, stdout or stderr ────────────────
reset
sk "${CONF[@]}" ENVELOPE_HUB_TOKEN="$HUB" -- project-6-os sentry
ALL="$(argv; cat "$T/out" "$T/err")"
check "K7 hub: no token, no secret, no value on argv or output" '! grep -qF "$HUB" <<<"$ALL" && ! grep -qF "$SEC" <<<"$ALL" && ! grep -qF "$VAL" <<<"$ALL"'
sk "${CONF[@]}" LANE_RUN_ID=42 WEB_VAULT_RUN_TOKEN="$RUN" WEB_VAULT_MACHINE=machine-fixture-1 -- project-6-os sentry
ALL="$(argv; cat "$T/out" "$T/err")"
check "K7 lane: no run token, no value on argv or output" '! grep -qF "$RUN" <<<"$ALL" && ! grep -qF "$SEC" <<<"$ALL" && ! grep -qF "$VAL" <<<"$ALL"'
check "K7 the answer is written to no file under the harness" '! grep -rqF "$VAL" "$H"'

# ── K8: the timeout knob ────────────────────────────────────────────────────
reset
sk "${CONF[@]}" ENVELOPE_HUB_TOKEN="$HUB" SIGNAL_KEYS_TIMEOUT_S=3 -- project-6-os sentry
check "K8 =3 -> -m 3 [$(argv)]" 'grep -q -- " -m 3 " <<<"$(argv) "'
for v in 0 abc 61; do
  sk "${CONF[@]}" ENVELOPE_HUB_TOKEN="$HUB" SIGNAL_KEYS_TIMEOUT_S="$v" -- project-6-os sentry
  check "K8 =$v -> -m 8" 'grep -q -- " -m 8 " <<<"$(argv) "'
done
sk "${CONF[@]}" ENVELOPE_HUB_TOKEN="$HUB" -- project-6-os sentry
check "K8 unset -> -m 8" 'grep -q -- " -m 8 " <<<"$(argv) "'

# ── K9: a credential with a quote, a backslash or a newline ────────────────
reset
sk "${CONF[@]}" ENVELOPE_HUB_TOKEN='hub"fixture' -- project-6-os sentry
check "K9 hub token with a quote: rc 3, 0 calls" '[ "$(rc)" = 3 ] && [ "$(calls)" = 0 ]'
sk "${CONF[@]}" ENVELOPE_HUB_TOKEN='hub\fixture' -- project-6-os sentry
check "K9 hub token with a backslash: rc 3, 0 calls" '[ "$(rc)" = 3 ] && [ "$(calls)" = 0 ]'
sk JOBS_URL=https://jobs.example.com HARNESS_SECRET=$'sec\nfixture' ENVELOPE_HUB_TOKEN="$HUB" -- project-6-os sentry
check "K9 secret with a newline: rc 3, 0 calls" '[ "$(rc)" = 3 ] && [ "$(calls)" = 0 ]'
sk "${CONF[@]}" LANE_RUN_ID=42 WEB_VAULT_RUN_TOKEN='run"fixture' WEB_VAULT_MACHINE=machine-fixture-1 -- project-6-os sentry
check "K9 run token with a quote: rc 3, 0 calls" '[ "$(rc)" = 3 ] && [ "$(calls)" = 0 ]'

# ── R: the knob row ─────────────────────────────────────────────────────────
KR="$DIR/catalog/lanes.d/_lib.signal-keys.json"
check "R the knob: SIGNAL_KEYS_TIMEOUT_S int 8 1..60" \
  '[ "$(jq -r ".libs[] | select(.id == \"signal-keys\") | .knobs[] | select(.env == \"SIGNAL_KEYS_TIMEOUT_S\") | [.type, .default, .min, .max] | map(tostring) | join(\" \")" "$KR" 2>/dev/null)" = "int 8 1 60" ]'
check "R the lib file is bin/lib/signal-keys.sh" '[ "$(jq -r ".libs[0].file" "$KR" 2>/dev/null)" = bin/lib/signal-keys.sh ]'

echo "signal-keys-read: $PASS passed, $FAIL failed"
[ "$FAIL" = 0 ]
