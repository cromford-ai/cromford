#!/bin/bash
# shellcheck shell=bash
# bin/lib/lead-gates.d/45-specialists.sh — the review router as a worklist gate
# (BH-11928). It stores which specialist lenses the head gets (rs_plan,
# bin/lib/review-specialists.sh), with no model call. It runs before every gate
# that can carry or sign a verdict (50, 52, 57, 60), so a head that gets no full
# review has a plan too.
#   lg_gate_specialists   always rc 0: it records, it never holds or skips. A head
#                         that is planned already costs one read. A failed plan is
#                         rs_plan's one log line; the next tick, or the review
#                         itself, plans the head again.
#   lg_tick_specialists <slug>   the bounded retry, in enforce only: at most
#                         review.specialists.owed_per_tick heads a tick whose lens is
#                         owed (GET /api/review-plan/owed) and where a MERGE that is
#                         not a person's stands get their lead review request reset,
#                         or made when they have none, with RS_ASK_NOTE in its notes.
#                         A head with a BLOCK or no verdict is not sent: its fix round
#                         or its own review plans it. The worker keeps a head out for
#                         retry_after_s after its request last moved. A lens with no
#                         attempt left gets one alert per (PR, head, lens), marker
#                         state/lead-review-enqueue/alerted-lens-* (gate 99 sweeps it).
# Sourced by bin/lib/lead-gates.sh, never run.

# shellcheck source=bin/lib/review-specialists.sh
command -v rs_plan >/dev/null 2>&1 || . "${BASH_SOURCE[0]%/*}/../review-specialists.sh" 2>/dev/null || true

lg_gate_specialists() {
  local slug="$1" n="$2" head="$3" project
  command -v rs_plan >/dev/null 2>&1 || { _lgt_log "$slug#$n @${head:0:12}: review plan: bin/lib/review-specialists.sh missing; not planned"; return 0; }
  rs_planned "$slug" "$n" "$head" && return 0
  project=$(awk -v r="$slug" '$1 !~ /^#/ && $2 == r {print $1; exit}' "${FLEET_CONF:-${HARNESS:-${H:-}}/fleet.conf}" 2>/dev/null)
  rs_plan "$slug" "$n" "$head" "$project" || true
  return 0
}

lg_tick_specialists() {
  local slug="$1" root="${HARNESS:-${H:-}}" project ans max sent=0 n head id lens tries why line rc word src st mark notes
  command -v rs_plan >/dev/null 2>&1 && [ -n "$root" ] || return 0
  project=$(_rsp_project "$slug")
  ans=$(JOBS_ALERT=0 _jobs_req GET "/api/review-plan/owed?$(jq -rn --arg r "$slug" --arg j "$project" '"repo=\($r|@uri)&project=\($j|@uri)"')" 2>/dev/null) || return 0
  [ "$(jq -r '.mode // ""' <<<"$ans" 2>/dev/null)" = enforce ] || return 0
  # Row review.specialists.owed_per_tick; 3 is its code fallback.
  max=$(_rsp_int owed_per_tick 0 100 3)
  while IFS=$'\t' read -r n head id lens; do
    [ "$sent" -lt "$max" ] || break
    [ -n "$head" ] && command -v vd_standing >/dev/null 2>&1 && command -v lr_post_lead >/dev/null 2>&1 || continue
    line=$(vd_standing "$slug" "$n" "$head" 2>/dev/null) || continue
    IFS=$'\t' read -r word src _ <<<"$line"
    case "$word" in MERGE|MERGE-WITH-NOTES) [ "$src" != human ] || continue ;; *) continue ;; esac
    sent=$((sent + 1)); rc=0; notes="$RS_ASK_NOTE owed on ${head:0:12}"
    if [ "$id" != - ]; then
      lr_post_lead "/$id/reset" "$(jq -nc --arg n "$notes" '{append_notes:$n}')" >/dev/null 2>&1 || rc=$?
    else
      lr_post_lead '' "$(jq -nc --arg r "$slug" --argjson p "$n" --arg h "$head" --arg n "$notes" \
        '{repo:$r, pr:$p, head_sha:$h, requested_by:"lead-review-specialists", scope_notes:$n}')" >/dev/null 2>&1 || rc=$?
    fi
    if [ "$rc" = 0 ]; then _lgt_log "$slug#$n @${head:0:12}: lens $lens is owed; its lead review request was sent back (${id/#-/new})"
    else _lgt_log "$slug#$n @${head:0:12}: lens $lens is owed; its lead review request was not sent back (rc $rc); a later tick retries"; fi
  done < <(jq -r '.owed | group_by([.pr, .head_sha]) | sort_by(map(.id) | min)[]
    | [.[0].pr, .[0].head_sha, (.[0].request.id // "-"), (map(.lens) | join(","))] | @tsv' <<<"$ans" 2>/dev/null)
  st="$root/state/lead-review-enqueue"
  while IFS=$'\t' read -r n head lens tries why; do
    mark="$st/alerted-lens-$(printf '%s' "${slug//\//_}" | tr -cd 'A-Za-z0-9._-')-$n-${head:0:12}-$lens"
    [ -n "$head" ] && [ ! -e "$mark" ] && mkdir -p "$st" 2>/dev/null || continue
    # The mark first: a crash costs one alert, never a storm.
    : > "$mark" 2>/dev/null || { _lgt_log "$slug#$n @${head:0:12}: no marker for the lens alert; not sent"; continue; }
    "$root/bin/lane-alert.sh" --severity warn --id "lens-exhausted-${mark##*/alerted-lens-}" lead-review \
      "$slug#$n @${head:0:12}: the $lens review did not finish in $tries runs ($why). The head stays held and is not retried. Raise the settings row review.specialists.attempts_max to run it again, or push a new head." >/dev/null 2>&1 \
      || _lgt_log "$slug#$n @${head:0:12}: the lens alert was not sent"
  done < <(jq -r '.exhausted[] | [.pr, .head_sha, .lens, .attempts, ((.detail // "no detail") | gsub("[\\n\\t]"; " ") | .[0:300])] | @tsv' <<<"$ans" 2>/dev/null)
  return 0
}
