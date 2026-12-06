#!/bin/bash
# tests/issue-state-ledger-tracker-test.sh — BH-11451 (slice C2 of #7923): the
# hub lane bin/issue-state-ledger.sh on the tracker contract. It runs the REAL
# ledger from a scratch harness with its real lib closure beside it
# (scratch_install_closure: bin/lib/tracker.sh, the tracker adapters,
# bin/lib/gh-rest.sh, ...); HARNESS_ENV_DIR is the scratch env dir.
# Only the edges are stubbed:
#   - the C0 Linear stub tests/lib/linear-stub.bh-7923.sh (curl), behind a thin
#     curl wrapper that records each Linear request's `since` variable;
#   - fakebin/gh serves GitHub fixture pages and records every path;
#   - bin/jobs-client.sh is file-backed: job_ledger_get/put (as in bh-938) and
#     setting_get, which answers from $HARNESS/settings/<key>;
#   - bin/fleet-conf.sh answers from $HARNESS/fleet.txt.
# Each case has its own scratch harness and its own stub state. No network.
#
#   L1  Linear, no watermark: CRO-1 open, CRO-2 and CRO-3 closed are PUT in
#       updatedAt order; CRO-4 (older than 14 days) and CRO-5 (no ai-build
#       label) are not; the watermark is CRO-3's updatedAt; one TrkIssues
#       request that carries since; no gh call
#   L2  the GitHub arm writes the same (kind, number, status) rows for the
#       same three tickets
#   L3  an existing watermark is the since, verbatim
#   L4  a rate-limited list: no PUT, watermark held, STOP ... rc 75
#   L5  no LINEAR_API_KEY: SKIP, no Linear request, no gh call, no PUT
#   L6  ISSUE_STATE_MAX_PUTS=2: two PUTs, DEFERRED, the next run PUTs the third
#   L7  a key with no -N: SKIPROW, no PUT, the watermark passes it
#   L8  a failed PUT holds the watermark; the next run re-PUTs it
#   L9  board and jira projects: no request of any kind, no PUT
#   L10 a settings row tracker_adapter.gp=linear sends gp to Linear
#   L11 CRO-12 and CRO-120 give lp#12 and lp#120 (pipeline.js closedIssueKey)
#   A1-A3 trk_gh_issues_since_page: the path, the refusals, a 429
#   R1  the ledger is off the tracker-direct allowlist
#
# MUTATION GUARD: L1/L11 catch a key built from the identifier (lp#CRO-1) or a
# prefix match; L5 catches a Linear project that falls back to GitHub; L8
# catches a watermark that moves before the PUT.
#   HARNESS_TEST_SANDBOX=1 bash tests/issue-state-ledger-tracker-test.sh
set -uo pipefail
. "$(dirname "$0")/lib/scratch.sh" || exit 1
. "$(dirname "$0")/lib/linear-stub.bh-7923.sh" || exit 1
DIR=$(cd "$(dirname "$0")/.." && pwd)
command -v jq >/dev/null 2>&1 || { echo "issue-state-ledger-tracker: jq is required"; exit 1; }
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); }
bad() { FAIL=$((FAIL+1)); echo "FAIL: $1"; }
eq()  { if [ "$2" = "$3" ]; then ok; else bad "$1: want [$3] got [$2]"; fi; }

LKEY=lin-api-fixture-sentinel-11451
export TRK_LINEAR_API=https://linear.example/graphql LS_KEY_EXPECT="$LKEY"
unset HARNESS_ENV_DIR TRK_DRY ISSUE_STATE_MAX_PUTS ISSUE_STATE_BACKFILL_DAYS ISSUE_STATE_MAX_PAGES 2>/dev/null || true

mkdir -p "$T/fakebin" "$T/capbin"
# gh api -i -X GET <path> — answers from $FIX/p<page>.json (bh-938's shape), or
# the status in $FIX/p<page>.status. Records the path it was asked for.
cat > "$T/fakebin/gh" <<'EOF'
#!/bin/bash
[ "$1" = api ] || exit 1
path=""
for a in "$@"; do case "$a" in repos/*) path=$a ;; esac; done
echo "$path" >> "$GHCALLS"
page=$(printf '%s' "$path" | sed -n 's/.*[?&]page=\([0-9]*\).*/\1/p')
if [ -f "$FIX/p$page.status" ]; then
  printf 'HTTP/2 %s\r\n\r\n{"message":"API rate limit exceeded"}\n' "$(cat "$FIX/p$page.status")"
  exit 1
