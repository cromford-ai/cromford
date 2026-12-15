# shellcheck shell=bash
# gh-identity: app-token
# bin/merge-conductor.d/bh-10235-combined-typecheck.sh — THE COMBINED TYPE
# CHECK BEFORE THE QUEUE (BH-10235). Sourced by bin/merge-conductor.sh (the
# BH-7453 fragment block). It defines functions only.
#
# WHY. Each PR passes its own checks on main, but a set of PRs can be red
# together (#1712 added a test that imports a path #1706 moved). Mergify's
# batch run was the first combined proof, so one bad pair failed the batch.
# This step type-checks the READY candidates together, on main plus the
# project's QUEUED PRs, holds out the first one that turns it red and lets the
# rest enter. It never replaces the queue's own run.
#
#   mc_cct_gate <P> <slug> <num> <head> <key>
#       pr_worker, after the pre-queue gate. Sets CCT_VERDICT to proceed, hold
#       or red. It joins (num, head) to this tick's candidate set and answers
#       from the newest finished run on the main the last tick end fetched.
#       It makes no git and no GitHub read; a held PR gets one comment per
#       (PR, head, collider). red = hold-alone: BLOCKED_HUMAN (the BH-4545
#       prequeue-red shape, so bin/blocked-resolver.sh owns it).
#   mc_cct_tick_end <slug>
#       tick_project, once per project after the PR workers. It settles dead
#       runs, logs each finished run once, prunes old state, and starts ONE
#       detached bin/prequeue-combined.sh run per new candidate set.
#
# OFF unless all of these hold: the knob MC_COMBINED_TYPECHECK is 1 (settings
# row lane.merge-conductor[.<project>].mc_combined_typecheck, fallback 0),
# catalog/combined-typecheck.d/<project>.json exists, the queue provider is
# mergify, and this is not a lane-run machine (MC_ON_MACHINE=1: its state dir
# is not the hub's, so the gate is off there and says so once per head).
#
# STATE, all under $MC_STATE_DIR/combined/<slug_>/:
#   cand.<tick>/<num>   `<num>\t<head>\t<hotfix 0|1>`, one file per PR worker
#   main                the main sha the last tick end fetched (the gate's main)
#   runs/<fp>/          one run per set: candidates, prefix, main, started,
#                       pid, then the engine's verdict.tsv, summary, done,
#                       <num>.errors; `logged` after its queue-log line
#   commented/<num>_<head>_<collider>  one per posted hold comment
#   pending/<num>_<head>   written on the first pending tick of a head; its
#                       mtime is the start of the wait. `.waived` beside it
#                       after the one COMBINED_TYPECHECK_WAIVED line
# THE WAIT BOUND. A head is held pending for at most
# MC_COMBINED_TYPECHECK_TIMEOUT_S seconds (one run's maximum). After that it
# proceeds without a combined verdict; a verdict found later still applies.
# FAIL OPEN. A run that is could-not-run or base-red lets its members proceed;
# a run killed by the timeout is settled to could-not-run by the next tick.

# _mc_cct_knob <ENV> <fallback> — the settings row lane.merge-conductor
#   [.<project>].<env lower> through lane_knob, else the env var, else
#   <fallback>. Rows and fallbacks: mc_combined_typecheck 0,
#   mc_combined_typecheck_timeout_s 1200, mc_combined_typecheck_max_probes 12,
#   mc_combined_typecheck_max_set 10, mc_combined_typecheck_err_lines 20,
#   mc_combined_typecheck_keep_days 7.
_mc_cct_knob() {
  local v=""
  if command -v lane_knob >/dev/null 2>&1; then v=$(lane_knob merge-conductor "$1" "${P:-}" 2>/dev/null); fi
  [ -n "$v" ] || v="${!1:-}"
  case "$v" in ''|*[!0-9]*) v="$2" ;; esac
  printf '%s' "$v"
}

