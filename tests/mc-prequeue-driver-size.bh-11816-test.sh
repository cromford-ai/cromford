#!/bin/bash
# tests/mc-prequeue-driver-size.bh-11816-test.sh — BH-11816: a prequeue-red
# park on the driver-size suites alone names the driver's line count and the
# `lines` row of tests/br/driver-ceiling.tsv.
# hub-load: drives the conductor's red arm end to end (D2)
#
# The hook is bin/lib/mc-prequeue.d/driver-size.sh (pq_driver_size_note); the
# red arm of config/merge-conductor.d/3500-* (rendered into
# bin/merge-conductor.sh) appends its PQ_SIZE_NOTE to the park reason.
#
# Part A (the hook, sourced, over a scratch git clone at $MC_REPOS/$P):
#   S0  sourcing prints nothing and adds only pq_driver_size_note
#   S1  the 5241 suite, merged driver 12 lines, row 10 -> the exact note, 1 log line
#   S2  both driver-size suites -> the same note
#   S3  lines under, br_fns over -> "under the lines row", "over the br_fns row"
#   S4  a driver-size suite + tests/a.sh -> no note, no log
#   S5  a near-miss name; S5b the name in another dir -> no note, no log
#   S6  empty list; `-` -> no note, no log
#   S7  driver under both rows -> no note, one "not over" line
#   S8  `a, b` spacing -> matched
#   S9  no clone -> skipped (no clone)
#   S10 head absent -> skipped (head not in the clone)
#   S10b main absent -> the note reads the head (`at head <h8>`)
#   S10c head conflicts with main -> the note reads the head
#   S11 row `lines abc` -> skipped (no driver or no ceiling row)
#   S12 the S1 note holds no tab, newline, ` on main ` or `(`
# Part B (the WHOLE bin/merge-conductor.sh, the BH-9694 Part B fixture):
#   D1  a cached red on the 5241 suite, the head over the row -> BLOCKED_HUMAN,
#       the reason ends with the note; br_prequeue_brief still reads suite + sha
#   D2  a cached red on tests/a.sh -> today's reason exactly (no `driver size:`)
# Run from anywhere: HARNESS_TEST_SANDBOX=1 bash tests/mc-prequeue-driver-size.bh-11816-test.sh
set -uo pipefail
. "$(dirname "$0")/lib/scratch.sh" || exit 1
DIR=$(cd "$(dirname "$0")/.." && pwd)
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); echo "ok: $1"; }
bad() { FAIL=$((FAIL+1)); echo "FAIL: mc-prequeue-driver-size: $1"; }
command -v jq >/dev/null || { echo "jq missing — skipping"; exit 0; }
command -v git >/dev/null || { echo "git missing — skipping"; exit 0; }
HOOK_REL=bin/lib/mc-prequeue.d/driver-size.sh
RC_REL=bin/lib/mc-prequeue.d/render-clash.sh
[ -r "$DIR/$HOOK_REL" ] && ok "the hook file exists" || bad "missing $HOOK_REL"

S1N=tests/br-split-layout.bh-5241-test.sh
S2N=tests/br-driver-unjoin.bh-8626-test.sh
export GIT_CONFIG_GLOBAL="$T/gitconfig" GIT_CONFIG_NOSYSTEM=1
export GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@example.com GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@example.com
export GIT_AUTHOR_DATE="2026-10-05T00:00:00Z" GIT_COMMITTER_DATE="2026-10-05T00:00:00Z"
git config --global init.defaultBranch main
git config --global commit.gpgsign false

