#!/bin/bash
# tests/load-project-vercel-preflight.bh-10979-test.sh — BH-10979 (BH-9211.2,
# acceptance test 3): bin/load-project.sh runs a Vercel preflight for a repo
# with a Vercel project. It pushes one empty commit as THE row identity on a
# scratch branch, waits for a Vercel deployment of that sha, stops (rc 3) with
# Vercel's own text when none appears, passes when one does, and deletes the
# scratch branch in both cases.
#
#   V1-V3  bad --vercel shapes: rc 2, 0 gh calls, fleet.conf unchanged
#   S1     the seam in fake mode: the seed answers, an unseeded pid is rc 70,
#          0 curl calls, 0 call-log lines
#   S2     the seam in real mode (curl stub): the token on stdin only, the URL
#          pins projectId/teamId/since/limit=20, one call-log line
#   S3     vercel_api_sha_verdict: the found / none / unread table
#   P1     found: rc 0; the commit is empty (parent tree), author = committer =
#          the row; one ref POST; one DELETE of that same ref
#   P2     none: rc 3, REFUSED, Vercel's status text verbatim, one DELETE
#   P3     Vercel 401 on every poll: rc 3, "could not read", one DELETE
#   P4     an empty row email: rc 3, 0 POST, 0 DELETE
#   K1     WAIT_S=0 is rc 2 with 0 POST; WAIT_S=2 POLL_S=1 polls 3 times
#   X1     SIGTERM during the poll: rc 143, one DELETE
#   X2     the commit POST fails: rc 3, 0 ref POST, 0 DELETE
#   X3     the ref POST fails and the DELETE answers 422: one WARN, rc 3
#   X4     real mode with no token: rc 3, 0 POST
#   L1     the full load, --vercel and a deployment: rc 0, the preflight runs
#          before the registry row, the fleet.conf row is written
#   L2     the full load, no deployment: rc 3; fleet.conf, prompts/, git log
#          and the settings unchanged
#   L3     a vercel.conf row and no flag: the preflight runs
#   L4     no row (or a near-miss / commented row) and no flag: `skipped`,
#          0 POST, 0 Vercel calls, rc 0
#   L5     --dry-run --vercel: one `dry-run: vercel preflight` line, 0 POST
#
# gh is the shared ghfake (tests/lib/gh-rest-stub.bh-10688.sh); curl, sleep
# and git's network verbs are stubs; Vercel answers from the seed
# tests/fixtures/vendor-fake/vercel-api.json (HARNESS_VENDOR_FAKE=1) or the
# curl stub. Nothing leaves the machine.
#   HARNESS_TEST_SANDBOX=1 bash tests/load-project-vercel-preflight.bh-10979-test.sh
set -uo pipefail
. "$(dirname "$0")/lib/scratch.sh" || exit 1
. "$(dirname "$0")/lib/gh-rest-stub.bh-10688.sh" || exit 1
DIR=$(cd "$(dirname "$0")/.." && pwd)
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); }
bad() { FAIL=$((FAIL+1)); echo "FAIL: $1"; }
eq()  { if [ "$2" = "$3" ]; then ok; else bad "$1: got '$2' want '$3'"; fi; }
has()  { if grep -qF -- "$2" "$3"; then ok; else bad "$1: no '$2' in $(basename "$3"): $(head -c 1500 "$3")"; fi; }
hasnt() { if grep -qF -- "$2" "$3"; then bad "$1: '$2' is in $(basename "$3")"; else ok; fi; }
cnt() { local c; c=$(grep -cF -- "$1" "$2" 2>/dev/null) || c=0; printf '%s' "$c"; }

SHA=b10979a1b2c3d4e5f60718293a4b5c6d7e8f9012
PARENT=1111111111111111111111111111111111111111
TREE=2222222222222222222222222222222222222222
TOKEN=vtok_fixture_secret_10979
SEED="$DIR/tests/fixtures/vendor-fake"
REAL_GIT=$(command -v git); export REAL_GIT

