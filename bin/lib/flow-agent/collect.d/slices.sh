#!/bin/bash
# bin/lib/flow-agent/collect.d/slices.sh — flow_collect_slices <records-file>
# (BH-9924.7, #9957). Sourced by collect.sh, never run.
# owner: BH-9924.7 (#9957)
#
# For each distinct edge parent P of the records (at most
# FLOW_AGENT_MAX_TICKETS): the newest build record $H/builds/<p>-<PKEY>-*/
# whose RESULT starts `PR_MERGED ` and whose plan.md has a `SLICE: C<k> of #`
# line. slice_remainder_parse on that plan (the BH-5961 reader, exclusion
# headings BH-8329 included): ok:<m> is remaining m; none or bad:<why> (no
# SLICE line, every item excluded) is remaining 0. The open children of P:
# GitHub-issues `_issue_open_children` (`#a,#b` -> a list; a read that did not
# finish -> null); an in-app parent [] unless <record>/slice-remainder/filed
# exists (then the filed list).
# Each child record gets slice_parent:{key, n, record, pr_url, remaining,
# open_children}. No record dir for P: no field.
# shellcheck source=bin/lib/flow-agent/common.sh
[ -n "${_FA_COMMON_LOADED:-}" ] || . "$(dirname "${BASH_SOURCE[0]}")/../common.sh" 2>/dev/null
FA_SLICE_MAX_TICKETS_DEFAULT=50 # knob FLOW_AGENT_MAX_TICKETS (catalog/lanes.d/flow-agent.knobs.d/FLOW_AGENT_MAX_TICKETS.json)

flow_collect_slices() {
  local recs="${1:-}" root="${HARNESS:-${H:-}}" p repo kind max W n=0 b pk d rec res pr m kids oc tmp out
  [ -r "$recs" ] || return 1
  p=$(jq -r '.project // empty' "$recs" 2>/dev/null | head -1)
  repo=$(jq -r '.repo // empty' "$recs" 2>/dev/null | head -1)
  [ -n "$p" ] && [ -n "$root" ] || return 0
  max="${FLOW_AGENT_MAX_TICKETS:-}"; [[ "$max" =~ ^[0-9]+$ ]] || max=$FA_SLICE_MAX_TICKETS_DEFAULT
  kind=$(_fa_proj_kind "$p" 2>/dev/null) || kind=""
  W=$(mktemp -d "${TMPDIR:-/tmp}/fa-slice.XXXXXX") || return 1
  : > "$W/facts.jsonl"
  while IFS=$'\t' read -r b pk; do
    [ -n "$b" ] || continue
    n=$((n + 1)); [ "$n" -le "$max" ] || break
    rec=""
    while IFS= read -r d; do
      d="${d%/}"; [ -d "$d" ] || continue
      res=$(head -1 "$d/RESULT" 2>/dev/null)
      case "$res" in "PR_MERGED "*) ;; *) continue ;; esac
      grep -qE '^SLICE: C[0-9]+ of #' "$d/plan.md" 2>/dev/null || continue
      rec="$d"; break
    done < <(printf '%s\n' "$root/builds/$p-$pk-"*/ | LC_ALL=C sort -r)
    [ -n "$rec" ] || continue
    pr=$(awk '{print $2; exit}' "$rec/RESULT" 2>/dev/null)
    m=0
    if command -v slice_remainder_parse >/dev/null 2>&1; then
      out=$(slice_remainder_parse "$rec/plan.md" "$b" "$W/parse.json" "$pr" 2>/dev/null)
      case "$out" in ok:*) m="${out#ok:}"; [[ "$m" =~ ^[0-9]+$ ]] || m=0 ;; esac
    fi
    oc=null
    if [ "$kind" = github ]; then
      if kids=$(_issue_open_children "$repo" "$b" "$root" 2>/dev/null); then
        oc=$(jq -Rc 'split(",") | map(select(. != ""))' <<<"$kids")
      fi
    else
      oc='[]'
      [ -f "$rec/slice-remainder/filed" ] && oc=$(jq -Rsc 'split("\n") | map(select(. != ""))' "$rec/slice-remainder/filed")
    fi
    jq -nc --arg b "$b" --arg k "$pk" --arg r "$rec" --arg u "$pr" --argjson m "$m" --argjson oc "${oc:-null}" \
      '{parent: $b, key: $k, n: $b, record: $r, pr_url: $u, remaining: $m, open_children: $oc}' >> "$W/facts.jsonl"
  done < <(jq -rs '
      (map(select(.id != null) | {key: (.id | tostring), value: .key}) | from_entries) as $byid
      | [.[] | . as $c | (.edges // [])[] | (.parent | tostring) as $b
         | [$b, ($byid[$b] // (if ($b | test("^[0-9]+$")) and ($c.key | test("-[0-9]+$"))
                               then ($c.key | sub("-[0-9]+$"; "")) + "-" + $b else $b end))]]
      | unique_by(.[0])[] | @tsv' "$recs" 2>/dev/null)
  tmp="$W/out.jsonl"
  if jq -c --slurpfile F "$W/facts.jsonl" '
      ($F | map({key: .parent, value: (del(.parent))}) | from_entries) as $f
      | ([(.edges // [])[] | (.parent | tostring) as $b | $f[$b] | select(. != null)][0]) as $s
      | if $s != null then .slice_parent = $s else . end' "$recs" > "$tmp" 2>/dev/null && mv -f "$tmp" "$recs"; then
    rm -rf "$W"; return 0
  fi
  rm -rf "$W"
  return 1
}
