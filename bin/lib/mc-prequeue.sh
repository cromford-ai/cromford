#!/bin/bash
# bin/lib/mc-prequeue.sh — THE PRE-QUEUE ISOLATION GATE (BH-4545, slice BH-4547).
# Sourced by bin/merge-conductor.sh, never executed.
#
# THE CONTRACT. Before a READY head is marked ready or enqueued, the conductor
# asks pq_gate. It answers one word, sets PQ_VERDICT to it, and sets PQ_MAIN,
# PQ_WHY and PQ_SUITES:
#   proceed  enqueue as before (gate off, a non-red verdict, or no verdict)
#   hold     leave the row READY this tick; PQ_WHY says why (main tip
#            unreadable, a pending run, or a could-not-run record, BH-9919)
#   red      park the row prequeue-red; PQ_SUITES names at least one suite
#   rebase   a reused green whose head conflicts with current main (BH-5572);
#            PQ_WHY names the paths, the row goes to NEEDS_REBASE. Also a
#            stale schema stamp on a reviewed head (deferred-land, BH-9154):
#            then PQ_RESTAMP_LAND=1 (else 0) and the conductor spawns the
#            restamp rebase in the same tick (BH-9243)
#   defer    not dispatched: a later READY check refuses this head this tick
#            (BH-5572); PQ_WHY names it, and the caller must not enqueue
# Every proceed/red answer publishes prequeue-verdict through
# mc-prequeue.d/status.sh (BH-5441); hold, rebase and defer publish nothing.
#
# THE STORE. One file per (PR, head, main tip), one line each:
#   $MC_STATE_DIR/prequeue/<owner_repo>_<num>_<head>_<main>[_<fp>]
#   <state> <dispatched_at> <run_id|-> [alerted] <suites, comma-joined>
# state is green|no-selection|conflict|could-not-run|pending|red. A
# could-not-run holds (BH-9919, knob MC_PREQUEUE_CNR_HOLD below): it is not a
# pass. Any other word proceeds, and so does a red that names no suite:
# nothing parks unnamed.
#
# THE QUARANTINE DROP (BH-11379, mc-prequeue.d/main-red-split.sh): before a
# red answer the gate asks pq_quarantine_drop. A suite with an active
# suite_quarantine row of the repo leaves PQ_SUITES; none left answers proceed
# and PQ_QDROP names the dropped suites. Knob MC_PREQUEUE_QUARANTINE_READ.
#
# THE HOOKS. Nothing in this file writes a verdict. Siblings drop a file into
# bin/lib/mc-prequeue.d/ that defines pq_resolve <slug> <num> <url> <head>
# <main> <path>; on a miss or a pending entry the gate asks it. Without one, a
# miss proceeds, which is the conductor's behaviour before this gate existed.
# Two hooks run before the cache read and can hold a head: pq_restamp
# (mc-prequeue.d/restamp.sh, BH-6842) and pq_mignum
# (mc-prequeue.d/migration-numbers.sh, BH-7671), which renumbers a head's added
# migration whose number main or a queued PR took, pushes, and holds.
# pq_clash (mc-prequeue.d/render-clash.sh, BH-11027 item 2) then holds a head
# that changes a render (or its fragments) while a queued PR changes its
# fragments (or the render): the pair never shares a Mergify batch.
# A third, pq_fastlint (mc-prequeue.d/fast-lints.sh, BH-8473), runs after them,
# also before the cache read and in both gate modes: a fast lint set on the
# head merged onto the main tip. An item red there and green on main answers
# red with PQ_SUITES naming it and PQ_PATH empty; every other answer goes on.
#
# THE KNOBS (lane merge-conductor; defaults in PQ_KNOB_DEFAULTS below):
# MC_PREQUEUE_GATE is the gate itself. No seed row ships for
# lane.merge-conductor.mc_prequeue_gate (BH-8062, option 1): the code fallback 1
# keeps the CI pre-queue gate on beside the builder's selection gate
# (bin/selection-gate.sh). An operator sets the row to 0 per
# docs/notes/2026-10-24-BH-8062-builder-selection-gate.md; rollback: the row to 1.
# 0 skips only the verdict (cache read, pq_resolve, dispatch). When pq_restamp,
# pq_mignum or pq_fastlint can act (pq_restamp_wanted / pq_mignum_wanted /
# pq_fastlint_wanted, no network), the main-tip read and the hooks still run,
# so an unreadable tip still holds and a fast lint red still parks.
# MC_PREQUEUE_FALLBACK (BH-8801, default 1, 0 = off) applies only with the gate
# at 0: the gate reads the PR body's selection-gate marker for the current head
# (_pq_gate_record, LR_GR_RE of bin/lib/lead-review/gate-record.sh). rc 0,
# no-selection or off proceeds as the gate off does. rc could-not-run, or no
# marker for this head, logs one `PREQUEUE_FALLBACK <slug#num> <head>
# gate-record=<rc|missing>` line and runs the verdict as the gate on does. A
# body it cannot read logs one `PREQUEUE_FALLBACK_UNREAD <slug#num> <head>`
# line and takes the gate-off path, as before. Rollback: the row
# lane.merge-conductor.mc_prequeue_fallback to 0.
# THE HOTFIX SKIP (BH-8769, no knob; mc-prequeue.d/hotfix-skip.sh): a READY
# head labelled MC_MAIN_RED_LABEL in a mergify repo takes the gate-off path in
# both gate modes, with no fallback, and publishes the skipped text.
# MC_PREQUEUE_CARRY (BH-8769, default 1, 0 = off) lets pq_resolve ask
# pq_impact_reuse (mc-prequeue.d/dispatch.sh); a carried green's status names
# the main it was proven on and the main it was carried to (status.sh).
# Rollback: the row lane.merge-conductor.mc_prequeue_carry to 0.
# MC_PREQUEUE_FAST_LINTS (BH-8473) 1 runs the fast lint set before the queue;
# MC_PREQUEUE_FAST_LINTS_BUDGET_S and MC_PREQUEUE_FAST_LINTS_JOBS bound it, and
# MC_PREQUEUE_FAST_LINTS_SET picks catalog/prequeue-fast-lints.tsv rows
# (mc-prequeue.d/fast-lints.sh).
# MC_PREQUEUE_FRESH_COMMITS (BH-6335) is how many commits behind the current
# main a reused non-red verdict's main may be (mc-prequeue.d/dispatch.sh).
# MC_PREQUEUE_TRACE (BH-6335) 1 asks the gate to run its suites under the trace
# (mc-prequeue.d/learned.sh).
# MC_PREQUEUE_CNR_HOLD (BH-9919, default 1, 0 = off; row
# lane.merge-conductor.mc_prequeue_cnr_hold, fragment
# catalog/lanes.d/merge-conductor.knobs.d/MC_PREQUEUE_CNR_HOLD.json) 1 makes a
# could-not-run record for (PR, head, main) a hold, not a proceed: the head is
# not queue-ready, and the next main is a new key and a new run. The resolver
# (mc-prequeue.d/dispatch.sh) never answers proceed on one and never reuses an
# older main's one. Rollback: the row to 0. Its default is NOT in
# PQ_KNOB_DEFAULTS on purpose: that list is shared (BH-10022 conflicted on it),
# and pq_knob reads an unset knob as "", which is not 0, so on.
# MC_PREQUEUE_CNR_RETRY_MAX (BH-10645, default 3, 0 = off) caps that hold per
# (PR, head): past that many retries the next could-not-run proceeds with the
# queue-solo label and one warn (mc-prequeue.d/cnr-cap.sh).
# MC_PREQUEUE_RENDER_CLASH (BH-11027, default 1, 0 = off) holds a head whose
# render/fragment change clashes with a queued PR until that PR merges
# (mc-prequeue.d/render-clash.sh; MC_PREQUEUE_RENDER_CLASH_CLAIM_S and
# MC_PREQUEUE_RENDER_CLASH_QUEUED_MAX bound it).
# MC_PREQUEUE_IMPACT_REUSE (BH-6924) 1 reuses an older main's green verdict when
# the main move misses the PR's impact set; MC_PREQUEUE_IMPACT_MAX_S bounds the
# age of that verdict (mc-prequeue.d/impact-reuse.sh).
# MC_PREQUEUE_PARK_AFTER_REDS (BH-10022, default 2, 0 = off): a head red that
# many times on the same invariant, each on its own main, answers red from its
# newest red and is not dispatched again for a newer main; a new head sha
# starts at 0 (mc-prequeue.d/dispatch.sh pq_park_reds). Rollback: the row
# lane.merge-conductor.mc_prequeue_park_after_reds to 0.
#
# THE CALL BUDGET (BH-7029, knob MC_PREQUEUE_CALL_BUDGET_S, default 150, 0 =
# off). Each call of the gate (main-tip, restamp, resolve and the resolver's
# own calls, status) runs through pq_call (mc-prequeue.d/call-bound.sh): one
# PREQUEUE_CALL timing line each. The gate's calls share one budget, never
# above 3/4 of MC_STEP_TIMEOUT_S nor past MC_WORKER_DEADLINE_AT minus 15 s.
# When it passes, a read in flight is killed, no later call starts, and the
# answer is hold with PQ_WHY and one PREQUEUE_CALL_TIMEOUT line naming the call:
# the row stays READY, the next tick asks again, and nothing the gate learned
# past the budget counts. A budget under 1 s holds at once, with no call.
#
# THE GIT LOCK WAIT (BH-7376, knob MC_PREQUEUE_GIT_LOCK_WAIT_S, default 5). The
# gate never sits on the project's git lock: pq_restamp (a write, so the call
# budget never cuts it) and pq_merge_test waited MC_GIT_LOCK_WAIT (180 s) for a
# lock rebase workers hold, and a keyed READY run's prequeue step took up to
# 265 s (hub, 2026-10-17/18) until `timeout` killed the run before enqueue.
# A busy lock is a hold (restamp) or no answer (merge test), and the next run
# asks again. A dispatch never waits for its run: pq_dispatch writes `pending`
# for (PR, head, main) and the gate holds; a later run reads the verdict.

