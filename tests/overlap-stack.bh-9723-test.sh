#!/bin/bash
# tests/overlap-stack.bh-9723-test.sh — an overlap hold becomes a stacked build
# (BH-9723, Part B of BH-9582).
#
# A build whose plan overlaps another key's OPEN same-repo PR used to stand down
# with `After: <KEY>` and sit idle until that PR merged. Now it records a
# build_stacks row `stacked` and ends `BUILD_DEFERRED restack on <branch> …`;
# the re-offered build adopts the row (bin/lib/rb/gates.d/build-stack-adopt.sh)
# and the EXISTING `stacked child builds` arm cuts its branch from the
# blocker's branch. When the blocker closes, bin/lib/wake-class-stack.sh
# retargets the child (merged) or closes it for a fresh build on main (closed
# unmerged).
#
# DRIVEN, NOT GREPPED. The `plan overlap` block, the adopt fragment plus the
# `stacked child builds` arm, the stacked banner and the real `gh pr create`
# line are cut out of the flattened pipeline (tests/lib/rb-all.sh) and run
# with the variables run-build has at that point. The blocker-close cases run
# the REAL bin/wake-loop.sh as the hub over the tests/lib/wake-claim-stub.sh
# worker. GitHub and the build_stacks routes are the fakes of
# tests/lib/build-stack-fixture.sh; 0 network calls.
#
#   C1  overlap with open PR #n: RESULT `restack on <branch> (PR #n`, row
#       stacked depth 1, no not-before file, no After: marker; the re-offer
#       logs `STACKED on <branch>`, gh pr create gets `--base <branch>`, the
#       body carries `Stacked-on: #n`, and no stack-wait-pending is left
#   C2  the blocker's own row is at depth 2 = max: held, today's After: RESULT
#   C3  the blocker has no open PR: held, today's RESULT
#   C4  wake: blocker merged -> PATCH base=main on the child, row retargeted
#   C5  wake: blocker closed unmerged -> comment, then state=closed, row
#       replanned; the next adopt sets no STACK_BASE
#   C6  build_stack.enabled=0, and flags/stacked-builds-off: today's RESULT, no row
#   C7  the PR read answers HTTP 502: today's RESULT, no row
#   C8  a stacked row whose blocker merged with no wake: the adopt sets
#       STACK_BASE and the existing arm builds on main
#   C9  loop guard: STACK_ON already is the blocker's branch -> held
#   C10 no wake-lanes-stack flag: `stack` is armed; build_stack.enabled=0 -> 0 gh calls
#   C11 a refused PATCH: row stays stacked, exactly 1 new ALERTS line
#   C12 a fork head, SCHED_ADMITTED=1, and a failed row PUT: never stacked
#   C13 defer_wait_key / _dfs_blocker read the restack line as no wait
#   C14 labeled / synchronize / opened rows: 0 gh calls from the class
#   C15 a train member closed unmerged by bin/batch-resolve.sh after its train
#       landed (state/batch-closed.txt, then only the batch-hold marker):
#       the child is retargeted, never commented on or closed; row retargeted
#   C16 F3: the child list page is build_stacks.list_max (no row: 100, the
#       fallback 200 clamped); a full page may be truncated, so the row stays
#       stacked, no PATCH, and one wake-log line names the knob
#   C17 F2 (plan case 12): STACK_ON is another branch (A) and the overlap
#       names open PR B -> bs_try rc 1, row held, no branch printed
#   C18 F2 (plan case 13): this key's own row is `stacked` and STACK_ON is
#       empty -> bs_try rc 1, row held, no branch printed
#   C19 F2 (plan case 14): re-defers alternate blockers A, B, A -> the
#       hold_deadline_at of the first hold is kept; past it bs_recheck is rc 1
#   C20 F2 (refute): the cycle held -> bs_recheck stacks -> a re-plan with
#       STACK_ON defers again -> held, against one OPEN blocker PR, keeps the
#       first hold_deadline_at in the stacked row and in every later hold; the
#       re-check count grows; past the first deadline bs_recheck is rc 1
#   M*  D1: break each behaviour in a copy; its case must go red
#
# Run from anywhere: HARNESS_TEST_SANDBOX=1 bash tests/overlap-stack.bh-9723-test.sh
set -uo pipefail
. "$(dirname "$0")/lib/scratch.sh" || exit 1
DIR=$(cd "$(dirname "$0")/.." && pwd)
. "$DIR/tests/lib/rb-all.sh" || exit 1
. "$DIR/tests/lib/build-stack-fixture.sh" || exit 1
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); }
bad() { FAIL=$((FAIL+1)); echo "FAIL: $1"; }
command -v jq >/dev/null || { echo "jq missing — skipping"; exit 0; }
command -v git >/dev/null || { echo "git missing — skipping"; exit 0; }
[ -r "$DIR/bin/lib/build-stack.sh" ] || { bad "bin/lib/build-stack.sh does not exist"; echo "overlap-stack (BH-9723): $PASS passed, $FAIL failed"; exit 1; }

# The pipeline's own variables never come from the box running the suite
# (this repo's builds export HOTFIX, JOB_ID, PROJECT, STACK_BASE …).
unset HOTFIX STACK_BASE STACK_ON STACK_PARENT_PR STACK_PARENT_N STACK_ADOPTED JOB_ID PROJECT KEY TICKET \
  BUILD BRANCH REPO REPO_SLUG GH_AUTH_SLUG SCHED_ADMITTED STACKED_BUILDS BS_NOW BUILDER_EXEC POOL_MODE \
  OVERLAP_SCHED OVERLAP_DEFER_NOTBEFORE_SECS PLAN_AFTER_MAX_MIN POOL_WAIT_RECHECK_MIN POOL_WAIT_RECHECK_MAX_MIN \
  STACK_WAIT_CAP_H STACK_WAIT_PARENT_MERGE BASE_BRANCH IS_HUB
export GH_ETAG=0 LANE_GATE_DISABLE=1   # no settings refresh: a switch reads its file
# The stack class caps a PR key at 9 digits (bin/lib/wake-class-stack.sh,
# wc_stack_row). The longest number here is 8${N}161: 8 digits at a 4-digit N.
# A GitHub runner PID reaches 7 digits (pid_max 4194304), so bound N (BH-11682).
N=$(( $$ % 9000 + 1000 ))
SLUG=o/r
bsf_install
mkdir -p "$T/fakebin"; cp "$BSF_BIN/gh" "$T/fakebin/gh"
export PATH="$T/fakebin:$PATH"

