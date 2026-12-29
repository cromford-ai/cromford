# shellcheck shell=bash
# bin/blocked-resolver.d/bh-11152-capped-block.sh — a capped review BLOCK
# rebuilds on the same tick, a refused re-plan stops after a bound, and a
# conductor queue-dequeued park gets its brief (BH-11152 items 1 and 3).
# Sourced by the driver's blocked-resolver.d block; functions only, no exit.
#
# WHY. project-4 #2542, 2026-11-30 09:48-16:49: the review fix rounds were
# spent, an ALWAYS-BLOCK lead verdict stood on cbbc3c27, and the block gate
# refused the re-review of that head. br_supersede_guard declined the
# rebuild (`park-moved-on`, then `verdict`), and brlad_review_replan logged
# "retried next tick" on 19 ticks. Nothing could change: the lead BLOCK was
# the thing the fix rounds had failed to answer.
#
# THE WAIVER (brcb_waive). br_supersede_guard asks it at the `park-moved-on`
# decline and at a lead/human BLOCK on the current head. It waives the
# decline only when ALL of these are true; any failed read keeps the decline:
#   - knob BR_CAPPED_BLOCK_WAIVE is 1
#   - the reason is in the review family (brff_family, bh-11152-fix-family.sh)
#   - the review fix rounds are spent (brff_used >= br_fix_cap)
#   - a lead or human BLOCK stands on the current head (vd_standing)
#   - that BLOCK is ALWAYS-BLOCK: br_cap_notes found a floor line this call
#     (BR_CAPN_FLOOR=1, review-changes-requested only), or a line of the
#     verdict note passes the floor filter (rl_line_blocks)
# The rebuild rung then runs on the same tick, and at its own cap the existing
# br_abandon writes ABANDONED and pages.
#
# THE STALL BOUND (brcb_stall). brlad_review_replan calls it in its "not
# bought this tick" branch. A decline of kind park-moved-on, verdict or
# green-at-head on the same head counts in `.replan_stall = {head, kind, n}`.
# A new head or a new kind starts at 1. At BR_REPLAN_STALL_TICKS (default 2)
# the ticket is ABANDONED through br_abandon (which closes the PR and pages),
# but ONLY when brcb_capped holds on that head (the waiver's own conditions).
# Any other refused re-plan (a MERGE row, a NOTE-only BLOCK, a conductor row
# that moved on, the knob at 0) pages once per (head, kind) and the PR stays.
# A hold, a settle window and an unreadable read keep their own waits.
#
# THE CONDUCTOR'S queue-dequeued PARK (brqd_note, brqd_ladder). The merge
# conductor parks a green head that the queue ejected for failing checks as
# BLOCKED_HUMAN `queue-dequeued: checks (<names>)` (bin/merge-conductor.d/
# bh-11152-eject-handoff.sh). brqd_note writes the record's `.dequeue` brief
# (the failing checks, the batch run, the last BR_EJECT_LOG_BYTES bytes of the
# failed run's log, and an autopilot BLOCK comment for the head) before the fix round hops to a box; br_fix_round reads `.dequeue.brief`.
# brqd_ladder sends that park straight to the fix round.
#
# KNOBS (catalog/lanes.d/blocked-resolver.knobs.d/):
#   BR_CAPPED_BLOCK_WAIVE=1  0 = the supersede guard declines as before, and
#                            the stall bound pages but never abandons
#   BR_REPLAN_STALL_TICKS=2  2..12 refused ticks before the ABANDONED
#   BR_EJECT_LOG_BYTES=6000  bytes of the failed run's log in the .dequeue brief
#                            (BH-11923); 0 = no log lines
# Kill switch: BR_OPT_OFF=bh-11152-capped-block.

