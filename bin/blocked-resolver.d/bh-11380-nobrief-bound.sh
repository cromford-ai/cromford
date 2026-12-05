# shellcheck shell=bash
# bin/blocked-resolver.d/bh-11380-nobrief-bound.sh — a fix round with nothing
# to brief is not queued on the pool every tick on the same head.
#
# WHY. On 2026-12-03 and 2026-12-04 the hub queued 80 fix-round machines, 73 of
# them for 2 parks: #11351 (queue-ejected-twice, 37 rounds) and #10753
# (head-not-reapproved, 36 rounds). Each round found nothing to brief (no
# posted findings, no conflict, no readable failing job). zr_nobrief wrote one
# fix-round-blocked attempt (deduped per head), the box answered FIX_RESULT
# terminal, br_head_gate refused the close ("no real rung ran"), and the next
# tick queued the same round again. bh-10248's nothing-new park did not fire:
# it counts only `done` adopts. For #11351 the supersede guard said
# "SKIP green-at-head ... left for the queue" while the conductor held
# BLOCKED_HUMAN queue-ejected-twice on the same head, so neither lane moved it.
#
# WHAT. Two call sites in br_fix_remote (bin/blocked-resolver.sh), each on an existing line (the driver stays at its 8555-line cap),
# each `command -v` guarded, so BR_OPT_OFF=bh-11380-nobrief-bound runs as before:
#   brnb_gate  chained after brnn_gate (`|| command -v brnb_gate ...`), before the box lookup. rc 0 = queue nothing this tick:
#     - green-at-head eject: a queue-ejected-twice park whose live head the
#       supersede guard's own predicate calls green is HELD (one named reason,
#       one warn alert per park and head, BR_HOLD_PARKED=1).
#     - no-brief bound: the record holds a nothing-to-brief attempt on the
#       PR's live head. The first round on that head already ran (the box wrote
#       the attempt). BR_FIX_NOBRIEF_MAX rounds per (park, head) in all; at the
#       bound the park is PARKED: 0 rows, one NEEDS_HUMAN alert and one event
#       per head, BR_HOLD_PARKED=1 keeps the conductor's sticky park. A new head
#       clears it. The hub writes no attempt row.
#   brnb_note  chained after the queued row's br_event (not on a duplicate): a per-(park, head, rung)
#     counter that grows only while the record's attempt count does not move.
#     At BR_FIX_REQUEUE_ALERT_N queues, ONE warn alert per (park, head).
# Every alert flag is saved BEFORE its alert is sent: a save that fails sends
# nothing. The retry count is saved BEFORE the round is queued: a save that
# fails queues nothing.
#
# Record fields: .nobrief = {head, retries, alerted, at};
#   .requeue = {head, rung, attempts, n, alerted, at}; .green_hold = {head, alerted, at}.
# Knobs (catalog/lanes.d/blocked-resolver.knobs.d/):
#   BR_FIX_NOBRIEF_MAX      1  fix rounds per head once one found nothing to
#                              brief (0 = off, max 5)
#   BR_FIX_REQUEUE_ALERT_N  3  queues of one rung on one head with no new
#                              attempt before one alert (0 = off, max 20)
# Tests: tests/fixround-nobrief-bound.bh-11380-test.sh.

