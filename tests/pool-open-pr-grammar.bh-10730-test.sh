#!/bin/bash
# tests/pool-open-pr-grammar.bh-10730-test.sh — BH-10730: the pool spawned a
# queued row while another harness had an open PR for the same key.
#
# project-3 TK-934, 2026-11-28: the Mac opened #2402 from `ticket/TK-934-r4` and
# released its lock. The pool's self open-PR gate read only
# `head=<owner>:ticket/TK-934`, answered "no PR", and spent a machine on
# finished work. Gate 2 now also looks in the tick's open-PR list for a head ref
# that belongs to the key under the conductor's grammar (to_pr_identity in
# bin/lib/ticket-ownership.sh): ticket/<key>, -r<n>, -mac, -local, ...; never a
# split child (-<digit>, .<digit>) and never ticket/<key><digit>.
#
#   G1-G12  the decision rule through pool_pr_other_for_key (lifted from the
#           committed render bin/fly-pool.sh)
#   G13     a rebuild row's own supersedes_pr is not a hit
#   G14     the stack-foreign stop draft (BH-9598) on ticket/<key> is not a hit
#   G16     a fork PR on ticket/<key>-mac is not a hit
#   P1      ordinary row, open PR on ticket/TK-934-r4: no machine, one SKIP
#           line, the row is failed with a reason naming #2402
#   P2      rebuild row, supersedes_pr 2402, only #2402 open: spawns
#   P3      rebuild row, supersedes_pr 2402, #2402 and ticket/TK-934-mac #2410:
#           parked on #2410
#   P4      no open PR: spawns
#   P5      legacy rebuild row (no supersedes_pr), -r4 PR open: spawns
#   P6      the list read answers 502: spawns, one `wide PR check unreadable`
#   P7      0 GitHub writes beyond one comment per parked row; no model binary
#   P8      the PR is on page 2 of the open list: parked
#   P9      two rows and the bulk listing fails: one list read in the tick,
#           both rows spawn, no per-row line
#
# Driven through bin/fly-pool.sh against a scratch HARNESS, a fake flyctl, a
# fake gh and a recording jobs client (scaffold of pool-after-rn-branch.bh-6671).
# Run: HARNESS_TEST_SANDBOX=1 bash tests/pool-open-pr-grammar.bh-10730-test.sh
set -uo pipefail
. "$(dirname "$0")/lib/scratch.sh" || exit 1
DIR=$(cd "$(dirname "$0")/.." && pwd)
PASS=0; FAIL=0
ok(){ PASS=$((PASS+1)); }
bad(){ FAIL=$((FAIL+1)); echo "FAIL: $1"; }
command -v jq >/dev/null || { echo "jq missing — skipping"; exit 0; }

