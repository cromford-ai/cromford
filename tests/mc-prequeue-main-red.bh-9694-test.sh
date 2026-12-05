#!/bin/bash
# tests/mc-prequeue-main-red.bh-9694-test.sh — BH-9694 (C2 of #9427): a
# pre-queue `red` whose suites are ALL red on the main tip too is not the PR's
# fault. The READY arm keeps the row READY in a main-red wait (ready-why kind
# `main-red`), with no BLOCKED_HUMAN and no evidence comment, hands each suite
# to the main-red lane once (bin/jobs-client.sh suite-quarantine-put, BH-9697),
# and asks again on the next main tip. A cap in main tips ends the wait in
# BLOCKED_HUMAN with the reason named.
#
# The wait is bin/merge-conductor.d/bh-9694-prequeue-main-red.sh
# (mc_pq_main_red_wait). "Red on main" is BH-9919's reader _mc_mrs_red
# (bin/merge-conductor.d/bh-9919-main-red-suite-hold.sh).
#
# Part A (unit; the real attempts ledger helpers of bin/lib/mc/locks.sh on a
# scratch MC_ATTEMPTS; bin/jobs-client.sh is a recording stub):
#   U1  tests/a.sh red on PQ_MAIN, PQ_SUITES=tests/a.sh -> WAIT, why, 1 WAIT line
#   U2  the same (key, head, main) again              -> WAIT, 0 new lines, 0 POSTs
#   U3  PQ_SUITES=a,b and only a red on main          -> go on, no POST, no mark
#   U4  the POST body: repo, suite, main_sha_red, reason; 2 suites -> 2 POSTs
#   U5  the POST fails -> still WAIT, no hand mark, 1 FAILED line; retried later once
#   U6  cap 2: main1, main2 wait; main3 -> go on, MC_PQMR_CAP, 1 CAP line
#   U7  baseline green; .bak; another sha's red out of window -> go on;
#       spaces as separators -> WAIT
#   U8  another slug; PQ_MAIN empty; PQ_SUITES empty; no BH-9919 reader -> go on
#   U9  knob WAIT=0 -> go on; WAIT_MAX=0 -> no cap after 20 mains
#   U10 the fragment defines only its own names and has no exit
# Part B (the WHOLE bin/merge-conductor.sh, the fixture of
# tests/merge-conductor-main-red-suite-hold.bh-9919-test.sh):
#   D1  a cached red on tests/a.sh, tests/a.sh red on main -> no BLOCKED_HUMAN,
#       ready-why main-red, 1 WAIT line, no enqueue, 1 suite-quarantine POST
#   D2  the same with an invariant why -> no pq_red_comment call
#   D3  no red on main -> BLOCKED_HUMAN prequeue-red: tests/a.sh (today's path)
#   D3b cap 1 and a wait mark of an older main -> BLOCKED_HUMAN, reason names the cap
#   D4  the next main tip has a green verdict -> enqueued
# Run from anywhere: HARNESS_TEST_SANDBOX=1 bash tests/mc-prequeue-main-red.bh-9694-test.sh
set -uo pipefail
. "$(dirname "$0")/lib/scratch.sh" || exit 1
DIR=$(cd "$(dirname "$0")/.." && pwd)
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); echo "ok: $1"; }
bad() { FAIL=$((FAIL+1)); echo "FAIL: prequeue-main-red: $1"; }
command -v jq >/dev/null || { echo "jq missing — skipping"; exit 0; }
command -v git >/dev/null || { echo "git missing — skipping"; exit 0; }
FRAG_REL=bin/merge-conductor.d/bh-9694-prequeue-main-red.sh
MRS_REL=bin/merge-conductor.d/bh-9919-main-red-suite-hold.sh
[ -r "$DIR/$FRAG_REL" ] && ok "the fragment exists" || bad "missing $FRAG_REL"

HSLUG=example-org/cromford
MAIN=$(printf '1%.0s' $(seq 40))
MOLD=$(printf '2%.0s' $(seq 40))
HD=$(printf 'a%.0s' $(seq 40))