# ── the build-side harness tree ──────────────────────────────────────────────
H="$T/h"
LIB_SED=""; CLASS_SED=""   # a D1 mutant edits the installed copy in place
build_tree() {
  scratch_rm "$H"
  mkdir -p "$H/bin/lib" "$H/flags" "$H/logs" "$H/state"
  scratch_install_closure bin/lib/build-stack.sh "$H" >/dev/null || { echo "closure build-stack.sh"; exit 1; }
  scratch_install_closure bin/lib/stack-wait.sh "$H" >/dev/null || { echo "closure stack-wait.sh"; exit 1; }
  scratch_install_closure bin/plan-after.sh "$H" >/dev/null || { echo "closure plan-after.sh"; exit 1; }
  [ -z "$LIB_SED" ] || sed -i -e "$LIB_SED" "$H/bin/lib/build-stack.sh"
  bsf_jobs_client "$H"
  printf '#!/bin/bash\nprintf "%%s\\n" "$PO_LINE"; exit 1\n' > "$H/bin/plan-overlap.sh"
  printf '#!/bin/bash\nexit 0\n' > "$H/bin/plan-sibling.sh"
  cat > "$H/bin/fleet-conf.sh" <<'SH'
#!/bin/bash
case "$2" in repo) echo o/r ;; board_prefix) echo /api/board ;; *) exit 1 ;; esac
SH
  chmod +x "$H/bin/"*.sh
}

# A REAL repo: the arm's fetch IS its existence probe.
git init -q --bare "$T/origin.git"
git init -q "$T/seed" && ( cd "$T/seed"
  git config user.email t@t; git config user.name t
  echo base > f.txt; git add f.txt; git commit -qm base
  git branch -M main; git remote add origin "$T/origin.git"; git push -q origin main
  for b in "ticket/bh-${N}2" "ticket/bh-${N}8"; do
    git checkout -qb "$b" main; echo "$b" >> f.txt; git commit -qam "$b"; git push -q origin "$b"
  done ) >/dev/null 2>&1
git clone -q "$T/origin.git" "$T/repo" 2>/dev/null

RB_ALL=$(rb_all "$DIR" "$T/run-build.all.sh") || { bad "rb_all failed"; exit 1; }
cut_blocks() { # cut_blocks <flattened pipeline>
  awk '/^# >>> plan overlap$/{f=1} f{print} /^# <<< plan overlap$/{exit}' "$1" > "$T/po.sh"
  awk '/^# >>> build stack adopt$/{f=1} f{print} /^# <<< stacked child builds$/{exit}' "$1" > "$T/adopt.sh"
  awk '/^# >>> stacked banner$/{f=1} f{print} /^# <<< stacked banner$/{exit}' "$1" > "$T/banner.sh"
  grep -m1 'PR_URL=$(gh pr create --head "$BRANCH" --base "$BASE"' "$1" | sed 's/^[[:space:]]*//' > "$T/prcreate.sh"
}
cut_blocks "$RB_ALL"
[ -s "$T/po.sh" ] && ok || bad "could not cut the plan overlap block"
grep -q 'build stack adopt' "$T/adopt.sh" && grep -q 'STACKED on' "$T/adopt.sh" && ok \
  || bad "the adopt fragment must sit in the flattened pipeline right before the stacked child arm"
[ -s "$T/prcreate.sh" ] && ok || bad "could not find the gh pr create line"