# mc_cct_conf <P> — the path of the project's catalog file; rc 1 when absent.
mc_cct_conf() {
  local f="${MC_H:-${HARNESS:-}}/catalog/combined-typecheck.d/${1:-}.json"
  [ -n "${1:-}" ] && [ -r "$f" ] || return 1
  printf '%s' "$f"
}

# mc_cct_on <P> <provider> — rc 0 when armed. Else MC_CCT_OFF_WHY says why.
mc_cct_on() {
  MC_CCT_OFF_WHY=""
  [ "$(P="${1:-}" _mc_cct_knob MC_COMBINED_TYPECHECK 0)" = 1 ] || { MC_CCT_OFF_WHY=knob; return 1; }
  mc_cct_conf "${1:-}" >/dev/null || { MC_CCT_OFF_WHY=no-catalog; return 1; }
  [ "${2:-}" = mergify ] || { MC_CCT_OFF_WHY=provider; return 1; }
  [ "${MC_ON_MACHINE:-}" = 1 ] && { MC_CCT_OFF_WHY=machine; return 1; }
  return 0
}

_mc_cct_dir() { printf '%s/combined/%s' "$MC_STATE_DIR" "${1//\//_}"; }
# _mc_cct_nums [file...] — `#a,#b` from the first field of each line, `-` for none.
_mc_cct_nums() { awk 'NF {printf "%s#%s", (n++ ? "," : ""), $1} END {if (!n) printf "-"}' "$@"; }

# mc_cct_comment <slug> <num> <head> <collider> <rundir> — ONE comment per
# (PR, head, collider). A failed post writes no marker file: the hold stands
# and the next tick posts again. rc is always 0.
mc_cct_comment() {
  local slug="$1" num="$2" head="$3" col="$4" rd="$5" d mark tmp members rc=0 kind
  d=$(_mc_cct_dir "$slug"); mark="$d/commented/${num}_${head}_${col}"
  [ -e "$mark" ] && return 0
  kind=$(awk -F'\t' -v n="$num" '$1==n {print $3; exit}' "$rd/verdict.tsv" 2>/dev/null)
  # The members before <num> in queue order that are not held themselves.
  members=$(awk -F'\t' 'FNR==NR {v[$1]=$3; next} NF {split($0, a, " "); if (a[1]==n) exit; if (v[a[1]] !~ /^hold/) printf "%s#%s", (c++ ? " + " : ""), a[1]}' \
    n="$num" "$rd/verdict.tsv" "$rd/prefix" "$rd/candidates" 2>/dev/null)
  tmp=$(mktemp "${TMPDIR:-/tmp}/mc-cct-comment.XXXXXX" 2>/dev/null) \
    || { mc_log "$slug#$num COMBINED_TYPECHECK comment NOT posted for ${head:0:8}: no temp file"; return 0; }
  {
    printf '<!-- combined-typecheck:%s:%s:%s -->\n' "$num" "$head" "$col"
    case "$kind" in
      hold-alone)
        printf 'Held out of the merge queue: #%s type-checks red merged onto main %s alone. It does not collide with another PR; the head itself must change.\n' \
          "$num" "$(head -c 12 "$rd/main" 2>/dev/null)" ;;
      hold-conflict)
        if [ "$col" = - ]; then printf 'Held out of the merge queue: #%s does not merge cleanly onto main.\n' "$num"
        else printf 'Held out of the merge queue: #%s does not merge cleanly with #%s on top of main.\n' "$num" "$col"; fi ;;
      *)
        if [ "$col" = - ]; then
          printf 'Held out of the merge queue: main + %s type-checks red when #%s is added. The probe cap stopped the search for the PR it collides with.\n' "${members:-main}" "$num"
        else
          printf 'Held out of the merge queue: main + %s type-checks red when #%s is added. It collides with #%s.\n' "${members:-main}" "$num" "$col"
        fi ;;
    esac
    printf '\n```text\n%s\n```\n' "$(cat "$rd/$num.errors" 2>/dev/null)"
    printf '\nThe rest of the set enters the queue. This PR enters on the first tick its combination type-checks green.\n'
  } > "$tmp"
  command -v mc_use_token >/dev/null 2>&1 && mc_use_token "$slug"
  # gh_rest_comment (bin/lib/gh-rest.sh) owns the POST, as mc_issue_comment
  # does: this fragment makes no direct tracker call (BH-7919 ratchet).
  gh_rest_comment "$slug" "$num" "$tmp" || rc=$?
  rm -f "$tmp"
  if [ "$rc" = 0 ]; then
    mkdir -p "$d/commented" 2>/dev/null && : > "$mark"
    mc_log "$slug#$num COMBINED_TYPECHECK comment posted for ${head:0:8} (collides ${col})"
  else
    mc_log "$slug#$num COMBINED_TYPECHECK comment NOT posted for ${head:0:8} (rc $rc, HTTP ${GH_REST_STATUS:-000}); the hold stands, the next tick posts again"
  fi
  return 0
}

