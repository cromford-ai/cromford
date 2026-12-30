#!/bin/bash
# hub-load: E1-E4 run the real bin/dep-verify.sh (its child body GET is top-level script code) against a scratch harness with a bin/fleet-conf.sh double, not one library function
# tests/tracker-dep-verify-stop.bh-11694-test.sh — BH-11694 (slice C1 of
# BH-11619): the dep-verify pair and the in-app arm of the prebuild-repro stop
# move onto the tracker contract.
#   bin/lib/tracker/board.sh        new verb trk_board_turn <id> <client|team>
#   bin/lib/dep-verify-lib.sh       dep_repo_for reads the board prefix through
#                                   tracker_board_prefix
#   bin/dep-verify.sh               the child body GET through trk_gh_issue_raw
#   bin/lib/prebuild-repro/stop.sh  the in-app ticket GET, comment POST and
#                                   /turn POST through the board adapter
# Each request keeps its URL, method and JSON body.
#
#   V1-V5  trk_board_turn: exact request, side and id guards, team, dry run
#   D1-D4  dep_repo_for: prefix "-", other prefixes, GH_ISSUES_REPO, no seam
#   E1-E4  bin/dep-verify.sh (the real script): the read, no adapter, bad
#          slug, a 403
#   Q1-Q6  the stop: _prs_posted in-app, pr_stop comment then turn, a comment
#          answer with no object, no prod / token / adapter / seam, the retry,
#          the token in no output
#   R1-R2  the ratchet awk finds nothing in the 3 files; the 3 paths left the
#          allowlist and the class table, and nothing else did
#   X1     no gh or gh-rest-shim call
#
# Zero network: gh_rest is a shell double; curl is a PATH double that records
# the method, URL, --max-time, the Authorization header NAME and the request
# body, and answers from fixtures; gh and gh-rest-shim are PATH doubles that
# record and fail. Each case has its own dir and its own ids.
#
# Run: HARNESS_TEST_SANDBOX=1 bash tests/tracker-dep-verify-stop.bh-11694-test.sh
set -uo pipefail
. "$(dirname "$0")/lib/scratch.sh" || exit 1
DIR=$(cd "$(dirname "$0")/.." && pwd)
ALLOW="$DIR/tests/fixtures/tracker-direct-allowlist.txt"
CLASSES="$DIR/tests/fixtures/tracker-direct-allowlist.classes.tsv"
command -v jq >/dev/null || { echo "jq missing — skipping"; exit 0; }

PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); }
bad() { FAIL=$((FAIL+1)); echo "FAIL: $1"; }
eq()  { if [ "$2" = "$3" ]; then ok; else bad "$1: got '$2', wanted '$3'"; fi; }
export HARNESS_TEST_SANDBOX=1
unset GH_TOKEN GH_REASON GH_ISSUES_REPO JOBS_URL HARNESS_SECRET TRK_DRY TRK_LOG TRK_ERR TRK_SLUG \
  TRK_BOARD_BASE TRK_BOARD_TOKEN TRK_BOARD_TOKEN_VAR TRK_BOARD_MAX_TIME TRK_BOARD_TOKEN_STDIN \
  DEP_CHILD_BODY_FILE DEP_CHILD_PLAN DEP_VERIFY DEP_VERIFY_DRY 2>/dev/null
TOK="tok-fixture-11694"
export TOKEN_VAL="$TOK" FC_REPO=o/r FC_PROD=https://app.example

# ── the PATH doubles ───────────────────────────────────────────────────────
mkdir -p "$T/fakebin" "$T/tmp"
for b in gh gh-rest-shim; do
  printf '#!/bin/bash\nprintf "%%s %%s\\n" "%s" "$*" >> "%s/fake.calls"\nexit 1\n' "$b" "$T" > "$T/fakebin/$b"
  chmod +x "$T/fakebin/$b"
