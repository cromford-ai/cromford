# shellcheck shell=bash
# bin/merge-conductor.d/bh-10644-moved-head.sh - AN APPROVED PR WHOSE HEAD
# MOVED IS REBOUND OR RE-ASKED IN THE SAME TICK, AND A READY ROW THAT WAS NOT
# ENQUEUED SAYS WHY. Sourced by bin/merge-conductor.sh (the BH-7453 fragment
# block). Note: docs/notes/2026-11-28-BH-10644-moved-head-requeue.md.
#
# THE CASE (2026-11-28). 11 approved PRs were not in the queue for 89 to 1,665
# min. #10378, #10420 and #10456 had a lead MERGE on an older head and no
# verdict status on the live head: mc_lead_ready carries a lead word only on a
# governed repo (la_scope), and rebind_patch_id only rebinds a builder APPROVE.
#
# pr_worker calls both functions right after MC_MEMO_FP is computed (two
# code-only lines at the end of config/merge-conductor.d/1300-*.txt: a new
# fragment file would be renumbered by the C2 re-cut of
# tests/merge-conductor-split.bh-10226-test.sh). They read pr_worker's KEY,
# SLUG, NUM, HEAD, URL, VERDICT, REVIEWED, HEADBOUND, MSTATE, ACTIONS, KILL, P.
#
# mc_mh_min — the knob MC_MOVED_HEAD_MIN (row lane.merge-conductor.
#   mc_moved_head_min, catalog/lanes.d/merge-conductor.knobs.d/
#   MC_MOVED_HEAD_MIN.json): minutes. 0 = both functions off (no read, no
#   file, no line). 20 is the code fallback for that row.
#
# mc_mh_moved_head — rc 0 = the caller binds APPROVE to HEAD this tick. Cheapest
#   first:
#   1. knob 0; ACTIONS != 1; APPROVE on HEAD already; a builder BLOCK or
#      CONTRADICTION, `blocked@HEAD` or DIRTY; the attempts line
#      `mhdone <key> <head>` -> rc 1, nothing read.
#   2. state/merge-conductor/moved-head/<id> (`<head>\t<first_seen>\t<last_check>`):
#      a head first seen less than MIN minutes ago, or checked less than MIN
#      minutes ago -> rc 1. Else last_check = now.
#   3. One verdict history read. Unreadable or truncated -> rc 1, no mark. A
#      lead, human or risk-tier row on HEAD -> mhdone, rc 1. The newest
#      non-retracted, non-replay lead row on another head: none -> rc 1, no
#      mark; BLOCK -> mhdone, rc 1; MERGE or MERGE-WITH-NOTES goes on.
#   4. The status of HEAD, the PR record first (pr_record_statuses row-head,
#      no GitHub call): a verdict context there -> present; its fresh empty
#      marker -> absent. Any other answer: one combined-status read of HEAD
#      (vs_clear_row). Unreadable -> rc 1, no mark. Any lead-verdict or
#      harness-verdict status -> mhdone, rc 1.
#   5. lead_carry <key> <slug> <n> <head> moved-head (bin/lib/lead-carry.sh,
#      patch_same). Carried -> one `MOVED_HEAD rebound` line, mhdone, rc 0.
#      Held -> rc 1, no mark.
#   6. Anything else: ONE lead re-review request per head through
#      bin/lead-verdict.sh request. The mark `mhreq <key> <head>` is written
#      BEFORE the send; the answer is one line; then mhdone. KILL=1: one WOULD
#      line, nothing sent. A failed send is not retried on this head: a new
#      head gets its own request.
#
# mc_mh_hold_reason — a stored row still READY on this same HEAD at the start of
#   this tick is a READY row the conductor did not enqueue (an enqueue moves it
#   to QUEUED). ONE line per (PR, head):
#     <key> HOLD_REASON <code> on <head8>: <text>
#   <code> is the ready-why note's kind for this head ([a-z0-9-]), else
#   `unrecorded`; <text> is the note's text, else the row's reason, cut to
#   MC_LIFECYCLE_REASON_MAX. Deduped in state/merge-conductor/hold-reason/<id>,
#   not in the attempts ledger (an attempts row moves read_memo_fp).
#
# Both state dirs are pruned after mc_headclock_keep_d days (fallback 14).
# shellcheck source=bin/lib/lead-stale-review.sh
command -v lsr_after_publish >/dev/null 2>&1 || { [ -r "$H/bin/lib/lead-stale-review.sh" ] && . "$H/bin/lib/lead-stale-review.sh"; }
# shellcheck source=bin/lib/lead-carry.sh
command -v lead_carry >/dev/null 2>&1 || { [ -r "$H/bin/lib/lead-carry.sh" ] && . "$H/bin/lib/lead-carry.sh"; }

