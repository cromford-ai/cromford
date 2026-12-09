#!/bin/bash
# gh-identity: app-token
# bin/lib/mc-prequeue.d/main-red-split.sh — A PRE-QUEUE RED THAT IS RED ON MAIN
# TOO IS NOT THE PR'S (BH-11379 W1, #9557 item 5). Sourced by
# bin/lib/mc-prequeue.sh's hook loop, never executed; the only effect at
# source time is the three knob defaults.
#
# WHY. A pre-queue red parked the row `BLOCKED_HUMAN prequeue-red: …` and
# handed it to the resolver fix round, whatever main said. A suite red on main
# itself blocked every PR that selected it, each PR got a fix round that could
# not fix it, and nothing filed a repair ticket. BH-9694 (mc_pq_main_red_wait)
# covers only the harness repo, only a red whose suites are ALL red on main,
# and reads the hourly prime, not a run on the exact main.
#
# THE SPLIT (pq_main_red_split, called by the conductor's READY arm, fragment
# 3500, on a `red`). PQ_SUITES splits into PQ_ON_MAIN and PQ_DIFF_ONLY. The
# evidence is ONE main-only run of the gate workflow per main and suite set:
# `gh workflow run prequeue-gate.yml -f pr=0 -f head=<main> -f main=<main>
# -f suites=<list>` (title `prequeue pr=0 head=<main> main=<main>`; the
# workflow runs main's own tree, no PR code, when head = main). Its verdicts
# are memoised per main in $MC_STATE_DIR/prequeue/main_<repo>_<main> (`<suite>
# red|green|cnr` a line), the run in flight in the `.run` sidecar (`pending
# <dispatched_at> <suites>`). The dispatch writes the sidecar and the attempt
# row `pqmain <slug> <main>` first, under a per-main lock, and pays second.
# Decision rule, per suite (cheapest first):
#   protected (`*ratchet*`, `*lint*`, tp_protected)     -> diff_only
#   a file the PR changes, or the file list unread      -> diff_only
#   the main run for this exact main named it red       -> on_main
#   the main run named it green, or could not run       -> diff_only
#   the main run is pending                             -> hold (PQ_SPLIT=hold)
# An older main's run is never read: the store is keyed by the main.
# on_main suites get one `suite-quarantine-put` each (reason prequeue-main-red,
# main_sha_red = main; the worker's partial UNIQUE dedups per (repo, suite)),
# once per (repo, suite, main) (attempt `pqmq`). More than
# SUITE_QUARANTINE_MAX_NEW at once puts none (a host problem looks like that).
# A failed put leaves the suite in diff_only (today's path). After a put the
# hub lib's sqh_file (bin/lib/suite-quarantine-hub.sh) files one repair ticket
# per unlinked row, with the marker bin/flaky-tier.sh reuses: no second issue.
# PQ_SPLIT: off (knob 0 or bad input: diff_only = all), hold, or split.
#
# THE DROP (pq_quarantine_drop, called by pq_gate before a red answer). The
# active quarantine of the repo (`suite-quarantine-list`, memoised per tick
# and repo in MC_TICK_DIR) leaves PQ_SUITES; a protected suite never does. No
# suite left: PQ_VERDICT=proceed and PQ_QDROP names the dropped suites (the
# status text says so, status.sh). An unread or truncated list drops nothing.
#
# THE RE-RUN (pq_rerun_quarantined, called after a put). Each row of the repo
# in BLOCKED_HUMAN with reason `prequeue-red: <suites> …` whose suites are now
# all quarantined goes to READY with reason `prequeue-requeue: <suites>
# quarantined (red on main <m12>)`, once per (PR, head, suites) (attempt
# `pqrerun`, written first). The next READY arm asks the gate again, and the
# drop lets it through. The reason is not resolver-owned, so no fix round.
#
# THE KNOBS (lane merge-conductor, per project; 0 = the path before BH-11379):
# MC_PREQUEUE_MAIN_SPLIT (the main run and the split), MC_PREQUEUE_QUARANTINE_READ
# (the drop), MC_PREQUEUE_RERUN (the re-run). Defaults 1. The put cap is the
# flaky-tier lane's SUITE_QUARANTINE_MAX_NEW (default 3).
# Status lines: PREQUEUE_MAIN_RUN, PREQUEUE_MAIN_SPLIT, PREQUEUE_MAIN_QUARANTINE,
# PREQUEUE_QUARANTINE_DROP, PREQUEUE_RERUN.
# Tests: tests/mc-prequeue-main-red.bh-11379-test.sh.

