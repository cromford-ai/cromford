#!/bin/bash
# bin/lib/mc-prequeue.d/restamp.sh — THE CONDUCTOR RESTAMPS A READY HEAD'S
# STALE SCHEMA FRAGMENTS BEFORE IT QUEUES IT (BH-6842). Sourced by
# bin/lib/mc-prequeue.sh's hook loop, never executed; no side effect at source time.
#
# pq_gate calls pq_restamp <slug> <num> <head> <main> once PQ_MAIN is read. It
# prints one word line, and pq_gate reads it:
#   none            nothing stale, the knob is off (MC_SCHEMA_RESTAMP=0),
#                   ACTIONS is not 1, the lib is not loaded, or the conductor
#                   has no clone of the repo yet or its origin/main has no stamp
#                   fragment (read with no credential, lock or fetch): proceed
#                   as before
#   pushed <sha> <n>  <n> fragments renamed in one commit on the PR branch; the
#                   push answered 0 AND ls-remote shows <sha>. pq_gate holds; the
#                   new head is asked next tick (bin/lib/lead-carry.sh carries
#                   the lead MERGE onto it through restamp_same)
#   held <why>      the head is stale and was not restamped. pq_gate holds, so a
#                   mis-ordered fragment is never queued
#   deferred-land <n>  the head is stale but an approval is bound to it (the
#                   READY arm's VERDICT=APPROVE with REVIEWED = <head>): nothing
#                   is pushed, so the restamp never moves a reviewed head
#                   (BH-9154). pq_gate answers `rebase`, so the READY arm
#                   moves the row to NEEDS_REBASE and the conductor rebase
#                   (mc_rebase, bin/lib/mc/rebase.sh) writes the restamp in its
#                   one push. Pool mode (REBASE_ON_POOL) is held as before,
#                   because the pool rebase does not restamp. One line a head:
#   <key> SCHEMA_RESTAMP deferred-land head=<h12> new=- main=<m12> renames=<n>
#     reason=<text>
# The work is bin/lib/schema-restamp.sh's (sr_plan, sr_apply), on the conductor's
# clone (mc_funnel_repo) under the project's git lock, in a temp worktree that
# every path removes. The push is hold_push (bin/lib/hold-push.sh): it re-reads
# the ticket's HOLD and leases on <head>, so a branch that moved is refused.
#
# Terminal or not. A held answer whose cause will not change by itself (no
# branch, pool mode, an sr_plan / sr_apply refusal, a push refusal) writes the
# attempts line `restampfail <key> <head> <newest stamp at main>`, one log line
# and one warn mc_alert, and the next tick holds again with no git and no line.
# The held answer names the failure reason (`restampfailwhy`). After
# MC_RESTAMP_FAIL_RETRY_TICKS ticks the marks are cleared, one SCHEMA_RESTAMP
# retry line is logged and the restamp runs again (BH-11635; knob 0 = never).
# A new head or a newer fragment on main is a new key. A busy lock, a failed
# fetch, no clone and a HOLD are not terminal: one log line a head, asked again.
#   <key> SCHEMA_RESTAMP <pushed|held|refused> head=<h12> new=<n12|-> main=<m12>
#     renames=<n> reason=<text>
#
# A copy that lost a commit (BH-11723). sr_plan runs with the ambient
# credential helper cleared, so only the conductor's GIT_ASKPASS answers. When
# its refusal names a commit missing from the copy (gmc_sha,
# bin/lib/git-missing-commit.sh), the hook writes `gitrepair <key> <head> <sha>`,
# fetches that one commit (gmc_fetch, bounded by MC_GIT_REPAIR_FETCH_SECS) and
# asks sr_plan again; a later tick with the line does not fetch again. One line:
#   <key> GIT_REPAIR <fetched|failed> repo=<path> commit=<sha12> reason=<text>
# If sr_plan still refuses, the terminal path above raises one GIT_OBJECT_MISSING
# alert that names the copy and the commit, in place of the SCHEMA_RESTAMP one.
#
# The PR body (BH-7120). After a confirmed push, _pq_rs_body reads the PR body
# once (gh_rest GET) and rewrites the old fragment basenames to the new ones
# with sr_text_rewrite, so a `## Files outside the plan` reason line names the
# new path. It PATCHes (gh_rest) only when the text changed. The answer stays
# `pushed <sha> <n>` in every outcome, with no alert and no retry:
#   <key> SCHEMA_RESTAMP body <patched|unchanged|failed> pr=<num> reason=<text>
#
# P, BR and KEY are the READY arm's variables (bin/merge-conductor.sh), read the
# way pq_knob reads P.