B="$T/build"
# run_po <KEY> [VAR=value...] — the plan overlap block, as rb_gate_overlap runs it.
run_po() {
  local key="$1"; shift
  mkdir -p "$B"; : > "$B/pipeline.log"; rm -f "$T/RESULT"
  ( export HARNESS="$H" PROJECT=p KEY="$key" TICKET="${key#BH-}" BUILD="$B" REPO="$T/repo" GH_AUTH_SLUG="$SLUG" \
           SCHED_ADMITTED=0 STACK_WAIT_CAP_H=7 POOL_WAIT_RECHECK_MIN=3
    for a in "$@"; do export "${a?}"; done
    bash -c 'set -uo pipefail
      STAMP() { echo TS; }
      RESULT() { printf "%s\n" "$*" > "'"$T"'/RESULT"; }
      . "$HARNESS/bin/jobs-client.sh"
      . "$0"' "$T/po.sh" >/dev/null 2>"$T/po.err" ); PO_RC=$?
  RES=$(cat "$T/RESULT" 2>/dev/null)
}
# run_adopt <KEY> [VAR=value...] — the re-offer: adopt + the stacked child arm,
# then the stacked banner and the real `gh pr create` line.
run_adopt() {
  local key="$1"; shift
  mkdir -p "$B"; : > "$B/pipeline.log"; rm -f "$B/stack-wait-pending" "$T/adopt.out" "$T/section"
  ( export HARNESS="$H" PROJECT=p KEY="$key" TICKET="${key#BH-}" BUILD="$B" REPO="$T/repo" GH_AUTH_SLUG="$SLUG" \
           SCHED_ADMITTED=0 BRANCH="ticket/${key,,}" STACK_WAIT_PARENT_MERGE=plan
    for a in "$@"; do export "${a?}"; done
    bash -c 'set -uo pipefail
      STAMP() { echo TS; }
      RESULT() { printf "%s\n" "$*" > "'"$T"'/RESULT"; }
      . "$HARNESS/bin/jobs-client.sh"
      . "$HARNESS/bin/lib/gh-rest.sh"
      BASE=main
      . "$0"
      . "$1"
      PR_SUBJECT=x
      eval "$(cat "$2")"
      printf "%s|%s|%s|%s\n" "$BASE" "$STACK_ON" "${STACK_PARENT_N:-}" "${STACK_PARENT_PR:-}" > "'"$T"'/adopt.out"
      printf "%s" "$STACK_SECTION" > "'"$T"'/section"' "$T/adopt.sh" "$T/banner.sh" "$T/prcreate.sh" >/dev/null 2>&1 )
  AD=$(cat "$T/adopt.out" 2>/dev/null)
}
fresh() { build_tree; bsf_reset; }
TODAY_RE='; After: BH-[0-9]+ — held until it merges \(not before [0-9-]+ [0-9:]+Z\), then the next triage tick re-offers BH-[0-9]+ to any free box$'
today() { # today <case> — the RESULT is today's After: line and no row was written
  [[ "$RES" =~ ^BUILD_DEFERRED\ OVERLAP_DEFER\ .*$TODAY_RE ]] || { echo "$1 RESULT is not today's: $RES (rc $PO_RC) err: $(head -c 600 "$T/po.err") log: $(cat "$B/pipeline.log")"; return 1; }
  [ "$PO_RC" = 3 ] || { echo "$1 rc $PO_RC"; return 1; }
}
# blocker <KEY> <PR> — an open same-repo PR on ticket/<key>.
blocker() {
  local br="ticket/${1,,}"
  bsf_pr "$2" open "$br"
  bsf_head "$br" "[{\"number\":$2,\"state\":\"open\",\"html_url\":\"https://github.com/o/r/pull/$2\",\"head\":{\"ref\":\"$br\"}}]"
}

case_C1() {
  local k="BH-${N}1" b="BH-${N}2" pr="9${N}2"
  fresh; blocker "$b" "$pr"
  run_po "$k" PO_LINE="OVERLAP_DEFER $k vs $b files=[bin/x.sh]"
  [ "$PO_RC" = 3 ] || { echo "C1 rc $PO_RC"; return 1; }
  [[ "$RES" == "BUILD_DEFERRED restack on ticket/bh-${N}2 (PR #$pr of $b): OVERLAP_DEFER $k vs $b files=[bin/x.sh]; re-offered on that branch" ]] \
    || { echo "C1 RESULT: $RES | log: $(cat "$B/pipeline.log")"; return 1; }
  [ "$(bsf_field $SLUG "$k" status)" = stacked ] && [ "$(bsf_field $SLUG "$k" depth)" = 1 ] \
    && [ "$(bsf_field $SLUG "$k" blocker_pr)" = "$pr" ] && [ "$(bsf_field $SLUG "$k" blocker_branch)" = "ticket/bh-${N}2" ] \
    && [ "$(bsf_field $SLUG "$k" blocker_key)" = "$b" ] || { echo "C1 row: $(cat "$BS_STORE")"; return 1; }
  [ ! -e "$H/state/overlap-defer/p/$k" ] || { echo "C1 wrote a not-before file"; return 1; }
  [ ! -e "$H/state/overlap-after/p/$k" ] || { echo "C1 wrote an After: marker"; return 1; }
  # Run 2: the re-offer.
  : > "$BSF/gh.log"
  run_adopt "$k"
  [ "$AD" = "ticket/bh-${N}2|ticket/bh-${N}2|$pr|https://github.com/o/r/pull/$pr" ] || { echo "C1 adopt: '$AD' log: $(cat "$B/pipeline.log")"; return 1; }
  grep -q "STACKED on ticket/bh-${N}2 (https://github.com/o/r/pull/$pr) — branch cut from origin/ticket/bh-${N}2" "$B/pipeline.log" \
    || { echo "C1 no STACKED line from the existing arm: $(cat "$B/pipeline.log")"; return 1; }
  grep -q "^pr create --head ticket/bh-${N}1 --base ticket/bh-${N}2 " "$BSF/gh.log" || { echo "C1 pr create: $(cat "$BSF/gh.log")"; return 1; }
  grep -q "^Stacked-on: #$pr\$" "$T/section" || { echo "C1 banner: $(cat "$T/section")"; return 1; }
  [ ! -e "$B/stack-wait-pending" ] || { echo "C1 an adopted stack must not wait on the Stack-section check"; return 1; }
}
case_C2() {
  local k="BH-${N}21" b="BH-${N}22" pr="9${N}22"
  fresh; blocker "$b" "$pr"
  bsf_seed "{\"repo\":\"$SLUG\",\"key\":\"$b\",\"blocker_key\":\"BH-${N}23\",\"blocker_pr\":5,\"blocker_branch\":\"ticket/bh-${N}23\",\"depth\":2,\"status\":\"stacked\"}"
  run_po "$k" PO_LINE="OVERLAP_DEFER $k vs $b files=[bin/x.sh]"
  today C2 || return 1
  [ "$(bsf_field $SLUG "$k" status)" = held ] || { echo "C2 row: $(cat "$BS_STORE")"; return 1; }
}
case_C3() {
  local k="BH-${N}31" b="BH-${N}32"
  fresh
  run_po "$k" PO_LINE="OVERLAP_DEFER $k vs $b files=[bin/x.sh]"
  today C3 || return 1
  [ "$(bsf_field $SLUG "$k" status)" = held ] && [ -z "$(bsf_field $SLUG "$k" blocker_pr)" ] \
    || { echo "C3 row: $(cat "$BS_STORE")"; return 1; }
}
case_C6() {
  local k="BH-${N}61" b="BH-${N}62" pr="9${N}62"
  fresh; blocker "$b" "$pr"; bsf_setting build_stack.enabled 0
  run_po "$k" PO_LINE="OVERLAP_DEFER $k vs $b files=[bin/x.sh]"
  today C6 || return 1
  [ "$(bsf_rows)" = 0 ] || { echo "C6 wrote a row: $(cat "$BS_STORE")"; return 1; }
  [ "$(bsf_gh_n "pulls/$pr")" = 0 ] || { echo "C6 read GitHub: $(cat "$BSF/gh.log")"; return 1; }
  fresh; blocker "$b" "$pr"; touch "$H/flags/stacked-builds-off"
  run_po "$k" PO_LINE="OVERLAP_DEFER $k vs $b files=[bin/x.sh]"
  today C6f || return 1
  [ "$(bsf_rows)" = 0 ] || { echo "C6f wrote a row"; return 1; }
}
case_C7() {
  local k="BH-${N}71" b="BH-${N}72" pr="9${N}72"
  fresh; blocker "$b" "$pr"; rm -f "$BSF/gh/pull_$pr.json"; touch "$BSF/gh/pull_$pr.502"
  run_po "$k" PO_LINE="OVERLAP_DEFER $k vs $b files=[bin/x.sh]"
  today C7 || return 1
  [ "$(bsf_rows)" = 0 ] || { echo "C7 wrote a row: $(cat "$BS_STORE")"; return 1; }
}
case_C8() {
  local k="BH-${N}81" pr="9${N}8"
  fresh
  bsf_seed "{\"repo\":\"$SLUG\",\"key\":\"$k\",\"blocker_key\":\"BH-${N}8\",\"blocker_pr\":$pr,\"blocker_branch\":\"ticket/bh-${N}8\",\"depth\":1,\"status\":\"stacked\"}"
  bsf_head "ticket/bh-${N}8" "[{\"number\":$pr,\"state\":\"closed\",\"merged_at\":\"2026-11-15T00:00:00Z\",\"html_url\":\"https://github.com/o/r/pull/$pr\",\"head\":{\"ref\":\"ticket/bh-${N}8\"}}]"
  run_adopt "$k"
  [ "${AD%%|*}" = main ] || { echo "C8 adopt: '$AD' log: $(cat "$B/pipeline.log")"; return 1; }
  grep -q "build stack: $k adopts its build_stacks row" "$B/pipeline.log" || { echo "C8 no adopt line: $(cat "$B/pipeline.log")"; return 1; }
  grep -q "building on main, not stacked" "$B/pipeline.log" || { echo "C8 log: $(cat "$B/pipeline.log")"; return 1; }
}
case_C9() {
  local k="BH-${N}91" b="BH-${N}92" pr="9${N}92"
  fresh; blocker "$b" "$pr"
  run_po "$k" PO_LINE="OVERLAP_DEFER $k vs $b files=[bin/x.sh]" STACK_ON="ticket/bh-${N}92"
  today C9 || return 1
  [ "$(bsf_field $SLUG "$k" status)" = held ] || { echo "C9 row: $(cat "$BS_STORE")"; return 1; }
}
case_C12() {
  local k="BH-${N}121" b="BH-${N}122" pr="9${N}122"
  fresh; blocker "$b" "$pr"; bsf_pr "$pr" open "ticket/${b,,}" fork/r
  run_po "$k" PO_LINE="OVERLAP_DEFER $k vs $b files=[bin/x.sh]"
  today C12fork || return 1
  [ "$(bsf_field $SLUG "$k" status)" = held ] || { echo "C12 fork row: $(cat "$BS_STORE")"; return 1; }
  fresh; blocker "$b" "$pr"
  run_po "$k" PO_LINE="OVERLAP_DEFER $k vs $b files=[bin/x.sh]" SCHED_ADMITTED=1
  today C12sched || return 1
  [ "$(bsf_rows)" = 0 ] || { echo "C12 sched wrote a row"; return 1; }
  fresh; blocker "$b" "$pr"; touch "$BSF/put.fail"
  run_po "$k" PO_LINE="OVERLAP_DEFER $k vs $b files=[bin/x.sh]"
  today C12put || return 1
}
case_C13() {
  local l="BUILD_DEFERRED restack on ticket/bh-${N}2 (PR #9${N}2 of BH-${N}2): OVERLAP_DEFER BH-${N}1 vs BH-${N}2 files=[bin/x.sh]; re-offered on that branch"
  ( . "$DIR/bin/lib/deferral-after.sh" || exit 9
    . "$DIR/bin/lib/defer-after-stop.sh" || exit 9
    defer_wait_key "$l" "BH-${N}1" && exit 1
    defer_after_key "$l" && exit 2
    _dfs_blocker "BH-${N}1" "$l" && exit 3
    exit 0 ) >/dev/null 2>&1 || { echo "C13 the restack line was read as a wait (rc $?)"; return 1; }
}

# run_try <KEY> <po line> [VAR=value...] — bs_try itself, as the plan overlap
# block calls it (C17-C19 pin the lib; C1 and C9 pin the call site).
run_try() {
  local key="$1" line="$2"; shift 2
  ( export HARNESS="$H" STACK_WAIT_CAP_H=7 POOL_WAIT_RECHECK_MIN=3 SCHED_ADMITTED=0
    for a in "$@"; do export "${a?}"; done
    . "$H/bin/jobs-client.sh" || exit 9
    . "$H/bin/lib/build-stack.sh" || exit 9
    bs_try p "$SLUG" "$key" "${key#BH-}" "$line" ) >"$T/try.out" 2>"$T/try.err"; TRY_RC=$?
  TRY_OUT=$(cat "$T/try.out")
}
held() { # held <case> — bs_try took the held arm: rc 1, no branch printed, row held
  [ "$TRY_RC" = 1 ] && [ -z "$TRY_OUT" ] || { echo "$1 rc $TRY_RC out '$TRY_OUT' err: $(cat "$T/try.err")"; return 1; }
  [ "$(bsf_field $SLUG "$2" status)" = held ] || { echo "$1 row: $(cat "$BS_STORE")"; return 1; }
}
case_C17() {
  local k="BH-${N}171" b="BH-${N}172" pr="9${N}172"
  fresh; blocker "$b" "$pr"
  # Control: with STACK_ON empty the same overlap stacks.
  run_try "$k" "OVERLAP_DEFER $k vs $b files=[bin/x.sh]"
  [ "$TRY_RC" = 0 ] || { echo "C17 control rc $TRY_RC err: $(cat "$T/try.err")"; return 1; }
  fresh; blocker "$b" "$pr"
  run_try "$k" "OVERLAP_DEFER $k vs $b files=[bin/x.sh]" STACK_ON="ticket/bh-${N}170"
  held C17 "$k" || return 1
  grep -q "already stacked on ticket/bh-${N}170" "$T/try.err" || { echo "C17 why: $(cat "$T/try.err")"; return 1; }
}
case_C18() {
  local k="BH-${N}181" b="BH-${N}182" pr="9${N}182"
  fresh; blocker "$b" "$pr"
  bsf_seed "{\"repo\":\"$SLUG\",\"key\":\"$k\",\"blocker_key\":\"BH-${N}180\",\"blocker_pr\":5,\"blocker_branch\":\"ticket/bh-${N}180\",\"depth\":1,\"status\":\"stacked\"}"
  run_try "$k" "OVERLAP_DEFER $k vs $b files=[bin/x.sh]"
  held C18 "$k" || return 1
}
case_C19() {
  local k="BH-${N}191" a="BH-${N}192" b="BH-${N}193" t0=1796000000 dl1="" dl i=0 o rc
  fresh
  # No open PR on either blocker: each re-defer is a hold. The clock moves 1 h
  # per re-defer, so a deadline cut per blocker would move with it.
  for o in "$a" "$b" "$a"; do
    run_try "$k" "OVERLAP_DEFER $k vs $o files=[bin/x.sh]" BS_NOW=$((t0 + i * 3600))
    held "C19 hold $i" "$k" || return 1
    [ "$(bsf_field $SLUG "$k" blocker_key)" = "$o" ] || { echo "C19 hold $i row: $(cat "$BS_STORE")"; return 1; }
    dl=$(bsf_field $SLUG "$k" hold_deadline_at)
    [ "$i" = 0 ] && dl1="$dl"
    [ -n "$dl" ] && [ "$dl" = "$dl1" ] || { echo "C19 hold $i deadline $dl, first $dl1"; return 1; }
    i=$((i + 1))
  done
  [ "$dl1" = "$(date -u -d "@$((t0 + 7 * 3600))" '+%Y-%m-%dT%H:%M:%SZ')" ] || { echo "C19 first deadline $dl1"; return 1; }
  [ "$(bsf_field $SLUG "$k" rechecks)" = 3 ] || { echo "C19 rechecks: $(cat "$BS_STORE")"; return 1; }
  # Past the first deadline the re-check stands down: the BH-9283 cap decides.
  ( export HARNESS="$H" BS_NOW=$((t0 + 7 * 3600 + 1))
    . "$H/bin/jobs-client.sh" || exit 9
    . "$H/bin/lib/build-stack.sh" || exit 9
    bs_recheck p "$SLUG" "$k" ) >/dev/null 2>&1; rc=$?
  [ "$rc" = 1 ] || { echo "C19 bs_recheck past the deadline rc $rc"; return 1; }
  [ "$(bsf_field $SLUG "$k" status)" = held ] && [ "$(bsf_field $SLUG "$k" rechecks)" = 3 ] \
    || { echo "C19 the re-check past the deadline wrote the row: $(cat "$BS_STORE")"; return 1; }
}

# ── the wake loop, as the hub ────────────────────────────────────────────────
. "$DIR/tests/lib/wake-claim-stub.sh" || exit 1
WH="$T/wh"
export WCS_WAKES="$T/wakes.json" T9723="$T"
LANES="merge-conductor deploy-train postmerge-qa run-triage review-prs rebase-train lead-review-land"
wfresh() {
  scratch_rm "$WH"
  mkdir -p "$WH/bin/lib/jobs" "$WH/env" "$WH/logs" "$WH/locks" "$WH/state/wcs" "$WH/flags" "$WH/calls"
  bsf_reset
  printf '{"settings":[]}' > "$T/settings.json"
  printf 'HARNESS_SECRET=s\nJOBS_URL=https://jobs.test\n' > "$WH/env/global.env"
  scratch_install_closure bin/wake-loop.sh "$WH" >/dev/null || { echo "FAIL: closure bin/wake-loop.sh"; exit 1; }
  scratch_install_closure bin/jobs-client.sh "$WH" >/dev/null || { echo "FAIL: closure bin/jobs-client.sh"; exit 1; }
  for v in put get held-due; do
    scratch_install_closure "bin/jobs-client.d/bh-9723-build-stacks-$v.sh" "$WH" >/dev/null || { echo "FAIL: closure verb $v"; exit 1; }
  done
  scratch_install_closure bin/alert-line.sh "$WH" >/dev/null || { echo "FAIL: closure bin/alert-line.sh"; exit 1; }
  [ -r "$WH/bin/lib/wake-class-stack.sh" ] && [ -r "$WH/bin/lib/build-stack.sh" ] \
    || { echo "FAIL: the wake-loop closure must carry the stack class and its lib"; exit 1; }
  [ -z "$CLASS_SED" ] || sed -i -e "$CLASS_SED" "$WH/bin/lib/wake-class-stack.sh"
  [ -z "$LIB_SED" ] || sed -i -e "$LIB_SED" "$WH/bin/lib/build-stack.sh"
  wcs_install "$WH/bin"
  wcs_identity "$WH/bin" || { echo "wcs_identity failed"; exit 1; }
  cat > "$WH/bin/curl" <<'SH'
#!/bin/bash
"$(dirname "$0")/wcs-routes" "$@" && exit 0
method=GET body="" url=""
while [ "$#" -gt 0 ]; do
  case "$1" in
    -X) method="$2"; shift ;;
    --data-binary|-d|--data) body="$2"; case "$body" in @*) body=$(cat "${body#@}") ;; esac; shift ;;
    http*://*) url="$1" ;;
  esac
  shift