# fallback 1 each: settings rows lane.merge-conductor[.<project>].mc_prequeue_main_split,
# .mc_prequeue_quarantine_read, .mc_prequeue_rerun (catalog/lanes.d/merge-conductor.knobs.d/<NAME>.json)
PQ_KNOB_DEFAULTS="$PQ_KNOB_DEFAULTS MC_PREQUEUE_MAIN_SPLIT=1 MC_PREQUEUE_QUARANTINE_READ=1 MC_PREQUEUE_RERUN=1"

# _pq_mrs_root — the harness root (bin/jobs-client.sh, the hub lib, catalogs).
_pq_mrs_root() { printf '%s' "${MC_H:-${H:-${HARNESS:-}}}"; }

# _pq_mrs_suites <list> — a comma or space list, one valid suite path a line.
_pq_mrs_suites() {
  local s
  for s in $(tr ',' ' ' <<<"${1:-}"); do
    [[ "$s" =~ ^tests/(mc/)?[A-Za-z0-9._-]+\.sh$ ]] && printf '%s\n' "$s"
  done
  return 0
}

# _pq_mrs_join — stdin lines to a comma list, `-` when empty.
_pq_mrs_join() { local j; j=$(sed '/^$/d' | paste -sd, -); printf '%s' "${j:--}"; }

# _pq_mrs_protected <suite> — rc 0 when the suite must never be quarantined or
#   dropped: a ratchet or a lint by name, or on the protected list.
_pq_mrs_protected() {
  local root
  case "${1##*/}" in *ratchet*|*lint*) return 0 ;; esac
  root=$(_pq_mrs_root)
  if ! declare -F tp_protected >/dev/null; then
    [ -n "$root" ] && [ -r "$root/bin/lib/test-protected.sh" ] || return 1
    # shellcheck source=bin/lib/test-protected.sh
    . "$root/bin/lib/test-protected.sh" 2>/dev/null || return 1
  fi
  tp_protected "$1" "$root" >/dev/null 2>&1
}

# _pq_sq_list <slug> [fresh] — sets _pq_sq to the active quarantine rows of the
#   repo (`suite TAB issue TAB main_sha_red TAB created_at` a line). rc 1 when
#   the list cannot be read (never "no rows"). Memoised per tick and repo;
#   fresh reads again and rewrites the memo.
_pq_sq_list() {
  local slug="$1" fresh="${2:-}" memo="" root out
  _pq_sq=""
  [ -n "${MC_TICK_ID:-}" ] && [ -n "${MC_TICK_DIR:-}" ] && declare -F mc_safe_name >/dev/null \
    && memo="$MC_TICK_DIR/$(mc_safe_name "$MC_TICK_ID").pq-sq.${slug//\//_}"
  if [ -z "$fresh" ] && [ -n "$memo" ] && [ -r "$memo" ]; then
    { read -r out; _pq_sq=$(cat); } < "$memo" 2>/dev/null
    [ "$out" = ok ] && return 0
    return 1
  fi
  root=$(_pq_mrs_root)
  if [ -n "$root" ] && [ -r "$root/bin/jobs-client.sh" ] \
     && out=$(bash "$root/bin/jobs-client.sh" suite-quarantine-list "$slug" 2>/dev/null); then
    _pq_sq=$(awk -F'\t' 'NF >= 3 && $1 ~ /^tests\/[^ ]+\.sh$/' <<<"$out")
    [ -n "$memo" ] && mkdir -p "$MC_TICK_DIR" 2>/dev/null && printf 'ok\n%s\n' "$_pq_sq" > "$memo" 2>/dev/null
    return 0
  fi
  [ -n "$memo" ] && mkdir -p "$MC_TICK_DIR" 2>/dev/null && printf 'unread\n' > "$memo" 2>/dev/null
  return 1
}