_pq_rs_dir="${BASH_SOURCE[0]%/*}"

# _pq_rs_knob -> MC_SCHEMA_RESTAMP for this project: the lane knob, else the
#   env, else 1. Anything but 0 is on.
_pq_rs_knob() {
  local v=""
  command -v lane_knob >/dev/null 2>&1 && v=$(lane_knob merge-conductor MC_SCHEMA_RESTAMP "${P:-}" 2>/dev/null)
  [ -n "$v" ] || v="${MC_SCHEMA_RESTAMP:-1}"
  printf '%s' "$v"
}

# _pq_rs_local <slug> -> the clone mc_funnel_repo would use, when it exists
#   already: the hub checkout, else the conductor's own clone. rc 1 = none.
_pq_rs_local() {
  local r="${MC_REPOS:-/root/repos}/${P:-}"
  [ -n "${P:-}" ] && [ -d "$r/.git" ] && { printf '%s' "$r"; return 0; }
  [ -n "${MC_H:-}" ] || return 1
  r="$MC_H/tmp/conductor/${1//\//_}"
  [ -d "$r/.git" ] && { printf '%s' "$r"; return 0; }
  return 1
}

# _pq_rs_line <key> <result> <head> <new> <main> <n> <reason>
_pq_rs_line() { mc_log "$1 SCHEMA_RESTAMP $2 head=${3:0:12} new=${4:0:12} main=${5:0:12} renames=$6 reason=$7"; }

# _pq_rs_held <key> <head> <main> <reason> — transient: one line a head.
_pq_rs_held() {
  mc_attempt_has "restampheld $1 $2" 2>/dev/null || { mc_attempt_put "restampheld $1 $2"; _pq_rs_line "$1" held "$2" - "$3" 0 "$4"; }
  printf 'held %s\n' "$4"
}

# _pq_rs_fail <key> <head> <main> <top> <result> <n> <reason> — terminal.
#   The reason rides in `restampfailwhy <key> <head> <top> <reason>` (BH-11635),
#   one line with no control characters, so the said answer can name it.
_pq_rs_fail() {
  mc_attempt_put "restampfail $1 $2 ${4:--}"
  mc_attempt_put "restampfailwhy $1 $2 ${4:--} $(printf '%s' "$7" | tr -s '[:cntrl:][:space:]' ' ')"
  _pq_rs_line "$1" "${5/heldterm/held}" "$2" - "$3" "$6" "$7"
  local miss=""
  declare -F gmc_sha >/dev/null && miss=$(gmc_sha "$7")
  if [ -n "$miss" ]; then
    mc_alert "$1" GIT_OBJECT_MISSING "the git copy ${MC_FUNNEL_WT:-?} lacks commit ${miss:0:12}, which its commit-graph names; one on-demand fetch did not restore it (${_PQ_RS_FETCHWHY:-no fetch this tick}). PR head ${2:0:12} is held out of the queue. Repair: bin/git-copy-check.sh --repair."
    printf 'held %s\n' "$7"; return 0
  fi
  mc_alert "$1" SCHEMA_RESTAMP "head ${2:0:12} has a schema fragment stamped before main's newest (${4:--}) and the conductor could not restamp it: $7. It is held out of the queue. Rename the fragment to the current UTC minute (git mv) and push, or set MC_SCHEMA_RESTAMP=0 to queue it as it is."
  printf 'held %s\n' "$7"
}

# _pq_rs_failwhy <key> <head> <top> — the reason the last terminal answer for
#   this (PR, head, main's newest) recorded. Nothing when none was recorded.
_pq_rs_failwhy() {
  local f
  declare -F mc_attempt_lines >/dev/null || return 0
  f=$(mktemp "${TMPDIR:-/tmp}/pq-restamp-why.XXXXXX") || return 0
  mc_attempt_lines restampfailwhy "$1" "$f"
  awk -v h="$2" -v t="$3" '$3 == h && $4 == t { l = $0; sub(/^[^ ]+ [^ ]+ [^ ]+ [^ ]+ ?/, "", l); w = l } END { if (w != "") print w }' "$f" 2>/dev/null
  rm -f "$f"
}