# _mc_cct_find_run <dir> <main> <num> <head> — the newest finished run on
# <main> with a verdict row for <num> <head>. Prints its dir, or nothing.
_mc_cct_find_run() {
  local d="$1" main="$2" num="$3" head="$4" f
  [ -n "$main" ] || return 0
  while IFS= read -r f; do
    f=${f%/done}
    [ "$(head -n1 "$f/main" 2>/dev/null)" = "$main" ] || continue
    awk -F'\t' -v n="$num" -v h="$head" '$1==n && $2==h {f=1} END {exit !f}' "$f/verdict.tsv" 2>/dev/null || continue
    printf '%s' "$f"; return 0
  done < <(ls -1t "$d"/runs/*/done 2>/dev/null)
  return 0
}

# mc_cct_gate <P> <slug> <num> <head> <key> — see the header.
mc_cct_gate() {
  local p="$1" slug="$2" num="$3" head="$4" key="$5" d main rd res kind col why pm bound age
  CCT_VERDICT=proceed
  if ! mc_cct_on "$p" "${PROVIDER:-}"; then
    if [ "$MC_CCT_OFF_WHY" = machine ] && ! mc_attempt_has "cctmachine $key $head" 2>/dev/null; then
      mc_attempt_put "cctmachine $key $head"
      mc_log "$key cct: off (lane-run machine)"
    fi
    return 0
  fi
  d=$(_mc_cct_dir "$slug")
  mkdir -p "$d/cand.${MC_TICK_ID:-notick}" 2>/dev/null \
    && printf '%s\t%s\t%s\n' "$num" "$head" "${HOTFIX_THIS:-0}" > "$d/cand.${MC_TICK_ID:-notick}/$num"
  main=$(head -n1 "$d/main" 2>/dev/null)
  rd=$(_mc_cct_find_run "$d" "$main" "$num" "$head")
  pm="$d/pending/${num}_${head}"
  if [ -z "$rd" ]; then
    # THE WAIT BOUND. A head waits for a finished run for at most one run's
    # timeout. Past it (main moved under every run, or MAX_SET deferred the
    # head) it proceeds: the queue's own run is the proof, as before this gate.
    [ -e "$pm" ] || { mkdir -p "$d/pending" 2>/dev/null && : > "$pm"; }
    bound=$(P="$p" _mc_cct_knob MC_COMBINED_TYPECHECK_TIMEOUT_S 1200)
    age=$(( $(date +%s) - $(stat -c %Y "$pm" 2>/dev/null || date +%s) ))
    if [ "$age" -gt "$bound" ]; then
      if [ ! -e "$pm.waived" ]; then
        : > "$pm.waived"
        mc_log "$key COMBINED_TYPECHECK_WAIVED on ${head:0:8}: no finished run after ${age}s (bound ${bound}s) — it proceeds without a combined verdict"
      fi
      return 0
    fi
    CCT_VERDICT=hold
    mc_ready_why "$key" "$head" combined-typecheck-pending "the combined type check of this tick's READY set on main ${main:0:12} has not finished; it enters on the first tick a finished run says it may"
    return 0
  fi
  rm -f "$pm" "$pm.waived" 2>/dev/null
  res=$(sed -n 's/^result=\([^ ]*\).*/\1/p' "$rd/summary" 2>/dev/null)
  case "$res" in could-not-run|base-red) return 0 ;; esac
  IFS=$'\t' read -r _ _ kind col < <(awk -F'\t' -v n="$num" -v h="$head" '$1==n && $2==h' "$rd/verdict.tsv")
  case "$kind" in
    enter|unchecked) return 0 ;;
    hold-alone)
      CCT_VERDICT=red
      mc_cct_comment "$slug" "$num" "$head" - "$rd"
      why="combined-typecheck-red: red merged onto main ${main:0:12} alone: $(grep -m1 . "$rd/$num.errors" 2>/dev/null | cut -c1-160)"
      mc_log "$key COMBINED_TYPECHECK_RED on ${head:0:8}: type-checks red merged onto main ${main:0:12} alone — not enqueued, handed to bin/blocked-resolver.sh"
      mc_transition "$key" BLOCKED_HUMAN "$why" "$head" "${REVIEWED:-}" "${URL:-}" "${VERDICT:-}" "${MSTATE:-}" "${REC:-}" >/dev/null
      return 0 ;;
    hold|hold-conflict)
      CCT_VERDICT=hold
      mc_cct_comment "$slug" "$num" "$head" "${col:--}" "$rd"
      if [ "$kind" = hold-conflict ]; then why="does not merge cleanly ${col:+with #$col }in the combined set: $(head -n1 "$rd/$num.errors" 2>/dev/null)"
      else why="the combined type check is red when it is added${col:+ (collides with #$col)}: $(grep -m1 . "$rd/$num.errors" 2>/dev/null | cut -c1-160)"; fi
      mc_ready_why "$key" "$head" combined-typecheck "$why"
      return 0 ;;
  esac
  return 0
}

