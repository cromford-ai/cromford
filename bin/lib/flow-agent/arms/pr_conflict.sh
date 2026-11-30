#!/bin/bash
# bin/lib/flow-agent/arms/pr_conflict.sh — flow_arm_pr_conflict <record-file>:
# rc 0 done, 1 failed, 3 refused; stdout is the detail (BH-9958). Sourced by
# act.sh after its claim.
# owner: BH-9924.8 (#9958)
#   1 re-read GET repos/<repo>/pulls/<n>: not open, a new head sha, or a
#     mergeable_state that is not `dirty` is refused state-moved; a failed
#     read is refused reread-unread.
#   2 the open round on this head: GET /api/fix-rounds?project=<p>&status=
#     queued, then claimed (at most 500 rows each). A row whose cap_key holds
#     -<pr>-<head12> (the flow, Tackler and dequeue-watch key shapes) is done
#     `marker-found <cap_key>`. A truncated or failed read is refused
#     rounds-unread.
#   3 the box: bin/box-for.sh <p>. Empty, `local` or the hub is refused no-box.
#   4 pr_attempt_put <repo> <pr> fixround <head> (BH-10236: the round is
#     counted before it goes out). A refusal is failed attempt-row-not-written.
#   5 fix_round_enqueue <p> flow-<pr>-<head12>-pr_conflict <box> 0 <record>
#     with record_in {flow:{decision_key, pr, head, code, brief}}, brief
#     `merge conflict in <files>` (conflict_files joined with `, `, cut to
#     flow_agent.evidence_max_chars; null is `files unknown`). A duplicate
#     answer is done `marker-found duplicate`; a new job is done `queued <id>`;
#     a failure is failed fix-round-enqueue-failed.
# gh-rest: no-graphql
_FA_ARM_PRC_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" 2>/dev/null && pwd)
FA_EVIDENCE_MAX_DEFAULT=2000  # settings row flow_agent.evidence_max_chars

flow_arm_pr_conflict() {
  local rec="${1:-}" root="${HARNESS:-${H:-}}" p k ep repo n sha h12 out rc st s ck box files max brief dk body
  if ! declare -F fix_round_enqueue >/dev/null 2>&1; then
    # shellcheck source=bin/lib/fix-round-queue.sh
    . "$_FA_ARM_PRC_DIR/../../fix-round-queue.sh" 2>/dev/null
  fi
  p=$(jq -r '.project // empty' "$rec" 2>/dev/null); k=$(jq -r '.key // empty' "$rec" 2>/dev/null)
  ep=$(jq -r '.episode // empty' "$rec" 2>/dev/null); repo=$(jq -r '.repo // empty' "$rec" 2>/dev/null)
  n=$(jq -r '.pr_facts.number // .open_pr.number // empty' "$rec" 2>/dev/null)
  sha=$(jq -r '.pr_facts.sha // empty' "$rec" 2>/dev/null)
  [ -n "$p" ] && [ -n "$repo" ] && [[ "$n" =~ ^[0-9]+$ ]] && [ -n "$sha" ] || { echo state-moved; return 3; }
  h12="${sha:0:12}"

  # 1 the re-read.
  out=""; gh_rest_var out GET "repos/$repo/pulls/$n" 2>/dev/null || { echo reread-unread; return 3; }
  st=$(jq -r '"\(.state)|\(.head.sha)|\(.mergeable_state)"' <<<"$out" 2>/dev/null) || { echo reread-unread; return 3; }
  [ "$st" = "open|$sha|dirty" ] || { echo state-moved; return 3; }

  # 2 an open round on this head (any lane's).
  for s in queued claimed; do
    out=$(_jobs_req GET "/api/fix-rounds?project=$(jq -rn --arg v "$p" '$v|@uri')&status=$s&limit=500" 2>/dev/null) || { echo rounds-unread; return 3; }
    jq -e '(.fix_round_jobs | type) == "array" and .truncated != true' <<<"$out" >/dev/null 2>&1 || { echo rounds-unread; return 3; }
    ck=$(jq -r --arg m "-$n-$h12" '[.fix_round_jobs[] | select(.cap_key | contains($m))][0] | if . == null then empty else "\(.id)\t\(.cap_key)" end' <<<"$out" 2>/dev/null)
    if [ -n "$ck" ]; then
      FLOW_ARM_AFTER="round:${ck%%$'\t'*}"; echo "marker-found ${ck#*$'\t'}"; return 0
    fi
  done

  # 3 the box that runs the round.
  box=$("$root/bin/box-for.sh" "$p" 2>/dev/null)
  if [ -z "$box" ] || [ "$box" = local ] || { declare -F is_hub_box >/dev/null 2>&1 && is_hub_box "$box"; }; then
    echo no-box; return 3
  fi

  # 4 count the round before it goes out.
  if declare -F pr_attempt_put >/dev/null 2>&1 && ! pr_attempt_put "$repo" "$n" fixround "$sha" >/dev/null 2>&1; then
    echo attempt-row-not-written; return 1
  fi

  # 5 the round.
  max=$(fa_knob flow_agent.evidence_max_chars "$FA_EVIDENCE_MAX_DEFAULT" 2>/dev/null); [[ "$max" =~ ^[1-9][0-9]*$ ]] || max=$FA_EVIDENCE_MAX_DEFAULT
  files=$(jq -r 'if (.pr_facts.conflict_files | type) == "array" and (.pr_facts.conflict_files | length) > 0
                 then .pr_facts.conflict_files | join(", ") else "files unknown" end' "$rec" 2>/dev/null)
  brief="merge conflict in ${files:-files unknown}"; brief="${brief:0:$max}"
  dk=$(fa_decision_key "$p" "$k" pr_conflict "$ep")
  body=$(jq -nc --arg dk "$dk" --argjson pr "$n" --arg h "$sha" --arg b "$brief" \
    '{flow: {decision_key: $dk, pr: $pr, head: $h, code: "pr_conflict", brief: $b}}') || { echo fix-round-enqueue-failed; return 1; }
  if out=$(fix_round_enqueue "$p" "flow-$n-$h12-pr_conflict" "$box" 0 "$body" \
             "$p" "flow-$n-$h12" flow-agent "$(jq -r '.pr_facts.url // "-"' "$rec")" - "${k:--}" 2>/dev/null); then
    if jq -e '.duplicate == true' <<<"$out" >/dev/null 2>&1; then echo "marker-found duplicate"; return 0; fi
    rc=$(jq -r '.id // "-"' <<<"$out" 2>/dev/null)
    FLOW_ARM_AFTER="round:$rc"; echo "queued $rc"; return 0
  fi
  echo fix-round-enqueue-failed; return 1
}