# ---- stubs ------------------------------------------------------------------------
mkdir -p "$T/stub" "$T/home" "$T/h"
ghfake_install "$T/stub/gh.fake" --log '$LOGDIR/gh.log' --then-rc 0
ghfake_api "$T/stub/gh.fake" GET 'repos/*/git/ref/heads/main' --status 200 --json "{\"object\":{\"sha\":\"$PARENT\"}}"
ghfake_api "$T/stub/gh.fake" GET "repos/*/git/commits/$PARENT" --status 200 --json "{\"sha\":\"$PARENT\",\"tree\":{\"sha\":\"$TREE\"}}"
ghfake_api "$T/stub/gh.fake" POST 'repos/*/git/commits' --status-file '$LOGDIR/commit.st' 201 --json "{\"sha\":\"$SHA\"}"
ghfake_api "$T/stub/gh.fake" POST 'repos/*/git/refs' --status-file '$LOGDIR/ref.st' 201 --json '{"ref":"x"}'
ghfake_api "$T/stub/gh.fake" DELETE 'repos/*/git/refs/heads/*' --status-file '$LOGDIR/del.st' 204
ghfake_api "$T/stub/gh.fake" GET 'repos/*/commits/*/statuses' --status 200 \
  --json "[{\"context\":\"ci/other\",\"description\":\"not this one\"},{\"context\":\"Vercel\",\"description\":\"GitHub couldn't verify an account for commit ${SHA:0:7}. Authorization required to deploy.\"}]"