fi
if [ -f "$FIX/p$page.json" ]; then
  printf 'HTTP/2 200\r\ncontent-type: application/json\r\n\r\n'; cat "$FIX/p$page.json"; exit 0
fi
printf 'HTTP/2 200\r\n\r\n[]\n'
EOF
# The curl wrapper: records `.variables.since` (or `-`) of each Linear request
# in $LS_STATE/since.log, then hands the call to the C0 stub unchanged.
cat > "$T/capbin/curl" <<'EOF'
#!/bin/bash
prev=""
for a in "$@"; do
  if [ "$prev" = --data-binary ]; then jq -r '.variables.since // "-"' "${a#@}" >> "$LS_STATE/since.log" 2>/dev/null; fi
  prev=$a
done
exec "$(dirname "$LS_STATE")/l7923/curl" "$@"
EOF
chmod +x "$T/fakebin/gh" "$T/capbin/curl"

H=""; FIX=""; GHCALLS=""; PUTS=""
# setup <case> — a scratch harness: gp (GitHub, repo o/gp), lp (Linear by its
# settings row, fleet column 4 `-`), bp (board); the Linear store is empty.
setup() {
  H=$T/h$1; scratch_rm "$H"
  mkdir -p "$H/env" "$H/logs" "$H/locks" "$H/ledger" "$H/settings"
  scratch_install_closure bin/issue-state-ledger.sh "$H" > /dev/null || { bad "case $1: closure install failed"; return 1; }
  : > "$H/env/global.env"
  printf 'LINEAR_API_KEY=%s\nLINEAR_TEAM=CRO\n' "$LKEY" > "$H/env/lp.env"
  printf 'gp o/gp -\nlp o/lp -\nbp o/bp /api/board\n' > "$H/fleet.txt"
  printf 'linear' > "$H/settings/tracker_adapter.lp"
  cat > "$H/bin/fleet-conf.sh" <<'EOF'
#!/bin/bash
F="$(dirname "$0")/../fleet.txt"
if [ "$1" = --projects ]; then awk '{print $1}' "$F"; exit 0; fi
case "$2" in repo) c=2 ;; board_prefix) c=3 ;; *) exit 1 ;; esac
v=$(awk -v p="$1" -v c="$c" '$1 == p {print $c}' "$F"); [ -n "$v" ] || exit 1; echo "$v"
EOF
  # A file-backed jobs client. WM_GET_RC forces the watermark read's rc;
  # PUT_FAIL names one key whose PUT fails.
  cat > "$H/bin/jobs-client.sh" <<'EOF'