# mkclone <dir> — the fixture clone. Sets MAIN, HEAD_OVER, HEAD_FNS, HEAD_UNDER,
#   HEAD_BADROW, HEAD_CONFLICT. Base driver: 9 lines, 2 br_* defs; row lines 10,
#   br_fns 5. MAIN adds 1 line at the top (10). HEAD_OVER adds 2 at the bottom
#   (11 alone, 12 merged).
mkclone() {
  local c="$1" base
  git init -q "$c"; mkdir -p "$c/bin" "$c/tests/br"
  { echo '#!/bin/bash'; echo '# driver'; echo 'br_one() {'; echo '  :'; echo '}'
    echo 'br_two() {'; echo '  :'; echo '}'; echo 'echo end'; } > "$c/bin/blocked-resolver.sh"
  printf '# the ceiling\nlines\t10\nbr_fns\t5\n' > "$c/tests/br/driver-ceiling.tsv"
  git -C "$c" add -A; git -C "$c" commit -qm base; base=$(git -C "$c" rev-parse HEAD)
  sed -i '1a # main line' "$c/bin/blocked-resolver.sh"
  git -C "$c" commit -qam main; MAIN=$(git -C "$c" rev-parse HEAD)
  git -C "$c" checkout -q -b over "$base"
  printf 'echo h1\necho h2\n' >> "$c/bin/blocked-resolver.sh"
  git -C "$c" commit -qam over; HEAD_OVER=$(git -C "$c" rev-parse HEAD)
  git -C "$c" checkout -q -b fns "$base"
  printf '# the ceiling\nlines\t20\nbr_fns\t1\n' > "$c/tests/br/driver-ceiling.tsv"
  git -C "$c" commit -qam fns; HEAD_FNS=$(git -C "$c" rev-parse HEAD)
  git -C "$c" checkout -q -b under "$base"
  printf '# the ceiling\nlines\t100\nbr_fns\t50\n' > "$c/tests/br/driver-ceiling.tsv"
  git -C "$c" commit -qam under; HEAD_UNDER=$(git -C "$c" rev-parse HEAD)
  git -C "$c" checkout -q -b badrow "$HEAD_OVER"
  printf '# the ceiling\nlines\tabc\nbr_fns\t5\n' > "$c/tests/br/driver-ceiling.tsv"
  git -C "$c" commit -qam badrow; HEAD_BADROW=$(git -C "$c" rev-parse HEAD)
  git -C "$c" checkout -q -b conflict "$base"
  sed -i '1a # head x\n# head y\n# head z' "$c/bin/blocked-resolver.sh"
  git -C "$c" commit -qam conflict; HEAD_CONFLICT=$(git -C "$c" rev-parse HEAD)
  git -C "$c" checkout -q main
}

