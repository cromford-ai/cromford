#!/bin/bash
# tests/ci-batch-red-report.bh-11255-test.sh — red-batch diagnosis (BH-11255),
# driven against a scratch harness through bin/ci-batch-red-report.sh.
#
# The GitHub reads go through the REAL bin/lib/gh-ci-read.sh seam into a fake
# `gh` on PATH that serves fixture JSON, appends each argv to calls.txt, and
# writes gh-unknown.txt and exits 1 on any path it does not know. The jobs
# worker is a stub bin/jobs-client.sh whose _jobs_req serves fixture JSON and
# logs each call. A PATH `claude` and `agent-call.sh` write a marker. 0 network
# calls. Time is pinned with NOW. Each case resets its own fixture tree and
# uses its own run ids.
#
# CASES (plan "Acceptance tests"):
#   M1-M8   the member rule (cbr_members_jq), direct and through a tick
#   RR1-RR5 a red record with no `members` line is read once more; a failed
#           re-read keeps the old record (RR4 list run, RR5 ledger run)
#   L1-L9   ledger-driven coverage, red first, the coverage line
#   C1      a culprit is named from a `Merge of PR`/title batch, end to end
#   I1-I3   the --causes inputs line, rc 0, no write
#   DD      bin/lib/drain-doctor-mainred.sh ddm_suites ignores the members line
#   N1, N3  no model call, every gh argv known
set -uo pipefail
. "$(dirname "$0")/lib/scratch.sh" || exit 1
REPO_DIR=$(cd "$(dirname "$0")/.." && pwd)
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); }
bad() { FAIL=$((FAIL+1)); echo "FAIL: $1"; }
command -v jq >/dev/null || { echo "jq missing — skipping"; exit 0; }
NOW=1791000000
REPO=example-org/cromford
TAB=$(printf '\t')
iso() { jq -rn --argjson t "$(( NOW - $1 ))" '$t | todate'; }

HH="$T/h"
mkdir -p "$HH/bin/lib" "$HH/logs" "$HH/fx" "$T/path"
# Stubs first: scratch_install_closure never clobbers a file already there.
cat > "$HH/bin/lib/lane-gate.sh" <<'SH'
lane_gate_or_exit() { :; }
lane_env_apply() { :; }
lane_knob() { printf '%s' "${!2:-}"; }
SH
# FAKE_BUDGET_LOW_AFTER=n: the first n asks answer "not low", every later one "low".
cat > "$HH/bin/lib/gh-budget.sh" <<'SH'
gh_budget_low() {
  local n
  n=$(cat "$HARNESS/budget-asks" 2>/dev/null || echo 0); n=$(( n + 1 )); echo "$n" > "$HARNESS/budget-asks"
  [ -n "${FAKE_BUDGET_LOW_AFTER:-}" ] && [ "$n" -gt "$FAKE_BUDGET_LOW_AFTER" ] && return 0
  return 1
}
SH
cat > "$HH/bin/lib/gh-repo-token.sh" <<'SH'
gh_repo_use_token() { return 0; }
SH
# The jobs seam: a local fake, 0 network calls.
cat > "$HH/bin/jobs-client.sh" <<'SH'
jobs_configured() { [ -n "${JOBS_URL:-}" ]; }
_jobs_req() {
  echo "$1 $2" >> "$HARNESS/jobs-calls.txt"
  [ -r "$HARNESS/fx/ci-batches.json" ] || return 1
  cat "$HARNESS/fx/ci-batches.json"
}
SH
cat > "$T/path/gh" <<'SH'
#!/bin/bash
echo "$*" >> "$HARNESS/calls.txt"
FX="$HARNESS/fx"; path=""; pg=1; esc=0
for a in "$@"; do
  case "$a" in
    repos/*) path="$a" ;;
    page=*) pg="${a#page=}" ;;
    --allow-escape-sequences) esc=1 ;;
  esac
done
case "$path" in *page=*) pg="${path##*page=}"; pg="${pg%%&*}" ;; esac
p="${path%%\?*}"
case "$p" in
  repos/*/actions/workflows/harness-ci.yml/runs) f="$FX/runs.$pg.json" ;;
  repos/*/actions/workflows/prequeue-gate.yml/runs) f="$FX/gates.$pg.json" ;;
  repos/*/actions/workflows/prequeue-group-gate.yml/runs) echo '{"total_count":0,"workflow_runs":[]}'; exit 0 ;;
  repos/*/actions/runs/*/jobs) id="${p#*/actions/runs/}"; id="${id%/jobs}"; f="$FX/jobs.$id.json" ;;
  repos/*/actions/runs/*) id="${p#*/actions/runs/}"; f="$FX/run.$id.json" ;;
  repos/*/actions/jobs/*/logs)
    id="${p#*/actions/jobs/}"; id="${id%/logs}"
    [ "$esc" = 1 ] || exit 0
    f="$FX/log.$id.txt" ;;
  *) echo "$*" >> "$HARNESS/../gh-unknown.txt"; exit 1 ;;
