# shellcheck shell=bash
# gh-identity: app-token
# bin/merge-conductor.d/bh-9425-red-excuse.sh - A RED CAUSED BY MAIN OR BY A
# FLAKE IS NOT RED_TWICE (BH-9425). Sourced by bin/merge-conductor.sh (the
# BH-7453 fragment block); functions only, no side effect at source time
# except loading bin/lib/red-twice-cause.sh and bin/lib/mc/rerun-gate.sh.
#
# WHY. The red ladder re-runs a red head's failed jobs once, and a head that is
# red again on the same sha goes RED_TWICE: the resolver then pushes a fix
# round or rebuilds the ticket. When main itself failed the same workflow, or
# the failing tests are known flakes, that red says nothing about the PR, and
# the fix round has nothing to fix.
#
# THE RULE (pr_worker red block, actions mode, rung 2, not MC_RED_CONSEC; the
# call site is config/merge-conductor.d/1450-bh-9425-red-excuse.txt):
#   cause = rtc_mark(main_failed_same_job, 0, all_failing_tests_known_flake)
#     main_failed_same_job  a failed run of this head has the workflow name
#                           (rtc_norm) of the main-red flag: the live flag, or
#                           a `mainredseen <key> <head> <wf>` line an earlier
#                           red tick of THIS head wrote (mc_red_seen_main)
#     known flake           every failing test of every failed run of the
#                           head is in the flake gate set (flaky_all_known),
#                           as mc_flake_rerun reads them
#   real                    -> RED_TWICE, as before
#   main-red | flaky:
#     main red now          -> WAIT_CI, no rerun, no excuse spent
#     main green            -> each failed run asks BH-10008's gate
#                              (crg_check, hint `main-red:<workflow>` or
#                              `known-flake:<names>`). No run allowed and none
#                              waiting -> RED_TWICE. Else `redexcuse <key>
#                              <head> <epoch> <cause>` is written, then
#                              `gh run rerun <id> --failed` per allowed run on
#                              the repo's App token; WAIT_CI.
#   at most MC_RED_EXCUSE_MAX excused reruns per (PR, head); then RED_TWICE.
#   Inside MC_RED_RERUN_SETTLE_SECS of the last excused rerun: WAIT_CI, 0 reads.
#
# A decision for (head, excuse count) is final: `rednoexcuse <key> <head> <n>`
# is written with it, so a head parked RED_TWICE costs 0 reads on later ticks.
#
# THE VERBS
#   mc_red_seen_main <key> <head>         every red tick: record the main-red
#                                         flag's workflow for this head. 0 reads.
#   mc_red_excuse <slug> <key> <head>     rc 0 = held: MC_RED_HOLD is the WAIT_CI
#                                         reason and MC_RED_RUNG=1; rc 1 =
#                                         RED_TWICE stands, nothing set.
# Log lines: `<key> red twice on <h8>, cause <c>: re-ran <k> failed run(s),
# excused rerun <n> of <cap>`; `<key> RED_TWICE cause=<c> on <h8>[: <why>]`,
# once per (key, head, n).
# Doc: docs/RED-TWICE.md. Test: tests/red-excuse.bh-9425-test.sh

# shellcheck source=bin/lib/red-twice-cause.sh
[ -r "${MC_H:-${H:-}}/bin/lib/red-twice-cause.sh" ] && . "${MC_H:-${H:-}}/bin/lib/red-twice-cause.sh"
# shellcheck source=bin/lib/mc/rerun-gate.sh
command -v crg_check >/dev/null 2>&1 || { [ -r "${MC_H:-${H:-}}/bin/lib/mc/rerun-gate.sh" ] && . "${MC_H:-${H:-}}/bin/lib/mc/rerun-gate.sh"; }

# _mc_rex_max — the cap. Settings row lane.merge-conductor.mc_red_excuse_max
#   through lane_knob, else the env var, else the fallback 2 (the ticket's cap;
#   knob catalog/lanes.d/merge-conductor.knobs.d/MC_RED_EXCUSE_MAX.json).
#   Not a whole number in 0..5 = 2. 0 = off.
_mc_rex_max() {
  local v=""
  if command -v lane_knob >/dev/null 2>&1; then v=$(lane_knob merge-conductor MC_RED_EXCUSE_MAX "${P:-}" 2>/dev/null); fi
  [ -n "$v" ] || v="${MC_RED_EXCUSE_MAX:-}"
  case "$v" in [0-5]) ;; *) v=2 ;; esac
  printf '%s' "$v"
}