done
path="/${url#*://*/}"
case "$method ${path%%\?*}" in
  "POST /api/build-stacks"|"GET /api/build-stacks"|"GET /api/build-stacks/held-due")
    if out=$("$BSF_BIN/bsstore" "$method" "$path" "$body"); then printf '%s\n200' "$out"; else printf '{"error":"stub"}\n500'; fi ;;
  "GET /api/settings")
    cat "$T9723/settings.json"; printf '\n200' ;;
  "GET /api/settings/"*)
    k="${path#/api/settings/}"
    v=$(jq -r --arg k "$k" '.settings[] | select(.key == $k) | .value' "$T9723/settings.json")
    if [ -n "$v" ]; then jq -nc --arg k "$k" --arg v "$v" '{setting:{key:$k,value:$v}}'; printf '\n200'
    else printf '{"error":"not found"}\n404'; fi ;;
  *) printf '{}\n200' ;;
esac
SH
  cat > "$WH/bin/fleet-conf.sh" <<'SH'
#!/bin/bash
[ "$1" = "--projects" ] && { printf 'cromford\n'; exit 0; }
case "$1/$2" in
  cromford/repo) echo example-org/cromford ;;
  cromford/box)  echo box-small ;;
  */board_prefix)     echo - ;;
  *) exit 1 ;;
