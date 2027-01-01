#!/bin/bash
# tests/merge-verdict-repeat.bh-12136-test.sh — BH-12136: a GitHub read that
# failed must not leave an approved PR on merge-verdict = pending.
#
#   R  the same call: vs_publish repeats a failed read once, inside the
#      VS_RETRY_AFTER_MAX_S budget; a read that fails on all tries is pending
#   S  one head: vs_merge_sync agrees with the standing row, posts only a change,
#      and posts nothing on a failed read
#   P  the pass: the conductor's call site, the open list, the knob, the window,
#      observe mode and the kill switch
#
# The fake gh keeps the statuses it is sent and exits 1 on any path no case
# seeded (last check). The fake curl is the jobs worker. 0 network calls.
# The waits are recorded, never slept.
# Run from anywhere: HARNESS_TEST_SANDBOX=1 bash tests/merge-verdict-repeat.bh-12136-test.sh
set -uo pipefail
. "$(dirname "$0")/lib/scratch.sh" || exit 1
DIR=$(cd "$(dirname "$0")/.." && pwd)
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); }
bad() { FAIL=$((FAIL+1)); echo "FAIL: $1"; }
command -v jq >/dev/null || { echo "FAIL: jq missing"; exit 1; }

SLUG=example-org/cromford
SHA=aaaaaaaa11111111111111111111111111111111
OLD=bbbbbbbb22222222222222222222222222222222
URL="https://github.com/$SLUG/pull/6"
G="$T/gh"; W="$T/worker"; h="$T/h"
mkdir -p "$G" "$W" "$T/fakebin" "$T/tmp" "$h/bin" "$h/env" "$h/logs" "$h/state"
gone() { local p; for p in "$@"; do scratch_rm "$p" || exit 1; done; }

# The fake gh answers `gh api -i -X <M> <path> [args]` only. $G/r/<key> is a
# seeded answer (line 1 the status, then the body). $G/f/<key> is `<n> <status>
# [<retry-after>]`: the next n answers of that path are that status (000 = no
# answer at all, empty = a 200 with no body). $G/st/<sha> holds the statuses.
cat > "$T/fakebin/gh" <<GH
#!/bin/bash
G="$G"
GH
cat >> "$T/fakebin/gh" <<'GH'
[ "$1" = api ] || { echo "gh $*" >> "$G/unseeded"; exit 1; }
shift; m=GET; path=""; st=""; ctx=""
while [ $# -gt 0 ]; do
  case "$1" in
    -i) shift ;;
    -X) m="$2"; shift 2 ;;
    -H) shift 2 ;;
    -f|-F) case "$2" in state=*) st="${2#state=}" ;; context=*) ctx="${2#context=}" ;; esac; shift 2 ;;
    *) path="$1"; shift ;;
  esac
done
printf '%s %s %s %s %s\n' "$m" "$path" "$ctx" "$st" "${GH_TOKEN:-none}" >> "$G/calls"
send() { # <status> <body> [retry-after]
  printf 'HTTP/2.0 %s X\r\nContent-Type: application/json\r\n' "$1"
  [ -z "${3:-}" ] || printf 'Retry-After: %s\r\n' "$3"
  printf '\r\n'; [ -z "$2" ] || printf '%s\n' "$2"
  case "$1" in 2*) exit 0 ;; *) exit 1 ;; esac
}
key="${m}_$(tr '/?&=' '____' <<<"$path")"
if [ "$m" = POST ] && [ -e "$G/deny-$ctx" ]; then send 403 '{"message":"Resource not accessible"}'; fi
if [ -s "$G/f/$key" ]; then
  read -r n code ra < "$G/f/$key"
  if [ "$n" -gt 0 ]; then
    echo "$((n - 1)) $code $ra" > "$G/f/$key"
    case "$code" in
      000) exit 1 ;;
      empty) send 200 '' ;;
      429) send 429 '{"message":"You have exceeded a secondary rate limit"}' "$ra" ;;
      *) send "$code" '{"message":"fixture fault"}' ;;
    esac
  fi