done
: > "$T/fake.calls"
# TEST-CHANGE BH-11972: V1, Q1 and Q2 want the header on stdin (Authorization-stdin).
# curl: one line per call in $CURL_LOG (`<METHOD> <url> mt=<n> auth=<header
# name> body=<compact JSON>`) and the raw request body in $CURL_LOG.body.<n>.
# Answers: POST */comments = $CURL_COMMENT, POST */turn = {"ok":true}, GET
# */tickets/<id> = the file $CURL_TICKET. The token value is never written.
cat > "$T/fakebin/curl" <<'SH'
#!/bin/bash
log="${CURL_LOG:-${CURL_STRAY:-/dev/null}}"
m=GET url="" mt="" auth="" data="" k=0
while [ $# -gt 0 ]; do
  case "$1" in
    -X) m="$2"; shift ;;
    --max-time) mt="$2"; shift ;;
    -H) case "$2" in Authorization:*) auth=Authorization ;; esac; shift ;;
    --data-binary) data="${2#@}"; shift ;;
    -K) k=1; shift ;;
    http*) url="$1" ;;
  esac
  shift
done
[ "$k" = 1 ] && { grep -q 'Authorization' && auth=Authorization-stdin; }
n=$(( $(wc -l < "$log" 2>/dev/null || echo 0) + 1 ))
body=""
if [ -n "$data" ] && [ -r "$data" ]; then
  cp "$data" "$log.body.$n"
  body=$(jq -c . "$data" 2>/dev/null || cat "$data")