esac
SH
  for s in $LANES; do printf '#!/bin/bash\necho "$*" >> "$HARNESS/calls/%s"\n' "$s" > "$WH/bin/$s.sh"; done
  printf '#!/bin/bash\nexit 0\n' > "$WH/bin/lead-review.sh"
  printf '#!/bin/bash\nexit 1\n' > "$WH/bin/unblocked-children.sh"
  printf '#!/bin/bash\nexec "$@"\n' > "$WH/bin/setsid"
  cp "$BSF_BIN/gh" "$WH/bin/gh"
  chmod +x "$WH/bin/"*.sh "$WH/bin/gh" "$WH/bin/setsid" "$WH/bin/curl"
  : > "$T/wakes.json"
}
wakes() { printf '{"wakes":[%s]}' "$(printf '%s,' "$@" | sed 's/,$//')" > "$T/wakes.json"; }
W() { printf '{"id":%s,"repo":"%s","kind":"%s","key":"%s","event":"%s","at":"2026-11-15T03:00:00Z"}' "$1" "$2" "$3" "$4" "$5"; }
wsetting() { jq -c --arg k "$1" --arg v "$2" '.settings += [{key:$k,value:$v,actor:"operator",note:""}]' "$T/settings.json" > "$T/s.tmp" && mv "$T/s.tmp" "$T/settings.json"; }
hub() { ( export HARNESS="$WH" WAKE_LOOP_CYCLES=1 WAKE_LOOP_INTERVAL_S=0 PATH="$WH/bin:$PATH"
          unset WAKE_CLAIM_LIMIT HUB_BOX_NAME CLAIM_ALL COOL_MODE CLAIM_MODE CURSOR_PUT_MODE CURSOR_GET_MODE
          BOX_NAME=box-hub "$WH/bin/wake-loop.sh" ) >/dev/null 2>&1; sleep 0.3; }
