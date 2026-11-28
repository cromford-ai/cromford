#!/bin/bash
# gh-identity: app-token
# bin/lib/mc-prequeue.d/dispatch.sh — the pre-queue gate's resolver (BH-4548,
# #4545 child 2). Sourced by bin/lib/mc-prequeue.sh's hook loop, never executed.
#
# pq_resolve is the tracer's hook: on a miss or a pending entry for (PR, head,
# main) it dispatches .github/workflows/prequeue-gate.yml on the repo, and on a
# later tick reads that run's ONE prequeue-verdict annotation back into the
# cache. Its LAST stdout line is its word: proceed, hold, or red (with
# PQ_SUITES and PQ_MAIN set).
#
# Only a run that concluded success AND carries exactly one annotation that
# parses with PQ_VERDICT_RE AND names this head and this main becomes a verdict.
# Everything else is could-not-run: written with `alerted` in one atomic write,
# then one warn alert, then hold (BH-9919, knob MC_PREQUEUE_CNR_HOLD, default 1:
# a could-not-run record is not a pass; 0 = proceed, the rule before). The
# tracer never asks the hook again about a could-not-run key, so the alert
# fires once per (head, main), and the tracer holds that key on every later
# tick. The next main is a new key and a new run.
#
# A repo without the workflow proceeds silently (one probe per repo per tick).
# The root is MC_H; without it nothing is written and the answer is proceed.
#
# MAIN MOVED (BH-5572, knob MC_PREQUEUE_REUSE, default 1). On a miss, a
# verdict on the same (PR, head) for an older main still counts while it is
# younger than MC_PREQUEUE_FRESH_S, aged from when the conductor READ it (the
# file's mtime: pq_settle writes a terminal entry once). A red parks. Any other
# word counts only if the head still merges into main (pq_merge_test): clean
# proceeds, a conflict answers rebase, no answer falls back to the 0 rule. A
# head the conductor will refuse this tick anyway (pq_dispatch_veto) is not
# dispatched: the answer is defer. One PREQUEUE log line per decision.
# 0 = the rule before BH-5572: verdicts aged from dispatch, no merge test, no
# veto.
#
# FRESH AGAINST MAIN (BH-6335, knob MC_PREQUEUE_FRESH_COMMITS, default 3). A
# non-red verdict for an OLDER main counts, under either rule above, only when
# that main is at most K commits behind the current main (pq_main_behind: one
# compare read per pair, none for the same sha). More than K, a diverged pair,
# or a compare that cannot be read: the candidate is skipped with one
# `PREQUEUE reuse ... -> stale-commits behind=<n|unreadable> k=<K>` line, and
# with no other candidate the head is dispatched again and held. A red parks at
# any distance, as before. An older main's could-not-run is never a candidate
# while MC_PREQUEUE_CNR_HOLD is on (BH-9919): it proves nothing for this main.
#
# BEFORE A NEW RUN (BH-6924). On a miss that no fresh rule answered, a run any
# worker dispatched for this exact key is adopted (mc-prequeue.d/adopt.sh), and
# then, past the sibling hold, an older main's green may be reused by impact
# set (mc-prequeue.d/impact-reuse.sh). Only then the veto and the dispatch.
#
# THE CALLS (BH-7029). Each read and write here runs through pq_call
# (mc-prequeue.d/call-bound.sh) as resolve/<name>: wf-probe, settle, compare,
# merge-test, adopt, impact-reuse, veto, and dispatch (a write). Once the
# gate's call budget passed (pq_over), a settle that read nothing holds before
# the deadline rule, and nothing is dispatched: a read the budget killed never
# becomes a could-not-run record or an alert.
#
# ONE RUN PER KEY, READ BY MAIN (BH-8152, knobs MC_PREQUEUE_MAIN_RUNS and
# MC_PREQUEUE_MAIN_RUNS_PAGE). pq_read_run finds its run in the runs of the
# title's main (mc-prequeue.d/main-runs.sh) before the 30 newest, so a run past
# them is read on time. A plain-gate pq_dispatch reads that list again, with no
# memo, under its lock, before it pays: a run with the exact title in any state
# is recorded `pending <created> <run_id>` and answers rc 3, with one
# `PREQUEUE dedup ... -> no-dispatch` line. A failed read dispatches as before
# (one `-> read-failed, dispatched` line). A named-suites run is never deduped.
#
# PARK AFTER REDS (BH-10022, knob MC_PREQUEUE_PARK_AFTER_REDS, default 2, 0 =
# off). On a miss that no fresh rule answered, a head whose newest verdict is a
# red, with N reds on the same why (invariant id) on N different mains, answers
# red from the newest of them and is not dispatched again (pq_park_reds). One
# `PREQUEUE park` line names the why, the count and the mains. A new head sha
# has no entries, so a new commit wakes it.

PQ_WF=prequeue-gate.yml
PQ_VERDICT_RE='^(green|red|no-selection|conflict|could-not-run) main=([0-9a-f]{40}) head=([0-9a-f]{40}) suites=([^ ]*)( why=[^ ]+)?$'