esac
[ -r "$f" ] || exit 1
cat "$f"
SH
for m in claude agent-call.sh; do
  printf '#!/bin/bash\necho "%s $*" >> "$HARNESS/../model-called"\nexit 1\n' "$m" > "$T/path/$m"
done
chmod +x "$T/path/gh" "$T/path/claude" "$T/path/agent-call.sh"
scratch_install_closure bin/ci-batch-red-report.sh "$HH" >/dev/null \
  || { echo "FAIL: cannot install the lane closure (bin/ci-batch-red-report.sh)"; echo "ci-batch-red-report-bh11255: 0 passed, 1 failed"; exit 1; }
LIBF="$HH/bin/lib/ci-batch-red-causes.sh"

REC="$HH/state/ci-batch-red/runs"
LOG="$HH/logs/ci-batch-red.log"
CLOG="$HH/logs/ci-batch-red-coverage.log"
MQ=mergify/merge-queue/main/pr
SH0='Tests, traced (shard 0/2)'
RUNS=""; LEDGER=""
reset() {
  RUNS=""; LEDGER=""
  local p; for p in fx state logs catalog builds calls.txt jobs-calls.txt budget-asks; do scratch_rm "$HH/$p"; done
  mkdir -p "$HH/fx" "$HH/logs"
  echo '{"total_count":0,"workflow_runs":[]}' > "$HH/fx/runs.1.json"
}
runobj() { # runobj <id> <concl> <age-s> <tree> <title> <msg> [attempt] [branch]
  jq -nc --argjson id "$1" --arg c "$2" --arg t "$(iso "$3")" --arg tr "$4" --arg d "$5" --arg m "$6" \
    --argjson a "${7:-1}" --arg b "${8:-$MQ-$1}" \
    '{id: $id, head_branch: $b, conclusion: $c, status: "completed", created_at: $t, run_attempt: $a,
      display_title: (if $d == "" then null else $d end), head_commit: {tree_id: $tr, message: $m}}'
}
run() { # run <id> <concl> <age-s> <tree> <title> <msg> [attempt] — one run in the GitHub list
  RUNS="$RUNS${RUNS:+,}$(runobj "$@")"
  jq -n --argjson r "[$RUNS]" '{total_count: ($r | length), workflow_runs: $r}' > "$HH/fx/runs.1.json"
}
meta() { runobj "$@" > "$HH/fx/run.$1.json"; }   # a run GitHub answers for, NOT in the list
led() { # led <id> <conclusion> <age-s> [head_ref] — one ci_batches row
  LEDGER="$LEDGER${LEDGER:+,}$(jq -nc --argjson id "$1" --arg c "$2" --arg t "$(iso "$3")" --arg b "${4:-$MQ-$1}" \
    '{run_id: $id, repo: "example-org/cromford", head_ref: $b, conclusion: $c, run_attempt: 1, started_at: $t, completed_at: $t, billed_min: 10}')"
  jq -n --argjson r "[$LEDGER]" '{rows: $r, truncated: false}' > "$HH/fx/ci-batches.json"
}
redjobs() { # redjobs <run_id> <jid> <suite> — one failed shard whose log names the suite
  jq -n --argjson j "$2" --arg n "$SH0" '{total_count: 1, jobs: [{id: $j, conclusion: "failure", name: $n}]}' > "$HH/fx/jobs.$1.json"
  printf '2026-12-01T10:00:00.1Z --- %s rc=1 3s\n' "$3" > "$HH/fx/log.$2.txt"
}
greenjobs() { # greenjobs <run_id> <jid>
  jq -n --argjson j "$2" --arg n "$SH0" '{total_count: 1, jobs: [{id: $j, conclusion: "success", name: $n}]}' > "$HH/fx/jobs.$1.json"
  printf '2026-12-01T10:00:00.1Z --- tests/a-test.sh rc=0 3s\n' > "$HH/fx/log.$2.txt"
}
drive() { # drive [ENV=val...] [-- args...] — one tick (or --causes / --dry-run)
  local envs=()
  while [ $# -gt 0 ] && [ "$1" != -- ]; do envs+=("$1"); shift; done
  [ "${1:-}" = -- ] && shift
  rm -f "$HH/calls.txt" "$HH/jobs-calls.txt" "$HH/budget-asks"
  ( export HARNESS="$HH" NOW PATH="$T/path:$PATH" CI_BATCH_RED_REPO="$REPO" JOBS_URL=http://jobs.invalid HARNESS_SECRET=x
    [ ${#envs[@]} -gt 0 ] && export "${envs[@]}"
    bash "$HH/bin/ci-batch-red-report.sh" "$@" ) >"$T/out.txt" 2>"$T/err.txt"
  RC=$?
}
hdr() { head -1 "$REC/$1" 2>/dev/null; }
has() { grep -qxF "$2" "$REC/$1" 2>/dev/null; }
ncalls() { if [ -f "$HH/calls.txt" ]; then grep -c -- "$1" "$HH/calls.txt"; else echo 0; fi; }
lastcov() { tail -1 "$CLOG" 2>/dev/null; }

# ── M1-M8: the member rule, direct ───────────────────────────────────────────
mem() { # mem <title|""> <message> -> "<csv|-> <source>"
  runobj 1 failure 0 t "$1" "$2" | ( . "$LIBF" && jq -r "$(cbr_members_jq)" )
}
mcase() { local want="$1" got; shift; got=$(mem "$@" 2>&1); [ "$got" = "$want" ] && ok || bad "M: title='$1' msg='$2': want '$want', got '$got'"; }
command -v cbr_members_jq >/dev/null 2>&1 || ( . "$LIBF"; command -v cbr_members_jq >/dev/null ) || bad "M0: cbr_members_jq is not defined in bin/lib/ci-batch-red-causes.sh"
mcase "10027 title"             "merge queue: checking #10027 on main (244e909)" "Merge of PR 10027"                                   # M1 live
mcase "10794,11232,11236 title" "merge queue: checking #10794 + #11236 + #11232 together on main (756d36c), stacked on #11134" "Merge of PR 10794"  # M2 stacked on not a member
mcase "10794,11232,11236 title" "merge queue: merged #10794, #11236, #11232: BH-10650: One ALERTS line #555 (+2 more)" ""        # M3 # after ': ' ignored
mcase "11195 message"           "" "Merge of PR 11195"                                                                           # M4 no title
mcase "21,22 hash"              "" "Merge of #21 and #22"                                                                        # M5 the BH-8048 shape
mcase "7 message"               "" "$(printf 'Merge of PR 7\n\nbody #999')"                                                       # M6 body # ignored
mcase "12 title"                "merge queue: checking #12 on main (abc1234): fix #77" "Merge of PR 12"                            # M7 ticket text # ignored
mcase "- none"                  "" "Merge of PR 12 into main"                                                                    # M8 not the exact shape
mcase "- none"                  "Merge queue: Checking #5" "x"                                                                    # M8 other case: rule 1 does not match
mcase "9 message"               "merge queue: checking on main (abc1234)" "Merge of PR 9"                                         # M8 a title with no PR falls through

# ── M-tick + RR1-RR3: members through a tick; old red records read once more ─
reset
run 3001 failure 7200 tree1 "merge queue: checking #10027 on main (244e909)" "Merge of PR 10027"
redjobs 3001 93001 tests/a-test.sh
# RR1: an old-shape red record (prs -, no members line) for a run GitHub still lists.
run 3101 failure 6000 tree2 "merge queue: checking #10028 on main (244e909)" "Merge of PR 10028"
redjobs 3101 93101 tests/b-test.sh
mkdir -p "$REC"
printf 'run 3101 attempt 1 created %s concl red tree tree2 prs -\nfail\ttests/b-test.sh\t1\n' "$(( NOW - 6000 ))" > "$REC/3101"
# RR3: a green record and an unread red record, both with no members line.
run 3102 success 5000 tree3 "merge queue: checking #10029 on main (244e909)" "Merge of PR 10029"
greenjobs 3102 93102
printf 'run 3102 attempt 1 created %s concl green tree tree3 prs -\nran\ttests/a-test.sh\n' "$(( NOW - 5000 ))" > "$REC/3102"
run 3103 failure 4000 tree4 "merge queue: checking #10030 on main (244e909)" "Merge of PR 10030"
redjobs 3103 93103 tests/c-test.sh
printf 'run 3103 attempt 1 created %s concl red tree - prs - unread\n' "$(( NOW - 4000 ))" > "$REC/3103"
drive JOBS_URL=
[ "$RC" = 0 ] && ok || bad "M-tick: rc $RC $(cat "$T/out.txt" "$T/err.txt")"
[ "$(hdr 3001)" = "run 3001 attempt 1 created $(( NOW - 7200 )) concl red tree tree1 prs 10027" ] && ok || bad "M-tick: the record header: '$(hdr 3001)'"
has 3001 "members${TAB}title" && ok || bad "M-tick: no members<TAB>title line: $(cat "$REC/3001" 2>&1)"
[ "$(hdr 3101)" = "run 3101 attempt 1 created $(( NOW - 6000 )) concl red tree tree2 prs 10028" ] && has 3101 "members${TAB}title" && ok \
  || bad "RR1: the old red record was not read again: $(cat "$REC/3101" 2>&1)"
has 3101 "gate${TAB}10028${TAB}?${TAB}-" && ok || bad "RR1: the re-read record has no gate line for its member: $(cat "$REC/3101")"
[ "$(ncalls 'runs/3102/jobs')" = 0 ] && [ "$(ncalls 'runs/3103/jobs')" = 0 ] && ok || bad "RR3: a green or unread record was read again: $(cat "$HH/calls.txt")"
[ "$(hdr 3103)" = "run 3103 attempt 1 created $(( NOW - 4000 )) concl red tree - prs - unread" ] && ok || bad "RR3: the unread record changed: $(hdr 3103)"
drive JOBS_URL=
[ "$(ncalls 'runs/3101/jobs')" = 0 ] && [ "$(ncalls 'runs/3001/jobs')" = 0 ] && ok || bad "RR2: a record with a members line was read again: $(cat "$HH/calls.txt")"

# RR4: the re-read of an old readable red record fails 3 ticks (no jobs
# fixture). The third strike keeps its fail line and adds the members line; it
# never turns the record into a bare `unread` header.
reset
run 3111 failure 6000 tree5 "merge queue: checking #10031 on main (244e909)" "Merge of PR 10031"
mkdir -p "$REC"
printf 'run 3111 attempt 1 created %s concl red tree tree5 prs -\nfail\ttests/d-test.sh\t1\n' "$(( NOW - 6000 ))" > "$REC/3111"
for k in 1 2 3; do drive JOBS_URL=; done
[ "$(hdr 3111)" = "run 3111 attempt 1 created $(( NOW - 6000 )) concl red tree tree5 prs 10031" ] \
  && has 3111 "members${TAB}title" && has 3111 "fail${TAB}tests/d-test.sh${TAB}1" && [ ! -f "$REC/3111.strikes" ] && ok \
  || bad "RR4: a failed re-read lost the old record: $(cat "$REC/3111" 2>&1)"
drive JOBS_URL=
[ "$(ncalls 'runs/3111/jobs')" = 0 ] && ok || bad "RR4: the kept record is read again: $(cat "$HH/calls.txt" 2>&1)"

# RR5: the same for a ledger-only run (not in the GitHub list) whose metadata
# GET fails 3 ticks: the members are unknown, so the old header stays and the
# members line is `none`.
reset
led 3121 failure 6000        # no fx/run.3121.json: the metadata GET fails
mkdir -p "$REC"
printf 'run 3121 attempt 1 created %s concl red tree tree6 prs -\nfail\ttests/e-test.sh\t1\n' "$(( NOW - 6000 ))" > "$REC/3121"
for k in 1 2 3; do drive; done
[ "$(hdr 3121)" = "run 3121 attempt 1 created $(( NOW - 6000 )) concl red tree tree6 prs -" ] \
  && has 3121 "members${TAB}none" && has 3121 "fail${TAB}tests/e-test.sh${TAB}1" && [ ! -f "$REC/3121.strikes" ] && ok \
  || bad "RR5: a failed ledger re-read lost the old record: $(cat "$REC/3121" 2>&1)"

# ── C1: a culprit is named, end to end (tick, then --causes) ────────────────
reset
run 3201 failure 7200 tree9 "merge queue: checking #10027 on main (244e909)" "Merge of PR 10027"
redjobs 3201 93201 tests/a-test.sh
HEADC=abcdef0123456789abcdef0123456789abcdef01
mkdir -p "$HH/state/merge-conductor/eject-cause"
printf '%s\t%s\tfirst\tchecks\tdetail\n' "$(( NOW - 7200 + 600 ))" "$HEADC" > "$HH/state/merge-conductor/eject-cause/example-org_cromford_10027"
drive JOBS_URL=
drive JOBS_URL= -- --causes
row3201=$(awk -F'\t' '$1 == 3201' "$T/out.txt")
[ "$(cut -f3 <<<"$row3201")" = "10027@${HEADC:0:12}" ] && [ "$(cut -f4 <<<"$row3201")" = first-run ] && ok \
  || bad "C1: culprit and cause: '$row3201' $(cat "$T/out.txt")"

# ── L1: a ledger red run past the GitHub list is read ───────────────────────
reset
led 501 failure 30000
meta 501 failure 30000 tree501 "merge queue: checking #10501 on main (244e909)" "Merge of PR 10501"
redjobs 501 9501 tests/a-test.sh
drive
[ "$RC" = 0 ] && ok || bad "L1: rc $RC $(cat "$T/err.txt")"
grep -q 'repos/example-org/cromford/actions/runs/501$' "$HH/calls.txt" 2>/dev/null && ok \
  || bad "L1: no GET of actions/runs/501: $(cat "$HH/calls.txt" 2>&1)"
[ "$(ncalls 'runs/501/jobs')" -ge 1 ] && ok || bad "L1: the jobs of 501 were not read"
[ "$(hdr 501)" = "run 501 attempt 1 created $(( NOW - 30000 )) concl red tree tree501 prs 10501" ] && has 501 "fail${TAB}tests/a-test.sh${TAB}1" && has 501 "members${TAB}title" && ok \
  || bad "L1: the record of 501: $(cat "$REC/501" 2>&1)"

# ── L2: ledger 6 red, 2 recorded: after one tick all 6 have a record ─────────
reset
for i in 1 2 3 4 5 6; do
  id=$(( 600 + i )); led "$id" failure $(( 40000 - i * 1000 ))
  meta "$id" failure $(( 40000 - i * 1000 )) "tr$id" "merge queue: checking #1$id on main (244e909)" "Merge of PR 1$id"
  redjobs "$id" "9$id" tests/a-test.sh
done
led 699 success 1000; led 698 failure 1000 feature/branch      # a green row and a red row off the queue: not counted
mkdir -p "$REC"
for id in 601 602; do printf 'run %s attempt 1 created %s concl red tree tr%s prs 1%s\nmembers\ttitle\n' "$id" "$(( NOW - 40000 + (id - 600) * 1000 ))" "$id" "$id" > "$REC/$id"; done
drive
for id in 601 602 603 604 605 606; do [ -f "$REC/$id" ] || bad "L2: no record for ledger red run $id"; done
[ "$(ncalls 'runs/601/jobs')$(ncalls 'runs/602/jobs')" = 00 ] && ok || bad "L2: a recorded run was read again"
grep -qE "ci-batch-red-coverage: repo=$REPO days=7 ledger_red=6 recorded_red=6 absent=0 read=4 deferred=0$" "$CLOG" 2>/dev/null && ok \
  || bad "L2: the coverage line: '$(lastcov)'"
[ ! -e "$REC/698" ] && [ ! -e "$REC/699" ] && ok || bad "L2: a non-queue or green ledger row was read"

# ── L3/L4: a low budget stops tick 1; tick 2 drains the rest, oldest first ──
reset
for i in 1 2 3 4 5; do
  id=$(( 700 + i )); led "$id" failure $(( 50000 - i * 1000 ))
  meta "$id" failure $(( 50000 - i * 1000 )) "tr$id" "merge queue: checking #1$id on main (244e909)" "Merge of PR 1$id"
  redjobs "$id" "9$id" tests/a-test.sh
done
drive FAKE_BUDGET_LOW_AFTER=2
[ -f "$REC/701" ] && [ -f "$REC/702" ] && [ ! -f "$REC/703" ] && [ ! -f "$REC/704" ] && [ ! -f "$REC/705" ] && ok \
  || bad "L3: tick 1 records the 2 oldest: $(ls "$REC" 2>&1 | tr '\n' ' ')"
grep -q 'absent=3 read=2 deferred=3$' "$CLOG" 2>/dev/null && ok || bad "L3: the coverage line: '$(lastcov)'"
drive
[ -f "$REC/703" ] && [ -f "$REC/704" ] && [ -f "$REC/705" ] && ok || bad "L4: tick 2 records the rest: $(ls "$REC" | tr '\n' ' ')"
[ "$(ncalls 'runs/701')$(ncalls 'runs/702')" = 00 ] && ok || bad "L4: tick 2 read a run of tick 1 again: $(cat "$HH/calls.txt")"
[ "$(grep -oE 'actions/runs/70[0-9]$' "$HH/calls.txt" | paste -sd' ' -)" = "actions/runs/703 actions/runs/704 actions/runs/705" ] && ok \
  || bad "L4: oldest first: $(grep -oE 'actions/runs/70[0-9]$' "$HH/calls.txt" | paste -sd' ' -)"
grep -q 'ledger_red=5 recorded_red=5 absent=0 read=3 deferred=0$' "$CLOG" && ok || bad "L4: the coverage line: '$(lastcov)'"

# ── L5: red first inside MAX ─────────────────────────────────────────────────
reset
run 801 success 60000 trg1 "merge queue: checking #1801 on main (244e909)" "Merge of PR 1801"; greenjobs 801 9801
run 802 success 59000 trg2 "merge queue: checking #1802 on main (244e909)" "Merge of PR 1802"; greenjobs 802 9802
run 803 failure 1000 trr3 "merge queue: checking #1803 on main (244e909)" "Merge of PR 1803"; redjobs 803 9803 tests/a-test.sh
run 804 failure 900 trr4 "merge queue: checking #1804 on main (244e909)" "Merge of PR 1804"; redjobs 804 9804 tests/a-test.sh
drive JOBS_URL= CI_BATCH_RED_MAX=2
[ -f "$REC/803" ] && [ -f "$REC/804" ] && [ ! -f "$REC/801" ] && [ ! -f "$REC/802" ] && ok || bad "L5: the reds first: $(ls "$REC" 2>&1 | tr '\n' ' ')"
grep -q ' deferred=2 ' "$LOG" && ok || bad "L5: 2 greens deferred: $(tail -1 "$LOG")"

# ── L6: a truncated ledger answer is unreadable; the list path runs as before ─
reset
led 901 failure 2000
jq '.truncated = true' "$HH/fx/ci-batches.json" > "$HH/fx/x" && mv "$HH/fx/x" "$HH/fx/ci-batches.json"
meta 901 failure 2000 tr901 "merge queue: checking #1901 on main (244e909)" "Merge of PR 1901"
run 902 failure 1500 tr902 "merge queue: checking #1902 on main (244e909)" "Merge of PR 1902"; redjobs 902 9902 tests/a-test.sh
drive
grep -q 'ledger_red=unreadable recorded_red=1 absent=- read=1 deferred=0$' "$CLOG" 2>/dev/null && ok || bad "L6: the coverage line: '$(lastcov)'"
[ -f "$REC/902" ] && [ ! -f "$REC/901" ] && [ "$(ncalls 'actions/runs/901')" = 0 ] && ok || bad "L6: the list path: $(ls "$REC" 2>&1)"

# ── L7: a metadata GET that fails: strikes, then an unread record ────────────
reset
led 1001 failure 3000        # no fx/run.1001.json: the GET fails
for k in 1 2; do
  drive
  [ "$(cat "$REC/1001.strikes" 2>/dev/null | awk '{print $2}')" = "$k" ] && [ ! -f "$REC/1001" ] && ok || bad "L7: strike $k: $(cat "$REC/1001.strikes" 2>&1)"
done
drive
[ "$(hdr 1001)" = "run 1001 attempt 1 created $(( NOW - 3000 )) concl red tree - prs - unread" ] && [ ! -f "$REC/1001.strikes" ] && ok \
  || bad "L7: the third strike writes an unread record: '$(hdr 1001)'"
drive
[ "$(ncalls 'actions/runs/1001')" = 0 ] && grep -q 'ledger_red=1 recorded_red=1 absent=0 read=0' "$CLOG" && ok || bad "L7: an unread record is not read again: '$(lastcov)'"

# ── L8: the coverage line format; a dry run prints it and writes no log ──────
reset
led 1101 failure 3000
meta 1101 failure 3000 tr1101 "merge queue: checking #2101 on main (244e909)" "Merge of PR 2101"; redjobs 1101 91101 tests/a-test.sh
drive; drive
[ "$(grep -c . "$CLOG" 2>/dev/null)" = 2 ] && ok || bad "L8: one coverage line a tick: $(cat "$CLOG" 2>&1)"
grep -qE '^[0-9]{4}-[0-9]{2}-[0-9]{2} [0-9:]{8}Z ci-batch-red-coverage: repo=[^ ]+ days=[0-9]+ ledger_red=([0-9]+|unreadable|not-configured) recorded_red=[0-9]+ absent=([0-9]+|-) read=[0-9]+ deferred=[0-9]+$' "$CLOG" \
  && [ "$(grep -c 'ci-batch-red-coverage' "$LOG")" = 0 ] && ok || bad "L8: the format, in its own log: $(cat "$CLOG")"
reset
led 1102 failure 3000
meta 1102 failure 3000 tr1102 "merge queue: checking #2102 on main (244e909)" "Merge of PR 2102"; redjobs 1102 91102 tests/a-test.sh
drive -- --dry-run
grep -qx "ci-batch-red-coverage: repo=$REPO days=7 ledger_red=1 recorded_red=1 absent=0 read=1 deferred=0" "$T/out.txt" && [ ! -e "$CLOG" ] && [ ! -e "$REC/1102" ] && ok \
  || bad "L8: dry run: $(cat "$T/out.txt")"

# ── L9: no JOBS_URL: not-configured, 0 worker calls ─────────────────────────
reset
led 1201 failure 3000
drive JOBS_URL=
grep -q 'ledger_red=not-configured recorded_red=0 absent=- read=0 deferred=0$' "$CLOG" 2>/dev/null && [ ! -s "$HH/jobs-calls.txt" ] && ok \
  || bad "L9: '$(lastcov)' worker calls: $(cat "$HH/jobs-calls.txt" 2>&1)"

# ── --causes fixtures (BH-9410 shapes) ───────────────────────────────────────
recw() { # recw <id> <created> <prs> — a red record; body lines on stdin
  mkdir -p "$REC"; { echo "run $1 attempt 1 created $2 concl red tree t$1 prs $3"; cat; } > "$REC/$1"
}
F() { printf 'fail\t%s\t1\n' "$1"; }
C0=$(( NOW - 3600 ))

# ── I1-I3: the inputs line ──────────────────────────────────────────────────
reset
HW=1111111111111111111111111111111111111111
mkdir -p "$HH/state/merge-conductor/eject-cause" "$HH/state/selection-gate"
: > "$HH/state/merge-conductor/eject-cause/example-org_cromford_1"; : > "$HH/state/merge-conductor/eject-cause/example-org_cromford_2"
d="$HH/builds/cromford-BH-2-202612010000"; mkdir -p "$d"; printf 'head: %s\nrc: 0\n' "$HW" > "$d/gate.txt"
printf 'aaa\ttests/a-test.sh\tred\nbbb\ttests/b-test.sh\tgreen\n' > "$HH/state/selection-gate/prime.tsv"
led 3001 failure 1000; led 3002 failure 900; led 3003 success 800; led 3004 failure 700 feature/x
F tests/a-test.sh | recw 2201 "$C0" -
drive -- --causes
[ "$(sed -n 2p "$T/out.txt")" = "ci-batch-red-causes-inputs: ledger_red=2 eject_files=2 gate_files=1 baseline_shas=0 prime_red=1 fastlint_lines=0 wrappers=0" ] && ok \
  || bad "I1: the inputs line: '$(sed -n 2p "$T/out.txt")'"
reset
drive JOBS_URL= -- --causes
[ "$RC" = 0 ] && [ "$(sed -n 2p "$T/out.txt")" = "ci-batch-red-causes-inputs: ledger_red=- eject_files=0 gate_files=0 baseline_shas=0 prime_red=0 fastlint_lines=0 wrappers=0" ] && ok \
  || bad "I2: an empty harness: '$(sed -n 2p "$T/out.txt")'"
reset; F tests/a-test.sh | recw 2101 "$C0" 100
snap() { (cd "$HH" && find state logs -print0 2>/dev/null | LC_ALL=C sort -z | xargs -0 -r stat -c '%n %s %Y'; \
          find state logs -type f -print0 2>/dev/null | LC_ALL=C sort -z | xargs -0 -r md5sum); }
snap > "$T/snap1"; drive -- --causes; snap > "$T/snap2"
[ "$RC" = 0 ] && cmp -s "$T/snap1" "$T/snap2" && ok || bad "I3: --causes rc $RC or changed state/logs: $(diff "$T/snap1" "$T/snap2")"

# ── DD: the drain doctor reads a record with a members line the same way ────
mkdir -p "$T/dd1" "$T/dd2"
printf 'run 1 attempt 1 created %s concl red tree t prs 5\nfail\ttests/a-test.sh\t1\n' "$C0" > "$T/dd1/1"
printf 'run 1 attempt 1 created %s concl red tree t prs 5\nmembers\ttitle\nfail\ttests/a-test.sh\t1\n' "$C0" > "$T/dd2/1"
dd() { ( . "$REPO_DIR/bin/lib/drain-doctor-mainred.sh" && ddm_suites "" 0 "" "$REPO" "$1" 0 ) 2>&1; }
[ "$(dd "$T/dd1")" = "$(dd "$T/dd2")" ] && [ -n "$(dd "$T/dd2")" ] && ok || bad "DD: ddm_suites differs: '$(dd "$T/dd1")' vs '$(dd "$T/dd2")'"

# ── N1, N3 ──────────────────────────────────────────────────────────────────
[ ! -e "$T/model-called" ] && ok || bad "N1: a model stub was called: $(cat "$T/model-called")"
[ ! -e "$T/gh-unknown.txt" ] && ok || bad "N3: gh was asked for an unknown path: $(cat "$T/gh-unknown.txt")"

echo "ci-batch-red-report-bh11255: $PASS passed, $FAIL failed"
[ "$FAIL" = 0 ]
