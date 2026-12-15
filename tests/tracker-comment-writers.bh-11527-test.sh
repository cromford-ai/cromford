#!/bin/bash
# tests/tracker-comment-writers.bh-11527-test.sh — BH-11527 (slice C3 of
# BH-11451): five scripts send their GitHub thread calls through the tracker
# seam (bin/lib/tracker.sh, bin/lib/tracker/*.sh), with every request the
# same as before, and leave the tracker-direct allowlist.
#
#   S1  trk_gh_comment_text over the real gh_rest: the exact argv
#       `api -i -X POST repos/o/r/issues/31/comments -f body=@mergifyio queue`,
#       rc 0, GH_REST_STATUS 201 in the caller
#   S2  the same with a 422 answer: rc non-zero, GH_REST_STATUS 422
#   S3  bad args for each helper (slug, number, text, body file, TRK_GH_CLI
#       that is not a function: the gh fake's own path): rc 1, no gh call
#   S4  TRK_DRY=1 for both writers: DRYRUN, one TRK_LOG line, no gh call
#   S5  trk_gh_cli_comments: argv `api --paginate repos/o/r/issues/5/comments?per_page=100`
#   S6  S5 with gh failing: rc 1, gh's stderr line passed through
#   S7  TRK_GH_CLI=<function>: the function gets the argv, gh does not
#   S8  trk_gh_cli_comment: argv `api repos/o/r/issues/7/comments -F body=@<f>`,
#       GH_TOKEN in front reaches gh's env
#   S9  sourcing twice is inert, prints nothing, no call under set -u
#   A1  bin/lib/autoenqueue.sh _ae_send: a recover read (GET ...comments?since=)
#       then the `@mergifyio queue` POST with -f, both on the PR thread
#   L1  bin/lib/live-probes.sh: lp_run_for_head POSTs the report on the PR
#       thread, and lp_evidence reads that same comment back (also from page 2
#       behind a full page 1); a failed read
#       says "could not be read"
#   H1  bin/hub-probe.sh (the lane as shipped): a `-` project posts one comment
#       with -F body=@...; H2 a board project (column 4 CRO) posts nothing
#   W1  bin/staff/watchman-collect.sh (as shipped): a rotated credential's
#       filed issue is closed with ONE PATCH, state=closed state_reason=completed
#   F1  bin/fly-pool.sh calls the seam on 6 lines; F2 no direct call is left;
#       F3 pool_hold_comments_gh with no seam is `unreadable` rc 2, with the
#       seam its hold__gh gets the --paginate argv
#   R1  the ratchet scan over the five files finds nothing, and none of the
#       five is on tests/fixtures/tracker-direct-allowlist.txt
set -uo pipefail
. "$(dirname "$0")/lib/scratch.sh" || exit 1
DIR=$(cd "$(dirname "$0")/.." && pwd)
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); }
bad() { FAIL=$((FAIL+1)); echo "FAIL: $1"; }
eq()  { [ "$2" = "$3" ] && ok || bad "$1: want [$3] got [$2]"; }
command -v jq >/dev/null 2>&1 || { echo "tracker-comment-writers: jq is required"; exit 1; }
SEAM="$DIR/bin/lib/tracker/gh-thread.sh"
[ -r "$SEAM" ] && ok || bad "bin/lib/tracker/gh-thread.sh is missing"

# ═════ the fake gh: logs argv (and GH_TOKEN) per case, answers per case ══════
mkdir -p "$T/fakebin"
cp "$DIR/tests/lib/rest-emit.sh" "$T/fakebin/restpr"; chmod +x "$T/fakebin/restpr"
cat > "$T/fakebin/gh" <<'SH'
#!/bin/bash
printf '%s\n' "$*" >> "$GHLOG"
printf '%s\n' "${GH_TOKEN:-}" >> "$GHLOG.tok"
case "${GH_MODE:-ok}" in
  fail) echo "gh: HTTP 502 bad gateway" >&2; exit 1 ;;
  422) restpr --raw 422 '{"message":"Validation Failed"}'; exit 1 ;;
esac
case "$*" in
  "api -i -X POST "*) restpr --raw 201 '{"id":901}' ;;
  "api --paginate "*) echo '[{"id":1,"body":"one"}]' ;;
  "api repos/"*) echo '{"id":902}' ;;