# ============================================================================
# Part A — the fragment, sourced. Own subshell; exits its fail count.
# ============================================================================
(
  A="$T/a"; R="$A/h"; FXD="$A/fx"; mkdir -p "$R/bin/merge-conductor.d" "$R/bin/lib/mc" "$FXD"
  ( cd "$DIR" && scratch_install_closure bin/lib/mc/locks.sh "$R" >/dev/null ) || exit 91
  cp "$DIR/$MRS_REL" "$R/$MRS_REL" || exit 92
  [ -r "$DIR/$FRAG_REL" ] && cp "$DIR/$FRAG_REL" "$R/$FRAG_REL"
  # The jobs-client stub: one line of argv per call, the body in posts.jsonl, rc from $FXD/post-rc.
  cat > "$R/bin/jobs-client.sh" <<EOF
#!/bin/bash
printf '%s\n' "\$1" >> "$FXD/post-verbs"
printf '%s\n' "\$2" >> "$FXD/posts.jsonl"
exit "\$(cat "$FXD/post-rc" 2>/dev/null || echo 0)"
EOF
  export HARNESS="$R" H="$R" HARNESS_REPO="$HSLUG" HARNESS_TEST_SANDBOX=1
  unset MC_PREQUEUE_MAIN_RED_WAIT MC_PREQUEUE_MAIN_RED_WAIT_MAX MC_MAIN_RED_SUITE_WINDOW_S MC_TICK_ID MC_TICK_DIR
  BD="$R/state/selection-gate/baseline"; TSV="$R/state/selection-gate/prime.tsv"
  MC_H="$R"; MC_STATE_DIR="$R/state/merge-conductor"; MC_ATTEMPTS="$FXD/attempts"
  # shellcheck source=bin/lib/mc/locks.sh
  . "$R/bin/lib/mc/locks.sh" || exit 93
  lane_knob() { [ -f "$FXD/knob.$2" ] && cat "$FXD/knob.$2"; return 0; }
  mc_log() { printf '%s\n' "$*" >> "$FXD/log"; }
  # shellcheck source=bin/merge-conductor.d/bh-9919-main-red-suite-hold.sh
  . "$R/$MRS_REL" || exit 94
  if [ -r "$R/$FRAG_REL" ]; then
    # shellcheck source=bin/merge-conductor.d/bh-9694-prequeue-main-red.sh
    . "$R/$FRAG_REL" || exit 95
  fi
  F=0; no() { F=$((F+1)); echo "FAIL: prequeue-main-red: $1"; }
  yes() { echo "ok: $1"; }
  n() { if [ -f "$1" ]; then grep -c -- "${2:-.}" "$1"; else echo 0; fi; }
  reset() {
    scratch_rm "$FXD"; scratch_rm "$R/state"; mkdir -p "$FXD" "$BD" "$MC_STATE_DIR"; : > "$MC_ATTEMPTS"
    unset MC_PQMR_WHY MC_PQMR_CAP
  }
  # red <sha> <suite> [green] — a baseline file as the prime writes it, plus .primed.
  red() { mkdir -p "$BD/$1"; printf '%s\n' "${3:-red}" > "$BD/$1/${2//\//_}"; printf 'primed x suites=1\n' > "$BD/$1/.primed"; }
  # run [suites] [main] — one wait call; rc is the function's (127 when it is not defined).
  run() {
    P=bh; NUM=41; HEAD="${HEAD_OVR-$HD}"; SLUG="${SLUG_OVR:-$HSLUG}"; KEY="$SLUG#$NUM"
    PQ_SUITES="${1-tests/a.sh}"; PQ_MAIN="${2-$MAIN}"
    declare -F mc_pq_main_red_wait >/dev/null || return 127
    mc_pq_main_red_wait
  }

  # U1 — one suite red on PQ_MAIN.
  reset; red "$MAIN" tests/a.sh
  run; RC=$?
  [ "$RC" = 0 ] && yes "U1 waits" || no "U1 waits (rc $RC; log $(cat "$FXD/log" 2>/dev/null))"
  [[ "${MC_PQMR_WHY:-}" == "main-red wait: tests/a.sh red on main ${MAIN:0:12} too"* ]] \
    && yes "U1 MC_PQMR_WHY names the suite and the main" || no "U1 why '${MC_PQMR_WHY:-}'"
  [ "$(n "$FXD/log" "^PREQUEUE_MAIN_RED_WAIT $HSLUG#41 ${HD:0:12} main=${MAIN:0:12} suites=tests/a.sh$")" = 1 ] \
    && yes "U1 one WAIT line" || no "U1 one WAIT line (log: $(cat "$FXD/log" 2>/dev/null))"
  [ "$(n "$FXD/log" '^PREQUEUE_MAIN_RED_HANDOFF ')" = 1 ] && [ "$(n "$FXD/posts.jsonl")" = 1 ] \
    && [ "$(cat "$FXD/post-verbs")" = suite-quarantine-put ] \
    && yes "U1 one suite-quarantine-put POST, one HANDOFF line" || no "U1 handoff (posts $(n "$FXD/posts.jsonl"); log $(cat "$FXD/log" 2>/dev/null))"
  # U2 — the same (key, head, main): no new line, no new POST.
  L0=$(n "$FXD/log"); run; RC=$?
  [ "$RC" = 0 ] && [ "$(n "$FXD/log")" = "$L0" ] && [ "$(n "$FXD/posts.jsonl")" = 1 ] \
    && yes "U2 second call: waits, 0 new lines, 0 new POSTs" || no "U2 (rc $RC; log $(n "$FXD/log") vs $L0; posts $(n "$FXD/posts.jsonl"))"

  # U3 — two suites, only one red on main: the PR is the cause of the other.
  reset; red "$MAIN" tests/a.sh
  run "tests/a.sh,tests/b.sh"; RC=$?
  [ "$RC" = 1 ] && [ "$(n "$FXD/posts.jsonl")" = 0 ] && [ "$(n "$MC_ATTEMPTS")" = 0 ] && [ -z "${MC_PQMR_CAP:-}" ] \
    && yes "U3 partial match: go on, no POST, no mark" || no "U3 (rc $RC; posts $(n "$FXD/posts.jsonl"); attempts $(cat "$MC_ATTEMPTS"))"

  # U4 — the body, and one POST per suite.
  reset; red "$MAIN" tests/a.sh; red "$MAIN" tests/mc/b.sh
  run "tests/a.sh,tests/mc/b.sh"; RC=$?
  [ "$RC" = 0 ] && [ "$(n "$FXD/posts.jsonl")" = 2 ] && yes "U4 two suites: two POSTs" || no "U4 (rc $RC; posts $(n "$FXD/posts.jsonl"))"
  B1=$(sed -n 1p "$FXD/posts.jsonl" 2>/dev/null)
  [ "$(jq -r .repo <<<"$B1" 2>/dev/null)" = "$HSLUG" ] && [ "$(jq -r .suite <<<"$B1" 2>/dev/null)" = tests/a.sh ] \
    && [ "$(jq -r .main_sha_red <<<"$B1" 2>/dev/null)" = "$MAIN" ] \
    && [[ "$(jq -r .reason <<<"$B1" 2>/dev/null)" == "red on main ${MAIN:0:12} and on PR head ${HD:0:12}"* ]] \
    && yes "U4 the body: repo, suite, main_sha_red, reason" || no "U4 body '$B1'"
  [ "$(sed -n 2p "$FXD/posts.jsonl" | jq -r .suite 2>/dev/null)" = tests/mc/b.sh ] && yes "U4 the second POST is tests/mc/b.sh" || no "U4 second body"

  # U5 — the POST fails: still waits; no hand mark; retried next call, then once.
  reset; red "$MAIN" tests/a.sh; echo 1 > "$FXD/post-rc"
  run; RC=$?
  [ "$RC" = 0 ] && [ "$(n "$MC_ATTEMPTS" '^pqmrhand ')" = 0 ] && [ "$(n "$FXD/log" '^PREQUEUE_MAIN_RED_HANDOFF_FAILED ')" = 1 ] \
    && yes "U5 a failed POST: still waits, no mark, one FAILED line" || no "U5 failed (rc $RC; attempts $(cat "$MC_ATTEMPTS"); log $(cat "$FXD/log" 2>/dev/null))"
  run; [ "$(n "$FXD/log" '^PREQUEUE_MAIN_RED_HANDOFF_FAILED ')" = 1 ] && [ "$(n "$FXD/posts.jsonl")" = 2 ] \
    && yes "U5 the retry POSTs again, no second FAILED line" || no "U5 retry (posts $(n "$FXD/posts.jsonl"); log $(cat "$FXD/log"))"
  echo 0 > "$FXD/post-rc"; run
  [ "$(n "$FXD/posts.jsonl")" = 3 ] && [ "$(n "$MC_ATTEMPTS" '^pqmrhand ')" = 1 ] && [ "$(n "$FXD/log" '^PREQUEUE_MAIN_RED_HANDOFF ')" = 1 ] \
    && yes "U5 the POST that works: mark and HANDOFF line" || no "U5 ok post (posts $(n "$FXD/posts.jsonl"); log $(cat "$FXD/log"))"
  run; [ "$(n "$FXD/posts.jsonl")" = 3 ] && yes "U5 after the mark: 0 POSTs" || no "U5 after mark (posts $(n "$FXD/posts.jsonl"))"

  # U6 — the cap, counted in main tips through the real ledger.
  reset; echo 2 > "$FXD/knob.MC_PREQUEUE_MAIN_RED_WAIT_MAX"
  M1=$(printf '3%.0s' $(seq 40)); M2=$(printf '4%.0s' $(seq 40)); M3=$(printf '5%.0s' $(seq 40))
  for m in "$M1" "$M2" "$M3"; do red "$m" tests/a.sh; done
  run tests/a.sh "$M1"; R1=$?; run tests/a.sh "$M2"; R2=$?
  [ "$R1" = 0 ] && [ "$R2" = 0 ] && [ "$(mc_attempt_count pqmrwait "$HSLUG#41" "$HD")" = 2 ] \
    && yes "U6 two main tips wait, two marks" || no "U6 under cap (rc $R1 $R2; count $(mc_attempt_count pqmrwait "$HSLUG#41" "$HD"))"
  run tests/a.sh "$M3"; R3=$?
  [ "$R3" = 1 ] && [ "${MC_PQMR_CAP:-}" = "main-red wait cap 2 main tips reached" ] \
    && [ "$(n "$FXD/log" "^PREQUEUE_MAIN_RED_CAP $HSLUG#41 ${HD:0:12} main=${M3:0:12} waited=2$")" = 1 ] \
    && yes "U6 the third tip: go on, MC_PQMR_CAP, one CAP line" || no "U6 cap (rc $R3; cap '${MC_PQMR_CAP:-}'; log $(cat "$FXD/log"))"
  run tests/a.sh "$M3"; run tests/a.sh "$M2"; R2b=$?
  [ "$(n "$FXD/log" '^PREQUEUE_MAIN_RED_CAP ')" = 1 ] && [ "$R2b" = 0 ] \
    && yes "U6 the CAP line once per (PR, head); a tip already waited on still waits" || no "U6 once (rc $R2b; log $(cat "$FXD/log"))"

  # U7 — near misses go on; spaces as separators wait.
  reset; red "$MAIN" tests/a.sh green
  run; RC=$?; [ "$RC" = 1 ] && yes "U7 baseline green: go on" || no "U7 green (rc $RC)"
  reset; mkdir -p "$BD/$MAIN"; printf 'red\n' > "$BD/$MAIN/tests_a.sh.bak"; printf 'primed\n' > "$BD/$MAIN/.primed"
  run; RC=$?; [ "$RC" = 1 ] && yes "U7 tests_a.sh.bak: go on" || no "U7 .bak (rc $RC)"
  reset; red "$MOLD" tests/a.sh; touch -d "@$(( $(date +%s) - 7300 ))" "$BD/$MOLD/.primed"
  printf '%s\ttests/a.sh\tred\n' "$MOLD" > "$TSV"
  run; RC=$?; [ "$RC" = 1 ] && [ "$(n "$FXD/posts.jsonl")" = 0 ] && yes "U7 another sha's red out of the window: go on" || no "U7 window (rc $RC)"
  reset; red "$MAIN" tests/a.sh; printf '%s\ttests/b.sh\tred\n' "$MAIN" > "$TSV"
  run "tests/a.sh tests/b.sh"; RC=$?
  [ "$RC" = 0 ] && grep -q "suites=tests/a.sh,tests/b.sh$" "$FXD/log" && yes "U7 spaces as separators, one red by prime.tsv: waits" \
    || no "U7 spaces (rc $RC; log $(cat "$FXD/log" 2>/dev/null))"

  # U8 — out of scope: go on, no POST.
  reset; red "$MAIN" tests/a.sh
  ( SLUG_OVR=example-org/other; run ); RC=$?; [ "$RC" = 1 ] && yes "U8 another slug: go on" || no "U8 slug (rc $RC)"
  run tests/a.sh ""; RC=$?; [ "$RC" = 1 ] && yes "U8 PQ_MAIN empty: go on" || no "U8 main (rc $RC)"
  run ""; RC=$?; [ "$RC" = 1 ] && yes "U8 PQ_SUITES empty: go on" || no "U8 suites (rc $RC)"
  ( unset -f _mc_mrs_red; run ); RC=$?; [ "$RC" = 1 ] && yes "U8 no BH-9919 reader: go on" || no "U8 reader (rc $RC)"
  [ "$(n "$FXD/posts.jsonl")" = 0 ] && [ "$(n "$FXD/log")" = 0 ] && yes "U8 no POST, no line" || no "U8 posts $(n "$FXD/posts.jsonl")"

  # U9 — the knobs, through env.
  reset; red "$MAIN" tests/a.sh
  ( export MC_PREQUEUE_MAIN_RED_WAIT=0; run ); RC=$?
  [ "$RC" = 1 ] && [ "$(n "$FXD/posts.jsonl")" = 0 ] && yes "U9 MC_PREQUEUE_MAIN_RED_WAIT=0: go on" || no "U9 off (rc $RC)"
  ( export MC_PREQUEUE_MAIN_RED_WAIT_MAX=0; RCS=""
    for i in $(seq 20); do m=$(printf '%040x' "$i"); red "$m" tests/a.sh; run tests/a.sh "$m"; RCS="$RCS$?"; done
    [ "$RCS" = "$(printf '0%.0s' $(seq 20))" ] ); RC=$?
  [ "$RC" = 0 ] && yes "U9 MC_PREQUEUE_MAIN_RED_WAIT_MAX=0: no cap after 20 mains" || no "U9 no cap"
  ( export MC_PREQUEUE_MAIN_RED_WAIT_MAX=1; reset; red "$MAIN" tests/a.sh; red "$MOLD" tests/a.sh
    run tests/a.sh "$MOLD" && ! run tests/a.sh "$MAIN" ); RC=$?
  [ "$RC" = 0 ] && yes "U9 MC_PREQUEUE_MAIN_RED_WAIT_MAX=1 through env caps at the second tip" || no "U9 env cap"

  # U10 — names and exits.
  if [ -r "$R/$FRAG_REL" ]; then
    DEFS=$(grep -oE '^[[:space:]]*(function[[:space:]]+)?[A-Za-z_][A-Za-z0-9_]*[[:space:]]*\(\)' "$R/$FRAG_REL" | sed -E 's/^[[:space:]]*(function[[:space:]]+)?//; s/[[:space:]]*\(\)$//')
    OTHER=$(grep -vE '^(mc_pq_main_red_|_mc_pqmr_)' <<<"$DEFS" | sed '/^$/d')
    [ -n "$DEFS" ] && [ -z "$OTHER" ] && yes "U10 only mc_pq_main_red_/_mc_pqmr_ names" || no "U10 other names: $OTHER"
    ! grep -qE '(^|[;&|[:space:]])exit([[:space:]]|$)' "$R/$FRAG_REL" && yes "U10 no exit" || no "U10 the fragment has an exit"
  else
    no "U10 no fragment"
  fi

  echo "part A: $F failed"
  exit "$F"
)
PA=$?; FAIL=$((FAIL + PA))

# ============================================================================
# Part B — the WHOLE bin/merge-conductor.sh (the BH-9919 fixture); the slug is
# HARNESS_REPO and the cached pre-queue verdict for (head, main) is red.
# ============================================================================
# shellcheck source=tests/lib/gh-list-bridge.sh
. "$DIR/tests/lib/gh-list-bridge.sh" || exit 1
# shellcheck source=tests/lib/verdict-fixture.sh
. "$DIR/tests/lib/verdict-fixture.sh" || exit 1
vpf_export || exit 1
NOW=$(date +%s)
SLUG=example-org/demo-harness
U="https://github.com/$SLUG/pull"
NUM=41
export GIT_CONFIG_GLOBAL="$T/gitconfig" GIT_CONFIG_NOSYSTEM=1
git config --global user.email t@example.com
git config --global user.name  t
git config --global init.defaultBranch main
git config --global commit.gpgsign false
S="$T/seed"; git init -q "$S"
printf 'one\n' > "$S/x.txt"; git -C "$S" add -A; git -C "$S" commit -qm A; MA=$(git -C "$S" rev-parse HEAD)
echo y > "$S/y.txt"; git -C "$S" add -A; git -C "$S" commit -qm head; HNEW=$(git -C "$S" rev-parse HEAD)
MB=$(printf 'c%.0s' $(seq 40))

export HARNESS="$T/h"
mkdir -p "$T/h/bin/lib" "$T/h/logs" "$T/h/state" "$T/h/flags" "$T/h/locks" "$T/h/builds" \
         "$T/h/env" "$T/h/tmp" "$T/fakebin" "$T/repos" "$T/h/tests"
cat > "$T/h/bin/lib/ticket-ownership.sh" <<EOF
to_lane_hold() { return 1; }
to_lane_lead_fence() { TO_LEAD_CLEARED=0; return 1; }
to_lead_merge_hold() { return 1; }
EOF
cat > "$T/h/bin/lib/block-gate.sh" <<EOF
bg_enforce() { return 0; }
bg_scan_read() { return 0; }
bg_scan() { return 0; }
bg_why() { echo "BLOCK by operator"; }
bg_reason() { echo "BLOCK by operator"; }
bg_refuse() { return 0; }
EOF
: > "$T/h/bin/lib/pr-snapshot.sh"
scratch_install_closure bin/merge-conductor.sh "$T/h" >/dev/null || exit 1
scratch_install_closure bin/jobs-client.sh "$T/h" >/dev/null || exit 1
# The suite-quarantine-put verb: bin/jobs-client.sh loads its verb dir, which its closure does not follow.
scratch_install_closure bin/jobs-client.d/bh-9697-suite-quarantine-put.sh "$T/h" >/dev/null || exit 1
scratch_install_closure bin/test-impact.sh "$T/h" >/dev/null || exit 1
( cd "$DIR" && scratch_install_closure "$MRS_REL" "$T/h" >/dev/null ) || bad "setup: cannot install the BH-9919 fragment"
[ -r "$DIR/$FRAG_REL" ] && { ( cd "$DIR" && scratch_install_closure "$FRAG_REL" "$T/h" >/dev/null ) || bad "setup: cannot install the fragment"; }
# The invariant evidence comment is recorded, not posted (D2).
mkdir -p "$T/h/bin/lib/mc-prequeue.d"
cat > "$T/h/bin/lib/mc-prequeue.d/zz-test-red-comment.sh" <<EOF
pq_red_comment() { printf '%s\n' "\$*" >> "$T/red-comment.txt"; }
EOF
scratch_rm "$T/h/bin/lib/gh-limit-logger.sh"
cp "$DIR/bin/fleet-conf.sh" "$T/h/bin/" || exit 1
cp "$DIR/tests/lib/rest-emit.sh" "$T/fakebin/restpr" && chmod +x "$T/fakebin/restpr" || exit 1
for s in agent-call beat deploy-request pre-arm-guards codegraph-ensure; do printf '#!/bin/bash\nexit 0\n' > "$T/h/bin/$s.sh"; chmod +x "$T/h/bin/$s.sh"; done
printf '#!/bin/bash\necho "[lane-alert] $*" >> "%s/h/logs/ALERTS.log"\n' "$T" > "$T/h/bin/lane-alert.sh"; chmod +x "$T/h/bin/lane-alert.sh"
printf 'harness %s - - 2 box-h\n' "$SLUG" > "$T/h/fleet.conf"; export FLEET_CONF="$T/h/fleet.conf"
: > "$T/h/env/global.env"
for s in a other; do printf '#!/bin/bash\nexit 0\n' > "$T/h/tests/$s.sh"; done
printf 'tests/a.sh\tdocs/\ntests/other.sh\tdocs/\n' > "$T/map"
REC="$T/h/builds/pool-harness-BH-20-202610050001"; mkdir -p "$REC"
MGFY_YML=$(printf 'queue_rules:\n  - name: default\n    merge_method: squash\n' | base64 | tr -d '\n')
MCD="$T/h/state/merge-conductor"
BDB="$T/h/state/selection-gate/baseline"

cat > "$T/fakebin/gh" <<EOF
#!/bin/bash
N=$NUM; HD=\$(cat "$T/head"); MN=\$(cat "$T/main")
printf '%s\n' "\$*" >> "$T/gh-all.log"
case "\$*" in
  *"auth token"*) echo faketoken-fixture ;;
  *"api rate_limit"*) echo '{"resources":{"core":{"remaining":5000,"limit":5000,"reset":2000000000},"graphql":{"remaining":5000,"limit":5000,"reset":2000000000}}}' ;;
  "workflow run prequeue-gate.yml"*) printf '%s\n' "\$*" >> "$T/dispatch.txt"; exit 0 ;;
  *"api -i -X GET repos/$SLUG/actions/workflows/prequeue-gate.yml/runs?"*) restpr --raw 200 '{"workflow_runs":[]}' ;;
  *"api -i -X GET repos/$SLUG/actions/workflows/prequeue-gate.yml"|*"api -i -X GET repos/$SLUG/actions/workflows/prequeue-gate.yml "*)
    restpr --raw 200 '{"id":5,"path":".github/workflows/prequeue-gate.yml"}' ;;
  *"api -i -X GET repos/$SLUG/commits/main"|*"api -i -X GET repos/$SLUG/commits/main "*) restpr --raw 200 "{\"sha\":\"\$MN\"}" ;;
  *"api -i -X GET repos/$SLUG/compare/"*) restpr --raw 200 '{"status":"ahead","ahead_by":1}' ;;
  *"api -i -X GET repos/$SLUG/rulesets"*) restpr --raw 200 '[]' ;;
  *"api -i -X GET repos/$SLUG/contents/.mergify.yml"*) restpr --raw 200 '{"content":"$MGFY_YML"}' ;;
  *"actions/runs?head_sha="*) restpr --raw 200 '{"workflow_runs":[{"id":1,"name":"CI","status":"completed","conclusion":"success","run_started_at":"2026-10-05T01:00:00Z"}]}' ;;
  *"check-runs?check_name="*) restpr --raw 200 '{"check_runs":[{"name":"Build + Unit tests","status":"completed","conclusion":"success","started_at":"2026-10-05T01:00:00Z"}]}' ;;
  *"api -i -X GET repos/"*"/commits/"*"/check-runs"*) restpr --raw 200 '{"total_count":1,"check_runs":[{"name":"Build + Unit tests","status":"completed","conclusion":"success","started_at":"2026-10-05T01:00:00Z"}]}' ;;
  *"api -i -X POST repos/$SLUG/issues/\$N/comments -f body=@mergifyio"*) printf '%s\n' "\$*" >> "$T/c-enq.txt"; restpr --raw 201 '{"id":901}' ;;
  *"/issues/"*"/labels"*) printf '%s\n' "\$*" >> "$T/c-enq.txt" ;;
  *"api -X POST repos/"*"/issues/"*"/comments"*) case "\$*" in *mergifyio*) printf '%s\n' "\$*" >> "$T/c-enq.txt" ;; esac ;;
  *"pr merge"*) printf '%s\n' "\$*" >> "$T/c-enq.txt"; exit 0 ;;
  *"/pulls/"*"/merge"|*"/pulls/"*"/merge "*) printf '%s\n' "\$*" >> "$T/c-enq.txt"; restpr --raw 200 '{"merged":true}' ;;
  *"api -i -X POST repos/"*"/issues/"*"/comments"*) restpr --raw 201 '{"id":1}' ;;
  *"api -i -X GET repos/"*"/issues/"*"/comments"*) restpr --raw 200 '[]' ;;
  *"api -i -X GET repos/"*"/pulls -f state="*) restpr --raw 200 '[]' ;;
  *"api -i -X GET repos/$SLUG/pulls/\$N"*"v3.diff"*) restpr --diff ;;
  *"api -i -X GET repos/"*"/pulls/"*"/files"*) restpr --raw 200 '[{"filename":"bin/x.sh","status":"modified"}]' ;;
  *"api -i -X GET repos/$SLUG/pulls/\$N"*) restpr OPEN "\$HD" ticket/bh-20 main "" MERGEABLE CLEAN operator "" "Closes #20" ;;
  *"api repos/$SLUG -q .id"*) echo 1 ;;
  *"pr list -R $SLUG --state open"*)
    printf '[{"number":%s,"url":"$U/%s","headRefOid":"%s","headRefName":"ticket/bh-20","baseRefName":"main","isDraft":false,"mergeStateStatus":"CLEAN","mergeable":"MERGEABLE","state":"OPEN","isInMergeQueue":false,"labels":[]}]\n' "\$N" "\$N" "\$HD" ;;
  *"pr list"*"--state closed"*) : ;;
