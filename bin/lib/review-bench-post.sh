# owner: BH-10210.5
# shellcheck shell=bash
# bin/lib/review-bench-post.sh — the review-bench results POST (BH-10224, BH-10210.5).
#
# rb_post_results <state-file> records the last run of the state file on the
# jobs worker: one row per score, i.e. per (model, runner, lane), through
# `_jobs_req POST /api/review-bench/results` (worker/jobs/src/routes/review-bench.js).
# bin/review-bench.sh calls it only after a real run (never on --dry-run or
# --list) and its rc becomes the script's rc. Sourced; functions only.
#
# - complete = 0 when the caller's CASES array is non-empty (a --case run),
#   else 1. The model-routes bench gate counts only complete=1 rows.
# - The client is "$HARNESS/bin/jobs-client.sh" only (the deployed tree). No
#   client, no JOBS_URL or no HARNESS_SECRET: one "not configured" line, rc 0.
# - One POST per chunk of REVIEW_BENCH_POST_ROWS rows (knob in
#   catalog/lanes.d/review-bench.knobs.d/, fallback 20 = the worker's settings row
#   review_bench.results.post_rows_max default). A re-post is a no-op on the
#   worker (ON CONFLICT DO NOTHING on run_id, model, runner, lane).
# - Any answer but 2xx: one "not recorded (HTTP <code>)" line, rc 5.
# The client is sourced in a subshell: it can exit, and it must not change the
# caller's environment.

# rb_post_results <state-file>
rb_post_results() {
  local sf="${1:-}" complete=1
  [ -n "${CASES+x}" ] && [ "${#CASES[@]}" -gt 0 ] && complete=0
  (
    h="${HARNESS:-${H:-}}"
    nc() { echo "review-bench: result not recorded on the jobs worker (not configured)"; exit 0; }
    [ -n "$h" ] && [ -r "$h/bin/jobs-client.sh" ] || nc
    # shellcheck source=/dev/null
    . "$h/bin/jobs-client.sh" >/dev/null 2>&1 || nc
    declare -F _jobs_req >/dev/null && [ -n "${JOBS_URL:-}" ] && [ -n "${HARNESS_SECRET:-}" ] || nc

    rows=$(jq -c --argjson complete "$complete" --arg host "$(hostname 2>/dev/null)" '
      .runs[-1] as $r
      | ($r.run_id | capture("^(?<d>[0-9]{4})(?<m>[0-9]{2})(?<D>[0-9]{2})T(?<H>[0-9]{2})(?<M>[0-9]{2})(?<S>[0-9]{2})Z")
         | "\(.d)-\(.m)-\(.D)T\(.H):\(.M):\(.S)Z") as $at
      | [$r.scores[] | {run_id: $r.run_id, model, runner, lane, complete: $complete,
          cases, defect_cases, clean_cases, null_cells, recall, false_block_rate, precision, f1,
          usd_per_review, s_per_review, timeouts, host: ($host | if . == "" then null else .[0:128] end),
          run_at: $at}]' "$sf" 2>/dev/null) \
      || { echo "review-bench: result not recorded on the jobs worker (state file $sf has no readable run)" >&2; exit 5; }
    n=$(jq 'length' <<<"$rows")
    [ "$n" -gt 0 ] || { echo "review-bench: recorded 0 result row(s) on the jobs worker"; exit 0; }

    chunk="${REVIEW_BENCH_POST_ROWS:-20}"
    case "$chunk" in ''|*[!0-9]*|0) chunk=20 ;; esac
    i=0
    while [ "$i" -lt "$n" ]; do
      body=$(jq -c --argjson i "$i" --argjson c "$chunk" '{rows: .[$i:$i+$c]}' <<<"$rows")
      JOBS_HTTP=""
      _jobs_req POST /api/review-bench/results "$body" >/dev/null 2>&1
      case "${JOBS_HTTP:-}" in
        2??) ;;
        *) echo "review-bench: result not recorded on the jobs worker (HTTP ${JOBS_HTTP:-none})"; exit 5 ;;
      esac
      i=$((i + chunk))
    done
    echo "review-bench: recorded $n result row(s) on the jobs worker"
  )
}
