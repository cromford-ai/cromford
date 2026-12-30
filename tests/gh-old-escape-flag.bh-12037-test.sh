#!/bin/bash
# tests/gh-old-escape-flag.bh-12037-test.sh — BH-12037: a `gh` too old to know
# --allow-escape-sequences (2.45.0, the Ubuntu package on the lane machines)
# refuses the call before it sends a request. gh_rest (bin/lib/gh-rest.sh) and
# gh_ci_api (bin/lib/gh-ci-read.sh) then repeat the call one time without the
# option, and repeat nothing else.
#
#   OLD      the stub refuses as 2.45.0 does: rc 0, the exact log body, 2 calls
#   NEW      the stub knows the option: rc 0, 1 call
#   NEAR     every "no" row of the plan's decision table: 1 call, today's rc
#   EXIT     what follows a refusal (HTTP 500, network, a second refusal, the
#            App token rung): rc, status, reason, 1 ledger row per gh_rest read,
#            and no temp file left on any path
#   SHELL    OLD for gh_rest under errexit + nounset + pipefail with IFS=:, and
#            with GH_REST_TIMEOUT_S set
#   MR-RED   the real bin/staff/mr-red.sh work, culprit lever, on the real jobs
#            worker (tests/lib/mr-red-world.bh-9532.mjs) and the old stub: the
#            proof row is not `read-log ... rc=75`
#
# The refusal text (line, blank line, usage, rc 1) was read from a real gh
# 2.45.0. The network and HTTP error texts are source: assumed. `gh` is a stub
# on PATH: 0 network calls.
#
# hub-load: MR-RED runs the real bin/staff/mr-red.sh work end to end; it exits not-configured without bin/jobs-client.sh, and the proof row is read and written through it. The OLD, NEW, NEAR, EXIT and SHELL cases source only the two bin/lib files.
#
# Run from anywhere: tests/gh-old-escape-flag.bh-12037-test.sh (exit 0 = pass)
set -uo pipefail
# shellcheck source=tests/lib/scratch.sh
. "$(dirname "$0")/lib/scratch.sh" || exit 1
DIR=$(cd "$(dirname "$0")/.." && pwd)
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); echo "  ok   $1"; }
bad() { FAIL=$((FAIL+1)); echo "  FAIL $1"; }
eq()  { [ "$2" = "$3" ] && ok "$1" || bad "$1: got '$2' want '$3'"; }
command -v jq >/dev/null 2>&1 || { echo "SKIP: jq missing"; exit 0; }
SLUG=example-org/cromford
LOGP="repos/$SLUG/actions/jobs/162374279416/logs"

U="$T/u"; mkdir -p "$U/bin" "$U/logs" "$T/bin" "$T/tmp" "$T/fx"
printf '2026-12-29T10:00:00Z \033[31mred line\033[0m\nplain line' > "$T/body"
{ cat "$T/body"; echo; } > "$T/want"