PQ_KNOB_DEFAULTS="MC_PREQUEUE_GATE=1 MC_PREQUEUE_FRESH_S=1800 MC_PREQUEUE_DEADLINE_S=2400 MC_PREQUEUE_REUSE=1 MC_BATCH_SOLO=1 MC_BATCH_SOLO_MAX_MEMBERS=13 MC_PREQUEUE_FRESH_COMMITS=3 MC_PREQUEUE_TRACE=1 MC_PREQUEUE_IMPACT_REUSE=1 MC_PREQUEUE_IMPACT_MAX_S=21600 MC_PREQUEUE_CALL_BUDGET_S=150 MC_PREQUEUE_GIT_LOCK_WAIT_S=5 MC_PREQUEUE_FAST_LINTS=1 MC_PREQUEUE_FAST_LINTS_BUDGET_S=90 MC_PREQUEUE_FAST_LINTS_JOBS=4 MC_PREQUEUE_FAST_LINTS_RESERVE_S=10 MC_PREQUEUE_CARRY=1 MC_PREQUEUE_FALLBACK=1 MC_PREQUEUE_PARK_AFTER_REDS=2"

# pq_knob <NAME> — a merge-conductor lane knob for this project, a non-negative
#   integer, else its default from PQ_KNOB_DEFAULTS (the _bej_knob pattern).
pq_knob() {
  local n="${1:-}" d="" kv v
  for kv in $PQ_KNOB_DEFAULTS; do [ "${kv%%=*}" = "$n" ] && d="${kv#*=}"; done
  if command -v lane_knob >/dev/null 2>&1; then v=$(lane_knob merge-conductor "$n" "${P:-}" 2>/dev/null)
  else v="${!n:-}"; fi
  case "$v" in ''|*[!0-9]*) v="$d" ;; esac
  printf '%s' "$v"
}