# pq_run_title <num> <head> <main> — the workflow's run-name for that key.
pq_run_title() { printf 'prequeue pr=%s head=%s main=%s' "$1" "$2" "$3"; }

# pq_wf_present <slug> — sets _pq_wf to yes, no (404) or unknown (any other
#   failure, not memoised). The answer is memoised per tick in MC_TICK_DIR.
pq_wf_present() {
  local slug="$1" memo="" raw="" rc=0
  [ -n "${MC_TICK_ID:-}" ] && memo="$MC_TICK_DIR/$(mc_safe_name "$MC_TICK_ID").pq-wf.${slug//\//_}"
  if [ -n "$memo" ] && [ -r "$memo" ]; then read -r _pq_wf < "$memo"; return 0; fi
  mc_rest_var raw gh_rest GET "repos/$slug/actions/workflows/$PQ_WF" || rc=$?
  case "$rc" in 0) _pq_wf=yes ;; 44) _pq_wf=no ;; *) _pq_wf=unknown; return 0 ;; esac
  [ -n "$memo" ] && mkdir -p "$MC_TICK_DIR" 2>/dev/null && printf '%s\n' "$_pq_wf" > "$memo" 2>/dev/null
  return 0
}

# pq_dispatch <slug> <num> <head> <main> [suites] [fp] — rc 0 dispatched, 3
#   someone else holds or already wrote this key, 4 the pending entry could not
#   be written (nothing dispatched), 1 the dispatch was refused (recorded
#   could-not-run, alerted). pending is on disk BEFORE the call. fp is the
#   pq_key suffix for a named-suites run (BH-4550), so it never lands on the
#   plain gate's key.
pq_dispatch() {
  local slug="$1" num="$2" head="$3" main="$4" suites="${5:-}" path lk now
  path=$(pq_key "$slug" "$num" "$head" "$main" "${6:-}"); now=$(date +%s)
  lk="$MC_H/locks/prequeue-${slug//\//_}-$num-$head.lock"
  mkdir -p "${lk%/*}" 2>/dev/null; { : >> "$lk"; } 2>/dev/null || return 4
  (
    flock -n 9 || exit 3
    [ -n "$(pq_cache_get "$path")" ] && ! pq_cnr_stale "$path" && exit 3
    # BH-8152: the same title already has a run on this main: read it, never pay again.
    if [ -z "$suites" ] && declare -F pq_main_run_find >/dev/null; then
      local r="" rrc=0 rid rst rat
      r=$(pq_main_run_find "$slug" "$(pq_run_title "$num" "$head" "$main")" fresh) || rrc=$?
      read -r rid rst _ rat <<<"$r"
      # BH-9919: a could-not-run retry never takes the run that failed (PQ_CNR_FLOOR).
      if [ "$rrc" = 0 ] && [[ "$rid" =~ ^[0-9]+$ ]] && [[ "$rat" =~ ^[0-9]+$ ]] && [ "$rat" -gt 0 ] && [ "$rat" -ge "${PQ_CNR_FLOOR:-0}" ]; then
        pq_cnr_rearm "$path"
        pq_cache_put "$path" pending "$rat" "$rid" "" || exit 4
        mc_log "PREQUEUE dedup #$num head=${head:0:12} main=${main:0:12} run=$rid status=$rst -> no-dispatch"
        exit 3
      fi
      [ "$rrc" = 75 ] && mc_log "PREQUEUE dedup #$num head=${head:0:12} main=${main:0:12} -> read-failed, dispatched"
    fi
    pq_cnr_rearm "$path"
    pq_cache_put "$path" pending "$now" - "" || exit 4
    mc_use_token "$slug"
    args=(-f "pr=$num" -f "head=$head" -f "main=$main"); [ -n "$suites" ] && args+=(-f "suites=$suites")
    # shellcheck disable=SC2207
    [ -z "$suites" ] && declare -F pq_invariants_args >/dev/null && args+=($(pq_invariants_args))
    # shellcheck disable=SC2207
    [ -z "$suites" ] && declare -F pq_learned_args >/dev/null && args+=($(pq_learned_args))
    # shellcheck disable=SC2207
    [ -z "$suites" ] && declare -F pq_impact_args >/dev/null && args+=($(pq_impact_args))
    gh workflow run "$PQ_WF" -R "$slug" --ref main "${args[@]}" >/dev/null 2>&1 && exit 0
    pq_cache_put "$path" could-not-run "$now" dispatch-refused "" alerted
    exit 1
  ) 9>"$lk"
}

# pq_parse_verdict <message> <head> <main> — "<verdict> <suites|-> [why]" for a
#   message about exactly this key, else "could-not-run - <why>".
pq_parse_verdict() {
  local v su why
  [[ "$1" =~ $PQ_VERDICT_RE ]] || { echo "could-not-run - malformed"; return 0; }
  v="${BASH_REMATCH[1]}"; su="${BASH_REMATCH[4]}"; why="${BASH_REMATCH[5]# why=}"
  [ "${BASH_REMATCH[3]}" = "$2" ] || { echo "could-not-run - stale-head"; return 0; }
  [ "${BASH_REMATCH[2]}" = "$3" ] || { echo "could-not-run - stale-main"; return 0; }
  [ "$v" = red ] && [ -z "$su" ] && { echo "could-not-run - red-without-suites"; return 0; }
  echo "$v ${su:--}${why:+ $why}"
}