ghfake_api "$T/stub/gh.fake" GET 'repos/*/commits/*/check-runs' --status 200 --json '{"check_runs":[]}'
ghfake_route "$T/stub/gh.fake" '*defaultBranchRef.name*' --out main
ghfake_route "$T/stub/gh.fake" '"repo view"*' --out '{}'
ghfake_route "$T/stub/gh.fake" '*' --out '[]'
# The gh on PATH keeps a copy of each --input file (the commit JSON), then runs the fake.
cat > "$T/stub/gh" <<'STUB'
#!/bin/bash
prev=""
for a in "$@"; do [ "$prev" = --input ] && cp "$a" "$LOGDIR/input.json"; prev="$a"; done
exec "$(dirname "$0")/gh.fake" "$@"
STUB
cat > "$T/stub/curl" <<'STUB'
#!/bin/bash
printf '%s\n' "$*" >> "$LOGDIR/curl.argv"
cat >> "$LOGDIR/curl.stdin"
cat "${CURL_BODY:-/dev/null}"
printf '\n%s' "${CURL_CODE:-000}"
STUB
cat > "$T/stub/sleep" <<'STUB'
#!/bin/bash
printf '%s\n' "$*" >> "$LOGDIR/sleep.log"
[ "${SLEEP_TERM:-0}" = 1 ] && kill -TERM "$PPID"
exit 0
STUB
cat > "$T/stub/git" <<'STUB'
#!/bin/bash
case "$1" in
  pull|push|fetch) exit 0 ;;
  rev-parse) case "$*" in *origin/*) exec "$REAL_GIT" rev-parse HEAD ;; esac ;;
esac
exec "$REAL_GIT" "$@"
STUB
chmod +x "$T/stub/gh" "$T/stub/curl" "$T/stub/sleep" "$T/stub/git"

# The env every run starts from: no box token, fake switch, knob or endpoint
# leaks in (D60); HOME is empty so no Vercel CLI login file is read.
CLEAN=(env -u VERCEL_TOKEN -u HARNESS_VENDOR_FAKE -u HARNESS_VENDOR_FAKE_DIR -u LOAD_PROJECT_VERCEL_AUTH
       -u VERCEL_PREFLIGHT_WAIT_S -u VERCEL_PREFLIGHT_POLL_S -u VERCEL_API_TIMEOUT_S
       -u VERCEL_PREFLIGHT_SINCE_SKEW_S -u VERCEL_API_LIST_LIMIT
       -u ENDPOINT_VERCEL -u JOBS_URL -u VERCEL_CONF -u VENDOR_CALL_LOG -u GH_TOKEN -u REGISTRY_SOURCE
       PATH="$T/stub:$PATH" HOME="$T/home" HARNESS="$T/h"
       HARNESS_GIT_NAME=operator HARNESS_GIT_EMAIL=fleet@example.test)
newlog() { rm -rf "$T/log/$1"; mkdir -p "$T/log/$1"; LOGDIR="$T/log/$1"; touch "$LOGDIR/gh.log" "$LOGDIR/curl.argv" "$LOGDIR/sleep.log"; }

# rvp <case> <team> <pid> [VAR=value...] — vp_run from the real lib. RVP_ST
# ("commit=422 ref=422 del=422") sets the gh fake's answer codes for this case.
rvp() {
  local n="$1" team="$2" pid="$3" st; shift 3
  newlog "$n"; RC=0
  for st in ${RVP_ST:-}; do echo "${st#*=}" > "$LOGDIR/${st%%=*}.st"; done
  "${CLEAN[@]}" LOGDIR="$LOGDIR" "$@" bash -c '. "$1" || exit 98
    [ "${VP_EMPTY_ROW:-0}" = 1 ] && HARNESS_GIT_EMAIL=""
    vp_run Acme/newp main "$2" "$3"' _ "$DIR/bin/lib/vercel-preflight.sh" "$team" "$pid" > "$LOGDIR/out" 2>&1 || RC=$?
}
FAKE=(HARNESS_VENDOR_FAKE=1 HARNESS_VENDOR_FAKE_DIR="$SEED")
QUICK=(VERCEL_PREFLIGHT_WAIT_S=1 VERCEL_PREFLIGHT_POLL_S=1)

# ---- S1 the seam, fake mode ---------------------------------------------------------
newlog s1
"${CLEAN[@]}" LOGDIR="$LOGDIR" "${FAKE[@]}" VENDOR_CALL_LOG="$LOGDIR/calls" bash -c '. "$1" || exit 98
  vercel_api_deployments https://vercel.test team_t prj_found 1 > "$LOGDIR/found"; echo "found rc $?"
  vercel_api_deployments https://vercel.test team_t prj_unseeded 1 > "$LOGDIR/unseeded" 2>&1; echo "unseeded rc $?"' \
  _ "$DIR/bin/lib/vendor/vercel-api.sh" > "$LOGDIR/out" 2>&1
has "S1 seeded rc" "found rc 0" "$LOGDIR/out"
has "S1 unseeded rc 70" "unseeded rc 70" "$LOGDIR/out"
eq "S1 seeded code line" "$(tail -n1 "$LOGDIR/found")" 200
eq "S1 seeded uid" "$(sed '$d' "$LOGDIR/found" | jq -r '.deployments[1].uid')" dpl_found1
eq "S1 0 curl calls" "$(grep -c . "$LOGDIR/curl.argv")" 0
eq "S1 0 call-log lines" "$(cat "$LOGDIR/calls" 2>/dev/null | grep -c .)" 0

# ---- S2 the seam, real mode with a curl stub ---------------------------------------
newlog s2
printf '{"deployments":[]}' > "$LOGDIR/body"
"${CLEAN[@]}" LOGDIR="$LOGDIR" VERCEL_TOKEN="$TOKEN" CURL_BODY="$LOGDIR/body" CURL_CODE=200 \
  VENDOR_CALL_LOG="$LOGDIR/calls" bash -c '. "$1" || exit 98
  vercel_api_token || exit 91
  vercel_api_deployments https://vercel.test team_aa1 prj_bb2 1234500' \
  _ "$DIR/bin/lib/vendor/vercel-api.sh" > "$LOGDIR/out" 2>&1
eq "S2 code line" "$(tail -n1 "$LOGDIR/out")" 200
has "S2 URL" "https://vercel.test/v6/deployments?projectId=prj_bb2&teamId=team_aa1&since=1234500&limit=20" "$LOGDIR/curl.argv"
hasnt "S2 token not in argv" "$TOKEN" "$LOGDIR/curl.argv"
# VERCEL_API_LIST_LIMIT is the page size; out of 1..100 is the fallback 20.
for lim in 50 101; do
  : > "$LOGDIR/curl.argv"
  "${CLEAN[@]}" LOGDIR="$LOGDIR" VERCEL_TOKEN="$TOKEN" CURL_BODY="$LOGDIR/body" CURL_CODE=200 \
    VERCEL_API_LIST_LIMIT="$lim" bash -c '. "$1" || exit 98
    vercel_api_token || exit 91
    vercel_api_deployments https://vercel.test team_aa1 prj_bb2 1234500' \
    _ "$DIR/bin/lib/vendor/vercel-api.sh" > /dev/null 2>&1
  want=$lim; [ "$lim" = 101 ] && want=20
  has "S2 LIST_LIMIT=$lim URL" "since=1234500&limit=$want" "$LOGDIR/curl.argv"
done
has "S2 token on stdin" "Authorization: Bearer $TOKEN" "$LOGDIR/curl.stdin"
hasnt "S2 token not in output" "$TOKEN" "$LOGDIR/out"
eq "S2 one call-log line" "$(grep -c ' vercel-api deployments$' "$LOGDIR/calls")" 1
# The CLI login file is read when VERCEL_TOKEN is unset (LOAD_PROJECT_VERCEL_AUTH: the only file).
printf '{"token":"%s"}\n' "$TOKEN" > "$LOGDIR/auth.json"
o=$("${CLEAN[@]}" LOAD_PROJECT_VERCEL_AUTH="$LOGDIR/auth.json" bash -c '. "$1" || exit 98
  vercel_api_token && [ "$VERCEL_API_TOKEN" = "$2" ] && echo yes' _ "$DIR/bin/lib/vendor/vercel-api.sh" "$TOKEN")
eq "S2 token from the auth file" "$o" yes
o=$("${CLEAN[@]}" bash -c '. "$1" || exit 98; vercel_api_token; echo "rc $?"' _ "$DIR/bin/lib/vendor/vercel-api.sh")
eq "S2 no token anywhere is rc 1" "$o" "rc 1"

# ---- S3 the verdict table -----------------------------------------------------------
verdict() { # verdict <code> <json>
  printf '%s\n%s\n' "$2" "$1" | "${CLEAN[@]}" bash -c '. "$1" || exit 98; vercel_api_sha_verdict "$2"' \
    _ "$DIR/bin/lib/vendor/vercel-api.sh" "$SHA"
}
d() { printf '{"uid":"%s","state":"%s",%s}' "$1" "$2" "$3"; }
OTHER=0000000000000000000000000000000000000009
eq "S3 full sha" "$(verdict 200 "{\"deployments\":[$(d dpl_a READY "\"meta\":{\"githubCommitSha\":\"$SHA\"}")]}")" "found dpl_a READY"
eq "S3 8-char prefix" "$(verdict 200 "{\"deployments\":[$(d dpl_b QUEUED "\"meta\":{\"githubCommitSha\":\"${SHA:0:8}\"}")]}")" "found dpl_b QUEUED"
eq "S3 gitSource only" "$(verdict 200 "{\"deployments\":[$(d dpl_c BUILDING "\"gitSource\":{\"sha\":\"$SHA\"}")]}")" "found dpl_c BUILDING"
eq "S3 ERROR state" "$(verdict 200 "{\"deployments\":[$(d dpl_e ERROR "\"meta\":{\"githubCommitSha\":\"$SHA\"}")]}")" "found dpl_e ERROR"
eq "S3 CANCELED state" "$(verdict 200 "{\"deployments\":[$(d dpl_f CANCELED "\"meta\":{\"githubCommitSha\":\"$SHA\"}")]}")" "found dpl_f CANCELED"
eq "S3 third row" "$(verdict 200 "{\"deployments\":[$(d x1 READY "\"meta\":{\"githubCommitSha\":\"$OTHER\"}"),$(d x2 READY "\"meta\":{}"),$(d dpl_g READY "\"meta\":{\"githubCommitSha\":\"$SHA\"}")]}")" "found dpl_g READY"
eq "S3 empty list" "$(verdict 200 '{"deployments":[]}')" none
eq "S3 other shas" "$(verdict 200 "{\"deployments\":[$(d x1 READY "\"meta\":{\"githubCommitSha\":\"$OTHER\"}")]}")" none
eq "S3 empty meta" "$(verdict 200 "{\"deployments\":[$(d x1 READY "\"meta\":{}")]}")" none
eq "S3 7-char shared prefix" "$(verdict 200 "{\"deployments\":[$(d x1 READY "\"meta\":{\"githubCommitSha\":\"${SHA:0:7}\"}")]}")" none
eq "S3 8 chars, 7 shared" "$(verdict 200 "{\"deployments\":[$(d x1 READY "\"meta\":{\"githubCommitSha\":\"${SHA:0:7}f\"}")]}")" none
eq "S3 not JSON" "$(verdict 200 '<html>oops</html>')" unread
eq "S3 deployments not an array" "$(verdict 200 '{"deployments":{}}')" unread
for c in 401 403 500 000; do
  eq "S3 HTTP $c" "$(verdict "$c" "{\"deployments\":[$(d dpl_a READY "\"meta\":{\"githubCommitSha\":\"$SHA\"}")]}")" unread
done

# ---- P1 found ---------------------------------------------------------------------
rvp p1 team_t prj_found "${FAKE[@]}"
eq "P1 rc" "$RC" 0
[ "$RC" = 0 ] || cat "$LOGDIR/out"
has "P1 deployment line" "vercel preflight: deployment dpl_found1 (BUILDING) for ${SHA:0:8} on prj_found" "$LOGDIR/out"
eq "P1 commit tree = the parent's tree" "$(jq -r .tree "$LOGDIR/input.json" 2>/dev/null)" "$TREE"
eq "P1 parents" "$(jq -c .parents "$LOGDIR/input.json" 2>/dev/null)" "[\"$PARENT\"]"
eq "P1 author = the row" "$(jq -c .author "$LOGDIR/input.json" 2>/dev/null)" '{"name":"operator","email":"fleet@example.test"}'
eq "P1 committer = the row" "$(jq -c .committer "$LOGDIR/input.json" 2>/dev/null)" '{"name":"operator","email":"fleet@example.test"}'
eq "P1 one commit POST" "$(cnt 'POST repos/Acme/newp/git/commits' "$LOGDIR/gh.log")" 1
eq "P1 one ref POST" "$(cnt 'POST repos/Acme/newp/git/refs' "$LOGDIR/gh.log")" 1
BR=$(sed -n 's/.*ref=refs\/heads\/\(harness-vercel-preflight-[0-9]*-[0-9a-f]\{4\}\).*/\1/p' "$LOGDIR/gh.log" | head -n1)
[ -n "$BR" ] && ok || bad "P1 the scratch ref name: $(cat "$LOGDIR/gh.log")"
has "P1 the ref points at the new commit" "sha=$SHA" "$LOGDIR/gh.log"
eq "P1 one DELETE" "$(cnt '-X DELETE' "$LOGDIR/gh.log")" 1
has "P1 the DELETE is the scratch ref" "DELETE repos/Acme/newp/git/refs/heads/$BR" "$LOGDIR/gh.log"
eq "P1 0 curl calls (fake Vercel)" "$(grep -c . "$LOGDIR/curl.argv")" 0

