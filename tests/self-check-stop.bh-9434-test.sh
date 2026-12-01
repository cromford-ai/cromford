#!/bin/bash
# tests/self-check-stop.bh-9434-test.sh — BH-9434 scope 3: a pr self-check
# that still refuses after its tries ends the build with no PR.
#
# THE DEFECT. `_pr_self_check_prepush … open` (bin/lib/rb/pr.sh) recorded
# `verdict=refused`, wrote `## Pre-open check: refusals left` into the body and
# returned 0, so `gh pr create` ran on 11 builds whose self-check refused twice.
#
# DRIVEN (D2). Four spans of bin/lib/rb/pr.sh are sourced in one shell, in
# pipeline order: `# >>> prepr verify lib (BH-9434)`, `# >>> self-check stop
# mark (BH-9434)`, `# >>> pr body fix round` (the real _pr_self_check_prepush)
# and `# >>> self-check stop (BH-9434)`. Then the shell calls a fake
# `gh pr create`, which stands for the PR open. Faked: bin/pr-self-check.sh
# (a per-case verdict), CC, setting_get, alert-line.sh, escalate_block, gh.
# 0 network, 0 vendor calls.
#   S1 pass -> PR; S2 refused -> no PR, REVIEW_BLOCKED pr-self-check; S3
#   could-not-run -> PR; S4 knob 0 -> PR with the findings; S5 PR_SELF_CHECK=0
#   and an OLD refused line -> PR; S6 an `edit` refusal -> PR; S7 settings
#   outage + refused -> no PR; S8 refused with PSC_STACK_STOP -> PR.
# Run: HARNESS_TEST_SANDBOX=1 bash tests/self-check-stop.bh-9434-test.sh  (exit 0 = all pass)
set -uo pipefail
. "$(dirname "$0")/lib/scratch.sh" || exit 1
. "$(dirname "$0")/lib/gh-rest-stub.bh-10688.sh" || exit 1
DIR=$(cd "$(dirname "$0")/.." && pwd)
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); }
bad() { FAIL=$((FAIL+1)); echo "FAIL: $1"; }
export GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@example.invalid GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@example.invalid
export GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=/dev/null
unset PR_SELF_CHECK PSC_STACK_STOP
PR="$DIR/bin/lib/rb/pr.sh"
ext() { awk -v b="# >>> $1" -v e="# <<< $1" 'index($0,b)==1{f=1;next} index($0,e)==1{exit} f' "$PR" > "$2"; }
ext "prepr verify lib (BH-9434)" "$T/lib.sh"
ext "self-check stop mark (BH-9434)" "$T/mark.sh"
ext "pr body fix round" "$T/span.sh"
ext "self-check stop (BH-9434)" "$T/stop.sh"
[ -s "$T/span.sh" ] && ok || { bad "no '# >>> pr body fix round' span in bin/lib/rb/pr.sh"; exit 1; }
[ -s "$T/lib.sh" ] && [ -s "$T/mark.sh" ] && [ -s "$T/stop.sh" ] && ok || bad "a BH-9434 block (lib, mark or stop) is missing from bin/lib/rb/pr.sh"

R="$T/repo"; mkdir -p "$R"
git -C "$R" init -q -b main
echo a > "$R/a.txt"; git -C "$R" add -A; git -C "$R" commit -qm M0
git -C "$R" checkout -qb ticket/bh-1; echo b > "$R/a.txt"; git -C "$R" commit -qam "BH-1 change"
mkdir -p "$T/fakebin"
ghfake_install "$T/fakebin/gh" --log '${CASE_DIR}/gh.log'
ghfake_route "$T/fakebin/gh" '*' --rc 1

# run_case <name> <psc-mode: pass|refuse|cnr|refuse-edit> [VAR=value ...]
run_case() {
  local d="$T/$1" mode="$2"; shift 2
  mkdir -p "$d/b" "$d/h/bin"
  scratch_install_closure bin/lib/prepr-verify.sh "$d/h" >/dev/null 2>&1
  # The stack-foreign check (BH-9598) sources bin/lib/wait-blocker.sh.
  scratch_install_closure bin/lib/wait-blocker.sh "$d/h" >/dev/null 2>&1
  printf '#!/bin/bash\necho "$*" >> "%s/alerts"\n' "$d" > "$d/h/bin/alert-line.sh"
  # The fake self-check: refuse in the phases the mode names.
  cat > "$d/h/bin/pr-self-check.sh" <<EOF
#!/bin/bash
case "$mode:\${PSC_PHASE:-}" in
  refuse-stack:open) echo "REFUSE foreign-commits: abc1234 is a commit of BH-2, not of this ticket"; exit 1 ;;
  refuse:*|refuse-edit:edit) echo "REFUSE closes-not-met: the done-when line of the Closes issue is not met"; exit 1 ;;
  cnr:*) echo "pr-self-check: cannot read the catalog" >&2; exit 3 ;;
  *) exit 0 ;;