# _mc_cct_fetch <slug> <P> <dir> <num head>... — under the git lock: fetch
# main and every head into the funnel checkout; write <dir>/main. Prints the
# checkout path. rc 1 when any fetch fails.
_mc_cct_fetch() {
  local slug="$1" p="$2" d="$3" wt num head m; shift 3
  mc_funnel_repo "$slug" "$p" || return 1
  wt="$MC_FUNNEL_WT"
  while [ $# -ge 2 ]; do
    num="$1" head="$2"; shift 2
    mc_merge_tree_fetch "$wt" "$MC_REMOTE" "$head" "$num" >/dev/null || { mc_git_auth_clear; return 1; }
  done
  m=$(git -C "$wt" rev-parse --verify -q origin/main 2>/dev/null) || { mc_git_auth_clear; return 1; }
  mc_git_auth_clear
  printf '%s\n' "$m" > "$d/main.tmp" && mv -f "$d/main.tmp" "$d/main"
  printf '%s' "$wt"
}

# _mc_cct_settle <rundir> <why> — a run with no done becomes could-not-run.
_mc_cct_settle() {
  local rd="$1" n h
  : > "$rd/verdict.tsv"
  while read -r n h; do [ -n "$n" ] && printf '%s\t%s\tenter\t-\n' "$n" "$h" >> "$rd/verdict.tsv"; done < "$rd/candidates"
  printf 'result=could-not-run runs=0 secs=%s main=%s set=%s prefix=%s why=%s\n' \
    "$(( $(date +%s) - $(stat -c %Y "$rd/started" 2>/dev/null || date +%s) ))" "$(head -c 12 "$rd/main" 2>/dev/null)" \
    "$(_mc_cct_nums "$rd/candidates")" "$(_mc_cct_nums "$rd/prefix")" "$2" > "$rd/summary"
  : > "$rd/done"
}

# mc_cct_prune <dir> — remove run dirs, cand dirs, comment and pending marks older
# than MC_COMBINED_TYPECHECK_KEEP_DAYS days.
mc_cct_prune() {
  local d="$1" days
  days=$(_mc_cct_knob MC_COMBINED_TYPECHECK_KEEP_DAYS 7)
  [ -d "$d" ] || return 0
  find "$d/runs" -mindepth 1 -maxdepth 1 -type d -mtime +"$days" -exec rm -rf {} + 2>/dev/null
  find "$d" -mindepth 1 -maxdepth 1 -type d -name 'cand.*' -mtime +"$days" -exec rm -rf {} + 2>/dev/null
  find "$d/commented" -mindepth 1 -maxdepth 1 -type f -mtime +"$days" -delete 2>/dev/null
  find "$d/pending" -mindepth 1 -maxdepth 1 -type f -mtime +"$days" -delete 2>/dev/null
  return 0
}

# _mc_cct_log_runs <slug> <dir> — ONE queue-log line per finished run.
_mc_cct_log_runs() {
  local slug="$1" d="$2" f rd fp s held
  for f in "$d"/runs/*/done; do
    [ -e "$f" ] || continue
    rd=${f%/done}; [ -e "$rd/logged" ] && continue
    fp=${rd##*/}; s=$(head -n1 "$rd/summary" 2>/dev/null)
    held=$(awk -F'\t' '$3 ~ /^hold/ {printf "%s#%s%s", (n++?",":""), $1, ($4!="-" ? "(collides #" $4 ")" : "(" $3 ")")}' "$rd/verdict.tsv" 2>/dev/null)
    mc_log "$slug COMBINED_TYPECHECK set=${fp:0:12} main=$(head -c 12 "$rd/main" 2>/dev/null) candidates=$(_mc_cct_nums "$rd/candidates" 2>/dev/null) prefix=$(_mc_cct_nums "$rd/prefix" 2>/dev/null) result=$(sed -n 's/^result=\([^ ]*\).*/\1/p' <<<"$s") runs=$(sed -n 's/.* runs=\([0-9]*\).*/\1/p' <<<"$s") secs=$(sed -n 's/.* secs=\([0-9]*\).*/\1/p' <<<"$s") held=${held:--}$(sed -n 's/.* \(why=[^ ]*\).*/ \1/p' <<<"$s")"
    : > "$rd/logged"
  done
}