# _brcb_knob <ENV> <value> <default> <lo> <hi> — a whole number in [lo, hi];
#   empty is the default, a non-number is the default with one line.
_brcb_knob() {
  local name="$1" v="$2" d="$3" lo="$4" hi="$5"
  case "$v" in
    '') printf '%s' "$d"; return 0 ;;
    *[!0-9]*) say "knob $name='$v' is not a number — using the default $d (BH-11152)"; printf '%s' "$d"; return 0 ;;
  esac
  v=$((10#$v))
  [ "$v" -lt "$lo" ] && v=$lo
  [ "$v" -gt "$hi" ] && v=$hi
  printf '%s' "$v"
}

# brcb_floor_note <note> — rc 0 when one line of a verdict note is an
#   ALWAYS-BLOCK finding (brlad_review_replan's floor filter).
brcb_floor_note() {
  local line
  command -v rl_line_blocks >/dev/null 2>&1 || return 1
  while IFS= read -r line || [ -n "$line" ]; do
    [ -n "$line" ] || continue
    grep -qiE "${RL_FIND_RE:-\\[BLOCK}" <<<"$line" || continue
    grep -qiE '\[NOTE|not verified here|\[BLOCK needs-human\]' <<<"$line" && continue
    rl_line_blocks "$line" && return 0
  done <<<"${1:-}"
  return 1
}

# brcb_capped <p> <ck> <reason> <url> <cur-head> — rc 0 when every condition
#   of the waiver holds (the knob is 1, the review fix rounds are spent, and an
#   ALWAYS-BLOCK lead/human BLOCK stands on <cur-head>); rc 1 otherwise, and on
#   any failed read. Sets BRCB_SRC, BRCB_USED, BRCB_CAP for the caller's line.
#   brcb_waive and brcb_stall share it: the stall bound abandons only a ticket
#   the waiver covers (lead review of #11181, dbc40c53: a MERGE row, a NOTE-only
#   BLOCK or a conductor row that moved on is not this lane's to close).
brcb_capped() {
  local p="$1" ck="$2" reason="$3" url="$4" cur="$5" on st total used cap slug num line rc note src
  BRCB_SRC=""; BRCB_USED=""; BRCB_CAP=""
  # BR_CAPPED_BLOCK_WAIVE: catalog/lanes.d/blocked-resolver.knobs.d/BR_CAPPED_BLOCK_WAIVE.json (fallback 1)
  on=$(_brcb_knob BR_CAPPED_BLOCK_WAIVE "${BR_CAPPED_BLOCK_WAIVE:-1}" 1 0 1)
  [ "$on" = 1 ] || return 1
  command -v brff_family >/dev/null 2>&1 && command -v brff_used >/dev/null 2>&1 || return 1
  [ "$(brff_family "$reason")" = review ] || return 1
  st=$(br_load "$p" "$ck") || return 1
  total=$(br_num "$st" fixrounds)
  used=$(brff_used "$st" "$reason" "$total")
  cap=$(br_fix_cap "$st" "$reason" "$p" 2>/dev/null)
  case "$cap" in ''|*[!0-9]*) return 1 ;; esac
  case "$used" in ''|*[!0-9]*) return 1 ;; esac
  [ "$used" -ge "$cap" ] || return 1
  command -v vd_standing >/dev/null 2>&1 || return 1
  slug=$(br_slug_of_url "$url") || return 1
  num=$(mc_num_of_url "$url"); [ -n "$num" ] || return 1
  line=$(vd_standing "$slug" "$num" "$cur" </dev/null); rc=$?
  [ "$rc" = 0 ] || return 1
  [ "$(cut -f1 <<<"$line")" = BLOCK ] || return 1
  src=$(cut -f2 <<<"$line")
  case "$src" in lead|human) ;; *) return 1 ;; esac
  if ! { [ "$reason" = review-changes-requested ] && [ "${BR_CAPN_FLOOR:-0}" = 1 ]; }; then
    command -v vd_standing_note >/dev/null 2>&1 || return 1
    note=$(vd_standing_note "$slug" "$num" "$cur" </dev/null) || return 1
    case "$note" in *$'\n'*) note="${note#*$'\n'}" ;; *) note="" ;; esac
    brcb_floor_note "$note" || return 1
  fi
  BRCB_SRC="$src"; BRCB_USED="$used"; BRCB_CAP="$cap"
  return 0
}