# The stub. STUB_OLD=1: any call with the option is refused as 2.45.0 does.
# STUB_MODE is the answer of a call that is not refused.
cat > "$T/bin/gh" <<'STUB'
#!/bin/bash
printf '%s\n' "$*" >> "$GH_CALLS"
flag=0; inc=0; p=""
for a in "$@"; do
  case "$a" in --allow-escape-sequences) flag=1 ;; -i) inc=1 ;; repos/*) p=$a ;; esac
done
refuse() { printf 'unknown flag: --allow-escape-sequences\n\nUsage:  gh api <endpoint> [flags]\n\nFlags:\n      --cache duration\n' >&2; exit 1; }
hdr() { [ "$inc" = 0 ] || printf 'HTTP/2.0 %s Fixture\r\nEtag: "fixture-etag"\r\n\r\n' "$1"; }
fail() { hdr "$1"; printf '{"message":"%s"}' "$2"; printf 'gh: %s (HTTP %s)\n' "$2" "$1" >&2; exit 1; }
[ "${STUB_OLD:-0}" = 1 ] && [ "$flag" = 1 ] && refuse
case "${STUB_MODE:-ok}" in
  ok)        hdr 200; cat "$STUB_BODY" ;;
  net)       echo 'error connecting to api.github.com' >&2; exit 1 ;;  # soak-ok: the error text of the gh stub, no request goes out
  http500)   fail 500 'Server Error' ;;
  text500)   fail 500 'unknown flag: --allow-escape-sequences' ;;
  otherflag) echo 'unknown flag: --allow-escape' >&2; exit 1 ;;
  escapes)   echo 'the response contains terminal escape sequences; pass --allow-escape-sequences to output it anyway' >&2; exit 1 ;;
  rc0text)   hdr 200; cat "$STUB_BODY"; echo 'unknown flag: --allow-escape-sequences' >&2 ;;
  always)    refuse ;;
  apponly)   [ "${GH_TOKEN:-}" = tok-fixture-app ] || fail 403 'Resource not accessible by personal access token'
             hdr 200; cat "$STUB_BODY" ;;
  files)     if [ "${1:-} ${2:-}" = "api rate_limit" ]; then
               echo '{"resources":{"core":{"limit":5000,"remaining":4900,"reset":4102444800},"graphql":{"limit":5000,"remaining":4900,"reset":4102444800}}}'; exit 0
             fi
             f="$GH_FX/$(printf '%s' "$p" | tr -c 'A-Za-z0-9' '_')"
             [ -f "$f" ] || fail 404 'Not Found'
             hdr 200; cat "$f" ;;
esac
STUB
chmod +x "$T/bin/gh"

unset GITHUB_TOKEN GH_USE_PAT GH_REST_OPTIONAL GH_REST_TIMEOUT_S HARNESS_CALL_TRACE_FILE STUB_OLD STUB_MODE GH_CI_READ_LOG
export HARNESS="$U" TMPDIR="$T/tmp" PATH="$T/bin:$PATH" GH_TOKEN=tok-fixture-default
export GH_CALLS="$T/calls.txt" STUB_BODY="$T/body"
# shellcheck source=bin/lib/gh-rest.sh
. "$DIR/bin/lib/gh-rest.sh" || exit 1
# shellcheck source=bin/lib/gh-ci-read.sh
. "$DIR/bin/lib/gh-ci-read.sh" || exit 1

ledger() { cat "$U"/state/gh-rest-ledger/*.tsv 2>/dev/null | grep -c .; }
ncalls() { grep -c . "$GH_CALLS"; }
flagged() { sed -n "${1}p" "$GH_CALLS" | grep -c -- --allow-escape-sequences; }
left() { find "$T/tmp" -mindepth 1 -maxdepth 1 -name 'gh-*' | grep -c .; }
# rest|ci <old> <mode> [args...] — one read; RC, $T/out and the counts are set.
rest() {
  local o=$1 md=$2 l0; shift 2
  : > "$GH_CALLS"; l0=$(ledger); RC=0
  STUB_OLD=$o STUB_MODE=$md gh_rest GET "$LOGP" "$@" > "$T/out" 2>"$T/err" || RC=$?
  N=$(ncalls); ROWS=$(( $(ledger) - l0 )); LEFT=$(left)
}
ci() {
  local o=$1 md=$2; shift 2
  : > "$GH_CALLS"; RC=0
  STUB_OLD=$o STUB_MODE=$md gh_ci_api "$SLUG" "$LOGP" "$@" > "$T/out" 2>"$T/err" || RC=$?
  N=$(ncalls); LEFT=$(left)
}
same() { cmp -s "$T/out" "$T/want" && echo same || echo "differs($(wc -c < "$T/out") bytes)"; }
F=--allow-escape-sequences

echo "OLD: gh 2.45.0 refuses the option"
rest 1 ok "$F"
eq "OLD-rest: rc, status, reason" "$RC $GH_REST_STATUS '$GH_REST_REASON'" "0 200 ''"
eq "OLD-rest: the exact log body" "$(same)" same
eq "OLD-rest: 2 calls, the option in call 1 only" "$N $(flagged 1) $(flagged 2)" "2 1 0"
eq "OLD-rest: 1 ledger row, 0 temp files" "$ROWS $LEFT" "1 0"
rest 1 ok "$F" -H "X-Fixture: a b"
eq "OLD-rest: the bare call keeps the other arguments and the ETag header" \
  "$RC $(sed -n 2p "$GH_CALLS")" "0 api -i -X GET $LOGP -H X-Fixture: a b"
rest 1 ok "$F" -H "X-Fixture: a b"
eq "OLD-rest: a repeat read sends If-None-Match in the bare call too" \
  "$RC $(sed -n 2p "$GH_CALLS" | grep -c 'If-None-Match: ')" "0 1"
printf '#!/bin/bash\necho called >> "%s/mints.txt"\necho tok-fixture-app\n' "$T" > "$U/bin/gh-token.sh"; chmod +x "$U/bin/gh-token.sh"
: > "$T/mints.txt"
ci 1 ok "$F"
eq "OLD-ci: rc 0, answered by the default token" "$RC $GH_CI_READ_TOKEN" "0 default"
eq "OLD-ci: the exact log body" "$(same)" same
eq "OLD-ci: 2 calls, the option in call 1 only" "$N $(flagged 1) $(flagged 2)" "2 1 0"
eq "OLD-ci: gh-token.sh not called, 0 temp files" "$(grep -c . "$T/mints.txt") $LEFT" "0 0"

echo "NEW: gh knows the option"
rest 0 ok "$F"; eq "NEW-rest: rc, body, 1 call with the option, 0 temp files" "$RC $(same) $N $(flagged 1) $LEFT" "0 same 1 1 0"
ci 0 ok "$F";   eq "NEW-ci: rc, body, 1 call with the option, 0 temp files" "$RC $(same) $N $(flagged 1) $LEFT" "0 same 1 1 0"

echo "NEAR: nothing else is repeated"
rm -f "$U/bin/gh-token.sh"   # no App rung: the call count is the first read's
# <mode> <option|-> <gh_rest: rc status reason> <gh_ci_api rc>
while read -r md opt rrc rst rrs crc; do
  a=(); [ "$opt" = - ] || a=("$opt"); [ "$rrs" = - ] && rrs=
  rest 0 "$md" ${a[@]+"${a[@]}"}
  eq "NEAR-rest $md ($opt): 1 call, rc, status, reason, temp files" "$N $RC $GH_REST_STATUS '$GH_REST_REASON' $LEFT" "1 $rrc $rst '$rrs' 0"
  ci 0 "$md" ${a[@]+"${a[@]}"}
  eq "NEAR-ci $md ($opt): 1 call, rc, temp files" "$N $RC $LEFT" "1 $crc 0"
done <<ROWS
net       $F 75 000 network 1
http500   $F 75 500 -       1
text500   $F 75 500 -       1
otherflag $F 75 000 network 1
escapes   $F 75 000 network 1
rc0text   $F 0  200 -       0
always    -  75 000 network 1
ROWS

echo "EXIT: what follows a refusal"
rest 1 http500 "$F"; eq "EXIT-rest http500: calls rc status reason rows temp" "$N $RC $GH_REST_STATUS '$GH_REST_REASON' $ROWS $LEFT" "2 75 500 '' 1 0"
rest 1 net "$F";     eq "EXIT-rest net: calls rc status reason rows temp" "$N $RC $GH_REST_STATUS '$GH_REST_REASON' $ROWS $LEFT" "2 75 000 'network' 1 0"
rest 1 always "$F";  eq "EXIT-rest: a second refusal is not repeated" "$N $RC $GH_REST_STATUS $ROWS $LEFT" "2 75 000 1 0"
ci 1 http500 "$F";   eq "EXIT-ci http500: calls rc temp" "$N $RC $LEFT" "2 1 0"
ci 1 always "$F";    eq "EXIT-ci: a second refusal is not repeated" "$N $RC $LEFT" "2 1 0"
printf '#!/bin/bash\necho tok-fixture-app\n' > "$U/bin/gh-token.sh"; chmod +x "$U/bin/gh-token.sh"
ci 1 apponly "$F"
eq "EXIT-ci App rung: rc, body, token, temp" "$RC $(same) $GH_CI_READ_TOKEN $LEFT" "0 same app-read 0"
eq "EXIT-ci App rung: 3 calls, the App read has no option" "$N $(flagged 1) $(flagged 2) $(flagged 3)" "3 1 0 0"
: > "$GH_CALLS"
OUT=$(TMPDIR="$T/no-such-dir" STUB_OLD=0 gh_ci_api "$SLUG" "$LOGP" "$F"); RC=$?
eq "EXIT-ci no temp dir: the read still works, 1 call" "$RC $(ncalls) $([ "$OUT" = "$(cat "$T/body")" ] && echo same)" "0 1 same"

echo "SHELL: a strict caller, and a bounded call"
cat > "$T/strict.sh" <<'STRICT'
set -euo pipefail
IFS=:
. "$1/bin/lib/gh-rest.sh"
gh_rest GET "$2" --allow-escape-sequences
STRICT
: > "$GH_CALLS"; RC=0
STUB_OLD=1 bash "$T/strict.sh" "$DIR" "$LOGP" > "$T/out" 2>"$T/err" || RC=$?
eq "SHELL strict, IFS=: rc, body, 2 calls, temp" "$RC $(same) $(ncalls) $(left)" "0 same 2 0"
: > "$GH_CALLS"; RC=0
STUB_OLD=1 GH_REST_TIMEOUT_S=20 bash "$T/strict.sh" "$DIR" "$LOGP" > "$T/out" 2>"$T/err" || RC=$?
eq "SHELL GH_REST_TIMEOUT_S=20: rc, body, 2 calls, temp" "$RC $(same) $(ncalls) $(left)" "0 same 2 0"

echo "MR-RED: the culprit lever's proof reads the log on an old gh"
mrred() {
  local H="$T/h" f rel spid port="" head base key pay rc why
  for f in node curl sha256sum git; do command -v "$f" >/dev/null 2>&1 || { echo "  SKIP MR-RED: $f missing"; return 0; }; done
  # shellcheck source=tests/lib/worker-catalogs.sh
  . "$DIR/tests/lib/worker-catalogs.sh" || { bad "MR-RED setup: worker-catalogs.sh"; return 0; }
  worker_catalogs "$DIR" || { bad "MR-RED setup: catalogs"; return 0; }
  mkdir -p "$H/logs" "$H/locks" "$H/state" "$H/env" "$H/flags" "$T/repos"
  for f in "$DIR/bin/jobs-client.sh" "$DIR/bin/fleet-conf.sh" "$DIR"/bin/staff/mr-red.sh "$DIR"/bin/staff/mr-red.d/*.sh \
           "$DIR/bin/lib/mr-red-map.sh" "$DIR/bin/lib/lane-run-warm.sh" "$DIR/bin/lib/verdicts.sh"; do
    rel=${f#"$DIR"/}
    ( cd "$DIR" && scratch_install_closure "$rel" "$H" ) >/dev/null 2>&1 || bad "MR-RED setup: could not install $rel"
  done
  printf '#!/bin/bash\nexit 0\n' > "$H/bin/lane-alert.sh"; chmod +x "$H/bin/lane-alert.sh"
  printf 'cromford %s https://board.example /api/board 2 hub\n' "$SLUG" > "$H/fleet.conf"
  : > "$T/w.log"; : > "$T/w.port"
  node "$DIR/tests/lib/mr-red-world.bh-9532.mjs" "$T/w.log" > "$T/w.port" 2> "$T/w.err" &
  spid=$!
  # shellcheck disable=SC2064
  trap "kill $spid 2>/dev/null; __scratch_exit_trap" EXIT
  for _ in $(seq 1 200); do [ -s "$T/w.port" ] && break; kill -0 "$spid" 2>/dev/null || break; sleep 0.05; done  # soak-ok: a poll for the port file, 10 s at most, it ends at once when the file is there
  port=$(head -1 "$T/w.port")
  if [ -z "$port" ]; then
    wait "$spid"; rc=$?
    [ "$rc" = 3 ] && { echo "  SKIP MR-RED: node:sqlite unavailable in this runtime"; return 0; }
    bad "MR-RED setup: the worker did not start: $(cat "$T/w.err")"; return 0
  fi
  export HARNESS="$H" FLEET_CONF="$H/fleet.conf" HARNESS_TEST_SANDBOX=1 HARNESS_SECRET=fixture-harness-secret JOBS_URL="http://127.0.0.1:$port"
  export JOBS_SETTINGS_CACHE_S=0 JOBS_RETRIES=0 JOBS_OVERLOAD_RETRIES=0 JOBS_ALERT=0 BOX_NAME=hub JOBS_BOX=hub REPOS_ROOT="$T/repos" GH_ETAG=0
  unset STAFF_ENABLED
  # the GitHub side: draft #9399 with 1 member and 1 failed job
  head=$(printf 'a%.0s' $(seq 40)); base=$(printf 'b%.0s' $(seq 40))
  export GH_FX="$T/fx"
  put() { printf '%s' "$2" > "$GH_FX/$(printf '%s' "$1" | tr -c 'A-Za-z0-9' '_')"; }
  put "repos/$SLUG/pulls/9399" "$(jq -nc --arg h "$head" --arg b "checking_base_sha: $base
previous_failed_batches: []
pull_requests:
  - number: 9106
    scopes: []
..." '{number: 9399, title: "merge queue: checking #9106", state: "closed", head: {sha: $h}, body: ("```yaml\n---\n" + $b + "\n```")}')"
  put "repos/$SLUG/commits/$head/check-runs?filter=latest&per_page=100&page=1" \
    '{"check_runs":[{"id":162374279416,"name":"shard 1","conclusion":"failure","app":{"slug":"github-actions"}}]}'
  put "repos/$SLUG/pulls/9106" '{"number":9106,"state":"open","head":{"sha":"'"$base"'"}}'
  put "repos/$SLUG/pulls/9106/files?per_page=100&page=1" '[{"filename":"bin/x.sh"}]'
  cp "$T/body" "$GH_FX/$(printf '%s' "$LOGP" | tr -c 'A-Za-z0-9' '_')"
  # the action row as the tick records it, then the payload it dispatches
  key=$(curl -sS -X POST -H "Authorization: Bearer $HARNESS_SECRET" -H 'content-type: application/json' "$JOBS_URL/api/mr-red/actions" \
    --data "$(jq -nc --arg r "$SLUG" --arg fp "$(printf 'c%.0s' $(seq 64))" '{lever: "culprit", target: "#9399", fingerprint: $fp, repo: $r, project: "cromford", approach: "proof:1", state: "started"}')" \
    | jq -r '[.. | .action_key? // empty] | first // ""')
  [[ $key =~ ^[0-9a-f]{64}$ ]] || { bad "MR-RED setup: no action row (key '$key')"; return 0; }
  pay=$(jq -nc --arg k "$key" --arg r "$SLUG" --arg h "$head" '{lever: "culprit", action_key: $k, project: "cromford", repo: $r, target: "#9399", head: $h, checks: ["shard 1"]}')
  : > "$GH_CALLS"; rc=0
  STUB_OLD=1 STUB_MODE=files "$H/bin/staff/mr-red.sh" work "$pay" cromford > "$T/work.out" 2>&1 || rc=$?
  why=$(curl -sS -X POST "$JOBS_URL/__get" --data-binary "SELECT evidence_json FROM mr_red_actions WHERE action_key='$key'" | jq -r '.[0].evidence_json | fromjson | .why // ""')
  case "$why" in read-log*) bad "MR-RED: the proof row ends '$why' (work rc $rc)" ;; *) ok "MR-RED: the proof row does not end read-log" ;; esac
  eq "MR-RED: the log was read: no-suite-parsed, work rc 0" "$why $rc" "no-suite-parsed 0"
  eq "MR-RED: the job-log path was called 2 times" "$(grep -c "actions/jobs/162374279416/logs" "$GH_CALLS")" 2
}
mrred

echo
echo "gh-old-escape-flag.bh-12037: $PASS passed, $FAIL failed"
[ "$FAIL" = 0 ]