WLOG() { cat "$WH/logs/wake-loop.log" 2>/dev/null; }
BHR=example-org/cromford
SL=example-org/cromford
# stacked_child <child KEY> <blocker PR> <blocker branch> <child PR> — a stacked
# row and the child's open PR on the blocker's branch.
stacked_child() {
  bsf_seed "{\"repo\":\"$SL\",\"key\":\"$1\",\"blocker_key\":\"BH-$2\",\"blocker_pr\":$2,\"blocker_branch\":\"$3\",\"depth\":1,\"status\":\"stacked\"}"
  bsf_base "$3" "[{\"number\":$4,\"state\":\"open\",\"head\":{\"ref\":\"ticket/${1,,}-r2\"},\"base\":{\"ref\":\"$3\"}}]"
}

case_C4() {
  local p=8${N}4 c=8${N}41 br="ticket/bh-8${N}4"
  wfresh; bsf_pr "$p" closed "$br" "$BHR" true main; stacked_child "BH-${N}41" "$p" "$br" "$c"
  wakes "$(W 1 $BHR pr "$p" pull_request.closed)"
  hub
  grep -qx "api -X PATCH repos/$SL/pulls/$c -f base=main" "$BSF/gh.log" || { echo "C4 no PATCH: $(cat "$BSF/gh.log") log: $(WLOG)"; return 1; }
  [ "$(bsf_field $SL "BH-${N}41" status)" = retargeted ] || { echo "C4 row: $(cat "$BS_STORE") log: $(WLOG)"; return 1; }
}
case_C5() {
  local p=8${N}5 c=8${N}51 br="ticket/bh-8${N}5" ln
  wfresh; bsf_pr "$p" closed "$br" "$BHR" false main; stacked_child "BH-${N}51" "$p" "$br" "$c"
  wakes "$(W 1 $BHR pr "$p" pull_request.closed)"
  hub
  ln=$(grep -n "repos/$SL/issues/$c/comments" "$BSF/gh.log" | head -1 | cut -d: -f1)
  [ -n "$ln" ] || { echo "C5 no comment: $(cat "$BSF/gh.log") log: $(WLOG)"; return 1; }
  [ "$(grep -n "api -X PATCH repos/$SL/pulls/$c -f state=closed" "$BSF/gh.log" | head -1 | cut -d: -f1)" -gt "$ln" ] 2>/dev/null \
    || { echo "C5 close must come after the comment: $(cat "$BSF/gh.log")"; return 1; }
  ! grep -q "pulls/$c -f base=" "$BSF/gh.log" || { echo "C5 retargeted a child of an unmerged blocker"; return 1; }
  [ "$(bsf_field $SL "BH-${N}51" status)" = replanned ] || { echo "C5 row: $(cat "$BS_STORE") log: $(WLOG)"; return 1; }
  # The next adopt of that ticket sets no STACK_BASE.
  build_tree
  bsf_seed "{\"repo\":\"$SLUG\",\"key\":\"BH-${N}52\",\"blocker_key\":\"BH-$p\",\"blocker_pr\":$p,\"blocker_branch\":\"$br\",\"depth\":1,\"status\":\"replanned\"}"
  run_adopt "BH-${N}52"
  [ "$AD" = "main|||" ] || { echo "C5 adopt of a replanned row: '$AD'"; return 1; }
}
case_C10() {
  local p=8${N}10 c=8${N}101 br="ticket/bh-8${N}10"
  wfresh; bsf_pr "$p" closed "$br" "$BHR" true main; stacked_child "BH-${N}101" "$p" "$br" "$c"
  wakes "$(W 1 $BHR pr "$p" pull_request.closed)"
  hub
  WLOG | grep 'wake classes armed:' | grep -qw stack || { echo "C10 not armed: $(WLOG | grep armed)"; return 1; }
  wfresh; wsetting build_stack.enabled 0; bsf_pr "$p" closed "$br" "$BHR" true main; stacked_child "BH-${N}101" "$p" "$br" "$c"
  wakes "$(W 1 $BHR pr "$p" pull_request.closed)"
  hub
  [ "$(bsf_gh_n)" = 0 ] || { echo "C10 off but GitHub was called: $(cat "$BSF/gh.log")"; return 1; }
  [ "$(bsf_field $SL "BH-${N}101" status)" = stacked ] || { echo "C10 off but the row moved"; return 1; }
  WLOG | grep -q 'stack: off' || { echo "C10 no off line: $(WLOG)"; return 1; }
}
case_C11() {
  local p=8${N}11 c=8${N}111 br="ticket/bh-8${N}11" before after
  wfresh; bsf_pr "$p" closed "$br" "$BHR" true main; stacked_child "BH-${N}111" "$p" "$br" "$c"; touch "$BSF/gh/patch.fail"
  before=$(grep -c . "$WH/logs/ALERTS.log" 2>/dev/null || true)
  wakes "$(W 1 $BHR pr "$p" pull_request.closed)"
  hub
  after=$(grep -c . "$WH/logs/ALERTS.log" 2>/dev/null || true)
  [ "$(bsf_field $SL "BH-${N}111" status)" = stacked ] || { echo "C11 row moved on a refused PATCH: $(cat "$BS_STORE")"; return 1; }
  [ "$(( ${after:-0} - ${before:-0} ))" = 1 ] || { echo "C11 ALERTS lines: before=$before after=$after: $(cat "$WH/logs/ALERTS.log" 2>/dev/null)"; return 1; }
  grep -q "pulls/$c" "$WH/logs/ALERTS.log" || { echo "C11 the alert must name the child PR"; return 1; }
}
case_C14() {
  local p=8${N}14 br="ticket/bh-8${N}14"
  wfresh; bsf_pr "$p" open "$br" "$BHR" false main; stacked_child "BH-${N}141" "$p" "$br" 8${N}141
  wakes "$(W 1 $BHR pr "$p" pull_request.labeled)" "$(W 2 $BHR pr "$p" pull_request.synchronize)" \
        "$(W 3 $BHR pr "$p" pull_request.opened)" "$(W 4 $BHR queue "$p" queue)"
  hub
  [ "$(bsf_gh_n)" = 0 ] || { echo "C14 GitHub was called: $(cat "$BSF/gh.log") log: $(WLOG)"; return 1; }
  [ "$(bsf_field $SL "BH-${N}141" status)" = stacked ] || { echo "C14 the row moved"; return 1; }
}

