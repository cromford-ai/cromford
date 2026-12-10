#!/bin/bash
# bin/lib/wake-class-stack.sh — BH-1034 wake class `stack` (BH-9723, Part B of
# BH-9582): a stacked overlap build follows its blocker when the blocker closes.
#
# ON BY DEFAULT. wc_stack_default_on answers 0, so bin/wake-loop.sh arms this
# class with no `wake-lanes-stack` flag. flags/wake-lanes-off still beats it.
# The kill row is build_stack.enabled = 0 (seeded 1), with STACKED_BUILDS=0 and
# flags/stacked-builds-off (bin/lib/build-stack.sh bs_on), read at dispatch:
# off costs 0 GitHub calls.
#
# WHAT IT DOES. A `pr` wake with event pull_request.closed names a PR that may
# have build_stacks rows `stacked` on it. bs_on_closed reads those rows (no row:
# 0 GitHub calls), reads the PR once for `merged` and its base, and then:
#   merged    retargets each open child PR to the base through the REST PATCH
#             (mc_retarget_base); the row moves to retargeted only after the
#             PATCH returns 0; a refused PATCH is one ALERTS line, row kept.
#             The class starts no rebase: the moved child is an ordinary PR on
#             the base for the merge conductor's next tick, the same state
#             GitHub's own auto-retarget leaves.
#   train     a member PR that bin/batch-resolve.sh closed after its train
#             landed is treated as merged (_bs_train_landed: hub files only).
#   unmerged  closes each child PR with one comment (mc_close_for_rebuild,
#             which keeps a PR whose ticket is on HOLD); the row moves to
#             replanned and the ticket, still open, builds fresh on main.
# Every other event is ignored here.
#
# THE SWEEP. On a drain that holds any `pr` row, at most
# build_stack.recheck_per_drain (settings row, 0-50, fallback 5) due `held`
# rows go through bs_recheck. That is the re-check for a pool project, whose
# queue row the BH-8880 stop holds so that bin/plan-after.sh never runs.
#
# WHO. The hub only: it claims every repo's pr rows for the merge conductor,
# so one box acts on each close.
#
# SOURCE-TIME RULE. wake-loop.sh sources this file BEFORE it defines say(), so
# nothing here runs at source time except the accumulators below.
# shellcheck shell=bash

# "<lowercased owner/repo>#<n>" entries, space separated, deduped per drain.
WC_STACK_PRS=""
# 1 when this drain held any `pr` row: the held-due sweep runs.
WC_STACK_SWEEP=0

# wc_stack_default_on — rc 0: arm this class with no class flag (BH-9582).
wc_stack_default_on() { return 0; }

_wc_stack_say() { declare -F say >/dev/null 2>&1 && say "stack: $1"; return 0; }

# wc_stack_row <project> <kind> <key> <event> <repo> <id>
wc_stack_row() {
  local kind="${2:-}" key="${3:-}" event="${4:-}" repo="${5:-}" e
  [ "$kind" = pr ] || return 0
  [ "${IS_HUB:-0}" = 1 ] || return 0
  WC_STACK_SWEEP=1
  case "$event" in
    pull_request.closed) ;;
    *) return 0 ;;
  esac
  [[ $key =~ ^[1-9][0-9]{0,8}$ ]] && [[ $repo =~ ^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$ ]] || return 0
  e="$(printf '%s' "$repo" | tr 'A-Z' 'a-z')#$key"
  case " $WC_STACK_PRS " in
    *" $e "*) ;;
    *) WC_STACK_PRS="${WC_STACK_PRS:+$WC_STACK_PRS }$e" ;;
  esac
  return 0
}

# wc_stack_dispatch — once per non-empty drain. Always rc 0, and the
# accumulators are reset on every return.
wc_stack_dispatch() {
  local q="$WC_STACK_PRS" sweep="$WC_STACK_SWEEP" e line cap rows done_n=0 repo key
  WC_STACK_PRS=""; WC_STACK_SWEEP=0
  [ "${IS_HUB:-0}" = 1 ] || return 0
  [ -n "$q" ] || [ "$sweep" = 1 ] || return 0
  if ! declare -F bs_on_closed >/dev/null 2>&1; then
    # shellcheck source=bin/lib/build-stack.sh
    . "$(dirname "${BASH_SOURCE[0]}")/build-stack.sh" 2>/dev/null || true
  fi
  declare -F bs_on_closed >/dev/null 2>&1 || { _wc_stack_say "bin/lib/build-stack.sh missing; stacked children are not followed"; return 0; }
  bs_on - || { _wc_stack_say "off (build_stack.enabled=0 or stacked builds switched off)"; return 0; }
  for e in $q; do
    while IFS= read -r line; do
      [ -n "$line" ] && _wc_stack_say "$line"
    done < <(bs_on_closed "${e%#*}" "${e##*#}" 2>/dev/null || true)
  done
  [ "$sweep" = 1 ] || return 0
  # Settings row build_stack.recheck_per_drain (0-50, fallback 5).
  cap=$(_bs_int build_stack.recheck_per_drain 5 0 50)
  [ "$cap" -gt 0 ] || return 0
  rows=$(_bs_jc build-stacks-held-due "$(_bs_iso "$(bs_now)")") || { _wc_stack_say "the due held rows could not be read"; return 0; }
  while IFS=$'\t' read -r repo key _; do
    [ -n "$key" ] || continue
    [ "$done_n" -ge "$cap" ] && break
    done_n=$((done_n + 1))
    if bs_recheck - "$repo" "$key" 2>/dev/null; then
      _wc_stack_say "$repo $key: held row re-checked — now stacked; the build adopts it when its hold releases"
    fi
  done <<<"$rows"
  return 0
}