_lf() { printf '%s/ledger/%s__%s' "$HARNESS" "$1" "$(printf '%s' "$2" | tr '/#' '__')"; }
job_ledger_get() {
  [ -n "${WM_GET_RC:-}" ] && return "$WM_GET_RC"
  local f; f=$(_lf "$1" "$2"); [ -f "$f" ] || return 2; cat "$f"
}
job_ledger_put() {
  [ -n "${PUT_FAIL:-}" ] && [ "$2" = "$PUT_FAIL" ] && return 1
  echo "$1 $2 $3" >> "$PUTLOG"; printf '%s' "$3" > "$(_lf "$1" "$2")"
}
setting_get() { local f="$HARNESS/settings/$1"; [ -f "$f" ] || return 2; cat "$f"; }
EOF
  chmod +x "$H/bin/"*.sh
  FIX=$T/fix$1; mkdir -p "$FIX"
  GHCALLS=$T/gh$1; PUTS=$T/puts$1; : > "$GHCALLS"; : > "$PUTS"
  l7923_setup "$T/s$1" "$DIR/tests/fixtures/linear-stub.bh-11451" || { bad "case $1: stub setup failed"; return 1; }
}
run() {
  HARNESS=$H HARNESS_ENV_DIR=$H/env GHCALLS=$GHCALLS PUTLOG=$PUTS FIX=$FIX PATH="$T/capbin:$T/fakebin:$PATH" bash "$H/bin/issue-state-ledger.sh"
}
ago() { date -u -d "$1 days ago" "+%Y-%m-%dT$2.000Z"; }   # ago <days> <HH:MM:SS> — a Linear updatedAt
z()   { printf '%s' "${1%.000Z}Z"; }                       # the tracker_list form of it
wm()  { cat "$H/ledger/issue_state_wm__$1" 2>/dev/null; }
lines() { grep "^$1 " "$PUTS"; }
logf() { cat "$H/logs/issue-state-ledger.log" 2>/dev/null; }
reqs() { l7923_count "${1:-}"; }
issue() { # issue <n> <state> <reason> <updated_at> — a GitHub issue
  printf '{"number":%s,"state":"%s","state_reason":%s,"updated_at":"%s"}' \
    "$1" "$2" "$( [ "$3" = null ] && echo null || echo "\"$3\"")" "$4"
}
page() { local f=$1; shift; local IFS=,; printf '[%s]\n' "$*" > "$FIX/p$f.json"; }
only() { printf '%s\n' "$@" > "$H/fleet.txt.only"; awk 'NR==FNR{k[$1]=1;next} ($1 in k)' "$H/fleet.txt.only" "$H/fleet.txt" > "$H/fleet.tmp" && mv "$H/fleet.tmp" "$H/fleet.txt"; }

U1=$(ago 3 10:00:00); U2=$(ago 2 10:00:00); U3=$(ago 1 10:00:00); U4=$(ago 20 10:00:00)
seed3() { # CRO-1 started, CRO-2 completed, CRO-3 canceled; stored out of order
  l7923_seed CRO-2 "two" "b" completed "$U2" ai-build
  l7923_seed CRO-3 "three" "b" canceled "$U3" ai-build
  l7923_seed CRO-1 "one" "b" started "$U1" ai-build
}

# L1 ------------------------------------------------------------------------
setup 1; only lp
seed3
l7923_seed CRO-4 "old" "b" started "$U4" ai-build
l7923_seed CRO-5 "unlabelled" "b" started "$U2" infra
run; eq "L1 rc" "$?" 0
eq "L1 puts" "$(lines issue_state)" "$(printf 'issue_state lp#1 open\nissue_state lp#2 closed\nissue_state lp#3 closed')"
eq "L1 watermark" "$(wm lp)" "$(z "$U3")"
eq "L1 one TrkIssues request" "$(reqs TrkIssues)" 1
eq "L1 Linear requests" "$(reqs)" 1
since=$(head -1 "$LS_STATE/since.log" 2>/dev/null)
want=$(date -u -d '14 days ago' +%s); got=$(date -u -d "$since" +%s 2>/dev/null || echo 0)
d=$((got - want)); [ "${d#-}" -le 120 ] && ok || bad "L1 since [$since] is not 14 days back"
eq "L1 gh calls" "$(grep -c . "$GHCALLS")" 0
eq "L1 stub gh calls" "$(l7923_gh_calls)" 0
grep -q 'projects=1 puts=3 closed=2 open=1 .*skiprows=0' <<<"$(logf)" && ok || bad "L1 summary: $(logf)"
eq "L1 no bad auth" "$(cat "$LS_STATE/authbad" 2>/dev/null)" ""

# L2 ------------------------------------------------------------------------
# Both arms in one run: gp on GitHub and lp on Linear hold the same three
# tickets, and the rows they write differ only in the project.
setup 2; only gp lp
seed3
page 1 "$(issue 1 open null 2026-11-20T01:00:00Z)" \
       "$(issue 2 closed completed 2026-11-20T02:00:00Z)" \
       "$(issue 3 closed not_planned 2026-11-20T03:00:00Z)"
run; eq "L2 rc" "$?" 0
eq "L2 gp puts" "$(lines issue_state | grep ' gp#')" "$(printf 'issue_state gp#1 open\nissue_state gp#2 closed\nissue_state gp#3 closed')"
eq "L2 the same rows on both arms" "$(lines issue_state | grep ' gp#' | sed 's/ gp#/ X#/')" "$(lines issue_state | grep ' lp#' | sed 's/ lp#/ X#/')"
grep -qx 'repos/o/gp/issues?state=all&since=.*&sort=updated&direction=asc&per_page=100&page=1' "$GHCALLS" \
  && ok || bad "L2 path shape: $(head -1 "$GHCALLS")"