fi
printf '%s %s mt=%s auth=%s body=%s\n' "$m" "$url" "$mt" "$auth" "$body" >> "$log"
def='{"comment":{"id":"c9"}}'
case "$m:$url" in
  POST:*/comments) printf '%s' "${CURL_COMMENT-$def}" ;;
  POST:*/turn) printf '{"ok":true}' ;;
  GET:*/tickets/*) cat "${CURL_TICKET:-/dev/null}" 2>/dev/null ;;
esac
exit "${CURL_RC:-0}"
SH
chmod +x "$T/fakebin/curl"
# TEST-CHANGE BH-11972: the adapter resolves the board host before the call.
. "$(dirname "$0")/lib/board-net.bh-11972.sh" || exit 1
board_getent "$T/fakebin" || exit 1
export PATH="$T/fakebin:$PATH" TMPDIR="$T/tmp" CURL_STRAY="$T/curl-stray.log"

# ── the trees: H has every closure; NA lacks the GitHub adapter, NB the board
# adapter, NS the tracker seam ─────────────────────────────────────────────
LIBS="bin/dep-verify.sh bin/lib/prebuild-repro/stop.sh bin/lib/tracker.sh bin/lib/tracker/board.sh bin/lib/tracker/github-issues.sh bin/lib/harness-self.sh"
# The gh_rest double: logs `<TRK_SLUG>|<args>` to $CALLS and answers from $FX
# (key TAB rc TAB status TAB body; the key is the args after GET). An unknown
# key is 44. _gh_rest_args_ok is the real one, cut out of bin/lib/gh-rest.sh.
{
  cat <<'SH'
gh_rest() {
  printf '%s|%s\n' "${TRK_SLUG-<unset>}" "$*" >> "${CALLS:-/dev/null}"
  local line rc
  line=$(awk -F'\t' -v p="${*:2}" '$1 == p {print; exit}' "${FX:-/dev/null}" 2>/dev/null)
  [ -n "$line" ] || { GH_REST_STATUS=404; GH_REST_REASON=""; return 44; }
  rc=$(cut -f2 <<<"$line"); GH_REST_STATUS=$(cut -f3 <<<"$line"); GH_REST_REASON=""
  cut -f4- <<<"$line"
  return "$rc"
}
SH
  sed -n '/^_gh_rest_args_ok()/,/^}/p' "$DIR/bin/lib/gh-rest.sh"
} > "$T/ghrest-double.sh"
grep -q '^_gh_rest_args_ok()' "$T/ghrest-double.sh" && ok || bad "setup: _gh_rest_args_ok was not found in bin/lib/gh-rest.sh"

mktree() { # mktree <dir>
  local d="$1" l
  mkdir -p "$d/bin/lib" "$d/state" "$d/logs" "$d/flags" "$d/env" "$d/prompts" "$d/plans/proj-AB-11"
  : > "$d/env/global.env"
  for l in $LIBS; do
    scratch_install_closure "$l" "$d" > /dev/null || bad "setup: the closure of $l did not install in $d"
  done
  # scratch-closure-allow: writes the gh-rest test double over the closure's gh-rest.sh, so no read reaches the real client
  cp "$T/ghrest-double.sh" "$d/bin/lib/gh-rest.sh"
  # The token and edge libs dep-verify sources only when they are readable: out,
  # so no case can reach a real token or the jobs API.
  rm -f "$d/bin/lib/gh-app-auth.sh" "$d/bin/lib/gh-repo-token.sh" "$d/bin/lib/ticket-edges.sh"
  # fleet-conf double: logs `fc <args>`; board_prefix from FC_PREFIX (unset =
  # refusal, rc 1), repo from FC_REPO, prod from FC_PROD.
  cat > "$d/bin/fleet-conf.sh" <<'SH'
#!/bin/bash
printf 'fc %s\n' "$*" >> "${CALLS:-/dev/null}"
case "$2" in
  board_prefix) [ -n "${FC_PREFIX+x}" ] || exit 1; printf '%s\n' "$FC_PREFIX" ;;
  repo) printf '%s\n' "$FC_REPO" ;;
  prod) printf '%s\n' "$FC_PROD" ;;
  *) exit 1 ;;
esac
SH
  printf '#!/bin/bash\nprintf "%%s\\n" "$TOKEN_VAL"\n' > "$d/bin/internal-token-for.sh"
  # jobs-client double: ledger-get answers $LEDGER_STATE (empty = no row, rc 2).
  cat > "$d/bin/jobs-client.sh" <<'SH'
#!/bin/bash
printf 'jobs %s\n' "$*" >> "${CALLS:-/dev/null}"
case "$1" in
  ledger-get) [ -n "${LEDGER_STATE:-}" ] || exit 2; printf '%s\n' "$LEDGER_STATE" ;;
esac
exit 0
SH
  chmod +x "$d/bin/fleet-conf.sh" "$d/bin/internal-token-for.sh" "$d/bin/jobs-client.sh"
  # The blocker's own pre-plan list, read through the GitHub-Issues key prefix.
  echo 'setsid /root/harness/bin/run-build.sh proj <issue-number> AB-<issue-number> > x' > "$d/prompts/proj.md"
  echo 'src/blocker-only.ts' > "$d/plans/proj-AB-11/planned-files.txt"
}
H="$T/h";   mktree "$H"
NA="$T/na"; mktree "$NA"; rm -f "$NA/bin/lib/tracker/github-issues.sh"
NB="$T/nb"; mktree "$NB"; rm -f "$NB/bin/lib/tracker/board.sh"
NS="$T/ns"; mktree "$NS"; rm -f "$NS/bin/lib/tracker.sh"
[ -r "$H/bin/lib/tracker/board.sh" ] && [ -r "$H/bin/lib/tracker/github-issues.sh" ] && [ -r "$H/bin/lib/tracker.sh" ] \
  && ok || bad "setup: H lacks the seam or an adapter"
[ ! -e "$NA/bin/lib/tracker/github-issues.sh" ] && [ ! -e "$NB/bin/lib/tracker/board.sh" ] && [ ! -e "$NS/bin/lib/tracker.sh" ] \
  && ok || bad "setup: a negative tree still has its file"

# Stubs every lib case sources first.
cat > "$T/stubs.sh" <<'SH'
. "$GHD"
pr_ledger_key() { echo "proj/BH-42/k11694"; }
turn_probe() { _prs_turn "$@"; printf 'TURN=%s\n' "$_PRS_TURN"; }
SH

# A fresh case dir $C with its own call log, fixture file and curl log.
newcase() {
  C="$T/case-$1"; scratch_rm "$C"; mkdir -p "$C/build"
  : > "$C/calls"; : > "$C/fx"; : > "$C/curl.log"
}
fx() { printf '%s\t%s\t%s\t%s\n' "$1" "$2" "$3" "$4" >> "$C/fx"; }   # fx <key> <rc> <status> <body>
ghcalls() { grep -vE '^(fc|jobs) ' "$C/calls"; }
curls() { sed -E 's/ mt=[^ ]* auth=[^ ]* body=.*$//' "$C/curl.log"; }
# run <tree> "<lib rel paths>" <cmd...> — the stubs, then each lib from <tree>,
# then the command; stdout in $C/out, stderr in $C/err; prints the rc.
run() {
  local tree="$1" libs="$2"; shift 2
  HARNESS="$tree" CALLS="$C/calls" FX="$C/fx" CURL_LOG="$C/curl.log" STUBS="$T/stubs.sh" GHD="$T/ghrest-double.sh" \
    LIBS_IN="$libs" bash -c '. "$STUBS" || exit 98; for l in $LIBS_IN; do . "$HARNESS/$l" || exit 99; done; "$@"' _ "$@" \
    > "$C/out" 2> "$C/err"
  echo "$?"
}
BOARD="bin/lib/tracker.sh bin/lib/tracker/board.sh"
BASE=https://app.example/api/board

# ── V: trk_board_turn ──────────────────────────────────────────────────────
newcase V1
rc=$(TRK_BOARD_BASE=$BASE TRK_BOARD_TOKEN=$TOK run "$H" "$BOARD" trk_board_turn 42 client)
eq "V1 rc" "$rc" 0
eq "V1 one POST to the turn route" "$(curls)" "POST $BASE/tickets/42/turn"
eq "V1 body exactly" "$(cat "$C/curl.log.body.1" 2>/dev/null)" '{"to":"client"}'
eq "V1 the answer is printed" "$(cat "$C/out")" '{"ok":true}'
grep -q ' auth=Authorization-stdin ' "$C/curl.log" && ok || bad "V1 no Authorization header: $(cat "$C/curl.log")"

newcase V2
for s in Client court '' 'client '; do
  eq "V2 side '$s' rc" "$(TRK_BOARD_BASE=$BASE TRK_BOARD_TOKEN=$TOK run "$H" "$BOARD" trk_board_turn 42 "$s")" 3
done
eq "V2 no curl call" "$(cat "$C/curl.log")" ""

newcase V3
eq "V3 id 12/x rc" "$(TRK_BOARD_BASE=$BASE run "$H" "$BOARD" trk_board_turn 12/x client)" 1
eq "V3 empty id rc" "$(TRK_BOARD_BASE=$BASE run "$H" "$BOARD" trk_board_turn '' client)" 1
eq "V3 empty base rc" "$(TRK_BOARD_BASE='' run "$H" "$BOARD" trk_board_turn 42 client)" 1
eq "V3 no curl call" "$(cat "$C/curl.log")" ""

# TEST-CHANGE BH-11972: V4 passes the token; a call with none is refused now.
newcase V4
eq "V4 team rc" "$(TRK_BOARD_BASE=$BASE TRK_BOARD_TOKEN=$TOK run "$H" "$BOARD" trk_board_turn 7 team)" 0
eq "V4 team route" "$(curls)" "POST $BASE/tickets/7/turn"
eq "V4 team body" "$(cat "$C/curl.log.body.1" 2>/dev/null)" '{"to":"team"}'

newcase V5
eq "V5 dry rc" "$(TRK_DRY=1 TRK_BOARD_BASE=$BASE TRK_BOARD_TOKEN=$TOK run "$H" "$BOARD" trk_board_turn 42 client)" 0
eq "V5 dry sends nothing" "$(cat "$C/curl.log")" ""
# The adapter's dry-run convention: the command is printed (token as its
# variable name), and no board answer is.
eq "V5 dry prints only the logged command" "$(grep -vc '^DRYRUN curl .*/tickets/42/turn' "$C/out")" 0
grep -q '"ok"' "$C/out" && bad "V5 a dry run printed an answer" || ok

