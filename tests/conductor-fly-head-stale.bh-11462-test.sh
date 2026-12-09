#!/bin/bash
# tests/conductor-fly-head-stale.bh-11462-test.sh — BH-11462: with the per-PR
# hub-load: drives one whole tick of bin/merge-conductor.sh; the fault is in the tick's row write, not in one library function
# work on the Fly lane (conductor_workers_on_fly on), a machine run reads and
# writes no hub row. A hub row for an OLD head (REBASING, a prequeue-red or a
# queue-ejected-twice park), or a row past its state's TTL, was never read
# again: each tick enqueued one more merge-conductor-pr row and the hub row
# stayed. mc_fly_hub_reread now runs that PR on the hub for the tick.
#
# Driven through the REAL bin/merge-conductor.sh tick (gh and git stubbed, the
# fixture of tests/conductor-fly-fallback.bh-6817-test.sh) against the REAL
# jobs worker (tests/lib/lane-runs-worker.bh-6124.mjs). A "local worker" is a
# PR whose CI the tick read: only pr_worker reads actions/runs for a head.
# Every case has its own PR number, its own list and its own worker.
#
#   F1  row REBASING on head A (job of A done rc 3), PR head B, newest machine
#       row done HEAD_MOVED deferred=- -> fallback=row-head-stale; after the
#       tick the row is on B and not REBASING; `rebasedone <key> <A>` recorded
#   F2  row BLOCKED_HUMAN prequeue-red on A, PR head B -> fallback; row on B,
#       the prequeue-red park of A is gone
#   F3  row WAIT_REVIEW on B past MC_TTL_WAIT_REVIEW -> one
#       fallback=stuck-past-ttl, the hub worker ran, one flystuck marker
#   F4  a second tick on the same (head, state, since) -> no fallback, enqueued
#   F5  row BLOCKED_HUMAN queue-ejected-twice on A, PR head B -> fallback, B
#   F6  F1's fixture with MC_FLY_HUB_REREAD=0 -> today's `enqueued` line
#   U1  mc_fly_hub_reread, the row-head-stale table
#   U2  mc_fly_hub_reread, the stuck-past-ttl table
#
# Run from anywhere: tests/conductor-fly-head-stale.bh-11462-test.sh (exit 0 = pass)
set -uo pipefail
# shellcheck source=tests/lib/scratch.sh
. "$(dirname "$0")/lib/scratch.sh" || exit 1
DIR=$(cd "$(dirname "$0")/.." && pwd)
SRV="$DIR/tests/lib/lane-runs-worker.bh-6124.mjs"
# The worker imports the two git-ignored catalog renders (CI writes them first).
"$DIR/bin/llm-sites-build.sh" --compose --repo "$DIR" >/dev/null || { echo "FAIL: cannot compose catalog/llm-sites.json"; exit 1; }
[ -f "$DIR/catalog/lanes.json" ] || HARNESS_TEST_SANDBOX=1 "$DIR/bin/lanes-build.sh" --write >/dev/null \
  || { echo "FAIL: cannot compose catalog/lanes.json"; exit 1; }
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); echo "  ok   $1"; }
bad() { FAIL=$((FAIL+1)); echo "  FAIL $1"; }
command -v node >/dev/null 2>&1 && command -v jq >/dev/null 2>&1 && command -v flock >/dev/null 2>&1 \
  && command -v setsid >/dev/null 2>&1 || { echo "SKIP: node, jq, flock or setsid missing"; exit 0; }

# shellcheck source=tests/lib/gh-list-bridge.sh
. "$DIR/tests/lib/gh-list-bridge.sh" || exit 1
# shellcheck source=tests/lib/fixture-harness.sh
. "$DIR/tests/lib/fixture-harness.sh" || exit 1
( export HARNESS="$T/h"; fx_mc_harness "$DIR" "$T" && fx_conductor_tick "$DIR" "$T" ) || exit 1
[ -f "$DIR/bin/merge-conductor.sh" ] || exit 1   # impact: this suite drives the whole tick
( cd "$DIR" && scratch_install_closure bin/merge-conductor.sh "$T/h" ) >/dev/null || exit 1
[ -f "$DIR/bin/lib/mc/fly-workers.sh" ] || exit 1
( cd "$DIR" && scratch_install_closure bin/lib/mc/fly-workers.sh "$T/h" ) >/dev/null || exit 1
scratch_rm "$T/h/bin/lib/gh-limit-logger.sh"
printf 'demo-os example-org/demo-os https://demo.example /api/board 2 box-demo\n' > "$T/h/fleet.conf"
: > "$T/h/env/global.env"
printf '#!/bin/bash\necho "" > "$4"; exit 0\n' > "$T/h/bin/agent-call.sh"; chmod +x "$T/h/bin/agent-call.sh"
printf '#!/bin/bash\nprintf "%%s\\n" "$*" >> "%s/c-alerts.txt"\nexit 0\n' "$T" > "$T/h/bin/lane-alert.sh"
chmod +x "$T/h/bin/lane-alert.sh"

