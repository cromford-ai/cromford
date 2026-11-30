#!/bin/bash
# shellcheck shell=bash
# bin/lib/queue-clear.sh — MAY THIS HEAD BE CLEARED FOR THE QUEUE? (BH-8935)
# Sourced, never run; no side effect at source time.
#
# The ONE decider for two preconditions that every path into merge-queue obeys:
# the conductor's READY hold (bin/merge-conductor.d/bh-8935-queue-clear.sh,
# strict) and mc_enqueue_mergify / mc_requeue_mergify (bin/lib/mc/queue.sh,
# affirm). The case: example-org/project-6 #3531 (2026-11-02) had no record
# verdict, no ledger row (rc 2) and no lead row; only the conductor's own
# detached re-review approved it, and the READY arm labelled it. 44 s later the
# self-check refused its body on that head.
#
# qc_decide <strict|affirm> <slug> <num> <head> <url> <rec-dir|-> <job-id|->
#   rc 0  clear.
#   rc 1  refused; stdout `<class>\t<text>`:
#           no-verdict-row  no verdict of record exists for the PR
#           selfcheck-open  an open self-check refusal on this head and body;
#                           the text ends `: <rule ids>`
#   rc 2  strict only: cannot tell; stdout `<class>\t<text>`
#           (ledger-unreadable, standing-unreadable, selfcheck-unreadable).
#
# CHECK 1, A VERDICT ROW. Cheapest first, the first hit wins:
#   1. the build record's review.md parses to APPROVE or BLOCK (verdict_parse -L);
#   2. the JOB id (mc_verdict field 4) is not `-`: the ledger had a row;
#   3. job_verdict <url> rc 0;
#   4. vd_standing <slug> <num> <head> rc 0 (a lead or human row, any word).
#   The conductor's own re-review and its rebinds are not a verdict row.
#   strict: job_verdict rc 1/124 (or not loaded) and no later hit = rc 2
#   ledger-unreadable; vd_standing rc 2 (or not loaded) = rc 2 standing-unreadable.
#   affirm: rc 1 only when BOTH readers are loaded and both answer "none";
#   anything else clears (the conductor hold is the fail-closed gate).
#
# CHECK 2, AN OPEN SELF-CHECK REFUSAL (BH-5798), only when check 1 passed and
# ${PR_SELF_CHECK:-1} is not 0. The PR's comments (gh_rest_issue_comments, every
# page up to 1000 rows, the reader's own ten-page stop) are judged by
# psc_refusal_open (bin/lib/psc-refusal-mark.sh). The PR body is read only when
# a marker for this head exists. A lead or human row on this head that is
# NEWER than the refusal closes it. A read that fails, no reader loaded, or an
# answer that cannot be judged: strict = rc 2 selfcheck-unreadable (the hold
# waits this tick, fail-closed); affirm = one log line
# `QUEUE_CLEAR selfcheck unverifiable on <h8>: <why>` and clears.

# shellcheck source=bin/lib/verdict-parse.sh
command -v verdict_parse >/dev/null 2>&1 || . "${BASH_SOURCE[0]%/*}/verdict-parse.sh" 2>/dev/null || true
# shellcheck source=bin/lib/psc-refusal-mark.sh
command -v psc_refusal_open >/dev/null 2>&1 || . "${BASH_SOURCE[0]%/*}/psc-refusal-mark.sh" 2>/dev/null || true
_QC_DIR="${BASH_SOURCE[0]%/*}"

_qc_log() {
  if command -v mc_log >/dev/null 2>&1; then mc_log "$*"; else printf '%s\n' "$*" >&2; fi
}

# _qc_unverifiable <mode> <h8> <why> <url> — check 2 could not be decided.
# strict: rc 2 `selfcheck-unreadable` (fail-closed); affirm: one log line, rc 0.
_qc_unverifiable() {
  if [ "$1" = strict ]; then
    printf 'selfcheck-unreadable\tthe self-check state of %s could not be read: %s\n' "$2" "$3"
    return 2
  fi
  _qc_log "QUEUE_CLEAR selfcheck unverifiable on $2: $3 ($4)"
  return 0
}

