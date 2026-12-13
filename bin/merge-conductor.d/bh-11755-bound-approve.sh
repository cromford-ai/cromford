# shellcheck shell=bash
# bin/merge-conductor.d/bh-11755-bound-approve.sh - AN APPROVAL THE CONDUCTOR
# BOUND TO A HEAD ON AN EARLIER TICK STANDS ON THE NEXT TICK, AND A PR THAT
# REPEATS ONE STATE TRANSITION ON ONE HEAD RAISES ONE ALERT. Sourced by
# bin/merge-conductor.sh (the BH-7453 fragment block). Note:
# docs/notes/2026-12-12-BH-11755-head-moved-loop.md.
#
# THE CASE (2026-12-11..12). project-1 #903 had no build record and no
# jobs-ledger row. Each tick mc_verdict read `-`, mc_classify answered
# `HEAD_MOVED no verdict bound to head`, headbound_review consumed the lead
# MERGE-WITH-NOTES on that head and hb_approve_bind moved the row to
# WAIT_REVIEW ("reclassify next tick"). It stored the approval only in the
# record, the ledger row and the pr-state row; the first two did not exist and
# the next tick does not read the third. The loop ran 24 times.
#
# hb_approve_bind (config/mc-classify.d/4900-*.txt) now writes the attempts line
# `bvapprove <key> <head>` before its WAIT_REVIEW transition. pr_worker calls
# mc_bva_bound right after mc_lead_ready (a code-only line in
# config/merge-conductor.d/1300-*.txt), and mc_transition (bin/lib/mc/settle.sh)
# calls mc_stl_note on each state change. Code-only lines there on purpose: the
# split tests re-cut those files at `^ *# `.
#
# mc_bva_bound — reads pr_worker's KEY HEAD VERDICT REVIEWED HEADBOUND. rc 0 =
#   the caller sets VERDICT=APPROVE REVIEWED=HEAD for this tick. Cheapest first:
#   HEAD not 40 hex; APPROVE on HEAD already; a builder BLOCK or CONTRADICTION;
#   HEADBOUND blocked@HEAD; no exact line `bvapprove KEY HEAD` -> rc 1. Else
#   rc 0 and ONE `BOUND_APPROVE` log line per (PR, head), deduped in
#   state/merge-conductor/bound-approve/<id> (not in the attempts ledger, so
#   read_memo_fp does not move).
#
# mc_stl_note <key> <from> <to> <head> <url> — the loop guard. Counts each
#   (from, to) pair per (PR, head) in state/merge-conductor/same-transition/<id>
#   (`<head>\t<from>\t<to>\t<count>` lines, plus `alerted\t<head>`). A new head
#   resets the file. At SAME_TRANSITION_MAX of one pair: the `alerted` line
#   first, then ONE mc_alert naming the PR; after that, no more alerts for that
#   (PR, head). It never changes the transition. Always rc 0.
#
# Knob SAME_TRANSITION_MAX (row lane.merge-conductor.same_transition_max,
# catalog/lanes.d/merge-conductor.knobs.d/SAME_TRANSITION_MAX.json): 0 = off,
# not a whole number 0..100 = the code fallback 3. Both state dirs are pruned
# after mc_headclock_keep_d days (fallback 14).

# _mc_bva_knob <ENV> <fallback> — lane.merge-conductor[.<p>].<env>, else the
#   env var, else <fallback>.
_mc_bva_knob() {
  local v=""
  if command -v lane_knob >/dev/null 2>&1; then v=$(lane_knob merge-conductor "$1" "${P:-}" 2>/dev/null | tr -d '[:space:]'); fi
  [ -n "$v" ] || v="${!1:-}"
  [ -n "$v" ] || v="$2"
  printf '%s' "$v"
}

# _mc_bva_prune <dir> — drop per-PR files older than mc_headclock_keep_d days.
_mc_bva_prune() {
  local keep=14
  command -v mc_headclock_keep_d >/dev/null 2>&1 && keep=$(mc_headclock_keep_d 2>/dev/null)
  [[ "$keep" =~ ^[0-9]+$ ]] || keep=14
  [ -d "$1" ] && find "$1" -maxdepth 1 -type f -mtime +"$keep" -delete 2>/dev/null
  return 0
}

