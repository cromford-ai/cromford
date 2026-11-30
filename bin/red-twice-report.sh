#!/bin/bash
# bin/red-twice-report.sh — why do PRs go RED_TWICE? One row per RED_TWICE
# transition in logs/merge-conductor.log, its cause mark, the causes grouped,
# and one summary line a day in logs/red-twice.log (BH-9425).
#
# usage: red-twice-report.sh [--last <N>d] [--repo <owner/repo>] [--dry-run]
#   --last <N>d   the window, 1..90 days (default RED_TWICE_DAYS, 7)
#   --repo <slug> only the events of this repo
#   --dry-run     read GitHub and print; write no record, no log line, no prune
#
# PER RUN, each step a stop when it fails; rc 0 on every path, rc 2 on a usage
# error:
#   1. flags/lane-off-red-twice-report (the lane gate) stops the run. When
#      gh_budget_low says the bucket is low: one run line `skipped=budget`, no
#      gh call.
#   2. logs/merge-conductor.log and every uncompressed merge-conductor.log.<n>
#      beside it, parsed by rtc_parse_line (bin/lib/red-twice-cause.sh). Kept:
#      lines inside the window and --repo. One event per <slug>#<pr> <head8>, at
#      its first stamp, oldest first.
#   3. Per event: state/red-twice/events/<slug_>-<pr>-<head8>.tsv when it exists
#      (0 requests). Else the GitHub reads below, each through gh_ci_api
#      (bin/lib/gh-ci-read.sh, the cached read path) and each counted. An event
#      starts only while the run has made fewer than RED_TWICE_MAX_REQ requests;
#      a started event finishes its reads (at most 5 + 2 x RED_TWICE_RUNS_MAX). The
#      events after the cap print `unread (request cap)` and are read on a later
#      run.
#        commits/<head8>                  the full sha and the tree
#        actions/runs?head_sha=<sha>      the failed runs (failure, timed_out,
#                                         startup_failure)
#        actions/runs/<id>/jobs           up to RED_TWICE_RUNS_MAX failed runs,
#                                         until one has a failed job: the
#                                         workflow, the job, its failed step
#        actions/jobs/<id>/logs           cut at RED_TWICE_LOG_MAX_BYTES; the
#                                         failing tests (flaky_parse_tests), the
#                                         first one is the `test` column, `-`
#                                         when none (a 410 log is `-` too)
#        repos/<slug>                     the default branch, once per repo
#        actions/workflows/<wf>/runs?branch=<default>
#                                         main's runs of that workflow inside
#                                         +-RED_TWICE_MAIN_WINDOW_MIN of the
#                                         event (filtered here on created_at
#                                         too); the jobs of at most
#                                         RED_TWICE_RUNS_MAX failed ones. Memo
#                                         per (repo, workflow, hour).
#        actions/workflows/<wf>/runs?created=<+-RED_TWICE_TREE_WINDOW_H>
#                                         any branch: a run of the same tree,
#                                         not the PR's own run, that succeeded.
#                                         Memo per (repo, workflow, day). Read
#                                         only when the cause is not yet known.
#      main_failed_same_job = a failed main job with the same rtc_norm name.
#      all_failing_tests_known_flake = flaky_all_known on the log's tests (the
#      ci_flakes ledger, 0 GitHub requests). mark = rtc_mark of the three.
#      A read that fails writes NO record and prints `unread (<what>)`; it is
#      read again on the next run. A failed read is never `real`.
#   4. stdout: one `event` row per event, then the `group` rows (key
#      slug | workflow | job | step | test, unread events left out) by count
#      desc, then one `totals` row per repo. Group mark = the majority mark, a
#      tie is `mixed`.
#   5. Not --dry-run: records with an mtime over RED_TWICE_KEEP_DAYS days before
#      now are deleted (they are a copy of GitHub data).
#   6. Not --dry-run, no --repo, no --last: ONE line a UTC day in
#      logs/red-twice.log:
#        <date> days=<N> events=<n> main-red=<n> flaky=<n> real=<n> unread=<n> top=<g>;<g> pruned=<n>
#      A date that already has its line gets nothing (two runs, one line).
#      Every run, not --dry-run, also writes one run line in
#      logs/red-twice-report.log with read=, cached=, requests=, pruned=.
#
# stdout rows (TAB separated):
#   event  <stamp> <slug>#<pr> <head8> <reqchecks> <workflow> <job> <step> <test> <mark> <evidence>
#   group  <count> <mark> <slug> | <workflow> | <job> | <step> | <test> <#pr,#pr>
#   totals <slug> events=<n> main-red=<n> flaky=<n> real=<n> unread=<n>
# Record, one TSV row: stamp slug pr head8 sha reqchecks workflow job step test mark evidence
#
# KNOBS (lane red-twice-report, catalog/lanes.d/red-twice-report.json; a
# settings row, then env, then the default here; out of range = the default):
#   RED_TWICE_DAYS 7 (1..30)  RED_TWICE_MAX_REQ 300 (1..5000)
#   RED_TWICE_RUNS_MAX 3 (1..10)  RED_TWICE_LOG_MAX_BYTES 2000000 (10000..20000000)
#   RED_TWICE_MAIN_WINDOW_MIN 120 (10..720)  RED_TWICE_KEEP_DAYS 30 (7..365)
#   RED_TWICE_TREE_WINDOW_H 24 (1..168)
# Kill switch: bin/harness-ctl.sh off red-twice-report (flags/lane-off-red-twice-report)
# Doc: docs/RED-TWICE.md. Test: tests/red-twice-report.bh-9425-test.sh
set -uo pipefail
DRY=""; LAST_ARG=""; REPO_ARG=""
usage() { echo "usage: red-twice-report.sh [--last <N>d] [--repo <owner/repo>] [--dry-run]" >&2; exit 2; }
while [ $# -gt 0 ]; do
  case "$1" in
    --last) [ $# -ge 2 ] || usage; LAST_ARG="$2"; shift ;;
    --repo) [ $# -ge 2 ] || usage; REPO_ARG="$2"; shift ;;
    --dry-run) DRY=1 ;;
    -h|--help) sed -n '2,80p' "$0"; exit 0 ;;
    *) usage ;;
  esac
  shift