# pq_quarantine_drop <slug> — THE DROP (header). Always rc 0.
pq_quarantine_drop() {
  local slug="${1:-}" s keep="" drop=""
  PQ_QDROP=""
  [ "${PQ_VERDICT:-}" = red ] && [ -n "${PQ_SUITES:-}" ] && [ -n "$slug" ] || return 0
  [ "$(pq_knob MC_PREQUEUE_QUARANTINE_READ)" = 0 ] && return 0
  _pq_sq_list "$slug" || return 0
  [ -n "$_pq_sq" ] || return 0
  for s in $(tr ',' ' ' <<<"$PQ_SUITES"); do
    if cut -f1 <<<"$_pq_sq" | grep -qxF -- "$s" && ! _pq_mrs_protected "$s"; then drop="${drop:+$drop,}$s"
    else keep="${keep:+$keep,}$s"; fi
  done
  [ -n "$drop" ] || return 0
  PQ_QDROP="$drop"; PQ_SUITES="$keep"
  [ -n "$keep" ] || PQ_VERDICT=proceed
  mc_log "${_pq_key:-$slug} PREQUEUE_QUARANTINE_DROP dropped=$drop left=${keep:--} verdict=$PQ_VERDICT" 2>/dev/null
  return 0
}

# _pq_main_path <slug> <main> — the per-main verdict store.
_pq_main_path() { printf '%s/prequeue/main_%s_%s' "${MC_STATE_DIR:-}" "${1//\//_}" "$2"; }

# _pq_main_state <file> <suite> — red|green|cnr from the store, or nothing.
_pq_main_state() { [ -r "$1" ] && awk -v s="$2" '$1 == s { v = $2 } END { if (v != "") print v }' "$1" 2>/dev/null; return 0; }

# _pq_main_mark <file> <state> <suites…> — append one line per suite.
_pq_main_mark() {
  local f="$1" st="$2" s; shift 2
  mkdir -p "${f%/*}" 2>/dev/null
  for s in "$@"; do printf '%s %s\n' "$s" "$st" >> "$f" 2>/dev/null; done
  return 0
}

# _pq_main_settle <slug> <main> <file> — reads the main run in flight, if any.
#   rc 0 nothing in flight (any result is in the store now), rc 1 still pending.
_pq_main_settle() {
  local slug="$1" main="$2" f="$3" st at su line v id red s dl now
  [ -r "$f.run" ] || return 0
  read -r st at su < "$f.run" 2>/dev/null
  [ "$st" = pending ] && [[ "$at" =~ ^[0-9]+$ ]] && [ -n "$su" ] || { rm -f "$f.run"; return 0; }
  local -a ss=(); mapfile -t ss < <(_pq_mrs_suites "$su")
  line=$(PQ_RUN_FLOOR="$at" pq_read_run "$slug" "$(pq_run_title 0 "$main" "$main")") || return 1
  if [ -z "$line" ]; then
    printf -v now '%(%s)T' -1
    dl=$(pq_knob MC_PREQUEUE_DEADLINE_S)
    [ $((now - at)) -ge "${dl:-2400}" ] || return 1
    _pq_main_mark "$f" cnr "${ss[@]}"; rm -f "$f.run"
    mc_log "PREQUEUE_MAIN_RUN $slug main=${main:0:12} suites=$su result=could-not-run why=deadline" 2>/dev/null
    return 0
  fi
  read -r v id red _ <<<"$line"
  case "$v" in
    red) for s in "${ss[@]}"; do
           if tr ',' '\n' <<<"$red" | grep -qxF -- "$s"; then _pq_main_mark "$f" red "$s"; else _pq_main_mark "$f" green "$s"; fi
         done ;;
    green) _pq_main_mark "$f" green "${ss[@]}" ;;
    *) _pq_main_mark "$f" cnr "${ss[@]}"; v=could-not-run ;;
  esac
  rm -f "$f.run"
  mc_log "PREQUEUE_MAIN_RUN $slug main=${main:0:12} suites=$su result=$v run=${id:--}" 2>/dev/null
  return 0
}