# brcb_waive <p> <ck> <rkey> <reason> <url> <cur-head> <decline-kind>
#   rc 0 waive the decline (one line says why); rc 1 keep it.
brcb_waive() {
  local p="$1" ck="$2" rkey="$3" reason="$4" url="$5" cur="$6" kind="${7:-}"
  brcb_capped "$p" "$ck" "$reason" "$url" "$cur" || return 1
  say "$p/$rkey [$reason]: the $BRCB_SRC BLOCK on ${cur:0:12} outlasted the review fix rounds ($BRCB_USED/$BRCB_CAP) and the block gate refuses its re-review — supersede guard waived ($kind), rebuild-fresh this tick (BH-11152)"
  return 0
}

# brcb_stall <p> <ck> <rkey> <reason> <url> <rec> <ticket-key>
#   rc 0 the ticket was ABANDONED here (the caller prints no retry line);
#   rc 1 not counted, or under the bound (the caller prints its line).
brcb_stall() {
  local p="$1" ck="$2" rkey="$3" reason="$4" url="$5" rec="$6" tkey="${7:--}" kind="${BR_SUP_LAST_KIND:-}" head="${BR_SUP_LAST_HEAD:-}" st n max arc=0
  case "$kind" in park-moved-on|verdict|green-at-head) ;; *) return 1 ;; esac
  [ -n "$head" ] || return 1
  st=$(br_load "$p" "$ck") || return 1
  n=$(printf '%s' "$st" | jq -r --arg h "$head" --arg k "$kind" \
    'if (.replan_stall.head // "") == $h and (.replan_stall.kind // "") == $k then ((.replan_stall.n // 0) | tostring) else "0" end' 2>/dev/null)
  case "$n" in ''|*[!0-9]*) n=0 ;; esac
  n=$((n + 1))
  # shellcheck disable=SC2016  # $h $k $n are jq variables
  br_json_edit "$p" "$ck" '.replan_stall = ({head:$h, kind:$k, n:$n}
      + (if (.replan_stall.head // "") == $h and (.replan_stall.kind // "") == $k and .replan_stall.paged == true then {paged:true} else {} end))' \
    --arg h "$head" --arg k "$kind" --argjson n "$n" || return 1
  # BR_REPLAN_STALL_TICKS: catalog/lanes.d/blocked-resolver.knobs.d/BR_REPLAN_STALL_TICKS.json (fallback 2)
  max=$(_brcb_knob BR_REPLAN_STALL_TICKS "${BR_REPLAN_STALL_TICKS:-2}" 2 2 12)
  [ "$n" -ge "$max" ] || return 1
  # Only a ticket the waiver covers is closed here. A MERGE row, a NOTE-only
  # BLOCK, a conductor row that moved on, or BR_CAPPED_BLOCK_WAIVE=0: one page
  # per (head, kind), the PR stays open, and the caller keeps its old path.
  if ! brcb_capped "$p" "$ck" "$reason" "$url" "$head"; then
    [ "$(printf '%s' "$st" | jq -r --arg h "$head" --arg k "$kind" \
      'if (.replan_stall.head // "") == $h and (.replan_stall.kind // "") == $k then (.replan_stall.paged // false) else false end' 2>/dev/null)" = true ] && return 1
    say "$p/$rkey [$reason]: the review re-plan was refused on $n ticks in a row on ${head:0:12} ($kind), and the capped-BLOCK waiver does not cover it — paged, the PR stays open (BH-11152)"
    [ "${OBSERVE:-0}" = 1 ] && return 1
    [ -x "$H/bin/lane-alert.sh" ] && "$H/bin/lane-alert.sh" --id "replan-stall-$p-$ck-${head:0:8}-$kind" blocked-resolver \
      "$p/$rkey: the review re-plan of ${url:--} was refused on $n ticks in a row on ${head:0:12} ($kind). The capped-BLOCK waiver does not cover it (no ALWAYS-BLOCK lead/human BLOCK on the head with the review fix rounds spent, or BR_CAPPED_BLOCK_WAIVE=0), so the resolver will not close the PR. Decide it: merge, push, or close." >/dev/null 2>&1
    br_json_edit "$p" "$ck" '.replan_stall.paged = true' || true
    return 1
  fi
  br_abandon "$p" "$ck" "$reason" "$url" "$rec" "the review re-plan was refused on $n ticks in a row on ${head:0:12} ($kind) — BH-11152" "$tkey" || arc=$?
  [ "$arc" = 0 ] || return 1
  say "$p/$rkey [$reason]: the review re-plan was refused on $n ticks in a row on ${head:0:12} ($kind) — ABANDONED, no retry (BH-11152)"
  return 0
}

# _brqd_row <url> -> "<head>\t<reason>" of the conductor's row for this PR,
#   rc 1 when it is not a queue-dequeued park or cannot be read.
_brqd_row() {
  local u="${1:-}" slug num h w
  command -v mc_row_field >/dev/null 2>&1 || return 1
  case "$u" in https://github.com/*/*/pull/*) ;; *) return 1 ;; esac
  slug=$(br_slug_of_url "$u") || return 1
  num=$(mc_num_of_url "$u"); [ -n "$num" ] || return 1
  w=$(mc_row_field "$slug#$num" 7 2>/dev/null)
  case "$w" in queue-dequeued:*) ;; *) return 1 ;; esac
  h=$(mc_row_field "$slug#$num" 4 2>/dev/null | tr 'A-F' 'a-f')
  [ "${#h}" -ge 7 ] || return 1
  printf '%s\t%s' "$h" "$w"
}