# pq_cnr_why <head> <main> <why> — PQ_WHY of a could-not-run hold (BH-9919).
pq_cnr_why() {
  printf 'prequeue gate could not run on head %s main %s (%s): not queue-ready; asked again when main moves' \
    "${1:0:8}" "${2:0:12}" "${3:-unknown}"
}

# pq_cnr_stale <path> — rc 0 when the entry is a could-not-run the hold
#   (MC_PREQUEUE_CNR_HOLD) keeps, written MC_PREQUEUE_CNR_RETRY_S or more ago
#   (file mtime: a deadline record's dispatch time is old at birth). The gate
#   and the dispatch then ask again for the same (PR, head, main): a hold on an
#   unmoved main (an Actions outage) never lasts for good. 0 = never retry.
#   Sets _pq_cnr_mt (the record's mtime): the gate makes it PQ_CNR_FLOOR, and
#   adopt and the dispatch dedup never take a run created before it (the run
#   that failed), so the retry pays for a new run.
# fallback 1800: settings row lane.merge-conductor[.<project>].mc_prequeue_cnr_retry_s (catalog/lanes.d/merge-conductor.knobs.d/MC_PREQUEUE_CNR_RETRY_S.json); not in PQ_KNOB_DEFAULTS for the reason MC_PREQUEUE_CNR_HOLD is not.
pq_cnr_stale() {
  local f="${1:-}" r st mt
  read -r st _ <<<"$(pq_cache_get "$f")"
  [ "$st" = could-not-run ] && [ "$(pq_knob MC_PREQUEUE_CNR_HOLD)" != 0 ] || return 1
  r=$(pq_knob MC_PREQUEUE_CNR_RETRY_S); [ -n "$r" ] || r=1800
  [ "$r" -gt 0 ] || return 1
  mt=$(stat -c %Y "$f" 2>/dev/null || stat -f %m "$f" 2>/dev/null); case "$mt" in ''|*[!0-9]*) return 1 ;; esac
  [ $(( $(date +%s) - mt )) -ge "$r" ] || return 1
  _pq_cnr_mt="$mt"
}