done
if [ -n "$LAST_ARG" ]; then
  case "$LAST_ARG" in [1-9]d|[1-9][0-9]d) ;; *) usage ;; esac
  LAST_ARG="${LAST_ARG%d}"; [ "$LAST_ARG" -le 90 ] || usage
fi
if [ -n "$REPO_ARG" ]; then
  [[ "$REPO_ARG" =~ ^[A-Za-z0-9._-]+/[A-Za-z0-9._-]+$ ]] || usage
fi
H="${HARNESS:-/root/harness}"
export HARNESS="$H"
BIN="$(cd "$(dirname "${BASH_SOURCE[0]}")" 2>/dev/null && pwd)"; [ -n "$BIN" ] || BIN="$H/bin"
. "${HARNESS:-/root/harness}/bin/lib/env-path.sh" 2>/dev/null || . "$BIN/lib/env-path.sh" 2>/dev/null || harness_env_dir() { printf '%s\n' "${1:-${HARNESS:-/root/harness}}/env"; }; HENV=$(harness_env_dir "$H")
# >>> lane gate (BH-1165)
# shellcheck disable=SC1091
. "${HARNESS:-/root/harness}/bin/lib/lane-gate.sh" 2>/dev/null || true
command -v lane_gate_or_exit >/dev/null 2>&1 && lane_gate_or_exit red-twice-report
if [ -f "$HENV/global.env" ]; then set -a; # shellcheck disable=SC1091
  . "$HENV/global.env"; set +a; fi
command -v lane_env_apply >/dev/null 2>&1 && lane_env_apply red-twice-report
for _L in gh-budget.sh gh-ci-read.sh flaky.sh red-twice-cause.sh; do
  # shellcheck source=/dev/null
  if [ -r "$BIN/lib/$_L" ]; then . "$BIN/lib/$_L"; elif [ -r "$H/bin/lib/$_L" ]; then . "$H/bin/lib/$_L"; fi