fi
[ ! -f "$G/r/$key" ] || send "$(head -n 1 "$G/r/$key")" "$(tail -n +2 "$G/r/$key")"
s="${path%%/status?per_page=100}"; s="${s%%/statuses?per_page=100}"; s="$G/st/${s##*/}"
case "$m $path" in
  "POST "*/statuses/*|"GET "*/commits/*/status?per_page=100|"GET "*/commits/*/statuses?per_page=100)
    mkdir -p "$G/st"; [ -s "$s" ] || echo '[]' > "$s" ;;
esac
case "$m $path" in
  "POST "*/statuses/*)
    jq -c --arg c "$ctx" --arg s "$st" '[{context:$c, state:$s}] + .' "$s" > "$s.n" && mv "$s.n" "$s"
    send 201 '{"id":1}' ;;
  "GET "*/commits/*/status?per_page=100)
    send 200 "$(jq -c 'reduce .[] as $e ([]; if any(.[]; .context == $e.context) then . else . + [$e] end) | {total_count:length, statuses:.}' "$s")" ;;
  "GET "*/commits/*/statuses?per_page=100) send 200 "$(cat "$s")" ;;
esac
echo "$m $path" >> "$G/unseeded"
exit 1
GH
# The jobs worker: $W/<pr> is the standing row (absent = none, `down` = 500).
cat > "$T/fakebin/curl" <<CURL
#!/bin/bash
URL="\${!#}"
case "\$URL" in
  */api/verdicts\?*)
    n="\${URL#*&pr=}"; n="\${n%%&*}"; echo "\$n" >> "$W/calls"
    [ "\$(cat "$W/\$n" 2>/dev/null)" != down ] || { printf '{"error":"x"}\n500\n'; exit 0; }
    printf '{"standing":%s}\n200\n' "\$(cat "$W/\$n" 2>/dev/null || echo null)" ;;
  *) printf '{"error":"unknown endpoint"}\n404\n' ;;
esac
CURL
# The token minter: prints $G/token and logs the App profile it was asked for.
cat > "$h/bin/gh-token.sh" <<TOK
#!/bin/bash
echo "\${GH_APP_PROFILE:-default}" >> "$G/mint"
cat "$G/token"
TOK
chmod +x "$T/fakebin/gh" "$T/fakebin/curl" "$h/bin/gh-token.sh"
export PATH="$T/fakebin:$PATH" HARNESS="$h" HARNESS_SECRET=fixture JOBS_URL=https://jobs.test JOBS_RETRIES=0 \
  TMPDIR="$T/tmp" GH_APP_TOKENS=0 GH_ETAG=0 VS_RETRY_AFTER_MAX_S=30
unset LEAD_VERDICT_CONTEXT GH_APP_PROFILE HARNESS_REPO VS_PR MC_ONLY_KEYS

# The real jobs request (_jobs_req), which vd_standing asks through the fake curl.
JOBS_HARNESS="$h"
# shellcheck source=bin/lib/jobs/req.sh
. "$DIR/bin/lib/jobs/req.sh" || exit 1
# shellcheck source=bin/lib/verdict-status.sh
. "$DIR/bin/lib/verdict-status.sh" || exit 1
# shellcheck source=bin/lib/mc/classify.sh
. "$DIR/bin/lib/mc/classify.sh" || exit 1
_vs_sleep() { echo "$1" >> "$G/slept"; }
MC_LOG="$T/mc.log"; NOW=1800000000
mc_log() { echo "$*" >> "$MC_LOG"; }
mc_now() { echo "$NOW"; }
# The pass and the fragment its knob reader is in. The driver's loader block over
# the real fragment dir is tests/merge-conductor-frags.bh-7453-test.sh (F1).
# shellcheck source=bin/merge-conductor.d/bh-11923-same-head.sh
. "$DIR/bin/merge-conductor.d/bh-11923-same-head.sh" || exit 1
# shellcheck source=bin/merge-conductor.d/bh-12136-merge-verdict.sh
. "$DIR/bin/merge-conductor.d/bh-12136-merge-verdict.sh" || exit 1
for f in vs_merge_sync mc_mv_pass; do command -v "$f" >/dev/null 2>&1 || bad "$f is not defined"; done