# _pq_rs_said <key> <head> <top> <main> — a terminal answer was given for this
#   (PR, head, main's newest stamp). Each tick that asks again writes one line
#   `restampsaid <key> <head> <top> <tick>` (BH-11635).
#   rc 0  still held: _PQ_RS_WHY is the recorded reason, _PQ_RS_LEFT the ticks
#         left (a number), `never` (knob 0) or `unknown` (no line reader).
#   rc 1  MC_RESTAMP_FAIL_RETRY_TICKS ticks have asked: the restampfail,
#         restampfailwhy and restampsaid lines of this (head, top) are cleared,
#         one SCHEMA_RESTAMP retry line is logged, and the restamp runs again.
#   Knob MC_RESTAMP_FAIL_RETRY_TICKS (row catalog/lanes.d/merge-conductor.knobs.d/
#   MC_RESTAMP_FAIL_RETRY_TICKS.json): the code fallback is 12; 0 = never retry.
_pq_rs_said() {
  local key="$1" head="$2" top="$3" main="$4" max="${MC_RESTAMP_FAIL_RETRY_TICKS:-12}" tick f n line
  case "$max" in ''|*[!0-9]*) max=12 ;; esac
  _PQ_RS_WHY=$(_pq_rs_failwhy "$key" "$head" "$top")
  [ -n "$_PQ_RS_WHY" ] || _PQ_RS_WHY="reason not recorded"
  _PQ_RS_LEFT=never
  [ "$max" = 0 ] && return 0
  _PQ_RS_LEFT=unknown
  declare -F mc_attempt_lines >/dev/null && declare -F mc_attempt_clear >/dev/null || return 0
  tick="${MC_TICK_ID:-$(date -u +%s)}"; tick="${tick//[^A-Za-z0-9._:-]/_}"
  line="restampsaid $key $head $top $tick"
  mc_attempt_has "$line" 2>/dev/null || mc_attempt_put "$line"
  f=$(mktemp "${TMPDIR:-/tmp}/pq-restamp-said.XXXXXX") || return 0
  mc_attempt_lines "restampsaid|restampfailwhy" "$key" "$f"
  n=$(awk -v h="$head" -v t="$top" '$1 == "restampsaid" && $3 == h && $4 == t { c++ } END { print c + 0 }' "$f" 2>/dev/null)
  if [ "${n:-0}" -lt "$max" ]; then _PQ_RS_LEFT=$((max - ${n:-0})); rm -f "$f"; return 0; fi
  while IFS= read -r line; do
    mc_attempt_clear "${line%% *}" "$key" "${line#* * }"
  done < <(awk -v h="$head" -v t="$top" '$3 == h && $4 == t' "$f" 2>/dev/null)
  rm -f "$f"
  mc_attempt_clear restampfail "$key" "$head $top"
  _pq_rs_line "$key" retry "$head" - "$main" 0 "held $n ticks after: $_PQ_RS_WHY; the restamp runs again"
  return 1
}

# _pq_rs_plan <repo> <main> <head> <errfile> — sr_plan with only the
#   conductor's credential (BH-11723): the ambient credential.helper list is
#   cleared through GIT_CONFIG_COUNT, so an on-demand fetch inside it is
#   answered by the GIT_ASKPASS that mc_funnel_repo armed. Sets plan, rc and
#   why (the first stderr line) in the caller (_pq_rs_run's locals).
_pq_rs_plan() {
  plan=$(GIT_CONFIG_COUNT=1 GIT_CONFIG_KEY_0=credential.helper GIT_CONFIG_VALUE_0='' sr_plan "$1" "$2" "$3" 2>"$4") || rc=$?
  why=$(head -n 1 "$4" 2>/dev/null)
}

# _pq_rs_fetch_secs -> the bound of the repair fetch, in seconds. The lane knob
#   MC_GIT_REPAIR_FETCH_SECS (row catalog/lanes.d/merge-conductor.knobs.d/
#   MC_GIT_REPAIR_FETCH_SECS.json), else the env, else 60 (the code fallback).
_pq_rs_fetch_secs() {
  local v=""
  command -v lane_knob >/dev/null 2>&1 && v=$(lane_knob merge-conductor MC_GIT_REPAIR_FETCH_SECS "${P:-}" 2>/dev/null)
  [ -n "$v" ] || v="${MC_GIT_REPAIR_FETCH_SECS:-60}"
  case "$v" in ''|*[!0-9]*|0) v=60 ;; esac
  printf '%s' "$v"
}