# ============================================================================
# Part A — the hook, sourced. Own subshell; exits its fail count.
# ============================================================================
(
  F=0
  yes() { echo "ok: $1"; }
  no()  { F=$((F+1)); echo "FAIL: mc-prequeue-driver-size: $1"; }
  A="$T/a"; mkdir -p "$A/repos"; LOG="$A/log"
  mkclone "$A/repos/demo"
  export MC_REPOS="$A/repos"; P=demo; unset MC_H
  mc_log() { printf '%s\n' "$*" >> "$LOG"; }

  # S0 — the source adds one name and prints nothing.
  before=$(declare -F | awk '{print $3}' | sort)
  out=$(. "$DIR/$HOOK_REL" 2>&1; declare -F | awk '{print $3}' | sort > "$A/after")
  added=$(comm -13 <(printf '%s\n' "$before") "$A/after" | tr '\n' ' ')
  [ -z "$out" ] && [ "$added" = "pq_driver_size_note " ] && yes "S0 the source prints nothing and adds only pq_driver_size_note" \
    || no "S0 out '$out' added '$added'"
  . "$DIR/$HOOK_REL" || exit 1
  . "$DIR/$RC_REL" || exit 1

  # call <case> <head> <main> <suites> — runs the hook; sets RC, NOTE, NLOG.
  call() {
    : > "$LOG"; RC=0; pq_driver_size_note demo "$2" "$3" "$4" || RC=$?
    NOTE="$PQ_SIZE_NOTE"; NLOG=$(grep -c . "$LOG" || true)
  }
  WANT="driver size: bin/blocked-resolver.sh is 12 lines on the merged tree, over the lines row 10 of tests/br/driver-ceiling.tsv by 2"

  call S1 "$HEAD_OVER" "$MAIN" "$S1N"
  [ "$RC" = 0 ] && [ "$NOTE" = "$WANT" ] && yes "S1 the merged count, the row and the gap" || no "S1 rc $RC note '$NOTE'"
  [ "$NLOG" = 1 ] && grep -qF "PREQUEUE_SIZE_NOTE demo ${HEAD_OVER:0:12} lines=12 row=10 br_fns=2 row=5 tree=merged" "$LOG" \
    && yes "S1 one PREQUEUE_SIZE_NOTE line" || no "S1 log: $(cat "$LOG")"
  S1NOTE="$NOTE"

  call S2 "$HEAD_OVER" "$MAIN" "$S1N,$S2N"
  [ "$RC" = 0 ] && [ "$NOTE" = "$WANT" ] && yes "S2 both driver-size suites" || no "S2 rc $RC note '$NOTE'"

  call S3 "$HEAD_FNS" "$MAIN" "$S2N"
  [ "$RC" = 0 ] && [ "$NOTE" = "driver size: bin/blocked-resolver.sh is 10 lines on the merged tree, under the lines row 20 of tests/br/driver-ceiling.tsv, and defines 2 br_* functions, over the br_fns row 1" ] \
    && yes "S3 br_fns over, lines under" || no "S3 rc $RC note '$NOTE'"

  for c in "S4|$S1N,tests/a.sh" "S5|tests/br-split-layout.bh-6461-test.sh" "S5b|tests/mc/br-split-layout.bh-5241-test.sh" "S6|" "S6-|-"; do
    call "${c%%|*}" "$HEAD_OVER" "$MAIN" "${c#*|}"
    [ "$RC" = 1 ] && [ -z "$NOTE" ] && [ "$NLOG" = 0 ] && yes "${c%%|*} '${c#*|}': no note, no log" || no "${c%%|*} rc $RC note '$NOTE' log $NLOG"
  done

  call S7 "$HEAD_UNDER" "$MAIN" "$S1N"
  [ "$RC" = 1 ] && [ -z "$NOTE" ] && [ "$NLOG" = 1 ] && grep -qF "skipped (driver 10 lines, row 100: not over)" "$LOG" \
    && yes "S7 under both rows: no note, one not-over line" || no "S7 rc $RC note '$NOTE' log $(cat "$LOG")"

  call S8 "$HEAD_OVER" "$MAIN" "$S1N, $S2N"
  [ "$RC" = 0 ] && [ "$NOTE" = "$WANT" ] && yes "S8 comma-space list matched" || no "S8 rc $RC note '$NOTE'"

  P=nowhere; call S9 "$HEAD_OVER" "$MAIN" "$S1N"; P=demo
  [ "$RC" = 1 ] && [ -z "$NOTE" ] && grep -qF "skipped (no clone)" "$LOG" && yes "S9 no clone" || no "S9 rc $RC log $(cat "$LOG")"

  call S10 "$(printf 'e%.0s' $(seq 40))" "$MAIN" "$S1N"
  [ "$RC" = 1 ] && [ -z "$NOTE" ] && grep -qF "skipped (head not in the clone)" "$LOG" && yes "S10 head absent" || no "S10 rc $RC log $(cat "$LOG")"

  call S10b "$HEAD_OVER" "$(printf 'f%.0s' $(seq 40))" "$S1N"
  [ "$RC" = 0 ] && [ "$NOTE" = "driver size: bin/blocked-resolver.sh is 11 lines at head ${HEAD_OVER:0:8}, over the lines row 10 of tests/br/driver-ceiling.tsv by 1" ] \
    && grep -qF "tree=head" "$LOG" && yes "S10b main absent: the head count, labelled" || no "S10b rc $RC note '$NOTE' log $(cat "$LOG")"

  call S10c "$HEAD_CONFLICT" "$MAIN" "$S1N"
  [ "$RC" = 0 ] && [ "$NOTE" = "driver size: bin/blocked-resolver.sh is 12 lines at head ${HEAD_CONFLICT:0:8}, over the lines row 10 of tests/br/driver-ceiling.tsv by 2" ] \
    && yes "S10c merge conflict: the head count, labelled" || no "S10c rc $RC note '$NOTE'"

  call S11 "$HEAD_BADROW" "$MAIN" "$S1N"
  [ "$RC" = 1 ] && [ -z "$NOTE" ] && grep -qF "skipped (no driver or no ceiling row)" "$LOG" && yes "S11 non-integer row" || no "S11 rc $RC note '$NOTE' log $(cat "$LOG")"

  case "$S1NOTE" in
    *$'\t'*|*$'\n'*|*" on main "*|*"("*|"") no "S12 the note holds a separator: '$S1NOTE'" ;;
    *) yes "S12 no tab, newline, ' on main ' or '('" ;;
  esac

  echo "part A: $F failed"
  exit "$F"
)
PA=$?; FAIL=$((FAIL + PA))