key() { printf '%s_%s' "$1" "$(tr '/?&=' '____' <<<"$2")"; }
seed() { mkdir -p "$G/r"; printf '%s\n%s\n' "$2" "$3" > "$G/r/$(key GET "$1")"; }
fail() { mkdir -p "$G/f"; printf '%s %s %s\n' "$2" "$3" "${4:-}" > "$G/f/$(key GET "$1")"; }
STATP="repos/$SLUG/commits/$SHA/status?per_page=100"
HISTP="repos/$SLUG/commits/$SHA/statuses?per_page=100"
ASSOC="repos/$SLUG/commits/$SHA/pulls?per_page=100"
LISTP="repos/$SLUG/pulls?state=open&per_page=100"
FILES="repos/$SLUG/pulls/6/files?per_page=100&page=1"
PULL="repos/$SLUG/pulls/6"
# pr <num> <head> <file...> — a PR on main and its files.
pr() { local n="$1" s="$2"; shift 2
  seed "repos/$SLUG/pulls/$n" 200 "{\"number\":$n,\"state\":\"open\",\"changed_files\":$#,\"head\":{\"sha\":\"$s\"},\"base\":{\"ref\":\"main\"}}"
  seed "repos/$SLUG/pulls/$n/files?per_page=100&page=1" 200 "$(printf '%s\n' "$@" | jq -Rnc '[inputs | {filename:.}]')"; }
# st <context=state...> — the statuses GitHub holds on $SHA, newest first.
st() { mkdir -p "$G/st"; printf '%s\n' "$@" | jq -Rnc '[inputs | split("=") | {context:.[0], state:.[1]}]' > "$G/st/$SHA"; }
# row <word> <source> [note] — the standing row of PR 6.
row() { jq -nc --arg v "$1" --arg s "$2" --arg n "${3:-}" '{verdict:$v, source:$s, id:9, created_at:"2026-12-31T09:00:00Z", note:(if $n == "" then null else $n end)}' > "$W/6"; }
reset() { gone "$G/r" "$G/f" "$G/st" "$G/calls" "$G/slept" "$G/mint" "$G/deny-merge-verdict" "$W"; mkdir -p "$W"; : > "$MC_LOG"; pr 6 "$SHA" bin/x.sh; }
state() { local s; s=$(jq -r '[.[] | select(.context == "merge-verdict")][0].state // "absent"' "$G/st/${1:-$SHA}" 2>/dev/null); echo "${s:-absent}"; }
count() { local n; n=$(grep -c "$1" "$G/calls" 2>/dev/null); echo "${n:-0}"; }
posts() { count '^POST .* merge-verdict '; }
slept() { paste -sd' ' "$G/slept" 2>/dev/null || true; }

# ============================================================================
# R. a failed read is repeated in the same call
# ============================================================================
# pub <case> <want state> <want waits> [url] — one stored verdict.
pub() {
  local out rc
  out=$(LEAD_VERDICT_CONTEXT=harness-verdict vs_publish "$SLUG" "$SHA" success d "${4-$URL}" 2>"$T/err"; echo "rc=$? st=$GH_REST_STATUS")
  [ "$out" = "rc=0 st=201" ] && ok || bad "$1: vs_publish rc, stdout or GH_REST_STATUS changed: '$out'"
  [ "$(state)" = "$2" ] && ok || bad "$1: want merge-verdict=$2, got $(state) ($(cat "$T/err"))"
  [ "$(slept)" = "$3" ] && ok || bad "$1: want waits '$3', got '$(slept)'"
}
reset; fail "$STATP" 1 502;                   pub "R1 the status read answers 502 once" success 1
[ "$(count "^GET $STATP ")" = 2 ] && ok || bad "R1: want 2 status reads, got $(count "^GET $STATP ")"
ONE="[{\"number\":6,\"state\":\"open\",\"head\":{\"sha\":\"$SHA\"},\"base\":{\"ref\":\"main\"}}]"
reset; seed "$ASSOC" 200 "$ONE"; fail "$ASSOC" 1 502; pub "R2a the PR of the head" success 1 ""
reset; fail "$FILES" 1 502;                   pub "R2b the file list" success 1
reset; fail "$PULL" 1 502;                    pub "R2c the PR" success 1
reset; fail "$STATP" 1 000;                   pub "R2d no answer" success 1
reset; fail "$STATP" 1 empty;                 pub "R2e an empty answer" success 1
reset; fail "$STATP" 1 429 5;                 pub "R3 429, Retry-After 5" success 5
reset; fail "$STATP" 9 502;                   pub "R4a the statuses never answer" pending 1
[ "$(count "^GET $STATP ")" = 2 ] && ok || bad "R4a: one repeat only, got $(count "^GET $STATP ") reads"
reset; fail "$FILES" 9 502;                   pub "R4b the files never answer" pending 1
reset; fail "$PULL" 9 502;                    pub "R4c the PR never answers" pending 1
reset; seed "$ASSOC" 200 "$ONE"; fail "$ASSOC" 9 502; pub "R4d the PR of the head never answers" pending 1 ""
reset; fail "$STATP" 1 502; VS_RETRY_AFTER_MAX_S=0;  pub "R5a knob 0" pending ""; VS_RETRY_AFTER_MAX_S=30
reset; fail "$STATP" 1 429 31;                pub "R5b Retry-After 31, knob 30" pending ""
reset; fail "$STATP" 1 429 30;                pub "R5c Retry-After 30, knob 30" success 30
reset; fail "$STATP" 1 429 20; fail "$FILES" 1 429 20; pub "R6 the waits share one budget" pending 20
reset; fail "$STATP" 1 404;                   pub "R7a 404" pending ""
reset; fail "$STATP" 1 401;                   pub "R7b 401" pending ""
reset; fail "$STATP" 1 403;                   pub "R7c 403, not a rate limit" pending ""
reset; fail "$STATP" 1 429;                   pub "R7d a rate limit with no Retry-After" pending ""
reset; seed "$STATP" 200 '{"total_count":140,"statuses":[{"context":"lead-verdict","state":"success"}]}'
                                              pub "R7e a 200 with a short list" pending ""