# ── D: dep_repo_for ────────────────────────────────────────────────────────
DLIB="bin/lib/dep-verify-lib.sh"
newcase D1
eq "D1 rc" "$(FC_PREFIX=- run "$H" "$DLIB" dep_repo_for "$H" proj)" 0
eq "D1 slug" "$(cat "$C/out")" o/r
eq "D1 prefix read once" "$(grep -c '^fc proj board_prefix$' "$C/calls")" 1

newcase D2
for p in /api/board ' - ' '--'; do
  eq "D2 prefix '$p' rc" "$(FC_PREFIX="$p" run "$H" "$DLIB" dep_repo_for "$H" proj)" 1
  eq "D2 prefix '$p' prints nothing" "$(cat "$C/out")" ""
done
eq "D2 a fleet-conf refusal rc" "$(run "$H" "$DLIB" dep_repo_for "$H" proj)" 1

newcase D3
eq "D3 rc" "$(GH_ISSUES_REPO=x/y FC_PREFIX=- run "$H" "$DLIB" dep_repo_for "$H" proj)" 0
eq "D3 slug" "$(cat "$C/out")" x/y
eq "D3 no board_prefix read" "$(grep -c 'board_prefix' "$C/calls")" 0

newcase D4
# The prefix would answer "-": only the missing seam can make this rc 1.
eq "D4 no seam rc" "$(FC_PREFIX=- run "$NS" "$DLIB" dep_repo_for "$NS" proj)" 1
eq "D4 no seam prints nothing" "$(cat "$C/out")" ""

