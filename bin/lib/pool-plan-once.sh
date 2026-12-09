#!/bin/bash
# bin/lib/pool-plan-once.sh — BH-11603 (item 4 of BH-11583): no second PLAN.
#
# ppo_plan_kept <harness> <project> <key> -> rc 0 when the hub must offer the
# key as kind `execute` (it adopts the plan it already has) and never as kind
# `plan`. One reason line on stdout either way.
#
# The fact is the key's newest hub build dir that has a RESULT:
#   $harness/builds/pool-<project>-<key>-<12 digits> (dirs with no RESULT are
#   rounds in flight and are skipped). It holds when that RESULT line 1 is
#   `CAPPED stage=<s>` with <s> not `plan`, and its brief.md (written by the
#   capping machine, bin/lib/pool-stage.sh ps_cap_fire / ps_gate_handoff) says
#   `- plan published for the next machine: yes` and
#   `- step commits on the branch: <n>` with n >= 1. Any other answer (another
#   RESULT, no brief, no step line, `unknown`, 0) is rc 1: today's kind.
#
# The thread exception ("unless the ticket thread has a newer comment than the
# plan") stays with the machine: the preplan adopt check discards a plan older
# than an uncited comment, and that build plans in place. The hub reads no
# thread here.
#
# Read-only: no state file, no counter, no network. The root is the caller's
# argument; an empty root is refused (rc 1), never a path built from it.
# shellcheck shell=bash

ppo_plan_kept() {
  local h="${1:-}" p="${2:-}" k="${3:-}" d rest l st n i
  local -a dirs=()
  if [ -z "$h" ] || [ -z "$p" ] || [ -z "$k" ]; then
    echo "plan kept: no (no harness root, project or key)"; return 1
  fi
  for d in "$h/builds/pool-$p-$k-"[0-9]*; do
    [ -d "$d" ] || continue
    rest="${d##*/}"; rest="${rest#"pool-$p-$k-"}"
    [[ "$rest" =~ ^[0-9]{12}$ ]] || continue
    dirs+=("$d")
  done
  # The glob is sorted; a 12-digit stamp sorts in time order: newest last.
  for (( i = ${#dirs[@]} - 1; i >= 0; i-- )); do
    d="${dirs[$i]}"
    [ -f "$d/RESULT" ] || continue
    l=$(head -1 "$d/RESULT" 2>/dev/null)
    case "$l" in
      "CAPPED stage="*) st="${l#CAPPED stage=}"; st="${st%% *}" ;;
      *) echo "plan kept: no (newest result in ${d##*/} is '${l:0:60}')"; return 1 ;;
    esac
    if [ -z "$st" ] || [ "$st" = plan ]; then
      echo "plan kept: no (${d##*/} capped at stage '${st:-?}')"; return 1
    fi
    if ! grep -qx -- '- plan published for the next machine: yes' "$d/brief.md" 2>/dev/null; then
      echo "plan kept: no (${d##*/}: no published plan in brief.md)"; return 1
    fi
    n=$(sed -n 's/^- step commits on the branch: \([0-9][0-9]*\)$/\1/p' "$d/brief.md" 2>/dev/null | head -1)
    if [ -z "$n" ] || [ "$n" -lt 1 ] 2>/dev/null; then
      echo "plan kept: no (${d##*/}: step commits '${n:-none}')"; return 1
    fi
    echo "plan kept: $d steps=$n"
    return 0
  done
  echo "plan kept: no (no hub build dir with a RESULT for $k)"
  return 1
}
