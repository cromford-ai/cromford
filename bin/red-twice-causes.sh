#!/bin/bash
# bin/red-twice-causes.sh — file the top RED_TWICE causes of a repo as issues
# on that repo, and record the "Done when" metric of BH-9425 (BH-10974).
#
# usage: red-twice-causes.sh [--dry-run] [--groups <file>]
#   --dry-run        print the metric and the would-file plan; no log line, no
#                    POST, no alert
#   --groups <file>  read a saved bin/red-twice-report.sh output instead of
#                    running the report (test and operator seam)
#
# PER REPO in RED_TWICE_FILE_REPOS (default $HARNESS_GH_OWNER/project-6), rc 0 on every
# run path, rc 2 on a usage error:
#   1. METRIC, 0 GitHub requests. logs/merge-conductor.log and every
#      uncompressed merge-conductor.log.<n> beside it, inside the window
#      (RED_TWICE_DAYS of lane red-twice-report, 7):
#        merged            distinct PRs with a `<PREV> -> MERGED head=` line
#        merged_red_twice  those of them with a `<PREV> -> RED_TWICE head=` line
#                          (rtc_parse_line, bin/lib/red-twice-cause.sh)
#        transitions       the `-> RED_TWICE` lines
#      ONE line a UTC day a repo in logs/red-twice-causes.log:
#        <date> metric repo=<slug> days=<N> merged=<n> merged_red_twice=<n> share_pct=<n|-> transitions=<n>
#      No conductor log: no metric line, `stopped=no-log`, the filing still runs.
#   2. gh_budget_low: `stopped=budget`, no report call, no GitHub call.
#      RED_TWICE_FILE_TOP=0: metric only.
#   3. CAUSES. `bin/red-twice-report.sh --repo <slug> --dry-run` (the 06:47
#      run's records make it ~0 requests; its own RED_TWICE_MAX_REQ cap holds).
#      Its `group` rows of this repo with count >= RED_TWICE_FILE_MIN_COUNT,
#      by count desc, then cause key asc, the first RED_TWICE_FILE_TOP.
#      Cause key = first 12 hex of sha1("<slug>|<workflow>|<job>|<step>|<test>").
#      The report rc != 0, or output with no event/group/totals row:
#      `stopped=report`, nothing filed. An empty output is groups=0.
#   4. DEDUP. ONE `trk_gh_list_raw <LIST_MAX>` (state all, label red-twice-cause;
#      the tracker seam bin/lib/tracker/github-issues.sh, BH-7919).
#      An open issue whose body holds `<!-- red-twice-cause: <key> -->` is
#      `reused`; a closed one closed less than RED_TWICE_FILE_COOLDOWN_DAYS ago
#      is `cooling` (a merged fix keeps its old events in the window). A list
#      that fails or is at its LIST_MAX cap: `stopped=issue-list`, nothing filed.
#   5. FILE. `tracker_create <payload> <out>` (one POST of {title, body,
#      labels}), labels RED_TWICE_FILE_LABELS
#      plus `red-twice-cause` (the dedup label, always). `filed` only when the
#      answer has `.number`; else `failed`, retried next run.
#   6. ONE run line a repo in logs/red-twice-causes.log:
#        <ts> run repo=<slug> groups=<n> eligible=<n> filed=<n> reused=<n> cooling=<n> failed=<n> dry_run=<0|1>[ stopped=<why>]
#      failed>0 or a stop other than budget: ONE warn bin/lane-alert.sh line.
#
# KNOBS (lane red-twice-causes, catalog/lanes.d/red-twice-causes.json; a
# settings row, then env, then the default here; out of range = the default):
#   RED_TWICE_FILE_REPOS example-org/project-6   RED_TWICE_FILE_TOP 2 (0..5)
#   RED_TWICE_FILE_MIN_COUNT 3 (2..100)        RED_TWICE_FILE_COOLDOWN_DAYS 14 (1..90)
#   RED_TWICE_FILE_LABELS ai-build,red-twice-cause   RED_TWICE_FILE_LIST_MAX 200 (50..1000)
# Kill switch: bin/harness-ctl.sh off red-twice-causes (flags/lane-off-red-twice-causes)
# Doc: docs/RED-TWICE.md. Test: tests/red-twice-causes.bh-10974-test.sh
set -uo pipefail
DRY=0; GROUPS_FILE=""
usage() { echo "usage: red-twice-causes.sh [--dry-run] [--groups <file>]" >&2; exit 2; }
while [ $# -gt 0 ]; do
  case "$1" in
    --dry-run) DRY=1 ;;
    --groups) [ $# -ge 2 ] || usage; GROUPS_FILE="$2"; shift ;;
    -h|--help) sed -n '2,52p' "$0"; exit 0 ;;
    *) usage ;;
  esac
  shift