# pq_cnr_rearm <path> — a stale could-not-run retry (PQ_CNR_FLOOR > 0) is
#   about to replace that entry: drop its old group sidecar (settle would read
#   the old group's could-not-run again) and keep the floor next to it
#   (<path>.cnrfloor), so settle never reads the run that failed (pq_read_run).
pq_cnr_rearm() {
  [ "${PQ_CNR_FLOOR:-0}" -gt 0 ] 2>/dev/null && [ -n "${1:-}" ] || return 0
  rm -f "$1.group" 2>/dev/null
  printf '%s\n' "$PQ_CNR_FLOOR" > "$1.cnrfloor" 2>/dev/null || true
}

# pq_key <slug> <num> <head> <main> [fp] -> the cache path for that key.
pq_key() { printf '%s/prequeue/%s_%s_%s_%s%s' "${MC_STATE_DIR:-}" "${1//\//_}" "$2" "$3" "$4" "${5:+_$5}"; }

# pq_cache_get <path> -> the entry's one line, or nothing.
pq_cache_get() { [ -r "${1:-}" ] && head -n1 "$1" 2>/dev/null; return 0; }

# pq_cache_put <path> <state> <dispatched_at> <run_id> <suites> [alerted]
#   One atomic write (tmp + mv). rc != 0 when it could not be written.
pq_cache_put() {
  local f="${1:-}" t
  [ -n "$f" ] && [ -n "${2:-}" ] || return 1
  t="$f.tmp.$$"
  mkdir -p "${f%/*}" 2>/dev/null \
    && printf '%s %s %s%s %s\n' "$2" "${3:--}" "${4:--}" "${6:+ alerted}" "${5:-}" > "$t" 2>/dev/null \
    && mv -f "$t" "$f" 2>/dev/null || { rm -f "$t" 2>/dev/null; return 1; }
}

# _pq_budget_s — the gate's effective call budget in seconds (THE CALL BUDGET):
#   the knob, capped by the step timeout and the worker deadline. 0 = off; a
#   value under 1 with the knob on is printed as is (the caller holds at once).
_pq_budget_s() {
  local b st now
  b=$(pq_knob MC_PREQUEUE_CALL_BUDGET_S)
  [ "$b" = 0 ] && { echo 0; return 0; }
  st=${MC_STEP_TIMEOUT_S:-240}; [[ "$st" =~ ^[0-9]+$ ]] || st=240
  [ "$st" -gt 0 ] && [ $((st * 3 / 4)) -lt "$b" ] && b=$((st * 3 / 4))
  if [[ "${MC_WORKER_DEADLINE_AT:-}" =~ ^[0-9]+$ ]]; then
    printf -v now '%(%s)T' -1
    [ $((MC_WORKER_DEADLINE_AT - now - 15)) -lt "$b" ] && b=$((MC_WORKER_DEADLINE_AT - now - 15))
  fi
  [ "$b" -ge 1 ] || b=-1
  echo "$b"
}

# _pq_end <verdict> — every answer after the budget started goes out here: the
# timer stops, PQ_VERDICT is set and the word is printed.
_pq_end() { _pq_budget_stop; PQ_VERDICT="$1"; echo "$1"; }

