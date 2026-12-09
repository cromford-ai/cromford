#!/bin/bash
# bin/lib/no-output.sh — the `no-output` and `cost-per-pr` alerts per project
# (BH-11585). Sourced, never executed. Functions only.
#
# WHY. project-6-os made about 1,200 build attempts and opened 0 PRs from
# 2026-12-01 to 2026-12-08, at $4,980 list price. Each attempt looked normal
# in the log. The fault was the trend: work started and nothing came out.
#
# THIS ALERTS ONLY (tripwire rule, the operator 2026-10). It reads rows and writes
# alert lines. It never pauses a board, never writes a pause flag and never
# stops or releases a build. Every worker call it makes is a GET.
#
#   noo_check <now-epoch> <project>...
#       Once per health.no_output.every_s, for each project:
#         builds        build jobs CREATED in the last 24 h
#                       (GET /api/jobs?kind=build&from=&to=&totals=1)
#         prs_opened    distinct pr_url artifacts of build jobs written in the
#                       last 24 h (GET /api/artifacts?kind=pr_url&job_kind=build)
#         prs_merged    merged_prs_24h of state/cost/summary.json
#         milestones    noo_milestones (no source yet: n/a)
#         cost          cost_24h (list price) and cash_cost_24h of summary.json
#       One line per project with builds goes to logs/pipeline-health.log.
#       no-output:    builds >= health.no_output.min_builds AND prs_opened = 0
#                     AND milestones is 0 or n/a. Key nooutput:<p>.
#       cost-per-pr:  cost_7d / merged_prs_7d > health.cost_per_pr.max_usd with
#                     merged_prs_7d >= 1 and at least
#                     health.cost_per_pr.min_builds build jobs in 7 d.
#                     Key costperpr:<p>.
#       Each alert goes through the caller's alert() (the pipeline-health
#       path to the console, Telegram and Slack) with a TTL of 86400 s: one
#       line per project per day while the state lasts. When the state ends,
#       one `RESOLVED <key> — cleared: …` line closes the console row and the
#       TTL stamp is removed. A read that fails is "not judged": no alert, no
#       clear, one log line.
#       The PR and RESULT reads are made only for a project at or above
#       min_builds, and the 7-day builds read only for a project above max_usd.
#       Always rc 0.
#
#   noo_milestones <project> <since-iso>
#       Prints the count of milestones the project added since <since-iso>, or
#       nothing when there is no source. There is no source today: a step
#       commit (`<KEY> step <s>/<N> [p<hash8>]`, bin/lib/execute-steps.sh) is a
#       git commit on a build box and no row records it. The progress ledger
#       of BH-11583 is the planned source. A caller or a later lib can define
#       this function before noo_check runs.
#
# The caller gives: alert() and alert_emit(), $DEDUP (the TTL stamp map) and
# _jobs_req (bin/jobs-client.sh). Without one of them nothing runs.
# Settings rows (seeded in worker/jobs/schema.d/*-bh-11585-no-output-alert.sql),
# each a whole number, read with setting_get; no row, no answer or a value out
# of range is the fallback:
#   health.no_output.min_builds     20     1..100000
#   health.no_output.every_s        3600   0..86400   (0 = both alerts off)
#   health.cost_per_pr.max_usd      150    1..1000000
#   health.cost_per_pr.min_builds   10     1..100000
# Root: ${HARNESS:-${H:-}}; no root, no run.
[ -n "${_NOO_LOADED:-}" ] && return 0
_NOO_LOADED=1
_NOO_MIN_BUILDS=20      # fallback only: the settings row is health.no_output.min_builds
_NOO_EVERY_S=3600       # fallback only: the settings row is health.no_output.every_s
_NOO_MAX_USD=150        # fallback only: the settings row is health.cost_per_pr.max_usd
_NOO_CPP_MIN_BUILDS=10  # fallback only: the settings row is health.cost_per_pr.min_builds
_NOO_TTL_S=86400        # protocol: one line per project per day (the ticket's rule)
_NOO_DAY_S=86400        # protocol: the 24 h window
_NOO_WEEK_S=604800      # protocol: the 7 d window
_NOO_FEED_LIMIT=500     # protocol: the largest page GET /api/artifacts gives
_NOO_TOP_N=3            # protocol: the line names the top 3 RESULT classes