# _mc_rex_flag_wf — the rtc_norm workflow name in flags/$MAIN_RED, or nothing.
_mc_rex_flag_wf() {
  local root="${MC_H:-${H:-}}" wf
  [ -n "${MAIN_RED:-}" ] && [ -n "$root" ] || return 0
  wf=$(sed -n 's/^workflow=//p' "$root/flags/$MAIN_RED" 2>/dev/null | head -n 1)
  [ -n "$wf" ] && rtc_norm "$wf"
  return 0
}

mc_red_seen_main() {
  local key="$1" head="$2" wf
  [ -n "${MAIN_RED:-}" ] && command -v rtc_norm >/dev/null 2>&1 || return 0
  [ "$(_mc_rex_max)" -gt 0 ] || return 0
  wf=$(_mc_rex_flag_wf); [ -n "$wf" ] || return 0
  mc_attempt_has "mainredseen $key $head $wf" 2>/dev/null || mc_attempt_put "mainredseen $key $head $wf"
  return 0
}

# _mc_rex_hold <reason> — hold this tick: WAIT_CI with <reason>, rc 0.
_mc_rex_hold() { MC_RED_HOLD="$1"; MC_RED_RUNG=1; return 0; }

# _mc_rex_final <key> <head> <n> <line> — RED_TWICE stands for (head, n): log
#   <line> once and write the marker, rc 1.
_mc_rex_final() {
  mc_attempt_has "rednoexcuse $1 $2 $3" 2>/dev/null && return 1
  mc_attempt_put "rednoexcuse $1 $2 $3"
  mc_log "$4"
  return 1
}