# _mc_cct_fetch_failed <slug> <dir> <prefix rows> <"num head">... — the fetch
# failed. $d/main is kept, so a hold made on that main stays held; only the
# candidates with no verdict on it settle could-not-run (they proceed). The
# first failure writes $d/fetchfail. When the fetch has failed for longer than
# one run's timeout (MC_COMBINED_TYPECHECK_TIMEOUT_S), or there is no main yet,
# the whole set settles could-not-run on main "-": no hold outlives the bound.
_mc_cct_fetch_failed() {
  local slug="$1" d="$2" prefix_rows="$3" main bound age c n h fp rd; shift 3
  local -a keep=()
  main=$(head -n1 "$d/main" 2>/dev/null)
  [ -e "$d/fetchfail" ] || : > "$d/fetchfail"
  bound=$(_mc_cct_knob MC_COMBINED_TYPECHECK_TIMEOUT_S 1200)
  age=$(( $(date +%s) - $(stat -c %Y "$d/fetchfail" 2>/dev/null || date +%s) ))
  if [ -z "$main" ] || [ "$main" = - ] || [ "$age" -gt "$bound" ]; then
    main=-; printf -- '-\n' > "$d/main"; keep=("$@")
  else
    for c in "$@"; do
      read -r n h <<<"$c"
      [ -n "$(_mc_cct_find_run "$d" "$main" "$n" "$h")" ] || keep+=("$c")
    done
    mc_log "$slug COMBINED_TYPECHECK fetch failed (${age}s of ${bound}s): verdicts stay on main ${main:0:12}; ${#keep[@]} head(s) with no verdict proceed"
  fi
  [ "${#keep[@]}" -gt 0 ] || return 0
  fp=$(printf '%s\n' fetch "$main" "$prefix_rows" "${keep[@]}" | sha256sum | cut -c1-40)
  rd="$d/runs/$fp"
  [ -e "$rd/done" ] && return 0
  mkdir -p "$rd" && printf '%s\n' "$main" > "$rd/main" && printf '%s\n' "${keep[@]}" > "$rd/candidates" \
    && printf '%s' "${prefix_rows:+$prefix_rows$'\n'}" > "$rd/prefix" && : > "$rd/started" && _mc_cct_settle "$rd" fetch
  _mc_cct_log_runs "$slug" "$d"
  return 0
}