command -v noo_milestones >/dev/null 2>&1 || noo_milestones() { :; }

_noo_note() { # _noo_note <root> <text> — one line in the lane's own log
  printf '%s %s\n' "$(date -u '+%Y-%m-%d %H:%M:%SZ')" "$2" >> "$1/logs/pipeline-health.log" 2>/dev/null || true
}

# _noo_setting <root> <key> <fallback> <min> <max> — a whole number in range.
_noo_setting() {
  local v=""
  command -v setting_get >/dev/null 2>&1 && { v=$(setting_get "$2" 2>/dev/null) || v=""; }
  v="${v//[[:space:]]/}"
  [ -n "$v" ] || { printf '%s' "$3"; return 0; }
  if ! [[ "$v" =~ ^[0-9]{1,9}$ ]] || [ "$((10#$v))" -lt "$4" ] || [ "$((10#$v))" -gt "$5" ]; then
    _noo_note "$1" "no-output: settings row $2='$v' is not a whole number in $4..$5 — using $3"
    printf '%s' "$3"; return 0
  fi
  printf '%s' "$((10#$v))"
}

_noo_iso() { jq -nr --argjson t "$1" '$t | todate' 2>/dev/null; }

# The TTL stamp map is the caller's ($DEDUP, state/health-alerted.json). The
# lock is the one alert() takes.
_noo_stamp() { # _noo_stamp <key> — the stamp, 0 when there is none
  local v
  v=$(jq -r --arg k "$1" '(.[$k] // 0) | if type == "number" then floor else 0 end' "$DEDUP" 2>/dev/null) || v=0
  case "$v" in ''|*[!0-9]*) v=0 ;; esac
  printf '%s' "$v"
}
_noo_stamp_put() { # _noo_stamp_put <key> <epoch|del>
  local f="$DEDUP"
  { flock -w 5 7 2>/dev/null
    if [ "$2" = del ]; then jq --arg k "$1" 'del(.[$k])' "$f" > "$f.tmp.$$" 2>/dev/null
    else jq --arg k "$1" --argjson t "$2" '.[$k]=$t' "$f" > "$f.tmp.$$" 2>/dev/null
    fi && mv -f "$f.tmp.$$" "$f" || rm -f "$f.tmp.$$"
  } 7>"${DEDUP_LOCK:-$DEDUP.lock}"
}

# _noo_builds <project> <from-iso> <to-iso> — build jobs created in [from, to).
_noo_builds() {
  local r n
  r=$(_jobs_req GET "/api/jobs?project=$1&kind=build&from=$2&to=$3&totals=1&limit=1" 2>/dev/null) || return 1
  n=$(jq -r '.totals.total // empty' <<<"$r" 2>/dev/null) || return 1
  [[ "$n" =~ ^[0-9]+$ ]] || return 1
  printf '%s' "$n"
}

# _noo_feed <kind> <project> <since-iso> — the artifact feed's JSON, checked.
_noo_feed() {
  local r
  r=$(_jobs_req GET "/api/artifacts?kind=$1&project=$2&job_kind=build&since=$3&limit=$_NOO_FEED_LIMIT" 2>/dev/null) || return 1
  jq -e '.artifacts | type == "array"' <<<"$r" >/dev/null 2>&1 || return 1
  printf '%s' "$r"
}

# _noo_top <feed-json> — "CLASS x<n>, CLASS x<n>, CLASS x<n>" of the result rows.
# A class is the RESULT line's text before its first ": " when that is 1 to 4
# words (`BUILD_DEFERRED prepr-verify could-not-run`), else its first word.
_noo_top() {
  jq -r --argjson top "$_NOO_TOP_N" --argjson lim "$_NOO_FEED_LIMIT" '
    def cls: (tostring | split("\n")[0]) as $l
      | (try ($l | capture("^(?<c>[A-Za-z_]+( [A-Za-z0-9_./-]+){0,3}): ").c) catch null)
        // ($l | split(" ")[0]);
    (.artifacts | length) as $n
    | [.artifacts[].artifact_ref | cls | select(. != null and . != "")]
    | group_by(.) | map({c: .[0], n: length}) | sort_by([-.n, .c]) | .[:$top]
    | (map("\(.c) x\(.n)") | join(", ")) as $s
    | if $s == "" then "none recorded"
      elif $n >= $lim then $s + " (of the newest \($lim) results)" else $s end' <<<"$1" 2>/dev/null
}