# ============================================================================
# S. one head
# ============================================================================
# syn <case> <want outcome> <want rc> <want state> <want POSTs> [dry]
syn() {
  local out rc
  out=$(vs_merge_sync "$SLUG" 6 "$SHA" ${6:-} 2>"$T/err"); rc=$?
  LINE="$out"
  [ "${out%%$'\t'*}:$rc" = "$2:$3" ] && ok || bad "$1: want $2 rc $3, got '$out' rc $rc ($(cat "$T/err"))"
  [ "$(state)" = "$4" ] && [ "$(posts)" = "$5" ] && ok || bad "$1: want merge-verdict=$4 and $5 POST(s), got $(state) and $(posts)"
  [ -z "$(slept)" ] && ok || bad "$1: the pass waits for nothing, got '$(slept)'"
}
reset; st merge-verdict=pending lead-verdict=success; row MERGE lead;          syn "S1 a stale pending" posted 0 success 1
[[ "$LINE" == posted$'\t'pending$'\t'success$'\t'?* ]] && ok || bad "S1 the line: '$LINE'"
reset; st lead-verdict=failure merge-verdict=success; row BLOCK lead;          syn "S2 a stale success" posted 0 failure 1
reset; st merge-verdict=success lead-verdict=success harness-verdict=success; row BLOCK lead
                                                                               syn "S3 the BLOCK row is the newest verdict" posted 0 failure 1
reset; st merge-verdict=failure lead-verdict=failure lead-verdict=success; row MERGE lead
                                                                               syn "S4 the MERGE row is the newest verdict" posted 0 success 1
reset; st merge-verdict=failure lead-verdict=failure; row MERGE lead;          syn "S5a the same, never published" same 0 failure 0
reset; st merge-verdict=failure harness-verdict=failure lead-verdict=failure lead-verdict=success; row MERGE lead
                                                                               syn "S5b the same, a harness failure" same 0 failure 0
reset; st merge-verdict=failure lead-verdict=failure lead-verdict=success
                                                                               syn "S5c a failed lead-verdict and no row" same 0 failure 0
reset; pr 6 "$SHA" .mergify.yml; st merge-verdict=pending lead-verdict=failure lead-verdict=success; row MERGE risk-tier
                                                                               syn "S5d a gate file, and only a risk-tier MERGE" same 0 pending 0