# pq_read_run <slug> <title> [<path>] — "<verdict> <run_id> <suites|-> [why]"
#   once the run titled exactly <title> completed; nothing while it has not (or
#   does not exist). rc 75 when a read failed. Given a cache path and a parsed
#   verdict, it also writes the invariant evidence next to it (BH-5439):
#   <path>.why (a red's why), <path>.fail (one `### <id>` block per
#   prequeue-invariant-fail message) and <path>.timing (the timing line, then
#   each slow line), and logs one PREQUEUE_INVARIANTS line per timing sidecar.
#   A sidecar that cannot be written is one log line; the verdict stands.
pq_read_run() {
  local slug="$1" t="$2" path="${3:-}" raw="" id st concl jid msgs='[]' n v
  local head main num why fail timing
  # BH-8152: the runs of the title's main first; the 30 newest on a miss.
  # BH-9919: PQ_RUN_FLOOR (a could-not-run retry, pq_settle) skips runs
  # created before it: the run that failed is never read again.
  local ca fl="${PQ_RUN_FLOOR:-0}"; [[ "$fl" =~ ^[0-9]+$ ]] || fl=0
  declare -F pq_main_run_find >/dev/null && read -r id st concl ca <<<"$(pq_main_run_find "$slug" "$t")"
  [ -n "${id:-}" ] && [ "$fl" -gt 0 ] && { [[ "${ca:-}" =~ ^[0-9]+$ ]] && [ "$ca" -ge "$fl" ] || id=""; }
  if [ -z "${id:-}" ]; then
    mc_rest_var raw gh_rest GET "repos/$slug/actions/workflows/$PQ_WF/runs?event=workflow_dispatch&per_page=30" || return 75
    read -r id st concl <<<"$(jq -r --arg t "$t" --argjson f "$fl" '[.workflow_runs[]? | select(.display_title == $t)
      | select(((.created_at // "") | (try fromdateiso8601 catch 0)) >= $f)]
      | sort_by(.created_at) | last // empty | "\(.id) \(.status) \(.conclusion // "-")"' <<<"$raw" 2>/dev/null)"
  fi
  [ -n "$id" ] && [ "$st" = completed ] || return 0
  [ "$concl" = success ] || { echo "could-not-run $id - $concl"; return 0; }
  mc_rest_var raw gh_rest GET "repos/$slug/actions/runs/$id/jobs" || return 75
  for jid in $(jq -r '.jobs[]?.id // empty' <<<"$raw" 2>/dev/null); do
    mc_rest_var raw gh_rest GET "repos/$slug/check-runs/$jid/annotations" || return 75
    msgs=$(jq -c --argjson a "$msgs" '$a + [.[]? | select(.title | IN("prequeue-verdict", "prequeue-invariant-timing",
      "prequeue-invariant-fail", "prequeue-invariant-slow")) | {title, message}]' <<<"$raw" 2>/dev/null) || return 75
  done
  n=$(jq '[.[] | select(.title == "prequeue-verdict")] | length' <<<"$msgs")
  [ "$n" = 1 ] || { echo "could-not-run $id - annotation-count-$n"; return 0; }
  head="${t#* head=}"; head="${head%% *}"; main="${t##* main=}"; num="${t#* pr=}"; num="${num%% *}"
  read -r st raw concl <<<"$(pq_parse_verdict "$(jq -r '.[] | select(.title == "prequeue-verdict") | .message' <<<"$msgs")" "$head" "$main")"
  if [ -n "$path" ] && [ "$st" != could-not-run ]; then
    why=""; [ "$st" = red ] && why="$concl"
    fail=$(jq -r '.[] | select(.title == "prequeue-invariant-fail") | .message
      | (index(": ") // -1) as $i | if $i < 0 then "### \(.)\n" else "### \(.[:$i])\n\(.[$i + 2:])\n" end' <<<"$msgs" 2>/dev/null)
    timing=$(jq -r '([.[] | select(.title == "prequeue-invariant-timing") | .message] | first // empty) as $t
      | if $t then ([$t] + [.[] | select(.title == "prequeue-invariant-slow") | .message]) | .[] else empty end' <<<"$msgs" 2>/dev/null)
    for v in why fail timing; do
      [ -n "${!v}" ] || continue
      printf '%s\n' "${!v}" > "$path.$v.tmp.$$" 2>/dev/null && mv -f "$path.$v.tmp.$$" "$path.$v" 2>/dev/null \
        || { rm -f "$path.$v.tmp.$$" 2>/dev/null; mc_log "$slug#$num prequeue: could not write the .$v sidecar for ${head:0:8} on main ${main:0:12}"; v=""; }
      [ "$v" = timing ] && mc_log "$slug#$num PREQUEUE_INVARIANTS head ${head:0:8} main ${main:0:12}: ${timing%%$'\n'*}"
    done
  fi
  echo "$st $id $raw${concl:+ $concl}"
}

# pq_alert <slug> <num> <url> <head> <main> <why> [word] — the one warn alert
#   for a could-not-run key. Only ever called right after the write that set
#   alerted. <word> is `hold` when the caller holds the head (BH-9919); any
#   other value says it was enqueued without the gate.
pq_alert() {
  local tail=": enqueued without it, the batch is the backstop"
  [ "${7:-}" = hold ] && tail=": held, not queue-ready; asked again when main moves"
  [ -x "$MC_H/bin/lane-alert.sh" ] || { mc_log "$1#$2 prequeue gate could-not-run ($6), no lane-alert.sh to say so"; return 0; }
  "$MC_H/bin/lane-alert.sh" --severity warn merge-conductor \
    "$1#$2 prequeue gate could-not-run on head ${4:0:12} main ${5:0:12} ($6)$tail: $3" >/dev/null 2>&1 || true
}

# pq_cnr_word — `hold` while MC_PREQUEUE_CNR_HOLD is on (BH-9919), else `proceed`.
# fallback 1: settings row lane.merge-conductor[.<project>].mc_prequeue_cnr_hold (catalog/lanes.d/merge-conductor.knobs.d/MC_PREQUEUE_CNR_HOLD.json); unset or not a whole number reads "" here, which is not 0, so on
pq_cnr_word() { if [ "$(pq_knob MC_PREQUEUE_CNR_HOLD)" != 0 ]; then echo hold; else echo proceed; fi; }

# pq_settle <slug> <num> <url> <head> <main> <path> <dispatched_at> — one
#   pending entry to its word, in _pq_word (red also sets PQ_SUITES, PQ_MAIN).
pq_settle() {
  local slug="$1" num="$2" url="$3" head="$4" main="$5" path="$6" at="$7" line="" v id su why
  _pq_word=hold
  # BH-8327: a head that joined a group is read from the group run
  # (mc-prequeue.d/group.sh), once per group, never from a per-head run.
  if [ -r "$path.group" ] && declare -F pq_group_read >/dev/null; then
    line=$(pq_group_read "$slug" "$num" "$head" "$main" "$path")
  else
    local PQ_RUN_FLOOR=0; [ -r "$path.cnrfloor" ] && read -r PQ_RUN_FLOOR < "$path.cnrfloor"
    line=$(pq_read_run "$slug" "$(pq_run_title "$num" "$head" "$main")" "$path")
  fi
  # BH-7029: a read the call budget killed is no answer and no deadline: hold.
  pq_over && return 0
  case "$at" in ''|*[!0-9]*) at=0 ;; esac
  if [ -z "$line" ]; then
    [ $(( $(date +%s) - at )) -lt "$(pq_knob MC_PREQUEUE_DEADLINE_S)" ] && return 0
    line="could-not-run - - deadline"
  fi
  read -r v id su why <<<"$line"
  [ "$su" = - ] && su=""
  _pq_word=proceed
  if [ "$v" = could-not-run ]; then
    why="${why:-unknown}"; [ "$id" != - ] && why="$why, run $id"
    # BH-9919: a could-not-run record is not a pass. The hold is decided
    # before the write; the write, its alerted flag and the one alert are as
    # before.
    _pq_word=$(pq_cnr_word)
    [ "$_pq_word" = hold ] && PQ_WHY=$(pq_cnr_why "$head" "$main" "${why%%,*}")
    if pq_cache_put "$path" could-not-run "$at" "${why%%,*}" "" alerted; then pq_alert "$slug" "$num" "$url" "$head" "$main" "$why" "$_pq_word"
    else mc_log "$slug#$num prequeue: could not record could-not-run for ${head:0:8} on main ${main:0:12} ($why)"; fi
    return 0
  fi
  pq_cache_put "$path" "$v" "$at" "$id" "$su" \
    || mc_log "$slug#$num prequeue: could not record $v for ${head:0:8} on main ${main:0:12}"
  [ "$v" = red ] && { PQ_SUITES="$su"; PQ_MAIN="$main"; _pq_word=red; }
  return 0
}

# pq_prune — at most once per tick: cache entries older than 7 days go.
pq_prune() {
  local m
  [ -n "${MC_TICK_ID:-}" ] && [ -n "${MC_TICK_DIR:-}" ] && [ -n "${MC_STATE_DIR:-}" ] || return 0
  mkdir -p "$MC_TICK_DIR" 2>/dev/null
  m="$MC_TICK_DIR/$(mc_safe_name "$MC_TICK_ID").pq-pruned"
  ( set -C; : > "$m" ) 2>/dev/null || return 0
  [ -d "$MC_STATE_DIR/prequeue" ] && find "$MC_STATE_DIR/prequeue" -type f -mtime +7 -delete 2>/dev/null
  return 0
}

# pq_merge_test <slug> <num> <head> — rc 0 the head merges clean into main,
#   1 it conflicts (stdout: the paths), 2 this tick cannot tell (stdout: why),
#   3 the project's git lock was busy (stdout: why; BH-7376): the caller holds
#   and asks next run, and never pays for a dispatch a reuse would cover.
#   mc_merge_tree fetches origin/main in this call, so the main it tests is the
#   one pq_gate read or a newer one, never an older one.
pq_merge_test() {
  local out rc=0
  [ "${MC_MERGE_TREE:-1}" != 0 ] || { printf 'merge test off, MC_MERGE_TREE=0'; return 2; }
  declare -F mc_merge_tree >/dev/null && declare -F mc_git_locked >/dev/null && [ -n "${P:-}" ] \
    || { printf 'no merge test in this shell'; return 2; }
  out=$(mc_git_locked "$P" mc_merge_tree "$1" "$P" "$3" "$2" 2>/dev/null) || rc=$?
  out=$(printf '%s' "$out" | tr '\n' ' '); out="${out% }"
  case "$rc" in
    0) return 0 ;;
    1) printf '%s' "$out"; return 1 ;;
    99) printf 'the git lock for %s was busy' "$P"; return 3 ;;
    *) printf '%s' "${out:-mc_merge_tree rc $rc}"; return 2 ;;
  esac
}

