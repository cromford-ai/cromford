# shellcheck shell=bash
# bin/blocked-resolver.d/bh-11152-fix-family.sh — conflict fix rounds and
# review fix rounds have separate counts (BH-11152 item 2). Sourced by the
# driver's blocked-resolver.d block; functions only, no exit.
#
# WHY. On project-4 #2542 two conflict fix rounds (`conflict-unresolvable`) used
# the whole fix cap (`fix=2/2`). The review BLOCK that came next got no fix
# round at all, and the ladder stopped at the cap for 7.5 hours.
#
# THE COUNT. br_record (bin/lib/br/record.sh) bumps `.fixrounds` for every fix
# round (the total, as before) and also `.fixrounds_review` for a review-family
# reason. A decision about one family reads only that family:
#   review  (review-changes-requested, head-not-reapproved): .fixrounds_review
#   conflict and every other reason: total - .fixrounds_review, floor 0
#   prequeue-red, merged-tree-red (mtr_class): the total. mtr_fix_cap
#     (bh-11225-merged-tree-red.sh) builds its cap on the total, so a count
#     without the review rounds would give each review round one more round.
# A record from before BH-11152 has fix rounds and no .fixrounds_review. Its
# rounds have no family, so every family reads the total (the single count,
# as before BH-11152): a PR that was at its cap stays at its cap. br_record
# starts the field on a record's first fix round; both ladder resets set it to 0.
#
# Call sites in bin/blocked-resolver.sh, each `command -v` guarded:
#   br_fix_round  the count compared with br_fix_cap
#   br_one        the ladder rung (br_ladder_rung) and its say line
# Kill switch: BR_OPT_OFF=bh-11152-fix-family (one count for every reason).

# brff_family <reason> -> review | conflict | other
brff_family() {
  case "${1:-}" in
    review-changes-requested|head-not-reapproved) echo review ;;
    conflict-unresolvable|rebase-gate-red)         echo conflict ;;
    *)                                             echo other ;;
  esac
}

# brff_used <record-json> <reason> <total> -> the fix rounds this reason's
#   family already used. <total> is the caller's total (the file count, or the
#   pr_attempts rows count when that is larger). A value that is not a number
#   reads as 0.
brff_used() {
  local st="${1:-}" reason="${2:-}" total="${3:-0}" rv
  case "$total" in ''|*[!0-9]*) total=0 ;; esac
  rv=$(printf '%s' "$st" | jq -r '(.fixrounds_review // "none") | tostring' 2>/dev/null)
  [ "$rv" = none ] && { printf '%s' "$total"; return 0; }   # no field: the single count
  case "$rv" in ''|*[!0-9]*) rv=0 ;; esac
  if [ "$(brff_family "$reason")" = review ]; then
    printf '%s' "$rv"
  elif command -v mtr_class >/dev/null 2>&1 && [ -n "$(mtr_class "$reason")" ]; then
    printf '%s' "$total"   # mtr_fix_cap builds its cap on the total (bh-11225-merged-tree-red.sh)
  elif [ "$total" -gt "$rv" ]; then
    printf '%s' "$(( total - rv ))"
  else
    printf 0
  fi
}