# _pq_main_dispatch <slug> <main> <file> <suites…> — one main-only run.
#   rc 0 dispatched (pending), rc 3 the lock is busy (pending elsewhere),
#   rc 1 refused (the suites are marked cnr).
_pq_main_dispatch() {
  local slug="$1" main="$2" f="$3" lk now list; shift 3
  list=$(printf '%s\n' "$@" | _pq_mrs_join)
  lk=$(_pq_mrs_root)
  [ -n "$lk" ] || return 3   # no harness root: never a lock at /locks (D43)
  lk="$lk/locks/prequeue-main-${slug//\//_}-$main.lock"
  mkdir -p "${lk%/*}" "${f%/*}" 2>/dev/null; { : >> "$lk"; } 2>/dev/null || return 3
  (
    flock -n 9 || exit 3
    [ -r "$f.run" ] && exit 3
    printf -v now '%(%s)T' -1
    printf 'pending %s %s\n' "$now" "$list" > "$f.run" 2>/dev/null || exit 3
    mc_attempt_has "pqmain $slug $main" 2>/dev/null || mc_attempt_put "pqmain $slug $main" 2>/dev/null
    declare -F mc_use_token >/dev/null && mc_use_token "$slug"
    if gh workflow run "$PQ_WF" -R "$slug" --ref main -f pr=0 -f "head=$main" -f "main=$main" -f "suites=$list" >/dev/null 2>&1; then
      mc_log "PREQUEUE_MAIN_RUN $slug main=${main:0:12} suites=$list dispatched" 2>/dev/null
      exit 0
    fi
    rm -f "$f.run"
    exit 1
  ) 9>"$lk"
  local rc=$?
  if [ "$rc" = 1 ]; then
    _pq_main_mark "$f" cnr "$@"
    mc_log "PREQUEUE_MAIN_RUN $slug main=${main:0:12} suites=$list result=could-not-run why=dispatch-refused" 2>/dev/null
  fi
  return "$rc"
}

# _pq_main_quarantine <slug> <main> <head> <suites…> — the puts; prints the
#   suites whose row is active (written now or on an earlier call for this main).
_pq_main_quarantine() {
  local slug="$1" main="$2" head="$3" root max s body new=0; shift 3
  root=$(_pq_mrs_root)
  max=""; declare -F lane_knob >/dev/null && max=$(lane_knob flaky-tier SUITE_QUARANTINE_MAX_NEW "${P:-}" 2>/dev/null)
  [ -n "$max" ] || max="${SUITE_QUARANTINE_MAX_NEW:-}"
  # fallback 3: settings row lane.flaky-tier.suite_quarantine_max_new (catalog/lanes.d/flaky-tier.knobs.d/SUITE_QUARANTINE_MAX_NEW.json)
  case "$max" in ''|*[!0-9]*) max=3 ;; esac
  for s in "$@"; do mc_attempt_has "pqmq $slug $s $main" 2>/dev/null || new=$((new + 1)); done
  if [ "$new" -gt "$max" ]; then
    mc_log "PREQUEUE_MAIN_QUARANTINE $slug main=${main:0:12} cap: $new > SUITE_QUARANTINE_MAX_NEW=$max; none quarantined" 2>/dev/null
    return 0
  fi
  new=0
  for s in "$@"; do
    if mc_attempt_has "pqmq $slug $s $main" 2>/dev/null; then printf '%s\n' "$s"; continue; fi
    body=$(jq -cn --arg r "$slug" --arg s "$s" --arg m "$main" \
      --arg why "prequeue-main-red: red on main ${main:0:12} and on PR head ${head:0:12} (BH-11379)" \
      '{repo: $r, suite: $s, reason: $why, main_sha_red: $m}' 2>/dev/null)
    if [ -n "$body" ] && [ -n "$root" ] && bash "$root/bin/jobs-client.sh" suite-quarantine-put "$body" >/dev/null 2>&1; then
      mc_attempt_put "pqmq $slug $s $main"
      mc_log "PREQUEUE_MAIN_QUARANTINE $slug $s main=${main:0:12} put" 2>/dev/null
      printf '%s\n' "$s"; new=1
    else
      mc_log "PREQUEUE_MAIN_QUARANTINE $slug $s main=${main:0:12} put-failed: left to the PR's red" 2>/dev/null
    fi
  done
  [ "$new" = 1 ] && _pq_sq_file "$slug" "$max"
  return 0
}

