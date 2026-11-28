# shellcheck shell=bash
# bin/blocked-resolver.d/bh-10008-rerun-gate.sh — BH-10008: the resolver's
# rung 1 asks the shared re-run gate (bin/lib/mc/rerun-gate.sh, crg_check)
# before it re-runs a failed CI run on a head with nothing to merge.
#
# PR #8979 run 42860361609 was re-run 31 times on one head by this rung, red
# every time on the fast always-lints step. A deterministic failure (lint,
# rules, ratchet, test, typecheck, build) cannot change on the same head.
#
# br_rerun_gate <owner/repo> <run-id> <head>
#   rc 0  send the re-run now (the gate took the once-claim).
#   rc 1  refused: a deterministic red, a run already re-run, another head, or
#         the gate is not on this box (fail closed). BR_RERUN_WHY keeps the
#         reason for the rung's record; one `say` line names it. br_rerun_ci
#         then answers rc 1 when nothing was sent, and the rung goes to the fix
#         round.
#   A run already re-run once that failed AGAIN on infra (CRG_STRANDED) also
#         sends one warn alert through bin/lane-alert.sh, keyed on the run.
#   rc 2  allowed, but not yet due (the delay and spread): nothing spent;
#         br_rerun_ci answers rc 2 and the same rung is tried next tick.
# shellcheck source=bin/lib/mc/rerun-gate.sh
br_rerun_gate() {
  local slug="$1" id="$2" head="$3" grc=1
  command -v crg_check >/dev/null 2>&1 || . "$H/bin/lib/mc/rerun-gate.sh" 2>/dev/null
  command -v crg_check >/dev/null 2>&1 && { crg_check "$slug" "$id" "$head" blocked-resolver; grc=$?; }
  case "$grc" in
    0) return 0 ;;
    2) BR_RERUN_WHY="run $id: not yet: $CRG_WHY"
       say "$slug: run $id on ${head:0:8}: re-run not yet (BH-10008): $CRG_WHY"
       return 2 ;;
  esac
  # STRANDED: re-run once already and red again on infra: nothing re-runs it.
  [ "${CRG_STRANDED:-0}" = 1 ] && [ -x "$H/bin/lane-alert.sh" ] && "$H/bin/lane-alert.sh" --severity warn --id "ci-rerun-stranded-${slug//\//-}-$id" blocked-resolver \
    "$slug: CI run $id on ${head:0:12} failed on infra again after its one re-run (BH-10008): $CRG_WHY. No lane re-runs it; re-run it by hand or push a new head." >/dev/null 2>&1 || true
  BR_RERUN_WHY="run $id: ${CRG_WHY:-the re-run gate bin/lib/mc/rerun-gate.sh is not loaded}"
  say "$slug: run $id on ${head:0:8} is not re-run (BH-10008): ${CRG_WHY:-the re-run gate is not loaded}"
  return 1
}

# br_rerun_one <owner/repo> <run-id> <head> — one run of br_rerun_ci (the
# driver's rung-1 loop calls it once per failing run; BH-10008 moved the per-run
# work here so the driver keeps one call line per run).
#   rc 0  the re-run was DISPATCHED (the API answered 2xx).
#   rc 1  skipped: br_rerun_gate refused the run, or the gate is not on this box.
#   rc 2  skipped, and the rung is retried next tick: the re-run is not yet due,
#         or GitHub refused the dispatch (the gate's claim is then given back).
br_rerun_one() {
  local slug="$1" id="$2" head="$3" grc=1
  if command -v br_rerun_gate >/dev/null 2>&1; then
    br_rerun_gate "$slug" "$id" "$head"
    grc=$?
  fi
  [ "$grc" = 0 ] || return "$grc"
  if gh_rest POST "repos/$slug/actions/runs/$id/rerun-failed-jobs" >/dev/null 2>&1; then
    return 0
  fi
  # BH-10008: the claim is given back, so the next tick may re-run this run.
  if command -v crg_release >/dev/null 2>&1; then
    crg_release "$slug" "$id" "$head" blocked-resolver
  fi
  say "$slug: could not re-run the failed jobs of run $id (HTTP $GH_REST_STATUS${GH_REST_REASON:+ $GH_REST_REASON})"
  return 2
}