eq "L2 gh calls (gp only)" "$(grep -c . "$GHCALLS")" 1
eq "L2 one Linear request (lp only)" "$(reqs)" 1
eq "L2 gp watermark" "$(wm gp)" 2026-11-20T03:00:00Z
eq "L2 lp watermark" "$(wm lp)" "$(z "$U3")"

# L3 ------------------------------------------------------------------------
setup 3; only lp
seed3
printf '%s' "$(z "$U2")" > "$H/ledger/issue_state_wm__lp"
run
eq "L3 since verbatim" "$(head -1 "$LS_STATE/since.log" 2>/dev/null)" "$(z "$U2")"
eq "L3 puts" "$(lines issue_state)" "$(printf 'issue_state lp#2 closed\nissue_state lp#3 closed')"
eq "L3 watermark" "$(wm lp)" "$(z "$U3")"

# L4 ------------------------------------------------------------------------
setup 4; only lp
seed3
printf '%s' "$(z "$U1")" > "$H/ledger/issue_state_wm__lp"
l7923_arm ratelimit TrkIssues
run; eq "L4 rc" "$?" 0
eq "L4 puts" "$(grep -c . "$PUTS")" 0
eq "L4 watermark held" "$(wm lp)" "$(z "$U1")"
grep -q 'STOP lp tracker_list rc 75' <<<"$(logf)" && ok || bad "L4 no STOP line: $(logf)"
grep -q 'stopped=1' <<<"$(logf)" && ok || bad "L4 summary: $(logf)"

# L5 ------------------------------------------------------------------------
setup 5; only lp
seed3
printf 'LINEAR_TEAM=CRO\n' > "$H/env/lp.env"
run; eq "L5 rc" "$?" 0
grep -q 'SKIP lp no tracker context' <<<"$(logf)" && ok || bad "L5 no SKIP line: $(logf)"
eq "L5 Linear requests" "$(reqs)" 0
eq "L5 gh calls" "$(grep -c . "$GHCALLS")" 0
eq "L5 stub gh calls" "$(l7923_gh_calls)" 0
eq "L5 puts" "$(grep -c . "$PUTS")" 0
grep -q 'skipped=1' <<<"$(logf)" && ok || bad "L5 summary: $(logf)"

# L6 ------------------------------------------------------------------------
setup 6; only lp
seed3
ISSUE_STATE_MAX_PUTS=2 run
eq "L6 puts" "$(grep -c '^issue_state ' "$PUTS")" 2
eq "L6 watermark" "$(wm lp)" "$(z "$U2")"
grep -q "DEFERRED lp at $(z "$U2")" <<<"$(logf)" && ok || bad "L6 no DEFERRED line: $(logf)"
: > "$PUTS"
run
grep -qx 'issue_state lp#3 closed' "$PUTS" && ok || bad "L6 the next run did not PUT the third: $(cat "$PUTS")"
eq "L6 watermark after" "$(wm lp)" "$(z "$U3")"

# L7 ------------------------------------------------------------------------
setup 7; only lp
seed3
U7=$(date -u -d '1 days ago' '+%Y-%m-%dT11:00:00.000Z')
l7923_seed cro_7 "no number" "b" started "$U7" ai-build
run
eq "L7 puts" "$(grep -c '^issue_state ' "$PUTS")" 3
grep -q 'cro' "$PUTS" && bad "L7 the bad key was written" || ok
grep -q 'SKIPROW lp cro_7' <<<"$(logf)" && ok || bad "L7 no SKIPROW line: $(logf)"
eq "L7 watermark passes it" "$(wm lp)" "$(z "$U7")"
grep -q 'puts=3 .*skiprows=1' <<<"$(logf)" && ok || bad "L7 summary: $(logf)"