done
if [ -n "$GROUPS_FILE" ] && [ ! -r "$GROUPS_FILE" ]; then echo "red-twice-causes: cannot read $GROUPS_FILE" >&2; exit 2; fi
LANE=red-twice-causes
H="${HARNESS:-/root/harness}"
export HARNESS="$H"
BIN="$(cd "$(dirname "${BASH_SOURCE[0]}")" 2>/dev/null && pwd)"; [ -n "$BIN" ] || BIN="$H/bin"
. "$H/bin/lib/env-path.sh" 2>/dev/null || . "$BIN/lib/env-path.sh" 2>/dev/null || harness_env_dir() { printf '%s\n' "${1:-${HARNESS:-/root/harness}}/env"; }; HENV=$(harness_env_dir "$H")
# shellcheck source=bin/lib/lane-gate.sh
. "$H/bin/lib/lane-gate.sh" 2>/dev/null || true
command -v lane_gate_or_exit >/dev/null 2>&1 && lane_gate_or_exit red-twice-causes
if [ -f "$HENV/global.env" ]; then set -a; # shellcheck disable=SC1091
  . "$HENV/global.env"; set +a; fi
command -v lane_env_apply >/dev/null 2>&1 && lane_env_apply red-twice-causes
# BH-4080: HARNESS_REPO and HARNESS_GH_OWNER have their defaults in the
# deployment defaults home, loaded after global.env so an override there wins.
# shellcheck source=bin/lib/deployment.sh
. "${HARNESS_DEPLOYMENT_FILE-$BIN/lib/deployment.sh}" || { echo "red-twice-causes: no bin/lib/deployment.sh" >&2; exit 0; }
for _L in gh-budget.sh red-twice-cause.sh gh-rest-list.sh gh-app-auth.sh tracker.sh; do
  # shellcheck source=/dev/null
  if [ -r "$BIN/lib/$_L" ]; then . "$BIN/lib/$_L"; elif [ -r "$H/bin/lib/$_L" ]; then . "$H/bin/lib/$_L"; fi
done
# The issue list and the issue POST go through the GitHub Issues adapter of
# the tracker seam (BH-7919), never a direct issues call from this lane.
command -v tracker_load >/dev/null 2>&1 && { tracker_load github-issues || true; }
# RED_TWICE_CAUSES_NOW pins the clock: a test seam, read only when
# HARNESS_TEST_SANDBOX=1 (registry row, not settable). Otherwise now.
NOW=""; [ "${HARNESS_TEST_SANDBOX:-}" = 1 ] && NOW="${RED_TWICE_CAUSES_NOW:-}"
case "$NOW" in ''|*[!0-9]*) NOW=$(date +%s) ;; esac
MCLOG="$H/logs/merge-conductor.log"
LOG="$H/logs/$LANE.log"
[ "$DRY" = 1 ] || mkdir -p "$H/logs" "$H/locks" 2>/dev/null
if [ "$DRY" != 1 ]; then
  exec 9>"$H/locks/$LANE.lock"
  flock -n 9 || exit 0
fi

# knob <lane> <ENV> <default> <min> <max> — lane_knob (row, env, registry
#   default) when the lane gate is loaded, else the env, else the default; a
#   value that is not a whole number in [min, max] is the default.
knob() {
  local v=""
  if command -v lane_knob >/dev/null 2>&1; then v=$(lane_knob "$1" "$2" 2>/dev/null); fi
  [ -n "$v" ] || v="${!2:-}"
  case "$v" in ''|*[!0-9]*) v="$3" ;; esac
  { [ "${#v}" -le 9 ] && [ "$v" -ge "$4" ] && [ "$v" -le "$5" ]; } || v="$3"
  printf '%s' "$v"
}
# sknob <ENV> <default> — a string knob of this lane, the same order.
sknob() {
  local v=""
  if command -v lane_knob >/dev/null 2>&1; then v=$(lane_knob "$LANE" "$1" 2>/dev/null); fi
  [ -n "$v" ] || v="${!1:-}"
  [ -n "$v" ] || v="$2"
  printf '%s' "$v"
}
# Fallback for the row lane.red-twice-report.red_twice_days (the report's window).
DAYS=$(knob red-twice-report RED_TWICE_DAYS 7 1 30)
# Fallback for the row lane.red-twice-causes.red_twice_file_top.
TOP=$(knob "$LANE" RED_TWICE_FILE_TOP 2 0 5)
# Fallback for the row lane.red-twice-causes.red_twice_file_min_count.
MINC=$(knob "$LANE" RED_TWICE_FILE_MIN_COUNT 3 2 100)
# Fallback for the row lane.red-twice-causes.red_twice_file_cooldown_days.
COOL=$(knob "$LANE" RED_TWICE_FILE_COOLDOWN_DAYS 14 1 90)
# Fallback for the row lane.red-twice-causes.red_twice_file_list_max.
LMAX=$(knob "$LANE" RED_TWICE_FILE_LIST_MAX 200 50 1000)
# Fallback for the row lane.red-twice-causes.red_twice_file_repos.
REPOS=()
DEF_REPO="$HARNESS_GH_OWNER/project-6"
for r in $(sknob RED_TWICE_FILE_REPOS "$DEF_REPO" | tr ',' ' '); do
  [[ "$r" =~ ^[A-Za-z0-9._-]+/[A-Za-z0-9._-]+$ ]] && REPOS+=("$r")