# _pq_over_hold <head> <budget> — the budget passed: one PREQUEUE_CALL_TIMEOUT
#   line naming the call that ran when it passed, and the hold.
_pq_over_hold() {
  local c=""
  { read -r c < "$_pq_cf.over"; } 2>/dev/null
  c="${c:-between-calls}"
  PQ_WHY="prequeue call $c ran past ${2}s; parked this tick, asked next tick"
  mc_log "$_pq_key PREQUEUE_CALL_TIMEOUT call=$c budget=${2}s head=${1:0:8}" 2>/dev/null
  _pq_end hold
}

# _pq_hooks_wanted <slug> — rc 0 when pq_restamp, pq_mignum, pq_clash or pq_fastlint can
#   act (their cheap *_wanted checks, no network).
_pq_hooks_wanted() {
  { declare -F pq_restamp >/dev/null && { ! declare -F pq_restamp_wanted >/dev/null || pq_restamp_wanted "$1"; }; } \
    || { declare -F pq_mignum >/dev/null && pq_mignum_wanted; } \
    || { declare -F pq_clash >/dev/null && pq_clash_wanted "$1"; } \
    || { declare -F pq_fastlint >/dev/null && pq_fastlint_wanted; }
}

# _pq_gate_record <slug> <num> <head> — sets _pq_gr to the selection-gate
#   record of <head> in the PR body (BH-8801): 0|no-selection|off|could-not-run
#   as the marker says, missing when no marker names <head>, unread when the
#   body read failed. A could-not-run marker for <head> wins over another marker
#   for <head>. Runs in the caller's shell, so pq_call times the read under the
#   gate's call budget. The extraction and LR_GR_RE are those of lr_gate_record
#   (bin/lib/lead-review/gate-record.sh).
_pq_gate_record() {
  local slug="$1" num="$2" head="$3" raw="" body lines line mh mr got=""
  _pq_gr=unread
  pq_call gate-record mc_rest_var raw gh_rest GET "repos/$slug/pulls/$num" || return 0
  # Two steps, never a pipe: a failed read into jq reads as an empty body.
  body=$(jq -j '.body // ""' <<<"$raw" 2>/dev/null) || return 0
  [ -n "${LR_GR_RE:-}" ] || . "$(dirname "${BASH_SOURCE[0]}")/lead-review/gate-record.sh" 2>/dev/null
  _pq_gr=missing
  [ -n "${LR_GR_RE:-}" ] || return 0
  lines=$(grep -oE '<!--[[:space:]]*selection-gate:[^>]*>' <<<"$body" | sort -u)
  while IFS= read -r line; do
    [[ "$line" =~ $LR_GR_RE ]] || continue
    mh="${BASH_REMATCH[1]}"; mr="${BASH_REMATCH[3]}"
    [ "$mh" = "$head" ] || continue
    [ "$mr" = could-not-run ] && { _pq_gr=could-not-run; return 0; }
    [ -n "$got" ] || got="$mr"
  done <<<"$lines"
  [ -n "$got" ] && _pq_gr="$got"
  return 0
}

# pq_gate <slug> <num> <url> <head> <pbase> — see THE CONTRACT above. The
# verdict is _pq_gate_verdict's. THE AFTER HOOK (BH-9919): when a conductor
# fragment defines pq_gate_after <slug> <num> <url> <head> <pbase>, the gate
# asks it once after the verdict; it may change PQ_VERDICT and PQ_WHY. The
# gate then echoes PQ_VERDICT and keeps the verdict's rc. No hook: the verdict
# answers as it is. (A fragment must not redefine pq_gate, BH-7453.)
pq_gate() {
  declare -F pq_gate_after >/dev/null || { _pq_gate_verdict "$@"; return; }
  local rc=0
  _pq_gate_verdict "$@" >/dev/null || rc=$?
  pq_gate_after "$@"
  echo "$PQ_VERDICT"
  return "$rc"
}