mc_bva_bound() {
  local d f have
  [[ "${HEAD:-}" =~ ^[0-9a-f]{40}$ ]] || return 1
  [ -n "${KEY:-}" ] || return 1
  [ "${VERDICT:-}" = APPROVE ] && [ "${REVIEWED:-}" = "$HEAD" ] && return 1
  case "${VERDICT:-}" in BLOCK|CONTRADICTION) return 1 ;; esac
  [ "${HEADBOUND:-}" = "blocked@$HEAD" ] && return 1
  mc_attempt_has "bvapprove $KEY $HEAD" 2>/dev/null || return 1
  [ -n "${MC_STATE_DIR:-}" ] || return 0
  d="$MC_STATE_DIR/bound-approve"; f="$d/$(mc_handoff_id "$KEY")"
  have=""; [ -r "$f" ] && read -r have < "$f" 2>/dev/null
  if [ "$have" != "$HEAD" ]; then
    mc_log "$KEY BOUND_APPROVE on ${HEAD:0:8}: an approval bound to this head on an earlier tick (bvapprove) stands; builder verdict ${VERDICT:--} on ${REVIEWED:0:8}"
    mkdir -p "$d" 2>/dev/null
    printf '%s\n' "$HEAD" > "$f.tmp.$$" 2>/dev/null && mv -f "$f.tmp.$$" "$f" 2>/dev/null
    _mc_bva_prune "$d"
  fi
  return 0
}

mc_stl_note() {
  local key="$1" from="$2" to="$3" head="$4" url="${5:-}" n d f tmp count=0 alerted=0
  n=$(_mc_bva_knob SAME_TRANSITION_MAX 3)
  # 3: the code fallback of the row lane.merge-conductor.same_transition_max.
  [[ "$n" =~ ^[0-9]{1,3}$ ]] && [ "$((10#$n))" -le 100 ] || n=3
  n=$((10#$n))
  [ "$n" -gt 0 ] || return 0
  [ -n "$key" ] && [ -n "$head" ] && [ -n "${MC_STATE_DIR:-}" ] || return 0
  d="$MC_STATE_DIR/same-transition"; f="$d/$(mc_handoff_id "$key")"
  mkdir -p "$d" 2>/dev/null || return 0
  tmp="$f.tmp.$$"
  # Keep only this head's lines; bump this pair.
  if ! awk -F'\t' -v OFS='\t' -v h="$head" -v a="$from" -v b="$to" '
       $1 == "alerted" && $2 == h { print; next }
       $1 == h && NF == 4 { if ($2 == a && $3 == b) { $4 = $4 + 1; seen = 1 } print }
       END { if (!seen) print h, a, b, 1 }' "$f" 2>/dev/null > "$tmp"; then
    # No file yet (or unreadable): start this head's counts.
    printf '%s\t%s\t%s\t1\n' "$head" "$from" "$to" > "$tmp" 2>/dev/null || { rm -f "$tmp" 2>/dev/null; return 0; }
  fi
  count=$(awk -F'\t' -v h="$head" -v a="$from" -v b="$to" '$1 == h && $2 == a && $3 == b { print $4 }' "$tmp" 2>/dev/null)
  grep -qxF "alerted	$head" "$tmp" 2>/dev/null && alerted=1
  [[ "$count" =~ ^[0-9]+$ ]] || count=1
  if [ "$alerted" = 0 ] && [ "$count" -ge "$n" ]; then
    # The mark before the send: a crash costs one alert, never a storm.
    printf 'alerted\t%s\n' "$head" >> "$tmp" 2>/dev/null || { rm -f "$tmp" 2>/dev/null; return 0; }
    mv -f "$tmp" "$f" 2>/dev/null || { rm -f "$tmp" 2>/dev/null; return 0; }
    mc_log "$key SAME_TRANSITION_LOOP $from -> $to $count times on head ${head:0:8}: one alert sent; no more for this head: $url"
    mc_alert "$key" "$to" "SAME_TRANSITION_LOOP: $from -> $to $count times on head ${head:0:8}; the conductor is not making progress on this PR: $url"
  else
    mv -f "$tmp" "$f" 2>/dev/null || rm -f "$tmp" 2>/dev/null
  fi
  _mc_bva_prune "$d"
  return 0
}
