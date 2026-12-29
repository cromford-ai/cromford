# shellcheck shell=bash
# bin/merge-conductor.d/bh-11923-same-head.sh — rule B of BH-11923: a head that
# left the queue is the culprit, innocent or unclear, and a requeue on the same
# head is not done until Mergify confirms it. Sourced by bin/merge-conductor.sh
# (the BH-7453 fragment block); functions only.
#
# PART 1, THE REQUEUE. WHY. 2026-12-27, #11807: our label went back on a dequeued PR and nothing
# happened. The row waited ("never re-queued twice") until a person posted
# `@mergifyio queue` at 22:40Z. A requeue that Mergify did not confirm was a
# dead end, because the one-per-head mark `requeued` blocked a second ask.
#
# THE RULE. `requeued <key> <head>` still allows one requeue per head. The mark
# `rqwait <key> <head>` (bin/lib/mc/queue.sh) says that Mergify has not
# confirmed it. While `rqwait` stands, mc_rqc_retry owns the row:
#   confirmed            QUEUED, the mark is cleared
#   out again            the head has a newer dequeue: the mark is cleared, the
#                        ejection is recorded as the settle pass records it, and
#                        the re-entry chain decides
#   no answer            WAIT_CI; the command is posted again after
#                        MC_REQUEUE_REASK_S, and after the alert window only
#                        after MC_MERGIFY_REASK_S; each tick reads the
#                        confirmation again
# After MC_REQUEUE_CONFIRM_ALERT_MIN minutes: one warn alert per (PR, head).
# A retry writes no `requeued` mark and is never a strike.
#
# Log lines: REQUEUE_CONFIRMED, REQUEUE_UNCONFIRMED, REQUEUE_OUT_AGAIN,
# REQUEUE_RETRY_HELD (once per head and reason).
#
# PART 2, WHOSE FAILURE IT IS (mc_shr_apply, called by the re-entry arm in
# fragment 2700 before the BH-8186 hold). The head is approved, merges cleanly,
# was not requeued before and was not ejected in this same tick. The first row
# that matches decides:
#   not a failed batch, or a CI shard that left no verdict (BH-6336)
#                        no word, or innocent
#   main is red          the freeze is on, or MC_BATCH_EJECT_SHARED_MIN PRs
#                        tested alone on that base failed the same check: wait,
#                        and back in once after the freeze or once main moved
#   Mergify named the PR, or tested it alone                   culprit
#   the solo re-run (bs_batch) reproduces it / is clean        culprit / innocent
#   the impact map (mode 2): only this PR / not this PR        culprit / innocent
#   a sibling of the same draft is the culprit (`bejv`)        innocent
#   the solo re-run is pending, under MC_SHR_SOLO_WAIT_MIN     wait
#   nothing above                                              unclear
# culprit   parked `queue-dequeued: checks (…)`, one fix-round launch, then the
#           mark `dqwculprit`: no lane queues this head again (mc_same_head_hold)
# innocent  back in the queue on this tick, on the same head
# unclear   tested alone one time (mc_bv_solo). Red alone = the culprit
# An answer that cannot be read is no word: the arm goes on as before, and the
# next tick asks again. MC_SAME_HEAD_RULE=0 turns part 2 off.
#
# mc_shr_ejected (fragment 4500, the settle pass) records a head that Mergify
# tested alone, before any PR of the tick is judged. mc_shr_parked (fragment
# 4600, the parked rows) marks a culprit that another path parked: a head that
# Mergify named itself (BH-11152), and a head that was red when tested alone.
#
# Marks: shrmain <key> <head> (main was red), shrsolowait <key> <head> <epoch>,
# shrculprit <key> <head> (this file wrote the culprit mark), shrparked <key>
# <head> (a parked head that is not marked; not asked again).
# Log lines, once per head: SAME_HEAD_CULPRIT, SAME_HEAD_INNOCENT,
# SAME_HEAD_UNCLEAR, SAME_HEAD_WAIT, SAME_HEAD_MAIN_RED.

