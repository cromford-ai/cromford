#!/bin/bash
# tests/pool-account-empty-pool-api-key.bh-9473-test.sh — BH-9473 (item 4,
# parent BH-9335 Fix 6): a self-hosted hub with NO pool accounts (no
# env/accounts.d, no env/tokens.d, a `{}` alias catalog) and a project whose
# settings row claude_auth.p1 is `api-key`. pool_account_lease
# (bin/lib/pool-account.sh, the BH-9718 branch) takes no lease, raises no
# alert, prints nothing on stderr and ships no OAuth token.
#
# The REAL lib runs on a scratch HARNESS with the real bin/lib/claude-auth.sh
# over a seeded state/settings-cache.json, and the real bin/account-pick.sh
# (the _acct_log routing row, as on the bin/fly-pool.sh path).
# account_lease_claim is a counting stub, so a DB claim is observable.
#
# PINNED (each case builds its own scratch hub):
#   E1  rc 0, answer name=apikey:p1, reason api_key.
#   E2  no file under state/quota/leases, 0 claim calls.
#   E3  logs/ALERTS.log and logs/failovers.log absent or empty, stderr empty.
#   E4  the bundle has no CLAUDE_CODE_OAUTH_TOKEN= line and one
#       CLAUDE_AUTH_MODE=api-key line; the other lines stay.
#   E5  logs/account-routing.log holds exactly 1 line, with apikey:p1 and
#       api_key (plan A4: the routing row is the lease record, not an error log).
#   E6  no claude_auth row: name=default reason=no_tokens_dir, bundle
#       byte-identical (the BH-9335 case).
#   E7  claude_auth.p1=API-KEY: name=default reason=claude_auth_invalid, token
#       stripped, no marker, no ALERTS line, empty stderr.
#   E8  a row for p2 only: p1 answers no_tokens_dir, bundle byte-identical.
#   K   the fixture token value is in no file under logs/ and in no stderr.
#
# Run: HARNESS_TEST_SANDBOX=1 bash tests/pool-account-empty-pool-api-key.bh-9473-test.sh
set -uo pipefail
. "$(dirname "$0")/lib/scratch.sh" || exit 1
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); }
bad() { FAIL=$((FAIL+1)); echo "FAIL: $1"; }
command -v jq >/dev/null || { echo "jq missing — skipping"; exit 0; }

TOK="sk-ant-oat""01-fixture-hub-owner-token"
# A fixed, old fetched_at: the cache reads `stale`, which claude-auth.sh still
# reads (only `none` falls back to the default). No wall clock in this test.
FETCHED=1700000000

# hub <case> <values-json|-> — a fresh empty-pool hub in $T/<case>; sets H, B.
hub() {
  H="$T/$1/h"; B="$T/$1/bundle/global.env"
  mkdir -p "$H/env" "$H/logs" "$H/flags" "$H/state" "$H/catalog" "${B%/*}"
  local s
  for s in bin/lib/pool-account.sh bin/lib/claude-auth.sh bin/account-pick.sh; do
    scratch_install_closure "$s" "$H" >/dev/null || { echo "FAIL: cannot install the closure of $s"; exit 1; }
  done
  printf '{}\n' > "$H/catalog/account-aliases.json"
  if [ "$2" != - ]; then
    jq -n --argjson fa "$FETCHED" --argjson v "$2" '{fetched_at:$fa,values:$v,seeded:{}}' > "$H/state/settings-cache.json"
  fi
  printf 'CLAUDE_CODE_OAUTH_TOKEN=%s\nGH_TOKEN=gh-fixture-1\nCONSOLE_URL=https://console.invalid\n' "$TOK" > "$B"
  chmod 600 "$B"
  cp "$B" "$T/$1/bundle.before"
  [ ! -e "$H/env/accounts.d" ] && [ ! -e "$H/env/tokens.d" ] && ok || bad "$1 setup: the scratch hub has a pool"
}

# lease <case> — the real lease for p1; answer in ANS, rc in RC, stderr in $T/<case>/err
lease() {
  : > "$T/$1/claims"
  ANS=$(env HARNESS="$H" HARNESS_ENV_DIR="$H/env" ACCOUNT_ALIASES_CATALOG="$H/catalog/account-aliases.json" \
    JOBS_URL= CLAIMS="$T/$1/claims" bash -c '
      account_lease_claim() { echo "claim $*" >> "$CLAIMS"; return 0; }
      account_lease_release() { :; }
      . "$0" || exit 9; pool_account_lease p1 K1 "$1" m1' "$H/bin/lib/pool-account.sh" "$B" 2>"$T/$1/err"); RC=$?
}
reason() { local kv; for kv in $ANS; do case "$kv" in reason=*) printf '%s' "${kv#reason=}" ;; esac; done; }
name()   { local kv; for kv in $ANS; do case "$kv" in name=*) printf '%s' "${kv#name=}" ;; esac; done; }
leasefiles() { find "$H/state" -path '*leases*' -type f 2>/dev/null | wc -l; }
claims() { local n; n=$(grep -c '^claim' "$T/$1/claims" 2>/dev/null); printf '%s' "${n:-0}"; }
quiet() { # quiet <tag> <case> — E3: no alert, no failover line, no stderr
  [ ! -s "$H/logs/ALERTS.log" ] && ok || bad "$1 ALERTS.log: $(head -c 300 "$H/logs/ALERTS.log")"
  [ ! -s "$H/logs/failovers.log" ] && ok || bad "$1 failovers.log: $(head -c 300 "$H/logs/failovers.log")"
  [ ! -s "$T/$2/err" ] && ok || bad "$1 stderr: $(head -c 300 "$T/$2/err")"
}