reset;                                                                         syn "S6 no verdict, nothing posted" same 0 absent 0
reset; st merge-verdict=pending;                                               syn "S6b no verdict, pending posted" same 0 pending 0
reset; st merge-verdict=pending lead-verdict=pending; row MERGE lead;          syn "S7 a specialist review is owed" same 0 pending 0
reset; pr 6 "$SHA" .github/workflows/ci.yml; st merge-verdict=pending harness-verdict=success
                                                                               syn "S8a a gate file, builder clearance only" same 0 pending 0
row MERGE risk-tier;                                                           syn "S8b the same with a risk-tier MERGE" same 0 pending 0
row MERGE-WITH-NOTES human;                                                    syn "S8c the same with a human MERGE" posted 0 success 1
# S15 a lead MERGE that bin/lead-verdict.sh withheld for a human clears nothing.
HELD="lead-review:x :human: authority:human-required"
for f in .github/workflows/ci.yml .mergify.yml; do
  reset; pr 6 "$SHA" "$f"; st merge-verdict=pending harness-verdict=success; row MERGE lead "$HELD"
                                                                               syn "S15a $f, a withheld lead MERGE" same 0 pending 0
done
row MERGE-WITH-NOTES lead "$HELD";                                             syn "S15a the same with notes" same 0 pending 0
row MERGE lead $'line one\nline two authority:human-required';                 syn "S15a the token in a note of two lines" same 0 pending 0
row MERGE lead "not-authority:human-required-here";                            syn "S15a another word is not the token" posted 0 success 1
reset; st merge-verdict=failure lead-verdict=failure lead-verdict=success; row MERGE lead "$HELD"
                                                                               syn "S15b a failed lead-verdict, an older success, a withheld MERGE" same 0 failure 0
row MERGE-WITH-NOTES lead "$HELD";                                             syn "S15b the same with notes" same 0 failure 0
row MERGE risk-tier "$HELD";                                                   syn "S15b the same from risk-tier" same 0 failure 0
row MERGE human "$HELD";                                                       syn "S15c a human MERGE clears with the token in its note" posted 0 success 1
reset; pr 6 "$SHA" .mergify.yml; row MERGE lead "$HELD";                       pub "S15d a builder verdict stored after a withheld MERGE" pending ""
row MERGE lead;                                                                pub "S15d the same after a lead MERGE" success ""
reset; st merge-verdict=success harness-verdict=success;                       syn "S9 still right" same 0 success 0
for was in pending success; do
  base() { reset; st "merge-verdict=$was" harness-verdict=success; }
  base; fail "$STATP" 1 502;                        syn "S10 $was, the statuses fail" unread 75 "$was" 0
  base; fail "$FILES" 1 502;                        syn "S10 $was, the files fail" unread 75 "$was" 0
  base; fail "$PULL" 1 502;                         syn "S10 $was, the PR fails" unread 75 "$was" 0
  base; echo down > "$W/6";                         syn "S10 $was, the row fails" unread 75 "$was" 0
  base; pr 6 "$OLD" bin/x.sh;                       syn "S10 $was, the PR left this head" unread 75 "$was" 0
  base; st "merge-verdict=$was" lead-verdict=failure lead-verdict=success; row MERGE lead; fail "$HISTP" 1 502
                                                    syn "S10 $was, the history fails" unread 75 "$was" 0
done
reset; st merge-verdict=pending harness-verdict=success; : > "$G/deny-merge-verdict"
                                                                               syn "S11 the POST answers 403" failed 1 pending 1
[[ "$LINE" == *"HTTP 403"*"not accessible"* ]] && ok || bad "S11 the line says why: '$LINE'"
reset; st merge-verdict=pending harness-verdict=success;                       syn "S12 dry" would 0 pending 0 dry

# S13 a box that mints.
printf 'GH_APP_ID=1\n' > "$h/env/github-app.env"; export GH_APP_TOKENS=1
echo ghp_fixturePat > "$G/token"
reset; st merge-verdict=pending harness-verdict=success;                       syn "S13a no App token" failed 1 pending 0
echo ghs_fixtureApp > "$G/token"
reset; st merge-verdict=pending harness-verdict=success;                       syn "S13b an App token" posted 0 success 1
[ "$(count '^POST .* merge-verdict success ghs_fixtureApp$')" = 1 ] && [ "$(sort -u "$G/mint")" = default ] && ok || bad "S13b the POST carries the App token: $(cat "$G/calls" "$G/mint")"
printf 'GH_APP_ID=2\n' > "$h/env/github-app-status.env"
reset; st merge-verdict=pending harness-verdict=success;                       syn "S13c the status profile" posted 0 success 1
[ "$(sort -u "$G/mint")" = status ] && [ -z "${GH_APP_PROFILE:-}" ] && ok || bad "S13c minted from: $(cat "$G/mint"), left behind: '${GH_APP_PROFILE:-}'"
gone "$h/env/github-app.env" "$h/env/github-app-status.env"; export GH_APP_TOKENS=0