done
# The flake ledger reader (metric_flakes_list) for flaky_all_known. Without it
# nothing is a known flake, which only ever marks fewer events flaky.
# shellcheck source=bin/jobs-client.sh
[ -r "$BIN/jobs-client.sh" ] && . "$BIN/jobs-client.sh" 2>/dev/null
# RED_TWICE_NOW pins the clock: a test seam, read only when
# HARNESS_TEST_SANDBOX=1 (registry row, not settable). Otherwise now.
NOW=""; [ "${HARNESS_TEST_SANDBOX:-}" = 1 ] && NOW="${RED_TWICE_NOW:-}"
[ -n "$NOW" ] || NOW=$(date +%s)
case "$NOW" in ''|*[!0-9]*) NOW=$(date +%s) ;; esac
MCLOG="$H/logs/merge-conductor.log"
DLOG="$H/logs/red-twice.log"
RLOG="$H/logs/red-twice-report.log"
EVDIR="$H/state/red-twice/events"
[ -n "$DRY" ] || mkdir -p "$H/logs" 2>/dev/null
STAMP() { date -u -d "@$NOW" '+%Y-%m-%d %H:%M:%SZ'; }
runlog() { if [ -n "$DRY" ]; then echo "$*" >&2; else echo "$(STAMP) $*" >> "$RLOG" 2>/dev/null; fi; return 0; }

# knob <ENV> <default> <min> <max> — lane_knob (row, env, registry default)
#   when the lane gate is loaded, else the env, else the default; a value that
#   is not a whole number in [min, max] is the default.
knob() {
  local v=""
  if command -v lane_knob >/dev/null 2>&1; then v=$(lane_knob red-twice-report "$1" 2>/dev/null); fi
  [ -n "$v" ] || v="${!1:-}"
  case "$v" in ''|*[!0-9]*) v="$2" ;; esac
  { [ "${#v}" -le 9 ] && [ "$v" -ge "$3" ] && [ "$v" -le "$4" ]; } || v="$2"
  printf '%s' "$v"
}
# Fallback for the row lane.red-twice-report.red_twice_days.
DAYS="${LAST_ARG:-$(knob RED_TWICE_DAYS 7 1 30)}"
# Fallback for the row lane.red-twice-report.red_twice_max_req.
MAXREQ=$(knob RED_TWICE_MAX_REQ 300 1 5000)
# Fallback for the row lane.red-twice-report.red_twice_runs_max.
RUNSMAX=$(knob RED_TWICE_RUNS_MAX 3 1 10)
# Fallback for the row lane.red-twice-report.red_twice_log_max_bytes.
LOGMAX=$(knob RED_TWICE_LOG_MAX_BYTES 2000000 10000 20000000)
# Fallback for the row lane.red-twice-report.red_twice_main_window_min.
WIN=$(( $(knob RED_TWICE_MAIN_WINDOW_MIN 120 10 720) * 60 ))
# Fallback for the row lane.red-twice-report.red_twice_keep_days.
KEEP=$(knob RED_TWICE_KEEP_DAYS 30 7 365)
# Fallback for the row lane.red-twice-report.red_twice_tree_window_h.
TWIN=$(( $(knob RED_TWICE_TREE_WINDOW_H 24 1 168) * 3600 ))
CUT=$(( NOW - DAYS * 86400 ))

# 1. the GitHub budget
if command -v gh_budget_low >/dev/null 2>&1 && gh_budget_low red-twice-report; then
  runlog "red-twice-report: days=$DAYS skipped=budget — GitHub budget low (bin/lib/gh-budget.sh), no reads this run"
  exit 0
fi
command -v gh_ci_api >/dev/null 2>&1 && command -v rtc_parse_line >/dev/null 2>&1 \
  || { runlog "red-twice-report: gh-ci-read.sh or red-twice-cause.sh not loaded — nothing read"; exit 0; }
TMP=$(mktemp -d "${TMPDIR:-/tmp}/red-twice.XXXXXX") || { runlog "red-twice-report: mktemp failed — nothing read"; exit 0; }
trap 'rm -rf "$TMP"' EXIT
[ -n "$DRY" ] || mkdir -p "$EVDIR" 2>/dev/null

iso() { date -u -d "@$1" '+%Y-%m-%dT%H:%M:%SZ'; }
epoch() { [ -n "${1:-}" ] || return 1; date -u -d "$1" +%s 2>/dev/null; }

