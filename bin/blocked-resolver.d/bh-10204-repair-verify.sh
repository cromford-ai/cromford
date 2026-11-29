# shellcheck shell=bash
# bin/blocked-resolver.d/bh-10204-repair-verify.sh — BH-10204: a fix round
# runs only the tests its changed files map to, plus the tests that failed on
# the earlier head, through bin/verify-repair.sh. The whole suite runs in the
# merge queue.
#
# Three one-line call sites in br_fix_round (brrv_failed_list, brrv_round_arm, brrv_unit_step):
#   brrv_failed_list <p> <ck> <wt> <cilog>
#       writes $ST/<p>/<ck>.failed-tests.txt: the files of the BH-9472 repro
#       list ($ST/<p>/<ck>.repro.txt, `file <path>` lines) and the failed test
#       files the CI job-log tail names (vitest, jest, playwright lines), each
#       a file in <wt>. No name: no file. REPAIR_SELECT=0 or no lib: no file.
#   brrv_prompt_note <p> <ck> <base>
#       stdout: the wrapper sentence for the agent prompt. Off: nothing.
#   brrv_unit <wt> <base> <p> <ck> <vleft> [<kill-grace>]
#       the unit step of the verify block. <kill-grace> is the caller's vkg
#       (FRC_KILL_GRACE, row lane.fix-round-claim.FIX_ROUND_KILL_GRACE_S);
#       with no argument it reads FRC_KILL_GRACE, fallback 60. Runs the wrapper (typecheck is
#       already a step of its own), prints its output and `UNIT_EXIT: <rc>`,
#       rc 0. Returns 1 with no UNIT_EXIT line when the wrapper could not run
#       (rc 2 or 3), REPAIR_SELECT is 0, <wt> has no package.json, or no
#       wrapper or lib is on this box:
#       the caller then runs the whole unit suite, as before.
#   brrv_round_arm <p> <ck> <base>
#       called from br_fix_round's scope (bash dynamic scope) after the prompt
#       is built: appends brrv_prompt_note to its `prompt` and adds
#       HARNESS_REPAIR_ROUND=1 to its `gienv` (the agent env), so the
#       PreToolUse hook bin/repair-suite-guard.py refuses a whole-suite command
#       in the round.
#   brrv_unit_step <wt> <base> <p> <ck> <kill-grace>
#       the verify block's whole unit step, moved here from br_fix_round so
#       the driver stays under its line ceiling (tests/br-driver-unjoin.bh-8626).
#       Same order as before: VERIFY_TIMEOUT when the verify budget is spent,
#       else brrv_unit, else `npm run test:unit`, else `npm test`, else
#       `UNIT_EXIT: no-test-script`. It writes the caller's `vleft`, as the
#       inline step did. Always rc 0. The driver line prints `UNIT_EXIT: 127`
#       (red) when this fragment is not loaded: a missing step is never green.
# Fail-open: no lib, no change. Knobs: catalog/lanes.d/_lib.repair-tests.json.

# _brrv_load — rc 0 when bin/lib/repair-tests.sh is loaded.
_brrv_load() {
  command -v rt_on >/dev/null 2>&1 && return 0
  # shellcheck source=bin/lib/repair-tests.sh
  . "${H:-}/bin/lib/repair-tests.sh" 2>/dev/null \
    || . "$(dirname "${BASH_SOURCE[0]}")/../lib/repair-tests.sh" 2>/dev/null || return 1
  command -v rt_on >/dev/null 2>&1
}

brrv_failed_list() {
  local p="$1" ck="$2" wt="$3" cilog="${4:-}" out tmp
  out="$ST/$p/$ck.failed-tests.txt"
  rm -f "$out" 2>/dev/null
  _brrv_load || return 0
  rt_on || return 0
  tmp=$(mktemp) || return 0
  # The repro names are plain paths; the parser reads them as log lines, so
  # they get the FAIL prefix the parser knows.
  { sed -n 's/^file /FAIL /p' "$ST/$p/$ck.repro.txt" 2>/dev/null; [ -n "$cilog" ] && printf '%s\n' "$cilog"; } \
    | rt_failed_from_log - "$wt" > "$tmp"
  if [ -s "$tmp" ]; then mv -f "$tmp" "$out"; else rm -f "$tmp"; fi
  return 0
}