# mc_cct_tick_end <slug> — see the header.
mc_cct_tick_end() {
  local slug="$1" d c rd pid live=0 n fp main wt frc conf cmd setup spaths runner maxset deferred=0 lock prefix_rows
  local -a cands=() heads=()
  mc_cct_on "${P:-}" "${PROVIDER:-}" || return 0
  d=$(_mc_cct_dir "$slug"); mkdir -p "$d/runs" 2>/dev/null || return 0
  # Dead runs: started, no done, pid gone (the timeout killed it, or the box
  # restarted) -> could-not-run, so its members proceed.
  for rd in "$d"/runs/*/; do
    rd=${rd%/}; [ -e "$rd/started" ] && [ ! -e "$rd/done" ] || continue
    pid=$(cat "$rd/pid" 2>/dev/null)
    if [ -n "$pid" ] && kill -0 "$pid" 2>/dev/null; then live=1; continue; fi
    _mc_cct_settle "$rd" timeout
  done
  _mc_cct_log_runs "$slug" "$d"
  mc_cct_prune "$d"
  c="$d/cand.${MC_TICK_ID:-notick}"
  [ -d "$c" ] || return 0
  # Queue order: hotfix first, then PR number ascending. QUEUED rows are the
  # prefix, never candidates.
  prefix_rows=$(awk -F'\t' -v s="$slug#" 'index($1, s) == 1 && $2 == "QUEUED" { n = substr($1, length(s) + 1); if (n ~ /^[0-9]+$/ && $4 ~ /^[0-9a-f]{40}$/) print n " " $4 }' "$MC_ROWS" 2>/dev/null | sort -n -k1,1)
  maxset=$(_mc_cct_knob MC_COMBINED_TYPECHECK_MAX_SET 10)
  while IFS=$'\t' read -r n h hf; do
    [ -n "$n" ] || continue
    awk -v n="$n" '$1==n {f=1} END {exit !f}' <<<"$prefix_rows" && continue
    if [ "${#cands[@]}" -ge "$maxset" ]; then deferred=$((deferred + 1)); continue; fi
    cands+=("$n $h")
  done < <(cat "$c"/* 2>/dev/null | awk -F'\t' '{print ($3=="1"?0:1) "\t" $0}' | sort -t$'\t' -k1,1n -k2,2n | cut -f2-)
  rm -rf "$c"
  [ "${#cands[@]}" -gt 0 ] || return 0
  [ "$live" = 1 ] && return 0
  for n in "${cands[@]}"; do heads+=($n); done
  while read -r n h; do [ -n "$n" ] && heads+=("$n" "$h"); done <<<"$prefix_rows"
  local MC_GIT_LOCK_WAIT="${MC_GIT_LOCK_WAIT:-180}"
  command -v pq_knob >/dev/null 2>&1 && MC_GIT_LOCK_WAIT=$(pq_knob MC_PREQUEUE_GIT_LOCK_WAIT_S)
  wt=$(mc_git_locked "$P" _mc_cct_fetch "$slug" "$P" "$d" "${heads[@]}"); frc=$?
  if [ "$frc" = 99 ]; then
    # The git lock is busy: no fetch, no run, and $d/main is not touched, so
    # every finished verdict stays keyed to the main it was made on. The next
    # tick tries again; a head with no verdict is released by the wait bound.
    mc_log "$slug COMBINED_TYPECHECK lock busy: no fetch this tick, verdicts stay on main $(head -c 12 "$d/main" 2>/dev/null); the next tick tries again"
    return 0
  fi
  if [ "$frc" != 0 ]; then _mc_cct_fetch_failed "$slug" "$d" "$prefix_rows" "${cands[@]}"; return 0; fi
  rm -f "$d/fetchfail" 2>/dev/null
  main=$(head -n1 "$d/main")
  fp=$(printf '%s\n' "$main" "$prefix_rows" "${cands[@]}" | sha256sum | cut -c1-40)
  rd="$d/runs/$fp"
  [ -e "$rd" ] && return 0
  conf=$(mc_cct_conf "$P") || return 0
  cmd=$(jq -r '.cmd // empty' "$conf" 2>/dev/null); setup=$(jq -r '.setup // empty' "$conf" 2>/dev/null)
  runner=$(jq -r '.runner // "local"' "$conf" 2>/dev/null)
  # setup_paths: the tracked paths whose change makes a probe pay the setup
  # again (project-3: the lockfile and prisma/, because the setup generates the
  # Prisma client). Absent = the engine default, the lockfiles.
  spaths=$(jq -r '(.setup_paths // []) | map(strings) | join(" ")' "$conf" 2>/dev/null)
  mkdir -p "$rd" || return 0
  printf '%s\n' "$main" > "$rd/main"
  printf '%s\n' "${cands[@]}" > "$rd/candidates"
  printf '%s' "${prefix_rows:+$prefix_rows$'\n'}" > "$rd/prefix"
  date +%s > "$rd/started"
  if [ -z "$cmd" ]; then _mc_cct_settle "$rd" no-cmd; return 0; fi
  lock="$MC_H/locks/cct-${slug//\//_}.lock"; mkdir -p "$MC_H/locks" 2>/dev/null
  # Detached twice: setsid puts the run in its own session, and the ( ... & )
  # makes it a child of init, never of this tick, so no wait in the tick can
  # sit on it. The pid is the timeout's (setsid does not fork when it is not a
  # group leader). The flock -n is the dedupe: a second runner exits at once.
  ( setsid bash -c 'exec 9>>"$1"; flock -n 9 || exit 0; shift; exec timeout -k 10 "$@"' _ "$lock" \
      "$(_mc_cct_knob MC_COMBINED_TYPECHECK_TIMEOUT_S 1200)" "$MC_H/bin/prequeue-combined.sh" --run \
      --repo "$wt" --main "$main" --prefix "$rd/prefix" --candidates "$rd/candidates" \
      --cmd "$cmd" ${setup:+--setup "$setup"} ${spaths:+--setup-paths "$spaths"} --runner "$runner" --out "$rd" \
      --max-probes "$(_mc_cct_knob MC_COMBINED_TYPECHECK_MAX_PROBES 12)" \
      --err-lines "$(_mc_cct_knob MC_COMBINED_TYPECHECK_ERR_LINES 20)" \
      </dev/null >"$rd/engine.log" 2>&1 &
    echo "$!" > "$rd/pid" )
  mc_log "$slug COMBINED_TYPECHECK_START set=${fp:0:12} main=${main:0:12} candidates=$(_mc_cct_nums "$rd/candidates") prefix=$(_mc_cct_nums "$rd/prefix") deferred=$deferred"
  return 0
}