# pq_bg_issue — the issue the block gate reads beside the PR, by the READY
#   arm's own rule: only on an Issues board (fleet.conf board prefix `-`).
#   P, REC and BR are the READY arm's variables, read the way pq_knob reads P.
pq_bg_issue() {
  [ -n "${P:-}" ] && [ -n "${MC_H:-}" ] && declare -F mc_issue_of >/dev/null || return 0
  [ "$("$MC_H/bin/fleet-conf.sh" "$P" board_prefix 2>/dev/null)" = "-" ] || return 0
  mc_issue_of "${REC:-}" "${BR:-}"
}

# pq_dispatch_veto <slug> <num> <url> <head> — rc 0 and a reason on stdout
#   when a READY check after the gate will refuse this head this tick, so a
#   dispatch could never lead to an enqueue: a standing BLOCK, or a lead PR
#   with no lead MERGE row. A read that fails (rc 2) is no veto.
pq_dispatch_veto() {
  local rc=0
  if declare -F bg_scan_read >/dev/null && declare -F bg_enforce >/dev/null && bg_enforce; then
    ( bg_scan_read "$1" "$2" "$3" "$4" "$(pq_bg_issue)" ) >/dev/null 2>&1 || rc=$?
    [ "$rc" = 1 ] && { printf 'standing BLOCK on the thread'; return 0; }
  fi
  rc=1
  if declare -F to_lead_merge_hold >/dev/null; then
    ( to_lead_merge_hold "$1" "$2" "$4" "" ) >/dev/null 2>&1; rc=$?
    [ "$rc" = 0 ] && { printf 'lead PR waiting on a lead MERGE row'; return 0; }
  fi
  return 1
}

