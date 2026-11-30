#!/bin/bash
# bin/lib/flow-agent/collect.d/pr.sh — flow_collect_pr <records-file>: adds
# the PR facts and the main-red facts to each record that has an open PR, in
# place (BH-9958, the PR area of the flow agent). Sourced by collect.sh, never
# run. No output at source time, `set -u` safe, no `exit`.
# owner: BH-9924.8 (#9958)
#
# THE READS, per pass:
#   G1 gh_rest GET repos/<repo>/pulls/<n>, one per open-PR record, in
#      sequence, at most fa_max_tickets (FLOW_AGENT_MAX_TICKETS) records. A
#      record past the cap, or a failed read, gets pr_facts:{unread:true}.
#   G2 only for a `dirty` PR: GET pulls/<n>/files?per_page=100 and GET
#      compare/<head sha>...<base ref>. The files both sides changed are
#      conflict_files (sorted, unique). A failed read of either gives
#      conflict_files:null (the arm's brief then says `files unknown`); a PR
#      with 100 or more files sets conflict_files_partial:true.
#   J1 mrs_verdict_get <repo> (decision, sha, at); rc 3 (no row) is decision
#      `none`. J2 GET /api/main-red: the live freeze row main-red-<o>-<r> gives
#      jobs (its job split on comma and space), sha, since, run_url. A failed
#      J1 or J2 sets main_red.unread. J1 and J2 run once per pass, and only
#      when one or more records have an open PR.
#   J3 mrs_pr_errors_get <repo> <file> <head shas...>: the failed job of each
#      head. A part-read sets pr_error_unread:true on every open-PR record.
# FIELDS (open-PR records only):
#   pr_facts: {number, sha, ref, base, url, state, mergeable_state,
#              conflict_files, conflict_files_partial, error:{job,error}|null, unread}
#   main_red: {decision, sha, at, jobs:[...], since, run_url, unread}
#   pr_error_unread: bool
# rc 1 ONLY when the records file cannot be read or written: a failed read is
# a per-record flag, so the two PR rules answer rc 2 for those records alone.
# Bounds: GitHub reads per pass = open-PR records (at most 50) + 2 per dirty
# PR; jobs reads per pass = 2 + ceil(heads/50).
# gh-rest: no-graphql
_FA_PR_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" 2>/dev/null && pwd)