# ============================================================================
# Part B — the WHOLE bin/merge-conductor.sh (the BH-9694 Part B fixture).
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
mkclone "$T/repos/harness"
MA="$MAIN"; HNEW="$HEAD_OVER"

export HARNESS="$T/h"
mkdir -p "$T/h/bin/lib" "$T/h/logs" "$T/h/state" "$T/h/flags" "$T/h/locks" "$T/h/builds" \
         "$T/h/env" "$T/h/tmp" "$T/fakebin" "$T/h/tests"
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
scratch_install_closure bin/test-impact.sh "$T/h" >/dev/null || exit 1
[ -r "$DIR/$HOOK_REL" ] && { ( cd "$DIR" && scratch_install_closure "$HOOK_REL" "$T/h" >/dev/null ) || bad "setup: cannot install the hook"; }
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
mkdir -p "$T/h/tests/br"
for s in a.sh br-split-layout.bh-5241-test.sh; do printf '#!/bin/bash\nexit 0\n' > "$T/h/tests/$s"; done
printf 'tests/a.sh\tdocs/\n%s\tdocs/\n' "$S1N" > "$T/map"
REC="$T/h/builds/pool-harness-BH-20-202610050001"; mkdir -p "$REC"
MGFY_YML=$(printf 'queue_rules:\n  - name: default\n    merge_method: squash\n' | base64 | tr -d '\n')
MCD="$T/h/state/merge-conductor"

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
  "POST "*) printf '{"ok":true}\n200\n' ;;
  "PUT "*) printf '{"ok":true}\n200\n' ;;
  "GET "*/api/verdicts\?*) printf '{"standing":null}\n200\n' ;;
  *) printf '{"error":"not found"}\n404\n' ;;
esac
EOF
chmod +x "$T/fakebin/curl"
MCLOG="$T/h/logs/merge-conductor.log"
# reset <suite> — a red pre-queue verdict for (#41, HNEW, MA) on <suite>.
reset() {
  rm -f "$T/tick.err" "$T/red-comment.txt"; : > "$T/c-enq.txt"; : > "$T/dispatch.txt"
  scratch_rm "$MCD"; scratch_rm "$T/h/state/tier2-autoenqueue.txt"; scratch_rm "$T/h/tmp/conductor"; scratch_rm "$T/h/state/selection-gate"
  rm -f "$T/h/logs/"*.log; mkdir -p "$MCD"; : > "$MCD/pr-state.tsv"
  echo "$HNEW" > "$T/head"; echo "$MA" > "$T/main"
  echo "PR_CREATED $U/$NUM" > "$REC/RESULT"; printf 'findings\nTIER: 2\nVERDICT: APPROVE\n' > "$REC/review.md"
  echo "$HNEW" > "$REC/reviewed-sha"; : > "$REC/pipeline.log"
  touch "$T/h/flags/merge-conductor-actions" "$T/h/flags/merge-conductor-merge"
  ( MC_STATE_DIR="$MCD"; . "$T/h/bin/lib/mc-prequeue.sh" >/dev/null 2>&1 || exit 1
    p=$(pq_key "$SLUG" "$NUM" "$HNEW" "$MA")
    pq_cache_put "$p" red "$((NOW - 300))" 555 "$1" || exit 1
    echo "$1: FAIL x" > "$p.fail"; exit 0 ) || bad "fixture: the red verdict"
}
tick() {
  ( cd "$T" && env PATH="$T/fakebin:$PATH" HARNESS="$T/h" HARNESS_SECRET=x JOBS_URL=http://worker.test GH_TOKEN=pat-fixture \
    HARNESS_REPO="$SLUG" HARNESS_TEST_SANDBOX=1 MC_MAIN_RED_SUITE_MAP="$T/map" \
    MC_REPOS="$T/repos" MC_MERGE_BUDGET=5 MC_ENQUEUE_SETTLE=0 MC_MERGE_SETTLE=0 MC_MERGIFY_SETTLE=0 MC_MERGIFY_WAIT_S=0 MC_QUEUE_TTL=0 \
    MC_MAIN_RED_DETECT=0 MC_DETACHED_REBASE=0 PR_DEP_GATE_TICKET=0 "$@" bash "$T/h/bin/merge-conductor.sh" >/dev/null 2>"$T/tick.err" ) \
    || { echo "tick rc=$? stderr:"; tail -5 "$T/tick.err"; }
}
rowstate() { awk -F'\t' -v k="$SLUG#$NUM" '$1==k {print $2}' "$MCD/pr-state.tsv" 2>/dev/null | tail -1; }
rowwhy()   { awk -F'\t' -v k="$SLUG#$NUM" '$1==k {print $7}' "$MCD/pr-state.tsv" 2>/dev/null | tail -1; }
TODAY="prequeue-red: $S1N on main ${MA:0:12} — the head merged onto current main fails them"