# _mc_mh_knob <ENV> <fallback> — lane.merge-conductor[.<p>].<env>, else the
#   env var, else <fallback>.
_mc_mh_knob() {
  local v=""
  if command -v lane_knob >/dev/null 2>&1; then v=$(lane_knob merge-conductor "$1" "${P:-}" 2>/dev/null | tr -d '[:space:]'); fi
  [ -n "$v" ] || v="${!1:-}"
  [ -n "$v" ] || v="$2"
  printf '%s' "$v"
}

mc_mh_min() {
  local v
  v=$(_mc_mh_knob MC_MOVED_HEAD_MIN 20)
  # 20: the code fallback of the row lane.merge-conductor.mc_moved_head_min.
  [[ "$v" =~ ^[0-9]{1,4}$ ]] && [ "$((10#$v))" -le 1440 ] || v=20
  printf '%s\n' "$((10#$v))"
}

# _mc_mh_prune <dir> — drop per-PR files older than mc_headclock_keep_d days.
_mc_mh_prune() {
  local keep=14
  command -v mc_headclock_keep_d >/dev/null 2>&1 && keep=$(mc_headclock_keep_d 2>/dev/null)
  [[ "$keep" =~ ^[0-9]+$ ]] || keep=14
  [ -d "$1" ] && find "$1" -maxdepth 1 -type f -mtime +"$keep" -delete 2>/dev/null
  return 0
}