reset; out=$(vs_merge_sync example-org/demo-os 6 "$SHA"); rc=$?
[ "$rc:$out" = 2: ] && [ ! -e "$G/calls" ] && ok || bad "S14 another repo: rc $rc '$out' $(cat "$G/calls" 2>/dev/null)"

# ============================================================================
# P. the pass
# ============================================================================
P=harness; ACTIONS=1; KILL=0
CALL=$(grep -E '(^|[ ;&])mc_mv_pass "' "$DIR/bin/merge-conductor.sh")
[ "$(grep -c . <<<"$CALL")" = 1 ] && ok || bad "P1 the driver has one call site, got: '$CALL'"
pass() { local _land_ok="${LAND:-1}"; eval "$CALL"; }
sha_of() { printf '%040d' "$1"; }
# list <num[:draft|:base|:author]...> — the open list; each PR has a clearance and a stale pending.
list() {
  local a n k s rows="" d b u
  for a in "$@"; do
    n=${a%%:*}; k=${a#"$n"}; s=$(sha_of "$n"); d=false; b=main; u=fixture-builder
    case "$k" in :draft) d=true ;; :base) b=release ;; :author) u=fixture-outside ;; esac
    rows="$rows{\"number\":$n,\"draft\":$d,\"user\":{\"login\":\"$u\"},\"head\":{\"sha\":\"$s\"},\"base\":{\"ref\":\"$b\"}}
"
    pr "$n" "$s" bin/x.sh; mkdir -p "$G/st"
    echo '[{"context":"merge-verdict","state":"pending"},{"context":"harness-verdict","state":"success"}]' > "$G/st/$s"
  done
  seed "$LISTP" 200 "$(jq -sc . <<<"$rows")"
}
fixed() { local n o=""; for n in "$@"; do [ "$(state "$(sha_of "$n")")" = success ] && o="$o$n "; done; echo "${o% }"; }
said() { grep -qF -- "$1" "$MC_LOG" && ok || bad "$2: want the log to say '$1', got: $(cat "$MC_LOG")"; }

reset; list 7; pass
[ "$(fixed 7)" = 7 ] && ok || bad "P1 the call site runs the pass ($(cat "$MC_LOG"))"
reset; list 7; LAND=0; pass; LAND=1
[ "$(fixed 7)" = "" ] && [ ! -e "$G/calls" ] && ok || bad "P1 with _land_ok=0 nothing runs"

# P2 a verdict is stored while GitHub fails, then the next tick reads it.
reset; fail "$STATP" 2 502
LEAD_VERDICT_CONTEXT=harness-verdict vs_publish "$SLUG" "$SHA" success d "$URL" 2>/dev/null
[ "$(state)" = pending ] && ok || bad "P2 setup: want pending, got $(state)"
seed "$LISTP" 200 "$(jq -c '[.[] + {draft:false}]' <<<"$ONE")"; pass
[ "$(state)" = success ] && [ "$(posts)" = 2 ] && ok || bad "P2 the next pass posts success once: $(state), $(posts) POSTs"
said "MERGE_VERDICT #6 ${SHA:0:8} pending -> success: a verdict clears this head" P2
: > "$MC_LOG"; pass
[ "$(posts)" = 2 ] && [ ! -s "$MC_LOG" ] && ok || bad "P2 a second pass is silent and posts nothing: $(posts), $(cat "$MC_LOG")"

reset; list 7:author; pass
[ "$(fixed 7)" = 7 ] && ok || bad "P3 a PR of an outside author is corrected"