# 2. the events
{ for f in "$MCLOG" "$MCLOG".[0-9]*; do
    case "$f" in *.gz|*.xz|*.zst|*.bz2) continue ;; esac
    [ -f "$f" ] && cat "$f"
  done; } 2>/dev/null | rtc_parse_line > "$TMP/lines"
: > "$TMP/events"
while IFS=$'\t' read -r stamp slug pr _prev head8 req _reason; do
  [ -n "$REPO_ARG" ] && [ "$slug" != "$REPO_ARG" ] && continue
  t=$(epoch "${stamp%Z}Z") || continue
  [ "$t" -ge "$CUT" ] && [ "$t" -le "$NOW" ] || continue
  printf '%s\t%s\t%s\t%s\t%s\t%s\n' "$t" "$stamp" "$slug" "$pr" "$head8" "$req" >> "$TMP/events"
done < "$TMP/lines"
sort -t$'\t' -k1,1n "$TMP/events" | awk -F'\t' '!seen[$3 "#" $4 " " $5]++' > "$TMP/events.u"

REQ=0
# api <out-file> <slug> <path> — one counted read through gh_ci_api. rc of the read.
api() {
  REQ=$(( REQ + 1 ))
  gh_ci_api "$2" "$3" > "$1" 2>/dev/null
}

