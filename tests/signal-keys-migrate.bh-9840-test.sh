#!/bin/bash
# tests/signal-keys-migrate.bh-9840-test.sh — BH-9840 T4: bin/signal-keys-migrate.sh
# [--force] [project] copies the env-file Sentry and PostHog keys of a project
# (default project-6-os) into the D1 signal-key store through
# POST /api/signal-keys/set. The value goes on a pipe, never on argv. A kind
# that is already in the store is skipped unless --force.
#
# tests/fixtures/bh-9840/fake-curl answers the list route
# (GET /api/signal-keys?project=) and the set route. 0 network calls.
#
#   M1 both env values, an empty store: two sets, the field bodies, the admin
#      header, exit 0, "stored project-6-os sentry key_id=1 (value not shown)"
#   M2 the secrets and the admin token are on no argv and no output line
#   M3 sentry already in the store: sentry skipped, posthog set, exit 0;
#      --force sets both
#   M4 POSTHOG_MK_PERSONAL_API_KEY unset: skip posthog, exit 1, sentry still set
#   M5 the set answers 400 {error, field: token}: refused sentry ..., exit 1
#   M6 no WEB_VAULT_ADMIN_TOKEN: not-configured, exit 3, 0 calls; the list
#      answers 500: exit 1, 0 sets; the list unreachable: exit 1, 0 sets
#   M7 bad usage: exit 2
#   M8 it never reads a store value: no /read or /hub-read call
#   M9 the key only in env/project-6-os.env and the conf only in global.env
#   M10 a cut store list (more: true) sets nothing
#   M11 curl -m is SIGNAL_KEYS_TIMEOUT_S (fallback 8), no --connect-timeout
#
# Run: HARNESS_TEST_SANDBOX=1 bash tests/signal-keys-migrate.bh-9840-test.sh
set -uo pipefail
. "$(dirname "$0")/lib/scratch.sh" || exit 1
DIR=$(cd "$(dirname "$0")/.." && pwd)
command -v jq >/dev/null 2>&1 || { echo "signal-keys-migrate: jq is required"; exit 1; }
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); }
bad() { FAIL=$((FAIL+1)); echo "FAIL: $1"; }
check() { if eval "$2"; then ok; else bad "$1"; fi; }

[ -f "$DIR/bin/signal-keys-migrate.sh" ] && ok || bad "missing bin/signal-keys-migrate.sh"

H="$T/h"; export FX="$T/fx"
mkdir -p "$H/env" "$H/catalog" "$T/fakebin" "$FX"
scratch_install_closure bin/signal-keys-migrate.sh "$H" >/dev/null || bad "closure install failed"
cp -r "$DIR/catalog/signal-sources.d" "$H/catalog/" 2>/dev/null
cp "$DIR/tests/fixtures/bh-9840/fake-curl" "$T/fakebin/curl" && chmod +x "$T/fakebin/curl"

STOK="sntryu_env-fixture-token-1"
PKEY="phx_env-fixture-key-1"
ADMIN="admin-token-fixture-1"
SEC="harness-secret-fixture-1"
HUB="hub-token-fixture-1"