# D1 — the driver-size suite red, the merged driver over the row.
reset "$S1N"; tick
WHY=$(rowwhy)
[ "$(rowstate)" = BLOCKED_HUMAN ] && [ "$WHY" = "$TODAY; driver size: bin/blocked-resolver.sh is 12 lines on the merged tree, over the lines row 10 of tests/br/driver-ceiling.tsv by 2" ] \
  && ok "D1 BLOCKED_HUMAN, the reason names the count and the row" \
  || bad "D1 (state '$(rowstate)' why '$WHY'; err $(tail -3 "$T/tick.err"); log $(grep -E 'PREQUEUE' "$MCLOG" 2>/dev/null | tail -3))"
grep -qF "PREQUEUE_SIZE_NOTE $SLUG ${HNEW:0:12} lines=12 row=10" "$MCLOG" 2>/dev/null && ok "D1 one PREQUEUE_SIZE_NOTE line in the conductor log" \
  || bad "D1 no PREQUEUE_SIZE_NOTE line (log $(grep PREQUEUE "$MCLOG" 2>/dev/null | tail -3))"
# The resolver's reader still parses the suites and the sha, and prints the note.
# shellcheck disable=SC1090
. <(awk '/^br_prequeue_brief\(\) \{/{f=1} f{print} f && /^\}/{exit}' "$DIR/bin/blocked-resolver.sh")
BRIEF=$(br_prequeue_brief "$WHY" 2>/dev/null || true)
[[ "$BRIEF" == *"current main ${MA:0:12}: $S1N. Merge origin/main"* ]] && [[ "$BRIEF" == *"over the lines row 10 of tests/br/driver-ceiling.tsv by 2"* ]] \
  && ok "D1 br_prequeue_brief reads the suite and sha, and carries the note" || bad "D1 brief: $BRIEF"

# D2 — a red on another suite: today's reason, no note.
reset tests/a.sh; tick
WHY=$(rowwhy)
[ "$(rowstate)" = BLOCKED_HUMAN ] && [ "$WHY" = "prequeue-red: tests/a.sh on main ${MA:0:12} — the head merged onto current main fails them" ] \
  && ok "D2 another suite: today's reason exactly" || bad "D2 (state '$(rowstate)' why '$WHY')"

# B0 — every conductor curl went to a .test host.
OUT=$(awk '{print $2}' "$T/curl-all.log" 2>/dev/null | grep -vE '^https?://[a-z0-9.-]+\.test(/|$)' || true)
[ -z "$OUT" ] && ok "B0 no curl left the fixture hosts" || bad "B0 a curl left the fixture hosts: $OUT"

echo "mc-prequeue-driver-size.bh-11816: part B $PASS passed; $FAIL failed in all (part A counted above)"
[ "$FAIL" -eq 0 ]