# ---- P2 none ----------------------------------------------------------------------
rvp p2 team_t prj_none "${FAKE[@]}" "${QUICK[@]}"
eq "P2 rc" "$RC" 3
has "P2 REFUSED" "REFUSED: Vercel made no deployment for $SHA (author fleet@example.test) in 1 s" "$LOGDIR/out"
has "P2 Vercel's text verbatim" "vercel says: GitHub couldn't verify an account for commit ${SHA:0:7}. Authorization required to deploy." "$LOGDIR/out"
hasnt "P2 a non-Vercel status is not shown" "not this one" "$LOGDIR/out"
has "P2 nothing was written" "nothing was written" "$LOGDIR/out"
eq "P2 one DELETE" "$(cnt '-X DELETE' "$LOGDIR/gh.log")" 1

# ---- P3 Vercel 401 on every poll ----------------------------------------------------
printf '{"error":{"code":"forbidden"}}' > "$T/p3.body"
rvp p3 team_t prj_bb2 "${QUICK[@]}" VERCEL_TOKEN="$TOKEN" ENDPOINT_VERCEL=https://vercel.test CURL_BODY="$T/p3.body" CURL_CODE=401
eq "P3 rc" "$RC" 3
has "P3 could not read" "REFUSED: could not read Vercel deployments for prj_bb2 (HTTP 401)" "$LOGDIR/out"
hasnt "P3 not read as an author block" "Vercel made no deployment" "$LOGDIR/out"
eq "P3 two polls" "$(grep -c . "$LOGDIR/curl.argv")" 2
eq "P3 one DELETE" "$(cnt '-X DELETE' "$LOGDIR/gh.log")" 1
hasnt "P3 token not in argv" "$TOKEN" "$LOGDIR/curl.argv"
hasnt "P3 token not in output" "$TOKEN" "$LOGDIR/out"
# (S2 wrote an auth.json with the token on purpose; this case's files and the
# harness and home dirs it ran with are the scope.)
eq "P3 token in no file but the curl stdin log" "$(grep -rlF -- "$TOKEN" "$LOGDIR" "$T/h" "$T/home" | grep -v '/curl.stdin$' | grep -c .)" 0

