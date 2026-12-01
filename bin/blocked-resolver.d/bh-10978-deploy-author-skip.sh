# shellcheck shell=bash
# bin/blocked-resolver.d/bh-10978-deploy-author-skip.sh — BH-10978 (#9211
# item 4): a PR whose deploy host refused the commit author gets 0 resolver
# rungs, from any source. A rerun, a fix round or a rebuild commits with the
# same identity, so no rung can clear it.
#
# The merge conductor is the one reader of GitHub for this
# (bin/merge-conductor.d/bh-10978-deploy-author-refused.sh). It parks the row
# BLOCKED_HUMAN `deploy-author-refused: ... head=<sha8>`. This fragment reads
# only that local row file ($MC_ROWS), through dar_row_parked
# (bin/lib/deploy-author-refused.sh). No gh read, no state file.
#
# br_dar_skip <project> <rkey> <reason> <pr-url> — br_one asks it on the
#   prh_gate line, after prh_gate (in a subshell: one line, no `;` packing).
#   rc 0 = skip (one br_unmapped `skip` line per 6 h window, no alert);
#   rc 1 = go on. A url that is not a GitHub PR, an absent lib or
#   rows file, or a row that is not this park answers rc 1 (fail-open: the
#   rungs run as before). The conductor row is per PR and is rewritten on a new
#   head, so no head is passed.
# br_dar_conductor_skip <key> <why> <pr-url> — the `*)` arm of the
#   br_from_conductor case asks it before it calls a reason unmapped (the
#   driver sits at its 8555-line ceiling, so the arm is not its own line).
#   rc 0 = a `deploy-author-refused` park: one br_unmapped `skip` line, no
#   alert, no rung; rc 1 = any other why (the arm logs it unmapped as before).
# Tests: tests/deploy-author-refused.bh-10978-test.sh (parts R and S).
br_dar_conductor_skip() {
  case "${2:-}" in
    deploy-author-refused*) ;;
    *) return 1 ;;
  esac
  br_unmapped "${1:-}" "${2:-}" "${3:-}" skip "deploy host refused the commit author (no agent path: a rebuild commits with the same identity)"
  return 0
}
br_dar_skip() {
  local url="${4:-}" o r n key
  [[ "$url" =~ ^https://github\.com/([^/]+)/([^/]+)/pull/([0-9]+)$ ]] || return 1
  o="${BASH_REMATCH[1]}"; r="${BASH_REMATCH[2]}"; n="${BASH_REMATCH[3]}"; key="$o/$r#$n"
  # shellcheck source=bin/lib/deploy-author-refused.sh
  command -v dar_row_parked >/dev/null 2>&1 || . "${H:-/root/harness}/bin/lib/deploy-author-refused.sh" 2>/dev/null
  command -v dar_row_parked >/dev/null 2>&1 || return 1
  dar_row_parked "${MC_ROWS:-}" "$key" || return 1
  br_unmapped "$key" "$DAR_ROW_WHY" "$url" skip "deploy host refused the commit author (no agent path: a rebuild commits with the same identity)"
  return 0
}