brrv_prompt_note() {
  local p="$1" ck="$2" base="${3:-}" f
  _brrv_load || return 0
  rt_on || return 0
  [ -x "${H:-}/bin/verify-repair.sh" ] || return 0
  f="$ST/$p/$ck.failed-tests.txt"
  printf '\n\n%s' "VERIFY THE REPAIR WITH THE TIED TESTS (BH-10204). In place of the whole unit suite, run \"$H/bin/verify-repair.sh\" --repo .${base:+ --base $base}$([ -s "$f" ] && printf ' --failed %s' "$f"). It runs the tests your change maps to and the tests that failed on the earlier head. Never run the whole suite (npm run build, npm run test:unit, npx vitest run with no file): the harness runs the typecheck and the tied tests after you, and the merge queue runs the whole suite."
}

brrv_unit() {
  local wt="$1" base="${2:-}" p="$3" ck="$4" vleft="${5:-}" kg="${6:-${FRC_KILL_GRACE:-60}}" f rc args=()   # kg fallback 60: row lane.fix-round-claim.FIX_ROUND_KILL_GRACE_S
  _brrv_load || return 1
  rt_on || return 1
  [ -x "${H:-}/bin/verify-repair.sh" ] || return 1
  [ -f "$wt/package.json" ] || return 1   # no npm suite: the old no-test-script record
  [[ "$vleft" =~ ^[0-9]+$ ]] && [ "$vleft" -gt 0 ] || return 1
  [[ "$kg" =~ ^[0-9]+$ ]] || kg=60   # fallback of row lane.fix-round-claim.FIX_ROUND_KILL_GRACE_S
  args=(--repo "$wt" --skip-typecheck)
  [ -n "$base" ] && args+=(--base "$base")
  f="$ST/$p/$ck.failed-tests.txt"
  [ -s "$f" ] && args+=(--failed "$f")
  timeout -k "$kg" "$vleft" "$H/bin/verify-repair.sh" "${args[@]}" 2>&1; rc=$?
  case "$rc" in
    0|1) echo "UNIT_EXIT: $rc"; return 0 ;;
    124) echo "UNIT_EXIT: 124"; return 0 ;;
  esac
  echo "verify-repair: could not run (rc $rc): the whole unit suite runs"
  return 1
}

brrv_round_arm() {
  prompt+=$(brrv_prompt_note "$1" "$2" "${3:-}")
  gienv+=(HARNESS_REPAIR_ROUND=1)
}

brrv_unit_step() {
  local wt="$1" base="${2:-}" p="$3" ck="$4" vkg="${5:-${FRC_KILL_GRACE:-60}}"   # fallback 60: row lane.fix-round-claim.FIX_ROUND_KILL_GRACE_S
  # vleft is br_fix_round's local (dynamic scope), written as the inline step did.
  if command -v brvb_spent >/dev/null 2>&1 && brvb_spent; then echo "VERIFY_TIMEOUT: unit"
  elif brrv_unit "$wt" "$base" "$p" "$ck" "$(brvb_left 2>/dev/null || echo 1800)" "$vkg"; then :
  elif grep -q '"test:unit"' "$wt/package.json" 2>/dev/null; then
    vleft=$(brvb_left 2>/dev/null || echo 1800)
    ( cd "$wt" && timeout -k "$vkg" "$vleft" npm run test:unit 2>&1 ); echo "UNIT_EXIT: $?"
  elif grep -q '"test"' "$wt/package.json" 2>/dev/null; then
    vleft=$(brvb_left 2>/dev/null || echo 1800)
    ( cd "$wt" && timeout -k "$vkg" "$vleft" npm test 2>&1 ); echo "UNIT_EXIT: $?"
  else echo "UNIT_EXIT: no-test-script"; fi
  return 0
}