# _pq_sq_file <slug> <max> — one repair ticket per unlinked quarantine row,
#   through the hub lib's sqh_file (same marker as bin/flaky-tier.sh). Runs in
#   a subshell with the lib's three hooks (say, _ft_do, TMPD). Best effort.
#   say is the standard one from bin/lib/std/log.sh, writing to $MC_LOG (BH-11606).
_pq_sq_file() {
  local root; root=$(_pq_mrs_root)
  [ -n "$root" ] && [ -r "$root/bin/lib/suite-quarantine-hub.sh" ] || return 0
  (
    HARNESS="$root"; DRY=0
    TMPD=$(mktemp -d "${TMPDIR:-/tmp}/pq-sq.XXXXXX") || exit 0
    trap 'rm -rf "$TMPD"' EXIT
    LOG="${MC_LOG:-/dev/null}"   # std say appends "<STAMP> <msg>" here, the format of mc_log
    # shellcheck source=bin/lib/std/log.sh
    . "$root/bin/lib/std/log.sh" 2>/dev/null || exit 0   # say: the hook suite-quarantine-hub.sh reads (BH-11606)
    _ft_do() { shift; "$@"; }
    if ! declare -F gh_rest_issue_list >/dev/null; then
      # shellcheck source=bin/lib/gh-rest-list.sh
      . "$root/bin/lib/gh-rest-list.sh" 2>/dev/null || exit 0
    fi
    # shellcheck source=bin/lib/suite-quarantine-hub.sh
    . "$root/bin/lib/suite-quarantine-hub.sh" || exit 0
    sqh_read "$1" "$TMPD/rows" || exit 0
    sqh_file "$1" "$TMPD/rows" "$2"
  ) >/dev/null 2>&1
  return 0
}

# pq_main_red_split <slug> <main> <suites> <num> <url> <head> — THE SPLIT
#   (header). Sets PQ_SPLIT, PQ_ON_MAIN, PQ_DIFF_ONLY (comma lists, empty for
#   none) and PQ_SPLIT_WHY. Always rc 0; prints nothing.
pq_main_red_split() {
  local slug="${1:-}" main="${2:-}" su="${3:-}" num="${4:-}" url="${5:-}" head="${6:-}"
  local f s st files="" fok=0 rc
  local -a all=() cand=() diff=() onm=() unk=() pend=() put=()
  PQ_SPLIT=off; PQ_ON_MAIN=""; PQ_DIFF_ONLY="$su"; PQ_SPLIT_WHY=""
  [ "$(pq_knob MC_PREQUEUE_MAIN_SPLIT)" = 0 ] && return 0
  [ -n "$slug" ] && [[ "$main" =~ ^[0-9a-f]{40}$ ]] || return 0
  mapfile -t all < <(_pq_mrs_suites "$su")
  [ "${#all[@]}" -gt 0 ] || return 0
  if declare -F mc_pr_files >/dev/null && files=$(mc_pr_files "$slug" "$num" "$url" "$head" 2>/dev/null) && [ -n "$files" ]; then fok=1; fi
  for s in "${all[@]}"; do
    if _pq_mrs_protected "$s" || [ "$fok" = 0 ] || grep -qxF -- "$s" <<<"$files"; then diff+=("$s"); else cand+=("$s"); fi
  done
  f=$(_pq_main_path "$slug" "$main")
  if [ "${#cand[@]}" -gt 0 ]; then
    _pq_main_settle "$slug" "$main" "$f" || pend=(x)
    for s in "${cand[@]}"; do
      st=$(_pq_main_state "$f" "$s")
      case "$st" in red) onm+=("$s") ;; green|cnr) diff+=("$s") ;; *) unk+=("$s") ;; esac
    done
    if [ "${#unk[@]}" -gt 0 ] && [ "${#pend[@]}" = 0 ]; then
      rc=0; _pq_main_dispatch "$slug" "$main" "$f" "${unk[@]}" || rc=$?
      if [ "$rc" = 1 ]; then diff+=("${unk[@]}"); unk=(); fi
    fi
    if [ "${#unk[@]}" -gt 0 ]; then
      PQ_SPLIT=hold
      PQ_SPLIT_WHY="prequeue red on $(printf '%s\n' "${unk[@]}" | _pq_mrs_join): waiting for the main-only run on main ${main:0:12} to tell red on main from red with this diff"
      return 0
    fi
  fi
  if [ "${#onm[@]}" -gt 0 ]; then
    mapfile -t put < <(_pq_main_quarantine "$slug" "$main" "$head" "${onm[@]}")
    for s in "${onm[@]}"; do grep -qxF -- "$s" <<<"$(printf '%s\n' "${put[@]}")" || diff+=("$s"); done
  fi
  PQ_SPLIT=split
  PQ_ON_MAIN=$(printf '%s\n' "${put[@]}" | sed '/^$/d' | paste -sd, -)
  PQ_DIFF_ONLY=$(for s in "${all[@]}"; do grep -qxF -- "$s" <<<"$(printf '%s\n' "${diff[@]}")" && printf '%s\n' "$s"; done | paste -sd, -)
  [ -n "$PQ_ON_MAIN" ] && PQ_SPLIT_WHY="prequeue red on $PQ_ON_MAIN is red on main ${main:0:12} too: quarantined, so the gate asks again without it"
  if ! mc_attempt_has "pqsplit $slug#$num $head $main" 2>/dev/null; then
    mc_attempt_put "pqsplit $slug#$num $head $main" 2>/dev/null
    mc_log "$slug#$num PREQUEUE_MAIN_SPLIT head=${head:0:12} main=${main:0:12} on_main=${PQ_ON_MAIN:--} diff_only=${PQ_DIFF_ONLY:--}" 2>/dev/null
  fi
  return 0
}