# ---- P4 an empty row email ----------------------------------------------------------
rvp p4 team_t prj_found "${FAKE[@]}" VP_EMPTY_ROW=1
eq "P4 rc" "$RC" 3
has "P4 says why" "the commit identity row is empty" "$LOGDIR/out"
eq "P4 0 POST" "$(cnt '-X POST' "$LOGDIR/gh.log")" 0
eq "P4 0 DELETE" "$(cnt '-X DELETE' "$LOGDIR/gh.log")" 0

# ---- K1 knobs -----------------------------------------------------------------------
rvp k1a team_t prj_none "${FAKE[@]}" VERCEL_PREFLIGHT_WAIT_S=0
eq "K1 WAIT_S=0 rc" "$RC" 2
has "K1 WAIT_S=0 names the knob" "VERCEL_PREFLIGHT_WAIT_S '0' is not 1..1800" "$LOGDIR/out"
eq "K1 WAIT_S=0 0 gh calls" "$(grep -c . "$LOGDIR/gh.log")" 0
rvp k1b team_t prj_none "${FAKE[@]}" VERCEL_PREFLIGHT_POLL_S=121
eq "K1 POLL_S=121 rc" "$RC" 2
rvp k1d team_t prj_none "${FAKE[@]}" VERCEL_API_LIST_LIMIT=0
eq "K1 LIST_LIMIT=0 rc" "$RC" 2
has "K1 LIST_LIMIT=0 names the knob" "VERCEL_API_LIST_LIMIT '0' is not 1..100" "$LOGDIR/out"
eq "K1 LIST_LIMIT=0 0 gh calls" "$(grep -c . "$LOGDIR/gh.log")" 0
rvp k1e team_t prj_none "${FAKE[@]}" VERCEL_PREFLIGHT_SINCE_SKEW_S=3601
eq "K1 SINCE_SKEW_S=3601 rc" "$RC" 2
has "K1 SINCE_SKEW_S=3601 names the knob" "VERCEL_PREFLIGHT_SINCE_SKEW_S '3601' is not 0..3600" "$LOGDIR/out"
eq "K1 SINCE_SKEW_S=3601 0 gh calls" "$(grep -c . "$LOGDIR/gh.log")" 0
rvp k1c team_t prj_none "${FAKE[@]}" VERCEL_PREFLIGHT_WAIT_S=2 VERCEL_PREFLIGHT_POLL_S=1
eq "K1 WAIT 2 POLL 1 rc" "$RC" 3
eq "K1 3 polls" "$(grep -c '^vercel preflight: poll ' "$LOGDIR/out")" 3
eq "K1 2 sleeps of 1 s" "$(tr '\n' ' ' < "$LOGDIR/sleep.log")" "1 1 "
has "K1 REFUSED after the wait" "in 2 s" "$LOGDIR/out"