# _pq_rs_run <slug> <head> <main> — the git half, under the git lock. Sets
#   _PQ_RS (the answer) and _PQ_RS_TOP. Never pushes on a stale read.
_pq_rs_run() {
  local slug="$1" head="$2" main="$3" repo="$MC_FUNNEL_WT" plan rc=0 wt new n prc=0 remote_sha err why miss fwhy res
  _PQ_RS=""; _PQ_RS_TOP=""; _PQ_RS_PAIRS=""; _PQ_RS_FETCHWHY=""
  if ! git -C "$repo" -c credential.helper= fetch -q origin main "$head" >/dev/null 2>&1; then
    _PQ_RS="transient the fetch of main and ${head:0:12} failed"; return 0
  fi
  git -C "$repo" cat-file -e "$main^{commit}" 2>/dev/null || main=$(git -C "$repo" rev-parse --verify --quiet origin/main 2>/dev/null)
  [ -n "$main" ] || { _PQ_RS="transient origin/main does not resolve after the fetch"; return 0; }
  err=$(mktemp "${TMPDIR:-/tmp}/pq-restamp-err.XXXXXX") || { _PQ_RS="transient cannot make a temp file"; return 0; }
  _pq_rs_plan "$repo" "$main" "$head" "$err"
  # BH-11723: the copy lost a commit its commit-graph names. Fetch that one
  # commit one time per (PR, head, commit), then ask sr_plan again.
  miss=""; [ "$rc" = 2 ] && declare -F gmc_sha >/dev/null && miss=$(gmc_sha "$why")
  if [ -n "$miss" ] && ! mc_attempt_has "gitrepair ${KEY:-$slug} $head $miss" 2>/dev/null; then
    mc_attempt_put "gitrepair ${KEY:-$slug} $head $miss"
    if fwhy=$(gmc_fetch "$repo" "$miss" "$(_pq_rs_fetch_secs)"); then res=fetched; else res=failed; fi
    mc_log "${KEY:-$slug} GIT_REPAIR $res repo=$repo commit=${miss:0:12} reason=$fwhy"
    _PQ_RS_FETCHWHY="$fwhy"
    rc=0; _pq_rs_plan "$repo" "$main" "$head" "$err"
  fi
  rm -f "$err"
  _PQ_RS_TOP=$(sr_top "$repo" "$main")
  [ "$rc" = 0 ] && [ -z "$plan" ] && { _PQ_RS=none; return 0; }
  _PQ_RS_PAIRS="$plan"
  # A terminal answer for this (PR, head, main's newest) was already given.
  # It ends after MC_RESTAMP_FAIL_RETRY_TICKS ticks (_pq_rs_said rc 1, BH-11635).
  if mc_attempt_has "restampfail ${KEY:-$slug} $head ${_PQ_RS_TOP:--}" 2>/dev/null \
     && _pq_rs_said "${KEY:-$slug}" "$head" "${_PQ_RS_TOP:--}" "$main"; then
    _PQ_RS=said; return 0
  fi
  [ "$rc" = 0 ] || { _PQ_RS="refused-0 sr_plan refused: ${why:-rc $rc}"; return 0; }
  n=$(grep -c . <<<"$plan")
  [ -n "${BR:-}" ] || { _PQ_RS="heldterm-$n no branch name for this PR"; return 0; }
  if declare -F mc_pool_rebase_enabled >/dev/null && mc_pool_rebase_enabled "${P:-}"; then
    _PQ_RS="heldterm-$n REBASE_ON_POOL is on for ${P:-?}: the hub does not push PR branches (BH-486)"; return 0
  fi
  # A reviewed head is never moved here (BH-9154): the conductor rebase
  # (mc_rebase) restamps it. After the pool check, because the pool rebase
  # (rebase_job_run) does not restamp.
  if [ "${VERDICT:-}" = APPROVE ] && [ "${REVIEWED:-}" = "$head" ]; then _PQ_RS="deferred $n"; return 0; fi
  wt=$(mktemp -d "${TMPDIR:-/tmp}/pq-restamp.XXXXXX") || { _PQ_RS="transient cannot make a temp worktree"; return 0; }
  rmdir "$wt"
  if ! git -C "$repo" worktree add -q --detach "$wt" "$head" >/dev/null 2>&1; then
    _PQ_RS="transient git worktree add failed"; return 0
  fi
  rc=0; new=$(sr_apply "$wt" "$main" 2>"$wt.err") || rc=$?
  if [ "$rc" != 0 ]; then
    _PQ_RS="refused-$n sr_apply rc $rc: $(head -n 1 "$wt.err" 2>/dev/null)"
  else
    command -v hold_push >/dev/null 2>&1 || { declare -F mc_hold_push_load >/dev/null && mc_hold_push_load; }
    if ! command -v hold_push >/dev/null 2>&1; then
      _PQ_RS="transient bin/lib/hold-push.sh is not loaded"
    else
      HOLD_PUSH_LOG="${MC_LOG:-}" hold_push -n "${P:-}" - "$wt" "$MC_REMOTE" HEAD "$BR" "$head" >/dev/null 2>"$wt.err" || prc=$?
      case "$prc" in
        0) remote_sha=$(git -C "$repo" -c credential.helper= ls-remote "$MC_REMOTE" "refs/heads/$BR" 2>/dev/null | awk 'NF {print $1; exit}')
           if [ "$remote_sha" = "$new" ]; then _PQ_RS="pushed $new $n"
           else _PQ_RS="refused-$n the push answered 0 but origin $BR is ${remote_sha:-unreadable}, not ${new:0:12}"; fi ;;
        3|4) _PQ_RS="transient $(tail -n 1 "$wt.err" 2>/dev/null | sed 's/^.*\[hold-push\] //')" ;;
        *) _PQ_RS="refused-$n the push was refused (rc $prc): $(tail -n 1 "$wt.err" 2>/dev/null | sed 's/^.*\[hold-push\] //')" ;;
      esac
    fi
  fi
  rm -f "$wt.err"
  git -C "$repo" worktree remove --force "$wt" >/dev/null 2>&1 || { rm -rf "$wt"; git -C "$repo" worktree prune >/dev/null 2>&1; }
  return 0
}

