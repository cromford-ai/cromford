#!/bin/bash
# tests/red-twice-report.bh-9425-test.sh — bin/red-twice-report.sh (BH-9425)
# driven whole against a scratch harness. The GitHub reads go through the REAL
# bin/lib/gh-ci-read.sh seam into a fake `gh` on PATH that serves the fixture
# map below, appends each argv to gh-calls.log, and answers rc 97 (logged) on
# any call outside the map. curl and wget are stubs that log and exit 97. The
# flake ledger is a stub bin/jobs-client.sh. Time is pinned with RED_TWICE_NOW.
#
# THE FIXTURE (merge-conductor.log + .log.1, 5 events, 4 decoys):
#   D 10-21 project-6#104  unit / src/a.test.ts > adds; main failed unit 121 min
#                          before (outside the 120 min window)        -> real
#   C 10-22 project-6#103  unit / queue > drains under load (ledger)  -> flaky
#   B 10-23 project-6#102  e2e; the same tree passed on a queue branch -> flaky
#   A 10-24 project-6#101  unit / src/a.test.ts > adds; main failed
#                          `Unit` 40 min before                        -> main-red
#   E 10-25 project-12#7       build, a log with no test line; main (trunk)
#                          failed `lint`, not `build`                  -> real
#
# WHAT IT PINS (plan "Acceptance tests", report cases 1-9):
#   R1 rows and marks   R2 groups   R3 first failing test   R4 --repo
#   R5 records, one daily line, a 500 is unread and re-read, cached = 0 calls
#   R6 the request cap  R7 retention (pruned= in the daily line)
#   R8 budget low       R9 no call left the stub; no raw gh call in the script
#   U  usage errors (rc 2)
#
# Run: HARNESS_TEST_SANDBOX=1 bash tests/red-twice-report.bh-9425-test.sh
set -uo pipefail
. "$(dirname "$0")/lib/scratch.sh" || exit 1
. "$(dirname "$0")/lib/day-boundary.sh" || exit 1
# The suite runs in well under 5 minutes; keep it inside one UTC day.
clear_boundary 86400 300 || exit 1
DIR=$(cd "$(dirname "$0")/.." && pwd)
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); }
bad() { FAIL=$((FAIL+1)); echo "FAIL: red-twice-report: $1"; }
command -v jq >/dev/null || { echo "jq missing — skipping"; exit 0; }
[ -f "$DIR/bin/red-twice-report.sh" ] || { bad "bin/red-twice-report.sh is missing"; echo "red-twice-report: $PASS passed, $FAIL failed"; exit 1; }
TAB=$(printf '\t')
NOW=$(date -u -d '2026-10-26 08:00:00' +%s)
MK=example-org/project-6; BT=example-org/project-12

HH="$T/h"; FX="$T/fx"
mkdir -p "$HH/bin/lib" "$HH/logs" "$HH/state" "$HH/flags" "$HH/env" "$FX" "$T/path"
: > "$HH/env/global.env"
# Stubs first: scratch_install_closure never clobbers a file already there.
cat > "$HH/bin/lib/lane-gate.sh" <<'SH'
lane_gate_or_exit() { :; }
lane_env_apply() { :; }
lane_knob() { printf '%s' "${!2:-}"; }
SH
cat > "$HH/bin/lib/gh-budget.sh" <<'SH'
gh_budget_low() { return "${FAKE_BUDGET_LOW:-1}"; }
SH
cat > "$HH/bin/jobs-client.sh" <<'SH'
metric_flakes_list() { cat "${FLAKE_LEDGER:-/dev/null}" 2>/dev/null; }
SH
scratch_install_closure bin/red-twice-report.sh "$HH" >/dev/null \
  || { bad "cannot install the lane closure (bin/red-twice-report.sh)"; echo "red-twice-report: $PASS passed, $FAIL failed"; exit 1; }
[ -f "$HH/bin/lib/red-twice-cause.sh" ] && ok || bad "the closure must carry bin/lib/red-twice-cause.sh"
[ -f "$HH/bin/lib/gh-ci-read.sh" ] && ok || bad "the closure must carry the real bin/lib/gh-ci-read.sh seam"