# read_event <t> <stamp> <slug> <pr> <head8> <req> — sets EV (the record row)
#   or WHY (what could not be read). rc 0 read, rc 1 unread.
read_event() {
  local t="$1" stamp="$2" slug="$3" pr="$4" h8="$5" req="$6" s_="${3//\//_}"
  local sha tree runs rid wfid wf job step jid tests test main=0 same=0 flk=0 ev="" mk
  local def mkey skey a b r jr m cnt=0
  EV=""; WHY=""
  api "$TMP/c" "$slug" "repos/$slug/commits/$h8" || { WHY="head not found"; return 1; }
  sha=$(jq -r '.sha // ""' "$TMP/c" 2>/dev/null); tree=$(jq -r '.commit.tree.sha // ""' "$TMP/c" 2>/dev/null)
  [ -n "$sha" ] || { WHY="head not found"; return 1; }
  api "$TMP/r" "$slug" "repos/$slug/actions/runs?head_sha=$sha&per_page=50" || { WHY="runs"; return 1; }
  runs=$(jq -r '.workflow_runs[]? | select(.conclusion=="failure" or .conclusion=="timed_out" or .conclusion=="startup_failure") | "\(.id)\t\(.workflow_id)\t\(.name)"' "$TMP/r" 2>/dev/null) \
    || { WHY="runs"; return 1; }
  [ -n "$runs" ] || { WHY="no failed run"; return 1; }
  job=""
  while IFS=$'\t' read -r r a b; do
    [ -n "$r" ] || continue
    cnt=$(( cnt + 1 )); [ "$cnt" -le "$RUNSMAX" ] || break
    api "$TMP/j" "$slug" "repos/$slug/actions/runs/$r/jobs?filter=latest&per_page=100" || { WHY="jobs"; return 1; }
    m=$(jq -r 'first(.jobs[]? | select(.conclusion=="failure")) | "\(.id)\t\(.name)\t\(first(.steps[]? | select(.conclusion=="failure") | .name) // "-")"' "$TMP/j" 2>/dev/null)
    if [ -n "$m" ]; then
      IFS=$'\t' read -r jid job step <<<"$m"; rid="$r"; wfid="$a"; wf="$b"; break
    fi
  done <<<"$runs"
  [ -n "$job" ] || { WHY="no failed job"; return 1; }
  # The log: a read that fails (410 after 90 days) is no test name, not unread.
  tests=""
  if api "$TMP/l" "$slug" "repos/$slug/actions/jobs/$jid/logs"; then
    tests=$(head -c "$LOGMAX" "$TMP/l" | flaky_parse_tests 2>/dev/null)
  fi
  test=$(head -n 1 <<<"$tests"); [ -n "$test" ] || test="-"
  # main: the same job failed on the default branch near the event?
  def=$(cat "$TMP/def.$s_" 2>/dev/null)
  if [ -z "$def" ]; then
    api "$TMP/d" "$slug" "repos/$slug" || { WHY="repo"; return 1; }
    def=$(jq -r '.default_branch // ""' "$TMP/d" 2>/dev/null)
    [ -n "$def" ] || { WHY="repo"; return 1; }
    printf '%s' "$def" > "$TMP/def.$s_"
  fi
  mkey="$TMP/main.$s_.$wfid.$(( t / 3600 ))"
  if [ ! -f "$mkey" ]; then
    api "$TMP/m" "$slug" "repos/$slug/actions/workflows/$wfid/runs?branch=$def&created=$(iso $(( t - WIN )))..$(iso $(( t + WIN )))&per_page=50" \
      || { WHY="main runs"; return 1; }
    : > "$mkey.tmp"; cnt=0
    while IFS=$'\t' read -r r a; do
      [ -n "$r" ] || continue
      b=$(epoch "$a") || continue
      [ "$b" -ge $(( t - WIN )) ] && [ "$b" -le $(( t + WIN )) ] || continue
      cnt=$(( cnt + 1 )); [ "$cnt" -le "$RUNSMAX" ] || break
      api "$TMP/mj" "$slug" "repos/$slug/actions/runs/$r/jobs?filter=latest&per_page=100" || { WHY="main jobs"; return 1; }
      jq -r --arg r "$r" '.jobs[]? | select(.conclusion=="failure") | "\($r)\t\(.name)"' "$TMP/mj" >> "$mkey.tmp" 2>/dev/null
    done < <(jq -r '.workflow_runs[]? | select(.conclusion=="failure" or .conclusion=="timed_out") | "\(.id)\t\(.created_at)"' "$TMP/m" 2>/dev/null)
    mv "$mkey.tmp" "$mkey"
  fi
  while IFS=$'\t' read -r r jr; do
    [ -n "$r" ] || continue
    if [ "$(rtc_norm "$jr")" = "$(rtc_norm "$job")" ]; then main=1; ev="main_run=$r job=$jr"; break; fi
  done < "$mkey"
  # flaky (ledger): every failing test of the log is a known flake. 0 requests.
  if [ "$main" != 1 ] && [ -n "$tests" ] && command -v flaky_all_known >/dev/null 2>&1 \
     && flaky_all_known "$slug" <<<"$tests" 2>/dev/null; then
    flk=1; ev="ledger"
  fi
  # flaky (same tree): another run of this tree passed. Read only when needed.
  if [ "$main" != 1 ] && [ "$flk" != 1 ] && [ -n "$tree" ]; then
    skey="$TMP/tree.$s_.$wfid.$(( t / 86400 ))"
    if [ ! -f "$skey" ]; then
      api "$TMP/s" "$slug" "repos/$slug/actions/workflows/$wfid/runs?created=$(iso $(( t - TWIN )))..$(iso $(( t + TWIN )))&per_page=100" \
        || { WHY="same tree"; return 1; }
      jq -r '.workflow_runs[]? | "\(.id)\t\(.head_commit.tree_id // "")\t\(.conclusion // "")\t\(.head_branch // "")"' "$TMP/s" > "$skey" 2>/dev/null \
        || { WHY="same tree"; return 1; }
    fi
    while IFS=$'\t' read -r r a b jr; do
      [ "$a" = "$tree" ] && [ "$b" = success ] && [ "$r" != "$rid" ] || continue
      same=1; ev="same_tree_run=$r branch=$jr"; break
    done < "$skey"
  fi
  mk=$(rtc_mark "$main" "$same" "$flk")
  EV=$(printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s' "$stamp" "$slug" "$pr" "$h8" "$sha" "$req" \
       "$wf" "$job" "$step" "$test" "$mk" "${ev:--}" | tr -d '\r')
  return 0
}

# 3. read or recall each event
: > "$TMP/rows"; NREAD=0; NCACHED=0; NUNREAD=0
while IFS=$'\t' read -r t stamp slug pr h8 req; do
  [ -n "$t" ] || continue
  rec="$EVDIR/${slug//\//_}-$pr-$h8.tsv"
  if [ -s "$rec" ]; then
    printf '%s\n' "$(head -n 1 "$rec")" >> "$TMP/rows"; NCACHED=$(( NCACHED + 1 )); continue
  fi
  if [ "$REQ" -ge "$MAXREQ" ]; then
    WHY="request cap"; ok=1
  elif read_event "$t" "$stamp" "$slug" "$pr" "$h8" "$req"; then
    ok=0
  else
    ok=1
  fi
  if [ "$ok" = 0 ]; then
    NREAD=$(( NREAD + 1 ))
    printf '%s\n' "$EV" >> "$TMP/rows"
    if [ -z "$DRY" ]; then
      printf '%s\n' "$EV" > "$rec.tmp.$$" && mv "$rec.tmp.$$" "$rec"
    fi
  else
    NUNREAD=$(( NUNREAD + 1 ))
    printf '%s\t%s\t%s\t%s\t-\t%s\t-\t-\t-\t-\tunread (%s)\t-\n' "$stamp" "$slug" "$pr" "$h8" "$req" "$WHY" >> "$TMP/rows"
  fi
done < "$TMP/events.u"

# 4. the report
awk -F'\t' '{ printf "event\t%s\t%s#%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n", $1, $2, $3, $4, $6, $7, $8, $9, $10, $11, $12 }' "$TMP/rows"
awk -F'\t' '$11 !~ /^unread/ {
    k = $2 " | " $7 " | " $8 " | " $9 " | " $10
    n[k]++; m[k, $11]++; if (!(k SUBSEP $11 in seenm)) { seenm[k SUBSEP $11] = 1; ms[k] = ms[k] " " $11 }
    p[k] = p[k] (p[k] == "" ? "" : ",") "#" $3
  }
  END {
    for (k in n) {
      best = ""; bn = 0; tie = 0; c = split(ms[k], arr, " ")
      for (i = 1; i <= c; i++) { x = m[k, arr[i]]; if (x > bn) { bn = x; best = arr[i]; tie = 0 } else if (x == bn) tie = 1 }
      printf "%d\tgroup\t%d\t%s\t%s\t%s\n", n[k], n[k], (tie ? "mixed" : best), k, p[k]
    }
  }' "$TMP/rows" | sort -t$'\t' -k1,1nr -k5,5 | cut -f2- > "$TMP/groups"