# _pq_rs_body <slug> <num> <key> — the old fragment names in the PR body become
#   the new ones (_PQ_RS_PAIRS): one gh_rest GET and, only when the text
#   changed, one gh_rest PATCH. Prints nothing; one log line; rc 0 always.
_pq_rs_body() {
  local slug="$1" num="$2" key="$3" f rc=0
  [ -n "${_PQ_RS_PAIRS:-}" ] && [[ "$num" =~ ^[0-9]+$ ]] || return 0
  declare -F gh_rest >/dev/null || { mc_log "$key SCHEMA_RESTAMP body failed pr=$num reason=gh_rest is not loaded"; return 0; }
  f=$(mktemp "${TMPDIR:-/tmp}/pq-restamp-body.XXXXXX") || { mc_log "$key SCHEMA_RESTAMP body failed pr=$num reason=no temp file"; return 0; }
  # Two steps, never a pipe: with no pipefail a failed GET into jq reads as an empty body.
  if ! gh_rest GET "repos/$slug/pulls/$num" > "$f.json" 2>/dev/null || ! jq -j '.body // ""' "$f.json" > "$f" 2>/dev/null; then
    mc_log "$key SCHEMA_RESTAMP body failed pr=$num reason=the body read failed"
  else
    sr_text_rewrite "$_PQ_RS_PAIRS" "$f" || rc=$?
    case "$rc" in
      0) if gh_rest PATCH "repos/$slug/pulls/$num" -F "body=@$f" >/dev/null 2>&1; then
           mc_log "$key SCHEMA_RESTAMP body patched pr=$num reason=the old fragment name(s) now name the restamped path"
         else
           mc_log "$key SCHEMA_RESTAMP body failed pr=$num reason=the body patch failed"
         fi ;;
      1) mc_log "$key SCHEMA_RESTAMP body unchanged pr=$num reason=the body names no old fragment" ;;
      *) mc_log "$key SCHEMA_RESTAMP body failed pr=$num reason=sr_text_rewrite rc $rc" ;;
    esac
  fi
  rm -f "$f" "$f.json"
  return 0
}