# _mc_rqc_knob <ENV> <fallback> — the settings row lane.merge-conductor.<env
#   lower> through lane_knob, else the env var, else <fallback>. An answer that
#   is not a number is the fallback. Rows: mc_requeue_reask_s (240) and
#   mc_requeue_confirm_alert_min (60).
_mc_rqc_knob() {
  local v=""
  command -v lane_knob >/dev/null 2>&1 && v=$(lane_knob merge-conductor "$1" "${P:-}" 2>/dev/null)
  [ -n "$v" ] || v="${!1:-}"
  [[ "$v" =~ ^[0-9]+$ ]] || v="$2"
  printf '%s' "$v"
}

# _mc_rqc_out_again <slug> <num> <epoch> — rc 0 when Mergify's newest status
#   comment says `dequeued`, with a leave time after <epoch> (our requeue).
#   Mergify edits the old comment when it takes a requeue, so the leave time is
#   the payload's `left_at`, else the comment's created_at, never updated_at.
#   rc 1: no newer dequeue, or the comments could not be read.
_mc_rqc_out_again() {
  local raw="" at
  [[ "$3" =~ ^[0-9]+$ ]] || return 1
  mc_rest_var raw mc_issue_comments_read "$1" "$2" 1000 || return 1
  at=$(jq -r '[.[]? | select((.user.login // "") == "mergify[bot]")
      | . as $c | ((.body // "") | capture("-\\*- Mergify Payload -\\*-\\s*(?<p>\\{.*\\})\\s*-\\*- Mergify Payload End -\\*-"; "s")? | .p | fromjson?) as $p
      | select($p != null) | {at: ($c.created_at // ""), id: ($c.id // 0), p: $p}]
    | sort_by([.at, .id]) | last
    | if . == null or .p.state != "dequeued" then empty else (.p.left_at // .at) end' <<<"$raw" 2>/dev/null) || return 1
  [ -n "$at" ] && at=$(date -u -d "$at" +%s 2>/dev/null) && [ "$at" -gt "$3" ]
}

# _mc_rqc_held <why> — WAIT_CI with a reason, no write to GitHub; one log line
#   per (PR, head, reason).
_mc_rqc_held() {
  STATE=WAIT_CI; WHY="requeued on ${HEAD:0:8}, waiting for Mergify to acknowledge; not asked again: $1"
  MC_EJH_REQUEUE_DUE=1
  local m="rqheldlog $KEY $HEAD ${1//[^A-Za-z0-9]/-}"
  mc_attempt_has "$m" 2>/dev/null || { mc_attempt_put "$m"; mc_log "REQUEUE_RETRY_HELD $KEY $HEAD — $1"; }
}

_mc_rqc_confirmed() {
  STATE=QUEUED; WHY="requeued on ${HEAD:0:8}, confirmed by Mergify"; MC_RQC_OK=1
  mc_rqwait_clear "$KEY" "$HEAD"
  command -v mc_fbh_clear >/dev/null 2>&1 && mc_fbh_clear "$KEY" "$HEAD" bystander
  mc_attempt_clear crdequeue "$KEY" "$HEAD" 2>/dev/null
  mc_log "REQUEUE_CONFIRMED $KEY $HEAD — Mergify has the PR in its queue; its batch build decides from here"
  command -v mclc_put >/dev/null 2>&1 && mclc_put in_queue "$P" "$SLUG" "$BR" "$NUM" "$HEAD" "requeued on ${HEAD:0:8}, confirmed by Mergify"
  return 0
}

# mc_rqc_retry — the first branch of the re-entry arm (fragment 2600). Reads the
#   pr_worker's globals. rc 0: handled, STATE and WHY are set. rc 1: not this
#   rule's row (no `rqwait`, no `requeued` mark), or the head is out again; the
#   chain after it decides.
mc_rqc_retry() {
  local at age cmd askf win slow="${MC_MERGIFY_REASK_S:-}" amin rc=0 err="" solo="${QR_KEEP_SOLO:-0}"
  [ "${PROVIDER:-}" = mergify ] && [ "${MC_QUEUE_REENTRY:-1}" != 0 ] || return 1
  mc_rqwait_on "$KEY" "$HEAD" || return 1
  at=$(mc_attempt_tail requeued "$KEY" "$HEAD" last)
  [ -n "$at" ] || return 1

  if MC_WITNESS_FRESH=1 mc_mergify_witness "$SLUG" "$URL" "$HEAD"; then _mc_rqc_confirmed; return 0; fi

  if _mc_rqc_out_again "$SLUG" "$NUM" "$at"; then
    mc_rqwait_clear "$KEY" "$HEAD"
    mc_log "REQUEUE_OUT_AGAIN $KEY $HEAD — Mergify dequeued this head again after the requeue"
    mc_attempt_has "ejected $KEY $HEAD" 2>/dev/null || mc_attempt_put "ejected $KEY $HEAD"
    mc_attempt_has "reejected $KEY $HEAD" 2>/dev/null || mc_attempt_put "reejected $KEY $HEAD"
    if mc_attempt_has "batchvictim $KEY $HEAD" 2>/dev/null; then
      mc_attempt_has "bvreejected $KEY $HEAD" 2>/dev/null || mc_attempt_put "bvreejected $KEY $HEAD"
    fi
    command -v mc_fbh_record >/dev/null 2>&1 && mc_fbh_record "$SLUG" "$P" "$KEY" "$URL" "$HEAD"
    mc_eject_conflict_note "$SLUG" "$KEY" "$URL" "$HEAD"
    EJN=$(mc_eject_head_strikes "$KEY" "$HEAD")
    return 1
  fi

  age=0; [[ "$at" =~ ^[0-9]+$ ]] && age=$(( $(mc_now) - at ))
  amin=$(_mc_rqc_knob MC_REQUEUE_CONFIRM_ALERT_MIN 60)   # row lane.merge-conductor.mc_requeue_confirm_alert_min
  if [ "$age" -ge $((amin * 60)) ]; then
    win="$slow"
    if ! mc_attempt_has "rqwaitalert $KEY $HEAD" 2>/dev/null; then
      mc_attempt_put "rqwaitalert $KEY $HEAD"
      mc_log "REQUEUE_UNCONFIRMED $KEY $HEAD — Mergify has not confirmed the requeue for $((age / 60)) minutes; one alert, the retries go on"
      [ -x "$MC_H/bin/lane-alert.sh" ] && "$MC_H/bin/lane-alert.sh" --severity warn --id "requeue-unconfirmed:$KEY:${HEAD:0:12}" merge-conductor \
        "$KEY was sent back to the merge queue $((age / 60)) minutes ago and Mergify has not taken it. The conductor still asks. Read Mergify's last comment on the PR: $URL" >/dev/null 2>&1 || true
    fi
  else
    win=$(_mc_rqc_knob MC_REQUEUE_REASK_S 240)   # row lane.merge-conductor.mc_requeue_reask_s
  fi

  [ "${MERGES:-0}" = 1 ] || { _mc_rqc_held "merge mode is off"; return 0; }
  if [ "${VERDICT:-}" != APPROVE ] || [ "${REVIEWED:-}" != "$HEAD" ]; then _mc_rqc_held "no approval is bound to this head"; return 0; fi
  [ "${MGABLE:-}" = MERGEABLE ] || { _mc_rqc_held "the PR does not merge cleanly"; return 0; }
  if [ -n "${MAIN_RED:-}" ] && ! main_red_exempt "$SLUG" "$NUM" "$URL" "$HEAD" "${RAWLBL:-}"; then
    _mc_rqc_held "main is red (flags/$MAIN_RED)"; return 0
  fi
  STATE=WAIT_CI; WHY="requeued on ${HEAD:0:8}, waiting for Mergify to acknowledge"; MC_EJH_REQUEUE_DUE=1
  cmd="${MC_MERGIFY_REQUEUE_CMD:-@mergifyio queue}"
  askf=$(mc_mergify_ask_file "$SLUG" "$URL")
  MC_MERGIFY_REASK_S="$win" mc_mergify_ask_due "$askf" "$HEAD" "$cmd" || return 0
  if ! mc_tick_budget_take "$P" requeue "${MC_REQUEUE_CAP:-5}"; then
    mc_log "$KEY REQUEUE_DEFERRED $KEY $HEAD — this project has spent its ${MC_REQUEUE_CAP:-5} re-queues for this tick; asked again on the next one"
    return 0
  fi
  # A solo head (BH-9253) goes back with its solo label.
  mc_attempt_has "batchvictim $KEY $HEAD" 2>/dev/null && solo=1
  err=$(MC_MERGIFY_REASK_S="$win" QR_KEEP_SOLO="$solo" mc_requeue_mergify "$SLUG" "$URL" "$HEAD") || rc=$?
  case "$rc" in
    0|2) _mc_rqc_confirmed ;;
    4) mc_tick_budget_give "$P" requeue
       WHY="requeued on ${HEAD:0:8}; the next ask was refused: $err"
       mc_log "REQUEUE_FAILED $KEY $HEAD — ${err:-the requeue was refused}" ;;
    *) mc_log "REQUEUE_UNCONFIRMED $KEY $HEAD — asked again; ${err:-Mergify acknowledged nothing}. The row waits; it is NOT merged directly" ;;
  esac
  return 0
}

# _mc_shr_say <word> <key> <head> <text> — one log line per (head, word).
_mc_shr_say() {
  mc_attempt_has "shrlog $2 $3 $1" 2>/dev/null && return 0
  mc_attempt_put "shrlog $2 $3 $1"
  mc_log "$1 $2 $3 — $4"
}

# _mc_shr_facts <slug> <num> <key> <head> — what Mergify's newest dequeue says
#   about this head. Sets the BEJ_* words of bin/lib/mc-batch-eject.sh, SHR_CODE
#   and SHR_NV (1 = the batch failed only because a CI shard left no verdict).
#   rc 0 a failed batch of this head; rc 1 it is not one; rc 2 not readable.
_mc_shr_facts() {
  local slug="$1" num="$2" key="$3" head="$4" raw line rc=0 sha d t m n c l un
  SHR_CODE=""; SHR_NV=0; BEJ_WORD=unknown
  mc_rest_var raw mc_issue_comments_read "$slug" "$num" 1000 || return 2
  line=$(fbh_parse "$raw") || return $?
  IFS=$'\t' read -r SHR_CODE sha d _ <<<"$line"
  [ "$SHR_CODE" = - ] || fbh_code_counts "$SHR_CODE" || return 1
  [ "${#sha}" -ge 7 ] && [ "$d" != - ] || return 1
  case "$head" in "$sha"*) ;; *) return 1 ;; esac
  if declare -F nv_batch_word >/dev/null; then
    nv_batch_word "$slug" "$num" "$key" "$head" || rc=$?
    if [ "$rc" = 2 ]; then   # nv_gate's own bound: two unread ticks per head
      un=$(mc_attempt_count nvunread "$key" "$head")
      [ "${un:-0}" -ge 2 ] || { mc_attempt_put_n nvunread "$key" "$head"; return 2; }
    fi
    [ "$rc" = 0 ] && [ "$NV_WORD" = noverdict ] && SHR_NV=1
  fi
  bej_verdict "$slug" "$num" "$key" "$head"
  [ "$BEJ_WORD" != unknown ] && [ "$BEJ_DRAFT" = "$d" ] && return 0
  # The remembered verdict is about an earlier draft of this head: read this one.
  BEJ_WORD=unknown
  line=$(bej_parse_dequeue "$raw" "$head") || return $?
  IFS=$'\t' read -r d n c l <<<"$line"
  [ "$c" != - ] && [ "$d" != - ] || return 1
  GH_REASON=record-miss:shr-draft mc_rest_var raw gh_rest GET "repos/$slug/pulls/$d" || return 2
  t=$(jq -r '.title // empty' <<<"$raw" 2>/dev/null)
  line=$(bej_draft_members "$t") || return 1
  IFS=$'\t' read -r m BEJ_BASE BEJ_BRANCH _ <<<"$line"
  BEJ_WORD=$(bej_word "$num" "$n" "$m"); BEJ_DRAFT="$d"; BEJ_CHECKS="$c"; BEJ_LINKS="$l"
  [ "$BEJ_WORD" != unknown ]
}

# _mc_shr_solo_note <slug> <key> — record a head that Mergify tested alone. rc 0
#   it was recorded before this call: a sibling ejected in the same tick has had
#   its chance to show that main is red.
_mc_shr_solo_note() {
  local rc=1
  mc_attempt_has "bejsolo $1 $BEJ_BASE ${BEJ_CHECKS%%,*} $2" 2>/dev/null && rc=0
  bej_solo_note "$1" "$BEJ_BASE" "$BEJ_CHECKS" "$2"
  return "$rc"
}

# _mc_shr_shared <slug> — the number of PRs tested alone on this base that
#   failed one of these checks. rc 0 when it is enough to say that main is red.
_mc_shr_shared() {
  local min n
  min=$(_bej_knob MC_BATCH_EJECT_SHARED_MIN 2); [ "$min" -ge 2 ] || min=2
  n=$(bej_shared_count "$1" "$BEJ_BASE" "$BEJ_CHECKS"); printf '%s' "${n:-0}"
  [ "${n:-0}" -ge "$min" ]
}

# _mc_shr_mark <key> <head> <proof> — the culprit marks, as
#   mc_eject_culprit_mark writes them.
_mc_shr_mark() {
  mc_attempt_put "shrculprit $1 $2"
  mc_attempt_put "dqwculprit $1 $2"
  mc_attempt_has "reejected $1 $2" 2>/dev/null || { mc_attempt_put "reejected $1 $2"; mc_attempt_put "culpritreejected $1 $2"; }
  _mc_shr_say SAME_HEAD_CULPRIT "$1" "$2" "$3; only a new head goes back in the queue"
}

# _mc_shr_decide — the table of the header, after _mc_shr_facts. Reads the
#   pr_worker's globals. Sets SHR_WORD (culprit | innocent | unclear | wait |
#   main), SHR_WHY (the proof, or what a waiting row waits for) and, for
#   innocent, FR_LINE (the line that the PR gets).
_mc_shr_decide() {
  local n seen=1 raw sha="" t w="" k1 k2 k3 k4 sib at chk="" plain
  chk=$(_bej_checks_text "$BEJ_CHECKS"); plain=$(_bej_plain "$BEJ_CHECKS")
  [ "$BEJ_WORD" != solo ] || _mc_shr_solo_note "$SLUG" "$KEY" || seen=0

  if [ -n "${MAIN_RED:-}" ]; then
    mc_attempt_has "shrmain $KEY $HEAD" 2>/dev/null || mc_attempt_put "shrmain $KEY $HEAD"
    SHR_WORD=main; SHR_WHY="queue-ejected — main-red freeze is on; re-queued when it lifts"; return 0
  fi
  if n=$(_mc_shr_shared "$SLUG"); then
    GH_REASON=record-miss:shr-branch mc_rest_var raw gh_rest GET "repos/$SLUG/branches/$BEJ_BRANCH" && sha=$(jq -r '.commit.sha // empty' <<<"$raw" 2>/dev/null | tr 'A-F' 'a-f')
    if [ "${#sha}" -lt 7 ]; then
      SHR_WORD=main; SHR_WHY="queue-ejected — $BEJ_BRANCH at $BEJ_BASE failed $chk for $n PRs tested alone; $BEJ_BRANCH could not be read this tick, asked again next tick"; return 0
    fi
    case "$sha" in "$BEJ_BASE"*)
      SHR_WORD=main; SHR_WHY="queue-ejected — $BEJ_BRANCH at $BEJ_BASE failed $chk for $n PRs tested alone; re-queued once $BEJ_BRANCH moves"; return 0 ;; esac
    SHR_WORD=innocent; SHR_WHY="$n PRs tested alone on $BEJ_BRANCH ($BEJ_BASE) failed $plain"
    FR_LINE="re-queued: $n PRs tested alone on $BEJ_BRANCH ($BEJ_BASE) failed $chk, so $BEJ_BRANCH was red, not this PR. $BEJ_BRANCH has moved since."; return 0
  fi
  if mc_attempt_has "shrmain $KEY $HEAD" 2>/dev/null; then
    SHR_WORD=innocent; SHR_WHY="main was red when draft #$BEJ_DRAFT was judged"
    FR_LINE="re-queued: main was red when draft #$BEJ_DRAFT failed $chk, so that failure does not say that this PR is broken. The main-red freeze is off now."; return 0
  fi
  if [ "$SHR_NV" = 1 ] && nv_gate "$SLUG" "$NUM" "$KEY" "$HEAD" "${MSTATE:-}"; then
    SHR_WORD=innocent; SHR_WHY="a CI shard of draft #$BEJ_DRAFT left no verdict"; return 0
  fi
  case "$BEJ_WORD" in
    culprit) SHR_WORD=culprit; SHR_WHY="Mergify named it in draft #$BEJ_DRAFT"; return 0 ;;
    solo)
      if [ "$seen" = 1 ]; then SHR_WORD=culprit; SHR_WHY="draft #$BEJ_DRAFT held it alone on $BEJ_BASE and failed $plain"
      else SHR_WORD=wait; SHR_WHY="queue-ejected — draft #$BEJ_DRAFT held this PR alone and failed $plain; judged next tick, after its siblings are read"; fi
      return 0 ;;
  esac
  if declare -F bs_batch >/dev/null && t=$(mktemp "${TMPDIR:-/tmp}/shr-bs.XXXXXX" 2>/dev/null); then
    bs_batch "$SLUG" "$BEJ_DRAFT" > "$t" 2>/dev/null   # in this shell: it sets BS_*
    w=$(awk -v n="$NUM" -v h="$HEAD" '$1 == n && $2 == h { print $3; exit }' "$t" 2>/dev/null); rm -f "$t"
  fi
  case "$w" in
    reproduces) SHR_WORD=culprit; BEJ_WORD=reproduced; SHR_WHY="$BS_SUITES failed again with only this PR on ${BS_BASE:0:12} (draft #$BEJ_DRAFT)"; return 0 ;;
    clean) SHR_WORD=innocent; SHR_WHY="$BS_SUITES passed with only this PR on ${BS_BASE:0:12}"
      FR_LINE="re-queued: the batch's failing suites $(_bej_checks_text "$BS_SUITES") passed with only this PR merged onto $BEJ_BRANCH (${BS_BASE:0:12}), so draft #$BEJ_DRAFT failed on another PR."; return 0 ;;
  esac
  if declare -F bim_verdict >/dev/null && [ "$(bim_mode)" = 2 ]; then
    bim_verdict "$SLUG" "$BEJ_DRAFT" "$BEJ_CHECKS" >/dev/null
    read -r k1 k2 k3 k4 <<<"$BIM_DECISION"
    [ "$k1" != eject ] || { k4="$k3"; k3="$k2"; k2=eject; }
    case "$k2:,$k3," in
      eject:,"$NUM",) SHR_WORD=culprit; SHR_WHY="only this PR reaches $(_bej_plain "$k4") (impact map, draft #$BEJ_DRAFT)"
        BEJ_WORD=impactculprit; BEJ_IMPACT_UNIT="$k4"; BEJ_IMPACT_N=$(wc -w <<<"$BIM_MEMBERS" | tr -d ' '); return 0 ;;
      several:*,"$NUM",*) ;;
      eject:*|several:*) SHR_WORD=innocent; SHR_WHY="the impact map says that only #${k3//,/, #} reaches $(_bej_plain "$k4")"
        FR_LINE="re-queued: draft #$BEJ_DRAFT failed $(_bej_checks_text "$k4"), and the impact map says that this PR does not reach it (#${k3//,/, #} does)."; return 0 ;;
    esac
  fi
  sib=$(awk -v s="$SLUG#" -v k="$KEY" -v d="$BEJ_DRAFT" '$1 == "bejv" && $4 == "culprit" && $7 == d && $2 != k && index($2, s) == 1 { print substr($2, length(s)); exit }' "${MC_ATTEMPTS:-/dev/null}" 2>/dev/null)
  if [ -n "$sib" ]; then
    SHR_WORD=innocent; SHR_WHY="$sib is the culprit of draft #$BEJ_DRAFT"
    FR_LINE="re-queued: draft #$BEJ_DRAFT failed $chk, and Mergify named $sib as the PR that broke it, not this one."; return 0
  fi
  if [ "$w" = pending ]; then
    at=$(mc_attempt_tail shrsolowait "$KEY" "$HEAD" first)
    [[ "$at" =~ ^[0-9]+$ ]] || { at=$(mc_now); mc_attempt_put "shrsolowait $KEY $HEAD $at"; }
    # Row lane.merge-conductor.mc_shr_solo_wait_min (fallback 60).
    if [ $(( $(mc_now) - at )) -lt $(( $(_mc_rqc_knob MC_SHR_SOLO_WAIT_MIN 60) * 60 )) ]; then
      SHR_WORD=wait; SHR_WHY="queue-ejected — draft #$BEJ_DRAFT failed $plain and nobody is named; waiting on the solo re-run"; return 0
    fi
  fi
  SHR_WORD=unclear; SHR_WHY="draft #$BEJ_DRAFT failed $plain and nothing says which PR broke it"
}

