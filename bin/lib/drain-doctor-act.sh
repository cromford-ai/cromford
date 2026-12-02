#!/bin/bash
# bin/lib/drain-doctor-act.sh — the drain doctor's allowed actions (BH-11225
# slice 2). Sourced by bin/drain-doctor.sh, never executed. Plain function
# definitions only: no exit, no output and no read at source time.
#
# gh-identity: app-token
# gh-rest: no-graphql
#
# THE ALLOWED LIST. Only these causes act. Every other cause goes to the
# slice-1 escalation, unchanged:
#   prequeue-red, queue-ejected with a named suite (tests/<x>.sh in the
#       evidence line) -> re-dispatch bin/blocked-resolver.sh for that PR
#       (BR_ONLY_PR, the launch shape of mc_eject_fix_now and mst_fix_now)
#   queue-ejected with a named failing CHECK and no suite (dd_check_of), and
#       every queue-ejected-twice -> the same re-dispatch (BH-11225 fix): the
#       resolver maps the ejection to merged-tree-red, and that rung reads the
#       CI log itself, so a check name is enough
#   prequeue-timeout -> read the conductor's effective step budget
#       (mc_step_timeout_s prequeue, bin/lib/fanin.sh, after
#       lane_env_apply merge-conductor, as bin/merge-conductor.sh reads it).
#       Under the hard cap: the escalation names the exact settings command.
#       The row is written only when DRAIN_DOCTOR_RAISE_BUDGET is 1 (default 0).
# Each PR action is capped per (PR, head, action): attempt n is the once-ledger
# row kind drain_doctor_act, key "<owner/repo#n> <head12> <action> <n>",
# claimed BEFORE the action. When attempts 1..cap are all taken, the PR goes to
# the escalation. A ledger that does not answer acts on nothing.
# The claim's stale_s is 86400, the most the jobs worker's
# POST /api/ledger/claim accepts (worker/jobs/src/routes/ledger.js: 30..86400,
# else HTTP 400). The cap does not depend on it: the claim passes `acted` as
# terminal, so a taken attempt row is never re-claimed, and the head is in the
# key, so a new head starts its own attempts.
#
#   dd_suite_of <text>
#       The first tests/<x>.sh path in <text>, else nothing (rc 1).
#   dd_check_of <text>
#       The failing CHECK a queue ejection names in <text>: `queue-ejected —
#       <check> failed in draft #n` (the one-culprit shape, mc-batch-eject.sh),
#       or the word queue-ejected-twice for that park. rc 1 when none. The
#       shape is the one bin/lib/br/ladder.sh br_reason_of maps to
#       merged-tree-red, so the re-dispatched resolver acts on it.
#   dd_project_of <harness> <owner/repo>
#       The fleet.conf project whose repo is <owner/repo> (case-blind), through
#       bin/fleet-conf.sh. rc 1 when no project has it.
#   dd_attempt <key> <head> <action> <cap>
#       rc 0 and the attempt number: an attempt row was claimed. rc 3: all
#       <cap> attempts are taken. rc 1: the ledger did not answer.
#   dd_redispatch <harness> <project> <key>
#       Start bin/blocked-resolver.sh <project> for this one PR, detached, with
#       BR_ONLY_PR=<key>. rc 1 when the resolver is not installed.
#   dd_step_budget <lib-dir>
#       The conductor's effective step budget for the prequeue step, in
#       seconds. rc 1 (no output) when it cannot be read.
#   dd_gate_timeouts <now> <window-min> <file...>
#       The number of gate timeout lines (rc 124 or why=timeout, from the
#       remote or selection gate or the test host) inside the window, in the
#       last 20000 lines of each file. A line with no leading UTC stamp is not
#       counted.
#   dd_overloaded <load-file>
#       <load-file> is the output of `bin/testhost-tick.sh load`. rc 0 when at
#       least one started machine answered and every started machine has a
#       1-minute load over its core count; prints a summary. rc 1 otherwise.
#   dd_settings_check <cache> <registry> <harness> <max-rows>
#       For each per-project row lane.<lane>.<project>.<knob> in the settings
#       cache, the lane's effective value, read the way the lane reads it: a
#       lane that reads its knobs per project (lane_env_apply <lane> <project>
#       or lane_knob <lane> <ENV> <project> in its script or in the knob's
#       read_in file) gets lane_knob <lane> <ENV> <project>; any other lane
#       gets lane_knob <lane> <ENV> (the fleet row, then env, then default).
#       Prints row TAB row-value TAB effective TAB why for each mismatch.