# _brqd_names <url> <head> <row-reason> — the failing checks: the eject-cause
#   record (brec_checks), else the names inside the park reason.
_brqd_names() {
  local names=""
  command -v brec_checks >/dev/null 2>&1 && names=$(brec_checks "$1" "$2" 2>/dev/null)
  [ -n "$names" ] || names=$(sed -nE 's/^queue-dequeued: checks \((.*)\)$/\1/p' <<<"${3:-}")
  [ -n "$names" ] || return 1
  printf '%s' "$names"
}

# brqd_note <p> <ck> <rkey> <url> — rc 0 when it wrote `.dequeue` on the
#   record; rc 1 not a conductor queue-dequeued park, a brief for this head is
#   already there, or the write failed.
brqd_note() {
  local p="$1" ck="$2" rkey="$3" url="$4" row head w names st run="" body brief slug num bytes log
  row=$(_brqd_row "$url") || return 1
  IFS=$'\t' read -r head w <<<"$row"
  st=$(br_load "$p" "$ck")
  if [ "$(printf '%s' "$st" | jq -r '.dequeue.head // ""' 2>/dev/null)" = "$head" ] \
     && [ -n "$(printf '%s' "$st" | jq -r '.dequeue.brief // ""' 2>/dev/null)" ]; then
    return 1
  fi
  names=$(_brqd_names "$url" "$head" "$w") || return 1
  command -v br_eject_runs >/dev/null 2>&1 && run=$(br_eject_runs "$url" "$head" 2>/dev/null | head -1 | awk '{ print $1 }')
  brief="The merge queue ejected head ${head:0:12}. These checks failed in the batch build: $names. Batch run: ${run:-not read}. The head is green alone; the failure exists only merged onto current main. Merge origin/main and make these checks pass."
  slug=$(br_slug_of_url "$url"); num=$(mc_num_of_url "$url")
  # BH-11923: the tail of the failed job's log, so the round starts at the failure.
  # BR_EJECT_LOG_BYTES: catalog/lanes.d/blocked-resolver.knobs.d/BR_EJECT_LOG_BYTES.json (fallback 6000, 0 = off)
  bytes=$(_brcb_knob BR_EJECT_LOG_BYTES "${BR_EJECT_LOG_BYTES:-6000}" 6000 0 50000)
  if [ "$bytes" -gt 0 ] && command -v br_ci_log >/dev/null 2>&1; then
    log=$(br_ci_log "$slug" "$head" "$num" </dev/null)
    # Only the run headers and no log text: the read failed.
    [ -n "$(sed '/^--- failing /d' <<<"$log" | tr -d '[:space:]')" ] || log=""
    if [ -n "$log" ]; then brief="$brief

The last log lines of the failed run:

$(tail -c "$bytes" <<<"$log")"
    else brief="$brief The log lines: not read."; fi
  fi
  if command -v bvb_autopilot_comment >/dev/null 2>&1 && body=$(bvb_autopilot_comment "$slug" "$num" "$head" </dev/null) && [ -n "$body" ]; then
    brief="$brief

AUTOPILOT REVIEW FINDINGS (harness-review-autopilot on ${head:0:12})

$body"
  fi
  # shellcheck disable=SC2016  # $u $h $s $r $b are jq variables
  br_json_edit "$p" "$ck" '.dequeue = {pr:$u, head:$h, class:"eject-checks", suite:$s, run_url:$r, brief:$b}' \
    --arg u "$url" --arg h "$head" --arg s "$names" --arg r "${run:-}" --arg b "$brief" || return 1
  say "$p/$rkey [queue-dequeued]: the conductor's eject brief for ${head:0:12} is on the record (checks: $names; batch run: ${run:-not read}) (BH-11152)"
  return 0
}