# _mc_shr_culprit — the park and the fix round first, then the marks: a stop
#   between them repeats the park, never the launch (`ejhfix`).
_mc_shr_culprit() {
  local names
  if ! names=$(mc_ejh_checks "$SLUG" "$NUM" "$HEAD"); then
    names=$(_bej_plain "$BEJ_CHECKS")
    ec_record "$SLUG" "$NUM" "$HEAD" samehead checks "$names"
  fi
  if mc_ejh_on; then
    STATE=BLOCKED_HUMAN; WHY=$(mc_ejh_why "$names")
    mc_transition "$KEY" BLOCKED_HUMAN "$WHY" "$HEAD" "${REVIEWED:-}" "$URL" "${VERDICT:-}" "${MSTATE:-UNKNOWN}" "${REC:-}" >/dev/null || return 0
    mc_ejh_line "$KEY" "$names" "$HEAD" "$URL"
    mc_ejh_fix_now "$P" "$SLUG" "$KEY" "$HEAD" "$URL"
  else   # MC_EJECT_HANDOFF=0: no hand-off, as before BH-11152
    STATE=WAIT_CI; WHY="the culprit of a failed batch on ${HEAD:0:8}: only a new head clears it"
  fi
  _mc_shr_mark "$KEY" "$HEAD" "$SHR_WHY"
  # A failure that the solo re-run reproduced has no words of its own in that note.
  [ "$BEJ_WORD" = reproduced ] || bej_culprit_note "$SLUG" "$NUM" "$KEY" "$HEAD"
}