mc_mh_moved_head() {
  local min now d f fh ffs flc resp vrc src sw sh st t out rc h8 g12
  min=$(mc_mh_min)
  [ "$min" -gt 0 ] || return 1
  [ "${ACTIONS:-0}" = 1 ] || return 1
  [ -n "${KEY:-}" ] && [ -n "${SLUG:-}" ] && [ -n "${NUM:-}" ] || return 1
  [[ "${HEAD:-}" =~ ^[0-9a-f]{40}$ ]] || return 1
  [ "${VERDICT:-}" = APPROVE ] && [ "${REVIEWED:-}" = "$HEAD" ] && return 1
  case "${VERDICT:-}" in BLOCK|CONTRADICTION) return 1 ;; esac
  [ "${HEADBOUND:-}" = "blocked@$HEAD" ] && return 1
  [ "${MSTATE:-}" = DIRTY ] && return 1
  [ -n "${MC_STATE_DIR:-}" ] || return 1
  mc_attempt_has "mhdone $KEY $HEAD" 2>/dev/null && return 1
  h8="${HEAD:0:8}"

  # The head clock and the re-check interval, both MIN minutes.
  now=$(mc_now)
  d="$MC_STATE_DIR/moved-head"; f="$d/$(mc_handoff_id "$KEY")"
  fh=""; ffs=""; flc=""
  [ -r "$f" ] && IFS=$'\t' read -r fh ffs flc < "$f" 2>/dev/null
  if [ "$fh" != "$HEAD" ] || [[ ! "$ffs" =~ ^[0-9]+$ ]] || [[ ! "$flc" =~ ^[0-9]+$ ]]; then
    fh="$HEAD"; ffs="$now"; flc=0
    mkdir -p "$d" 2>/dev/null
    printf '%s\t%s\t%s\n' "$fh" "$ffs" "$flc" > "$f.tmp.$$" 2>/dev/null && mv -f "$f.tmp.$$" "$f" 2>/dev/null
    _mc_mh_prune "$d"
  fi
  [ $((now - ffs)) -ge $((min * 60)) ] || return 1
  [ $((now - flc)) -ge $((min * 60)) ] || return 1
  printf '%s\t%s\t%s\n' "$fh" "$ffs" "$now" > "$f.tmp.$$" 2>/dev/null && mv -f "$f.tmp.$$" "$f" 2>/dev/null

  # One verdict history read (index idx_verdicts_pr_head).
  command -v _vd_get >/dev/null 2>&1 || { [ -r "$H/bin/lib/verdicts.sh" ] && . "$H/bin/lib/verdicts.sh"; }
  command -v _vd_get >/dev/null 2>&1 || return 1
  vrc=0; resp=$(_vd_get "$KEY $h8" "/api/verdicts?repo=$SLUG&pr=$NUM") || vrc=$?
  [ "$vrc" = 0 ] && jq -e '(.rows | type) == "array" and .truncated != true' >/dev/null 2>&1 <<<"$resp" || return 1
  if jq -e --arg h "$HEAD" 'any(.rows[] | select(.retracted_at == null);
       ((.head_sha // "") | ascii_downcase) == $h and ((.source // "") | IN("lead", "human", "risk-tier")))' >/dev/null 2>&1 <<<"$resp"; then
    mc_attempt_put "mhdone $KEY $HEAD"; return 1
  fi
  IFS=$'\t' read -r sh sw < <(jq -r --arg h "$HEAD" '[.rows[] | select(.retracted_at == null) | select(.source == "lead"
      and ((.head_sha // "") | ascii_downcase) != $h
      and ((.verdict // "") | IN("MERGE", "MERGE-WITH-NOTES", "BLOCK"))
      and (((.note // "") | contains("lead-replay:")) | not))]
    | max_by(.id) // empty | "\(.head_sha | ascii_downcase)\t\(.verdict)"' <<<"$resp" 2>/dev/null)
  [[ "${sh:-}" =~ ^[0-9a-f]{40}$ ]] || return 1
  case "${sw:-}" in MERGE|MERGE-WITH-NOTES) ;; *) mc_attempt_put "mhdone $KEY $HEAD"; return 1 ;; esac
  g12="${sh:0:12}"

  # One status read of HEAD: any verdict status there is a path already moving.
  # The PR record first (no GitHub call): a verdict context on HEAD there, or
  # its fresh "checked, empty" marker, answers. Any other miss reads GitHub.
  command -v vs_clear_row >/dev/null 2>&1 || return 1
  t=$(mktemp "${TMPDIR:-/tmp}/mc-mh.XXXXXX" 2>/dev/null) || return 1
  st=""
  if command -v pr_record_statuses >/dev/null 2>&1; then
    PRR_MISS_WHY=""
    rc=0
    pr_record_statuses "$SLUG" "$NUM" "$HEAD" row-head > "$t" 2>/dev/null || rc=$?
    if [ "$rc" = 0 ] && jq -e --arg l "$(vs_context)" --arg b "$(vs_builder_context)" 'has($l) or has($b)' "$t" >/dev/null 2>&1; then
      st=recorded
    elif [ "$rc" != 0 ] && [ "${PRR_MISS_WHY:-}" = empty ]; then
      st=-
    fi
  fi
  if [ -z "$st" ] && command -v gh_rest >/dev/null 2>&1; then
    rc=0
    gh_rest GET "repos/$SLUG/commits/$HEAD/status" > "$t" 2>/dev/null || rc=$?
    [ "$rc" = 0 ] && IFS=$'\t' read -r st _ < <(vs_clear_row "$t")
  fi
  rm -f "$t"
  [ -n "$st" ] || return 1
  if [ "$st" != - ]; then mc_attempt_put "mhdone $KEY $HEAD"; return 1; fi

  # The patch-same carry of the lead word (bin/lib/lead-carry.sh).
  LC_RESULT=""
  if command -v lead_carry >/dev/null 2>&1 && lead_carry "$KEY" "$SLUG" "$NUM" "$HEAD" moved-head; then
    mc_attempt_put "mhdone $KEY $HEAD"
    mc_log "$KEY MOVED_HEAD rebound from=$g12 to=${HEAD:0:12}"
    return 0
  fi
  [ "${LC_RESULT:-}" = held ] && return 1

  # Patch not proven same: one lead re-review request per head.
  if [ "${KILL:-0}" = 1 ]; then
    mc_log "$KEY WOULD request a lead re-review of $h8 (lead $sw on $g12, patch not proven same; kill switch: nothing sent)"
    return 1
  fi
  if mc_attempt_has "mhreq $KEY $HEAD" 2>/dev/null; then
    mc_attempt_put "mhdone $KEY $HEAD"; return 1
  fi
  # The mark before the send: a crash costs one ask, never a storm.
  mc_attempt_put "mhreq $KEY $HEAD"
  rc=0
  out=$("$H/bin/lead-verdict.sh" request "$SLUG" "$NUM" "$HEAD" \
          --notes "auto: moved head (BH-10644), lead $sw on $g12, patch not proven same" 2>&1) || rc=$?
  if [ "$rc" = 0 ]; then
    mc_log "$KEY MOVED_HEAD rereview-requested on $h8 (lead $sw on $g12)"
  elif [[ "$out" == *"HTTP 409"* ]]; then
    mc_log "$KEY MOVED_HEAD rereview-already-requested on $h8"
  else
    out="${out%%$'\n'*}"; out="${out//[$'\t\r']/ }"
    mc_log "$KEY MOVED_HEAD_REQUEST_FAILED rc=$rc on $h8: ${out:-no output}"
  fi
  mc_attempt_put "mhdone $KEY $HEAD"
  return 1
}

mc_mh_hold_reason() {
  local d f code text max have
  [ "$(mc_mh_min)" -gt 0 ] || return 0
  [ -n "${KEY:-}" ] && [ -n "${HEAD:-}" ] && [ -n "${MC_STATE_DIR:-}" ] || return 0
  [ "$(mc_row_field "$KEY" 2 2>/dev/null)" = READY ] || return 0
  [ "$(mc_row_field "$KEY" 4 2>/dev/null)" = "$HEAD" ] || return 0
  d="$MC_STATE_DIR/hold-reason"; f="$d/$(mc_handoff_id "$KEY")"
  have=""; [ -r "$f" ] && read -r have < "$f" 2>/dev/null
  [ "$have" = "$HEAD" ] && return 0
  code=""; command -v mc_ready_why_kind >/dev/null 2>&1 && code=$(mc_ready_why_kind "$KEY" "$HEAD")
  code=$(printf '%s' "$code" | tr 'A-Z' 'a-z' | tr -c 'a-z0-9-' '-')
  [ -n "$code" ] || code=unrecorded
  text=""; command -v mc_ready_why_last >/dev/null 2>&1 && text=$(mc_ready_why_last "$KEY" "$HEAD")
  [ -n "$text" ] || text=$(mc_row_field "$KEY" 7 2>/dev/null)
  [ -n "$text" ] || text=-
  text="${text//[$'\t\r\n']/ }"
  # Knob: catalog/lanes.d/merge-conductor.knobs.d/MC_LIFECYCLE_REASON_MAX.json; 500 is its fallback.
  max=$(_mc_mh_knob MC_LIFECYCLE_REASON_MAX 500)
  [[ "$max" =~ ^[0-9]{1,3}$ ]] && [ "$((10#$max))" -ge 1 ] && [ "$((10#$max))" -le 500 ] || max=500
  text="${text:0:$((10#$max))}"
  mc_log "$KEY HOLD_REASON $code on ${HEAD:0:8}: $text"
  mkdir -p "$d" 2>/dev/null
  printf '%s\n' "$HEAD" > "$f.tmp.$$" 2>/dev/null && mv -f "$f.tmp.$$" "$f" 2>/dev/null
  _mc_mh_prune "$d"
  return 0
}