esac
exit 0
SH
chmod +x "$T/fakebin/gh"
export PATH="$T/fakebin:$PATH"
# newcase <name> — a fresh log for one case (unique per case, no shared data).
newcase() { CASE="$T/case-$1"; mkdir -p "$CASE"; export GHLOG="$CASE/gh.log"; : > "$GHLOG"; : > "$GHLOG.tok"; }
ghn() { grep -c . "$GHLOG" 2>/dev/null || true; }

# S1-S4 load the real bin/lib/gh-rest.sh, whose ledger and lane gate write
# under $HARNESS (default /root/harness). scratch.sh unsets HARNESS, so point
# it at a scratch root: no fixture call may reach a live box's state.
export HARNESS="$T/h"; mkdir -p "$HARNESS/state" "$HARNESS/logs"
# ── S1 ──
newcase s1
out=$(bash -c '. "$1/bin/lib/gh-rest.sh"; . "$2"
  TRK_SLUG=o/r trk_gh_comment_text 31 "@mergifyio queue" > "$3/ans"; rc=$?
  printf "%s %s\n" "$rc" "${GH_REST_STATUS:-unset}"' _ "$DIR" "$SEAM" "$CASE" 2>&1)
eq "S1 rc and status" "$out" "0 201"
eq "S1 argv" "$(cat "$GHLOG")" "api -i -X POST repos/o/r/issues/31/comments -f body=@mergifyio queue"
eq "S1 answer" "$(jq -r .id "$CASE/ans" 2>/dev/null)" 901
cat "$HARNESS"/state/gh-rest-ledger/*.tsv 2>/dev/null | awk -F'\t' '$4=="POST" && $6=="201"' | grep -q . && ok \
  || bad "S1 the gh_rest ledger row did not land in the scratch HARNESS"
# ── S2 ──
newcase s2
out=$(GH_MODE=422 bash -c '. "$1/bin/lib/gh-rest.sh"; . "$2"
  TRK_SLUG=o/r trk_gh_comment_text 31 "@mergifyio queue" > /dev/null; rc=$?
  printf "%s %s\n" "$rc" "${GH_REST_STATUS:-unset}"' _ "$DIR" "$SEAM" 2>&1)
[ "${out%% *}" != 0 ] && ok || bad "S2 a 422 answered rc 0: $out"
eq "S2 status" "${out##* }" 422
# ── S3 ──
newcase s3
: > "$CASE/body.md"
s3() { # s3 <VAR=val,...> <fn> <args...> — rc 1, no gh call
  local rc vars="$1"; shift
  local -a envs; IFS=, read -r -a envs <<<"$vars"
  env "${envs[@]}" bash -c '. "$1/bin/lib/gh-rest.sh"; . "$2"; shift 2; "$@"' _ "$DIR" "$SEAM" "$@" >/dev/null 2>&1; rc=$?
  eq "S3 rc [$vars] $*" "$rc" 1
}
s3 TRK_SLUG=o trk_gh_comment_text 31 x
s3 TRK_SLUG=o/r trk_gh_comment_text 1a x
s3 TRK_SLUG=o/r trk_gh_comment_text 31 ""
s3 TRK_SLUG=o trk_gh_cli_comments 5
s3 TRK_SLUG=o/r trk_gh_cli_comments 1a
s3 "TRK_SLUG=o/r,TRK_GH_CLI=$T/fakebin/gh" trk_gh_cli_comments 5
s3 TRK_SLUG=o/r trk_gh_cli_comment 7 "$CASE/missing.md"
s3 TRK_SLUG=o/r trk_gh_cli_comment 1a "$CASE/body.md"
s3 "TRK_SLUG=o/r,TRK_GH_CLI=$T/fakebin/gh" trk_gh_cli_comment 7 "$CASE/body.md"
eq "S3 gh calls" "$(ghn)" 0
# Control: the same wrapper with good args reaches gh, so the rc 1s above are
# the helpers' refusals and not a wrapper that never ran them.
env TRK_SLUG=o/r bash -c '. "$1/bin/lib/gh-rest.sh"; . "$2"; shift 2; "$@"' _ "$DIR" "$SEAM" trk_gh_cli_comments 5 >/dev/null 2>&1
eq "S3 control: a good call through the same wrapper reaches gh" "$(ghn)" 1
# ── S4 ──
newcase s4
echo body > "$CASE/body.md"
out=$(bash -c '. "$1/bin/lib/gh-rest.sh"; . "$2"
  TRK_SLUG=o/r TRK_DRY=1 TRK_LOG="$3/trk.log" trk_gh_comment_text 31 "@mergifyio queue"; echo "rc=$?"
  TRK_SLUG=o/r TRK_DRY=1 TRK_LOG="$3/trk.log" trk_gh_cli_comment 7 "$3/body.md"; echo "rc=$?"' _ "$DIR" "$SEAM" "$CASE" 2>&1)
eq "S4 DRYRUN lines" "$(grep -c '^DRYRUN gh api' <<<"$out")" 2
eq "S4 rcs" "$(grep -c '^rc=0$' <<<"$out")" 2
eq "S4 TRK_LOG lines" "$(grep -c . "$CASE/trk.log" 2>/dev/null)" 2
eq "S4 gh calls" "$(ghn)" 0
# ── S5 ──
newcase s5
out=$(bash -c '. "$1"; TRK_SLUG=o/r trk_gh_cli_comments 5; echo "rc=$?"' _ "$SEAM" 2>&1)
eq "S5 argv" "$(cat "$GHLOG")" "api --paginate repos/o/r/issues/5/comments?per_page=100"
eq "S5 stdout" "$out" '[{"id":1,"body":"one"}]
rc=0'
# ── S6 ──
newcase s6
out=$(GH_MODE=fail bash -c '. "$1"; TRK_SLUG=o/r trk_gh_cli_comments 5 2>"$2/err"; echo "rc=$?"' _ "$SEAM" "$CASE" 2>&1)
eq "S6 rc" "$out" "rc=1"
eq "S6 stderr" "$(cat "$CASE/err")" "gh: HTTP 502 bad gateway"
# ── S7 ──
newcase s7
FNLOG="$CASE/fn.log" bash -c '. "$1"; myfn() { printf "myfn %s\n" "$*" >> "$FNLOG"; }
  TRK_SLUG=o/r TRK_GH_CLI=myfn trk_gh_cli_comments 5' _ "$SEAM" >/dev/null 2>&1
eq "S7 the function's argv" "$(cat "$CASE/fn.log" 2>/dev/null)" "myfn api --paginate repos/o/r/issues/5/comments?per_page=100"
eq "S7 gh calls" "$(ghn)" 0
# ── S8 ──
newcase s8
echo hello > "$CASE/body.md"
out=$(bash -c '. "$1"; GH_TOKEN=tok-x TRK_SLUG=o/r trk_gh_cli_comment 7 "$2/body.md"; echo "rc=$?"' _ "$SEAM" "$CASE" 2>&1)
eq "S8 argv" "$(cat "$GHLOG")" "api repos/o/r/issues/7/comments -F body=@$CASE/body.md"
eq "S8 token" "$(cat "$GHLOG.tok")" tok-x
eq "S8 rc" "$(tail -1 <<<"$out")" "rc=0"
# ── S9 ──
newcase s9
out=$(bash -c 'set -u; . "$1"; . "$1"; declare -F | grep -c " trk_gh_"' _ "$SEAM" 2>&1)
eq "S9 functions defined once, nothing printed" "$out" 7  # 3 (BH-11527) + 4 command-lib calls (BH-11452)
eq "S9 gh calls at source time" "$(ghn)" 0

# ═════ A1: bin/lib/autoenqueue.sh _ae_send ═══════════════════════════════════
newcase a1
mkdir -p "$CASE/h/state"
cat > "$CASE/stubs.sh" <<'SH'
gh_rest() {
  printf '%s\n' "$*" >> "$GHLOG"
  case "$1" in
    GET) GH_REST_STATUS=200; echo '[]' ;;
    POST) GH_REST_STATUS=201; echo '{"id":77}' ;;
  esac
}
gh_repo_use_pat() { GH_REPO_PAT_RUNG=default; return 0; }
_ae_since() { echo 2026-12-01T00:00:00Z; }
_ae_record() { printf '%s %s\n' "$3" "${4:-}" >> "$CASE/ledger"; }
_ae_skip() { printf 'skip %s\n' "$*" >> "$CASE/ledger"; }
mc_log() { :; }
_ae_alert() { :; }
SH
CASE="$CASE" bash -c 'export H="$CASE/h"; . "$1/bin/lib/autoenqueue.sh"; . "$CASE/stubs.sh"
  AE_SLUG=o/r AE_NUM=31 AE_URL=https://github.com/o/r/pull/31 AE_HEAD=abc AE_KEY=k AE_JOB=- AE_RECOVER=1 AE_STATUS=posting
  _ae_send; echo "rc=$?" > "$CASE/rc"' _ "$DIR" 2>"$CASE/err"
eq "A1 rc" "$(cat "$CASE/rc" 2>/dev/null)" "rc=0"
eq "A1 calls" "$(cat "$GHLOG")" "GET repos/o/r/issues/31/comments?since=2026-12-01T00:00:00Z&per_page=100
POST repos/o/r/issues/31/comments -f body=@mergifyio queue"
grep -q '^enqueued .*"comment_id":77' "$CASE/ledger" 2>/dev/null && ok || bad "A1 no enqueued row after the 201: $(cat "$CASE/ledger" 2>/dev/null) $(cat "$CASE/err")"

# ═════ L1: bin/lib/live-probes.sh, the report POST and its read-back ═════════
newcase l1
LH="$CASE/h"; mkdir -p "$LH/bin" "$LH/state" "$LH/logs"
printf '#!/bin/bash\necho "held=1 holder=hub epoch=42"\nexit 0\n' > "$LH/bin/hub-lease.sh"; chmod +x "$LH/bin/hub-lease.sh"
echo '[]' > "$CASE/thread.json"
cat > "$CASE/stubs.sh" <<'SH'
gh_rest() {
  local m="$1" p="$2" a f=""; shift 2
  printf '%s %s %s\n' "$m" "$p" "$*" >> "$GHLOG"
  case "$m $p" in
    "POST repos/"*/comments)
      for a in "$@"; do case "$a" in body=@*) f="${a#body=@}" ;; esac; done
      jq -Rs '{user:{login:"cromford[bot]",type:"Bot"},body:.}' < "$f" > "$CASE/c.json"
      jq --slurpfile c "$CASE/c.json" '. + $c' "$CASE/thread.json" > "$CASE/t.next" && mv "$CASE/t.next" "$CASE/thread.json"
      GH_REST_STATUS=201; cat "$CASE/c.json" ;;
    "GET repos/"*/issues/41/comments*)
      [ -f "$CASE/read.fail" ] && { GH_REST_STATUS=503; return 1; }
      # paged: page 1 is 100 filler comments, page 2 is the real thread.
      if [ -f "$CASE/paged" ] && [ "${p##*page=}" = 1 ]; then
        GH_REST_STATUS=200; jq -n '[range(100) | {user:{login:"someone"},body:"filler"}]'; return 0
      fi
      GH_REST_STATUS=200; cat "$CASE/thread.json" ;;
    "GET repos/"*/pulls/41) GH_REST_STATUS=200; cat "$CASE/pr.json" ;;
    "PATCH repos/"*/pulls/*) GH_REST_STATUS=200; echo '{}' ;;
    *) GH_REST_STATUS=404; return 1 ;;
  esac
}
gh_auth_for() { export GH_TOKEN=ghs_fixture_app; }
_jobs_req() { echo '{}'; }
SH
LHEAD=$(printf 'c%.0s' {1..40})
jq -n --arg h "$LHEAD" --arg b "$(printf 'x\n\n```live-probes\nprobe: hub-lease bin/hub-lease.sh check\n```\n')" \
  '{number:41,head:{sha:$h},body:$b}' > "$CASE/pr.json"
( export HARNESS="$LH" LIVE_PROBES_CATALOG="$DIR/catalog/live-probes.tsv" CASE
  . "$DIR/bin/lib/live-probes.sh"; . "$CASE/stubs.sh"
  lp_run_for_head example-org/demo-os 41 "$LHEAD" "$CASE/pr.json" ) > "$CASE/out" 2>&1
eq "L1 one report POST on the PR thread" "$(grep -c '^POST repos/example-org/demo-os/issues/41/comments -F body=@' "$GHLOG")" 1
ev=$( export HARNESS="$LH" CASE; . "$DIR/bin/lib/live-probes.sh"; . "$CASE/stubs.sh"; lp_evidence example-org/demo-os 41 "$LHEAD" 2>&1)
grep -q 'held=1 holder=hub epoch=42' <<<"$ev" && ok || bad "L1 lp_evidence did not read back the posted report: $ev"
eq "L1 the read path" "$(grep -c '^GET repos/example-org/demo-os/issues/41/comments?per_page=100&page=1 ' "$GHLOG")" 1
# A full first page: the read goes on to page 2 and finds the report there.
touch "$CASE/paged"
ev=$( export HARNESS="$LH" CASE; . "$DIR/bin/lib/live-probes.sh"; . "$CASE/stubs.sh"; lp_evidence example-org/demo-os 41 "$LHEAD" 2>&1)
grep -q 'held=1 holder=hub epoch=42' <<<"$ev" && ok || bad "L1 the report on page 2 was not read: $ev"
eq "L1 the page-2 read path" "$(grep -c '^GET repos/example-org/demo-os/issues/41/comments?per_page=100&page=2 ' "$GHLOG")" 1
rm -f "$CASE/paged"
touch "$CASE/read.fail"
ev=$( export HARNESS="$LH" CASE; . "$DIR/bin/lib/live-probes.sh"; . "$CASE/stubs.sh"; lp_evidence example-org/demo-os 41 "$LHEAD" 2>&1)
grep -qF 'the PR comments could not be read, HTTP 503' <<<"$ev" && ok || bad "L1 a failed read: $ev"

# ═════ H1/H2: bin/hub-probe.sh as shipped ═════════════════════════════════════
newcase h
HH="$CASE/h"; mkdir -p "$HH"
cp -rs "$DIR/bin" "$HH/bin"
rm -f "$HH/bin/alert-line.sh"; printf '#!/bin/bash\nexit 0\n' > "$HH/bin/alert-line.sh"; chmod +x "$HH/bin/alert-line.sh"
cat > "$HH/fleet.conf" <<'CONF'
bp   o/r        -                 -    5  local
cro  o/cro      https://cro.test  CRO  3  local
CONF
cat > "$CASE/fx.sh" <<'SH'
lane_gate_or_exit() { :; }
lane_env_apply() { :; }
lane_switch() { return 1; }
_jobs_req() {
  case "$2" in
    /api/hub-probe/claim) cat "$FXT/claim" ;;
    /api/hub-probe/count-today*) echo '{"count":0}' ;;
    *) echo '{"ok":true}' ;;
  esac
}
gh_rest_issue_comments() { echo '[]'; }
gh_rest() { printf 'gh_rest %s\n' "$*" >> "$GHLOG"; GH_REST_STATUS=201; echo '{"id":1}'; }
hp_run() { echo 'probe says ok'; HP_HTTP_STATUS=200; return 0; }
hp_on_pass() { return 0; }
SH
hrow() { jq -nc --arg p "$1" --arg k "$2" '{rows:[{id:7, project:$p, ticket_key:$k, probe:"app-status-write",
  args:["o/r","0123456789abcdef0123456789abcdef01234567"]}]}' > "$CASE/claim"; }
htick() { scratch_rm "$HH/state"; scratch_rm "$HH/logs"; scratch_rm "$HH/locks"; : > "$GHLOG"
  env HARNESS="$HH" FLEET_CONF="$HH/fleet.conf" FXT="$CASE" HUB_PROBE_FIXTURE="$CASE/fx.sh" HARNESS_TEST_SANDBOX=1 \
    bash "$HH/bin/hub-probe.sh" > "$CASE/tick.out" 2>&1; }
hrow bp BH-12; htick
eq "H1 one POST" "$(grep -c . "$GHLOG")" 1
grep -qx "gh_rest POST repos/o/r/issues/12/comments -F body=@.*/body.md" "$GHLOG" && ok || bad "H1 POST argv: $(cat "$GHLOG") $(cat "$CASE/tick.out")"
grep -q 'commented=1' "$HH/logs/hub-probe.log" 2>/dev/null && ok || bad "H1 summary: $(cat "$HH/logs/hub-probe.log" 2>/dev/null)"
hrow cro CRO-12; htick
eq "H2 board project: no gh_rest" "$(grep -c . "$GHLOG")" 0
grep -q 'not-configured=1' "$HH/logs/hub-probe.log" 2>/dev/null && ok || bad "H2 not-configured: $(cat "$HH/logs/hub-probe.log" 2>/dev/null)"

