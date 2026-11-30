# shellcheck shell=bash
# bin/blocked-resolver.d/bh-10730-open-pr-gate.sh — BH-10730: no rescue rebuild
# while an open PR for the ticket key exists, from any harness.
#
# project-3 TK-934, 2026-11-28 14:18Z: the resolver saw REVIEW_BLOCKED on fleet
# build 52539 and queued "rescue-giving-up rebuild 1 of 3" (branch suffix -r1)
# while the Mac's PR #2402 on `ticket/TK-934-r4` was open and approved. A person
# ended the row by hand; #2402 merged 7 minutes later.
#
# bopg_open_pr_gate <project> <rkey> <reason> <url> <ticket-key>
#   rc 1  an open PR whose head ref belongs to <ticket-key> (to_pr_identity,
#         bin/lib/ticket-ownership.sh: ticket/<key>, -r<n>, -mac, -local, ...;
#         never a split child) exists, and it is not <url>, the record's own PR
#         that the rung closes. One `say` line names it. The rung then writes
#         no queue row, closes nothing and spends no counter; it is offered
#         again next tick. When that PR merges, br_already_merged (asked
#         before any rung) closes the record; when it closes unmerged, this
#         gate answers 0 and the ladder runs as before.
#   rc 0  no such PR, no ticket key, no repo slug, no to_pr_identity, or the
#         open list is unreadable (one `say` line; the rung's own PR-state
#         reads still guard merged and unknown).
# The list is br_open_prs, the tick's cached open-PR list: no new GitHub read
# on a tick that already read it.
# A fork PR counts here: br_open_prs rows carry no head owner. The pool's gate
# reads only this repo's own branches.
bopg_open_pr_gate() {
  local p="${1:-}" rkey="${2:-}" reason="${3:-}" url="${4:--}" tkey="${5:-}" slug list K hit="" ref n u
  [ -n "$tkey" ] && [ "$tkey" != "-" ] || return 0
  command -v to_pr_identity >/dev/null 2>&1 || return 0
  command -v br_open_prs >/dev/null 2>&1 || return 0
  slug=$("$H/bin/fleet-conf.sh" "$p" repo 2>/dev/null)
  [ -n "$slug" ] && [ "$slug" != "-" ] || return 0
  command -v br_use_token >/dev/null 2>&1 && br_use_token "$slug"
  if ! list=$(br_open_prs "$slug"); then
    say "$p/$rkey [$reason]: open-PR list unreadable — the open-PR check for $tkey (BH-10730) is skipped this tick"
    return 0
  fi
  K=$(printf '%s' "$tkey" | tr '[:lower:]' '[:upper:]')
  while IFS=$'\t' read -r n ref u; do
    [ -n "$ref" ] || continue
    [ "$u" = "$url" ] && continue
    # The ref is lower-cased first: the pool's matcher reads `TICKET/<KEY>-R4`
    # as the key too, and the two gates must give one answer.
    [ "$(to_pr_identity "$(printf '%s' "$ref" | tr '[:upper:]' '[:lower:]')" 2>/dev/null)" = "$K" ] || continue
    hit="$n"; break
  done < <(printf '%s' "$list" | jq -r '.[]? | [((.number // "") | tostring), (.headRefName // ""), (.url // "")] | @tsv' 2>/dev/null)
  [ -n "${hit:-}" ] || return 0
  say "$p/$rkey [$reason]: open PR #$hit ($ref) for $tkey — no rebuild row, nothing closed, no counter spent (BH-10730)"
  return 1
}