# ── E: bin/dep-verify.sh, the real script ──────────────────────────────────
# depv <tree> <child> — child 20.. per case so no case reads another's cache.
depv() {
  echo 'src/child-only.ts' > "$C/child-files.txt"; echo '[]' > "$C/prs.json"
  HARNESS="$1" CALLS="$C/calls" FX="$C/fx" CURL_LOG="$C/curl.log" FC_PREFIX=- \
    DEP_CHILD_FILES="$C/child-files.txt" DEP_PRS_FILE="$C/prs.json" \
    bash "$1/bin/dep-verify.sh" proj "$2" 11 > "$C/out" 2> "$C/err"
  echo "$?"
}
newcase E1
fx "repos/o/r/issues/20" 0 200 '{"number":20,"body":"Blocked-by: #11 (hard)"}'
eq "E1 rc" "$(depv "$H" 20)" 0
case "$(cat "$C/out")" in HARD\ *) ok ;; *) bad "E1 answer: $(cat "$C/out")" ;; esac
eq "E1 the read" "$(ghcalls)" "o/r|GET repos/o/r/issues/20"

newcase E2
eq "E2 rc" "$(depv "$NA" 21)" 0
case "$(cat "$C/out")" in UNKNOWN*"tracker adapter missing"*) ok ;; *) bad "E2 answer: $(cat "$C/out")" ;; esac
eq "E2 no read" "$(ghcalls)" ""
[ ! -e "$NA/state/dep-verify/proj/21-11" ] && ok || bad "E2 an UNKNOWN wrote a cache row"

newcase E3
eq "E3 rc" "$(FC_REPO=o/r/x depv "$H" 22)" 0
case "$(cat "$C/out")" in UNKNOWN*"bad repo slug in fleet.conf"*) ok ;; *) bad "E3 answer: $(cat "$C/out")" ;; esac
eq "E3 no gh_rest call" "$(ghcalls)" ""

newcase E4
fx "repos/o/r/issues/23" 75 403 '{"message":"forbidden"}'
eq "E4 rc" "$(depv "$H" 23)" 0
case "$(cat "$C/out")" in UNKNOWN*"gh HTTP 403"*) ok ;; *) bad "E4 answer: $(cat "$C/out")" ;; esac
eq "E4 the read" "$(ghcalls)" "o/r|GET repos/o/r/issues/23"

# ── Q: the repro stop, in-app arm ──────────────────────────────────────────
SLIB="bin/lib/prebuild-repro/stop.sh"
MARK='<!-- harness:repro-stop k11694 -->'
newcase Q1
jq -nc --arg m "$MARK" '{ticket:{id:"42"}, comments:[{id:"a1", body:("x " + $m), isInternal:true}]}' > "$C/t-ours.json"
jq -nc --arg m "$MARK" '{ticket:{id:"42"}, comments:[{id:"a1", body:("quoted " + $m), isInternal:false}]}' > "$C/t-client.json"
eq "Q1 ours there rc" "$(CURL_TICKET="$C/t-ours.json" run "$H" "$SLIB" _prs_posted proj 42 BH-42 "$MARK" /api/board)" 0
eq "Q1 the GET" "$(curls)" "GET $BASE/tickets/42"
grep -q ' mt=25 auth=Authorization-stdin ' "$C/curl.log" && ok || bad "Q1 max-time or Authorization: $(cat "$C/curl.log")"
eq "Q1 a client comment with the marker rc" "$(CURL_TICKET="$C/t-client.json" run "$H" "$SLIB" _prs_posted proj 42 BH-42 "$MARK" /api/board)" 1