# ---- X1 SIGTERM during the poll --------------------------------------------------------
rvp x1 team_t prj_none "${FAKE[@]}" SLEEP_TERM=1
eq "X1 rc" "$RC" 143
eq "X1 one DELETE" "$(cnt '-X DELETE' "$LOGDIR/gh.log")" 1

# ---- X2 the commit POST fails ----------------------------------------------------------
RVP_ST="commit=422" rvp x2 team_t prj_found "${FAKE[@]}"
eq "X2 rc" "$RC" 3
eq "X2 0 ref POST" "$(cnt 'git/refs' "$LOGDIR/gh.log")" 0
eq "X2 0 DELETE" "$(cnt '-X DELETE' "$LOGDIR/gh.log")" 0
eq "X2 commit POST tried" "$(cnt 'POST repos/Acme/newp/git/commits' "$LOGDIR/gh.log")" 1

# ---- X3 the ref POST fails, the DELETE answers 422 -----------------------------------
RVP_ST="ref=422 del=422" rvp x3 team_t prj_found "${FAKE[@]}"
eq "X3 rc" "$RC" 3
has "X3 WARN with the command" "WARN: could not delete scratch branch harness-vercel-preflight-" "$LOGDIR/out"
has "X3 the hand instruction" "delete the ref refs/heads/harness-vercel-preflight-" "$LOGDIR/out"
has "X3 the hand instruction names the repo" "of Acme/newp by hand" "$LOGDIR/out"
eq "X3 one DELETE" "$(cnt '-X DELETE' "$LOGDIR/gh.log")" 1

