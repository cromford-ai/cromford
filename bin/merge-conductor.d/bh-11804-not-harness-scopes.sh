# shellcheck shell=bash
# bin/merge-conductor.d/bh-11804-not-harness-scopes.sh - A PR THAT IS NOT A
# HARNESS PR MUST NOT WAIT FOR SCOPES IN SILENCE (BH-11804). Sourced by
# bin/merge-conductor.sh (the BH-7453 fragment block). Called from pr_worker's
# not-harness arm (the `# >>> harness pr probe` block), with pr_worker's P, SLUG,
# NUM, KEY, URL, HEAD, BR, NHKEY, ACTIONS and KILL in scope.
#
# On a parallel queue (manual scopes) Mergify waits for `scopes-available`, and
# the conductor uploads scopes only for a harness PR. So a mac/* PR with a lead
# verdict waits forever (#10275: 4 days). mc_nhs_alert sends ONE alert
# NOT_HARNESS_UNQUEUED per (PR, head) that names the supported path,
# bin/queue-scopes-put.sh, when all of these hold, cheapest test first:
#   1. NHKEY is `not-harness` (a body we read with no marker; never a body
#      unread), HEAD is set, and the attempts line `nhscopes <KEY> <HEAD>` is absent
#   2. the repo reads scopes: its conf names the slug and has queue_mode=, and
#      the effective mode is parallel (the qp_enqueue_step rule)
#   3. the knob MC_NH_SCOPES_ALERT_MIN is not 0
#   4. the head's combined status clears it (vs_clear_row: lead-verdict success,
#      or harness-verdict success with no lead failure), one REST read
#   5. that status is at least the knob's minutes old
#   6. mc_queue_state says nowitness or ejected (a definite "not in the queue"),
#      or `queued` while Mergify does not hold the PR (_mc_nhs_unheld: only our
#      own label, or a check that only waits for its queue conditions)
# Any other answer, a failed read included: rc 0, nothing written, asked again
# next tick. Observe mode (ACTIONS != 1 or KILL=1): one WOULD log line, deduped
# by `nhscopes-would <KEY> <HEAD>`, no alert and no nhscopes mark.

# _mc_nhs_min: the knob MC_NH_SCOPES_ALERT_MIN in minutes, 0 = off.
# Code fallback 60: the settings row lane.merge-conductor.mc_nh_scopes_alert_min
# (catalog/lanes.d/merge-conductor.knobs.d/MC_NH_SCOPES_ALERT_MIN.json).
# A non-integer reads as the fallback.
_mc_nhs_min() {
  local v=""
  if command -v lane_knob >/dev/null 2>&1; then v=$(lane_knob merge-conductor MC_NH_SCOPES_ALERT_MIN "${P:-}" 2>/dev/null); fi
  [ -n "$v" ] || v="${MC_NH_SCOPES_ALERT_MIN:-}"
  case "$v" in ''|*[!0-9]*) v=60 ;; esac
  printf '%s' "$((10#$v))"
}

# _mc_nhs_parallel <slug>: rc 0 when the repo's queue reads manual scopes.
# The qp_enqueue_step opt-in and mode rule (bin/lib/queue-partition.sh): the
# conf has `slug=<slug>` and a queue_mode= line; the root's .mergify.yml decides
# first (_qp_live_mode); without a merge_queue: key there, a parallel conf
# counts only with the row queue_partition.lanes on (qp_lanes).
_mc_nhs_parallel() {
  local slug="${1:-}" root conf qmode live
  root="${HARNESS:-${H:-}}"
  [ -n "$root" ] && [ -n "$slug" ] || return 1
  conf="$root/config/mergify/repos/${slug#*/}.conf"
  [ -r "$conf" ] && grep -qx "slug=$slug" "$conf" 2>/dev/null || return 1
  qmode=$(sed -n 's/^queue_mode=\([a-z]*\)[[:space:]]*$/\1/p' "$conf" | tail -1)
  [ -n "$qmode" ] || return 1
  command -v _qp_live_mode >/dev/null 2>&1 \
    || { [ -r "${BASH_SOURCE[0]%/*}/../lib/queue-partition.sh" ] && . "${BASH_SOURCE[0]%/*}/../lib/queue-partition.sh"; }
  command -v _qp_live_mode >/dev/null 2>&1 && command -v qp_lanes >/dev/null 2>&1 || return 1
  live=$(_qp_live_mode "$root")
  if [ -n "$live" ]; then qmode=$live
  elif [ "$qmode" = parallel ] && [ "$(qp_lanes)" != on ]; then qmode=serial; fi
  [ "$qmode" = parallel ]
}