# brqd_ladder <p> <rkey> <reason> <url> <ladder-action> [<head>] — rc 0 when a
#   conductor queue-dequeued park must start at the fix round: merging main and
#   re-running the PR's own checks answer nothing about a batch build.
brqd_ladder() {
  local p="$1" rkey="$2" reason="$3" url="$4" action="$5" h="${6:-}" row head w names
  [ "$reason" = queue-dequeued ] || return 1
  case "$action" in mechanical|regen) ;; *) return 1 ;; esac
  row=$(_brqd_row "$url") || return 1
  IFS=$'\t' read -r head w <<<"$row"
  [ -n "$h" ] && head="$h"
  names=$(_brqd_names "$url" "$head" "$w") || return 1
  say "$p/$rkey [$reason]: the conductor handed over a green head the queue ejected for failing checks ($names) — straight to the fix round (BH-11152)"
  return 0
}

# ---------------------------------------------------------------------------
# The driver's call sites (BH-11152), with their reasons. The reasons are here
# and not in bin/blocked-resolver.sh, which has a line cap
# (tests/br-driver-unjoin.bh-8626-test.sh U2).
#   br_supersede_guard, green-at-head: a conductor queue-dequeued park is green
#     at head by definition. Its head is green alone and red only merged in the
#     batch, so the head answers nothing about it, as for queue-ejected-twice
#     on a queue-only repo.
#   br_supersede_guard, park-moved-on (rc 3): a review BLOCK that outlasted the
#     review fix rounds is the reason to rebuild, not to wait for a re-review
#     the block gate refuses (brcb_waive). A waive sets `waived=1` there.
#   br_supersede_guard, verdict: the second exception, a capped review BLOCK
#     (brcb_block_waive below).
#   br_fix_round: a conductor queue-dequeued park writes its .dequeue brief
#     before the hop to the owning box (brqd_note).
#   br_one: br_cap_notes' floor answer (BR_CAPN_FLOOR) belongs to one ticket.
#     brcb_waive reads it, and a rebuild rung that did not come through
#     br_cap_notes (the ladder, a fix round that asked for rebuild-fresh) must
#     not read the last ticket's 1. br_one sets it to 0 for each ticket.
#   br_one, ladder: a conductor queue-dequeued park whose eject cause names
#     checks starts at the fix round (brqd_ladder).
#
# brcb_block_waive <verdict-line> <waived> <p> <ck> <rkey> <reason> <url> <head>
#   rc 0 when the verdict line is a BLOCK and the capped-block waiver applies:
#   it was already granted on the park-moved-on arm (waived=1), or brcb_waive
#   grants it now for the verdict decline. rc 1 in every other case.
brcb_block_waive() {
  [ "$(cut -f1 <<<"$1")" = BLOCK ] || return 1
  [ "$2" = 1 ] && return 0
  brcb_waive "$3" "$4" "$5" "$6" "$7" "$8" verdict
}
