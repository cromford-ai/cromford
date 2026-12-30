# shellcheck shell=bash
# bin/blocked-resolver.d/bh-10018-fixround-pack.sh — BH-10018: a fix round
# runs the rules pack ONCE, FIRST, with its own bound, on the committed head it
# pushes, and a red pack refuses the push. A resolver fragment:
# bin/blocked-resolver.sh sources it, never run.
#
# WHY (read on the small box, 2026-11-25). Fix rounds pushed lint-red heads:
# #9569 (BH-9455), #9920 (BH-9912), #9917 (BH-9901) had CI_LOCAL_EXIT:
# could-not-run. bin/ci-local.sh ran 900-902 s; the rules pack runs LAST inside
# it and died rc 124 after 39-56 s, with "rm: cannot remove
# '/tmp/rules-pack.*': Directory not empty". plan-diff-bind never ran, the
# could-not-run refused nothing, and CI failed the heads on plan-diff-bind.
# #9477 (BH-9411): the pack passed in 82 s but plan-diff-bind reported green in
# 0 s with an empty log, a skip that judged nothing (issue #10040).
#
# THE STEP. frpk_verify_lines runs CI's own pack call (harness-ci.yml "fast
# always-lints": --runner local --base origin/<base> --skip determinism) with
# main's bin/rules-pack.sh, never the PR's copy, as nobody with an emptied
# environment on a snapshot of the worktree (ptr_judge in
# bin/lib/pr-tree-run.sh, BH-11949), under its own bound
# FRPK_BUDGET_S (registry knob, fallback 300 s: the pack took 82 s when it
# passed on the small box and its own note budget is 60 s, so 300 s leaves
# room for a loaded 2-CPU box without letting one round hang). The round's
# ci-local then runs with --skip-rules-pack, so the pack runs once per round.
# TMPDIR is inside that snapshot's work dir, which goes away with the run, so a
# leftover /tmp/rules-pack.* of a killed run cannot fail the next one.
#
# frpk_verify_lines <wt> <base-ref> <out-dir> [budget-s]
#   Prints `== rules-pack ==`, then ONE exit line:
#     RULES_PACK_EXIT: 1                              red: <out-dir>/findings.txt
#                                                     (at most 40 lines printed)
#     RULES_PACK_EXIT: 0                              clean
#     RULES_PACK_EXIT: could-not-run (rc <n>, <s>s)   timeout, no runner, or a
#                                                     rc 1 with no finding
#     RULES_PACK_EXIT: skipped (<why>)                main ships no
#                                                     bin/rules-pack.sh (every
#                                                     product repo), or FRPK_BUDGET_S=0
#   and, before it, one `RULES_PACK_NOTE: <line>` per `skip (...)` line the pack
#   printed (a component that skipped without judging, issue #10040).
#   FRPK_RAN=1 when the pack was started (red, clean or could-not-run), so the
#   caller runs ci-local with --skip-rules-pack and the pack runs once.
#   The caller refuses the push on 1. A could-not-run is recorded in
#   fix-verify.txt and in one countable resolver log line
#   (`FIXROUND-PACK-COULD-NOT-RUN`), and refuses the push when FRFL_REQUIRED
#   names rules-pack (BH-10756, bh-10756-fixround-fastlints.sh; the default).
#   Findings of a red round stay in <out-dir>/findings.txt for the next brief
#   (frpk_brief); a clean, skipped or could-not-run round removes them.
#   A red pack is an earlier red step for the verify tail (brvb_tail_skip in
#   bh-9906-verify-budget.sh skips the selection gate and the repro re-run) and
#   is this branch's red for the baseline (brlad_vb_rescore in
#   bh-9437-verify-baseline.sh runs no main baseline), as CI_LOCAL_EXIT: 1 was
#   when the pack ran inside ci-local.
#
# frpk_brief <out-dir> — the next round's brief text, or nothing.

