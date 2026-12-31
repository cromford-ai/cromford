#!/bin/bash
# bin/lib/mc-deferred-wake.sh — ring the conductor for a PR that a Fly worker
# returned to the hub (BH-11942). Sourced by bin/merge-conductor-wake.sh, never
# executed.
#
# WHY. A `merge-conductor-pr` machine that cannot finish a PR ends its row with
# `PROF mc-pr state=<S> reason=<r> deferred=<word>` and nothing told the hub:
# it read that row on its next tick of the PR, up to 1 hour later. Each minute
# this pass reads the rows that finished since its cursor and starts one keyed
# tick (kw_conductor) for each one that deferred work. On that tick
# mc_fly_enqueue answers `machine-deferred` and the hub works the PR itself.
#
# THE CURSOR is the wake_cursors row of box `merge-conductor-deferred`: epoch
# SECONDS of finished_at, not a wake id. It is far above every wake id, so the
# stale-cursor check reads lag 0 and POST /api/wakes/prune (it deletes cursors
# below the oldest wake id) never removes it. The PUT comes BEFORE the rings,
# so a row never rings twice. A failed PUT rings nothing and the next tick
# reads the same rows. A lane killed between the two loses that ring, and the
# full tick owns the PR.
#
# WHICH ROWS. Any `deferred=` word but `-`, `hold` too (BH-9202: a READY PR the
# machine left to the hub), whatever the rc. The head must still be the head of
# that open PR (wck_sha_prs). An unreadable head rings: a spare keyed tick costs
# one hub run, a lost one up to an hour.
#
# Names of the lane used here: TMP, USED, BUDGET, MAX_AGE,
# TICK_REASON, and the functions say, knob, line, launch, carry.
#
# gh-rest: no-graphql
#
# No side effect at source time, no `exit`, no root default (D43).

MDW_BOX=merge-conductor-deferred
MDW_HEAD_READS=0

# mdw_word <prof_line> — print the deferred word(s), rc 0; rc 1 when the line is
# not a `PROF mc-pr` line or defers nothing.
mdw_word() {
  local re='(^| )PROF mc-pr (.* )?deferred=([A-Za-z0-9,._:-]+)( |$)'
  [[ "${1:-}" =~ $re ]] && [ "${BASH_REMATCH[3]}" != - ] || return 1
  printf '%s' "${BASH_REMATCH[3]}"
}

# mdw_key <run key> — `<project> TAB <pr> TAB <head12>` of a mc_fly_run_key
# (`<project>.<pr>.<head12>`), split from the right: a project name can hold a
# dot. rc 1 when it is not one.
mdw_key() {
  [[ "${1:-}" =~ ^([A-Za-z0-9_-][A-Za-z0-9._-]*)\.([0-9]+)\.([0-9a-f]{12})$ ]] || return 1
  printf '%s\t%s\t%s' "${BASH_REMATCH[1]}" "${BASH_REMATCH[2]}" "${BASH_REMATCH[3]}"
}

# mdw_head_ok <slug> <pr> <head12> — rc 0 the PR is open at that head, 1 it is
# not, 2 unreadable.
mdw_head_ok() {
  local lslug="${1,,}" got rc=0
  command -v wck_sha_prs >/dev/null 2>&1 || return 2
  got=$(wck_sha_prs "$lslug" "$3" </dev/null) || rc=$?
  case "$rc" in
    0) grep -qxF "$lslug#$2" <<<"$got" ;;
    1) return 1 ;;
    *) return 2 ;;
  esac
}

# mdw_ring <slug> <pr> <head12> <event> <at> <wake> — the head check, then the
# lane's launch. rc 0 done (started, skipped or carried), rc 1 the budget is
# spent: nothing was written and the caller carries it. A tick reads at most
# BUDGET heads, so a run of old heads is bounded too.
mdw_ring() {
  local slug="$1" n="$2" head="$3" ev="$4" at="$5" w="$6" rc=0
  if ! grep -qxF "$slug#$n" "$TMP/started"; then
    [ "$USED" -lt "$BUDGET" ] && [ "$MDW_HEAD_READS" -lt "$BUDGET" ] || return 1
    MDW_HEAD_READS=$((MDW_HEAD_READS+1))
    mdw_head_ok "$slug" "$n" "$head" || rc=$?
    if [ "$rc" = 1 ]; then line "$n" "$ev" "$at" "$slug" "$w" skip head-moved; return 0; fi
    [ "$rc" = 0 ] || TICK_REASON=head-unread
  fi
  rc=0; launch "$slug" "$n" "$ev" "$at" "$w" || rc=$?
  TICK_REASON=started
  return "$rc"
}