flow_collect_pr() {
  local f="${1:-}" W max i=0 num repo out rc sha base ms repo1 name vt d s at heads
  [ -r "$f" ] && [ -w "$f" ] || return 1
  jq -e 'select(.open_pr != null)' "$f" >/dev/null 2>&1 || return 0
  if ! declare -F mrs_verdict_get >/dev/null 2>&1; then
    # shellcheck source=bin/lib/main-red-state.sh
    . "$_FA_PR_DIR/../../main-red-state.sh" 2>/dev/null
  fi
  W=$(mktemp -d "${TMPDIR:-/tmp}/fa-pr.XXXXXX") || return 1
  max=$(fa_max_tickets 2>/dev/null); [[ "$max" =~ ^[0-9]+$ ]] || max=50
  echo '{}' > "$W/facts.json"

  # G1 and G2: per open-PR record, in sequence (one GitHub token; the secondary
  # rate limit refuses concurrent requests).
  while IFS=$'\t' read -r num repo; do
    [[ "$num" =~ ^[0-9]+$ ]] || continue
    jq -e --arg n "$num" 'has($n)' "$W/facts.json" >/dev/null 2>&1 && continue
    i=$((i + 1))
    if [ "$i" -gt "$max" ]; then
      jq -c --arg n "$num" '.[$n] = {unread: true, capped: true}' "$W/facts.json" > "$W/f.tmp" && mv "$W/f.tmp" "$W/facts.json"
      continue
    fi
    out=""; rc=0; gh_rest_var out GET "repos/$repo/pulls/$num" 2>/dev/null || rc=$?
    if [ "$rc" != 0 ] || ! jq -e '(.head.sha | type) == "string"' <<<"$out" >/dev/null 2>&1; then
      jq -c --arg n "$num" '.[$n] = {unread: true}' "$W/facts.json" > "$W/f.tmp" && mv "$W/f.tmp" "$W/facts.json"
      continue
    fi
    printf '%s' "$out" > "$W/pull.json"
    ms=$(jq -r '.mergeable_state // ""' "$W/pull.json"); sha=$(jq -r '.head.sha' "$W/pull.json"); base=$(jq -r '.base.ref // ""' "$W/pull.json")
    echo null > "$W/files.json"; echo null > "$W/compare.json"
    if [ "$ms" = dirty ] && [ -n "$base" ]; then
      out=""; gh_rest_var out GET "repos/$repo/pulls/$num/files?per_page=100" 2>/dev/null \
        && jq -e 'type == "array"' <<<"$out" >/dev/null 2>&1 && printf '%s' "$out" > "$W/files.json"
      out=""; gh_rest_var out GET "repos/$repo/compare/$sha...$base" 2>/dev/null \
        && jq -e '(.files | type) == "array"' <<<"$out" >/dev/null 2>&1 && printf '%s' "$out" > "$W/compare.json"
    fi
    jq -c --arg n "$num" --slurpfile P "$W/pull.json" --slurpfile F "$W/files.json" --slurpfile C "$W/compare.json" '
        ($P[0]) as $p | ($F[0]) as $fs | ($C[0]) as $cs
        | .[$n] = {number: ($n | tonumber), sha: $p.head.sha, ref: ($p.head.ref // null), base: ($p.base.ref // null),
                   url: ($p.html_url // null), state: ($p.state // null), mergeable_state: ($p.mergeable_state // null),
                   conflict_files: (if $fs == null or $cs == null then null
                                    else ([$fs[] | .filename] as $a | [$cs.files[] | .filename] as $b
                                          | [$a[] | select(. as $x | $b | index($x))] | unique) end),
                   conflict_files_partial: (($fs | type) == "array" and ($fs | length) >= 100),
                   unread: false}' "$W/facts.json" > "$W/f.tmp" 2>/dev/null && mv "$W/f.tmp" "$W/facts.json"
  done < <(jq -r 'select(.open_pr != null) | [(.open_pr.number | tostring), (.repo // "")] | @tsv' "$f" 2>/dev/null)

  # J1 and J2: the main-red facts of the repo, once per pass.
  repo1=$(jq -r 'select(.open_pr != null) | .repo // empty' "$f" 2>/dev/null | head -1)
  echo '{"unread":false}' > "$W/mr.json"
  vt=""; rc=0; vt=$(mrs_verdict_get "$repo1" 2>/dev/null) || rc=$?
  case "$rc" in
    0) d=$(cut -f1 <<<"$vt"); s=$(cut -f3 <<<"$vt"); at=$(cut -f4 <<<"$vt")   # cut keeps an empty reason
       jq -c --arg d "$d" --arg s "$s" --arg a "$at" '. + {decision: $d, sha: $s, at: $a}' "$W/mr.json" > "$W/m.tmp" && mv "$W/m.tmp" "$W/mr.json" ;;
    3) jq -c '. + {decision: "none", sha: "", at: ""}' "$W/mr.json" > "$W/m.tmp" && mv "$W/m.tmp" "$W/mr.json" ;;
    *) jq -c '. + {unread: true}' "$W/mr.json" > "$W/m.tmp" && mv "$W/m.tmp" "$W/mr.json" ;;
  esac
  name="main-red-${repo1//\//-}"
  out=""; rc=0; out=$(_jobs_req GET /api/main-red 2>/dev/null) || rc=$?
  if [ "$rc" = 0 ] && jq -e '(.main_red | type) == "array"' <<<"$out" >/dev/null 2>&1 \
     && ! jq -e --arg n "$name" '.truncated == true and ([.main_red[] | select(.name == $n)] | length == 0)' <<<"$out" >/dev/null 2>&1; then
    jq -c --arg n "$name" --slurpfile M <(printf '%s' "$out") '
        ([$M[0].main_red[] | select(.name == $n)][0]) as $r
        | . + {jobs: (if $r == null then [] else [($r.job // "") | splits("[, ]+") | select(. != "")] end),
               since: ($r.since // null), run_url: ($r.run_url // null)}
        | (if $r != null and ($r.sha // "") != "" then .sha = $r.sha else . end)' "$W/mr.json" > "$W/m.tmp" && mv "$W/m.tmp" "$W/mr.json"
  else
    jq -c '. + {unread: true, jobs: [], since: null, run_url: null}' "$W/mr.json" > "$W/m.tmp" && mv "$W/m.tmp" "$W/mr.json"
  fi

  # J3: the failed job of each head read in G1.
  : > "$W/errors.tsv"; echo false > "$W/eu"
  mapfile -t heads < <(jq -r '.[] | select(.unread == false) | .sha' "$W/facts.json" 2>/dev/null)
  if [ "${#heads[@]}" -gt 0 ]; then
    mrs_pr_errors_get "$repo1" "$W/errors.tsv" "${heads[@]}" >/dev/null 2>&1 || echo true > "$W/eu"
  fi
  jq -Rn '[inputs | split("\t") | select(length >= 2) | {key: .[0], value: (if .[1] == "-" or .[1] == "" then null else {job: .[1], error: (.[2] // "")} end)}] | from_entries' \
    "$W/errors.tsv" > "$W/errors.json" 2>/dev/null || echo '{}' > "$W/errors.json"

  if jq -c --slurpfile F "$W/facts.json" --slurpfile E "$W/errors.json" --slurpfile M "$W/mr.json" --argjson eu "$(cat "$W/eu")" '
      if .open_pr == null then . else
        ($F[0][(.open_pr.number | tostring)] // {unread: true}) as $x
        | .pr_facts = (if $x.unread == true then {unread: true}
                       else $x + {error: ($E[0][$x.sha] // null)} end)
        | .main_red = ({decision: null, sha: null, at: null, jobs: [], since: null, run_url: null} + $M[0])
        | .pr_error_unread = $eu
      end' "$f" > "$W/out.jsonl" 2>/dev/null && cat "$W/out.jsonl" > "$f"; then
    rm -rf "$W"; return 0
  fi
  rm -rf "$W"
  return 1
}