# ── G: the matcher, lifted from the committed render ──────────────────────
POOL="$DIR/bin/fly-pool.sh"
awk '/^pool_open_list_load\(\) *\{/ {p=1} /^pool_pr_other_for_key\(\) *\{/ {p=1} p {print} p && /^}$/ {p=0}' "$POOL" > "$T/lift.sh"
grep -q '^pool_pr_other_for_key()' "$T/lift.sh" && ok || bad "G0: pool_pr_other_for_key() is not in bin/fly-pool.sh"
grep -q '^pool_open_list_load()' "$T/lift.sh" && ok || bad "G0: pool_open_list_load() is not in bin/fly-pool.sh"
# gmatch <key> <job-json> <ref> -> "hit <n>" | "none" | "rc <n>"; the list is
# one PR #2402 on <ref>, already loaded (no read).
gmatch() {
  local key="$1" job="$2"; shift 2
  printf '%s\n' "$job" > "$T/g-job.json"
  ( declare -A _POOL_PR_NUM=() _POOL_PR_URL=()
    _POOL_OPEN_LIST=$(jq -nc '[$ARGS.positional as $a | range(0; $a|length; 2) | {ref: $a[.], title: "x", number: ($a[.+1]|tonumber), url: ("https://github.com/example-org/project-5/pull/" + $a[.+1]), owner: (env.GOWNER // "example-org")}]' --args "$@")
    _POOL_OPEN_LIST_ST=ok; POOL_SLUG=example-org/project-5
    pool_rest_read() { echo "READ $*" >> "$T/g-reads"; printf '502\n{}\n'; }
    . "$T/lift.sh" || exit 99
    if [ -n "${GSTOP:-}" ]; then declare -A _POOL_PR_STOP=(["$key"]=1); _POOL_PR_NUM[$key]="$GSTOP"; fi
    pool_pr_other_for_key "$key" "$T/g-job.json"; rc=$?
    case "$rc" in 0) echo "hit ${_POOL_PR_NUM[$key]} $_POOL_PR_REF" ;; 1) echo none ;; *) echo "rc $rc" ;; esac )
}
ORD='{"key":"TK-934","attempt":1}'
gcase() { # gcase <name> <want hit|none> <ref>
  local got; got=$(gmatch TK-934 "$ORD" "$3" 2402)
  case "$2:$got" in hit:"hit 2402 $3"|none:none) ok ;; *) bad "$1: ref $3 want $2, got [$got]" ;; esac
}
gcase G1  hit  ticket/TK-934
gcase G2  hit  ticket/TK-934-r4
gcase G3  hit  ticket/TK-934-mac
gcase G4  hit  ticket/TK-934-local
gcase G5  hit  TICKET/TK-934-R4
gcase G6  hit  ticket/TK-934-mac-r2
gcase G7  none ticket/TK-9340
gcase G8  none ticket/TK-934-0
gcase G9  none ticket/TK-934-0-local
gcase G10 none ticket/TK-934.1
gcase G11 none x/TK-934
gcase G12 none ticket/TK-93
# A title that only names the key is not a hit (A3).
got=$(gmatch TK-934 "$ORD" x/1 2402); [ "$got" = none ] && ok || bad "G12b: a non-ticket branch is not a hit, got [$got]"
# G13: a rebuild row's own superseded PR is excluded; another one is not.
got=$(gmatch TK-934 '{"key":"TK-934","rebuild":true,"supersedes_pr":2402}' ticket/TK-934-r4 2402)
[ "$got" = none ] && ok || bad "G13: supersedes_pr 2402 is not a hit, got [$got]"
got=$(gmatch TK-934 '{"key":"TK-934","rebuild":true,"supersedes_pr":2402}' ticket/TK-934-r4 2402 ticket/TK-934-mac 2410)
[ "$got" = "hit 2410 ticket/TK-934-mac" ] && ok || bad "G13: #2410 is a hit beside the superseded #2402, got [$got]"
got=$(gmatch TK-934 '{"key":"TK-934","rebuild":true}' ticket/TK-934-r4 2402)
[ "$got" = none ] && ok || bad "G13: a legacy rebuild row (no supersedes_pr) keeps the exact read, got [$got]"
# G14: the stop draft the exact read set aside (BH-9598) is not a hit.
got=$(GSTOP=2402 gmatch TK-934 "$ORD" ticket/TK-934 2402)
[ "$got" = none ] && ok || bad "G14: the stack-foreign stop draft is not a hit, got [$got]"
# G16: a fork PR on a branch of the key is no hit (the exact read is
# head=<owner>:<branch> too).
got=$(GOWNER=someone gmatch TK-934 "$ORD" ticket/TK-934-mac 2402)
[ "$got" = none ] && ok || bad "G16: a fork PR is not a hit, got [$got]"
# The match on page 2: a list of 101 rows, the hit is the last one.
_a=(); for _i in $(seq 1 100); do _a+=("other/$_i" "$_i"); done
got=$(gmatch TK-934 "$ORD" "${_a[@]}" ticket/TK-934-r4 2402)
[ "$got" = "hit 2402 ticket/TK-934-r4" ] && ok || bad "G15: the hit after 100 other rows, got [$got]"

# ── P: through bin/fly-pool.sh ────────────────────────────────────────────
H="$T/h"
mkdir -p "$H/bin/lib/jobs" "$H/logs" "$H/flags" "$H/locks" "$H/env" "$H/fly" \
         "$H/state/fly" "$H/state/fly-pool/project-5" \
         "$H/state/build-queue/project-5" "$H/state/remote-results/project-5" \
         "$H/state/pool/project-5" "$H/builds" "$T/fakebin"