newcase Q2
rc=$(FC_PREFIX=/api/board run "$H" "$SLIB" pr_stop proj 42 BH-42 "$C/build" '{}' NOT_REPRODUCED)
eq "Q2 rc" "$rc" 10
eq "Q2 comment then turn" "$(curls | paste -sd'|' -)" "POST $BASE/tickets/42/comments|POST $BASE/tickets/42/turn"
case "$(jq -r .body "$C/curl.log.body.1" 2>/dev/null)" in
  *"we couldn't see the problem"*"$MARK"*) ok ;;
  *) bad "Q2 comment body: $(cat "$C/curl.log.body.1" 2>/dev/null)" ;;
esac
eq "Q2 turn body" "$(cat "$C/curl.log.body.2" 2>/dev/null)" '{"to":"client"}'
eq "Q2 both at max-time 25" "$(grep -c ' mt=25 auth=Authorization-stdin ' "$C/curl.log")" 2
eq "Q2 ledger done" "$(grep -c '^jobs ledger-put repro_gate proj/BH-42/k11694 not_reproduced$' "$C/calls")" 1
grep -q 'turn to client was refused' "$H/logs/proj.log" 2>/dev/null && bad "Q2 the turn was logged as refused" || ok

newcase Q3
: > "$H/logs/ALERTS.log"
rc=$(CURL_COMMENT='{"message":"no object"}' FC_PREFIX=/api/board run "$H" "$SLIB" pr_stop proj 42 BH-42 "$C/build" '{}' NOT_REPRODUCED)
eq "Q3 rc" "$rc" 11
eq "Q3 one ALERTS line" "$(grep -c 'comment POST failed' "$H/logs/ALERTS.log")" 1
eq "Q3 no turn" "$(curls)" "POST $BASE/tickets/42/comments"
eq "Q3 no done put" "$(grep -c 'not_reproduced$' "$C/calls")" 0

newcase Q4
eq "Q4 prod - rc" "$(FC_PROD=- FC_PREFIX=/api/board run "$H" "$SLIB" pr_stop proj 42 BH-42 "$C/build" '{}' NOT_REPRODUCED)" 11
eq "Q4 empty token rc" "$(TOKEN_VAL='' FC_PREFIX=/api/board run "$H" "$SLIB" pr_stop proj 42 BH-42 "$C/build" '{}' NOT_REPRODUCED)" 11
eq "Q4 no board adapter rc" "$(FC_PREFIX=/api/board run "$NB" "$SLIB" pr_stop proj 42 BH-42 "$C/build" '{}' NOT_REPRODUCED)" 11
eq "Q4 no board adapter: _prs_posted rc" "$(CURL_TICKET="$C/x" FC_PREFIX=/api/board run "$NB" "$SLIB" _prs_posted proj 42 BH-42 "$MARK" /api/board)" 1
eq "Q4 no curl call" "$(cat "$C/curl.log")" ""
# No seam beside the lib (the board adapter is there): no turn, no GET.
eq "Q4 no seam: _prs_turn rc" "$(run "$NS" "$SLIB" turn_probe "$BASE" 42 "$TOK")" 0
eq "Q4 no seam: no turn answer" "$(cat "$C/out")" "TURN="
eq "Q4 no seam: _prs_posted rc" "$(CURL_TICKET="$C/x" run "$NS" "$SLIB" _prs_posted proj 42 BH-42 "$MARK" /api/board)" 1
eq "Q4 no seam: no curl call" "$(cat "$C/curl.log")" ""

newcase Q5
jq -nc --arg m "$MARK" '{ticket:{id:"42"}, comments:[{id:"a1", body:("x " + $m), isInternal:true}]}' > "$C/t.json"
rc=$(LEDGER_STATE=not_reproduced_uncommented CURL_TICKET="$C/t.json" FC_PREFIX=/api/board \
  run "$H" "$SLIB" pr_stop proj 42 BH-42 "$C/build" '{}' NOT_REPRODUCED)
eq "Q5 rc" "$rc" 10
eq "Q5 read, then one turn, no comment" "$(curls | paste -sd'|' -)" "GET $BASE/tickets/42|POST $BASE/tickets/42/turn"
eq "Q5 turn body" "$(cat "$C/curl.log.body.2" 2>/dev/null)" '{"to":"client"}'