# ═════ W1: bin/staff/watchman-collect.sh as shipped, the rotated close ═══════
if command -v node >/dev/null 2>&1 && command -v git >/dev/null 2>&1; then
  newcase w1
  WH="$CASE/h"; FXT="$CASE/fx"; mkdir -p "$WH/bin" "$FXT" "$CASE/repos"
  scratch_install_closure bin/jobs-client.sh "$WH" >/dev/null || bad "W1 scratch_install_closure jobs-client"
  scratch_install_closure bin/staff/watchman-collect.sh "$WH" >/dev/null || bad "W1 scratch_install_closure the collector"
  [ -r "$WH/bin/lib/tracker/github-issues.sh" ] && ok || bad "W1 the closure did not copy the tracker seam"
  cp -r "$DIR/agent-core" "$WH/agent-core"
  printf '#!/bin/bash\nexit 0\n' > "$WH/bin/lane-alert.sh"; printf '#!/bin/bash\nexit 0\n' > "$WH/bin/fleet-conf.sh"
  chmod +x "$WH/bin/lane-alert.sh" "$WH/bin/fleet-conf.sh"
  printf '#!/bin/bash\nwhile [ $# -gt 0 ]; do [ "$1" = --report-path ] && echo "[]" > "$2"; shift; done\nexit 0\n' > "$CASE/gitleaks"
  chmod +x "$CASE/gitleaks"
  cat > "$CASE/wmfx.sh" <<'SH'