# ── E1-E5: empty pool + api-key ──────────────────────────────────────────────
hub e1 '{"claude_auth.p1":"api-key"}'
lease e1
[ "$RC" = 0 ] && ok || bad "E1 rc=$RC want 0"
[ "$(name)" = "apikey:p1" ] && ok || bad "E1 answer is [$ANS], want name=apikey:p1"
[ "$(reason)" = api_key ] && ok || bad "E1 reason is not api_key: [$ANS]"
[ "$(leasefiles)" = 0 ] && ok || bad "E2 $(leasefiles) lease file(s) written"
[ "$(claims e1)" = 0 ] && ok || bad "E2 $(claims e1) account_lease_claim call(s), want 0"
quiet E3 e1
BODY=$(cat "$B")
grep -q '^CLAUDE_CODE_OAUTH_TOKEN=' <<<"$BODY" && bad "E4 the bundle still carries CLAUDE_CODE_OAUTH_TOKEN" || ok
[ "$(grep -cx 'CLAUDE_AUTH_MODE=api-key' <<<"$BODY")" = 1 ] && ok || bad "E4 want one CLAUDE_AUTH_MODE=api-key line, got $(grep -c CLAUDE_AUTH_MODE <<<"$BODY")"
grep -qx 'GH_TOKEN=gh-fixture-1' <<<"$BODY" && grep -qx 'CONSOLE_URL=https://console.invalid' <<<"$BODY" && ok || bad "E4 the other bundle lines must stay"
[ "$(stat -c %a "$B")" = 600 ] && ok || bad "E4 the bundle must stay mode 600"
RLOG=""; [ -f "$H/logs/account-routing.log" ] && RLOG=$(cat "$H/logs/account-routing.log")
n=0; [ -n "$RLOG" ] && n=$(wc -l <<<"$RLOG")
[ "$n" = 1 ] && ok || bad "E5 account-routing.log has $n line(s), want 1: $RLOG"
grep -q ',p1,pool-execute,,apikey:p1,api_key$' <<<"$RLOG" && ok || bad "E5 the routing row lacks apikey:p1 / api_key: $RLOG"

# ── E6: no row — the BH-9335 case ────────────────────────────────────────────
hub e6 '{}'
lease e6
[ "$RC" = 0 ] && ok || bad "E6 rc=$RC want 0"
[ "$(name)" = default ] && [ "$(reason)" = no_tokens_dir ] && ok || bad "E6 answer is [$ANS], want name=default reason=no_tokens_dir"
cmp -s "$T/e6/bundle.before" "$B" && ok || bad "E6 the bundle changed"
[ "$(leasefiles)" = 0 ] && ok || bad "E6 $(leasefiles) lease file(s) written"
quiet E6 e6

# ── E7: an invalid row (API-KEY) fails closed ────────────────────────────────
hub e7 '{"claude_auth.p1":"API-KEY"}'
lease e7
[ "$RC" = 0 ] && ok || bad "E7 rc=$RC want 0"
[ "$(name)" = default ] && [ "$(reason)" = claude_auth_invalid ] && ok || bad "E7 answer is [$ANS], want name=default reason=claude_auth_invalid"
BODY=$(cat "$B")
grep -q '^CLAUDE_CODE_OAUTH_TOKEN=' <<<"$BODY" && bad "E7 the token was not stripped" || ok
grep -q 'CLAUDE_AUTH_MODE' <<<"$BODY" && bad "E7 an invalid row writes no marker" || ok
grep -qx 'GH_TOKEN=gh-fixture-1' <<<"$BODY" && ok || bad "E7 the other bundle lines must stay"
[ "$(leasefiles)" = 0 ] && [ "$(claims e7)" = 0 ] && ok || bad "E7 an invalid row takes no lease (files $(leasefiles), claims $(claims e7))"
quiet E7 e7

# ── E8: a row for another project only ───────────────────────────────────────
hub e8 '{"claude_auth.p2":"api-key"}'
lease e8
[ "$RC" = 0 ] && ok || bad "E8 rc=$RC want 0"
[ "$(name)" = default ] && [ "$(reason)" = no_tokens_dir ] && ok || bad "E8 answer is [$ANS], want name=default reason=no_tokens_dir"
cmp -s "$T/e8/bundle.before" "$B" && ok || bad "E8 the bundle changed"
quiet E8 e8

# ── K: the fixture token reaches no log and no stderr ────────────────────────
LEAK=$(grep -rlF -e "$TOK" "$T/e1/h/logs" "$T/e6/h/logs" "$T/e7/h/logs" "$T/e8/h/logs" "$T/e1/err" "$T/e6/err" "$T/e7/err" "$T/e8/err" 2>/dev/null)
[ -z "$LEAK" ] && ok || bad "K the fixture token reached: $LEAK"

echo "pool-account-empty-pool-api-key.bh-9473: $PASS pass, $FAIL fail"
[ "$FAIL" = 0 ]