# pq_restamp_wanted <slug> — rc 0 = run the hook. No credential, lock, fetch or
#   network: the knob, ACTIONS, the lib, and a clone whose origin/main has a
#   stamp fragment. pq_gate asks it with MC_PREQUEUE_GATE=0 (BH-8062), so a gate
#   that is off reads the main tip only when a hook can act.
pq_restamp_wanted() {
  [ "$(_pq_rs_knob)" != 0 ] || return 1
  [ "${ACTIONS:-0}" = 1 ] || return 1
  command -v sr_plan >/dev/null 2>&1 || { [ -r "$_pq_rs_dir/../schema-restamp.sh" ] && . "$_pq_rs_dir/../schema-restamp.sh"; }
  command -v sr_plan >/dev/null 2>&1 || return 1
  declare -F gmc_fetch >/dev/null || { [ -r "$_pq_rs_dir/../git-missing-commit.sh" ] && . "$_pq_rs_dir/../git-missing-commit.sh"; }
  # Cheapest first, with no credential, lock or fetch: a repo the conductor has
  # no clone of, or whose clone's origin/main has no stamp fragment, cannot have
  # a stale one. Every repo without worker/*/schema.d stops here.
  local lr; lr=$(_pq_rs_local "${1:-}") || return 1
  [ -n "$(sr_top "$lr" origin/main 2>/dev/null)" ]
}

pq_restamp() {
  local slug="${1:-}" num="${2:-}" head="${3:-}" main="${4:-}" key rc=0 why new n
  key="${KEY:-$slug#$num}"
  pq_restamp_wanted "$slug" || { echo none; return 0; }
  [[ "$head" =~ ^[0-9a-f]{40}$ ]] && [[ "$main" =~ ^[0-9a-f]{40}$ ]] || { echo none; return 0; }
  if ! declare -F mc_funnel_repo >/dev/null || ! mc_funnel_repo "$slug" "${P:-}"; then
    _pq_rs_held "$key" "$head" "$main" "no clone of $slug could be had"; return 0
  fi
  mc_git_locked "${P:-}" _pq_rs_run "$slug" "$head" "$main" || rc=$?
  declare -F mc_git_auth_clear >/dev/null && mc_git_auth_clear
  if [ "$rc" = 99 ]; then _pq_rs_held "$key" "$head" "$main" "the git lock for ${P:-?} was busy"; return 0; fi
  case "${_PQ_RS:-}" in
    none) echo none ;;
    said)
      case "${_PQ_RS_LEFT:-unknown}" in
        never) n="never asked again (MC_RESTAMP_FAIL_RETRY_TICKS=0)" ;;
        unknown) n="asked again when main's newest stamp changes" ;;
        *) n="asked again in $_PQ_RS_LEFT tick(s)" ;;
      esac
      printf 'held %s\n' "restamp failed earlier for this head and main's newest stamp ${_PQ_RS_TOP:--}: ${_PQ_RS_WHY:-reason not recorded}; $n" ;;
    pushed\ *)
      read -r _ new n <<<"$_PQ_RS"
      _pq_rs_line "$key" pushed "$head" "$new" "$main" "$n" "renamed $n stale schema fragment(s) past main's newest ${_PQ_RS_TOP:--}"
      _pq_rs_body "$slug" "$num" "$key" >/dev/null 2>&1
      printf 'pushed %s %s\n' "$new" "$n" ;;
    deferred\ *)
      n="${_PQ_RS#deferred }"
      mc_attempt_has "restampdefer $key $head" 2>/dev/null || { mc_attempt_put "restampdefer $key $head"
        _pq_rs_line "$key" deferred-land "$head" - "$main" "$n" "an approval is bound to this head; the land rebase writes the restamp in its one push"; }
      printf 'deferred-land %s\n' "$n" ;;
    transient\ *) _pq_rs_held "$key" "$head" "$main" "${_PQ_RS#transient }" ;;
    refused-*|heldterm-*)
      why="${_PQ_RS#*-}"
      _pq_rs_fail "$key" "$head" "$main" "$_PQ_RS_TOP" "${_PQ_RS%%-*}" "${why%% *}" "${why#* }" ;;
    *) _pq_rs_held "$key" "$head" "$main" "the restamp gave no answer (rc $rc)" ;;
  esac
  return 0
}