_jobs_req() { [ "$1 $2" = "GET /api/staff/findings?agent=watchman" ] && { cat "$FXT/findings.json"; return 0; }; return 1; }
_jobs_req_file() { [ "$1 $2" = "POST /api/staff/outcomes" ] && { printf '{"ok":true}'; return 0; }; return 1; }
gh_rest() { printf 'gh_rest %s\n' "$*" >> "$GHLOG"; GH_REST_STATUS=200; echo '{"number":7,"state":"closed"}'; return 0; }
SH
  WNOW=1792065600
  wday() { date -u -d "@$1" +%Y-%m-%d; }
  OLD=$(wday $((WNOW - 10 * 86400)))
  mkdir -p "$WH/catalog/staff-rotations.d" "$WH/state/staff/watchman/due"
  jq -n --arg d "$(wday "$WNOW")" '{id: "fx-cred", where: "env file global.env, variable FX_CRED", owner: "ops@example.com",
    rotated_at: $d, every_days: 90}' > "$WH/catalog/staff-rotations.d/fx-cred.json"
  echo "$OLD" > "$WH/state/staff/watchman/due/fx-cred"
  wfind() { # wfind <status> <url>
    local fp
    fp=$(node --input-type=module -e "import { fingerprint } from '$DIR/agent-core/src/index.js'; console.log(fingerprint(JSON.parse(process.argv[1])));" \
      "{\"check\":\"rotation-due\",\"credential\":\"fx-cred\",\"due\":\"$OLD\"}")
    jq -n --arg f "$fp" --arg s "$1" --arg u "$2" '{agent: "watchman", truncated: false, findings: [{fingerprint: $f, status: $s, ticket_url: $u}]}' > "$FXT/findings.json"
  }
  wrun() { env HARNESS="$WH" FXT="$FXT" WM_FIXTURE="$CASE/wmfx.sh" HARNESS_TEST_SANDBOX=1 WM_NOW="$WNOW" \
    WM_GITLEAKS="$CASE/gitleaks" WM_REPOS_ROOT="$CASE/repos" LANE_GATE_DISABLE=1 JOBS_URL= CONSOLE_URL= \
    bash "$WH/bin/staff/watchman-collect.sh" > "$CASE/out" 2> "$CASE/err"; }
  wfind filed https://github.com/fx-org/fx-repo/issues/7; wrun
  eq "W1 one PATCH" "$(grep -c '^gh_rest PATCH' "$GHLOG")" 1
  eq "W1 the close" "$(grep '^gh_rest PATCH' "$GHLOG")" "gh_rest PATCH repos/fx-org/fx-repo/issues/7 -f state=closed -f state_reason=completed"
  [ ! -e "$WH/state/staff/watchman/due/fx-cred" ] && ok || bad "W1 the latch was kept after a good close: $(cat "$CASE/err")"
  # Near misses: a pull URL and a digested finding close nothing.
  echo "$OLD" > "$WH/state/staff/watchman/due/fx-cred"; : > "$GHLOG"
  wfind filed https://github.com/fx-org/fx-repo/pull/7; wrun
  eq "W1 a /pull/ URL: no PATCH" "$(grep -c '^gh_rest PATCH' "$GHLOG")" 0
  echo "$OLD" > "$WH/state/staff/watchman/due/fx-cred"; : > "$GHLOG"
  wfind digested https://github.com/fx-org/fx-repo/issues/7; wrun
  eq "W1 a digested finding: no PATCH" "$(grep -c '^gh_rest PATCH' "$GHLOG")" 0