esac
exit 0
EOF
chmod +x "$T/fakebin/gh"
cat > "$T/fakebin/curl" <<EOF
#!/bin/bash
URL="\${!#}"; M=GET
while [ \$# -gt 0 ]; do case "\$1" in -X) M="\$2"; shift 2 ;; *) shift ;; esac; done
printf '%s %s\n' "\$M" "\$URL" >> "$T/curl-all.log"
case "\$M \$URL" in
  "POST "*/api/suite-quarantine) printf '%s\n' "\$URL" >> "$T/sq-posts.txt"; printf '{"ok":true}\n200\n' ;;
  "PUT "*) printf '{"ok":true}\n200\n' ;;
  "GET "*/api/verdicts\?*) printf '{"standing":null}\n200\n' ;;
  *) printf '{"error":"not found"}\n404\n' ;;
esac
EOF
chmod +x "$T/fakebin/curl"
MCLOG="$T/h/logs/merge-conductor.log"
# reset [main] [why] — a red pre-queue verdict for (#41, HNEW, main) on tests/a.sh.
reset() {
  local m="${1:-$MA}"
  rm -f "$T/tick.err" "$T/red-comment.txt" "$T/sq-posts.txt"; : > "$T/c-enq.txt"; : > "$T/dispatch.txt"
  scratch_rm "$MCD"; scratch_rm "$T/h/state/tier2-autoenqueue.txt"; scratch_rm "$T/h/tmp/conductor"; scratch_rm "$T/h/state/selection-gate"
  rm -f "$T/h/logs/"*.log; mkdir -p "$MCD"; : > "$MCD/pr-state.tsv"
  echo "$HNEW" > "$T/head"; echo "$m" > "$T/main"
  echo "PR_CREATED $U/$NUM" > "$REC/RESULT"; printf 'findings\nTIER: 2\nVERDICT: APPROVE\n' > "$REC/review.md"
  echo "$HNEW" > "$REC/reviewed-sha"; : > "$REC/pipeline.log"
  touch "$T/h/flags/merge-conductor-actions" "$T/h/flags/merge-conductor-merge"
  redcache "$m" "${2:-}"
}
# redcache <main> [why] — the red verdict entry, its fail lines and its why.
redcache() {
  ( MC_STATE_DIR="$MCD"; . "$T/h/bin/lib/mc-prequeue.sh" >/dev/null 2>&1 || exit 1
    p=$(pq_key "$SLUG" "$NUM" "$HNEW" "$1")
    pq_cache_put "$p" red "$((NOW - 300))" 555 tests/a.sh || exit 1
    echo "tests/a.sh: FAIL x" > "$p.fail"
    [ -n "${2:-}" ] && echo "$2" > "$p.why"; exit 0 ) || bad "fixture: the red verdict"
}
tick() {
  ( cd "$T" && env PATH="$T/fakebin:$PATH" HARNESS="$T/h" HARNESS_SECRET=x JOBS_URL=http://worker.test GH_TOKEN=pat-fixture \
    HARNESS_REPO="$SLUG" HARNESS_TEST_SANDBOX=1 MC_MAIN_RED_SUITE_MAP="$T/map" \
    MC_REPOS="$T/repos" MC_MERGE_BUDGET=5 MC_ENQUEUE_SETTLE=0 MC_MERGE_SETTLE=0 MC_MERGIFY_SETTLE=0 MC_MERGIFY_WAIT_S=0 MC_QUEUE_TTL=0 \
    MC_MAIN_RED_DETECT=0 MC_DETACHED_REBASE=0 PR_DEP_GATE_TICKET=0 "$@" bash "$T/h/bin/merge-conductor.sh" >/dev/null 2>"$T/tick.err" ) \
    || { echo "tick rc=$? stderr:"; tail -5 "$T/tick.err"; }
}
enq()  { grep -c "issues/$NUM/comments\|issues/$NUM/labels\|pulls/$NUM/merge\|pr merge $U/$NUM" "$T/c-enq.txt" 2>/dev/null || true; }
whykind() { awk -F'\t' -v h="$HNEW" '$2==h {print $3}' "$MCD/ready-why/"* 2>/dev/null | tail -1; }
whytext() { awk -F'\t' -v h="$HNEW" '$2==h {print $4}' "$MCD/ready-why/"* 2>/dev/null | tail -1; }
rowstate() { awk -F'\t' -v k="$SLUG#$NUM" '$1==k {print $2}' "$MCD/pr-state.tsv" 2>/dev/null | tail -1; }
rowline() { grep -F "$SLUG#$NUM" "$MCD/pr-state.tsv" 2>/dev/null | tail -1; }
lines() { grep -c -- "$1" "$MCLOG" 2>/dev/null || true; }
redmain() { mkdir -p "$BDB/$1"; echo red > "$BDB/$1/tests_a.sh"; printf 'primed x suites=1\n' > "$BDB/$1/.primed"; }
sqposts() { if [ -f "$T/sq-posts.txt" ]; then grep -c . "$T/sq-posts.txt"; else echo 0; fi; }