# pq_main_behind <slug> <verdict-main> <main> — prints how many commits <main>
#   has that <verdict-main> lacks, and sets _pq_bn to it: 0 for the same sha
#   with no read, else one compare read (memoised per pair in _pq_behind for
#   this pq_resolve call, so call it in this shell, not in a $( )).
#   rc 1, nothing printed and _pq_bn empty when the read fails (rc 75 too), the
#   pair diverged or main is behind, or the answer is not a whole number.
pq_main_behind() {
  local slug="$1" vm="$2" m="$3" raw="" st n
  _pq_bn=""
  [ "$vm" = "$m" ] && { _pq_bn=0; echo 0; return 0; }
  # Outside pq_resolve there is no memo: a local one keeps the subscript a string.
  declare -p _pq_behind >/dev/null 2>&1 || local -A _pq_behind=()
  if [ -n "${_pq_behind[$vm.$m]+x}" ]; then n="${_pq_behind[$vm.$m]}"
  else
    n=""
    if mc_rest_var raw gh_rest GET "repos/$slug/compare/$vm...$m?per_page=1"; then
      read -r st n <<<"$(jq -r '"\(.status // "-") \(.ahead_by // "-")"' <<<"$raw" 2>/dev/null)"
      case "$st" in ahead|identical) ;; *) n="" ;; esac
      case "$n" in ''|*[!0-9]*) n="" ;; esac
    fi
    _pq_behind[$vm.$m]="$n"
  fi
  [ -n "$n" ] || return 1
  _pq_bn="$n"; echo "$n"
}

# pq_fresh_ok <slug> <num> <head> <verdict-main> <main> <age> <verdict> — rc 0
#   when a non-red candidate's main is at most MC_PREQUEUE_FRESH_COMMITS behind;
#   else one stale-commits log line and rc 1. A red is always rc 0. Inside
#   pq_resolve the answer is memoised per verdict main in _pq_fok, so the
#   dispatch-time and the read-time pass log a stale candidate once.
pq_fresh_ok() {
  local b k
  [ "$7" = red ] && return 0
  declare -p _pq_fok >/dev/null 2>&1 || local -A _pq_fok=()
  [ -n "${_pq_fok[$4]+x}" ] && return "${_pq_fok[$4]}"
  k=$(pq_knob MC_PREQUEUE_FRESH_COMMITS)
  if pq_call compare pq_main_behind "$1" "$4" "$5" >/dev/null && [ "$_pq_bn" -le "$k" ]; then _pq_fok[$4]=0; return 0; fi
  b="$_pq_bn"
  pq_reuse_log "$2" "$3" "$4" "$5" "$6" "$7" "stale-commits behind=${b:-unreadable} k=$k"
  _pq_fok[$4]=1
  return 1
}