dd_suite_of() {
  local s
  s=$(grep -oE 'tests/[A-Za-z0-9_./-]+\.sh' <<<"${1:-}" | head -n 1)
  [ -n "$s" ] || return 1
  printf '%s' "$s"
}

dd_check_of() {
  local t="${1:-}" d='—' re
  re="queue-ejected $d (.+) failed in draft #[0-9]+"
  if [[ "$t" =~ $re ]]; then printf '%s' "${BASH_REMATCH[1]}"; return 0; fi
  case "$t" in *queue-ejected-twice*) printf 'queue-ejected-twice'; return 0 ;; esac
  return 1
}

_dd_lower() { printf '%s' "${1:-}" | tr '[:upper:]' '[:lower:]'; }

dd_project_of() {
  local h="${1:-}" slug p r want
  slug="${2:-}"
  [ -n "$slug" ] && [ -x "$h/bin/fleet-conf.sh" ] || return 1
  want=$(_dd_lower "$slug")
  while IFS= read -r p; do
    [ -n "$p" ] || continue
    r=$("$h/bin/fleet-conf.sh" "$p" repo 2>/dev/null </dev/null) || continue
    [ "$(_dd_lower "$r")" = "$want" ] && { printf '%s' "$p"; return 0; }
  done < <("$h/bin/fleet-conf.sh" --projects 2>/dev/null </dev/null)
  return 1
}

dd_attempt() {
  local key="${1:-}" head="${2:-}" act="${3:-}" cap="${4:-}" n=1 rc
  [ -n "$key" ] && [ -n "$head" ] && [ -n "$act" ] && [[ "$cap" =~ ^[0-9]+$ ]] || return 1
  command -v job_ledger_claim >/dev/null 2>&1 || return 1
  while [ "$n" -le "$cap" ]; do
    rc=0
    job_ledger_claim drain_doctor_act "$key ${head:0:12} $act $n" acted 86400 acted >/dev/null 2>&1 || rc=$?
    case "$rc" in
      0) printf '%s' "$n"; return 0 ;;
      3) n=$((n + 1)) ;;
      *) return 1 ;;
    esac
  done
  return 3
}

dd_redispatch() {
  local h="${1:-}" p="${2:-}" key="${3:-}" s=""
  [ -n "$p" ] && [ -n "$key" ] && [ -x "$h/bin/blocked-resolver.sh" ] || return 1
  command -v setsid >/dev/null 2>&1 && s=setsid
  mkdir -p "$h/logs" 2>/dev/null
  # shellcheck disable=SC2086 # $s is empty or the one word setsid
  ( BR_ONLY_PR="$key" $s "$h/bin/blocked-resolver.sh" "$p" </dev/null >>"$h/logs/blocked-resolver-cron.log" 2>&1 9>&- & ) 2>/dev/null
  return 0
}

dd_step_budget() {
  local lib="${1:-}" v
  [ -r "$lib/fanin.sh" ] || return 1
  v=$(
    command -v lane_env_apply >/dev/null 2>&1 && lane_env_apply merge-conductor >/dev/null 2>&1
    # shellcheck source=bin/lib/fanin.sh
    . "$lib/fanin.sh" >/dev/null 2>&1 || exit 1
    command -v mc_step_timeout_s >/dev/null 2>&1 || exit 1
    SLUG="" mc_step_timeout_s prequeue
  ) || return 1
  [[ "$v" =~ ^[0-9]+$ ]] || return 1
  printf '%s' "$v"
}