esac
EOF
  chmod +x "$d/h/bin/alert-line.sh" "$d/h/bin/pr-self-check.sh"
  printf 'Closes #5\n\n## Why\nx\n\n---\nPlan: harness build x.\n' > "$d/b/pr-body.md"
  echo '{"body":"## Done when\n- x"}' > "$d/b/ticket-meta.json"
  [ -f "$d/settings" ] || : > "$d/settings"
  ( cd "$R" || exit 99
    export HARNESS="$d/h" BUILD="$d/b" BASE=main PROJECT=p KEY=BH-1 FIX_MODEL=fix-x CASE_DIR="$d" PATH="$T/fakebin:$PATH"
    for kv in "$@"; do export "${kv?}"; done
    bash -c 'set -uo pipefail
      STAMP() { echo TS; }
      RESULT() { printf "%s\n" "$1" > "$BUILD/RESULT"; }
      escalate_block() { echo "$1" >> "$CASE_DIR/escalations"; }
      setting_get() {
        grep -qx OUTAGE "$CASE_DIR/settings" && return 1
        local v; v=$(grep -m1 "^$1=" "$CASE_DIR/settings") || return 2
        printf "%s" "${v#*=}"
      }
      CC() { echo "$1" >> "$CASE_DIR/cc.calls"; return 0; }
      # S8: the open-PR list wb_open_pr reads (BH-9598), one open PR of BH-2.
      [ -n "${FAKE_OPEN_PRS:-}" ] && gh_rest() { printf "%s\n" "$FAKE_OPEN_PRS"; }
      . "$1"; . "$2"; . "$3"
      [ "${EDIT_TOO:-}" = 1 ] && _pr_self_check_prepush "$BUILD/pr-body.md" edit
      . "$4"
      gh pr create --head ticket/bh-1 --body-file "$BUILD/pr-body.md"
      exit 0' _ "$T/lib.sh" "$T/mark.sh" "$T/span.sh" "$T/stop.sh" ) > "$d/out" 2>&1
  echo $?
}
cnt() { [ -f "$1" ] && grep -c . "$1" || echo 0; }
created() { grep -q '^pr create' "$T/$1/gh.log" 2>/dev/null; }

# S1 pass: the PR opens.
RC=$(run_case s1 pass)
[ "$RC" = 0 ] && created s1 && ok || bad "S1: a passing self-check must open the PR (rc=$RC, $(cat "$T/s1/out"))"
# S2 refused twice: no PR, REVIEW_BLOCKED pr-self-check, exit 6.
RC=$(run_case s2 refuse)
[ "$RC" = 6 ] && ok || bad "S2: a refusal must exit 6 (got $RC)"
created s2 && bad "S2: a refused self-check must NOT reach gh pr create" || ok
[ "$(head -1 "$T/s2/b/RESULT" 2>/dev/null)" = "REVIEW_BLOCKED pr-self-check: refused after 2 tries: closes-not-met; see $T/s2/b/self-check-block.txt" ] \
  && ok || bad "S2: RESULT wrong (got '$(head -1 "$T/s2/b/RESULT" 2>/dev/null)')"
[ "$(cnt "$T/s2/alerts")" = 1 ] && [ "$(cat "$T/s2/escalations" 2>/dev/null)" = pr-self-check ] && ok || bad "S2: 1 alert and 1 escalate_block pr-self-check"
grep -q 'closes-not-met' "$T/s2/b/self-check-block.txt" 2>/dev/null && ok || bad "S2: self-check-block.txt must carry the findings"
# S3 could-not-run: the PR opens.
RC=$(run_case s3 cnr)
[ "$RC" = 0 ] && created s3 && grep -q 'verdict=could-not-run' "$T/s3/b/self-check-prepush.txt" && ok || bad "S3: a self-check that could not run must open the PR (rc=$RC)"
# S4 the knob off: today's behaviour, the findings in the body.
mkdir -p "$T/s4"; echo "run_build.verify.stop_on_self_check_refusal=0" > "$T/s4/settings"
RC=$(run_case s4 refuse)
[ "$RC" = 0 ] && created s4 && grep -q '^## Pre-open check: refusals left$' "$T/s4/b/pr-body.md" && ok || bad "S4: stop_on_self_check_refusal=0 must open the PR with the findings (rc=$RC)"
# S5 PR_SELF_CHECK=0 and an OLD refused line from an earlier run: the PR opens.
mkdir -p "$T/s5/b"; echo "open tries=2 verdict=refused rules=closes-not-met" > "$T/s5/b/self-check-prepush.txt"
RC=$(run_case s5 refuse PR_SELF_CHECK=0)
[ "$RC" = 0 ] && created s5 && ok || bad "S5: an old refused line must not stop the build (rc=$RC)"
# S6 an edit-phase refusal after an open pass: the PR opens.
RC=$(run_case s6 refuse-edit EDIT_TOO=1)
[ "$RC" = 0 ] && created s6 && grep -q '^edit tries=2 verdict=refused' "$T/s6/b/self-check-prepush.txt" && ok || bad "S6: an edit refusal must not stop the build (rc=$RC)"
# S7 the settings store is unreadable: fail closed, the stop holds.
mkdir -p "$T/s7"; echo OUTAGE > "$T/s7/settings"
RC=$(run_case s7 refuse)
[ "$RC" = 6 ] && ! created s7 && ok || bad "S7: an unreadable knob must stop (rc=$RC)"
# S8 a stack-wait refusal (PSC_STACK_STOP, #10106): the PR path wins. The
# self-check names a commit of BH-2, whose PR is open, so the real
# _pr_self_check_prepush sets PSC_STACK_STOP (it clears any inherited value).
RC=$(run_case s8 refuse-stack PCF_SLUG=o/r 'FAKE_OPEN_PRS=[{"number":7,"head":{"ref":"ticket/bh-2"},"title":"BH-2: parent","draft":false}]')
grep -q 'carries commits of BH-2' "$T/s8/b/pipeline.log" 2>/dev/null && ok || bad "S8: the self-check refusal must set the stack stop: $(cat "$T/s8/b/pipeline.log" 2>/dev/null | tail -3)"
[ "$RC" = 0 ] && created s8 && ok || bad "S8: PSC_STACK_STOP must not be stopped here (rc=$RC)"

echo "self-check-stop.bh-9434: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