printf 'FLY_API_TOKEN_project-5=fixture-fly-token\n' > "$H/env/fly.env"
: > "$H/env/global.env"
printf 'project-5 example-org/project-5 - - 0 local\n' > "$H/fleet.conf"
printf '3\n' > "$H/flags/fly-pool-project-5"
printf 'pool-project-5\n' > "$H/flags/fly-pool-app-project-5"
printf '{"app":"pool-project-5"}\n' > "$H/state/fly/project-5.json"
printf 'registry.fly.io/pool-project-5:deploy-01\n' > "$H/state/fly/project-5.image"
for L in bin/result-prefix-ok.sh bin/fleet-conf.sh bin/alert-line.sh bin/lib/hold.sh bin/lib/deferral-after.sh; do
  ( cd "$DIR" && scratch_install_closure "$L" "$H" ) >/dev/null || { echo "setup: could not install $L"; exit 1; }
done
printf '#!/bin/bash\nexit 0\n' > "$H/bin/beat.sh"
printf '#!/bin/bash\nmkdir -p "$2"; : > "$2/global.env"; : > "$2/$1.env"; exit 0\n' > "$H/bin/fly-envbundle.sh"
printf '#!/bin/bash\nshift; exec "$@"\n' > "$T/fakebin/timeout"
printf '#!/bin/bash\nexit 0\n' > "$T/fakebin/flock"
printf '#!/bin/bash\nexit 0\n' > "$T/fakebin/sleep"
# No model binary may run: each one records the call and fails.
for c in claude codex; do
  printf '#!/bin/bash\necho "%s $*" >> "%s/model-calls"\nexit 97\n' "$c" "$T" > "$T/fakebin/$c"
done
cat > "$H/bin/jobs-client.sh" <<JC
[ "\${BASH_SOURCE[0]}" = "\$0" ] && exit 1
queue_put()  { printf 'put %s\n' "\$*" >> "$T/q.log"; echo queued; }
queue_done() { printf 'done %s\n' "\$*" >> "$T/q.log"; return 0; }
JC
cat > "$T/fakebin/base64" <<'B64'
#!/bin/bash
REAL=/usr/bin/base64; [ -x "$REAL" ] || REAL=/bin/base64
DEC=0; W0=0; FILE=""
for a in "$@"; do
  case "$a" in
    -d|-D)  DEC=1 ;;
    -w0|-w) W0=1 ;;
    0)      ;;
    -*)     ;;
    *)      FILE="$a" ;;
  esac
done
GNU=0; printf 'eA==' | "$REAL" -d >/dev/null 2>&1 && GNU=1
FLAGS=()
if [ "$DEC" = 1 ]; then
  [ "$GNU" = 1 ] && FLAGS+=(-d) || FLAGS+=(-D)
elif [ "$W0" = 1 ]; then
  [ "$GNU" = 1 ] && FLAGS+=(-w0) || FLAGS+=(-b 0)