SLUG=example-org/demo-os
URLP="https://github.com/$SLUG/pull"
ST="$T/h/state/merge-conductor"
ROWS="$ST/pr-state.tsv"; ATT="$ST/attempts.txt"
mkdir -p "$ST/rebase"
# 40-hex heads: A<n> is the row's old head, B<n> the head GitHub lists.
hx() { local s="$1aaaabbbbccccddddeeeeffff0000111122223333"; printf '%s' "${s:0:40}"; }
MAIN1=1111111111111111111111111111111111111111

# list <pr> <head> — the open list holds this one PR.
list() {
  printf '[{"number":%s,"url":"%s/%s","headRefOid":"%s","headRefName":"ticket/pb-%s","isDraft":false,"mergeStateStatus":"CLEAN","mergeable":"MERGEABLE","state":"OPEN"}]\n' \
    "$1" "$URLP" "$1" "$2" "$1" > "$T/list.json"
}

cat > "$T/fakebin/gh" <<EOF
#!/bin/bash
printf '%s\n' "\$*" >> "$T/gh-calls.txt"
case "\$*" in
  *"pr merge"*|*"push"*|*"pr comment"*|*"issue close"*|*"issue comment"*|*"pr review"*|*"pr edit"*|*"-X PATCH"*|*"-X POST"*|*"-X PUT"*|*"-X DELETE"*)
    echo "WRITE VERB: \$*" >> "$T/gh-writes.txt"; exit 1 ;;
  *"pr list -R example-org/demo-os --state open"*) cat "$T/list.json" ;;
  *"repos/example-org/demo-os/pulls?state=closed"*) printf 'HTTP/2.0 200\r\n\r\n[]\n' ;;
  *"actions/runs?head_sha="*)
    a="\$*"; h="\${a##*head_sha=}"
    printf '%s\n' "\${h:0:2}" >> "$T/worker-reads.txt"
    printf 'in_progress|\n' ;;
  *"api rate_limit"*) echo '{"resources":{"core":{"remaining":5000,"limit":5000,"reset":2000000000},"graphql":{"remaining":5000,"limit":5000,"reset":2000000000}}}' ;;
  *"auth token"*) echo fixture-token ;;
  *) echo "" ;;
esac
exit 0
EOF
chmod +x "$T/fakebin/gh"
echo "$MAIN1" > "$T/ctl-main-sha"
cat > "$T/fakebin/git" <<EOF
#!/bin/bash
case "\$*" in
  *--version*) echo "git version 2.45.0" ;;
  *ls-remote*"refs/heads/"*) printf '%s\trefs/heads/main\n' "\$(cat "$T/ctl-main-sha")" ;;
  *ls-remote*) echo "0000000000000000000000000000000000000000	HEAD" ;;
esac
exit 0
EOF
chmod +x "$T/fakebin/git"
: > "$T/gh-writes.txt"; : > "$T/c-alerts.txt"
CLOG="$T/h/logs/merge-conductor.log"; : > "$CLOG"