cat "$TMP/groups"
awk -F'\t' '{ s = $2; e[s]++; if ($11 ~ /^unread/) c[s, "unread"]++; else c[s, $11]++; if (!(s in o)) { o[s] = ++no; ord[no] = s } }
  END { for (i = 1; i <= no; i++) { s = ord[i]
    printf "totals\t%s\tevents=%d main-red=%d flaky=%d real=%d unread=%d\n", s, e[s], c[s, "main-red"], c[s, "flaky"], c[s, "real"], c[s, "unread"] } }' "$TMP/rows"

# 5. retention
PRUNED=0
if [ -z "$DRY" ] && [ -d "$EVDIR" ]; then
  KCUT=$(( NOW - KEEP * 86400 ))
  for f in "$EVDIR"/*.tsv; do
    [ -f "$f" ] || continue
    mt=$(stat -c %Y "$f" 2>/dev/null) || continue
    [ "$mt" -lt "$KCUT" ] && rm -f "$f" && PRUNED=$(( PRUNED + 1 ))
  done
fi
# 6. the daily line, then the run line (the full report only: no --repo, no --last, not a dry run)
TOT=$(awk -F'\t' '{ e++; if ($11 ~ /^unread/) u++; else c[$11]++ }
  END { printf "events=%d main-red=%d flaky=%d real=%d unread=%d", e, c["main-red"], c["flaky"], c["real"], u }' "$TMP/rows")
if [ -z "$DRY" ] && [ -z "$REPO_ARG" ] && [ -z "$LAST_ARG" ]; then
  DAY=$(date -u -d "@$NOW" +%Y-%m-%d)
  if ! grep -q "^$DAY " "$DLOG" 2>/dev/null; then
    TOP=$(head -n 2 "$TMP/groups" | awk -F'\t' '{ g = $4; gsub(/ /, "_", g); printf "%s%sx%s", (NR > 1 ? ";" : ""), $2, g }')
    echo "$DAY days=$DAYS $TOT top=${TOP:--} pruned=$PRUNED" >> "$DLOG"
  fi
fi

runlog "red-twice-report: days=$DAYS repo=${REPO_ARG:-all} $TOT read=$NREAD cached=$NCACHED requests=$REQ max_req=$MAXREQ pruned=$PRUNED"
exit 0