frpk_verify_lines() {
  local wt="${1:-}" base="${2:-origin/main}" od="${3:-}" left="${4:-}" b="${FRPK_BUDGET_S:-300}" rc=0 t0 s   # fallback of the registry knob
  FRPK_RAN=""
  echo "== rules-pack =="
  case "$b" in ''|*[!0-9]*) b=300 ;; esac
  if [ "$b" = 0 ]; then
    [ -n "$od" ] && rm -rf -- "${od:?}"   # no stale findings from an older red round in the next brief
    echo "RULES_PACK_EXIT: skipped (FRPK_BUDGET_S=0)"; return 0
  fi
  # shellcheck source=bin/lib/pr-tree-run.sh
  command -v ptr_judge >/dev/null 2>&1 || . "${BASH_SOURCE[0]%/*}/../lib/pr-tree-run.sh" 2>/dev/null \
    || { echo "RULES_PACK_EXIT: could-not-run (bin/lib/pr-tree-run.sh is not on this box)"; return 0; }
  ptr_ships "$wt" "$base" bin/rules-pack.sh || rc=$?
  if [ "$rc" = 1 ]; then
    [ -n "$od" ] && rm -rf -- "${od:?}"
    echo "RULES_PACK_EXIT: skipped (no bin/rules-pack.sh in this repo)"; return 0
  fi
  [ -n "$od" ] || { echo "RULES_PACK_EXIT: could-not-run (no output dir)"; return 0; }
  [ "$rc" = 0 ] || { rm -rf -- "${od:?}"; echo "RULES_PACK_EXIT: could-not-run (no origin/main and no $base to take the pack from)"; return 0; }
  case "$left" in ''|*[!0-9]*) ;; *) [ "$left" -lt "$b" ] && b="$left" ;; esac
  [ "$b" -ge 1 ] || b=1   # no verify budget left: the bound is still a bound
  rm -rf -- "${od:?}"; mkdir -p "$od" 2>/dev/null || { echo "RULES_PACK_EXIT: could-not-run (cannot create $od)"; return 0; }
  FRPK_RAN=1
  t0=$(date +%s)
  ptr_judge "$wt" "$base" "$b" "$od/pack" bin/rules-pack.sh -- --runner local --skip determinism || rc=$?
  s=$(( $(date +%s) - t0 ))
  grep -hE 'skip \(' "$od/pack/stdout" "$od/pack/stderr" 2>/dev/null | head -5 | sed 's/^/RULES_PACK_NOTE: /'
  if [ "$rc" = 1 ] && [ -s "$od/pack/findings.txt" ]; then
    cp "$od/pack/findings.txt" "$od/findings.txt" 2>/dev/null
    head -40 "$od/findings.txt"
    echo "RULES_PACK_EXIT: 1"
    # The driver's verify regex reads this line as red (vrc=1): the push is refused. p, rkey, reason, out are br_fix_round's locals.
    declare -F say >/dev/null 2>&1 && say "${p:-}/${rkey:-} [${reason:-}]: the rules pack is red on the round's head ($(grep -c . "$od/findings.txt" 2>/dev/null) finding line(s), see ${out:-$od}) — not pushed"
    return 0
  fi
  rm -f "$od/findings.txt"
  if [ "$rc" = 0 ]; then echo "RULES_PACK_EXIT: 0"; return 0; fi
  tail -n 3 "$od/pack/stdout" 2>/dev/null
  echo "RULES_PACK_EXIT: could-not-run (rc $rc, ${s}s)"
  declare -F say >/dev/null 2>&1 && say "FIXROUND-PACK-COULD-NOT-RUN wt=${wt##*/} rc=$rc ${s}s bound=${b}s (BH-10018; a refusal when FRFL_REQUIRED names rules-pack, BH-10756)"
  return 0
}

frpk_brief() {
  [ -s "${1:-}/findings.txt" ] || return 0
  printf '\n\nTHE RULES PACK WAS RED ON THE LAST ROUND (bin/rules-pack.sh, the pack CI'"'"'s lint job runs). The harness runs it again after you and will not push while it is red. Reproduce it with `bin/rules-pack.sh --runner local --base origin/main --skip determinism`. Fix what each line names; if a line names a plan (plan-diff-bind), update the plan'"'"'s `## Files to touch`:\n%s' "$(head -40 "$1/findings.txt")"
}

# frpk_round_brief <out-dir> <p> <ck> — the round's brief tail: the red pack of the last round (frpk_brief), its red pre-push fast lints (frfl_brief, BH-10756, from the sibling <ck>.fast-lints dir), then the last failed round's verify (BH-9437), then the plan-paths rule (brlr_plan_paths_brief, BH-11899).
frpk_round_brief() {
  frpk_brief "${1:-}"
  declare -F frfl_brief >/dev/null 2>&1 && frfl_brief "${1%.rules-pack}.fast-lints"   # BH-10756: the red pre-push fast lints of the last round
  declare -F brlad_prev_verify_brief >/dev/null 2>&1 && brlad_prev_verify_brief "${2:-}" "${3:-}"
  declare -F brlr_plan_paths_brief >/dev/null 2>&1 && brlr_plan_paths_brief   # BH-11899
  return 0
}