# _pq_gate_verdict <slug> <num> <url> <head> <pbase> — the verdict itself.
_pq_gate_verdict() {
  local slug="${1:-}" num="${2:-}" url="${3:-}" head="${4:-}" pbase="${5:-}" raw="" rc=0 path line st rest b
  # THE GIT LOCK WAIT (BH-7376): every mc_git_locked call under this gate
  # (pq_restamp, pq_merge_test) waits at most this long for the project's git
  # lock; a busy lock answers hold or no-answer, as it always did. Local, so it
  # ends with the gate.
  local MC_GIT_LOCK_WAIT; MC_GIT_LOCK_WAIT=$(pq_knob MC_PREQUEUE_GIT_LOCK_WAIT_S)
  PQ_VERDICT=proceed; PQ_MAIN=""; PQ_WHY=""; PQ_SUITES=""; PQ_PATH=""; PQ_OFF_WHY=""; PQ_RESTAMP_LAND=0; PQ_QDROP=""
  _pq_wf=""; _pq_key="$slug#$num"; _pq_cs=(); _pq_cl=()
  # THE GATE OFF (BH-8062). MC_PREQUEUE_GATE=0 turns off only the verdict: the
  # cache read and the prequeue-gate.yml dispatch. pq_restamp, pq_mignum and
  # pq_fastlint below still run when one can act (its cheap *_wanted check, no
  # network), because a stale stamp, a taken number or a red lint turns main
  # red after the merge whatever the gate says. When none can act, no main tip
  # is read.
  # THE HOTFIX SKIP (BH-8769, mc-prequeue.d/hotfix-skip.sh) takes the same path
  # in both gate modes and wins over the fallback. THE FALLBACK (BH-8801,
  # MC_PREQUEUE_FALLBACK): with the gate off, a head whose selection-gate record
  # is could-not-run or missing gets the verdict anyway (off back to 0 below).
  local off=0 fb=0
  if declare -F pq_hotfix_skip >/dev/null && pq_hotfix_skip "$slug" "$num" "$head"; then
    off=1
  elif [ "$(pq_knob MC_PREQUEUE_GATE)" = 0 ]; then
    off=1; fb=$(pq_knob MC_PREQUEUE_FALLBACK)
  fi
  if [ "$off" = 1 ] && [ "$fb" = 0 ] && ! _pq_hooks_wanted "$slug"; then
    declare -F pq_status_gate >/dev/null && pq_call -w status pq_status_gate "$slug" "$head" "$url" off; echo proceed; return 0
  fi
  b=$(_pq_budget_s)
  if [ "$b" = -1 ]; then
    PQ_WHY="no prequeue time left in this worker (worker deadline or step timeout too near); asked next tick"
    mc_log "$_pq_key PREQUEUE_CALL_TIMEOUT call=none budget=0s head=${head:0:8}" 2>/dev/null
    PQ_VERDICT=hold; echo hold; return 0
  fi
  [ "$b" != 0 ] && _pq_budget_start "$b"
  local t0=$SECONDS
  if [ "$off" = 1 ] && [ "$fb" != 0 ]; then
    _pq_gate_record "$slug" "$num" "$head"
    pq_over && { _pq_over_hold "$head" "$b"; return 0; }
    case "$_pq_gr" in
      could-not-run|missing)
        mc_log "PREQUEUE_FALLBACK $_pq_key $head gate-record=$_pq_gr" 2>/dev/null; off=0 ;;
      unread)
        mc_log "PREQUEUE_FALLBACK_UNREAD $_pq_key $head" 2>/dev/null ;;
    esac
    if [ "$off" = 1 ] && ! _pq_hooks_wanted "$slug"; then
      _pq_budget_stop; PQ_VERDICT=proceed
      declare -F pq_status_gate >/dev/null && pq_call -w status pq_status_gate "$slug" "$head" "$url" off
      echo proceed; return 0
    fi
  fi
  # An unreadable tip holds, a quota refusal (rc 75) included: never a guess at main.
  [ -n "$pbase" ] && { pq_call main-tip mc_rest_var raw gh_rest GET "repos/$slug/commits/$pbase" || rc=$?; }
  pq_over && { _pq_over_hold "$head" "$b"; return 0; }
  [ "$rc" = 0 ] && PQ_MAIN=$(jq -r '.sha // empty' <<<"$raw" 2>/dev/null)
  if [ "$rc" != 0 ] || [[ ! "$PQ_MAIN" =~ ^[0-9a-f]{40}$ ]]; then
    PQ_MAIN=""; PQ_WHY="main tip unreadable, asked next tick"; _pq_end hold; return 0
  fi
  # BH-6842: a stale schema stamp is restamped before the queue (mc-prequeue.d/
  # restamp.sh). A push or a refusal holds this tick and publishes nothing.
  local rs="" rw rn
  declare -F pq_restamp >/dev/null && rs=$(pq_call -w restamp pq_restamp "$slug" "$num" "$head" "$PQ_MAIN" 2>/dev/null | tail -n 1)
  case "$rs" in
    "pushed "*) read -r _ rw rn <<<"$rs"
      PQ_WHY="restamped ${rn:-?} schema fragment(s) to ${rw:0:12}; the new head is asked next tick"; _pq_end hold; return 0 ;;
    "held "*) PQ_WHY="schema restamp held: ${rs#held }"; _pq_end hold; return 0 ;;
    # BH-9154: a reviewed head is not pushed by the hook. It goes to the
    # conductor rebase, whose one push carries the restamp. PQ_RESTAMP_LAND=1
    # tells pr_worker this `rebase` is a stale stamp, not a conflict: it spawns
    # that rebase in the same tick (mc_pq_restamp_rebase, BH-9243).
    "deferred-land "*) PQ_WHY="stale schema stamp on a reviewed head: the conductor rebase restamps it in its one push"; PQ_RESTAMP_LAND=1; _pq_end rebase; return 0 ;;
  esac
  # BH-7671: a head whose added migration number main or a queued PR took is
  # renumbered before the queue (mc-prequeue.d/migration-numbers.sh). A push or
  # a refusal holds; the pushed head has no approval and is re-reviewed.
  local mn="" mnw mnn
  declare -F pq_mignum >/dev/null && pq_mignum_wanted && mn=$(pq_call -w mignum pq_mignum "$slug" "$num" "$url" "$head" "$PQ_MAIN" 2>/dev/null | tail -n 1)
  case "$mn" in
    "pushed "*) read -r _ mnw mnn <<<"$mn"
      PQ_WHY="renumbered ${mnn:-?} migration(s) to ${mnw:0:12}; the new head is re-reviewed before it queues"; _pq_end hold; return 0 ;;
    "held "*) PQ_WHY="migration number check held: ${mn#held }"; _pq_end hold; return 0 ;;
  esac
  pq_over && { _pq_over_hold "$head" "$b"; return 0; }
  # BH-11027 item 2: a render/fragment clash with a queued PR holds this head
  # until that PR merges (mc-prequeue.d/render-clash.sh). In this shell: it reads GitHub.
  if declare -F pq_clash >/dev/null && pq_clash_wanted "$slug"; then
    _PQ_RC=none; pq_call clash pq_clash "$slug" "$num" "$url" "$head" "$PQ_MAIN"
    pq_over && { _pq_over_hold "$head" "$b"; return 0; }
    case "$_PQ_RC" in "held "*) PQ_WHY="${_PQ_RC#held }"; _pq_end hold; return 0 ;; esac
  fi
  # BH-8473: the fast lint set on the head merged onto PQ_MAIN. A red parks in
  # both gate modes, before the cache read; PQ_PATH stays empty. Its budget is
  # the call budget left minus MC_PREQUEUE_FAST_LINTS_RESERVE_S (default 10 s),
  # so the call bound never cuts a sane knob.
  local fl=""
  declare -F pq_fastlint >/dev/null && pq_fastlint_wanted \
    && fl=$(pq_call fastlint pq_fastlint "$slug" "$num" "$url" "$head" "$PQ_MAIN" "$([ "$b" != 0 ] && echo $((b - (SECONDS - t0))) || echo 0)" 2>/dev/null | tail -n 1)
  pq_over && { _pq_over_hold "$head" "$b"; return 0; }
  case "$fl" in
    "red "?*) PQ_SUITES="${fl#red }"; PQ_VERDICT=red
      # The red publishes its status like every red (status.sh), inside the budget.
      if declare -F pq_status_gate >/dev/null; then
        pq_call -w status pq_status_gate "$slug" "$head" "$url"
        [ "$?" = 124 ] && pq_over && { _pq_over_hold "$head" "$b"; return 0; }
      fi
      _pq_end red; return 0 ;;
  esac
  # The gate off (BH-8062, above): the hooks ran and neither held.
  if [ "$off" = 1 ]; then
    _pq_budget_stop; PQ_VERDICT=proceed
    declare -F pq_status_gate >/dev/null && pq_call -w status pq_status_gate "$slug" "$head" "$url" off
    echo proceed; return 0
  fi
  path=$(pq_key "$slug" "$num" "$head" "$PQ_MAIN")
  export PQ_PATH="$path"
  line=$(pq_cache_get "$path")
  read -r st _ _ rest <<<"$line"
  # A could-not-run past its retry age is asked again, as a miss (pq_cnr_stale).
  PQ_CNR_FLOOR=0
  # BH-10645: past the retry cap it proceeds solo, never asked again (mc-prequeue.d/cnr-cap.sh).
  if [ "$st" = could-not-run ] && declare -F pq_cnr_cap >/dev/null && pq_cnr_cap "$slug" "$num" "$url" "$head" "$path"; then
    st=cnr-capped
  fi
  [ "$st" = could-not-run ] && pq_cnr_stale "$path" && { st=""; PQ_CNR_FLOOR="$_pq_cnr_mt"; }
  case "$st" in
    red)
      rest="${rest#alerted}"; rest=$(tr -s ' ' ',' <<<"${rest# }"); PQ_SUITES="${rest%,}"
      [ -n "$PQ_SUITES" ] && PQ_VERDICT=red ;;
    could-not-run)
      # BH-9919: a could-not-run record is not a pass (MC_PREQUEUE_CNR_HOLD).
      # fallback 1: settings row lane.merge-conductor[.<project>].mc_prequeue_cnr_hold (catalog/lanes.d/merge-conductor.knobs.d/MC_PREQUEUE_CNR_HOLD.json); unset or not a whole number reads "" here, which is not 0, so on
      if [ "$(pq_knob MC_PREQUEUE_CNR_HOLD)" != 0 ]; then
        read -r _ _ rest _ <<<"$line"
        PQ_VERDICT=hold; PQ_WHY=$(pq_cnr_why "$head" "$PQ_MAIN" "$rest")
      fi ;;
    ''|pending)
      if declare -F pq_resolve >/dev/null; then
        # The hook runs ONCE, in this shell, so the PQ_* it sets survive; its
        # word comes back through a file. Only an exact word passes, and a red
        # must still name a suite.
        local t; line=""
        if t=$(mktemp "${TMPDIR:-/tmp}/mc-pq.XXXXXX" 2>/dev/null); then
          pq_call resolve pq_resolve "$slug" "$num" "$url" "$head" "$PQ_MAIN" "$path" > "$t" 2>/dev/null
          line=$(tail -n1 "$t" 2>/dev/null); rm -f "$t"
        fi
        # A word the hook reached after the budget passed does not count.
        pq_over && { _pq_over_hold "$head" "$b"; return 0; }
        case "$line" in
          hold) PQ_VERDICT=hold ;;
          red) [ -n "$PQ_SUITES" ] && PQ_VERDICT=red ;;
          rebase) PQ_VERDICT=rebase ;;
          defer) PQ_VERDICT=defer ;;
        esac
      fi ;;
  esac
  # BH-11379: a red on suites the active quarantine holds drops them
  # (mc-prequeue.d/main-red-split.sh); none left answers proceed.
  if [ "$PQ_VERDICT" = red ] && declare -F pq_quarantine_drop >/dev/null; then
    pq_call quarantine pq_quarantine_drop "$slug"
    pq_over && { _pq_over_hold "$head" "$b"; return 0; }
  fi
  # The verdict was reached inside the budget: a slow status write does not
  # undo it. A status the budget refused to start is a hold, never a verdict
  # with no status behind it.
  if declare -F pq_status_gate >/dev/null; then
    pq_call -w status pq_status_gate "$slug" "$head" "$url"
    [ "$?" = 124 ] && pq_over && { _pq_over_hold "$head" "$b"; return 0; }
  fi
  _pq_end "$PQ_VERDICT"
}

# The call-budget defaults when mc-prequeue.d/call-bound.sh is not installed
# (a scratch tree that copies only some hooks): each call runs untimed in this
# shell, the budget never passes, and the gate acts as it did before BH-7029.
# call-bound.sh is sourced after these lines and replaces all four.
pq_call() { [ "${1:-}" = -w ] && shift; shift; "$@"; }
pq_over() { return 1; }
_pq_budget_start() { return 0; }
_pq_budget_stop() { return 0; }

for _pq_f in "$(dirname "${BASH_SOURCE[0]}")"/mc-prequeue.d/*.sh; do [ -r "$_pq_f" ] && . "$_pq_f"; done
unset _pq_f