case_C15() {
  local p=8${N}15 c=8${N}151 br="ticket/bh-8${N}15" mode
  for mode in closed-list hold-marker; do
    wfresh; bsf_pr "$p" closed "$br" "$BHR" false main; stacked_child "BH-${N}151" "$p" "$br" "$c"
    case "$mode" in
      closed-list) echo "https://github.com/$BHR/pull/$p" > "$WH/state/batch-closed.txt" ;;
      hold-marker) mkdir -p "$WH/state/merge-conductor/batch-hold"
                   printf '1\tabc123\thttps://github.com/%s/pull/9\n' "$BHR" > "$WH/state/merge-conductor/batch-hold/example-org_cromford_$p" ;;
    esac
    wakes "$(W 1 $BHR pr "$p" pull_request.closed)"
    hub
    grep -qx "api -X PATCH repos/$SL/pulls/$c -f base=main" "$BSF/gh.log" || { echo "C15 $mode no retarget: $(cat "$BSF/gh.log") log: $(WLOG)"; return 1; }
    ! grep -q "pulls/$c -f state=closed" "$BSF/gh.log" || { echo "C15 $mode closed the child of a landed train member"; return 1; }
    ! grep -q "issues/$c/comments" "$BSF/gh.log" || { echo "C15 $mode commented on the child of a landed train member"; return 1; }
    [ "$(bsf_field $SL "BH-${N}151" status)" = retargeted ] || { echo "C15 $mode row: $(cat "$BS_STORE") log: $(WLOG)"; return 1; }
  done
  # A marker for another PR number that only ends in the same digits is not this PR.
  wfresh; bsf_pr "$p" closed "$br" "$BHR" false main; stacked_child "BH-${N}151" "$p" "$br" "$c"
  mkdir -p "$WH/state/merge-conductor/batch-hold"
  printf '1\tabc\t-\n' > "$WH/state/merge-conductor/batch-hold/example-org_cromford_1$p"
  wakes "$(W 1 $BHR pr "$p" pull_request.closed)"
  hub
  grep -q "pulls/$c -f state=closed" "$BSF/gh.log" || { echo "C15 a marker of PR 1$p made #$p a train member: $(cat "$BSF/gh.log")"; return 1; }
}

case_C16() {
  local p=8${N}16 c=8${N}161 br="ticket/bh-8${N}16"
  # No row: the page size is the fallback 200, clamped to 100.
  wfresh; bsf_pr "$p" closed "$br" "$BHR" true main; stacked_child "BH-${N}161" "$p" "$br" "$c"
  wakes "$(W 1 $BHR pr "$p" pull_request.closed)"
  hub
  grep -q "pulls -f state=open -f base=$br -F per_page=100$" "$BSF/gh.log" || { echo "C16 page size with no row: $(cat "$BSF/gh.log")"; return 1; }
  [ "$(bsf_field $SL "BH-${N}161" status)" = retargeted ] || { echo "C16 row with a short page: $(cat "$BS_STORE") log: $(WLOG)"; return 1; }
  # build_stacks.list_max=2 and 2 open PRs on the branch: a full page.
  wfresh; wsetting build_stacks.list_max 2; bsf_pr "$p" closed "$br" "$BHR" true main; stacked_child "BH-${N}161" "$p" "$br" "$c"
  bsf_base "$br" "[{\"number\":$c,\"head\":{\"ref\":\"ticket/bh-${N}161-r2\"}},{\"number\":8${N}162,\"head\":{\"ref\":\"ticket/bh-${N}162\"}}]"
  wakes "$(W 1 $BHR pr "$p" pull_request.closed)"
  hub
  grep -q "pulls -f state=open -f base=$br -F per_page=2$" "$BSF/gh.log" || { echo "C16 page size is not list_max: $(cat "$BSF/gh.log")"; return 1; }
  ! grep -q "pulls/$c -f base=" "$BSF/gh.log" || { echo "C16 retargeted from a truncated list: $(cat "$BSF/gh.log")"; return 1; }
  [ "$(bsf_field $SL "BH-${N}161" status)" = stacked ] || { echo "C16 row moved on a full page: $(cat "$BS_STORE")"; return 1; }
  [ "$(WLOG | grep -c 'fill a page of 2 (build_stacks.list_max)')" = 1 ] || { echo "C16 want 1 truncated line: $(WLOG)"; return 1; }
}

recheck_at() { # recheck_at <KEY> <epoch> — bs_recheck as plan-after runs it; sets RC_RC
  ( export HARNESS="$H" STACK_WAIT_CAP_H=7 POOL_WAIT_RECHECK_MIN=3 SCHED_ADMITTED=0 BS_NOW="$2"
    . "$H/bin/jobs-client.sh" || exit 9
    . "$H/bin/lib/build-stack.sh" || exit 9
    bs_recheck p "$SLUG" "$1" ) >/dev/null 2>"$T/recheck.err"; RC_RC=$?
}
case_C20() {
  local k="BH-${N}201" b="BH-${N}202" pr="9${N}202" t0=1796000000 dl1 i t
  fresh; blocker "$b" "$pr"
  # The first hold: a stacked re-plan (STACK_ON set) meets the open blocker PR.
  run_try "$k" "OVERLAP_DEFER $k vs $b files=[bin/x.sh]" STACK_ON="ticket/bh-${N}200" BS_NOW=$t0
  held "C20 first hold" "$k" || return 1
  dl1=$(bsf_field $SLUG "$k" hold_deadline_at)
  [ "$dl1" = "$(date -u -d "@$((t0 + 7 * 3600))" '+%Y-%m-%dT%H:%M:%SZ')" ] || { echo "C20 first deadline $dl1"; return 1; }
  # Three cycles, 2 h apart, all inside the first 7 h deadline.
  for i in 1 2 3; do
    t=$((t0 + i * 7200))
    recheck_at "$k" "$t"
    [ "$RC_RC" = 0 ] && [ "$(bsf_field $SLUG "$k" status)" = stacked ] \
      || { echo "C20 cycle $i re-check rc $RC_RC err: $(cat "$T/recheck.err") row: $(cat "$BS_STORE")"; return 1; }
    [ "$(bsf_field $SLUG "$k" hold_deadline_at)" = "$dl1" ] \
      || { echo "C20 cycle $i the stacked row lost the deadline: $(cat "$BS_STORE")"; return 1; }
    run_try "$k" "OVERLAP_DEFER $k vs $b files=[bin/x.sh]" STACK_ON="ticket/bh-${b#BH-}" BS_NOW=$t
    held "C20 cycle $i hold" "$k" || return 1
    [ "$(bsf_field $SLUG "$k" hold_deadline_at)" = "$dl1" ] \
      || { echo "C20 cycle $i hold deadline moved: $(cat "$BS_STORE")"; return 1; }
    [ "$(bsf_field $SLUG "$k" rechecks)" = $((i + 1)) ] \
      || { echo "C20 cycle $i rechecks: $(cat "$BS_STORE")"; return 1; }
  done
  # Past the first deadline the cycle stops: no stack, no write.
  recheck_at "$k" $((t0 + 7 * 3600 + 1))
  [ "$RC_RC" = 1 ] && [ "$(bsf_field $SLUG "$k" status)" = held ] \
    || { echo "C20 past the deadline rc $RC_RC row: $(cat "$BS_STORE")"; return 1; }
}