qc_decide() {
  local mode="${1:-strict}" slug="${2:-}" num="${3:-}" head="${4:-}" url="${5:-}" rec="${6:--}" job="${7:--}"
  local h8 v hit="" jrc=-1 vrc=-1 vline="" vat="-" cf bf open orc
  h8="${head:0:8}"
  # ---- check 1: a verdict row ----
  if [ -n "$rec" ] && [ "$rec" != - ] && [ -r "$rec/review.md" ] && command -v verdict_parse >/dev/null 2>&1; then
    v=$(verdict_parse -L "$rec/review.md" 2>/dev/null)
    case "$v" in APPROVE|BLOCK) hit="record $v" ;; esac
  fi
  [ -z "$hit" ] && [ -n "$job" ] && [ "$job" != - ] && hit="ledger job $job"
  if [ -z "$hit" ] && command -v job_verdict >/dev/null 2>&1; then
    jrc=0; job_verdict "$url" >/dev/null 2>&1 || jrc=$?
    [ "$jrc" = 0 ] && hit="ledger row"
  fi
  if [ -z "$hit" ] && command -v vd_standing >/dev/null 2>&1; then
    vrc=0; vline=$(vd_standing "$slug" "$num" "$head" 2>/dev/null) || vrc=$?
    if [ "$vrc" = 0 ]; then
      hit="standing ${vline%%$'\t'*}"
      vat=$(head -1 <<<"$vline" | cut -f4); [ -n "$vat" ] || vat=-
    fi
  fi
  if [ -z "$hit" ]; then
    if [ "$mode" = strict ]; then
      case "$jrc" in 2) ;; *)
        printf 'ledger-unreadable\tthe jobs ledger could not be read for %s (rc %s) and no record or lead verdict stands\n' "$url" "$jrc"
        return 2 ;; esac
      case "$vrc" in 1) ;; *)
        printf 'standing-unreadable\tthe lead verdict of %s could not be read (rc %s)\n' "$h8" "$vrc"
        return 2 ;; esac
    else
      [ "$jrc" = 2 ] && [ "$vrc" = 1 ] || return 0
    fi
    printf 'no-verdict-row\tno record, ledger or lead verdict for %s\n' "$url"
    return 1
  fi
  # ---- check 2: an open self-check refusal ----
  [ "${PR_SELF_CHECK:-1}" = 0 ] && return 0
  if ! command -v gh_rest_issue_comments >/dev/null 2>&1 && [ "$mode" = strict ]; then
    # shellcheck source=bin/lib/gh-rest-list.sh
    . "$_QC_DIR/gh-rest-list.sh" 2>/dev/null || true
  fi
  command -v gh_rest_issue_comments >/dev/null 2>&1 && command -v psc_refusal_open >/dev/null 2>&1 \
    || { _qc_unverifiable "$mode" "$h8" "no comment reader loaded" "$url"; return; }
  cf=$(mktemp "${TMPDIR:-/tmp}/qc-comments.XXXXXX") || { _qc_unverifiable "$mode" "$h8" "mktemp failed" "$url"; return; }
  bf=-
  orc=0; gh_rest_issue_comments "$slug" "$num" 1000 > "$cf" 2>/dev/null || orc=$?
  if [ "$orc" != 0 ]; then
    rm -f "$cf"; _qc_unverifiable "$mode" "$h8" "the comments read failed (rc $orc)" "$url"; return
  fi
  local lhead; lhead=$(printf '%s' "$head" | tr 'A-F' 'a-f')
  if ! grep -qF -e "pr-self-check-refused head=$lhead " -e "refused this PR body on head \`${lhead:0:12}\`" "$cf" 2>/dev/null; then
    rm -f "$cf"; return 0
  fi
  if grep -qF "pr-self-check-refused head=$lhead " "$cf" 2>/dev/null; then
    bf=$(mktemp "${TMPDIR:-/tmp}/qc-body.XXXXXX") || bf=-
    if [ "$bf" != - ]; then
      if command -v mc_pr_view >/dev/null 2>&1; then
        mc_pr_view "$url" '.body // ""' > "$bf" 2>/dev/null || { rm -f "$bf"; bf=-; }
      else
        # Into a file, never $( ): the read's GH_REST_STATUS stays in this shell.
        local pjf="$bf.json"
        if gh_rest GET "repos/$slug/pulls/$num" > "$pjf" 2>/dev/null && jq -r '.body // ""' "$pjf" > "$bf" 2>/dev/null; then :
        else rm -f "$bf"; bf=-; fi
        rm -f "$pjf"
      fi
    fi
  fi
  # The newer-than time: a lead or human row on this head (read once).
  if [ "$vrc" = -1 ] && command -v vd_standing >/dev/null 2>&1; then
    vrc=0; vline=$(vd_standing "$slug" "$num" "$head" 2>/dev/null) || vrc=$?
    if [ "$vrc" = 0 ]; then vat=$(head -1 <<<"$vline" | cut -f4); [ -n "$vat" ] || vat=-; fi
  fi
  orc=0; open=$(psc_refusal_open "$cf" "$head" "$bf" "$vat") || orc=$?
  rm -f "$cf"; [ "$bf" != - ] && rm -f "$bf"
  case "$orc" in
    0) if [ "$vrc" = 2 ]; then
         # Open, but a newer lead row could not be ruled out.
         if [ "$mode" = strict ]; then
           printf 'standing-unreadable\ta self-check refusal is open on %s and the lead verdict could not be read\n' "$h8"
           return 2
         fi
         _qc_log "QUEUE_CLEAR selfcheck unverifiable on $h8: a refusal is open and the lead verdict could not be read ($url)"
         return 0
       fi
       # The ids come last, after the last `: `, so a caller can cut them.
       printf 'selfcheck-open\tthe self-check refused %s at %s: %s\n' "$h8" "${open%%$'\t'*}" "${open#*$'\t'}"
       return 1 ;;
    1) return 0 ;;
    *) _qc_unverifiable "$mode" "$h8" "the refusal could not be judged (comments unparseable or the PR body unread)" "$url"
       return ;;
  esac
}