dd_gate_timeouts() {
  local now="${1:-}" win="${2:-}" from f n=0 c
  shift 2 || return 0
  [[ "$now" =~ ^[0-9]+$ ]] && [[ "$win" =~ ^[0-9]+$ ]] || { printf '0'; return 0; }
  from=$(date -u -d "@$((now - win * 60))" '+%Y-%m-%d %H:%M:%S' 2>/dev/null || date -u -r "$((now - win * 60))" '+%Y-%m-%d %H:%M:%S')
  for f in "$@"; do
    [ -r "$f" ] || continue
    c=$(tail -n 20000 "$f" 2>/dev/null | awk -v from="$from" '
      /^[0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9][ T][0-9][0-9]:[0-9][0-9]:[0-9][0-9]/ {
        ts = substr($0, 1, 10) " " substr($0, 12, 8)
        if (ts < from) next
        if ($0 !~ /rc[ =]124|why=timeout/) next
        if ($0 !~ /remote-gate|selection-gate|testhost|test host/) next
        n++ }
      END { print n + 0 }')
    [[ "$c" =~ ^[0-9]+$ ]] && n=$((n + c))
  done
  printf '%s' "$n"
}

dd_overloaded() {
  local f="${1:-}"
  [ -r "$f" ] || return 1
  awk '
    $1 == "TESTHOST_LOAD" && $4 ~ /^[0-9]+$/ && $4 > 0 && $3 ~ /^[0-9.]+$/ {
      n++; s = s (s == "" ? "" : ", ") $2 " load " $3 " on " $4 " cores"
      if ($3 + 0 <= $4 + 0) calm++
      next }
    $1 == "TESTHOST_LOAD" || $1 == "TESTHOST_LOAD_UNREADABLE" { bad++ }
    END { if (n == 0 || calm > 0 || bad > 0) exit 1; print s }' "$f"
}

# _dd_reads_per_project <lane> <file...> — rc 0 when one of the files reads
# the lane's knobs per project: lane_env_apply <lane> <arg> or
# lane_knob <lane> <ENV> <arg>, where <arg> is not a redirect.
_dd_reads_per_project() {
  local lane="$1" f re1 re2
  shift
  re1="lane_env_apply[[:space:]]+\"?${lane}\"?[[:space:]]+[\"\$A-Za-z]"
  re2="lane_knob[[:space:]]+\"?${lane}\"?[[:space:]]+[^[:space:]]+[[:space:]]+[\"\$A-Za-z]"
  for f in "$@"; do
    [ -r "$f" ] || continue
    grep -Eq "$re1|$re2" "$f" 2>/dev/null && return 0
  done
  return 1
}

dd_settings_check() {
  local cache="${1:-}" reg="${2:-}" h="${3:-}" max="${4:-200}" row val lane proj k env st rin script eff why n=0
  [ -r "$cache" ] && [ -r "$reg" ] || return 1
  command -v lane_knob >/dev/null 2>&1 || return 1
  [[ "$max" =~ ^[0-9]+$ ]] || max=200
  while IFS=$'\t' read -r row val; do
    [ -n "$row" ] || continue
    n=$((n + 1)); [ "$n" -le "$max" ] || break
    IFS=. read -r _ lane proj k <<<"$row"
    env=""; st=""; rin=""; script=""
    IFS=$'\x1f' read -r env st rin script < <(jq -r --arg l "$lane" --arg k "$k" '
      [.lanes[]? | select(.id == $l)] | first // empty
      | (.script // "") as $s
      | ([.knobs[]? | select((.env // "" | ascii_downcase) == $k)] | first) as $kn
      | if $kn == null then ["", "", "", $s] else
          [$kn.env, (if ($kn | has("settable")) then ($kn.settable | tostring) else "true" end), ($kn.read_in // ""), $s] end
      | join("\u001f")' "$reg" 2>/dev/null)
    why=""
    if ! jq -e --arg l "$lane" 'any(.lanes[]?; .id == $l)' "$reg" >/dev/null 2>&1; then
      eff="-"; why="no lane $lane in the registry"
    elif [ -z "$env" ]; then
      eff="-"; why="lane $lane registers no knob named $k"
    elif [ "$st" = false ]; then
      eff=$(lane_knob "$lane" "$env" "$proj" 2>/dev/null); why="$env is not settable: lane-gate ignores every row for it"
    elif _dd_reads_per_project "$lane" ${script:+"$h/$script"} ${rin:+"$h/$rin"}; then
      eff=$(lane_knob "$lane" "$env" "$proj" 2>/dev/null)
      [ "$eff" = "$val" ] || why="lane-gate gives $eff for project $proj (registry bounds, or an .unlimited row)"
    else
      eff=$(lane_knob "$lane" "$env" 2>/dev/null)
      [ "$eff" = "$val" ] || why="$lane reads $env with no project (${script:-its script}${rin:+, $rin}): the per-project row is never read"
    fi
    if [ -n "$why" ] && [ "$st" != false ] && [ "$eff" != "-" ] \
       && awk -v a="$eff" -v b="$val" 'BEGIN { exit !(a ~ /^-?[0-9.]+$/ && b ~ /^-?[0-9.]+$/ && a + 0 == b + 0) }'; then
      why=""
    fi
    [ -n "$why" ] && printf '%s\t%s\t%s\t%s\n' "$row" "$val" "${eff:--}" "$why"
  done < <(jq -r '(.values // {}) | to_entries[]
      | select((.key | type) == "string")
      | select(.key | test("^lane\\.[a-z0-9-]+\\.[a-z0-9_-]+\\.[a-z0-9_]+$"))
      | select(.key | endswith(".unlimited") | not)
      | [.key, (.value | if . == null then "" elif type == "string" then . else tojson end)] | @tsv' "$cache" 2>/dev/null | sort)
  return 0
}