# brnb_max — BR_FIX_NOBRIEF_MAX, 0..5; a value that is not a whole number is 1.
brnb_max() {
  # BR_FIX_NOBRIEF_MAX: lane.blocked-resolver.BR_FIX_NOBRIEF_MAX (fallback 1)
  local k="${BR_FIX_NOBRIEF_MAX:-1}"
  case "$k" in ''|*[!0-9]*) k=1 ;; esac
  k=$((10#$k)); [ "$k" -gt 5 ] && k=5
  printf '%s' "$k"
}

# brnb_alert_n — BR_FIX_REQUEUE_ALERT_N, 0..20; not a whole number is 3.
brnb_alert_n() {
  # BR_FIX_REQUEUE_ALERT_N: lane.blocked-resolver.BR_FIX_REQUEUE_ALERT_N (fallback 3)
  local k="${BR_FIX_REQUEUE_ALERT_N:-3}"
  case "$k" in ''|*[!0-9]*) k=3 ;; esac
  k=$((10#$k)); [ "$k" -gt 20 ] && k=20
  printf '%s' "$k"
}

# brnb_has_nobrief <record-json> <head|*> — rc 0 when .attempts holds a
#   fix-round-blocked attempt whose detail starts "nothing to brief" (the
#   strings zr_nobrief writes) on <head> (case-insensitive). `*` = on any head;
#   an attempt with no head never matches.
brnb_has_nobrief() {
  [ "$(printf '%s' "${1:-}" | jq -r --arg h "$(printf '%s' "${2:-}" | tr 'A-F' 'a-f')" '
    any(.attempts[]?; (.action // "") == "fix-round-blocked"
      and ((.detail // "") | startswith("nothing to brief"))
      and ((.head // "") | ascii_downcase | . != "" and ($h == "*" or . == $h)))' 2>/dev/null)" = true ]
}

# brnb_green_eject <slug> <num> <head> — rc 0 only on an affirmative green.
#   A copy of br_supersede_guard's GREEN AT HEAD predicate for
#   queue-ejected-twice (bin/blocked-resolver.sh): CI green on the head, and on
#   a queue-batch-only repo the batch that carried the PR is `success`.
brnb_green_eject() {
  command -v mc_ci_state >/dev/null 2>&1 || return 1
  [ "$(mc_ci_state "$1" "$3" 2>/dev/null)" = green ] || return 1
  ! command -v mc_queue_batch_only >/dev/null 2>&1 || ! mc_queue_batch_only "$1" \
    || [ "$(br_queue_batch "$1" "$2" 2>/dev/null | cut -d' ' -f1)" = success ]
}

# brnb_gate <p> <ck> <rkey> <reason> <url> — rc 0 = queue nothing this tick;
#   rc 1 = queue the round. Exports BRNB_HEAD (the live head, or empty) for
#   brnb_note.
brnb_gate() {
  BRNB_HEAD=""
  local p="$1" ck="$2" rkey="$3" reason="$4" url="${5:--}" max st any=0 slug num live h12 r alerted used
  max=$(brnb_max)
  st=$(br_load "$p" "$ck")
  [ "$max" -gt 0 ] && brnb_has_nobrief "$st" '*' && any=1
  [ "$any" = 1 ] || [ "$reason" = queue-ejected-twice ] || return 1
  slug=$(mc_slug_of_url "$url" 2>/dev/null); num=$(mc_num_of_url "$url" 2>/dev/null)
  [ -n "$slug" ] && [ -n "$num" ] || return 1
  if ! live=$(mc_pr_live_head "$slug" "$num" 2>/dev/null) || [ -z "$live" ]; then
    [ "$any" = 1 ] || return 1
    BR_HOLD_PARKED=1
    say "$p/$rkey [$reason]: a fix round on this PR found nothing to brief, and the live head could not be read — no round is queued this tick"
    return 0
  fi
  live=$(tr 'A-F' 'a-f' <<<"${live%%$'\n'*}"); h12=${live:0:12}
  BRNB_HEAD=$live
  # GREEN-AT-HEAD EJECT: the conductor holds the PR and CI is green on its head.
  if [ "$reason" = queue-ejected-twice ] && brnb_green_eject "$slug" "$num" "$live"; then
    BR_HOLD_PARKED=1
    say "$p/$rkey [$reason]: HELD green-at-head — CI is green on $h12 and the conductor holds queue-ejected-twice on it; no fix round is queued"
    alerted=$(printf '%s' "$st" | jq -r --arg h "$live" 'if (.green_hold.head // "") == $h then (.green_hold.alerted // false) else false end' 2>/dev/null)
    if [ "$alerted" != true ] \
       && br_json_edit "$p" "$ck" '.green_hold = {head:$h, alerted:true, at:$t}' --arg h "$live" --arg t "$(STAMP)"; then
      "$H/bin/lane-alert.sh" --id "br-green-eject:$p:$ck:$h12" --severity warn blocked-resolver \
        "$p/$rkey [$reason]: $url is green on $h12 and the conductor holds it as queue-ejected-twice. The resolver holds the park: no fix round is queued on this head. Needed: a person re-queues the PR or reads why the merge queue ejected it twice." \
        >/dev/null 2>&1 || true
    fi
    return 0
  fi
  [ "$any" = 1 ] || return 1
  if ! brnb_has_nobrief "$st" "$live"; then
    [ -n "$(printf '%s' "$st" | jq -r '.nobrief.head // empty' 2>/dev/null)" ] && br_json_edit "$p" "$ck" 'del(.nobrief)'
    return 1
  fi
  IFS=$'\t' read -r r alerted < <(printf '%s' "$st" | jq -r --arg h "$live" \
    'if (.nobrief.head // "") == $h then [(.nobrief.retries // 0 | tostring), (.nobrief.alerted // false | tostring)] else ["0","false"] end | @tsv' 2>/dev/null)
  case "${r:-}" in ''|*[!0-9]*) r=0 ;; esac
  used=$((r + 1))
  if [ "$used" -lt "$max" ]; then
    # shellcheck disable=SC2016  # $h $r $t are jq variables
    if ! br_json_edit "$p" "$ck" '.nobrief = {head:$h, retries:($r|tonumber), alerted:false, at:$t}' \
        --arg h "$live" --arg r "$((r + 1))" --arg t "$(STAMP)"; then
      BR_HOLD_PARKED=1
      say "$p/$rkey [$reason]: a fix round on $h12 found nothing to brief and the retry count could not be saved — no round is queued this tick"
      return 0
    fi
    say "$p/$rkey [$reason]: a fix round on $h12 found nothing to brief — retry $used of $((max - 1)) on this head (BR_FIX_NOBRIEF_MAX=$max)"
    return 1
  fi
  BR_HOLD_PARKED=1
  say "$p/$rkey [$reason]: PARKED no-brief — $used fix round(s) on $h12 found nothing to brief (BR_FIX_NOBRIEF_MAX=$max); no round is queued on this head, a push re-opens it"
  [ "$alerted" = true ] && return 0
  # shellcheck disable=SC2016  # $h $r $t are jq variables
  br_json_edit "$p" "$ck" '.nobrief = {head:$h, retries:($r|tonumber), alerted:true, at:$t}' \
    --arg h "$live" --arg r "$r" --arg t "$(STAMP)" || return 0
  br_event resolver_fix_nobrief_park "$p" "$ck" "$reason" "$used fix round(s) on $h12 found nothing to brief — parked for a person"
  "$H/bin/lane-alert.sh" --id "br-nobrief:$p:$ck:$h12" blocked-resolver \
    "NEEDS_HUMAN: $p/$rkey [$reason]: $url — $used fix round(s) on head $h12 found nothing to brief (no posted findings, no conflict, no readable failing job). The park is PARKED: no fix round is queued on this head. Needed: a person posts the findings, fixes the cause or pushes the PR." \
    >/dev/null 2>&1 || true
  return 0
}

# brnb_note <p> <ck> <rkey> <reason> <url> <rung-word> — one queued round.
#   Always rc 0.
brnb_note() {
  local p="$1" ck="$2" rkey="$3" reason="$4" url="${5:--}" rung="${6:-fix-round}" n0 st h a n al
  n0=$(brnb_alert_n); [ "$n0" -gt 0 ] || return 0
  st=$(br_load "$p" "$ck")
  h=${BRNB_HEAD:-}
  [ -n "$h" ] || h=$(printf '%s' "$st" | jq -r '(.sup_head // (.review_fix_heads // [])[-1] // .rung_head // "") | strings | ascii_downcase' 2>/dev/null)
  [ -n "$h" ] || h=-
  a=$(printf '%s' "$st" | jq '(.attempts // []) | length' 2>/dev/null); case "$a" in ''|*[!0-9]*) a=0 ;; esac
  IFS=$'\t' read -r n al < <(printf '%s' "$st" | jq -r --arg h "$h" --arg g "$rung" --argjson a "$a" '
    if (.requeue.head // "") == $h and (.requeue.rung // "") == $g and (.requeue.attempts // -1) == $a
    then [(.requeue.n // 0 | tostring), (.requeue.alerted // false | tostring)] else ["0","false"] end | @tsv' 2>/dev/null)
  case "${n:-}" in ''|*[!0-9]*) n=0 ;; esac
  n=$((n + 1))
  # shellcheck disable=SC2016  # jq variables
  br_json_edit "$p" "$ck" '.requeue = {head:$h, rung:$g, attempts:($a|tonumber), n:($n|tonumber), alerted:($al == "true"), at:$t}' \
    --arg h "$h" --arg g "$rung" --arg a "$a" --arg n "$n" --arg al "${al:-false}" --arg t "$(STAMP)" || return 0
  [ "$n" -ge "$n0" ] && [ "$al" != true ] || return 0
  # shellcheck disable=SC2016  # jq variable
  br_json_edit "$p" "$ck" '.requeue.alerted = true' || return 0
  "$H/bin/lane-alert.sh" --id "br-requeue:$p:$ck:${h:0:12}" --severity warn blocked-resolver \
    "$p/$rkey [$reason]: $url — the $rung was queued $n times on ${h:0:12} with no new attempt recorded (BR_FIX_REQUEUE_ALERT_N=$n0). Needed: a person reads the round's log on the owning box." \
    >/dev/null 2>&1 || true
  return 0
}