# _mc_shr_unclear — one test alone. rc 0 STATE and WHY are set; rc 1 this head
#   can have no solo test (its code, or MC_BATCH_VICTIM=0): the arm goes on.
_mc_shr_unclear() {
  local codes
  codes=$(_mc_bv_knob MC_BATCH_VICTIM_CODES BATCH_MAX_FAILURE_RESOLUTION_ATTEMPTS)
  [ "$(_mc_bv_knob MC_BATCH_VICTIM 1)" != 0 ] && [ "$(mc_bv_decide "$SHR_CODE" green 1 0 "$codes")" = victim ] || return 1
  if [ "${MERGES:-0}" = 1 ] && mc_bv_solo "$P" "$SLUG" "$KEY" "$HEAD" "$URL"; then
    STATE=$(mc_row_field "$KEY" 2); WHY=$(mc_row_field "$KEY" 7)
    [ "$STATE" != QUEUED ] || MC_RQC_OK=1
    return 0
  fi
  STATE=WAIT_CI; WHY="queue-ejected — $SHR_WHY; to be tested alone once"; MC_EJH_REQUEUE_DUE=1
  # The solo marks are written and the requeue was refused: `rqwait` hands the
  # head to mc_rqc_retry, which asks again. Without it the row waits for ever.
  if mc_attempt_has "batchvictim $KEY $HEAD" 2>/dev/null && ! mc_rqwait_on "$KEY" "$HEAD"; then
    mc_attempt_put "rqwait $KEY $HEAD"
  fi
  return 0
}

