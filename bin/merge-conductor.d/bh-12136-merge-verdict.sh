# shellcheck shell=bash
# bin/merge-conductor.d/bh-12136-merge-verdict.sh — the repeat of merge-verdict.
# Sourced by bin/merge-conductor.sh (the BH-7453 fragment block); functions only.
#
# WHY. GitHub requires `merge-verdict` on main (bin/main-ruleset.sh), and only a
# stored verdict writes it. A GitHub read that failed at that moment left
# `pending` on an approved head, and two verdicts stored at almost the same time
# could leave the older answer. An approved PR normally gets no other verdict
# on that head, so nothing wrote the status again.
#
# mc_mv_pass <project> <owner/repo>
#   Once per project per tick, after the PR workers and the two queue steps
#   (fragment 5100). Every open, non-draft PR on main, of any author, goes
#   through vs_merge_sync (bin/lib/verdict-status.sh), which posts only a
#   change and never `success` on a read that failed. A repo with no
#   merge-verdict costs 0 reads. Always rc 0.
#   At most MC_MERGE_VERDICT_MAX PRs per tick (row
#   lane.merge-conductor.mc_merge_verdict_max, 0 = off). Over that, the window
#   starts at row `epoch minute % rows`, so no state is kept and every PR has
#   its turn while the tick period in minutes is not above the knob.
#   Observe mode and the kill switch: a WOULD line, no POST.
#
# Log lines: MERGE_VERDICT #<n> <head8> <old> -> <new> (posted), MERGE_VERDICT
# WOULD, MERGE_VERDICT NOT posted, and one summary line when a PR was unread,
# failed or left for a later tick. A pass with no change logs nothing.
# gh-rest: no-graphql

mc_mv_pass() {
  local slug="${2:-}" max t rc=0 n=0 start=0 i=0 num head out st old new why mode="" wait=0 unread=0 failed=0
  local -a all=() rows=()
  command -v vs_merge_sync >/dev/null 2>&1 && _vs_merge_repo "$slug" || return 0
  # 40 is the code fallback of the settings row lane.merge-conductor.mc_merge_verdict_max.
  max=$(P="${1:-}" _mc_rqc_knob MC_MERGE_VERDICT_MAX 40)
  [ "${#max}" -le 3 ] && max=$((10#$max)) && [ "$max" -le 100 ] || max=40
  [ "$max" -gt 0 ] || return 0
  t=$(mktemp "${TMPDIR:-/tmp}/mc-mv.XXXXXX") || return 0
  # The page xe_project has just read (bin/lib/mc/external-enqueue.sh): same path, same ETag entry.
  if declare -F prr_read >/dev/null 2>&1 && declare -F mc_xe_record >/dev/null 2>&1; then
    prr_read merge-conductor "$slug#open:100" "$t" mc_xe_record mc_xe_github mc_open_norm "$slug" || rc=$?
  else
    GH_REASON=backstop gh_rest GET "repos/$slug/pulls?state=open&per_page=100" > "$t" || rc=$?
  fi
  if [ "$rc" != 0 ] || ! jq -e 'type == "array"' "$t" >/dev/null 2>&1; then
    rm -f "$t"
    mc_log "$slug MERGE_VERDICT the open list was not read (rc $rc, HTTP ${GH_REST_STATUS:-000}); skipped this tick, not read as no PRs"
    return 0
  fi
  [ "$(jq length "$t")" -lt 100 ] || mc_log "$slug MERGE_VERDICT first page only (100 open PRs); a PR past it waits until the list shrinks"
  mapfile -t all < <(jq -r 'sort_by(.number)[] | select(.draft != true and .base.ref == "main" and ((.head.sha // "") | test("^[0-9a-f]{40}$")))
    | "\(.number) \(.head.sha)"' "$t" 2>/dev/null)
  rm -f "$t"
  for i in ${all[@]+"${all[@]}"}; do
    command -v mc_only_has >/dev/null 2>&1 && ! mc_only_has "$slug#${i%% *}" && continue
    rows+=("$i")
  done
  n=${#rows[@]}
  [ "$n" -gt 0 ] || return 0
  if [ "$n" -gt "$max" ]; then wait=$((n - max)); start=$(( $(mc_now) / 60 % n )); fi
  { [ "${ACTIONS:-0}" = 1 ] && [ "${KILL:-0}" != 1 ]; } || mode=dry
  for ((i = 0; i < n - wait; i++)); do
    read -r num head <<<"${rows[$(((start + i) % n))]}"
    out=$(vs_merge_sync "$slug" "$num" "$head" $mode </dev/null) || true
    IFS=$'\t' read -r st old new why <<<"$out"
    case "$st" in
      same) ;;
      posted) mc_log "$slug MERGE_VERDICT #$num ${head:0:8} $old -> $new: $why" ;;
      would)  mc_log "$slug MERGE_VERDICT WOULD #$num ${head:0:8} $old -> $new: $why" ;;
      failed) failed=$((failed + 1)); mc_log "$slug MERGE_VERDICT NOT posted #$num ${head:0:8} $old -> $new: $why" ;;
      *)      unread=$((unread + 1)) ;;
    esac
  done
  [ $((unread + failed + wait)) = 0 ] \
    || mc_log "$slug MERGE_VERDICT pass: $((n - wait)) of $n open PR(s) checked, $unread unread, $failed not posted, $wait wait (MC_MERGE_VERDICT_MAX=$max); the next tick tries again"
  return 0
}