# _noo_resolve <root> <key> <text> — the closing line, as the pipeline-health
# epilogue writes one: `RESOLVED <key> — …` closes the row alert() opened under
# ph-<key> and is a log-only notice as text (bin/lib/alert-state.sh).
_noo_resolve() {
  local root="$1" key="$2" line raid
  line="[pipeline-health] RESOLVED $key — $3"
  raid="ph-$(printf '%s' "$key" | tr -c 'A-Za-z0-9_.-' '_' | cut -c1-117)"
  if [ -n "${LANE_RUN_ID:-}" ]; then
    HARNESS="$root" "$root/bin/alert-line.sh" --severity resolved --id "$raid" "$line"
  else
    alert_emit "$line"
    "$root/bin/beat.sh" "$(jq -nc --arg akey "alert:$raid" --arg id "$raid" --arg l "$line" \
      '{kind:"alert",project:"fleet",akey:$akey,alertid:$id,resolved:true,line:$l}')" >/dev/null 2>&1 || true
    "$root/bin/beat.sh" "$(jq -nc --arg akey "health:$key" --arg l "$line" \
      '{kind:"fleet_alert",project:"fleet",akey:$akey,resolved:true,line:$l}')" >/dev/null 2>&1 || true
  fi
  _noo_note "$root" "RESOLVED $key — $3"
  _noo_stamp_put "$key" del
}