# ---- X4 real mode, no token -------------------------------------------------------------
rvp x4 team_t prj_found ENDPOINT_VERCEL=https://vercel.test
eq "X4 rc" "$RC" 3
has "X4 says no token" "REFUSED: no Vercel token: set VERCEL_TOKEN or log in with the Vercel CLI" "$LOGDIR/out"
eq "X4 0 gh calls" "$(grep -c . "$LOGDIR/gh.log")" 0

# ---- L the full load ---------------------------------------------------------------------
JC_STUB='#!/bin/bash
setting_get() { return 2; }
if [ "${BASH_SOURCE[0]}" = "$0" ]; then printf "%s\n" "$*" >> "$LOGDIR/sets"; exit 0; fi'
mkrepo() { # mkrepo <dir> — a scratch cromford checkout
  local R="$1" s
  mkdir -p "$R/prompts/_template"
  for s in bin/load-project.sh bin/fleet-conf.sh bin/box-for.sh bin/lib/tracker.sh; do
    ( cd "$DIR" && scratch_install_closure "$s" "$R" ) >/dev/null || return 1
  done
  printf '%s\n' "$JC_STUB" > "$R/bin/jobs-client.sh"; chmod +x "$R/bin/jobs-client.sh"
  cp "$DIR/prompts/TEMPLATE-GH.md" "$R/prompts/TEMPLATE-GH.md"
  printf 'alpha  Acme/alpha  -  -  2  box-small\n' > "$R/fleet.conf"
  (
    cd "$R" || exit 1
    "$REAL_GIT" init -q .
    "$REAL_GIT" config user.email t@t
    "$REAL_GIT" config user.name t
    "$REAL_GIT" add -A
    "$REAL_GIT" commit -qm base
  ) >/dev/null 2>&1
}
# load <repo> <case> [VAR=value...] -- <load-project args...>
load() {
  local R="$1" n="$2" ; shift 2
  local -a ev=()
  while [ $# -gt 0 ] && [ "$1" != -- ]; do ev+=("$1"); shift; done
  shift
  newlog "$n"; RC=0
  ( cd "$R" && "${CLEAN[@]}" LOGDIR="$LOGDIR" ${ev[@]+"${ev[@]}"} bash bin/load-project.sh "$@" ) > "$LOGDIR/out" 2>&1 || RC=$?
}
line_of() { grep -nF -- "$1" "$2" | head -n1 | cut -d: -f1; }

# L1 found
mkrepo "$T/l1" || { echo "FAIL: scratch checkout"; exit 1; }
load "$T/l1" l1 "${FAKE[@]}" -- Acme/newp --box box-small --no-bootstrap --vercel team_t/prj_found
eq "L1 rc" "$RC" 0
[ "$RC" = 0 ] || cat "$LOGDIR/out"
has "L1 the preflight ran" "vercel preflight: deployment dpl_found1 (BUILDING)" "$LOGDIR/out"
a=$(line_of "== vercel preflight ==" "$LOGDIR/out"); b=$(line_of "== registry ==" "$LOGDIR/out")
{ [ -n "$a" ] && [ -n "$b" ] && [ "$a" -lt "$b" ]; } && ok || bad "L1 the preflight ($a) is not before the registry row ($b)"
eq "L1 the fleet.conf row" "$(awk '$1 == "newp" {print $2}' "$T/l1/fleet.conf")" Acme/newp
eq "L1 one DELETE" "$(cnt '-X DELETE' "$LOGDIR/gh.log")" 1

# L2 none: stops, nothing written
mkrepo "$T/l2" || { echo "FAIL: scratch checkout"; exit 1; }
cp "$T/l2/fleet.conf" "$T/l2.fleet.orig"; H2=$("$REAL_GIT" -C "$T/l2" rev-parse HEAD)
load "$T/l2" l2 "${FAKE[@]}" "${QUICK[@]}" -- Acme/newp --box box-small --no-bootstrap --vercel team_t/prj_none
eq "L2 rc" "$RC" 3
has "L2 REFUSED" "REFUSED: Vercel made no deployment for $SHA" "$LOGDIR/out"
has "L2 Vercel's text" "vercel says: GitHub couldn't verify an account" "$LOGDIR/out"
cmp -s "$T/l2/fleet.conf" "$T/l2.fleet.orig" && ok || bad "L2 fleet.conf changed"
[ -e "$T/l2/prompts/newp.md" ] && bad "L2 a prompt was rendered" || ok
eq "L2 git log unchanged" "$("$REAL_GIT" -C "$T/l2" rev-parse HEAD)" "$H2"
[ -s "$LOGDIR/sets" ] && bad "L2 a settings row was written" || ok
hasnt "L2 no registry step" "== registry ==" "$LOGDIR/out"
eq "L2 one DELETE" "$(cnt '-X DELETE' "$LOGDIR/gh.log")" 1

# L3 a vercel.conf row, no flag
mkrepo "$T/l3" || { echo "FAIL: scratch checkout"; exit 1; }
printf 'newp team_t prj_found newp.example.test\n' > "$T/l3/vercel.conf"
load "$T/l3" l3 "${FAKE[@]}" -- Acme/newp --box box-small --no-bootstrap
eq "L3 rc" "$RC" 0
has "L3 the preflight ran from the row" "vercel preflight: deployment dpl_found1" "$LOGDIR/out"
eq "L3 one ref POST" "$(cnt 'POST repos/Acme/newp/git/refs' "$LOGDIR/gh.log")" 1
# the flag wins over the row
printf 'newp team_t prj_none newp.example.test\n' > "$T/l3/vercel.conf"
"$REAL_GIT" -C "$T/l3" checkout -q -- fleet.conf 2>/dev/null
load "$T/l3" l3b "${FAKE[@]}" -- Acme/newp --box box-small --no-bootstrap --vercel team_t/prj_found
has "L3 the flag wins over the row" "for ${SHA:0:8} on prj_found" "$LOGDIR/out"

# L4 no Vercel project: skipped, unchanged
mkrepo "$T/l4" || { echo "FAIL: scratch checkout"; exit 1; }
printf 'newp-old team_t prj_found d\n# newp team_t prj_found d\n' > "$T/l4/vercel.conf"
load "$T/l4" l4 "${FAKE[@]}" VENDOR_CALL_LOG="$T/l4.calls" -- Acme/newp --box box-small --no-bootstrap
eq "L4 rc" "$RC" 0
has "L4 skipped" "vercel preflight: skipped (no Vercel project for newp)" "$LOGDIR/out"
hasnt "L4 no preflight step" "== vercel preflight ==" "$LOGDIR/out"
eq "L4 0 POST" "$(cnt '-X POST' "$LOGDIR/gh.log")" 0
eq "L4 0 curl calls" "$(grep -c . "$LOGDIR/curl.argv")" 0
eq "L4 the fleet.conf row" "$(awk '$1 == "newp" {print $2}' "$T/l4/fleet.conf")" Acme/newp

# L5 --dry-run
mkrepo "$T/l5" || { echo "FAIL: scratch checkout"; exit 1; }
load "$T/l5" l5 "${FAKE[@]}" -- Acme/newp --box box-small --no-bootstrap --dry-run --vercel team_t/prj_found
eq "L5 rc" "$RC" 0
eq "L5 one dry-run line" "$(grep -c '^dry-run: vercel preflight team_t/prj_found$' "$LOGDIR/out")" 1
eq "L5 0 POST" "$(cnt '-X POST' "$LOGDIR/gh.log")" 0
eq "L5 0 DELETE" "$(cnt '-X DELETE' "$LOGDIR/gh.log")" 0

# V1-V3 bad --vercel shapes
mkrepo "$T/v" || { echo "FAIL: scratch checkout"; exit 1; }
cp "$T/v/fleet.conf" "$T/v.fleet.orig"
i=0
for arg in prj_b team_a/ x/y team_a/prj_b/c ""; do
  i=$((i+1))
  if [ -n "$arg" ]; then
    load "$T/v" "v$i" "${FAKE[@]}" -- Acme/newp --box box-small --no-bootstrap --vercel "$arg"
  else
    load "$T/v" "v$i" "${FAKE[@]}" -- Acme/newp --box box-small --no-bootstrap --vercel
  fi
  eq "V '$arg' rc" "$RC" 2
  has "V '$arg' says the shape" "--vercel takes <teamId>/<projectId>" "$LOGDIR/out"
  eq "V '$arg' 0 gh calls" "$(grep -c . "$LOGDIR/gh.log")" 0
  cmp -s "$T/v/fleet.conf" "$T/v.fleet.orig" && ok || bad "V '$arg' fleet.conf changed"
done

ghfake_check "$T/stub/gh.fake" >/dev/null || true
echo "load-project-vercel-preflight (BH-10979): $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