PIDS=()
srv() {
  local n="w${#PIDS[@]}"
  : > "$T/$n.log"; : > "$T/$n.port"
  env "$@" node "$SRV" "$T/$n.log" > "$T/$n.port" 2> "$T/$n.err" &
  local pid=$!; PIDS+=("$pid")
  for _ in $(seq 1 200); do [ -s "$T/$n.port" ] && break; kill -0 "$pid" 2>/dev/null || break; sleep 0.05; done
  PORT=$(head -1 "$T/$n.port")
  if [ -z "$PORT" ]; then wait "$pid"; return $?; fi
  JOBS_URL="http://127.0.0.1:$PORT"
}
stop_all() { local p; for p in "${PIDS[@]}"; do kill "$p" 2>/dev/null; done; }
trap 'stop_all' EXIT
setting() { curl -sS -X PUT "$JOBS_URL/__setting" -d "$(jq -nc --arg k "$1" --arg v "$2" '{key:$k,value:$v}')" >/dev/null; }
api() { curl -sS -X "$1" -H "authorization: Bearer fixture-harness-secret" -H 'content-type: application/json' \
          ${3:+-d "$3"} "$JOBS_URL$2"; }
ctick() {
  : > "$T/worker-reads.txt"; : > "$CLOG"
  ( cd "$T" && setsid -w env PATH="$T/fakebin:$PATH" HARNESS="$T/h" HARNESS_SECRET=fixture-harness-secret \
      JOBS_URL="$JOBS_URL" JOBS_SETTINGS_CACHE_S=0 JOBS_RETRIES=0 JOBS_OVERLOAD_RETRIES=0 \
      MC_PR_PARALLEL=0 MC_KEYED_WAKE_MIN_S=0 "$@" bash "$T/h/bin/merge-conductor.sh" >/dev/null 2>"$T/tick.err" ) 2>/dev/null || true
}
nreads() { local c; c=$(grep -c "^$1\$" "$T/worker-reads.txt" 2>/dev/null) || c=0; printf '%s' "$c"; }
nlog() { local c; c=$(grep -cF -- "$1" "$CLOG" 2>/dev/null) || c=0; printf '%s' "$c"; }
col() { awk -F'\t' -v k="$SLUG#$1" -v c="$2" '$1==k {print $c; exit}' "$ROWS" 2>/dev/null; }
# seed <pr> <state> <since> <head> <reason> — this PR's hub row, alone.
seed() {
  local tmp; tmp=$(mktemp)
  awk -F'\t' -v k="$SLUG#$1" '$1!=k' "$ROWS" > "$tmp" 2>/dev/null
  printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' "$SLUG#$1" "$2" "$3" "$4" "$4" - "$5" "$URLP/$1" >> "$tmp"
  mv -f "$tmp" "$ROWS"
}
# job_done <pr> <head> <rc> — a finished detached rebase job of that head.
job_done() {
  local jf="$ST/rebase/example-org_demo-os_$1_$2.json" of="$ST/rebase/example-org_demo-os_$1_$2.out"
  : > "$of"
  jq -nc --arg h "$2" --arg rc "$3" --arg o "$of" --argjson t "$(date +%s)" \
    '{status:"done",pid:0,started_at:($t-900),finished_at:($t-600),rc:$rc,head_sha:$h,new_head:"-",out_file:$o}' > "$jf"
}
# ran_row <pr> <head> <prof> — a done rc 0 machine run of that head.
ran_row() {
  local key="demo-os.$1.${2:0:12}" args id
  args=$(jq -nc --arg h "$2" --arg n "$1" '["bin/merge-conductor-pr.sh","demo-os",("example-org/demo-os#"+$n),$h]')
  id=$(api POST /api/lane-runs "$(jq -nc --arg p "$key" --argjson a "$args" '{lane:"merge-conductor-pr",project:$p,args:$a}')" | jq -r .id)
  api POST /api/lane-runs/claim '{"machine":"m9"}' >/dev/null
  api POST "/api/lane-runs/$id/report" "$(jq -nc --arg pr "$3" '{machine:"m9",rc:0,prof:$pr}')" > "$T/report.json"
}

srv; src=$?
if [ "$src" = 3 ]; then echo "SKIP: node:sqlite unavailable in this runtime"; exit 0; fi
[ -n "$PORT" ] || { echo "setup: worker did not start: $(cat "$T"/w0.err)"; exit 1; }
list 30 "$(hx 30b)"
ctick
grep -q 'demo-os LAND baseline' "$CLOG" && ok "setup: the land baseline is recorded" || bad "setup: no land baseline: $(grep LAND "$CLOG")"
NOW=$(date +%s)