check() { local out; if out=$("$1" 2>&1); then ok; else bad "$1 — $out"; fi; }
for c in ${BS_CASES:-C1 C2 C3 C4 C5 C6 C7 C8 C9 C10 C11 C12 C13 C14 C15 C16 C17 C18 C19 C20}; do check "case_$c"; done
[ -n "${BS_CASES:-}" ] && { echo "overlap-stack (BH-9723): $PASS passed, $FAIL failed (cases $BS_CASES only)"; [ "$FAIL" -eq 0 ]; exit; }

# ── D1: break each behaviour in a copy; the case that pins it must go red ────
MUTDIR="$T/mut"
mutant() { # mutant <name> <case> <lib|class|gates> <sed-expr>
  scratch_rm "$MUTDIR"; mkdir -p "$MUTDIR"
  case "$3" in
    lib)   sed -e "$4" "$DIR/bin/lib/build-stack.sh" | cmp -s - "$DIR/bin/lib/build-stack.sh" \
             && { bad "$1: the sed did not change build-stack.sh"; return; }
           LIB_SED="$4" ;;
    class) sed -e "$4" "$DIR/bin/lib/wake-class-stack.sh" | cmp -s - "$DIR/bin/lib/wake-class-stack.sh" \
             && { bad "$1: the sed did not change the class"; return; }
           CLASS_SED="$4" ;;
    gates) cp -r "$DIR/bin" "$MUTDIR/"
           sed -i -e "$4" "$MUTDIR/bin/lib/rb/gates.d/build-stack-adopt.sh" "$MUTDIR/bin/lib/rb/gates.sh" "$MUTDIR/bin/lib/rb/pr.sh"
           cmp -s "$MUTDIR/bin/lib/rb/gates.sh" "$DIR/bin/lib/rb/gates.sh" \
             && cmp -s "$MUTDIR/bin/lib/rb/pr.sh" "$DIR/bin/lib/rb/pr.sh" \
             && cmp -s "$MUTDIR/bin/lib/rb/gates.d/build-stack-adopt.sh" "$DIR/bin/lib/rb/gates.d/build-stack-adopt.sh" \
             && { bad "$1: the sed did not change the gates"; return; }
           cut_blocks "$(rb_all "$MUTDIR" "$T/mut.all.sh")" ;;
  esac
  if "$2" >/dev/null 2>&1; then bad "$1: $2 stayed GREEN on the mutant"; else ok; fi
  LIB_SED=""; CLASS_SED=""
  cut_blocks "$RB_ALL"
}
# M1: bs_try never stacks.
mutant M1 case_C1 lib 's/^        printf .%s\\t%s\\t%s\\n. "\$bbr"/        return 1; &/'
# M2: the depth cap is ignored.
mutant M2 case_C2 lib 's/\[ "\$bd" -ge "\$max" \]/false/'
# M3: an unreadable PR read is taken as "no PR".
mutant M3 case_C7 lib 's/75|\*) return 2 ;; # bs_blocker unreadable/*) return 1 ;;/'
# M4: the kill row is not read.
mutant M4 case_C6 lib 's/\[ "\$v" = 0 \] \&\& return 1 # build_stack.enabled/:/'
# M5: the wake class retargets without checking the PATCH answer.
mutant M5 case_C11 lib 's/if _bs_retarget "\$slug" "\$child" "\$base"; then/if _bs_retarget "$slug" "$child" "$base" || true; then/'
# M6: the class treats an unmerged close as a merge.
mutant M6 case_C5 lib 's/\[ "\$merged" = true \]/true/'
# M7: the adopt fragment adopts nothing.
mutant M7 case_C1 gates 's/^    IFS=\$.\\t. read -r STACK_BASE STACK_PARENT_PR STACK_PARENT_N <<<"\$BSA"$/    :/'
# M10: the plan overlap block never asks bs_try (the production call site).
mutant M10 case_C1 gates 's/if \[ "\$BS_RC" = 0 \]; then/if false; then/'
# M11: the stacked banner loses its Stacked-on line.
mutant M11 case_C1 gates 's/STACK_SECTION=\$(printf .%s\\nStacked-on: #%s\\n. /STACK_SECTION=$(printf "%s" /'
# M12: a landed train member is read as a plain unmerged close.
mutant M12 case_C15 lib 's/\[ "\$merged" != true \] \&\& _bs_train_landed/false \&\& _bs_train_landed/'
# M8: the class accepts any pull_request event.
# M13: a full page is read as the whole list.
mutant M13 case_C16 lib 's/-ge "\$pp" \]; then/-ge "$pp" ] \&\& false; then/'
# M14: the page size ignores build_stacks.list_max.
mutant M14 case_C16 lib 's/-F "per_page=\$pp"/-F per_page=100/'
mutant M8 case_C14 class 's/pull_request\.closed) ;;/pull_request.*) ;;/'
# M18 (T6): the class is no longer on by default (it waits for a class flag).
mutant M18 case_C10 class 's/^wc_stack_default_on() { return 0; }/wc_stack_default_on() { return 1; }/'
# M19 (T6): a merged blocker moves the row but never sends the base PATCH.
mutant M19 case_C4 lib 's/if _bs_retarget "\$slug" "\$child" "\$base"; then/if true; then/'
# M9: the STACK_ON loop guard is gone (C9: the blocker's own branch; C17,
# F2: another branch).
mutant M9 case_C9 lib 's/elif \[ -n "\${STACK_ON:-}" \]; then/elif false; then/'
mutant M15 case_C17 lib 's/elif \[ -n "\${STACK_ON:-}" \]; then/elif false; then/'
# M16 (F2): the own-row `stacked` guard is gone.
mutant M16 case_C18 lib 's/elif \[ "\$own" = stacked \]; then/elif false; then/'
# M17 (F2): the hold deadline is cut per blocker again, not per key.
mutant M17 case_C19 lib 's/\[ "\$rrc" = 0 \] \&\& dl=/[ "$rrc" = 0 ] \&\& [ "$BS_R_BKEY" = "$bkey" ] \&\& dl=/'
# M20 (refute): the stacked row drops the deadline and the re-check count.
mutant M20 case_C20 lib 's/stacked "\$odl" - "\$orc"/stacked - - 0/'
# M21 (refute): only a `held` row keeps its deadline, so a stacked one cuts anew.
mutant M21 case_C20 lib 's/\[ "\$rrc" = 0 \] \&\& dl=/[ "$rrc" = 0 ] \&\& [ "$BS_R_ST" = held ] \&\& dl=/'

echo "overlap-stack (BH-9723): $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