# Q6: the token value is on no output, log or ALERTS line.
leak=$(grep -rlF -- "$TOK" "$T"/case-* "$H/logs" "$NB/logs" "$T/fake.calls" 2>/dev/null)
eq "Q6 no token value in any output or log" "$leak" ""

# ── R: the ratchet ─────────────────────────────────────────────────────────
MOVED="bin/dep-verify.sh bin/lib/dep-verify-lib.sh bin/lib/prebuild-repro/stop.sh"
tdc_awk() { # the awk of tdc_scan (tests/tracker-direct-calls-ratchet.bh-7919-test.sh)
  awk '
      /^[[:space:]]*#/ { next }
      /(^|[^A-Za-z0-9_])board_prefix([^A-Za-z0-9_]|$)/ ||
      (/gh_rest|gh api|gh-rest-shim/ && /\/issues/) ||
      /(^|[^A-Za-z0-9_-])gh issue([^A-Za-z0-9_]|$)/ ||
      (/curl/ && (/\/tickets/ || /\/boards/)) { print }
    ' "$1"
}
for f in $MOVED; do
  eq "R1 direct calls left in $f" "$(tdc_awk "$DIR/$f")" ""
  eq "R2 $f off the allowlist" "$(grep -cxF "$f" "$ALLOW")" 0
  eq "R2 $f has no class row" "$(awk -F'\t' -v p="$f" '$1==p' "$CLASSES" | grep -c .)" 0
done
npaths=$(grep -cvE '^[[:space:]]*(#|$)' "$ALLOW")
nrows=$(grep -cvE '^[[:space:]]*(#|$)' "$CLASSES")
eq "R2 allowlist paths equal class rows" "$nrows" "$npaths"
# R2, the rest of the lists: this ticket's own diff only deletes its lines.
# Scoped to the PR (D57).
base=$(git -C "$DIR" merge-base HEAD origin/main 2>/dev/null) || base=""
# pr-scoped: ok skipped when the range holds no BH-11694 commit
own=$( [ -n "$base" ] && git -C "$DIR" log --format=%h --grep='BH-11694' "$base..HEAD" 2>/dev/null)
if [ -z "$own" ]; then
  echo "R2: no BH-11694 commit after the merge base, list diff check skipped"
else
  # pr-scoped: ok runs only while the range holds this ticket's commits
  d=$(git -C "$DIR" diff "$base" HEAD -- tests/fixtures/tracker-direct-allowlist.txt | grep -E '^[-+][^-+]')
  eq "R2 the allowlist diff adds nothing" "$(grep -c '^+' <<<"$d")" 0
  eq "R2 the allowlist diff deletes the 3 paths" "$(grep '^-' <<<"$d" | sed 's/^-//' | grep -v '^#' | LC_ALL=C sort | paste -sd' ' -)" \
    "$(printf '%s\n' $MOVED | LC_ALL=C sort | paste -sd' ' -)"
  eq "R2 the allowlist diff deletes 1 comment line" "$(grep -c '^-#' <<<"$d")" 1
  # pr-scoped: ok runs only while the range holds this ticket's commits
  d=$(git -C "$DIR" diff "$base" HEAD -- tests/fixtures/tracker-direct-allowlist.classes.tsv | grep -E '^[-+][^-+]')
  eq "R2 the class diff adds nothing" "$(grep -c '^+' <<<"$d")" 0
  eq "R2 the class diff deletes the 3 rows" "$(grep '^-' <<<"$d" | sed 's/^-//' | cut -f1 | LC_ALL=C sort | paste -sd' ' -)" \
    "$(printf '%s\n' $MOVED | LC_ALL=C sort | paste -sd' ' -)"
fi

# ── X1: no real vendor call ────────────────────────────────────────────────
eq "X1 gh and gh-rest-shim doubles saw no call" "$(cat "$T/fake.calls")" ""
eq "X1 no curl call outside a case log" "$(cat "$T/curl-stray.log" 2>/dev/null)" ""

echo "tracker-dep-verify-stop.bh-11694: $PASS passed, $FAIL failed"
[ "$FAIL" = 0 ]