mc_red_excuse() {
  local slug="$1" key="$2" head="$3" max n last at cause runs fwf id path name rsha nn
  local main=0 flk=0 names hint mwf="" gated="" waits=0 grc k=0 why=""
  command -v rtc_mark >/dev/null 2>&1 || return 1
  max=$(_mc_rex_max); [ "$max" -gt 0 ] || return 1
  n=$(mc_attempt_count redexcuse "$key" "$head"); case "$n" in ''|*[!0-9]*) n=0 ;; esac
  mc_attempt_has "rednoexcuse $key $head $n" 2>/dev/null && return 1
  if [ "$n" -gt 0 ]; then
    last=$(mc_attempt_tail redexcuse "$key" "$head" last)
    at="${last%% *}"; cause="${last#* }"; [ "$cause" != "$last" ] || cause="?"
    case "$at" in ''|*[!0-9]*) at=0 ;; esac
    if [ "$(( $(mc_now) - at ))" -lt "${MC_RED_RERUN_SETTLE_SECS:-300}" ]; then
      _mc_rex_hold "checks red twice, cause $cause: excused rerun $n of $max in flight"; return 0
    fi
    if [ "$n" -ge "$max" ]; then
      _mc_rex_final "$key" "$head" "$n" "$key RED_TWICE cause=$cause on ${head:0:8}: excused reruns spent ($n of $max)"; return 1
    fi
  fi
  # THIS red's cause. An empty read is the API, not the head: hold, spend nothing.
  runs=$(flaky_failed_runs "$slug" "$head" 2>/dev/null)
  runs=$(while IFS='|' read -r id path name rsha; do
           [ -n "$id" ] || continue
           [ -z "$rsha" ] || [ "$rsha" = "$head" ] || continue
           printf '%s|%s|%s|%s\n' "$id" "$path" "$name" "$rsha"
         done <<<"$runs")
  [ -n "$runs" ] || { _mc_rex_hold "checks red twice: failed runs unread, asked again next tick"; return 0; }
  fwf=$(_mc_rex_flag_wf)
  while IFS='|' read -r id path name rsha; do
    nn=$(rtc_norm "$name"); [ -n "$nn" ] || continue
    if [ "$nn" = "$fwf" ] || mc_attempt_has "mainredseen $key $head $nn" 2>/dev/null; then main=1; mwf="$name"; break; fi
  done <<<"$runs"
  if [ "$main" != 1 ] && command -v flaky_all_known >/dev/null 2>&1; then
    names=$(while IFS='|' read -r id path name rsha; do
              [ -n "$id" ] && flaky_run_tests "$slug" "$id"
            done <<<"$runs" | grep -av '^$' | sort -u)
    [ -n "$names" ] && flaky_all_known "$slug" <<<"$names" && flk=1
  fi
  cause=$(rtc_mark "$main" 0 "$flk")
  [ "$cause" = real ] && { _mc_rex_final "$key" "$head" "$n" "$key RED_TWICE cause=real on ${head:0:8}"; return 1; }
  if [ -n "${MAIN_RED:-}" ]; then
    _mc_rex_hold "checks red twice, cause $cause: main is red (flags/$MAIN_RED); one more rerun after main is green ($(( n + 1 )) of $max)"
    return 0
  fi
  # BH-3804: the PR must still be at this head, or nothing is written.
  if ! mc_head_still "$slug" "$key" "$head" rerun; then
    _mc_rex_hold "checks red twice, cause $cause: the live head was not ${head:0:8} or could not be read; nothing re-run this tick"
    return 0
  fi
  command -v mca_rerun_filter >/dev/null 2>&1 && runs=$(mca_rerun_filter "$slug" "$key" "$head" <<<"$runs")
  [ -n "$runs" ] || { _mc_rex_final "$key" "$head" "$n" "$key RED_TWICE cause=$cause on ${head:0:8}: no failed run holds a failed required check"; return 1; }
  # BH-10008: one rerun per (run, head) across every lane. The hint lets a
  # deterministic red be re-run once for this cause; `once`, `artifact` and
  # `other-head` still refuse. rc 2 (not yet due) spends nothing.
  if [ "$cause" = main-red ]; then hint="main-red:$mwf"
  else hint="known-flake:$(printf '%s' "$names" | tr '\n' ';')"; fi
  while IFS='|' read -r id path name rsha; do
    [ -n "$id" ] || continue
    grc=1; command -v crg_check >/dev/null 2>&1 && { crg_check "$slug" "$id" "$head" red-excuse "$hint"; grc=$?; }
    case "$grc" in
      0) gated="$gated$id"$'\n' ;;
      2) waits=1 ;;
      *) why="${CRG_WHY:-the re-run gate bin/lib/mc/rerun-gate.sh is not loaded}"
         mc_log "$key run $id on ${head:0:8} gets no excused rerun (BH-10008): $why" ;;
    esac
  done <<<"$runs"
  if [ -z "$gated" ] && [ "$waits" = 1 ]; then
    _mc_rex_hold "checks red twice, cause $cause: the excused rerun is not yet due (BH-10008); asked again next tick"
    return 0
  fi
  [ -n "$gated" ] || { _mc_rex_final "$key" "$head" "$n" "$key RED_TWICE cause=$cause on ${head:0:8}: no failed run may be re-run (BH-10008): $why"; return 1; }
  # Written BEFORE the dispatch: a rerun gh refused still spends the excuse,
  # so the cap holds and the row cannot loop.
  mc_attempt_put "redexcuse $key $head $(mc_now) $cause"
  mc_use_token "$slug"  # the rerun goes out on the App token of this repo, like every conductor write
  while read -r id; do
    [ -n "$id" ] || continue
    if gh run rerun "$id" --failed -R "$slug" >/dev/null 2>&1; then k=$((k+1))  # gh-guard-allow: CI rerun write verb, not a decision read (BH-784)
    else command -v crg_release >/dev/null 2>&1 && crg_release "$slug" "$id" "$head" red-excuse; fi
  done <<<"$gated"
  if [ "$k" -eq 0 ]; then
    mc_log "$key red twice on ${head:0:8}, cause $cause: no rerun could be dispatched; excused rerun $(( n + 1 )) of $max spent"
  else
    mc_log "$key red twice on ${head:0:8}, cause $cause: re-ran $k failed run(s), excused rerun $(( n + 1 )) of $max"
  fi
  _mc_rex_hold "checks red twice, cause $cause: excused rerun $(( n + 1 )) of $max"
  return 0
}