# D1 — the cached red, tests/a.sh red on main A too.
reset; redmain "$MA"; tick
[ "$(rowstate)" != BLOCKED_HUMAN ] && ok "D1 no BLOCKED_HUMAN row" || bad "D1 BLOCKED_HUMAN (row '$(rowline)')"
[ "$(whykind)" = main-red ] && [[ "$(whytext)" == "main-red wait: tests/a.sh red on main ${MA:0:12} too"* ]] \
  && ok "D1 ready-why main-red, the why names the suite" || bad "D1 ready-why kind '$(whykind)' why '$(whytext)' (err $(tail -3 "$T/tick.err"))"
[ "$(lines "PREQUEUE_MAIN_RED_WAIT $SLUG#$NUM ${HNEW:0:12} main=${MA:0:12} suites=tests/a.sh")" = 1 ] && [ "$(lines PREQUEUE_RED)" = 0 ] \
  && ok "D1 one WAIT line, no PREQUEUE_RED line" || bad "D1 lines (log: $(grep PREQUEUE "$MCLOG" 2>/dev/null))"
[ "$(enq)" = 0 ] && ok "D1 no enqueue argv" || bad "D1 enqueued: $(cat "$T/c-enq.txt")"
[ "$(sqposts)" = 1 ] && [ "$(lines "PREQUEUE_MAIN_RED_HANDOFF $SLUG tests/a.sh main=${MA:0:12}")" = 1 ] \
  && ok "D1 one suite-quarantine POST, one HANDOFF line" || bad "D1 handoff (posts $(sqposts); log $(grep PREQUEUE_MAIN "$MCLOG" 2>/dev/null))"
tick
[ "$(rowstate)" != BLOCKED_HUMAN ] && [ "$(lines PREQUEUE_MAIN_RED_WAIT)" = 1 ] && [ "$(sqposts)" = 1 ] && [ "$(enq)" = 0 ] \
  && ok "D1 second tick: still waits, no new line, no new POST" || bad "D1 second tick (row '$(rowline)'; posts $(sqposts); log $(grep PREQUEUE "$MCLOG"))"

# D2 — an invariant red, red on main too: no evidence comment.
reset "$MA" "invariant: x"; redmain "$MA"; tick
[ ! -s "$T/red-comment.txt" ] && [ "$(whykind)" = main-red ] && ok "D2 invariant red on main: no pq_red_comment call" \
  || bad "D2 (comment '$(cat "$T/red-comment.txt" 2>/dev/null)'; kind '$(whykind)')"

# D3 — no red on main: today's BLOCKED_HUMAN.
reset; tick
[ "$(rowstate)" = BLOCKED_HUMAN ] && grep -qF "prequeue-red: tests/a.sh on main ${MA:0:12} — the head merged onto current main fails them" <<<"$(rowline)" \
  && ok "D3 no red on main: BLOCKED_HUMAN prequeue-red (today's path)" || bad "D3 (row '$(rowline)'; err $(tail -3 "$T/tick.err"))"
[ "$(lines PREQUEUE_MAIN_RED)" = 0 ] && [ "$(sqposts)" = 0 ] && ok "D3 no main-red line, no POST" || bad "D3 lines $(grep PREQUEUE_MAIN "$MCLOG")"
# D3 control — the invariant path still comments when main is green.
reset "$MA" "invariant: x"; tick
[ -s "$T/red-comment.txt" ] && ok "D3 an invariant red not on main still comments" || bad "D3 invariant comment missing"

# D3b — cap 1, one wait already on an older main: BLOCKED_HUMAN naming the cap.
reset; redmain "$MA"; echo "pqmrwait $SLUG#$NUM $HNEW $MB" >> "$MCD/attempts.txt"
tick MC_PREQUEUE_MAIN_RED_WAIT_MAX=1
[ "$(rowstate)" = BLOCKED_HUMAN ] && [[ "$(rowline)" == *"the head merged onto current main fails them; main-red wait cap 1 main tips reached"* ]] \
  && ok "D3b the cap: BLOCKED_HUMAN, the reason names it" || bad "D3b (row '$(rowline)'; attempts $(cat "$MCD/attempts.txt" 2>/dev/null); log $(grep PREQUEUE "$MCLOG" 2>/dev/null))"

# D4 — it waited on main A; main moves to B and the head is green there.
reset; redmain "$MA"; tick
echo "$MB" > "$T/main"
( MC_STATE_DIR="$MCD"; . "$T/h/bin/lib/mc-prequeue.sh" >/dev/null 2>&1 || exit 1
  pq_cache_put "$(pq_key "$SLUG" "$NUM" "$HNEW" "$MB")" green "$((NOW - 60))" 556 tests/a.sh ) || bad "fixture: the green verdict on B"
tick
[ "$(enq)" -ge 1 ] && [ "$(rowstate)" != BLOCKED_HUMAN ] && ok "D4 main green on the next tip: enqueued" \
  || bad "D4 (enq $(enq); row '$(rowline)'; why '$(whykind)'; log $(tail -5 "$MCLOG"))"

# B0 — every conductor curl went to a .test host.
OUT=$(awk '{print $2}' "$T/curl-all.log" 2>/dev/null | grep -vE '^https?://[a-z0-9.-]+\.test(/|$)' || true)
[ -z "$OUT" ] && ok "B0 no curl left the fixture hosts" || bad "B0 a curl left the fixture hosts: $OUT"

echo "mc-prequeue-main-red.bh-9694: part B $PASS passed; $FAIL failed in all (part A counted above)"
[ "$FAIL" -eq 0 ]