fi
if [ -n "$FILE" ]; then exec "$REAL" "${FLAGS[@]}" < "$FILE"; fi
exec "$REAL" "${FLAGS[@]}"
B64
chmod +x "$H/bin/"*.sh "$T/fakebin"/*

# BH-11972: a spawn needs an App token and a machine token.
. "$(dirname "$0")/lib/pool-creds.bh-11972.sh" || exit 1
pool_creds "$H"

run_pool() {
  : > "$H/logs/fly-pool.log"; : > "$T/fly-calls"; : > "$T/q.log"
  ( export PATH="$T/fakebin:$PATH" HARNESS="$H" FLEET_CONF="$H/fleet.conf" \
           FLY_API_TOKEN_project-5=fixture-fly-token FLY_BIN_DIR="$T/fakebin" "$@"
    bash "$DIR/bin/fly-pool.sh" project-5 >/dev/null 2>&1 )
}
cat > "$T/fakebin/fly" <<FLY
#!/bin/bash
echo "\$*" >> "$T/fly-calls"
case "\$*" in
  *"machine status"*) echo "State: started" ;;
  *"machines list"*) echo '[]' ;;
  *"machine run"*) printf 'Machine ID: 1234567890abcd\\n' ;;
esac
exit 0
FLY
chmod +x "$T/fakebin/fly"
# gh: the repo is visible; every exact head= read answers none (the PR under
# test is never on ticket/<key>); the open-PR list page <p> is $T/list-<p>.json
# ([] when absent, 502 when $T/list-broken exists); the hold read finds an
# ai-build issue. A call that is not a read (`-i`) or a paged list is a write
# and lands in $T/gh-writes too.
cat > "$T/fakebin/gh" <<GH
#!/bin/bash
echo "\$*" >> "$T/gh-calls"
if [[ "\$*" == *"--paginate"*"issues"*"comments"* ]]; then echo '[]'; exit 0; fi
if [[ "\$*" == *"issues/10"*"/comments"*"body="* ]]; then echo "\$*" >> "$T/gh-writes"; echo '{}'; exit 0; fi
if [[ "\$*" == *"issues/10"* ]] && [[ "\$*" != *"-i"* ]]; then
  echo '{"state":"open","labels":[{"name":"ai-build"}],"title":"TS fixture","body":""}'; exit 0
fi
if [[ "\$*" == *"-i"* ]]; then
  if [[ "\$*" == *"repos/example-org/project-5"* ]] && [[ "\$*" != *"/"*"/"*"/"* ]]; then
    printf 'HTTP/1.1 200 OK\\n\\n{"full_name":"example-org/project-5"}\\n'; exit 0
  fi
  if [[ "\$*" == *"pulls?state=open"*"head="* ]]; then printf 'HTTP/1.1 200 OK\\n\\n[]\\n'; exit 0; fi
  if [[ "\$*" =~ pulls\?state=open\&per_page=100\&page=([0-9]+) ]]; then
    if [ -e "$T/list-broken" ]; then printf 'HTTP/1.1 502 Bad Gateway\\n\\n{}\\n'; exit 0; fi
    _f="$T/list-\${BASH_REMATCH[1]}.json"
    printf 'HTTP/1.1 200 OK\\n\\n'; if [ -r "\$_f" ]; then cat "\$_f"; else echo '[]'; fi
    exit 0
  fi
  printf 'HTTP/1.1 404 Not Found\\n\\n{}\\n'; exit 0
fi
case "\$*" in *" -X "*|*"--method"*|*" -F "*|*" -f "*) echo "\$*" >> "$T/gh-writes" ;; esac
exit 0
GH
chmod +x "$T/fakebin/gh"

QD="$H/state/build-queue/project-5"
reset_state() {
  local p
  for p in "$QD"/*.json "$H/state/fly-pool/project-5"/*.json \
           "$H/state/pool/project-5"/* "$H/state/pool/project-5"/.[!.]* "$H/builds"/*; do
    [ -e "$p" ] && scratch_rm "$p"
  done
  : > "$H/logs/ALERTS.log"
  return 0
}
fresh() { reset_state; : > "$T/gh-calls"; : > "$T/gh-writes"; rm -f "$T"/list-*.json "$T/list-broken"; }
spawned() { grep -c 'machine run' "$T/fly-calls" 2>/dev/null; }
log() { grep -E "$1" "$H/logs/fly-pool.log" | tail -3; }
# qrow <key> <ticket> [extra-json] — a queued row.
qrow() {
  jq -nc --arg k "$1" --arg t "$2" --argjson x "${3:-{\}}" \
    '{ticket_id:$t,key:$k,attempt:1,deferrals:0,deaths:0,enqueued_at:"2026-11-28T12:16:18Z"} + $x' > "$QD/$1.json"
}
# pr_list <page> <ref> <number>... — the open-PR list page, own-repo PRs.
pr_list() {
  local p="$1"; shift
  jq -nc '[$ARGS.positional as $a | range(0; $a|length; 2) | {number: ($a[.+1]|tonumber), title: "fixture PR", html_url: ("https://github.com/example-org/project-5/pull/" + $a[.+1]), head: {ref: $a[.], repo: {owner: {login: "example-org"}}}}]' \
    --args "$@" > "$T/list-$p.json"
}
parked() { # parked <case> <num> <ref>
  [ "$(spawned)" = 0 ] && ok || bad "$1: no machine while #$2 is open ($(spawned) spawned)"
  [ "$(grep -cF "SKIP TK-934 open PR #$2 ($3)" "$H/logs/fly-pool.log")" = 1 ] && ok || bad "$1: one SKIP line names #$2 ($3): $(log TK-934)"
  grep -q "^done project-5 TK-934 failed .*$3 (#$2)" "$T/q.log" && ok || bad "$1: the row is failed with a reason naming #$2: $(cat "$T/q.log")"
  [ ! -e "$QD/TK-934.json" ] && ok || bad "$1: the queue file is removed"
}
spawns() { # spawns <case>
  [ "$(spawned)" -ge 1 ] && ok || bad "$1: a machine is spawned ($(spawned)): $(log TK-934)"
  grep -q 'SKIP TK-934 open PR' "$H/logs/fly-pool.log" && bad "$1: no SKIP line: $(log SKIP)" || ok
  grep -q '^done project-5 TK-934 failed' "$T/q.log" && bad "$1: the row is not failed: $(cat "$T/q.log")" || ok
}

# ── P1: an ordinary row, open PR on ticket/TK-934-r4 (the TK-934 case) ─────
fresh; qrow TK-934 1034; pr_list 1 ticket/TK-934-r4 2402
run_pool; parked P1 2402 ticket/TK-934-r4
[ "$(grep -c . "$T/gh-writes")" = 1 ] && ok || bad "P1/P7: one board comment, got $(grep -c . "$T/gh-writes"): $(cat "$T/gh-writes")"
grep -q 'issues/1034/comments' "$T/gh-writes" && ok || bad "P1: the comment lands on the ticket: $(cat "$T/gh-writes")"

# ── P2: a CI re-plan beside its own parked PR still builds ────────────────
fresh; qrow TK-934 1034 '{"rebuild":true,"supersedes_pr":2402}'; pr_list 1 ticket/TK-934-r4 2402
run_pool; spawns P2

# ── P3: the same re-plan, and another harness opened #2410 ────────────────
fresh; qrow TK-934 1034 '{"rebuild":true,"supersedes_pr":2402}'; pr_list 1 ticket/TK-934-r4 2402 ticket/TK-934-mac 2410
run_pool; parked P3 2410 ticket/TK-934-mac
[ "$(grep -c . "$T/gh-writes")" = 1 ] && ok || bad "P3/P7: one board comment, got $(cat "$T/gh-writes")"

# ── P4: no open PR: today's behaviour ─────────────────────────────────────
fresh; qrow TK-934 1034; pr_list 1 ticket/TK-9340 3000 ticket/TK-934-0-local 3001
run_pool; spawns P4

# ── P5: a legacy rebuild row (no supersedes_pr) keeps the exact read ──────
fresh; qrow TK-934 1034 '{"rebuild":true}'; pr_list 1 ticket/TK-934-r4 2402
run_pool; spawns P5

# ── P6: the list read does not answer: fail open, one line ────────────────
fresh; qrow TK-934 1034; : > "$T/list-broken"
run_pool; spawns P6
[ "$(grep -c 'TK-934: wide PR check unreadable' "$H/logs/fly-pool.log")" = 1 ] && ok || bad "P6: one unreadable line: $(log TK-934)"

# ── P8: the PR is on page 2 of the open list ──────────────────────────────
fresh; qrow TK-934 1034
_a=(); for _i in $(seq 1 100); do _a+=("other/$_i" "$((5000 + _i))"); done
pr_list 1 "${_a[@]}"; pr_list 2 ticket/TK-934-local 2420
run_pool; parked P8 2420 ticket/TK-934-local
grep -qF 'per_page=100&page=2' "$T/gh-calls" && ok || bad "P8: page 2 was read"

# ── P9: two rows, the bulk listing fails: the wide check reads no copy ────
# Rows are decided in background workers; each would read the list again.
fresh; qrow TK-934 1034; qrow TK-935 1035; : > "$T/list-broken"
run_pool
[ "$(grep -cF 'pulls?state=open&per_page=100&page=1' "$T/gh-calls")" = 1 ] && ok || bad "P9: one list read in the tick, got $(grep -cF 'pulls?state=open&per_page=100&page=1' "$T/gh-calls")"
[ "$(spawned)" = 2 ] && ok || bad "P9: both rows spawn (fail open), got $(spawned): $(log 'TK-93')"
grep -q 'wide PR check unreadable' "$H/logs/fly-pool.log" && bad "P9: no per-row line, the bulk off line says why: $(log wide)" || ok

# ── P7: no write but the comments, no model call ──────────────────────────
[ ! -s "$T/model-calls" ] && ok || bad "P7: a model binary ran: $(cat "$T/model-calls")"

echo "pool-open-pr-grammar.bh-10730: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