# pq_park_reds <num> <head> <main> <pre> — rc 0 when this head is parked
#   (BH-10022, knob MC_PREQUEUE_PARK_AFTER_REDS, row
#   lane.merge-conductor.mc_prequeue_park_after_reds, fallback 2 in
#   PQ_KNOB_DEFAULTS, 0 = off). Parked: the head's newest settled verdict
#   (green, red, no-selection or conflict, by dispatch time) is a red, and at
#   least N of its reds, each on its own main, carry the same non-empty `.why`
#   sidecar (pq_read_run / pq_group_read write it). Then PQ_SUITES, PQ_MAIN and
#   PQ_PATH are the newest such red, so the conductor's prequeue-red reason
#   reads its why (the invariant) and names its main, and one `PREQUEUE park`
#   line names the why, the count and every main. Nothing is dispatched. The
#   count is per head: a new commit has no entries, so it starts at 0. The
#   store is unchanged: the per-(PR, head, main) entries and their .why files.
pq_park_reds() {
  local num="$1" head="$2" main="$3" pre="$4" n f m st at rest w
  local nat=-1 nst="" nw="" ratm=-1 rm="" rsu="" cnt=0 mains=""
  n=$(pq_knob MC_PREQUEUE_PARK_AFTER_REDS)
  [ "$n" -gt 0 ] 2>/dev/null || return 1
  # The newest settled verdict for this head, by dispatch time.
  for f in "$pre"*; do
    m="${f#"$pre"}"; [[ "$m" =~ ^[0-9a-f]{40}$ ]] && [ "$m" != "$main" ] || continue
    read -r st at _ <<<"$(pq_cache_get "$f")"
    case "$st" in green|red|no-selection|conflict) ;; *) continue ;; esac
    case "$at" in ''|*[!0-9]*) continue ;; esac
    # BH-6161: after a queue ejection, a verdict dispatched before it does not count.
    [ "${PQ_MIN_AT:-0}" -gt 0 ] 2>/dev/null && [ "$at" -lt "$PQ_MIN_AT" ] && continue
    [ "$at" -gt "$nat" ] && { nat="$at"; nst="$st"; nw=""; [ -r "$f.why" ] && read -r nw < "$f.why"; }
  done
  [ "$nst" = red ] && [ -n "$nw" ] || return 1
  # Its reds with the same why, one per main; the newest names the park.
  for f in "$pre"*; do
    m="${f#"$pre"}"; [[ "$m" =~ ^[0-9a-f]{40}$ ]] && [ "$m" != "$main" ] || continue
    read -r st at _ rest <<<"$(pq_cache_get "$f")"
    [ "$st" = red ] || continue
    case "$at" in ''|*[!0-9]*) continue ;; esac
    [ "${PQ_MIN_AT:-0}" -gt 0 ] 2>/dev/null && [ "$at" -lt "$PQ_MIN_AT" ] && continue
    w=""; [ -r "$f.why" ] && read -r w < "$f.why"
    [ "$w" = "$nw" ] || continue
    rest="${rest#alerted}"; rest="${rest# }"; [ -n "$rest" ] || continue
    cnt=$((cnt + 1)); mains="${mains:+$mains,}${m:0:12}"
    [ "$at" -gt "$ratm" ] && { ratm="$at"; rm="$m"; rsu="$rest"; }
  done
  [ "$cnt" -ge "$n" ] || return 1
  PQ_SUITES="$rsu"; PQ_MAIN="$rm"; PQ_PATH="$pre$rm"
  PQ_WHY="parked: red $cnt times on $nw (mains $mains); not dispatched for main ${main:0:12}; a new commit wakes it"
  mc_log "PREQUEUE park #$num head=${head:0:12} current-main=${main:0:12} why=$nw reds=$cnt n=$n mains=$mains -> no-dispatch (a new commit wakes it)"
  return 0
}

# pq_reuse_log <num> <head> <verdict-main> <main> <age> <verdict> <outcome>
pq_reuse_log() {
  mc_log "PREQUEUE reuse #$1 head=${2:0:12} verdict-main=${3:0:12} current-main=${4:0:12} age=${5}s verdict=$6 -> $7"
}