done
[ "${#REPOS[@]}" -gt 0 ] || REPOS=("$DEF_REPO")
# Fallback for the row lane.red-twice-causes.red_twice_file_labels. The dedup
# label red-twice-cause is always added: the next run's list reads it.
LABELS=()
for l in $(sknob RED_TWICE_FILE_LABELS ai-build,red-twice-cause | tr ',' ' ') red-twice-cause; do
  [[ "$l" =~ ^[A-Za-z0-9._:-]+$ ]] || continue
  case " ${LABELS[*]:-} " in *" $l "*) continue ;; esac
  LABELS+=("$l")
done
CUT=$(( NOW - DAYS * 86400 ))
CUTS=$(date -u -d "@$CUT" '+%Y-%m-%d %H:%M:%SZ'); NOWS=$(date -u -d "@$NOW" '+%Y-%m-%d %H:%M:%SZ')
DAY=$(date -u -d "@$NOW" +%Y-%m-%d); TS=$(date -u -d "@$NOW" '+%Y-%m-%dT%H:%M:%SZ')
TMP=$(mktemp -d "${TMPDIR:-/tmp}/$LANE.XXXXXX") || exit 0
trap 'rm -rf "$TMP"' EXIT

out() { if [ "$DRY" = 1 ]; then printf '%s\n' "$1"; else printf '%s\n' "$1" >> "$LOG" 2>/dev/null; fi; return 0; }
catlogs() {
  local f
  for f in "$MCLOG" "$MCLOG".[0-9]*; do
    case "$f" in *.gz|*.xz|*.zst|*.bz2) continue ;; esac
    [ -f "$f" ] && cat "$f"
  done 2>/dev/null
  return 0
}

# rtx_metric <slug> — the metric line (rc 0), or rc 1 when no conductor log.
rtx_metric() {
  local slug="$1" line
  [ -f "$MCLOG" ] || return 1
  catlogs | rtc_parse_line | awk -F'\t' -v s="$slug" -v a="$CUTS" -v b="$NOWS" \
    '$2 == s && $1 >= a && $1 <= b { print $3 }' > "$TMP/red.$$"
  catlogs | LC_ALL=C awk -v s="$slug" -v a="$CUTS" -v b="$NOWS" '
    $5 == "->" && $6 == "MERGED" && $7 ~ /^head=/ && $4 != "MERGED" && $1 ~ /^[0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9]$/ {
      st = $1 " " $2; n = index($3, "#"); if (n == 0) next
      if (substr($3, 1, n - 1) != s || st < a || st > b) next
      pr = substr($3, n + 1); if (pr !~ /^[0-9]+$/) next
      print pr
    }' | sort -u > "$TMP/merged.$$"
  line=$(awk -v d="$DAY" -v s="$slug" -v days="$DAYS" '
    FNR == NR { tr++; red[$1] = 1; next }
    { m++; if ($1 in red) mr++ }
    END { printf "%s metric repo=%s days=%d merged=%d merged_red_twice=%d share_pct=%s transitions=%d",
      d, s, days, m, mr, (m > 0 ? int(mr * 100 / m) : "-"), tr }' "$TMP/red.$$" "$TMP/merged.$$")
  if [ "$DRY" = 1 ] || ! grep -q "^$DAY metric repo=$slug " "$LOG" 2>/dev/null; then out "$line"; fi
  return 0
}

# rtx_select <slug> <report-file> — the eligible causes, one TSV row each:
#   count mark key workflow job step test prs. Sets NGROUPS.
rtx_select() {
  local slug="$1" f="$2" count mark gkey prs wf job step test rest key
  NGROUPS=0; : > "$TMP/elig"
  while IFS=$'\t' read -r kind count mark gkey prs; do
    [ "$kind" = group ] || continue
    case "$gkey" in "$slug | "*) ;; *) continue ;; esac
    case "$count" in ''|*[!0-9]*) continue ;; esac
    NGROUPS=$(( NGROUPS + 1 ))
    [ "$count" -ge "$MINC" ] || continue
    rest="${gkey#"$slug | "}"
    wf="${rest%% | *}"; rest="${rest#* | }"
    job="${rest%% | *}"; rest="${rest#* | }"
    step="${rest%% | *}"; test="${rest#* | }"
    key=$(printf '%s|%s|%s|%s|%s' "$slug" "$wf" "$job" "$step" "$test" | sha1sum | cut -c1-12)
    printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' "$count" "$mark" "$key" "$wf" "$job" "$step" "$test" "${prs:--}" >> "$TMP/elig"
  done < "$f"
  sort -t$'\t' -k1,1nr -k3,3 "$TMP/elig" -o "$TMP/elig"
}