# mc_shr_apply — see the header. rc 0: STATE and WHY are set. rc 1: the arm goes
#   on; SHR_WORD=innocent tells it that the failure is judged, so it asks no
#   second attribution and no pre-queue run before the requeue.
mc_shr_apply() {
  local rc=0
  SHR_WORD=""; SHR_WHY=""
  [ "${PROVIDER:-}" = mergify ] && mc_shr_on || return 1
  declare -F bej_verdict >/dev/null && declare -F fbh_parse >/dev/null && declare -F mc_ejh_on >/dev/null && declare -F mc_bv_solo >/dev/null || return 1
  _mc_shr_facts "$SLUG" "$NUM" "$KEY" "$HEAD" || return 1
  FR_LINE=""; FR_FLAKES=""
  _mc_shr_decide
  case "$SHR_WORD" in
    culprit) _mc_shr_culprit ;;
    innocent)
      _bej_head_green "$SLUG" "$HEAD" "${MSTATE:-}" || { SHR_WORD=""; FR_LINE=""; return 1; }
      mc_fbh_clear "$KEY" "$HEAD" bystander
      _mc_shr_say SAME_HEAD_INNOCENT "$KEY" "$HEAD" "$SHR_WHY; the same head goes back in the queue"
      return 1 ;;
    unclear)
      _mc_shr_say SAME_HEAD_UNCLEAR "$KEY" "$HEAD" "$SHR_WHY"
      _mc_shr_unclear || rc=1 ;;
    *)
      STATE=WAIT_CI; WHY="$SHR_WHY"; MC_EJH_REQUEUE_DUE=1
      [ "$SHR_WORD" = main ] && _mc_shr_say SAME_HEAD_MAIN_RED "$KEY" "$HEAD" "$SHR_WHY" || _mc_shr_say SAME_HEAD_WAIT "$KEY" "$HEAD" "$SHR_WHY" ;;
  esac
  return "$rc"
}