# pq_resolve <slug> <num> <url> <head> <main> <path> — the tracer's hook.
pq_resolve() {
  local slug="$1" num="$2" url="$3" head="$4" main="$5" path="$6" pre f m st at rest now fresh
  local best="" bm="" bat=-1 sib="" keep_main="$PQ_MAIN" keep_suites="$PQ_SUITES"
  local reuse vt age rbest="" rbm="" rvt=-1 rage=0 mt mrc veto
  local -A _pq_behind=() _pq_fok=()
  [ -n "${MC_H:-}" ] && [ -n "${MC_STATE_DIR:-}" ] || { echo proceed; return 0; }
  pq_prune
  pq_call wf-probe pq_wf_present "$slug"
  pq_over && { echo hold; return 0; }
  case "$_pq_wf" in
    no) echo proceed; return 0 ;;
    # BH-9919: a stale could-not-run retry keeps its hold (PQ_CNR_FLOOR).
    unknown) if [ "${PQ_CNR_FLOOR:-0}" -gt 0 ] 2>/dev/null; then
        PQ_WHY=$(pq_cnr_why "$head" "$main" retry-probe-unreadable); echo hold; return 0; fi
      mc_log "$slug#$num prequeue: the $PQ_WF probe was unreadable, enqueued without the gate this tick"; echo proceed; return 0 ;;
  esac
  read -r st at _ <<<"$(pq_cache_get "$path")"
  if [ "$st" = pending ]; then pq_call settle pq_settle "$slug" "$num" "$url" "$head" "$main" "$path" "$at"; echo "$_pq_word"; return 0; fi
  # A miss. Settle this head's other pending entries first, then act on its
  # newest completed one inside FRESH_S, before paying for a new run.
  pre="${path%_*}_"
  for f in "$pre"*; do
    m="${f#"$pre"}"; [[ "$m" =~ ^[0-9a-f]{40}$ ]] && [ "$f" != "$path" ] || continue
    read -r st at _ <<<"$(pq_cache_get "$f")"
    [ "$st" = pending ] && pq_call settle pq_settle "$slug" "$num" "$url" "$head" "$m" "$f" "$at"
  done
  PQ_MAIN="$keep_main"; PQ_SUITES="$keep_suites"
  now=$(date +%s); fresh=$(pq_knob MC_PREQUEUE_FRESH_S); reuse=$(pq_knob MC_PREQUEUE_REUSE)
  # BH-9919: an older main's could-not-run is no candidate while the hold is on.
  local cnr=could-not-run; [ "$(pq_cnr_word)" = hold ] && cnr=none
  # best: the newest verdict inside FRESH_S by dispatch time (the rule before
  # BH-5572). rbest: the newest inside FRESH_S by the time it was read (mtime).
  for f in "$pre"*; do
    m="${f#"$pre"}"; [[ "$m" =~ ^[0-9a-f]{40}$ ]] || continue
    read -r st at rest <<<"$(pq_cache_get "$f")"
    case "$at" in ''|*[!0-9]*) continue ;; esac
    # BH-6161: after a queue ejection, a verdict dispatched before it is not reused.
    [ "${PQ_MIN_AT:-0}" -gt 0 ] 2>/dev/null && [ "$at" -lt "$PQ_MIN_AT" ] && continue
    if [ $((now - at)) -lt "$fresh" ]; then
      case "$st" in
        pending) sib="$m" ;;
        green|red|no-selection|conflict|"$cnr")
          [ "$at" -gt "$bat" ] && pq_fresh_ok "$slug" "$num" "$head" "$m" "$main" "$((now - at))" "$st" \
            && { bat="$at"; best="$st $rest"; bm="$m"; } ;;
      esac
    fi
    [ "$reuse" != 0 ] || continue
    case "$st" in green|red|no-selection|conflict|"$cnr") ;; *) continue ;; esac
    vt=$(stat -c %Y "$f" 2>/dev/null); case "$vt" in ''|*[!0-9]*) continue ;; esac
    age=$((now - vt)); [ "$age" -ge 0 ] && [ "$age" -lt "$fresh" ] || continue
    [ "$vt" -gt "$rvt" ] && pq_fresh_ok "$slug" "$num" "$head" "$m" "$main" "$age" "$st" \
      && { rvt="$vt"; rbest="$st $rest"; rbm="$m"; rage="$age"; }
  done
  if [ -n "$rbest" ]; then
    read -r st _ rest <<<"$rbest"
    rest="${rest#alerted}"; rest="${rest# }"
    if [ "$st" = red ] && [ -n "$rest" ]; then
      pq_reuse_log "$num" "$head" "$rbm" "$main" "$rage" "$st" red
      # PQ_PATH is the entry the red was read from (BH-5438): sidecars go next to it.
      PQ_SUITES="$rest"; PQ_MAIN="$rbm"; PQ_PATH="$pre$rbm"; echo red; return 0
    fi
    mt=$(pq_call merge-test pq_merge_test "$slug" "$num" "$head"); mrc=$?
    case "$mrc" in
      0) pq_reuse_log "$num" "$head" "$rbm" "$main" "$rage" "$st" proceed; echo proceed; return 0 ;;
      1) PQ_WHY="head ${head:0:8} conflicts with main ${main:0:12}: ${mt:-paths not named}"
         pq_reuse_log "$num" "$head" "$rbm" "$main" "$rage" "$st" rebase; echo rebase; return 0 ;;
      # BH-7376: a busy lock is no answer YET. Falling through could dispatch a
      # metered run this reuse covers: hold, and the next run asks again.
      3) PQ_WHY="prequeue reuse merge test not run: ${mt:-the git lock was busy}; asked next run"
         pq_reuse_log "$num" "$head" "$rbm" "$main" "$rage" "$st" "hold ($mt)"; echo hold; return 0 ;;
    esac
    # No answer: the dispatch-time rule below decides, as it did before.
    pq_reuse_log "$num" "$head" "$rbm" "$main" "$rage" "$st" "merge-test-unanswered ($mt)"
  fi
  if [ -n "$best" ]; then
    read -r st _ rest <<<"$best"
    rest="${rest#alerted}"; rest="${rest# }"
    [ "$st" = red ] && [ -n "$rest" ] && { PQ_SUITES="$rest"; PQ_MAIN="$bm"; PQ_PATH="$pre$bm"; echo red; return 0; }
    echo proceed; return 0
  fi
  # BH-10022: a head red N times on the same why, each on its own main, is
  # parked on its newest red: no new run for a newer main (pq_park_reds).
  pq_park_reds "$num" "$head" "$main" "$pre" && { echo red; return 0; }
  # BH-6924: a run another worker dispatched for this exact key is read, not
  # paid for again (mc-prequeue.d/adopt.sh).
  declare -F pq_adopt_run >/dev/null && pq_call adopt pq_adopt_run "$slug" "$num" "$url" "$head" "$main" "$path" && { echo "$_pq_word"; return 0; }
  if [ -n "$sib" ]; then
    PQ_WHY="prequeue run for main ${sib:0:12} still running; its verdict is read on a later tick"; echo hold; return 0
  fi
  # BH-6924: an older main's green counts when the main move misses this PR's
  # impact set and the head still merges (mc-prequeue.d/impact-reuse.sh).
  # BH-8769: knob MC_PREQUEUE_CARRY (row lane.merge-conductor.mc_prequeue_carry,
  # fallback 1 in PQ_KNOB_DEFAULTS) 0 turns the carry off here, at the caller.
  _pq_ir=none
  [ "$(pq_knob MC_PREQUEUE_CARRY)" != 0 ] && declare -F pq_impact_reuse >/dev/null && pq_call impact-reuse pq_impact_reuse "$slug" "$num" "$url" "$head" "$main" "$pre"
  case "$_pq_ir" in
    reuse) echo proceed; return 0 ;;
    rebase) echo rebase; return 0 ;;
    busy) echo hold; return 0 ;;   # BH-7376: a busy git lock never dispatches
  esac
  # A run the conductor could never act on this tick is not paid for. Nothing
  # is written, so the first tick without the refusal dispatches as usual.
  if [ "$reuse" != 0 ] && veto=$(pq_call veto pq_dispatch_veto "$slug" "$num" "$url" "$head"); then
    mc_log "PREQUEUE skip-dispatch #$num head=${head:0:12} current-main=${main:0:12} reason=$veto"
    PQ_WHY="prequeue not dispatched: $veto"; echo defer; return 0
  fi
  # BH-7029: past the call budget nothing is dispatched (a refused dispatch is
  # not a could-not-run): the gate holds and the next tick asks again.
  pq_over && { PQ_WHY="prequeue call budget passed before the dispatch"; echo hold; return 0; }
  # BH-8327: join this repo's open group for this main instead of a run of
  # its own; the conductor dispatches one run per group after its PR workers
  # (pq_group_flush, mc-prequeue.d/group.sh). rc 1 or 4: per head, as before.
  if declare -F pq_group_join >/dev/null; then
    pq_call -w group pq_group_join "$slug" "$num" "$head" "$main" "$path"
    case "$?" in
      0) PQ_WHY="joined prequeue group $_pq_gid for main ${main:0:12}; dispatched at the end of this run, its verdict is read on a later tick"; echo hold; return 0 ;;
      3) PQ_WHY="prequeue dispatch for ${head:0:8} is in another worker's hands"; echo hold; return 0 ;;
      5) echo hold; return 0 ;;
      124) PQ_WHY="prequeue call budget passed before the dispatch"; echo hold; return 0 ;;
    esac
  fi
  pq_call -w dispatch pq_dispatch "$slug" "$num" "$head" "$main"
  case "$?" in
    124) PQ_WHY="prequeue call budget passed before the dispatch"; echo hold ;;
    0) PQ_WHY="$PQ_WF dispatched for main ${main:0:12}; its verdict is read on a later tick"; echo hold ;;
    3) PQ_WHY="prequeue dispatch for ${head:0:8} is in another worker's hands"; echo hold ;;
    # BH-9919: the refusal is recorded could-not-run, which is not a pass.
    1) veto=$(pq_cnr_word)
       [ "$veto" = hold ] && PQ_WHY=$(pq_cnr_why "$head" "$main" dispatch-refused)
       pq_alert "$slug" "$num" "$url" "$head" "$main" dispatch-refused "$veto"; echo "$veto" ;;
    *) if [ "${PQ_CNR_FLOOR:-0}" -gt 0 ] 2>/dev/null; then
         # BH-9919: a stale could-not-run retry keeps its hold; the record stays.
         PQ_WHY=$(pq_cnr_why "$head" "$main" retry-cache-unwritable); echo hold
       else pq_alert "$slug" "$num" "$url" "$head" "$main" cache-unwritable; echo proceed; fi ;;
  esac
}