# L8 ------------------------------------------------------------------------
setup 8; only lp
seed3
PUT_FAIL='lp#2' run
eq "L8 puts before the failure" "$(grep -c '^issue_state ' "$PUTS")" 1
eq "L8 watermark is CRO-1" "$(wm lp)" "$(z "$U1")"
grep -q 'STOP lp PUT lp#2 failed' <<<"$(logf)" && ok || bad "L8 no STOP line: $(logf)"
: > "$PUTS"
run
grep -qx 'issue_state lp#2 closed' "$PUTS" && ok || bad "L8 the next run did not re-PUT lp#2: $(cat "$PUTS")"
eq "L8 watermark after recovery" "$(wm lp)" "$(z "$U3")"

# L9 ------------------------------------------------------------------------
setup 9; only bp
seed3
printf 'jp o/jp -\n' >> "$H/fleet.txt"
printf 'jira' > "$H/settings/tracker_adapter.jp"
page 1 "$(issue 1 open null 2026-11-20T01:00:00Z)"
run; eq "L9 rc" "$?" 0
eq "L9 Linear requests" "$(reqs)" 0
eq "L9 gh calls" "$(grep -c . "$GHCALLS")" 0
eq "L9 puts" "$(grep -c . "$PUTS")" 0
grep -q 'projects=0 puts=0' <<<"$(logf)" && ok || bad "L9 summary: $(logf)"

# L10 -----------------------------------------------------------------------
setup 10; only gp
seed3
printf 'linear' > "$H/settings/tracker_adapter.gp"
printf 'LINEAR_API_KEY=%s\nLINEAR_TEAM=CRO\n' "$LKEY" > "$H/env/gp.env"
page 1 "$(issue 9 open null 2026-11-20T01:00:00Z)"
run
eq "L10 gh calls" "$(grep -c . "$GHCALLS")" 0
eq "L10 TrkIssues" "$(reqs TrkIssues)" 1
eq "L10 puts" "$(lines issue_state)" "$(printf 'issue_state gp#1 open\nissue_state gp#2 closed\nissue_state gp#3 closed')"

# L11 -----------------------------------------------------------------------
setup 11; only lp
l7923_seed CRO-120 "one-twenty" "b" completed "$U2" ai-build
l7923_seed CRO-12 "twelve" "b" started "$U1" ai-build
run
eq "L11 puts" "$(lines issue_state)" "$(printf 'issue_state lp#12 open\nissue_state lp#120 closed')"

# A1-A3: trk_gh_issues_since_page -------------------------------------------
setup 20
A() { # A <slug> <since> <page> — the helper in a subshell; prints its rc
  ( PATH="$T/fakebin:$PATH"; HARNESS=$H; export GHCALLS FIX HARNESS
    . "$H/bin/lib/gh-rest.sh" && . "$H/bin/lib/tracker/github-issues.sh" || exit 99
    TRK_SLUG="$1"; trk_gh_issues_since_page "$2" "$3" > /dev/null; echo $? )
}
eq "A1 rc" "$(A o/gp 2026-11-01T00:00:00Z 2)" 0
eq "A1 path" "$(cat "$GHCALLS")" 'repos/o/gp/issues?state=all&since=2026-11-01T00:00:00Z&sort=updated&direction=asc&per_page=100&page=2'
: > "$GHCALLS"
eq "A2 bad since" "$(A o/gp 2026-11-01 1)" 1
eq "A2 page 0" "$(A o/gp 2026-11-01T00:00:00Z 0)" 1
eq "A2 page 10000" "$(A o/gp 2026-11-01T00:00:00Z 10000)" 1
eq "A2 bad slug" "$(A 'o/g p' 2026-11-01T00:00:00Z 1)" 1
eq "A2 no call" "$(grep -c . "$GHCALLS")" 0
echo 429 > "$FIX/p3.status"
eq "A3 429 is 75" "$(A o/gp 2026-11-01T00:00:00Z 3)" 75

# R1 ------------------------------------------------------------------------
eq "R1 allowlist" "$(grep -cxF bin/issue-state-ledger.sh "$DIR/tests/fixtures/tracker-direct-allowlist.txt")" 0

echo "issue-state-ledger-tracker: $PASS passed, $FAIL failed"
[ "$FAIL" = 0 ]