# ---- the fake gh: a fixture map, rc 97 off the map --------------------------
cat > "$T/path/gh" <<'SH'
#!/bin/bash
echo "$*" >> "$GHLOG"
[ "$1" = api ] || { echo "97 $*" >> "$GHLOG"; echo "97 $*" >> "$GH97"; exit 97; }
p="$2"; base="${p%%\?*}"; q=""; case "$p" in *\?*) q="${p#*\?}" ;; esac
f=""
case "$base" in
  repos/*/*/commits/*) s="${base#repos/}"; s="${s%%/commits/*}"; f="$FX/commit.${s//\//_}.${base##*/}.json" ;;
  repos/*/*/actions/runs) f="$FX/runs.${q#head_sha=}"; f="${f%%&*}.json" ;;
  repos/*/*/actions/runs/*/jobs) id="${base#*/actions/runs/}"; id="${id%/jobs}"
    [ -e "$FX/fail.jobs.$id" ] && exit 1
    f="$FX/jobs.$id.json" ;;
  repos/*/*/actions/jobs/*/logs) id="${base#*/actions/jobs/}"; f="$FX/log.${id%/logs}.txt" ;;
  repos/*/*/actions/workflows/*/runs) s="${base#repos/}"; s="${s%%/actions/*}"; wf="${base#*/workflows/}"; wf="${wf%/runs}"
    case "$q" in
      branch=*) b="${q#branch=}"; f="$FX/main.${s//\//_}.$wf.${b%%&*}.json" ;;
      *) f="$FX/all.${s//\//_}.$wf.json" ;;
    esac ;;
  repos/*/*) s="${base#repos/}"; f="$FX/repo.${s//\//_}.json" ;;
esac
[ -n "$f" ] && [ -r "$f" ] || { echo "97 $*" >> "$GHLOG"; echo "97 $*" >> "$GH97"; exit 97; }
cat "$f"
SH
printf '#!/bin/bash\necho "97 curl $*" >> "$GH97"\nexit 97\n' > "$T/path/curl"
printf '#!/bin/bash\necho "97 wget $*" >> "$GH97"\nexit 97\n' > "$T/path/wget"
chmod +x "$T/path/gh" "$T/path/curl" "$T/path/wget"

sha() { printf '%s%s' "$1" "$(printf '0%.0s' $(seq 32))"; }
HA=$(sha aaaaaaaa); HB=$(sha bbbbbbbb); HC=$(sha cccccccc); HD=$(sha dddddddd); HE=$(sha eeeeeeee)
commit() { jq -nc --arg s "$2" --arg t "$3" '{sha: $s, commit: {tree: {sha: $t}}}' > "$FX/commit.${1//\//_}.${2:0:8}.json"; }
# fruns <sha> <id>|<wf-id>|<name>|<conclusion>|<created>|<tree> ...
fruns() {
  local s="$1"; shift
  printf '%s\n' "$@" | jq -Rnc '[inputs | split("|") | {id: (.[0]|tonumber), workflow_id: (.[1]|tonumber), name: .[2],
    conclusion: .[3], status: "completed", created_at: .[4], head_branch: "x", head_commit: {tree_id: .[5]}}] | {workflow_runs: .}' > "$FX/runs.$s.json"
}
# wruns <file> <id>|<conclusion>|<created>|<tree>|<branch> ...
wruns() {
  local f="$1"; shift
  printf '%s\n' "$@" | jq -Rnc '[inputs | select(length > 0) | split("|") | {id: (.[0]|tonumber), conclusion: .[1], status: "completed",
    created_at: .[2], head_commit: {tree_id: .[3]}, head_branch: .[4]}] | {workflow_runs: .}' > "$FX/$f"
}
# fjobs <run-id> <job-id>|<name>|<conclusion>|<failed step or ->
fjobs() {
  local r="$1"; shift
  printf '%s\n' "$@" | jq -Rnc '[inputs | split("|") | {id: (.[0]|tonumber), name: .[1], conclusion: .[2],
    steps: [{name: "Set up job", conclusion: "success"}, {name: .[3], conclusion: (if .[3] == "-" then "success" else "failure" end)}]}] | {jobs: .}' > "$FX/jobs.$r.json"
}
vlog() { printf '2026-10-20T10:00:00.0000000Z  \xc3\x97 %s 3ms\n' "$2" > "$FX/log.$1.txt"; }

jq -nc '{default_branch: "main"}'  > "$FX/repo.example-org_project-6.json"
jq -nc '{default_branch: "trunk"}' > "$FX/repo.example-org_project-12.json"
# A: main failed `Unit` (case fold) 40 min before.
commit $MK "$HA" tree-a; fruns "$HA" "1001|11|CI|failure|2026-10-24T09:30:00Z|tree-a"
fjobs 1001 "5001|unit|failure|Run tests"; vlog 5001 'src/a.test.ts > adds'
# B: the same tree passed on a merge-queue branch (run 3002); 3003 same tree
# but cancelled, 3004 another tree that passed, 1002 is the PR's own run.
# D's tree has only near misses in the same-tree list: its OWN run 1004
# (listed success there) and 3005, cancelled. Neither makes it flaky.
commit $MK "$HB" tree-b; fruns "$HB" "1002|11|CI|failure|2026-10-23T09:30:00Z|tree-b"
fjobs 1002 "5002|e2e|failure|Run e2e"; vlog 5002 'checkout > pays'
# C: the failing test is a known flake in the ledger.
commit $MK "$HC" tree-c; fruns "$HC" "1003|11|CI|failure|2026-10-22T09:30:00Z|tree-c"
fjobs 1003 "5003|unit|failure|Run tests"; vlog 5003 'queue > drains under load'
# D: main failed unit at 07:59, 121 min before (window 120).
commit $MK "$HD" tree-d; fruns "$HD" "1004|11|CI|failure|2026-10-21T09:30:00Z|tree-d" "1104|12|Lint|success|2026-10-21T09:30:00Z|tree-d"
fjobs 1004 "5004|unit|failure|Run tests"; vlog 5004 'src/a.test.ts > adds'
# E (project-12): main is `trunk`, it failed `lint`, the PR failed `build`.
commit $BT "$HE" tree-e; fruns "$HE" "1005|21|Build|failure|2026-10-25T09:30:00Z|tree-e"
fjobs 1005 "5005|build|failure|Compile"; printf '2026-10-25T09:31:00Z error: tsc exited 2\n' > "$FX/log.5005.txt"

wruns main.example-org_project-6.11.main.json \
  "2001|failure|2026-10-24T09:20:00Z|tree-m1|main" \
  "2004|failure|2026-10-21T07:59:00Z|tree-m4|main" \
  "2005|success|2026-10-23T09:00:00Z|tree-m5|main"
fjobs 2001 "6001|Unit|failure|Run tests"; fjobs 2004 "6004|unit|failure|Run tests"
wruns all.example-org_project-6.11.json \
  "1002|failure|2026-10-23T09:30:00Z|tree-b|ticket/x" \
  "3002|success|2026-10-23T11:00:00Z|tree-b|mergify/merge-queue/main/1" \
  "3003|cancelled|2026-10-23T11:10:00Z|tree-b|main" \
  "3004|success|2026-10-21T11:00:00Z|tree-z|main" \
  "1004|success|2026-10-21T09:30:00Z|tree-d|ticket/d" \
  "3005|cancelled|2026-10-21T12:00:00Z|tree-d|main"
wruns main.example-org_project-12.21.trunk.json "2105|failure|2026-10-25T09:00:00Z|tree-t|trunk"
fjobs 2105 "6105|lint|failure|Lint"
wruns all.example-org_project-12.21.json "1005|failure|2026-10-25T09:30:00Z|tree-e|ticket/e"

# The flake ledger: `queue > drains under load` flaked on 3 heads.
LEDGER="$T/ledger.tsv"; : > "$LEDGER"
for h in h1 h2 h3; do printf '9999-12-31\t%s\tci.yml\tqueue > drains under load\t%s\tflake\n' "$MK" "$h" >> "$LEDGER"; done

tl() { # tl <stamp> <slug#n> <prev> <head8> <reason>
  printf '%s %s %s -> RED_TWICE head=%s reviewed=%s merge=CLEAN reason=%s\n' "$1" "$2" "$3" "$4" "$4" "$5"
}
R1='red-twice: still red on %s after its failed jobs were re-run once'
{ tl "2026-10-21 10:00:00Z" "$MK#104" WAIT_CI dddddddd "$(printf "$R1" dddddddd); failing required checks: unit"
  tl "2026-10-22 10:00:00Z" "$MK#103" WAIT_CI cccccccc "$(printf "$R1" cccccccc)"
  echo "2026-10-22 11:00:00Z $MK#105 BLOCKED_HUMAN re-reasoned: WAIT_CI -> RED_TWICE head=99999999"
  tl "2026-10-23 10:00:00Z" "$MK#102" WAIT_CI bbbbbbbb "$(printf "$R1" bbbbbbbb)"
  echo "2026-10-23 12:00:00Z $MK#106 RED_TWICE -> WAIT_CI head=88888888 reviewed=88888888 merge=CLEAN reason=was -> RED_TWICE head=88888888"
  tl "2026-10-24 10:00:00Z" "$MK#101" WAIT_CI aaaaaaaa "$(printf "$R1" aaaaaaaa)"
  tl "2026-10-24 12:00:00Z" "$MK#104" BLOCKED_AGENT dddddddd "$(printf "$R1" dddddddd)"
} > "$T/log.0"
{ tl "2026-10-10 10:00:00Z" "$MK#90" WAIT_CI 77777777 "$(printf "$R1" 77777777)"
  tl "2026-10-25 10:00:00Z" "$BT#7" WAIT_CI eeeeeeee "red-twice: red on consecutive heads 11111111 and eeeeeeee; failing checks: build"
} > "$T/log.1"

reset() {
  scratch_rm "$HH/state/red-twice"; rm -f "$HH/logs/"*.log "$HH/logs/"*.log.* "$FX"/fail.* "$T/gh-calls.log"
  cp "$T/log.0" "$HH/logs/merge-conductor.log"; cp "$T/log.1" "$HH/logs/merge-conductor.log.1"
  : > "$T/gh-calls.log"
}
rep() { # rep [env=val ...] -- [args]
  local envs=()
  while [ $# -gt 0 ] && [ "$1" != -- ]; do envs+=("$1"); shift; done
  [ "${1:-}" = -- ] && shift
  env -u GH_TOKEN -u GITHUB_TOKEN -u JOBS_URL PATH="$T/path:$PATH" HARNESS="$HH" FX="$FX" GHLOG="$T/gh-calls.log" GH97="$T/gh97.log" \
    FLAKE_LEDGER="$LEDGER" HARNESS_TEST_SANDBOX=1 RED_TWICE_NOW="$NOW" "${envs[@]}" bash "$HH/bin/red-twice-report.sh" "$@" 2>"$T/err"
}
ev() { grep "^event${TAB}" <<<"$OUT" | awk -F'\t' -v k="$1" '$3==k'; }
mark_of() { ev "$1" | cut -f10; }
calls() { if [ -f "$T/gh-calls.log" ]; then grep -c . "$T/gh-calls.log"; else echo 0; fi; }

# ---- R1-R3 a dry run over the whole window ---------------------------------
reset
OUT=$(rep -- --last 7d --dry-run); rc=$?
[ "$rc" = 0 ] && ok || bad "R1 rc 0 on a dry run, got $rc (stderr: $(head -3 "$T/err"))"
[ "$(grep -c "^event${TAB}" <<<"$OUT")" = 5 ] && ok || bad "R1 5 event rows, got: $(grep "^event" <<<"$OUT")"
[ "$(mark_of "$MK#101")" = main-red ] && ok || bad "R1 A is main-red, got '$(ev "$MK#101")'"
[ "$(mark_of "$MK#102")" = flaky ]    && ok || bad "R1 B is flaky (same tree), got '$(ev "$MK#102")'"
[ "$(mark_of "$MK#103")" = flaky ]    && ok || bad "R1 C is flaky (ledger), got '$(ev "$MK#103")'"
[ "$(mark_of "$MK#104")" = real ]     && ok || bad "R1 D is real (main red outside the window), got '$(ev "$MK#104")'"
[ "$(mark_of "$BT#7")" = real ]       && ok || bad "R1 E is real (main failed another job), got '$(ev "$BT#7")'"
ev "$MK#102" | cut -f11 | grep -q 'same_tree_run=3002' && ok || bad "R1 B's evidence names run 3002, got '$(ev "$MK#102" | cut -f11)'"
ev "$MK#101" | cut -f11 | grep -q 'main_run=2001' && ok || bad "R1 A's evidence names main run 2001"
[ "$(ev "$MK#104" | cut -f5)" = unit ] && ok || bad "R1 D's required checks from the BH-9210 reason, got '$(ev "$MK#104" | cut -f5)'"
[ "$(ev "$MK#104" | cut -f2)" = "2026-10-21 10:00:00Z" ] && ok || bad "R1 two lines of one head are one event, at the first stamp"
[ "$(ev "$MK#102" | cut -f6,7,8)" = "CI${TAB}e2e${TAB}Run e2e" ] && ok || bad "R1 workflow, job, step of B, got '$(ev "$MK#102" | cut -f6,7,8)'"
grep -q "$MK#90\|$MK#105\|$MK#106" <<<"$OUT" && bad "R1 decoys and old lines are not events" || ok
G1=$(grep "^group${TAB}" <<<"$OUT" | head -1)
[ "$G1" = "group${TAB}2${TAB}mixed${TAB}$MK | CI | unit | Run tests | src/a.test.ts > adds${TAB}#104,#101" ] \
  && ok || bad "R2 first group is D+A (oldest first) with count 2, a tie is 'mixed', got '$G1'"
[ "$(grep -c "^group${TAB}" <<<"$OUT")" = 4 ] && ok || bad "R2 4 groups, got $(grep -c "^group" <<<"$OUT")"
[ "$(ev "$MK#104" | cut -f9)" = 'src/a.test.ts > adds' ] && ok || bad "R3 D's first failing test, got '$(ev "$MK#104" | cut -f9)'"
[ "$(ev "$BT#7" | cut -f9)" = '-' ] && ok || bad "R3 a log with no test line is '-', got '$(ev "$BT#7" | cut -f9)'"
grep -qF "totals${TAB}$MK${TAB}events=4 main-red=1 flaky=2 real=1 unread=0" <<<"$OUT" && ok || bad "R1 project-6 totals, got '$(grep "^totals" <<<"$OUT")'"
[ ! -d "$HH/state/red-twice/events" ] || [ -z "$(ls -A "$HH/state/red-twice/events")" ] && ok || bad "R1 a dry run writes no record"
[ ! -s "$HH/logs/red-twice.log" ] && ok || bad "R1 a dry run writes no daily line"

# ---- R4 --repo -------------------------------------------------------------
reset
OUT=$(rep -- --repo "$BT" --dry-run)
[ "$(grep -c "^event${TAB}" <<<"$OUT")" = 1 ] && [ -n "$(ev "$BT#7")" ] && ok || bad "R4 --repo $BT prints 1 row, got: $(grep "^event" <<<"$OUT")"
grep -q project-6 "$T/gh-calls.log" && bad "R4 --repo reads no other repo" || ok

# ---- R5 records, the daily line, a 500 read --------------------------------
reset; touch "$FX/fail.jobs.1005"
OUT=$(rep --)
[ "$(ls "$HH/state/red-twice/events/"*.tsv 2>/dev/null | wc -l)" = 4 ] && ok || bad "R5 4 records, got: $(ls "$HH/state/red-twice/events/" 2>/dev/null)"
[ "$(mark_of "$BT#7")" = "unread (jobs)" ] && ok || bad "R5 a 500 jobs read is 'unread (jobs)', never real; got '$(ev "$BT#7")'"
[ -e "$HH/state/red-twice/events/example-org_project-12-7-eeeeeeee.tsv" ] && bad "R5 an unread event writes no record" || ok
[ "$(grep -c . "$HH/logs/red-twice.log" 2>/dev/null)" = 1 ] && ok || bad "R5 one daily line, got: $(cat "$HH/logs/red-twice.log" 2>/dev/null)"
grep -q '^2026-10-26 days=7 events=5 main-red=1 flaky=2 real=1 unread=1 top=.* pruned=0$' "$HH/logs/red-twice.log" && ok || bad "R5 the daily line, got '$(cat "$HH/logs/red-twice.log" 2>/dev/null)'"
N1=$(calls); REC1=$(cat "$HH/state/red-twice/events/example-org_project-6-101-aaaaaaaa.tsv" 2>/dev/null)
[ "$(cut -f11 <<<"$REC1")" = main-red ] && ok || bad "R5 the record holds the mark, got '$REC1'"
G_FIRST=$(grep "^group" <<<"$OUT")
OUT=$(rep --)
[ "$(grep -c . "$HH/logs/red-twice.log")" = 1 ] && ok || bad "R5 a second run the same day writes no second daily line"
NEW=$(tail -n +"$(( N1 + 1 ))" "$T/gh-calls.log")
[ -n "$NEW" ] && ! grep -qv project-12 <<<"$NEW" && ok || bad "R5 the second run reads only the unread event, new calls: $NEW"
[ "$(grep "^group" <<<"$OUT")" = "$G_FIRST" ] && ok || bad "R5 records give the same groups on a second run"
rm -f "$FX/fail.jobs.1005"; : > "$T/gh-calls.log"
OUT=$(rep --)
[ "$(mark_of "$BT#7")" = real ] && ok || bad "R5 the unread event is read on a later run, got '$(ev "$BT#7")'"
grep -q project-6 "$T/gh-calls.log" && bad "R5 cached records cost 0 requests: $(grep project-6 "$T/gh-calls.log" | head -2)" || ok

# ---- R6 the request cap ----------------------------------------------------
reset
OUT=$(rep RED_TWICE_MAX_REQ=3 -- --dry-run)
[ "$(mark_of "$MK#104")" = real ] && ok || bad "R6 the first event is read, got '$(ev "$MK#104")'"
[ "$(grep -c "^event${TAB}.*${TAB}unread (request cap)${TAB}" <<<"$OUT")" = 4 ] && ok || bad "R6 4 events are 'unread (request cap)', got: $(grep "^event" <<<"$OUT" | cut -f3,10)"
grep -q '/commits/cccccccc' "$T/gh-calls.log" && bad "R6 no read for an event past the cap" || ok

# ---- R7 retention ----------------------------------------------------------
reset; mkdir -p "$HH/state/red-twice/events"
echo old > "$HH/state/red-twice/events/example-org_x-1-00000000.tsv"; touch -d "@$(( NOW - 31 * 86400 ))" "$HH/state/red-twice/events/example-org_x-1-00000000.tsv"
echo young > "$HH/state/red-twice/events/example-org_x-2-00000000.tsv"; touch -d "@$(( NOW - 29 * 86400 ))" "$HH/state/red-twice/events/example-org_x-2-00000000.tsv"
rep -- >/dev/null
[ ! -e "$HH/state/red-twice/events/example-org_x-1-00000000.tsv" ] && ok || bad "R7 a record over RED_TWICE_KEEP_DAYS (30) is deleted"
[ -e "$HH/state/red-twice/events/example-org_x-2-00000000.tsv" ] && ok || bad "R7 a 29-day record stays"
grep -q ' pruned=1$' "$HH/logs/red-twice.log" && ok || bad "R7 pruned=1 in the daily line, got '$(cat "$HH/logs/red-twice.log" 2>/dev/null)'"
grep -q 'pruned=1' "$HH/logs/red-twice-report.log" && ok || bad "R7 pruned=1 in the run line, got '$(cat "$HH/logs/red-twice-report.log" 2>/dev/null)'"

# ---- R8 budget low ---------------------------------------------------------
reset
OUT=$(rep FAKE_BUDGET_LOW=0 --); rc=$?
[ "$rc" = 0 ] && ok || bad "R8 rc 0 when the budget is low"
[ "$(calls)" = 0 ] && ok || bad "R8 0 gh calls when the budget is low, got: $(cat "$T/gh-calls.log")"
grep -q 'skipped=budget' "$HH/logs/red-twice-report.log" && ok || bad "R8 skipped=budget in the run line"
[ ! -s "$HH/logs/red-twice.log" ] && ok || bad "R8 no daily line when nothing was read"

# ---- U usage ---------------------------------------------------------------
for a in "--last 0d" "--last abc" "--last 7" "--repo" "--bogus"; do
  # shellcheck disable=SC2086
  rep -- $a >/dev/null; rc=$?
  [ "$rc" = 2 ] && ok || bad "U '$a' is rc 2, got $rc"
done

# ---- R9 nothing left the stub ----------------------------------------------
# gh97.log is never reset: it holds every off-map gh, curl or wget call of the whole suite.
[ ! -s "$T/gh97.log" ] && ok || bad "R9 a call left the fixture map: $(head -3 "$T/gh97.log")"
# Every GitHub read goes through gh_ci_api (the cached read path, BH-9425 scope
# 1): no raw `gh` at command position in the script, comments stripped.
RAW=$(sed -E 's/(^|[[:space:]])#.*$//' "$DIR/bin/red-twice-report.sh" | grep -nE '(^|[;&|({]|\$\(|then|do|else)[[:space:]]*gh[[:space:]]+(api|run|pr|issue|repo|workflow)([[:space:]]|$)')
[ -z "$RAW" ] && ok || bad "R9 bin/red-twice-report.sh holds a raw gh call: $RAW"

echo "red-twice-report: $PASS passed, $FAIL failed"
[ "$FAIL" = 0 ]