# _noo_project <root> <now> <project> <min_builds> <max_usd> <cpp_min_builds> <f24> <f7> <to> <link-base>
_noo_project() {
  local root="$1" now="$2" p="$3" minb="$4" maxusd="$5" cppmin="$6" f24="$7" f7="$8" to="$9" base="${10}"
  local b24 b7 prs ms msn feed top c24 cash24 m24 c7 m7 link nums upp over
  b24=$(_noo_builds "$p" "$f24" "$to") || { _noo_note "$root" "no-output: $p not judged: the builds read failed"; return 0; }
  c24=n/a; cash24=n/a; m24=n/a; c7=n/a; m7=n/a
  IFS=$'\t' read -r c24 cash24 m24 c7 m7 < <(jq -r --arg p "$p" '
    (.projects[$p] // {}) | [.cost_24h, .cash_cost_24h, .merged_prs_24h, .cost_7d, .merged_prs_7d]
    | map(if type == "number" then tostring else "n/a" end) | @tsv' "$root/state/cost/summary.json" 2>/dev/null) || true
  [ -n "$m7" ] || { c24=n/a; cash24=n/a; m24=n/a; c7=n/a; m7=n/a; }
  link=""; [ -n "$base" ] && link=" Console: $base/p/$p."

  # ── no-output ──
  prs=n/a; ms=n/a
  if [ "$b24" -ge "$minb" ]; then
    feed=$(_noo_feed pr_url "$p" "$f24") || { _noo_note "$root" "no-output: $p not judged: builds=$b24 but the PR read failed"; return 0; }
    prs=$(jq -r '[.artifacts[].artifact_ref] | unique | length' <<<"$feed" 2>/dev/null)
    [[ "$prs" =~ ^[0-9]+$ ]] || { _noo_note "$root" "no-output: $p not judged: builds=$b24 but the PR read did not parse"; return 0; }
    msn=$(noo_milestones "$p" "$f24" 2>/dev/null) || msn=""
    [[ "$msn" =~ ^[0-9]+$ ]] && ms="$msn"
  fi
  nums="builds=$b24 prs_opened=$prs prs_merged=$m24 milestones=$ms cost_list_usd=$c24 cost_cash_usd=$cash24"
  [ "$b24" -gt 0 ] && _noo_note "$root" "output 24h: $p $nums"
  if [ "$b24" -ge "$minb" ] && [ "$prs" = 0 ] && { [ "$ms" = n/a ] || [ "$ms" = 0 ]; }; then
    top="not read"
    feed=$(_noo_feed result "$p" "$f24") && top=$(_noo_top "$feed")
    [ -n "$top" ] || top="not read"
    alert "$_NOO_TTL_S" "nooutput:$p" "$p no-output: $nums in 24h (at least $minb builds, 0 PRs opened). Top RESULT classes: $top.$link This is an alert only: nothing is paused or stopped."
  elif [ "$(_noo_stamp "nooutput:$p")" -gt 0 ]; then
    _noo_resolve "$root" "nooutput:$p" "cleared: $p $nums in 24h"
  fi

  # ── cost-per-pr ──
  [[ "$c7" =~ ^[0-9]+(\.[0-9]+)?$ ]] && [[ "$m7" =~ ^[0-9]+$ ]] || return 0
  over=0; upp=n/a
  if [ "$m7" -gt 0 ]; then
    upp=$(awk -v c="$c7" -v m="$m7" 'BEGIN{ v = c / m; if (v == int(v)) printf "%d", v; else printf "%.2f", v }')
    awk -v v="$upp" -v x="$maxusd" 'BEGIN{ exit !(v + 0 > x + 0) }' && over=1
  fi
  if [ "$over" = 1 ]; then
    b7="$b24"
    if [ "$b7" -lt "$cppmin" ]; then
      b7=$(_noo_builds "$p" "$f7" "$to") || { _noo_note "$root" "cost-per-pr: $p not judged: the 7-day builds read failed"; return 0; }
    fi
    [ "$b7" -ge "$cppmin" ] || over=0
  fi
  if [ "$over" = 1 ]; then
    alert "$_NOO_TTL_S" "costperpr:$p" "$p cost-per-pr: usd_per_pr=$upp over 7d (list cost \$$c7, merged_prs=$m7), above health.cost_per_pr.max_usd=$maxusd.$link This is an alert only: nothing is paused or stopped."
  elif [ "$(_noo_stamp "costperpr:$p")" -gt 0 ]; then
    _noo_resolve "$root" "costperpr:$p" "cleared: $p usd_per_pr=$upp over 7d (list cost \$$c7, merged_prs=$m7)"
  fi
  return 0
}

noo_check() {
  local now="${1:-}" root="${HARNESS:-${H:-}}" every last age minb maxusd cppmin f24 f7 to base="" p
  [ $# -gt 0 ] && shift
  [ -n "$root" ] || return 0
  [[ "$now" =~ ^[0-9]+$ ]] || return 0
  command -v alert >/dev/null 2>&1 && command -v alert_emit >/dev/null 2>&1 \
    && command -v _jobs_req >/dev/null 2>&1 || return 0
  [ -n "${DEDUP:-}" ] && [ -s "$DEDUP" ] || return 0
  every=$(_noo_setting "$root" health.no_output.every_s "$_NOO_EVERY_S" 0 86400)
  [ "$every" = 0 ] && return 0
  last=$(_noo_stamp "nooutput-run:fleet")
  age=$(( now - last ))
  [ "$age" -lt "$every" ] && [ "$age" -ge 0 ] && return 0
  _noo_stamp_put "nooutput-run:fleet" "$now"
  minb=$(_noo_setting "$root" health.no_output.min_builds "$_NOO_MIN_BUILDS" 1 100000)
  maxusd=$(_noo_setting "$root" health.cost_per_pr.max_usd "$_NOO_MAX_USD" 1 1000000)
  cppmin=$(_noo_setting "$root" health.cost_per_pr.min_builds "$_NOO_CPP_MIN_BUILDS" 1 100000)
  f24=$(_noo_iso "$(( now - _NOO_DAY_S ))"); f7=$(_noo_iso "$(( now - _NOO_WEEK_S ))"); to=$(_noo_iso "$now")
  [ -n "$f24" ] && [ -n "$f7" ] && [ -n "$to" ] || return 0
  if ! command -v console_pages_url >/dev/null 2>&1 && [ -r "$root/bin/lib/console-pages.sh" ]; then
    # shellcheck source=bin/lib/console-pages.sh
    . "$root/bin/lib/console-pages.sh"
  fi
  command -v console_pages_url >/dev/null 2>&1 && base=$(console_pages_url 2>/dev/null)
  for p in "$@"; do
    [ -n "$p" ] || continue
    _noo_project "$root" "$now" "$p" "$minb" "$maxusd" "$cppmin" "$f24" "$f7" "$to" "$base" || true
  done
  return 0
}