# _mc_nhs_unheld <slug> <url> <head>: rc 0 when a `queued` answer of
# mc_queue_state is not a place in the queue: no Mergify queued/checking label,
# and no live queue check except "Waiting for queue conditions to match". Our
# merge-queue label is only a request, and that title is what a PR with no
# scopes shows (#10275 after `@mergifyio queue`). rc 1 when Mergify holds the PR
# or a read failed.
_mc_nhs_unheld() {
  local chk lab
  command -v mc_mergify_check_live >/dev/null 2>&1 && command -v mc_pr_view >/dev/null 2>&1 || return 1
  chk=$(mc_mergify_check_live "$1" "$2" "$3" 2>/dev/null) || return 1
  grep -v '^$' <<<"$chk" | grep -qviE '^[^|]*\|[^|]*\|waiting for queue conditions' && return 1
  lab=$(mc_pr_view "$2" .LABELS 2>/dev/null) || return 1
  ! grep -qE '(^|,)(queued|checking)(,|$)' <<<"$lab"
}

mc_nhs_alert() {
  local min tmp row cstate cat ctx t0 now age qs text url
  [ "${NHKEY:-not-harness}" = not-harness ] || return 0
  [ -n "${HEAD:-}" ] && [ -n "${SLUG:-}" ] && [ -n "${NUM:-}" ] && [ -n "${KEY:-}" ] || return 0
  command -v mc_attempt_has >/dev/null 2>&1 && mc_attempt_has "nhscopes $KEY $HEAD" 2>/dev/null && return 0
  _mc_nhs_parallel "$SLUG" || return 0
  min=$(_mc_nhs_min)
  [ "$min" -gt 0 ] || return 0
  command -v gh_rest >/dev/null 2>&1 && command -v vs_clear_row >/dev/null 2>&1 || return 0
  tmp=$(mktemp "${TMPDIR:-/tmp}/mc-nhs.XXXXXX") || return 0
  if ! GH_REASON=record-miss:nh-scopes-status gh_rest GET "repos/$SLUG/commits/$HEAD/status" > "$tmp" 2>/dev/null; then rm -f "$tmp"; return 0; fi
  row=$(vs_clear_row "$tmp") || row=""
  # Which status cleared it, for the text: a lead success wins (vs_clear_row's
  # order), else it was the builder's.
  ctx=$(jq -r --arg l "$(vs_context)" '[.statuses[]? | select(.context == $l and .state == "success")] | if length > 0 then $l else empty end' "$tmp" 2>/dev/null)
  [ -n "$ctx" ] || ctx=$(vs_builder_context)
  rm -f "$tmp"
  # Split on each tab exactly: `read` with IFS=tab merges an empty field, so an
  # empty stamp would take the description's place.
  cstate="${row%%$'\t'*}"; cat="${row#*$'\t'}"; cat="${cat%%$'\t'*}"
  [ "$cstate" = success ] || return 0
  # GNU `date -d ""` answers today's 00:00Z with rc 0: an empty or unknown stamp
  # is no age, so no alert.
  [ -n "$cat" ] && [ "$cat" != '?' ] || return 0
  t0=$(date -u -d "$cat" +%s 2>/dev/null) || return 0
  if [ -n "${MC_NOW_EPOCH:-}" ]; then now=$MC_NOW_EPOCH
  elif command -v mc_now >/dev/null 2>&1; then now=$(mc_now)
  else now=$(date -u +%s); fi
  age=$(( (now - t0) / 60 ))
  [ "$age" -ge "$min" ] || return 0
  command -v mc_queue_state >/dev/null 2>&1 || return 0
  url="${URL:-https://github.com/$SLUG/pull/$NUM}"
  qs=$(mc_queue_state "$url" "$HEAD" 2>/dev/null)
  case "$qs" in
    nowitness|ejected) ;;
    queued) _mc_nhs_unheld "$SLUG" "$url" "$HEAD" || return 0 ;;
    *) return 0 ;;
  esac
  text=$(printf '%s head %s: %s for %sm, not in the merge queue, and the conductor uploads no Mergify scopes for a PR that is not a harness PR (branch %s). Run on the hub: bin/queue-scopes-put.sh %s %s, then queue it (docs/MERGIFY.md, A PR that is not a harness PR)' \
    "$url" "${HEAD:0:12}" "$ctx success" "$age" "${BR:-?}" "$SLUG" "$NUM" \
    | tr '\t\r\n' '   ' | cut -c1-500)
  if [ "${ACTIONS:-0}" != 1 ] || [ "${KILL:-0}" = 1 ]; then
    command -v mc_attempt_has >/dev/null 2>&1 && mc_attempt_has "nhscopes-would $KEY $HEAD" 2>/dev/null && return 0
    command -v mc_attempt_put >/dev/null 2>&1 && mc_attempt_put "nhscopes-would $KEY $HEAD"
    command -v mc_log >/dev/null 2>&1 && mc_log "$KEY WOULD alert NOT_HARNESS_UNQUEUED (observe mode: nothing sent): $text"
    return 0
  fi
  # The mark before the send: a crash costs one alert, never a storm.
  command -v mc_attempt_put >/dev/null 2>&1 || return 0
  mc_attempt_put "nhscopes $KEY $HEAD"
  command -v mc_alert >/dev/null 2>&1 && mc_alert "$KEY" NOT_HARNESS_UNQUEUED "$text"
  return 0
}