setans() { # setans <kind> <code> <json>
  printf '%s' "$3" > "$FX/set.$1.answer"; printf '%s' "$2" > "$FX/set.$1.code"
}
listans() { printf '%s' "$2" > "$FX/list.answer"; printf '%s' "$1" > "$FX/list.code"; }
reset() {
  rm -f "$FX"/* "$H/env/global.env" "$H/env/project-6-os.env"
  listans 200 '{"kinds":[],"rows":[],"more":false}'
  setans sentry 200 '{"stored":true,"project":"project-6-os","kind":"sentry","key_id":1}'
  setans posthog 200 '{"stored":true,"project":"project-6-os","kind":"posthog","key_id":1}'
}
run() { # run <env...> -- <args...>
  local -a e=()
  while [ "$1" != -- ]; do e+=("$1"); shift; done; shift
  rm -f "$FX/curl.log"
  env -u SENTRY_MK_API_TOKEN -u POSTHOG_MK_PERSONAL_API_KEY -u HARNESS_ENV_DIR -u JOBS_URL -u HARNESS_SECRET \
    -u WEB_VAULT_ADMIN_TOKEN -u ENVELOPE_HUB_TOKEN -u LANE_RUN_ID -u WEB_VAULT_RUN_TOKEN -u WEB_VAULT_MACHINE \
    HARNESS="$H" PATH="$T/fakebin:$PATH" HARNESS_TEST_SANDBOX=1 "${e[@]}" \
    bash "$H/bin/signal-keys-migrate.sh" "$@" > "$T/out" 2> "$T/err"
  echo $? > "$T/rc"
}
CONF=(JOBS_URL=https://jobs.example.com HARNESS_SECRET="$SEC" WEB_VAULT_ADMIN_TOKEN="$ADMIN")
KEYS=(SENTRY_MK_API_TOKEN="$STOK" POSTHOG_MK_PERSONAL_API_KEY="$PKEY")
rc()    { cat "$T/rc"; }
n()     { if [ -f "$FX/curl.log" ]; then grep -c "^CALL $1 " "$FX/curl.log"; else echo 0; fi; }
setbody() { # setbody <kind>: the body of the set call for that kind
  sed -n 's/^BODY //p' "$FX/curl.log" 2>/dev/null | jq -c --arg k "$1" 'select(.kind? == $k)' 2>/dev/null | head -1
}

# ── M1: both env values, an empty store ────────────────────────────────────
reset
run "${CONF[@]}" "${KEYS[@]}" --
check "M1 exit 0 [$(rc)] [$(cat "$T/err")]" '[ "$(rc)" = 0 ]'
check "M1 one list GET [$(grep "^CALL list" "$FX/curl.log")]" '[ "$(n list)" = 1 ] && grep -q "^CALL list GET https://jobs.example.com/api/signal-keys?project=project-6-os$" "$FX/curl.log"'
check "M1 two sets ($(n set))" '[ "$(n set)" = 2 ]'
check "M1 the sentry body [$(setbody sentry)]" '[ "$(setbody sentry | jq -c "{project, kind, fields}")" = "$(jq -nc --arg t "$STOK" "{project: \"project-6-os\", kind: \"sentry\", fields: {org: \"project-6-llc\", project: \"project-6-os\", token: \$t}}")" ]'
check "M1 the posthog body [$(setbody posthog)]" '[ "$(setbody posthog | jq -c "{project, kind, fields}")" = "$(jq -nc --arg k "$PKEY" "{project: \"project-6-os\", kind: \"posthog\", fields: {host: \"https://us.posthog.com\", project_id: \"598179\", key: \$k}}")" ]'
check "M1 the admin header and bearer on every call" '[ "$(grep -c "^HDR x-web-vault-admin-token: $ADMIN$" "$FX/curl.log")" = 3 ] && [ "$(grep -c "^HDR authorization: Bearer $SEC$" "$FX/curl.log")" = 3 ]'
check "M1 stored line for sentry [$(cat "$T/out")]" 'grep -qx "stored project-6-os sentry key_id=1 (value not shown)" "$T/out"'
check "M1 stored line for posthog" 'grep -qx "stored project-6-os posthog key_id=1 (value not shown)" "$T/out"'

# ── M2: no secret on argv or in the output ─────────────────────────────────
ARGV=$(sed -n 's/^ARGV //p' "$FX/curl.log")
check "M2 no secret on any curl argv" '! grep -qF "$STOK" <<<"$ARGV" && ! grep -qF "$PKEY" <<<"$ARGV" && ! grep -qF "$ADMIN" <<<"$ARGV" && ! grep -qF "$SEC" <<<"$ARGV"'
check "M2 no secret in the output" '! grep -qF "$STOK" "$T/out" "$T/err" && ! grep -qF "$PKEY" "$T/out" "$T/err" && ! grep -qF "$ADMIN" "$T/out" "$T/err"'

# ── M3: sentry already in the store ────────────────────────────────────────
reset
listans 200 '{"rows":[{"project":"project-6-os","kind":"sentry","fields":{},"updated_at":"2026-12-01T10:00:00Z","updated_by":"operator"}],"more":false}'
run "${CONF[@]}" "${KEYS[@]}" --
check "M3 exit 0 [$(rc)]" '[ "$(rc)" = 0 ]'
check "M3 one set, posthog ($(n set))" '[ "$(n set)" = 1 ] && [ -n "$(setbody posthog)" ] && [ -z "$(setbody sentry)" ]'
check "M3 the skip line [$(cat "$T/out")]" 'grep -qx "skip sentry: already in the store (updated_at 2026-12-01T10:00:00Z by operator); --force replaces it" "$T/out"'
run "${CONF[@]}" "${KEYS[@]}" -- --force
check "M3 --force: both set, exit 0 ($(n set))" '[ "$(n set)" = 2 ] && [ "$(rc)" = 0 ] && [ -n "$(setbody sentry)" ]'
run "${CONF[@]}" "${KEYS[@]}" -- --force project-6-os
check "M3 --force project-6-os: both set" '[ "$(n set)" = 2 ] && [ "$(rc)" = 0 ]'
# A row of another project in the answer does not count.
listans 200 '{"rows":[{"project":"other-app","kind":"sentry","updated_at":"2026-12-01T10:00:00Z","updated_by":"operator"}],"more":false}'
run "${CONF[@]}" "${KEYS[@]}" --
check "M3 another project's row: both set" '[ "$(n set)" = 2 ]'

# ── M4: the posthog key unset ──────────────────────────────────────────────
reset
run "${CONF[@]}" SENTRY_MK_API_TOKEN="$STOK" --
check "M4 exit 1 [$(rc)]" '[ "$(rc)" = 1 ]'
check "M4 the skip line [$(cat "$T/out")]" 'grep -qx "skip posthog: POSTHOG_MK_PERSONAL_API_KEY unset" "$T/out"'
check "M4 sentry still set" '[ "$(n set)" = 1 ] && [ -n "$(setbody sentry)" ] && grep -qx "stored project-6-os sentry key_id=1 (value not shown)" "$T/out"'

# ── M5: the set refuses ────────────────────────────────────────────────────
reset
setans sentry 400 '{"error":"token must start with sntryu_ or sntrys_","field":"token"}'
run "${CONF[@]}" "${KEYS[@]}" --
check "M5 exit 1 [$(rc)]" '[ "$(rc)" = 1 ]'
check "M5 the refused line [$(cat "$T/out")]" 'grep -qx "refused sentry: 400 token must start with sntryu_ or sntrys_ field token" "$T/out"'
check "M5 no stored line for sentry, posthog stored" '! grep -q "stored project-6-os sentry" "$T/out" && grep -q "stored project-6-os posthog" "$T/out"'
reset
setans posthog 200 '{"stored":false}'
run "${CONF[@]}" "${KEYS[@]}" --
check "M5 a 200 with stored false is not stored [$(cat "$T/out")]" '[ "$(rc)" = 1 ] && ! grep -q "stored project-6-os posthog" "$T/out" && grep -q "^refused posthog: 200" "$T/out"'
reset; echo 7 > "$FX/set.rc"
run "${CONF[@]}" "${KEYS[@]}" --
check "M5 the set unreachable: refused 000, exit 1, no stored line [$(cat "$T/out")]" '[ "$(rc)" = 1 ] && grep -qx "refused sentry: 000 worker unreachable" "$T/out" && grep -qx "refused posthog: 000 worker unreachable" "$T/out" && ! grep -q "^stored" "$T/out"'

# ── M5b: a bad registry row: that kind is skipped, no set ──────────────────
reset
cp "$H/catalog/signal-sources.d/project-6-os.json" "$T/mk-row.json"
jq '.sentry.org = "Bad Org"' "$T/mk-row.json" > "$H/catalog/signal-sources.d/project-6-os.json"
run "${CONF[@]}" "${KEYS[@]}" --
check "M5b a bad sentry row: skip sentry, posthog set, exit 1 [$(cat "$T/out")]" '[ "$(rc)" = 1 ] && grep -qx "skip sentry: bad registry row" "$T/out" && [ "$(n set)" = 1 ] && [ -n "$(setbody posthog)" ]'
cp "$T/mk-row.json" "$H/catalog/signal-sources.d/project-6-os.json"

# ── M6: not configured; the list fails ─────────────────────────────────────
reset
run JOBS_URL=https://jobs.example.com HARNESS_SECRET="$SEC" "${KEYS[@]}" --
check "M6 no admin token: exit 3, one line, 0 calls [$(cat "$T/err")]" '[ "$(rc)" = 3 ] && grep -qx "not-configured: WEB_VAULT_ADMIN_TOKEN" "$T/err" && [ "$(n list)" = 0 ] && [ "$(n set)" = 0 ]'
run HARNESS_SECRET="$SEC" WEB_VAULT_ADMIN_TOKEN="$ADMIN" "${KEYS[@]}" --
check "M6 no JOBS_URL: exit 3" '[ "$(rc)" = 3 ] && grep -qx "not-configured: JOBS_URL" "$T/err"'
listans 500 '{"error":"boom"}'
run "${CONF[@]}" "${KEYS[@]}" --
check "M6 list 500: exit 1, 0 sets [$(cat "$T/err")]" '[ "$(rc)" = 1 ] && [ "$(n set)" = 0 ]'
reset; echo 7 > "$FX/list.rc"
run "${CONF[@]}" "${KEYS[@]}" --
check "M6 list unreachable: exit 1, 0 sets" '[ "$(rc)" = 1 ] && [ "$(n set)" = 0 ]'

# ── M7: bad usage ──────────────────────────────────────────────────────────
reset
run "${CONF[@]}" "${KEYS[@]}" -- --bogus
check "M7 --bogus: exit 2, 0 calls" '[ "$(rc)" = 2 ] && [ "$(n list)" = 0 ]'
run "${CONF[@]}" "${KEYS[@]}" -- project-6-os other-app
check "M7 two projects: exit 2" '[ "$(rc)" = 2 ]'
run "${CONF[@]}" "${KEYS[@]}" -- "Bad Name"
check "M7 a bad project name: exit 2" '[ "$(rc)" = 2 ]'
run "${CONF[@]}" "${KEYS[@]}" -- --help
check "M7 --help: exit 2, usage on stderr" '[ "$(rc)" = 2 ] && grep -q "usage:" "$T/err"'
run "${CONF[@]}" "${KEYS[@]}" -- project-5
check "M7 a project with no registry row: both skipped, exit 1, 0 sets" '[ "$(rc)" = 1 ] && grep -qx "skip sentry: no registry block" "$T/out" && grep -qx "skip posthog: no registry block" "$T/out" && [ "$(n set)" = 0 ]'

# ── M8: never a store read ─────────────────────────────────────────────────
reset
run "${CONF[@]}" "${KEYS[@]}" ENVELOPE_HUB_TOKEN="$HUB" LANE_RUN_ID=42 WEB_VAULT_RUN_TOKEN=run-fixture WEB_VAULT_MACHINE=m-fixture --
check "M8 no /read and no /hub-read call" '[ "$(n read)" = 0 ] && [ "$(n hub-read)" = 0 ] && [ "$(n set)" = 2 ]'

# ── M9: values in the env files only ───────────────────────────────────────
reset
printf 'export JOBS_URL="https://jobs.example.com"\nHARNESS_SECRET=harness-secret-fixture-1\nWEB_VAULT_ADMIN_TOKEN="admin-token-fixture-1"\n' > "$H/env/global.env"
printf 'export SENTRY_MK_API_TOKEN="%s"\nPOSTHOG_MK_PERSONAL_API_KEY=%s\n' "$STOK" "$PKEY" > "$H/env/project-6-os.env"
run --
check "M9 exit 0, both set from the files [$(cat "$T/out") $(cat "$T/err")]" '[ "$(rc)" = 0 ] && [ "$(n set)" = 2 ] && [ "$(setbody sentry | jq -r .fields.token)" = "$STOK" ] && [ "$(setbody posthog | jq -r .fields.key)" = "$PKEY" ]'
check "M9 the admin token from global.env" '[ "$(grep -c "^HDR x-web-vault-admin-token: $ADMIN$" "$FX/curl.log")" = 3 ]'

# ── M10: a cut store list sets nothing ─────────────────────────────────────
reset
listans 200 '{"kinds":[],"rows":[],"more":true}'
run "${CONF[@]}" "${KEYS[@]}" --
check "M10 more:true: exit 1, 0 sets [$(cat "$T/err")]" '[ "$(rc)" = 1 ] && [ "$(n set)" = 0 ] && grep -q "list is cut" "$T/err"'

# ── M11: the timeout is the signal-keys knob, no literal connect timeout ───
reset
run "${CONF[@]}" "${KEYS[@]}" SIGNAL_KEYS_TIMEOUT_S=13 --
ARGV=$(sed -n 's/^ARGV //p' "$FX/curl.log")
check "M11 curl -m is SIGNAL_KEYS_TIMEOUT_S on every call" '[ "$(grep -c -- "-m 13 " <<<"$ARGV")" = 3 ] && ! grep -q -- "--connect-timeout" <<<"$ARGV"'
run "${CONF[@]}" "${KEYS[@]}" SIGNAL_KEYS_TIMEOUT_S=999 --
ARGV=$(sed -n 's/^ARGV //p' "$FX/curl.log")
check "M11 out of range is the fallback 8" '[ "$(grep -c -- "-m 8 " <<<"$ARGV")" = 3 ]'

echo "signal-keys-migrate: $PASS passed, $FAIL failed"
[ "$FAIL" = 0 ]