else
  bad "W1 needs node and git"
fi

# ═════ F1-F3: bin/fly-pool.sh ═════════════════════════════════════════════════
POOL="$DIR/bin/fly-pool.sh"
# 2 hold/re-arm reads (pool_rearm_gh has two token arms, so 3 lines) + 3 POSTs.
eq "F1 seam calls in the render" "$(grep -cE 'trk_gh_cli_comments "|trk_gh_cli_comment "' "$POOL")" 6
# The ratchet's own scan (tests/tracker-direct-calls-ratchet.bh-7919-test.sh tdc_scan).
rscan() {
  awk '
    /^[[:space:]]*#/ { next }
    /(^|[^A-Za-z0-9_])board_prefix([^A-Za-z0-9_]|$)/ ||
    (/gh_rest|gh api|gh-rest-shim/ && /\/issues/) ||
    /(^|[^A-Za-z0-9_-])gh issue([^A-Za-z0-9_]|$)/ ||
    (/curl/ && (/\/tickets/ || /\/boards/)) { print FILENAME ": " $0 }
  ' "$@"
}
eq "F2 no direct call in the render" "$(rscan "$POOL")" ""
newcase f3
sed -n '/^pool_hold_comments_gh() {$/,/^}$/p' "$POOL" > "$CASE/fn.sh"
[ -s "$CASE/fn.sh" ] && ok || bad "F3 pool_hold_comments_gh not found in the render"
cat > "$CASE/stubs.sh" <<'SH'
hold__arm() { :; }
hold__gh() { printf 'hold__gh %s\n' "$*" >> "$GHLOG"; echo '[{"id":3,"body":"x"}]'; }
SH
bash -c '. "$1"; . "$2"; pool_hold_comments_gh "$3/out" o/r 5; echo "rc=$?" > "$3/rc"' _ "$CASE/stubs.sh" "$CASE/fn.sh" "$CASE" 2>/dev/null
eq "F3 no seam: rc 2" "$(cat "$CASE/rc")" "rc=2"
eq "F3 no seam: the unreadable line names the seam" "$(cat "$CASE/out.err" 2>/dev/null)" "unreadable	the tracker seam bin/lib/tracker/gh-thread.sh is not loaded"
eq "F3 no seam: no read" "$(ghn)" 0
rm -f "$CASE/out" "$CASE/out.err"
bash -c '. "$1"; . "$2"; . "$4"; pool_hold_comments_gh "$3/out" o/r 5; echo "rc=$?" > "$3/rc"' _ "$CASE/stubs.sh" "$CASE/fn.sh" "$CASE" "$SEAM" 2>/dev/null
eq "F3 seam: rc 0" "$(cat "$CASE/rc")" "rc=0"
eq "F3 seam: hold__gh argv" "$(cat "$GHLOG")" "hold__gh api --paginate repos/o/r/issues/5/comments?per_page=100"
eq "F3 seam: the comments" "$(jq -c '[(.comments|length), .comments[0].id, .comments[0].body]' "$CASE/out" 2>/dev/null)" '[1,3,"x"]'
eq "F3 gh binary not called" "$(grep -c . "$GHLOG.tok")" 0

# ═════ R1: the five files are off the ratchet ═════════════════════════════════
FIVE="bin/fly-pool.sh bin/hub-probe.sh bin/lib/autoenqueue.sh bin/lib/live-probes.sh bin/staff/watchman-collect.sh"
for f in $FIVE; do
  eq "R1 direct calls in $f" "$(rscan "$DIR/$f")" ""
  eq "R1 $f on the allowlist" "$(grep -cxF "$f" "$DIR/tests/fixtures/tracker-direct-allowlist.txt")" 0
done

echo "tracker-comment-writers: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