reset; list 7; seed "$LISTP" 500 '{}'; pass; rc=$?
[ "$rc" = 0 ] && [ "$(posts)" = 0 ] && [ "$(grep -c . "$MC_LOG")" = 1 ] && ok || bad "P4 an unread list: rc $rc, $(posts) POSTs, $(cat "$MC_LOG")"
said "not read as no PRs" P4
reset; list 7; fail "repos/$SLUG/commits/$(sha_of 7)/status?per_page=100" 1 502; pass
[ "$(posts)" = 0 ] && ok || bad "P4b an unread head posts nothing"
said "1 unread" P4b

reset; list 7; ACTIONS=0; pass; ACTIONS=1
[ "$(posts)" = 0 ] && ok || bad "P5 observe mode posts nothing"
said "MERGE_VERDICT WOULD #7" P5
reset; list 7; KILL=1; pass; KILL=0
[ "$(posts)" = 0 ] && ok || bad "P5 the kill switch posts nothing"
said "MERGE_VERDICT WOULD #7" P5-kill
reset; list 7; : > "$G/deny-merge-verdict"; pass
said "MERGE_VERDICT NOT posted #7" P5-deny
grep -q "^$SLUG MERGE_VERDICT #" "$MC_LOG" && bad "P5 a refused POST is logged as posted: $(cat "$MC_LOG")" || ok

reset; list 7; MC_MERGE_VERDICT_MAX=0; pass
[ ! -e "$G/calls" ] && ok || bad "P6 knob 0 makes no GitHub call: $(cat "$G/calls")"
# 41 PRs: only the number of heads handed to vs_merge_sync matters here.
reset; seed "$LISTP" 200 "$(jq -nc --arg s "$SHA" '[range(1; 42) | {number:., draft:false, head:{sha:$s}, base:{ref:"main"}}]')"
for v in x 101 99999999999999999999; do
  n=$( vs_merge_sync() { echo "$2" >> "$T/offered"; printf 'same\tnone\tpending\t-\n'; }
       : > "$T/offered"; MC_MERGE_VERDICT_MAX=$v; pass; sort -u "$T/offered" | grep -c . )
  [ "$n" = 40 ] && ok || bad "P6 knob '$v' acts as 40, got $n PRs"
done

MC_MERGE_VERDICT_MAX=2
reset; list 1 2 3 4 5; pass
[ "$(posts)" = 2 ] && ok || bad "P7 knob 2 checks 2 PRs, got $(posts)"
said "3 wait" P7
for _ in 1 2 3 4; do NOW=$((NOW + 60)); pass; done
[ "$(fixed 1 2 3 4 5)" = "1 2 3 4 5" ] && ok || bad "P7 5 minutes reach all 5, got $(fixed 1 2 3 4 5)"
reset; list 1 2 3 4; pass; NOW=$((NOW + 120)); pass
[ "$(fixed 1 2 3 4)" = "1 2 3 4" ] && ok || bad "P7 a 2-minute tick reaches all 4, got $(fixed 1 2 3 4)"
unset MC_MERGE_VERDICT_MAX

reset; list 1:draft 2:base 3 4; MC_ONLY_KEYS=" ${SLUG,,}#3 "; pass; unset MC_ONLY_KEYS
[ "$(fixed 1 2 3 4)" = 3 ] && ok || bad "P8 only the keyed, ready PR on main is checked, got $(fixed 1 2 3 4)"
reset; list 1:draft 2:base 3; pass
[ "$(fixed 1 2 3)" = 3 ] && ok || bad "P8 a draft and another base are not checked, got $(fixed 1 2 3)"
[ "$(count "commits/$(sha_of 1)/\|commits/$(sha_of 2)/")" = 0 ] && ok || bad "P8 they are not read either"

reset; list 7; mc_mv_pass demo example-org/demo-os
[ ! -e "$G/calls" ] && ok || bad "P9 another repo makes no GitHub call: $(cat "$G/calls")"

# The knob the code reads is the registered one, with the same fallback.
jq -e '.env == "MC_MERGE_VERDICT_MAX" and .default == 40 and .min == 0 and .max == 100' \
  "$DIR/catalog/lanes.d/merge-conductor.knobs.d/MC_MERGE_VERDICT_MAX.json" >/dev/null && ok || bad "the knob row"
[ ! -s "$G/unseeded" ] && ok || bad "a case read a path nobody seeded: $(sort -u "$G/unseeded")"

echo "merge-verdict-repeat.bh-12136: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
