#!/bin/bash
# bin/lib/mc-prequeue.d/impact-ledger.sh — THE HUB ASKS THE PRE-QUEUE GATE TO
# READ THE SUITE LEDGER INSTEAD OF RUNNING THE IMPACT SELECTION (BH-9178).
# Sourced by bin/lib/mc-prequeue.sh's hook loop, never executed; no side
# effect at source time.
#
# pq_impact_args prints `-f impact=ledger`, or nothing. It prints it when the
# knob MC_PREQUEUE_IMPACT_LEDGER is not 0 AND MC_H carries
# bin/prequeue-ledger.sh, so a hub that has not synced the script keeps
# today's argv. The workflow then runs bin/prequeue-ledger.sh after the
# invariants and runs no impact suite. 0 = the gate runs the suites, as before
# BH-9178. pq_dispatch (empty suites only) and pq_group_flush word-split the
# output into the gh argv.
#
# BH-11284: with MC_PREQUEUE_IMPACTED_TESTS not 0 (default 1) and a hub script
# that knows --run-cap, the word is `ledger-run-<cap>-<budget_s>` instead
# (MC_PREQUEUE_IMPACTED_TESTS_CAP, default 12; MC_PREQUEUE_IMPACTED_TESTS_BUDGET_S,
# default 480). The workflow then also runs main's CI lint list
# (catalog/prequeue-ci-lints.txt) and, when the ledger leaves at most <cap>
# suites unverified, runs them, inside <budget_s>, on the merged tree. More
# than <cap>: today's rule (left to the batch). Knob 0: `ledger`, today's argv.
pq_impact_args() {
  local v w=ledger r cap bud
  [ -n "${MC_H:-}" ] && [ -r "$MC_H/bin/prequeue-ledger.sh" ] || return 0
  # Row lane.merge-conductor[.<project>].mc_prequeue_impact_ledger; 1 is the
  # code fallback when no row or registry answers.
  v=$(pq_knob MC_PREQUEUE_IMPACT_LEDGER)
  [ "${v:-1}" = 0 ] && return 0
  # Row lane.merge-conductor[.<project>].mc_prequeue_impacted_tests; unset reads
  # "" (not in PQ_KNOB_DEFAULTS, the shared list), which is not 0, so on.
  r=$(pq_knob MC_PREQUEUE_IMPACTED_TESTS)
  if [ "$r" != 0 ] && grep -q -e '--run-cap' "$MC_H/bin/prequeue-ledger.sh" 2>/dev/null; then
    # fallback 12: row lane.merge-conductor[.<project>].mc_prequeue_impacted_tests_cap
    cap=$(pq_knob MC_PREQUEUE_IMPACTED_TESTS_CAP); [ -n "$cap" ] || cap=12
    # fallback 480: row lane.merge-conductor[.<project>].mc_prequeue_impacted_tests_budget_s
    bud=$(pq_knob MC_PREQUEUE_IMPACTED_TESTS_BUDGET_S); [ -n "$bud" ] || bud=480
    # The workflow takes 1-3 and 1-5 digits: a value outside is clamped, never sent.
    [ "$cap" -gt 999 ] && cap=999
    [ "$bud" -gt 99999 ] && bud=99999
    [ "$cap" -gt 0 ] && [ "$bud" -gt 0 ] && w="ledger-run-$cap-$bud"
  fi
  printf '%s %s\n' -f "impact=$w"
  return 0
}