# pq_main_red_gate <slug> <main> <suites> <num> <url> <head> — the split as
#   fragment 3500 of bin/merge-conductor.sh calls it. Runs pq_main_red_split;
#   on a split with on-main suites it re-runs the rows parked on them
#   (pq_rerun_quarantined). rc 1: the row waits (PQ_SPLIT_WHY says why) — a
#   hold, or a split that leaves no diff-only suite. rc 0: park on
#   PQ_DIFF_ONLY (the suites as given when the split is off).
pq_main_red_gate() {
  pq_main_red_split "$@"
  case "$PQ_SPLIT" in
    hold) return 1 ;;
    split)
      [ -n "$PQ_ON_MAIN" ] && pq_rerun_quarantined "$1"
      [ -n "$PQ_DIFF_ONLY" ] || return 1 ;;
  esac
  return 0
}

# pq_rerun_quarantined <slug> — THE RE-RUN (header). Always rc 0.
pq_rerun_quarantined() {
  local slug="${1:-}" rows k st head rev why url s ok m
  [ -n "$slug" ] && [ "$(pq_knob MC_PREQUEUE_RERUN)" != 0 ] || return 0
  [ -r "${MC_ROWS:-}" ] || return 0
  _pq_sq_list "$slug" fresh || return 0
  [ -n "$_pq_sq" ] || return 0
  rows=$(awk -F'\t' -v p="$slug#" '$2 == "BLOCKED_HUMAN" && index($1, p) == 1 && index($7, "prequeue-red: ") == 1' "$MC_ROWS" 2>/dev/null)
  while IFS=$'\t' read -r k st _ head rev _ why url; do
    [ -n "$k" ] || continue
    s="${why#prequeue-red: }"; s="${s%% *}"
    local -a ss=(); mapfile -t ss < <(_pq_mrs_suites "$s")
    [ "${#ss[@]}" -gt 0 ] || continue
    ok=1; m=""
    for s in "${ss[@]}"; do
      if ! cut -f1 <<<"$_pq_sq" | grep -qxF -- "$s" || _pq_mrs_protected "$s"; then ok=0; break; fi
      [ -n "$m" ] || m=$(awk -F'\t' -v s="$s" '$1 == s { print $3; exit }' <<<"$_pq_sq")
    done
    [ "$ok" = 1 ] || continue
    s=$(printf '%s\n' "${ss[@]}" | _pq_mrs_join)
    mc_attempt_has "pqrerun $k $head $s" 2>/dev/null && continue
    mc_attempt_put "pqrerun $k $head $s"
    mc_transition "$k" READY "prequeue-requeue: $s quarantined (red on main ${m:0:12})" "$head" "$rev" "$url" - - - >/dev/null
    mc_log "$k PREQUEUE_RERUN head=${head:0:12} suites=$s main=${m:0:12}: BLOCKED_HUMAN -> READY, the gate asks again" 2>/dev/null
  done <<<"$rows"
  return 0
}