# mdw_read <cursor|""> <file> — the finished rows since the cursor. rc 1 when
# the answer is not usable.
mdw_read() {
  local rows settle
  rows=$(knob MC_WAKE_DEFERRED_ROWS 100)
  settle=$(knob MC_WAKE_DEFERRED_SETTLE_S 5)
  _jobs_req GET "/api/lane-runs/finished?lane=merge-conductor-pr&settle_s=$settle&window_s=$MAX_AGE&limit=$rows${1:+&since=$1}" > "$2" || return 1
  jq -e '(.rows | type) == "array" and (.cursor | type) == "number" and .cursor >= 0 and .cursor == (.cursor | floor)' \
    "$2" >/dev/null 2>&1 || return 1
  if jq -e '.clamped == true' "$2" >/dev/null 2>&1; then
    say "deferred: the cursor was older than ${MAX_AGE}s — rows that finished before that are left to the full tick"
  fi
  if jq -e '.overflow == true' "$2" >/dev/null 2>&1; then
    say "deferred: more than $rows rows finished in one second — the rest are left to the full tick"
  elif jq -e '.truncated == true' "$2" >/dev/null 2>&1; then
    say "deferred: read cut at $rows rows — the rest come on the next tick"
  fi
}

# mdw_pass — one pass: cursor, rows, cursor PUT, rings. Always rc 0. The rows
# are parsed before the PUT, so a row is never passed unread.
mdw_pass() {
  local cur new id key prof at word parts p n head slug ev
  cur=$(wake_cursor_get "$MDW_BOX") || { say "deferred: cursor unreadable — nothing rung"; return 0; }
  mdw_read "$cur" "$TMP/finished.json" || { say "deferred: finished rows unreadable — nothing rung, the cursor stays"; return 0; }
  jq -r '.rows[] | [(.id | tostring), (.project // "-"), (.finished_at // "-"), (.prof_line // "-")]
    | map(gsub("[\t\r\n]"; " ") | if . == "" then "-" else . end) | join("\t")' "$TMP/finished.json" > "$TMP/finished.tsv" 2>/dev/null \
    || { say "deferred: finished rows unreadable — nothing rung, the cursor stays"; return 0; }
  new=$(jq -r '.cursor' "$TMP/finished.json")
  if [ "$new" != "$cur" ] && ! wake_cursor_put "$MDW_BOX" "$new"; then
    say "deferred: cursor PUT $new failed — nothing rung, the next tick reads the same rows"; return 0
  fi
  [ -n "$cur" ] || { say "deferred: first tick — cursor planted at $new, nothing rung"; return 0; }
  while IFS=$'\t' read -r id key at prof; do
    word=$(mdw_word "$prof") || continue
    if ! parts=$(mdw_key "$key"); then line - "fly-deferred deferred=$word" "$at" "$key" "run$id" skip no-key; continue; fi
    IFS=$'\t' read -r p n head <<<"$parts"
    ev="fly-deferred head=$head deferred=$word"
    slug=$(awk -F'\t' -v p="$p" '$1 == p { print $2; exit }' "$TMP/projects.tsv")
    if [ -z "$slug" ]; then line "$n" "$ev" "$at" "$p" "run$id" skip unowned-repo; continue; fi
    mdw_ring "$slug" "$n" "$head" "$ev" "$at" "run$id" && continue
    carry "$slug#$n" "$ev" "$at" "run$id"; line "$n" "$ev" "$at" "$slug" "run$id" carry budget
  done < "$TMP/finished.tsv"
  return 0
}