# mc_shr_ejected <slug> <key> <head> — the settle pass, at an ejection: a head
#   that Mergify tested alone goes on the shared-red ledger now, so each PR that
#   this tick ejected counts before one of them is judged. rc 0 always.
mc_shr_ejected() {
  [ "${PROVIDER:-}" = mergify ] && mc_shr_on && declare -F bej_verdict >/dev/null && declare -F fbh_parse >/dev/null || return 0
  _mc_shr_facts "$1" "${2##*#}" "$2" "$3" || return 0
  [ "$BEJ_WORD" != solo ] || _mc_shr_solo_note "$1" "$2"
  return 0
}

# mc_shr_parked <slug> <key> <head> <why> — a parked row whose fix round is not
#   this file's. It writes the culprit marks and nothing else, so the head does
#   not come back when that fix round changes nothing. rc 0 always.
mc_shr_parked() {
  local slug="$1" key="$2" head="$3" rc=0
  [ "${PROVIDER:-}" = mergify ] && mc_shr_on && declare -F bej_verdict >/dev/null && declare -F fbh_parse >/dev/null || return 0
  case "$4" in
    queue-dequeued:*) ;;
    queue-ejected-twice*) mc_attempt_has "bvreejected $key $head" 2>/dev/null || return 0 ;;   # tested alone, and out again
    *) return 0 ;;
  esac
  mc_attempt_has "dqwculprit $key $head" 2>/dev/null && return 0
  mc_attempt_has "shrparked $key $head" 2>/dev/null && return 0
  _mc_shr_facts "$slug" "${key##*#}" "$key" "$head" || rc=$?
  [ "$rc" != 2 ] || return 0   # not readable: asked again next tick
  if [ "$rc" = 0 ] && [ "$BEJ_WORD" = solo ]; then _mc_shr_solo_note "$slug" "$key" || return 0; fi
  if [ "$rc" = 0 ] && [ "$SHR_NV" = 0 ] && [ -z "${MAIN_RED:-}" ] && ! _mc_shr_shared "$slug" >/dev/null; then
    case "$BEJ_WORD" in
      culprit) _mc_shr_mark "$key" "$head" "Mergify named it in draft #$BEJ_DRAFT"; return 0 ;;
      solo)    _mc_shr_mark "$key" "$head" "draft #$BEJ_DRAFT held it alone on $BEJ_BASE and failed $(_bej_plain "$BEJ_CHECKS")"; return 0 ;;
    esac
  fi
  mc_attempt_put "shrparked $key $head"
  return 0
}