mark_text() {
  case "$1" in
    main-red) printf '%s' "Mark main-red: main's own run of this job failed at the same time, so main is red, not the PRs. The fix is to make this job green on main and keep it green." ;;
    flaky) printf 'Mark flaky: the same tree passed in another run, or every failing test is a known flake. The fix is to make the test deterministic, or record it in the flake ledger (%s docs/FLAKY-TESTS.md) while the fix is built.' "${HARNESS_REPO##*/}" ;;
    *) printf '%s' "Mark $1: one shared failure across many PRs. The fix is in this repo's code or test setup, at the job and step above." ;;
  esac
}
clean() { printf '%s' "$1" | tr -d '`\r\n'; }

# rtx_body <out> <slug> <count> <mark> <key> <wf> <job> <step> <test> <prs>
rtx_body() {
  local o="$1" slug="$2" count="$3" mark="$4" key="$5" wf job step test p n=0 extra=0
  wf=$(clean "$6"); job=$(clean "$7"); step=$(clean "$8"); test=$(clean "$9")
  {
    printf 'The merge conductor moved %s PRs of %s to RED_TWICE in the last %s days with the same failure.\n\n' "$count" "$slug" "$DAYS"
    printf -- '- Workflow: `%s`\n- Job: `%s`\n- Failed step: `%s`\n- First failing test: `%s`\n- Mark: `%s`\n\n' "$wf" "$job" "$step" "$test" "$mark"
    printf 'PRs:\n\n'
    for p in ${10//,/ }; do
      [[ "$p" =~ ^#([0-9]+)$ ]] || continue
      n=$(( n + 1 )); [ "$n" -le 50 ] || { extra=$(( extra + 1 )); continue; }
      printf -- '- [#%s](https://github.com/%s/pull/%s)\n' "${BASH_REMATCH[1]}" "$slug" "${BASH_REMATCH[1]}"
    done
    [ "$extra" = 0 ] || printf -- '- and %s more\n' "$extra"
    printf '\n%s\n\n' "$(mark_text "$mark")"
    printf 'Done when: in a 7-day window, 10%% or less of the merged %s PRs went RED_TWICE, and there are 10 or fewer RED_TWICE transitions. The hub writes both numbers once a day as the `metric` line in `logs/red-twice-causes.log`.\n\n' "$slug"
    printf 'Filed by %s#10974 (bin/red-twice-causes.sh). The cause row comes from bin/red-twice-report.sh.\n\n' "$HARNESS_REPO"
    printf '<!-- red-twice-cause: %s -->\n' "$key"
  } > "$o"
}

alert() { [ "$DRY" = 1 ] && return 0; "$H/bin/lane-alert.sh" --severity warn --id "$LANE" "$LANE" "$1" >/dev/null 2>&1 || true; }

# runline — the run line of $SLUG, then at most ONE warn alert: failed>0 or a
#   stop other than budget alone.
runline() {
  out "$TS run repo=$SLUG groups=$NGROUPS eligible=$ELIG filed=$FILED reused=$REUSED cooling=$COOLING failed=$FAILED dry_run=$DRY${STOP:+ stopped=$STOP}"
  if [ "$FAILED" -gt 0 ] || { [ -n "$STOP" ] && [ "$STOP" != budget ]; }; then
    alert "RED_TWICE cause filing for $SLUG: ${STOP:+stopped=$STOP }failed=$FAILED${WHY:+ ($WHY)}. See logs/$LANE.log."
  fi
}
addstop() { STOP="${STOP:+$STOP,}$1"; }

for SLUG in "${REPOS[@]}"; do
  STOP=""; NGROUPS=0; ELIG=0; FILED=0; REUSED=0; COOLING=0; FAILED=0; WHY=""

  # 1. the metric (0 requests)
  rtx_metric "$SLUG" || addstop no-log
  # 2. gates
  if command -v gh_budget_low >/dev/null 2>&1 && gh_budget_low "$LANE"; then addstop budget; runline; continue; fi
  [ "$TOP" -gt 0 ] || { runline; continue; }
  # 3. the causes
  if [ -n "$GROUPS_FILE" ]; then
    cp "$GROUPS_FILE" "$TMP/report"; rc=0
  else
    rc=0; "$BIN/red-twice-report.sh" --repo "$SLUG" --dry-run > "$TMP/report" 2>/dev/null || rc=$?
  fi
  if [ "$rc" != 0 ] || { [ -s "$TMP/report" ] && ! grep -qE $'^(event|group|totals)\t' "$TMP/report"; }; then
    WHY="report rc $rc"; addstop report; runline; continue
  fi
  rtx_select "$SLUG" "$TMP/report"
  ELIG=$(grep -c . "$TMP/elig")
  head -n "$TOP" "$TMP/elig" > "$TMP/pick"
  if [ ! -s "$TMP/pick" ]; then runline; continue; fi
  # 4. dedup: one list, read whole
  command -v gh_auth_for >/dev/null 2>&1 && { gh_auth_for "$SLUG" >/dev/null 2>&1 || true; }
  if ! { declare -F trk_gh_list_raw && declare -F tracker_create; } >/dev/null 2>&1; then WHY="tracker seam not loaded"; addstop issue-list; runline; continue; fi
  TRK_SLUG="$SLUG"; TRK_LIST_STATE=all; TRK_LIST_LABEL=red-twice-cause
  rc=0; trk_gh_list_raw "$LMAX" > "$TMP/issues.json" || rc=$?
  if [ "$rc" != 0 ]; then WHY="issue list rc $rc HTTP ${GH_REST_STATUS:-000}"; addstop issue-list; runline; continue; fi
  n=$(jq 'length' "$TMP/issues.json" 2>/dev/null)
  if ! [[ "$n" =~ ^[0-9]+$ ]] || [ "$n" -ge "$LMAX" ]; then WHY="issue list at its $LMAX cap or unreadable"; addstop issue-list; runline; continue; fi
  # 5. file
  i=0
  while IFS=$'\t' read -r count mark key wf job step test prs; do
    i=$(( i + 1 ))
    marker="<!-- red-twice-cause: $key -->"
    st=$(jq -r --arg m "$marker" --argjson cut "$(( NOW - COOL * 86400 ))" '
      [.[] | select((.body // "") | contains($m))] as $h
      | if ($h | map(select(.state == "open")) | length) > 0 then "reused"
        elif ($h | map(select(.state == "closed" and ((.closed_at // "") | (try fromdateiso8601 catch 0)) > $cut)) | length) > 0 then "cooling"
        else "" end' "$TMP/issues.json" 2>/dev/null)
    case "$st" in
      reused) REUSED=$(( REUSED + 1 )); continue ;;
      cooling) COOLING=$(( COOLING + 1 )); continue ;;
    esac
    title="RED_TWICE cause: $(clean "$wf") / $(clean "$job") / $(clean "$step") ($count PRs in $DAYS days)"
    if [ "$DRY" = 1 ]; then printf 'would file: %s [%s] key=%s\n' "$title" "$mark" "$key"; continue; fi
    rtx_body "$TMP/body.$i" "$SLUG" "$count" "$mark" "$key" "$wf" "$job" "$step" "$test" "$prs"
    rc=0; jq -n --arg t "$title" --rawfile b "$TMP/body.$i" --arg l "${LABELS[*]}" \
      '{title: $t, body: $b, labels: ($l | split(" ") | map(select(. != "")))}' > "$TMP/payload.$i" 2>/dev/null || rc=1
    [ "$rc" = 0 ] && { tracker_create "$TMP/payload.$i" "$TMP/created.$i" || rc=$?; }
    num=$(jq -r '.number // empty' "$TMP/created.$i" 2>/dev/null)
    if [ "$rc" != 0 ] || ! [[ "$num" =~ ^[1-9][0-9]*$ ]]; then
      FAILED=$(( FAILED + 1 )); WHY="create HTTP ${GH_REST_STATUS:-000}"; continue
    fi
    FILED=$(( FILED + 1 ))
    printf '%s filed repo=%s issue=%s key=%s count=%s mark=%s\n' "$TS" "$SLUG" "$num" "$key" "$count" "$mark" >> "$LOG"
  done < "$TMP/pick"
  runline
done
exit 0