# ============================================================================
echo "F1: row REBASING on an old head, PR head moved -> runs on the hub"
A=$(hx 31a); B=$(hx 31b)
srv; setting conductor_workers_on_fly 1
list 31 "$B"
seed 31 REBASING "$((NOW-600))" "$A" "REBASING ${A:0:8} (detached rebase spawned)"
job_done 31 "$A" 3
ran_row 31 "$B" "PROF mc-pr state=HEAD_MOVED reason=reviewed-${A:0:8}-head-${B:0:8} deferred=-"
[ "$(jq -r .status "$T/report.json")" = done ] && ok "F1 setup: the machine row is done" || bad "F1 setup: $(cat "$T/report.json")"
ctick
[ "$(nlog "$SLUG#31 fallback=row-head-stale")" = 1 ] && ok "F1 one fallback=row-head-stale line" \
  || bad "F1 log: $(grep "demo-os#31" "$CLOG" | tail -4)"
grep -qF "$SLUG#31 fallback=row-head-stale (row REBASING on ${A:0:8}, PR head ${B:0:8}) — this PR runs on the hub this tick" "$CLOG" \
  && ok "F1 the line names the row state and both heads" || bad "F1 line: $(grep "demo-os#31 fallback" "$CLOG")"
[ "$(nlog "$SLUG#31 enqueued merge-conductor-pr")" = 0 ] && ok "F1 no enqueue" || bad "F1 enqueued anyway"
[ "$(nreads 31)" -ge 1 ] && ok "F1 the hub worker ran" || bad "F1 no local worker: $(tail -3 "$T/tick.err")"
[ "$(col 31 4)" = "$B" ] && ok "F1 the row is on the PR head" || bad "F1 row head $(col 31 4), want $B"
[ "$(col 31 2)" != REBASING ] && ok "F1 the row left REBASING ($(col 31 2))" || bad "F1 row still REBASING"
grep -qxF "rebasedone $SLUG#31 $A" "$ATT" && ok "F1 the old head's done job is consumed" || bad "F1 no rebasedone for A"
[ "$(nlog "finished rebase of ${A:0:8} (rc 3, new head -) is for a head that is no longer the PR head (now ${B:0:8})")" = 1 ] \
  && ok "F1 one consumed line" || bad "F1 consumed line: $(grep -F "${A:0:8}" "$CLOG" | tail -3)"
grep -q 'FLY-ENQUEUE example-org/demo-os enqueued=0 skipped=0 fallback=1' "$CLOG" && ok "F1 FLY-ENQUEUE fallback=1" \
  || bad "F1 FLY-ENQUEUE: $(grep FLY-ENQUEUE "$CLOG")"

# ============================================================================
echo "F2: row BLOCKED_HUMAN prequeue-red on an old head -> runs on the hub"
A=$(hx 32a); B=$(hx 32b)
srv; setting conductor_workers_on_fly 1
list 32 "$B"
seed 32 BLOCKED_HUMAN "$((NOW-600))" "$A" "prequeue-red: tests/x.sh on main 1111111111aa — red"
ran_row 32 "$B" "PROF mc-pr state=HEAD_MOVED reason=reviewed-${A:0:8}-head-${B:0:8} deferred=-"
ctick
[ "$(nlog "$SLUG#32 fallback=row-head-stale (row BLOCKED_HUMAN on ${A:0:8}, PR head ${B:0:8})")" = 1 ] \
  && ok "F2 one fallback=row-head-stale line" || bad "F2 log: $(grep "demo-os#32" "$CLOG" | tail -4)"
[ "$(nreads 32)" -ge 1 ] && ok "F2 the hub worker ran" || bad "F2 no local worker"
[ "$(col 32 4)" = "$B" ] && ok "F2 the row is on the PR head" || bad "F2 row head $(col 32 4)"
case "$(col 32 7)" in prequeue-red*) bad "F2 the prequeue-red park of A outlived its head: $(col 32 2) $(col 32 7)" ;; *) ok "F2 the park of A is gone ($(col 32 2))" ;; esac

# ============================================================================
echo "F3: row on the PR head, past its TTL -> one stuck-past-ttl run on the hub"
B=$(hx 33b); SINCE=$((NOW-660))
srv; setting conductor_workers_on_fly 1
list 33 "$B"
seed 33 WAIT_REVIEW "$SINCE" "$B" "fixture"
ran_row 33 "$B" "PROF mc-pr state=WAIT_REVIEW reason=x deferred=-"
ctick MC_TTL_WAIT_REVIEW=600
[ "$(nlog "$SLUG#33 fallback=stuck-past-ttl (row WAIT_REVIEW on ${B:0:8} since ")" = 1 ] \
  && ok "F3 one fallback=stuck-past-ttl line" || bad "F3 log: $(grep "demo-os#33" "$CLOG" | tail -4)"
grep -qF "TTL 10m, no machine result reaches the hub row) — this PR runs on the hub this tick" "$CLOG" \
  && ok "F3 the line names the TTL" || bad "F3 line: $(grep "demo-os#33 fallback" "$CLOG")"
[ "$(nreads 33)" -ge 1 ] && ok "F3 the hub worker ran" || bad "F3 no local worker"
[ "$(grep -cxF "flystuck $SLUG#33 $B WAIT_REVIEW $SINCE" "$ATT")" = 1 ] && ok "F3 one flystuck marker" \
  || bad "F3 markers: $(grep flystuck "$ATT")"

# ============================================================================
echo "F4: the same stuck (head, state, since) again -> no second fallback"
seed 33 WAIT_REVIEW "$SINCE" "$B" "fixture"
ctick MC_TTL_WAIT_REVIEW=600
[ "$(nlog "$SLUG#33 fallback=")" = 0 ] && ok "F4 no fallback line" || bad "F4 log: $(grep "demo-os#33 fallback" "$CLOG")"
[ "$(nlog "$SLUG#33 enqueued merge-conductor-pr demo-os.33.${B:0:12}")" = 1 ] && ok "F4 enqueued as before" \
  || bad "F4 log: $(grep "demo-os#33" "$CLOG" | tail -3)"
[ "$(nreads 33)" = 0 ] && ok "F4 no hub worker" || bad "F4 hub worker ran"
[ "$(grep -cxF "flystuck $SLUG#33 $B WAIT_REVIEW $SINCE" "$ATT")" = 1 ] && ok "F4 still one marker" || bad "F4 markers"

# ============================================================================
echo "F5: row BLOCKED_HUMAN queue-ejected-twice on an old head -> runs on the hub"
A=$(hx 34a); B=$(hx 34b)
srv; setting conductor_workers_on_fly 1
list 34 "$B"
seed 34 BLOCKED_HUMAN "$((NOW-600))" "$A" "queue-ejected-twice: ejected 2x"
ran_row 34 "$B" "PROF mc-pr state=HEAD_MOVED reason=x deferred=-"
ctick
[ "$(nlog "$SLUG#34 fallback=row-head-stale")" = 1 ] && ok "F5 one fallback line" || bad "F5 log: $(grep "demo-os#34" "$CLOG" | tail -4)"
[ "$(col 34 4)" = "$B" ] && ok "F5 the row is on the PR head" || bad "F5 row head $(col 34 4)"
case "$(col 34 7)" in queue-ejected-twice*) bad "F5 the park of A outlived its head" ;; *) ok "F5 the park of A is gone ($(col 34 2))" ;; esac

# ============================================================================
echo "F6: F1's fixture with MC_FLY_HUB_REREAD=0 -> today's enqueue"
A=$(hx 35a); B=$(hx 35b)
srv; setting conductor_workers_on_fly 1
list 35 "$B"
seed 35 REBASING "$((NOW-600))" "$A" "REBASING ${A:0:8} (detached rebase spawned)"
job_done 35 "$A" 3
ran_row 35 "$B" "PROF mc-pr state=HEAD_MOVED reason=x deferred=-"
ctick MC_FLY_HUB_REREAD=0
[ "$(nlog "$SLUG#35 fallback=")" = 0 ] && ok "F6 no fallback line" || bad "F6 log: $(grep "demo-os#35 fallback" "$CLOG")"
[ "$(nlog "$SLUG#35 enqueued merge-conductor-pr demo-os.35.${B:0:12} — no local worker this tick")" = 1 ] \
  && ok "F6 one enqueued line" || bad "F6 log: $(grep "demo-os#35" "$CLOG" | tail -3)"
[ "$(col 35 2)" = REBASING ] && ok "F6 the row is untouched" || bad "F6 row $(col 35 2)"

# ============================================================================
echo "U1/U2: mc_fly_hub_reread, the decision table"
# rr <state> <since> <row-head|NONE> <list-head> [VAR=value...] -> "<word> rc<n>"
rr() {
  local st="$1" since="$2" rh="$3" lh="$4"; shift 4
  ( export HARNESS="$T/u" "$@"
    # shellcheck source=/dev/null
    . "$T/u/bin/lib/merge-conductor-lib.sh" >/dev/null 2>&1 || exit 9
    mc_init >/dev/null 2>&1
    . "$T/u/bin/lib/mc/fly-workers.sh" || exit 9
    : > "$MC_ROWS"; : > "$MC_LOG"
    [ "$rh" = NONE ] || printf '%s\t%s\t%s\t%s\t-\t-\tfixture\t%s/9\n' "$SLUG#9" "$st" "$since" "$rh" "$URLP" > "$MC_ROWS"
    mc_fly_hub_reread "$SLUG#9" "$lh"; r=$?
    printf '%s rc%s' "${MC_FLY_REREAD:--}" "$r" )
}
mkdir -p "$T/u/bin/lib/mc" "$T/u/state" "$T/u/logs" "$T/u/locks" "$T/u/env"
cp -r "$T/h/bin/." "$T/u/bin/"
U=$(hx 9a); V=$(hx 9b); N=$(date +%s)
chk() { local want="$1" d="$2"; shift 2; local got; got=$(rr "$@"); [ "$got" = "$want" ] && ok "$d" || bad "$d: got '$got', want '$want'"; }
chk "row-head-stale rc0" "U1 REBASING A, list B -> stale"            REBASING "$N" "$U" "$V"
chk "row-head-stale rc0" "U1 MERGED A, reopened B -> stale"          MERGED "$N" "$U" "$V"
chk "row-head-stale rc0" "U1 a 12-hex row head of another sha -> stale" WAIT_CI "$N" "${U:0:12}" "$V"
chk "- rc1"              "U1 no row -> no re-read"                    WAIT_CI "$N" NONE "$V"
chk "- rc1"              "U1 row head - -> no re-read"                WAIT_CI "$N" - "$V"
chk "- rc1"              "U1 row head = list head -> no re-read"      WAIT_CI "$N" "$V" "$V"
chk "- rc1"              "U1 row head a 12-char prefix -> no re-read" WAIT_CI "$N" "${V:0:12}" "$V"
chk "- rc1"              "U1 knob 0 -> no re-read"                    REBASING "$N" "$U" "$V" MC_FLY_HUB_REREAD=0
chk "- rc1"              "U1 on a machine -> no re-read"              REBASING "$N" "$U" "$V" MC_ON_MACHINE=1
chk "stuck-past-ttl rc0" "U2 WAIT_REVIEW at ttl+1 -> stuck"           WAIT_REVIEW "$((N-5401))" "$V" "$V"
chk "stuck-past-ttl rc0" "U2 REBASING since now-1801 -> stuck"        REBASING "$((N-1801))" "$V" "$V"
# A fresh clock read: the integration cases above took tens of seconds.
N=$(date +%s)
chk "- rc1"              "U2 near miss ttl-30s -> not stuck"          WAIT_REVIEW "$((N-5370))" "$V" "$V"
chk "- rc1"              "U2 MERGED (ttl -1) -> not stuck"            MERGED "$((N-99999))" "$V" "$V"
chk "- rc1"              "U2 since - -> not stuck"                    WAIT_REVIEW - "$V" "$V"
chk "- rc1"              "U2 since not a number -> not stuck"         WAIT_REVIEW "2026-12-05" "$V" "$V"
chk "- rc1"              "U2 MC_TTL_WAIT_REVIEW=-1 -> not stuck"      WAIT_REVIEW "$((N-99999))" "$V" "$V" MC_TTL_WAIT_REVIEW=-1
# already marked: the first call marks, the second answers no
: > "$T/u/state/merge-conductor/attempts.txt" 2>/dev/null
chk "stuck-past-ttl rc0" "U2 first sight of a stuck row -> stuck"     QUEUED "$((N-4000))" "$V" "$V"
chk "- rc1"              "U2 the same (head, state, since) -> not again" QUEUED "$((N-4000))" "$V" "$V"
chk "stuck-past-ttl rc0" "U2 a new since after a transition -> once more" QUEUED "$((N-4100))" "$V" "$V"

echo "conductor-fly-head-stale: $PASS passed, $FAIL failed"
[ "$FAIL" = 0 ]
