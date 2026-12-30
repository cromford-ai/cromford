# bin/lib/rb/pr.sh — the PR stage: rebase, tier classification, size posthoc, the migration gate, opening the PR, the phase-7 artifact, and preview QA.
# The body is the VERBATIM text of its former slice of bin/run-build.sh. Since the
# BH-572 cut the driver runs it as a bare `rb_<name>` call, in pipeline order.
# Entry functions, pipeline order: rb_pr
# Reads: ADDED_SQL ALERTS ASSUMPTIONS_SECTION BASE BASEF BASE_MAIN BRANCH BUILD
#   BUILDER_NO_MERGE CHANGED CLOSES_LINE COST_LINE CTX_COMMIT CTX_FRESH CTX_SIG CTX_SYNC
#   DELTA E2E_VERDICT EB_SUBJECT EI_PR_VERDICT EVIDENCE EVIDENCE_BLOCK EVIDENCE_SECTION EVID_MIG
#   EXECUTE_MODEL FIX_MODEL GH_ERR_AT HARNESS HF_LABEL HF_NUM HF_PR HF_SLUG HOTFIX
#   HOTFIX_PREFIX INTENT_RC JOB_ID KEY MERGE_NOTE MIG_FILES MIG_NOTE MIG_SECTION MQ_COM
#   MQ_ENQUEUED MQ_PRNUM NEWERR NF NFLAG NODE_OPTIONS PAT PCF_SLUG PLAN_MODEL PREBASE
#   PREUN PREVIEW_URL PROJECT PR_CREATE_ERR PR_SUBJECT PR_SUBJECTS PR_URL
#   QA_CLERK_SECRET_KEY QA_MODEL QA_TEST_USER_ID RB_HEAP RB_HEAP_SRC RB_MAIN RB_MAIN_S
#   RB_MB RB_MB_S RB_RC REPRO_RC REVIEW_MODEL RH_N RH_NEW RH_PRE RH_UN RH_UNEW RH_UPRE RM
#   SECRET SG_ENFORCE SG_SWITCH_SRC SHA SLUG SPEC_LINE SP_BOUND SP_ENFORCE SP_FILES
#   SP_LIMITS SP_LINES SP_MAXL SP_OUT SR_ANS SR_HEAD SR_MERGED_AT SR_PARENT SR_PROVEN
#   SR_RC SR_SLUG SR_STATE SR_TIP SR_UNSTACKED SR_URL SR_WHY STACK_ON STACK_PARENT_PR
#   SPEC_CHANGES_SECTION STACK_SECTION TAMPER_RC TC_INCONCLUSIVE TC_OK TIER TIER_HIT TIER_HITS TMPDIR TSC_FLAGS
#   TSC_HEAP_MB T_PR T_QA T_REBASE T_TIER UN_BASEF UN_HOW UN_NEWERR UN_TC UN_TSC_FLAGS
#   UN_VERIFIED UN_WHYNOT VERDICT_PROV VERDICT_RSHA VERDICT_WORD VERIFY_LINE WHAT_BASE
#   WHAT_LIST WHAT_MB WHY_EXCERPT WP_RC WP_WHY WT _ _ASSUM _CL_ISSUE _PRM _SPECC
#   CALLERS_SECTION CK_CONF_WARN CK_MAX_LINES
# Writes: ADDED_SQL ASSUMPTIONS_SECTION BASE BASEF CHANGED CLOSES_LINE COST_LINE DELTA DIFF_NOTE
#   EB_SUBJECT EVIDENCE EVIDENCE_SECTION EVID_MIG GH_ERR_AT HF_LABEL HF_NUM HF_PR HF_SLUG
#   HOTFIX HOTFIX_PREFIX IFS MERGE_NOTE MIG_FILES MIG_NOTE MIG_SECTION MQ_COM MQ_ENQUEUED
#   MQ_PRNUM NEWERR NFLAG NODE_OPTIONS PAT PCF_SLUG PREBASE PREUN PR_CREATE_ERR PR_SUBJECT
#   PR_SUBJECTS PR_URL RB_MAIN RB_MAIN_S RB_MB RB_MB_S RB_RC REBASE_NOTE RH_N RH_PRE RH_UN
#   RH_UPRE SHA SIZE_NOTE SLUG SP_BOUND SP_ENFORCE SP_FILES SP_LIMITS SP_LINES SP_MAXL
#   SP_OUT SR_ANS SR_PARENT SR_PROVEN SR_RC SR_SLUG SR_STATE SR_TIP SR_UNSTACKED SR_WHY
#   SPEC_CHANGES_SECTION STACK_NOTE STACK_SECTION TC_INCONCLUSIVE TC_OK TIER TIER_HITS TSC_FLAGS T_PR T_QA
#   T_REBASE T_TIER UN_BASEF UN_HOW UN_NEWERR UN_TC UN_TSC_FLAGS UN_WHYNOT VERDICT_PROV
#   VERDICT_RSHA VERDICT_WORD VERIFY_LINE WHAT_BASE WHAT_LIST WHAT_MB WHY_EXCERPT WP_RC WP_WHY _ASSUM _SPECC
#   _CL_ISSUE
#   CALLERS_SECTION CK_BASE CK_RC CK_SUM RB_BUILT_SHA
#   SQUASH_OK TBR_DETAIL TBR_OLD TBR_PUBLISHED TBR_REMOTE TBR_SLUG TBR_VERDICT
#   MNR_OUT MNR_RC MNR_SECTION PREPR_SECTION _MNR_L
#   PV_SC_N0 _PV_RC PV_TC_RUNS PV_STOP_RED PV_STOP_CNR PV_RUNS PV_CNR_MAX PV_FILE PV_CLASS QA_UI
# shellcheck shell=bash

rb_pr() {
# --- Rebase onto latest main before the PR (2026-08-17, the #318 class) ------
# A 1-2h execute means main moves mid-build: #318 was cut at 22:29Z, #316
# merged mid-flight, and #318 arrived DIRTY — a full rebuild to recover. So:
# fetch, and if main moved, rebase THIS branch onto origin/$BASE now, then
# mechanically re-typecheck (a clean rebase can still break semantically).
# Conflict -> abort the rebase and say so LOUDLY in RESULT/PR (the old
# behavior, minus the surprise). Typecheck fail -> reset to the pre-rebase
# head and say that instead. Never silently ship a base older than claimed.
#
# SERIAL EDGE, and the hardest one in the file: this block REWRITES the
# worktree. Nothing that reads the tree may run beside it, which is why the
# read-only lane is joined on the line above rather than here.
# >>> stack recheck
# THE PARENT CAN VANISH MID-BUILD (#574). The stack was settled ONCE, at build
# start (`# >>> stacked child builds`), by a fetch that succeeded. A build takes
# tens of minutes: project-5 #1663's PR merged at 16:30Z, GitHub deleted
# ticket/TK-1663, and the child's `gh pr create --base ticket/TK-1663` at 16:49Z
# had no base left to point at. Nothing between those two moments re-asked.
# The rebase below cannot notice either — its fetch ends in `|| true`, so a
# fetch that failed because the branch is GONE leaves the stale
# refs/remotes/origin/<parent> in place, the rev-parse == merge-base test reads
# "the parent has not moved", and the child ships a base nobody has: which is
# also exactly how that child re-added a file its parent had deleted.
#
# `ls-remote` and not `fetch`, because only ls-remote gives the three-way answer
# the decision needs: rc 0 present, rc 2 absent, rc 128 origin unreachable.
# A fetch cannot tell "gone" from "network", and unstacking onto main because of
# a network blip would rebase a child off a parent that is still alive.
if [ -n "${STACK_ON:-}" ]; then
  SR_RC=0
  git ls-remote --exit-code --heads origin "$STACK_ON" >/dev/null 2>&1 || SR_RC=$?
  if [ "$SR_RC" = 0 ]; then
    : # The parent is alive. The rebase block below fetches it and rebases onto
      # its CURRENT head, which is the other half of the ticket.
  elif [ "$SR_RC" != 2 ]; then
    # Not an answer, an outage. Stay stacked — today's behaviour — and if the
    # branch really was gone, the create below fails honestly and says so.
    echo "$(STAMP) [$PROJECT/$KEY] stack recheck: could not probe origin for $STACK_ON (git ls-remote rc $SR_RC) — staying stacked on it" >> "$BUILD/pipeline.log"
  else
    # GONE. Only a MERGED parent PR may unstack this child: main contains the
    # parent's work, so dropping the parent's commits loses nothing. A parent
    # closed unmerged, an unanswerable `gh`, or a PR on some OTHER branch that
    # merely starts with the parent's name (ticket/TK-611-r2) all escalate
    # instead — `rebase --onto` is irreversible inside this build, and an
    # unproven merge would ship a child whose base is missing.
    SR_PARENT="$STACK_ON"
    SR_SLUG=$(git remote get-url origin | sed -E 's#(git@github.com:|https://github.com/)##; s#\.git$##')
    SR_ANS=$(gh pr list -R "$SR_SLUG" --head "$SR_PARENT" --state all --json url,state,mergedAt,headRefName -q '.[0] | "\(.state // "")\t\(.url // "")\t\(.mergedAt // "")\t\(.headRefName // "")"' 2>/dev/null)   # gh-guard-allow: read not converted by BH-770.1; #770 tracks it
    # One read, not four `cut`s: cut with no delimiter in the line echoes the
    # WHOLE line back for every field, so a one-word answer from a broken gh
    # would arrive as a non-empty mergedAt AND a matching headRefName.
    SR_STATE=""; SR_URL=""; SR_MERGED_AT=""; SR_HEAD=""
    IFS=$'\t' read -r SR_STATE SR_URL SR_MERGED_AT SR_HEAD <<< "$SR_ANS" || true
    SR_UNSTACKED=0
    SR_PROVEN=0
    if [ "$SR_HEAD" = "$SR_PARENT" ] && { [ -n "$SR_MERGED_AT" ] || [ "$SR_STATE" = MERGED ]; }; then
      SR_PROVEN=1
      git fetch origin "+refs/heads/$BASE_MAIN:refs/remotes/origin/$BASE_MAIN" --quiet 2>/dev/null || true
      # The parent's tip AS THIS CHILD KNOWS IT is the merge-base: everything
      # below it belongs to the parent, everything above it is this ticket's.
      SR_TIP=$(git merge-base "refs/remotes/origin/$SR_PARENT" HEAD 2>/dev/null || true)
      PREUN=$(git rev-parse HEAD)
      # Head-bound approval: measured here, CARRIED ONLY IF SOMETHING VERIFIES
      # the rebased tree (below). The distance is only meaningful while the
      # reviewed sha is still on this branch, so it is measured against PREUN
      # and refused otherwise — a half-resolved mapping would let the
      # head-bound gate see LESS drift than there is, which is the one way this
      # block could make the pipeline blinder than it was.
      RH_UPRE=$(cat "$BUILD/review-head" 2>/dev/null || true)
      RH_UN=""
      [ -n "$RH_UPRE" ] && git merge-base --is-ancestor "$RH_UPRE" "$PREUN" 2>/dev/null \
        && RH_UN=$(git rev-list --count "$RH_UPRE".."$PREUN" 2>/dev/null || true)
      if [ -z "$SR_TIP" ]; then
        # Nothing was rewritten: no merge-base with the parent's remote ref, so
        # there is no honest `--onto` point. Said in its own words, because
        # "CONFLICTED" here would describe a rebase that never ran.
        echo "$(STAMP) [$PROJECT/$KEY] unstack from $SR_PARENT: could not resolve the parent's tip in this checkout (no merge-base with refs/remotes/origin/$SR_PARENT) — nothing was rewritten, staying stacked" >> "$BUILD/pipeline.log"
      elif git rebase --onto "refs/remotes/origin/$BASE_MAIN" "$SR_TIP" >> "$BUILD/pipeline.log" 2>&1; then
        # A CLEAN REBASE IS NOT A VERIFIED ONE. This moves the child off the
        # parent's branch onto a main that has also gained every other PR that
        # landed while this build ran — a BIGGER base change than the pre-PR
        # rebase below, which typechecks before it dares carry the approval
        # ("a clean rebase can still break semantically"). Same bar here, for
        # the same reason: red means reset and escalate, never a tier-1
        # auto-merge on an approval rebound to a tree nothing compiled.
        UN_TC=1; UN_VERIFIED=0; UN_HOW="this repo has no typecheck to run"
        UN_TSC_FLAGS=""; [ -f tsconfig.build.json ] && UN_TSC_FLAGS="-p tsconfig.build.json"
        if [ -f tsconfig.build.json ] || [ -f tsconfig.json ]; then
          UN_HOW="typecheck green"; UN_VERIFIED=1
          timeout 900 npx tsc $UN_TSC_FLAGS --noEmit > "$BUILD/unstack-tsc.txt" 2>&1 || UN_TC=0
          cat "$BUILD/unstack-tsc.txt" >> "$BUILD/pipeline.log"
          # Baseline-aware for the same reason the rebase below is: an error
          # main already had is main's, not this unstack's damage. No cached
          # baseline = the strict reading stands (fail closed).
          if [ "$UN_TC" = 0 ]; then
            UN_BASEF="$HARNESS/state/tsc-baseline-$PROJECT.txt"
            if [ -s "$UN_BASEF" ] && [ "$(find "$UN_BASEF" -mmin -240 2>/dev/null | wc -l)" -gt 0 ]; then
              UN_NEWERR=$(grep "error TS" "$BUILD/unstack-tsc.txt" | sort -u | comm -13 "$UN_BASEF" - | wc -l)
              if [ "$UN_NEWERR" -eq 0 ]; then
                UN_TC=1; UN_HOW="typecheck red but zero NEW errors vs the $PROJECT baseline"
                echo "$(STAMP) [$PROJECT/$KEY] unstack typecheck red but zero NEW errors vs the $PROJECT baseline — accepting" >> "$BUILD/pipeline.log"
              fi
            fi
          fi
        fi
        if [ "$UN_TC" = 1 ]; then
          SR_UNSTACKED=1
          BASE="$BASE_MAIN"; STACK_ON=""
          STACK_NOTE=" | UNSTACKED from $SR_PARENT (its PR ${SR_URL:-url not resolved} merged and the branch was deleted mid-build) — rebased onto $BASE_MAIN and this PR targets $BASE_MAIN"
          # THE APPROVAL MOVES ONLY WITH THE PROOF. A typecheck actually ran and
          # passed, so the reviewed tree is carried across by DISTANCE the way
          # the pre-PR rebase does it: `rebase --onto` preserves this child's own
          # commit count, so the commit RH_UN back from the new head holds the
          # tree the reviewer read. With NO typecheck in this repo nothing has
          # read this tree on this base, so the file is left alone and the
          # head-bound gate re-runs the suite and buys one re-review — fail
          # toward being read, which is also what keeps the released stacked
          # merge-hold from turning into an unreviewed tier-1 merge.
          if [ "$UN_VERIFIED" = 1 ] && [ -n "$RH_UPRE" ] && [ -n "$RH_UN" ]; then
            if [ "$RH_UN" = 0 ]; then
              git rev-parse HEAD > "$BUILD/review-head"
            elif RH_UNEW=$(git rev-parse --verify -q "HEAD~$RH_UN" 2>/dev/null); then
              echo "$RH_UNEW" > "$BUILD/review-head"
            else
              echo "$(STAMP) [$PROJECT/$KEY] unstack: could not map the reviewed head ${RH_UPRE:0:8} (~$RH_UN) across it — the head-bound gate will re-review" >> "$BUILD/pipeline.log"
            fi
          elif [ -n "$RH_UPRE" ]; then
            if [ "$UN_VERIFIED" = 1 ]; then
              UN_WHYNOT="the reviewed sha is not on this branch any more, so no distance describes where it went"
            else
              UN_WHYNOT="$UN_HOW, so nothing has read this tree on $BASE_MAIN"
            fi
            echo "$(STAMP) [$PROJECT/$KEY] unstack: the approval stays bound to ${RH_UPRE:0:8} — $UN_WHYNOT, and the head-bound gate re-runs the suite and buys one re-review" >> "$BUILD/pipeline.log"
          fi
          echo "$(STAMP) [$PROJECT/$KEY] UNSTACKED from $SR_PARENT: its PR ${SR_URL:-url not resolved} merged and origin deleted the branch mid-build — rebased $BRANCH onto $BASE_MAIN ($(git rev-parse --short "refs/remotes/origin/$BASE_MAIN")) + $UN_HOW, and the PR targets $BASE_MAIN" >> "$BUILD/pipeline.log"
        else
          git reset --hard "$PREUN" >> "$BUILD/pipeline.log" 2>&1 || true
          echo "$(STAMP) [$PROJECT/$KEY] unstack from $SR_PARENT onto $BASE_MAIN typechecked RED — reset to $(git rev-parse --short HEAD), still stacked" >> "$BUILD/pipeline.log"
        fi
      else
        git rebase --abort >> "$BUILD/pipeline.log" 2>&1 || true
        git reset --hard "$PREUN" >> "$BUILD/pipeline.log" 2>&1 || true
        echo "$(STAMP) [$PROJECT/$KEY] unstack from $SR_PARENT CONFLICTED — aborted and reset to $(git rev-parse --short HEAD), still stacked" >> "$BUILD/pipeline.log"
      fi
    fi
    if [ "$SR_UNSTACKED" = 0 ]; then
      # WHY it could not unstack is two different facts, and the log has to say
      # which: a parent nobody could prove merged, or a parent that IS merged
      # whose rebase this build refused (conflict, red typecheck, no tip). The
      # second one reading "not provably merged (state MERGED)" is the log
      # contradicting itself in the exact state an operator is reading it to
      # understand.
      if [ "$SR_PROVEN" = 1 ]; then
        SR_WHY="gone from origin and its PR ${SR_URL:-url not resolved} IS merged, but this build could not rebase $BRANCH onto $BASE_MAIN (the line above says which step refused)"
      else
        SR_WHY="gone from origin and not provably merged (state ${SR_STATE:-unknown})"
      fi
      # ONE actionable line, because a build that needs a decision this box
      # cannot make has to say so where a human reads it.
      echo "$(STAMP) [$PROJECT/$KEY] STACK PARENT GONE: $SR_PARENT was deleted from origin mid-build and this build could not unstack $BRANCH from it — parent PR ${SR_URL:-none found} state ${SR_STATE:-unknown}, merged ${SR_MERGED_AT:-no}. The PR create will fail against the missing base. A human decides: rebase $BRANCH onto $BASE_MAIN and open it there, or close the ticket." >> "$ALERTS"
      echo "$(STAMP) [$PROJECT/$KEY] stack parent $SR_PARENT is $SR_WHY — escalated to ALERTS, staying on the missing base so the create fails honestly" >> "$BUILD/pipeline.log"
    fi
  fi
fi
# <<< stack recheck

# >>> ticket branch resume (BH-7946)
# A BRANCH THAT APPEARED ON ORIGIN AFTER THE CUT. The TAKEN check at the cut
# (bin/lib/rb/gates.sh) reads the remote once. When another writer creates the
# same ticket/<key> while this build runs, the push below leases on "new" and
# the remote refuses it: BH-7519 (a Mac session, PR #7852) and TK-1556 were held
# for a human that way. So, when the lease would be "new", read the remote name
# once (bin/lib/ticket-branch-resume.sh). `own` (every commit names this ticket,
# no open PR): the build moves onto that branch, the update below MERGES the
# base into it, the typecheck and the pre-push gate verify it, and the push is a
# fast-forward. `ancestor`: the remote head is already in HEAD, so it is the
# lease. Every other verdict keeps the refusal and names itself in the RESULT.
TBR_VERDICT=""; TBR_REMOTE=""; TBR_DETAIL=""; TBR_PUBLISHED=0
if [ -n "${BRANCH:-}" ] && ! git rev-parse -q --verify "refs/remotes/origin/$BRANCH" >/dev/null 2>&1; then
  # shellcheck source=bin/lib/ticket-branch-resume.sh
  command -v tbr_classify >/dev/null 2>&1 || { [ -r "$HARNESS/bin/lib/ticket-branch-resume.sh" ] && . "$HARNESS/bin/lib/ticket-branch-resume.sh" 2>/dev/null; }
  if ! command -v tbr_classify >/dev/null 2>&1; then
    echo "$(STAMP) [$PROJECT/$KEY] BRANCH-CHECK skipped: bin/lib/ticket-branch-resume.sh is not loaded — $BRANCH is pushed with lease new, as before (BH-7946)" >> "$BUILD/pipeline.log"
  else
    GH_LIVE
    TBR_SLUG="${GH_AUTH_SLUG:-}"
    [ -n "$TBR_SLUG" ] || TBR_SLUG=$(git remote get-url origin 2>/dev/null | sed -E 's#(git@github.com:|https://([^@/]*@)?github.com/)##; s#\.git$##')
    IFS=$'\t' read -r TBR_VERDICT TBR_REMOTE TBR_DETAIL <<<"$(tbr_classify "$BRANCH" "$KEY" "origin/$BASE" "$TBR_SLUG" 2>>"$BUILD/pipeline.log")" || true
    [ -n "$TBR_VERDICT" ] || { TBR_VERDICT=unreadable; TBR_DETAIL="no-answer"; }
    case "$TBR_VERDICT" in
      own)
        if TBR_OLD=$(tbr_resume "$BRANCH" "$TBR_REMOTE" "$KEY" 2>>"$BUILD/pipeline.log"); then
          TBR_PUBLISHED=1; SQUASH_OK=0
          echo "$(STAMP) [$PROJECT/$KEY] BRANCH-CHECK own $BRANCH remote=$TBR_REMOTE $TBR_DETAIL — resumed: $BRANCH now starts from origin/$BRANCH, and this build's head $TBR_OLD is kept at refs/harness/superseded/$KEY" >> "$BUILD/pipeline.log"
          PREPR_SECTION="${PREPR_SECTION:-}"$'\n## Resumed from an existing branch\n\n'"\`$BRANCH\` was already on origin at \`$TBR_REMOTE\` with no open PR, and every commit on it names $KEY ($TBR_DETAIL). This build resumed that branch and merged \`origin/$BASE\` into it, so the push is a fast-forward. This build's own head \`$TBR_OLD\` is kept at \`refs/harness/superseded/$KEY\` on the build machine and is not pushed. The approval of that head does not carry: the head-bound gate re-reviews this one."$'\n'
        else
          echo "$(STAMP) [$PROJECT/$KEY] BRANCH-CHECK own $BRANCH remote=$TBR_REMOTE $TBR_DETAIL — resume FAILED, HEAD stays $(git rev-parse --short HEAD 2>/dev/null); the push leases on new" >> "$BUILD/pipeline.log"
        fi ;;
      ancestor)
        git update-ref "refs/remotes/origin/$BRANCH" "$TBR_REMOTE" 2>>"$BUILD/pipeline.log" && TBR_PUBLISHED=1
        echo "$(STAMP) [$PROJECT/$KEY] BRANCH-CHECK ancestor $BRANCH remote=$TBR_REMOTE — the remote head is already in HEAD; it is the lease" >> "$BUILD/pipeline.log" ;;
      *)
        echo "$(STAMP) [$PROJECT/$KEY] BRANCH-CHECK $TBR_VERDICT $BRANCH remote=${TBR_REMOTE:-none} ${TBR_DETAIL}" >> "$BUILD/pipeline.log" ;;
    esac
  fi
fi
# <<< ticket branch resume

# >>> prepr verify lib (BH-9434)
# No PR on an unverified head: the suite on the final head, a retry of a
# typecheck that did not finish, and the self-check stop (bin/lib/prepr-verify.sh).
# No lib on the box: every call below is skipped and the build runs as before.
# shellcheck source=bin/lib/prepr-verify.sh
command -v pv_block >/dev/null 2>&1 || { [ -r "$HARNESS/bin/lib/prepr-verify.sh" ] && . "$HARNESS/bin/lib/prepr-verify.sh" 2>/dev/null; }
# <<< prepr verify lib (BH-9434)

# >>> pre-pr rebase
T_REBASE=$(STAGE_START)
# STACKED (2026-09-14): $BASE is the parent's branch, so this is a rebase onto
# the PARENT, never onto main — the child's PR must keep showing only the
# child's diff. The refspec is explicit for the same single-branch-clone reason
# the worktree setup gives: a plain `git fetch origin <parent>` lands in
# FETCH_HEAD and leaves refs/remotes/origin/<parent> stale, which would rebase
# onto the parent as it looked when this build started rather than as it is.
REBASE_NOTE=""
# >>> rebase fetch (BH-9406)
# THE FETCH FAILS CLOSED (BH-9406, TK-3738). It was `|| true`: a fetch that
# failed left origin/$BASE stale, the verify below read that as "main did not
# move", and the PR opened on outdated code. Now it is retried, and a fetch that
# never lands ends the build BUILD_DEFERRED with no PR (the branch is already on
# origin from PUSH_BRANCH; the pool reap requeues the deferral).
# THE KNOBS ARE SETTINGS ROWS (worker/jobs/schema.d/202611110257-bh-9406-rebase-verify-knobs.sql):
#   rebase_verify.mode.<project>, then rebase_verify.mode = block (default) |
#     note (the old fail-open fetch and the old notes). Unreadable or any other
#     value is block.
#   rebase_verify.fetch_attempts = 1..10, code fallback 3.
#   rebase_verify.fetch_sleep_s  = 0..120, code fallback 10.
# A value that is not a number in range is the fallback.
rv_knob() { # rv_knob <key> <min> <max> <fallback>  -> prints the integer
  local v=""
  command -v setting_get >/dev/null 2>&1 && v=$(setting_get "$1" 2>/dev/null) || v=""
  v=$(printf '%s' "$v" | tr -d '[:space:]')
  case "$v" in ''|*[!0-9]*) echo "$4"; return 0 ;; esac
  v=$((10#$v))
  if [ "$v" -lt "$2" ] || [ "$v" -gt "$3" ]; then echo "$4"; else echo "$v"; fi
}
RV_MODE=block
if command -v setting_get >/dev/null 2>&1; then
  _RV_V=$(setting_get "rebase_verify.mode.$PROJECT" 2>/dev/null) || _RV_V=$(setting_get rebase_verify.mode 2>/dev/null) || _RV_V=block
  case "$(printf '%s' "$_RV_V" | tr 'A-Z' 'a-z' | tr -d '[:space:]')" in note) RV_MODE=note ;; esac
fi
RV_FETCH_N=$(rv_knob rebase_verify.fetch_attempts 1 10 3)
RV_FETCH_SLEEP=$(rv_knob rebase_verify.fetch_sleep_s 0 120 10)
RV_FETCH_OK=0; _rv_i=0
while [ "$_rv_i" -lt "$RV_FETCH_N" ]; do
  _rv_i=$((_rv_i+1))
  if [ -n "$STACK_ON" ]; then
    git fetch origin "+refs/heads/$BASE:refs/remotes/origin/$BASE" --quiet 2>>"$BUILD/pipeline.log" && { RV_FETCH_OK=1; break; }
  else
    git fetch origin "$BASE" --quiet 2>>"$BUILD/pipeline.log" && { RV_FETCH_OK=1; break; }
  fi
  echo "$(STAMP) [$PROJECT/$KEY] rebase fetch attempt $_rv_i/$RV_FETCH_N of origin/$BASE failed (BH-9406)" >> "$BUILD/pipeline.log"
  [ "$_rv_i" -lt "$RV_FETCH_N" ] && sleep "$RV_FETCH_SLEEP"
done
if [ "$RV_FETCH_OK" = 0 ]; then
  if [ "$RV_MODE" = block ]; then
    echo "$(STAMP) [$PROJECT/$KEY] rebase fetch of origin/$BASE failed $RV_FETCH_N time(s) — BUILD_DEFERRED, no PR opened on an unverified base (BH-9406)" >> "$BUILD/pipeline.log"
    declare -F PUSH_BRANCH >/dev/null && PUSH_BRANCH rebase-fetch
    RESULT "BUILD_DEFERRED rebase-fetch: git fetch of origin/$BASE failed $RV_FETCH_N time(s) — the branch is pushed, no PR opened"
    exit 3
  fi
  echo "$(STAMP) [$PROJECT/$KEY] rebase fetch of origin/$BASE failed $RV_FETCH_N time(s) — rebase_verify.mode note, going on with the local origin/$BASE (BH-9406)" >> "$BUILD/pipeline.log"
fi
# <<< rebase fetch (BH-9406)
# >>> rebase verify
# BH-575 / BH-9435: the heap this verify typecheck runs at. A project whose tsc
# needs more than Node's default aborted here at 134 before printing a single
# diagnostic. The resolver lives in bin/lib/tsc-heap.sh (shared with
# bin/rebase-train.sh): the row lane.fly-pool.<project>.tsc_heap_mb, then the
# env TSC_HEAP_MB, then 70% of RAM capped at 12288 (a repo workflow's heap only
# when it is larger), 6144 when RAM is unreadable. A missing lib is that last
# fallback, so the verify still runs.
# shellcheck source=bin/lib/tsc-heap.sh
command -v rebase_tsc_heap >/dev/null 2>&1 || . "$HARNESS/bin/lib/tsc-heap.sh" 2>/dev/null \
  || rebase_tsc_heap() { echo "6144 fallback"; }
# rebase_typecheck — the typecheck of the updated HEAD (BH-575 classification).
# Sets TC_OK (1 green or no TS repo, 0 not), TC_INCONCLUSIVE (why it did not
# finish, empty for a real answer), RB_HEAP, RB_HEAP_SRC, RB_RC, TSC_FLAGS and
# writes $BUILD/rebase-tsc.txt. The gate below (BH-9406) re-runs it after a fix
# round, so there is one classification, not two copies of it.
rebase_typecheck() {
  TC_OK=1
  TC_INCONCLUSIVE=""
  TSC_FLAGS=""; [ -f tsconfig.build.json ] && TSC_FLAGS="-p tsconfig.build.json"
  if [ -f tsconfig.build.json ] || [ -f tsconfig.json ]; then
    read -r RB_HEAP RB_HEAP_SRC <<<"$(rebase_tsc_heap "$PROJECT")"
    echo "$(STAMP) [$PROJECT/$KEY] rebase typecheck at heap ${RB_HEAP}MB (source: $RB_HEAP_SRC)" >> "$BUILD/pipeline.log"
    # BH-575: append, never clobber — a later --max-old-space-size wins in V8,
    # so whatever the build environment already asked for survives.
    NODE_OPTIONS="${NODE_OPTIONS:-} --max-old-space-size=$RB_HEAP" \
      timeout 900 npx tsc $TSC_FLAGS --noEmit > "$BUILD/rebase-tsc.txt" 2>&1
    RB_RC=$?
    cat "$BUILD/rebase-tsc.txt" >> "$BUILD/pipeline.log"
    # BH-575: a tsc that CRASHED did not say no. `|| TC_OK=0` collapsed a V8
    # abort (>=128), a SIGKILL, a `timeout` (124) and an npx that could not
    # find tsc into "typechecks red", and the PR was parked on a sentence
    # nobody could check. Red is an exit with `error TS` diagnostics in it;
    # everything else is INCONCLUSIVE — neither green nor red, and said so.
    if [ "$RB_RC" != 0 ]; then
      TC_OK=0
      if [ "$RB_RC" = 124 ]; then
        TC_INCONCLUSIVE="tsc exit 124 (timeout 900s)"
      elif [ "$RB_RC" -ge 128 ] || ! grep -qE 'error TS[0-9]+' "$BUILD/rebase-tsc.txt"; then
        TC_INCONCLUSIVE="tsc exit $RB_RC with no diagnostics at heap ${RB_HEAP}MB"
      fi
    fi
    # Baseline-aware (2026-08-20, the #578/#579 park class): a red typecheck
    # whose every error line ALREADY exists on origin/$BASE is main's own
    # baseline, not this rebase's damage — the train learned this first;
    # its 4h-cached baseline file is reused here. No baseline cached = the
    # old strict behavior stands (fail closed).
    # An inconclusive run has no error lines to diff, so the baseline branch
    # is skipped for it (BH-575) — accepting a crash as "zero new errors"
    # would be the same false green from the other side.
    if [ "$TC_OK" = 0 ] && [ -z "$TC_INCONCLUSIVE" ]; then
      BASEF="$HARNESS/state/tsc-baseline-$PROJECT.txt"
      if [ -s "$BASEF" ] && [ "$(find "$BASEF" -mmin -240 2>/dev/null | wc -l)" -gt 0 ]; then
        NEWERR=$(grep "error TS" "$BUILD/rebase-tsc.txt" | sort -u | comm -13 "$BASEF" - | wc -l)
        if [ "$NEWERR" -eq 0 ]; then
          TC_OK=1
          echo "$(STAMP) [$PROJECT/$KEY] rebase typecheck red but zero NEW errors vs origin/$BASE baseline — accepting" >> "$BUILD/pipeline.log"
        fi
      fi
    fi
  fi
}
# BH-575: "main moved" is a claim about two shas, so read them once and print
# them in every note. An EMPTY merge-base (a shallow pool clone, unrelated
# histories) also compares unequal to a real sha — the old test read that as a
# move and rebased on the strength of nothing.
RB_MAIN=$(git rev-parse "origin/$BASE" 2>/dev/null || true)
RB_MB=$(git merge-base "origin/$BASE" HEAD 2>/dev/null || true)
RB_MAIN_S=unresolved; [ -n "$RB_MAIN" ] && RB_MAIN_S=$(git rev-parse --short=12 "$RB_MAIN" 2>/dev/null || echo unresolved)
RB_MB_S=unresolved;   [ -n "$RB_MB" ]   && RB_MB_S=$(git rev-parse --short=12 "$RB_MB" 2>/dev/null || echo unresolved)
if [ -n "$RB_MAIN" ] && [ -n "$RB_MB" ] && [ "$RB_MAIN" != "$RB_MB" ]; then
  PREBASE=$(git rev-parse HEAD)
  # Head-bound approval (SDLC item 1): where the reviewed head sits relative to
  # HEAD, measured BEFORE the rebase rewrites every sha on the branch. The
  # security and refuter fix rounds commit ABOVE this line, so by the time we
  # get here review-head is usually an ANCESTOR of HEAD rather than HEAD itself
  # — matching on equality alone left the file pointing at a sha the rebase
  # orphaned, and the gate below then counted main's whole merged history as
  # this build's unreviewed drift.
  # >>> head-bound rebase measure
  RH_PRE=$(cat "$BUILD/review-head" 2>/dev/null || true)
  RH_N=""
  [ -n "$RH_PRE" ] && RH_N=$(git rev-list --count "$RH_PRE".."$PREBASE" 2>/dev/null || true)
  # <<< head-bound rebase measure
  # NEVER REWRITE A PUBLISHED PARENT (BH-5234). A branch already on origin that
  # open PRs are stacked on would leave them carrying its old commits if it were
  # rebased (#5010 under #5053), and bin/lib/hold-push.sh refuses that push. So
  # it takes origin/$BASE by MERGE: the published head stays an ancestor, the
  # reviewed head too (nothing to carry — bin/lib/patch-same.sh rebinds a clean
  # main merge), and the children are not touched. Children that cannot be read
  # merge as well: a merge is always safe, a blind rebase is not.
  RB_UPDATE=rebase; RB_KIDS=""
  # A branch this build RESUMED or found published (`# >>> ticket branch
  # resume`, BH-7946) is never rewritten either: it merges, children or not.
  if [ "${TBR_PUBLISHED:-0}" = 1 ]; then
    RB_UPDATE=merge
  elif [ -n "${BRANCH:-}" ] && git rev-parse -q --verify "refs/remotes/origin/$BRANCH" >/dev/null 2>&1; then
    # shellcheck source=bin/lib/stale-parent.sh
    command -v sp_open_children >/dev/null 2>&1 || . "$HARNESS/bin/lib/stale-parent.sh" 2>/dev/null
    RB_SLUG="${GH_AUTH_SLUG:-}"
    [ -n "$RB_SLUG" ] || RB_SLUG=$(git remote get-url origin 2>/dev/null | sed -E 's#(git@github.com:|https://([^@/]*@)?github.com/)##; s#\.git$##')
    if ! command -v sp_open_children >/dev/null 2>&1; then
      RB_UPDATE=merge; RB_KIDS="unreadable: bin/lib/stale-parent.sh is not loaded"
    elif RB_KIDS=$(sp_open_children "$RB_SLUG" "$BRANCH"); then
      # shellcheck disable=SC2086 # one number a line, split on purpose
      [ -n "$RB_KIDS" ] && { RB_UPDATE=merge; RB_KIDS=$(printf '#%s ' $RB_KIDS); RB_KIDS="${RB_KIDS% }"; }
    else
      RB_UPDATE=merge; RB_KIDS="unreadable: $RB_KIDS"
    fi
  fi
  if [ "$RB_UPDATE" = merge ]; then
    RH_N=""
    if [ "${TBR_PUBLISHED:-0}" = 1 ]; then
      echo "$(STAMP) [$PROJECT/$KEY] pre-PR update by MERGE: $BRANCH is already on origin (BH-7946) — merging origin/$BASE so the push is a fast-forward" >> "$BUILD/pipeline.log"
    else
      echo "$(STAMP) [$PROJECT/$KEY] pre-PR update by MERGE: $BRANCH has open stacked children ($RB_KIDS) — merging origin/$BASE rather than rewriting a published parent" >> "$BUILD/pipeline.log"
    fi
    RB_ABORT=(merge --abort); RB_DID="merged origin/$BASE into $BRANCH"
  else
    RB_ABORT=(rebase --abort); RB_DID="rebased onto origin/$BASE"
  fi
  if { if [ "$RB_UPDATE" = merge ]; then git merge --no-edit "origin/$BASE"; else git rebase "origin/$BASE"; fi; } >> "$BUILD/pipeline.log" 2>&1; then
    rebase_typecheck
    command -v pv_tc_retry >/dev/null 2>&1 && pv_tc_retry   # BH-9434: retry a crash once on a clean state
    if [ "$TC_OK" = 1 ]; then
      # Head-bound approval (SDLC item 1): a CLEAN rebase this pipeline performed
      # itself, typechecked green, carries the reviewed tree onto a newer base —
      # it is not a fix commit nobody read. Carry the approval across by the
      # reviewed head's DISTANCE from the old head: a linear rebase preserves
      # the commit count, so the commit RH_N back from the new head holds the
      # same tree the reviewer read, now on the new base. 0 = the head itself.
      # A distance that will not resolve (a rebase that dropped or squashed a
      # commit) LEAVES the file alone and the gate below re-reviews — fail
      # toward being read, never toward silence.
      # >>> head-bound rebase carry
      if [ -n "$RH_PRE" ] && [ -n "$RH_N" ]; then
        if [ "$RH_N" = 0 ]; then
          git rev-parse HEAD > "$BUILD/review-head"
        elif RH_NEW=$(git rev-parse --verify -q "HEAD~$RH_N" 2>/dev/null); then
          echo "$RH_NEW" > "$BUILD/review-head"
        else
          echo "$(STAMP) [$PROJECT/$KEY] rebase: could not map the reviewed head ${RH_PRE:0:8} (~$RH_N) across it — the head-bound gate will re-review" >> "$BUILD/pipeline.log"
        fi
      fi
      # <<< head-bound rebase carry
      echo "$(STAMP) [$PROJECT/$KEY] $RB_DID (base=$RB_MB_S main=$RB_MAIN_S) + typecheck green" >> "$BUILD/pipeline.log"
    else
      git reset --hard "$PREBASE" >> "$BUILD/pipeline.log" 2>&1
      if [ -n "$TC_INCONCLUSIVE" ]; then
        REBASE_NOTE=" | REBASE_VERIFY_INCONCLUSIVE: main moved (base=$RB_MB_S main=$RB_MAIN_S) but the rebase typecheck did not finish — $TC_INCONCLUSIVE — PR is based on the older main, rebase unverified"
        echo "$(STAMP) [$PROJECT/$KEY] rebase onto origin/$BASE typecheck INCONCLUSIVE ($TC_INCONCLUSIVE) — reset to pre-rebase head, not claiming red" >> "$BUILD/pipeline.log"
      else
        REBASE_NOTE=" | REBASE_VERIFY_FAILED: main moved (base=$RB_MB_S main=$RB_MAIN_S) and the rebase typechecks red — PR is based on the older main, needs a fix pass"
        echo "$(STAMP) [$PROJECT/$KEY] rebase onto origin/$BASE typechecked RED — reset to pre-rebase head" >> "$BUILD/pipeline.log"
      fi
    fi
  else
    RB_CONFLICT_PATHS=$(git diff --name-only --diff-filter=U 2>/dev/null | awk 'NR <= 20 { printf "%s ", $0 }')
    git "${RB_ABORT[@]}" >> "$BUILD/pipeline.log" 2>&1 || true
    git reset --hard "$PREBASE" >> "$BUILD/pipeline.log" 2>&1 || true
    REBASE_NOTE=" | REBASE_CONFLICT vs origin/$BASE @$(git rev-parse --short "origin/$BASE") (base=$RB_MB_S main=$RB_MAIN_S) — PR will be DIRTY, needs a rebase/fix pass"
    echo "$(STAMP) [$PROJECT/$KEY] rebase onto origin/$BASE CONFLICTED — aborted, PR ships on older base" >> "$BUILD/pipeline.log"
  fi
elif [ -n "$RB_MAIN" ] && [ -z "$RB_MB" ]; then
  # BH-575: origin/$BASE resolves but shares no history with HEAD. The old test
  # read that as "main moved" and rebased; there is nothing here to rebase onto,
  # so say what is true and leave the branch alone. ($RB_MAIN empty — no ref, a
  # failed fetch — stays what it has always been: nothing happens, nothing is
  # claimed.)
  REBASE_NOTE=" | REBASE_VERIFY_INCONCLUSIVE: merge-base of origin/$BASE and HEAD is unresolvable (base=unresolved main=$RB_MAIN_S) — rebase skipped, PR ships on its original base"
  echo "$(STAMP) [$PROJECT/$KEY] merge-base of origin/$BASE and HEAD is unresolvable (main=$RB_MAIN_S) — rebase skipped, not claiming main moved" >> "$BUILD/pipeline.log"
fi
# <<< rebase verify
# >>> rebase verify gate (BH-9406)
# A CONFLICT or a RED typecheck no longer opens the PR with only a note
# (TK-3738: a DIRTY PR on outdated code). It gets fix rounds on the box: the fix
# model updates the branch onto origin/$BASE itself, resolves, typechecks and
# commits. A round passes only when rebase_recheck reads a clean, complete
# update that typechecks green. No round passes: the worktree goes back to
# PREBASE, nothing is pushed, and the build ends REVIEW_BLOCKED (exit 6) — the
# prepush gate's terminal. An INCONCLUSIVE tsc, an unresolvable merge-base and
# a red the baseline accepts are not gated (BH-575 decided those).
# KNOBS (settings rows, worker/jobs/schema.d/202611110257-bh-9406-rebase-verify-knobs.sql):
#   rebase_verify.mode[.<project>] (read in `# >>> rebase fetch`): note = the old note, no gate.
#   rebase_verify.fix_rounds    = 0..3, code fallback 1.
#   rebase_verify.fix_timeout_s = 60..7200, code fallback 1800.
RV_KIND=""
case "$REBASE_NOTE" in
  *REBASE_CONFLICT*)      RV_KIND=conflict ;;
  *REBASE_VERIFY_FAILED*) RV_KIND=typecheck-red ;;
esac
if [ -n "$RV_KIND" ] && [ "${RV_MODE:-block}" = block ]; then
  RV_ROUNDS=$(rv_knob rebase_verify.fix_rounds 0 3 1)
  RV_TMO=$(rv_knob rebase_verify.fix_timeout_s 60 7200 1800)
  RV_GITDIR=$(git rev-parse --absolute-git-dir 2>/dev/null)
  # rebase_recheck — rc 0 only for a clean, complete update that typechecks
  # green (or INCONCLUSIVE, which keeps its note). Sets RV_WHY on a fail.
  rebase_recheck() {
    RV_WHY=""
    if [ -n "$RV_GITDIR" ] && { [ -e "$RV_GITDIR/MERGE_HEAD" ] || [ -d "$RV_GITDIR/rebase-merge" ] || [ -d "$RV_GITDIR/rebase-apply" ]; }; then RV_WHY="a merge or rebase is still in progress"; return 1; fi
    [ -z "$(git ls-files -u 2>/dev/null)" ] || { RV_WHY="unmerged paths remain"; return 1; }
    git diff --quiet HEAD 2>/dev/null || { RV_WHY="uncommitted changes remain"; return 1; }
    [ "$(git rev-parse HEAD 2>/dev/null)" != "$PREBASE" ] || { RV_WHY="HEAD did not move"; return 1; }
    git merge-base --is-ancestor "$RB_MAIN" HEAD 2>/dev/null || { RV_WHY="origin/$BASE ($RB_MAIN_S) is not in HEAD"; return 1; }
    if [ "$RB_UPDATE" = merge ] && ! git merge-base --is-ancestor "$PREBASE" HEAD 2>/dev/null; then
      RV_WHY="the branch must take origin/$BASE by merge, and the pre-update head is no longer in HEAD"; return 1
    fi
    rebase_typecheck
    command -v pv_tc_retry >/dev/null 2>&1 && pv_tc_retry   # BH-9434
    [ "$TC_OK" = 1 ] || [ -n "$TC_INCONCLUSIVE" ] || { RV_WHY="the typecheck is red"; return 1; }
    return 0
  }
  if [ "$RB_UPDATE" = merge ]; then RV_CMD="git merge --no-edit origin/$BASE"; else RV_CMD="git rebase origin/$BASE"; fi
  if [ "$RV_KIND" = conflict ]; then RV_WHAT="conflicts in: ${RB_CONFLICT_PATHS:-unknown paths}"; else RV_WHAT="typechecks red; the tsc output is in $BUILD/rebase-tsc.txt"; fi
  RV_DONE=0; RV_PASS=0
  while [ "$RV_DONE" -lt "$RV_ROUNDS" ] && command -v CC >/dev/null 2>&1; do
    RV_DONE=$((RV_DONE+1))
    echo "$(STAMP) [$PROJECT/$KEY] rebase verify gate: $RV_KIND vs origin/$BASE -> fix round $RV_DONE/$RV_ROUNDS (BH-9406)" >> "$BUILD/pipeline.log"
    CC fix "${FIX_MODEL:-}" "$RV_TMO" "$BUILD/rebase-fix-run-$RV_DONE.txt" "Branch ${BRANCH:-HEAD} is at $PREBASE. origin/$BASE moved to $RB_MAIN_S, and updating the branch onto it $RV_WHAT. Update the branch with exactly this command: '$RV_CMD'. Resolve every conflict and keep the intent of both sides. Run the typecheck ('npx tsc ${TSC_FLAGS:-} --noEmit' where the repo has a tsconfig) and fix what is red. Commit your work so that no merge or rebase is in progress and the tree is clean. Do NOT push. Never weaken, skip or delete a test to get green." || true
    if rebase_recheck; then
      RV_PASS=1
      if [ -n "${TC_INCONCLUSIVE:-}" ]; then
        REBASE_NOTE=" | REBASE_VERIFY_INCONCLUSIVE: main moved (base=$RB_MB_S main=$RB_MAIN_S) and fix round $RV_DONE updated the branch, but its typecheck did not finish — $TC_INCONCLUSIVE — rebase unverified"
      else
        REBASE_NOTE=""
      fi
      echo "$(STAMP) [$PROJECT/$KEY] rebase fix round $RV_DONE landed: $RV_KIND resolved, HEAD $(git rev-parse --short=12 HEAD) contains origin/$BASE $RB_MAIN_S${TC_INCONCLUSIVE:+ (typecheck INCONCLUSIVE: $TC_INCONCLUSIVE)} (BH-9406)" >> "$BUILD/pipeline.log"
      PREPR_SECTION="${PREPR_SECTION:-}"$'\n## Pre-PR rebase fix round\n\n'"Updating this branch onto \`origin/$BASE\` ($RB_MAIN_S) gave a $RV_KIND. Fix round $RV_DONE on the build box resolved it with \`$RV_CMD\`. The fix commits sit above the reviewed head, so the head-bound gate re-reviews them."$'\n'
      break
    fi
    echo "$(STAMP) [$PROJECT/$KEY] rebase fix round $RV_DONE did not land: $RV_WHY — reset to $(git rev-parse --short=12 "$PREBASE") (BH-9406)" >> "$BUILD/pipeline.log"
    git merge --abort >> "$BUILD/pipeline.log" 2>&1 || true
    git rebase --abort >> "$BUILD/pipeline.log" 2>&1 || true
    git reset --hard "$PREBASE" >> "$BUILD/pipeline.log" 2>&1 || true
  done
  if [ "$RV_PASS" = 0 ]; then
    { echo "kind: $RV_KIND"
      echo "base: origin/$BASE merge-base=$RB_MB_S main=$RB_MAIN_S head=$PREBASE"
      echo "update: $RV_CMD"
      echo "conflict paths: ${RB_CONFLICT_PATHS:-none}"
      echo "fix rounds: $RV_DONE of $RV_ROUNDS${RV_WHY:+ (last: $RV_WHY)}"
      if [ -s "$BUILD/rebase-tsc.txt" ]; then echo "--- rebase-tsc.txt (first 40 lines)"; sed -n '1,40p' "$BUILD/rebase-tsc.txt"; fi
    } > "$BUILD/rebase-verify-block.txt"
    echo "$(STAMP) [$PROJECT/$KEY] rebase verify gate: $RV_KIND vs origin/$BASE not fixed after $RV_DONE fix round(s) — REVIEW_BLOCKED, no PR (BH-9406)" >> "$BUILD/pipeline.log"
    [ -x "$HARNESS/bin/alert-line.sh" ] && "$HARNESS/bin/alert-line.sh" --project "$PROJECT" \
      "[$PROJECT/$KEY] BLOCKED: the pre-PR update onto origin/$BASE gave a $RV_KIND that $RV_DONE fix round(s) did not fix (rebase-verify) (pr)"
    escalate_block "rebase-verify" "Updating the branch onto origin/$BASE ($RB_MAIN_S) gave a $RV_KIND, and $RV_DONE fix round(s) did not fix it. Details: rebase-verify-block.txt."
    RESULT "REVIEW_BLOCKED rebase-verify: $RV_KIND vs origin/$BASE (base=$RB_MB_S main=$RB_MAIN_S) after $RV_DONE fix round(s); see $BUILD/rebase-verify-block.txt"
    exit 6
  fi
fi
# <<< rebase verify gate (BH-9406)
# >>> migration renumber (BH-7365)
# A repo that numbers migrations by hand (migration_renumber.dir.<project>)
# gets a branch-added migration whose number main already took moved above
# main's highest, with its references, in ONE commit (bin/lib/migration-renumber.sh).
# So a PR is never OPENED on a number main took. The commit lands above
# review-head, and the head-bound gate re-reviews it. It never stops the build
# and never calls RESULT: a pipeline.log line per move and a PR-body section.
# A stacked build is skipped: its base is the parent branch, not main.
MNR_SECTION=""
if [ -z "${STACK_ON:-}" ]; then
  # shellcheck source=bin/lib/migration-renumber.sh
  command -v mnr_fix >/dev/null 2>&1 || { [ -r "$HARNESS/bin/lib/migration-renumber.sh" ] && . "$HARNESS/bin/lib/migration-renumber.sh" 2>/dev/null; }
  if command -v mnr_fix >/dev/null 2>&1; then
    # No PR yet: every open PR's number counts (migration_renumber.open_prs).
    MNR_RC=0; MNR_OUT=$(mnr_fix . "origin/$BASE" "$PROJECT" "${BRANCH:-}" 2>>"$BUILD/pipeline.log") || MNR_RC=$?
    case "$MNR_RC" in
      0) if [ -n "$MNR_OUT" ]; then
           while IFS= read -r _MNR_L; do
             echo "$(STAMP) [$PROJECT/$KEY] migration renumbered: $_MNR_L" >> "$BUILD/pipeline.log"
           done <<<"$MNR_OUT"
           MNR_SECTION=$'\n## Migration numbers (BH-7365)\n\n'"$(sed 's/^/- /' <<<"$MNR_OUT")"$'\n'
         fi ;;
      1) echo "$(STAMP) [$PROJECT/$KEY] migration number collision not renumbered: $(tr '\n' ' ' <<<"$MNR_OUT")" >> "$BUILD/pipeline.log"
         MNR_SECTION=$'\n## Migration numbers (BH-7365): not renumbered\n\n'"$(sed 's/^/- /' <<<"$MNR_OUT")"$'\n'"CI and the merge conductor decide this PR's migration number."$'\n' ;;
      *) echo "$(STAMP) [$PROJECT/$KEY] ${MNR_OUT:-migration renumber could not run} — going on unchanged" >> "$BUILD/pipeline.log" ;;
    esac
    # A lock key that is not the file's own is a note in the same section.
    MNR_LOCKS=$(mnr_lock_notes . "origin/$BASE" "$PROJECT" 2>/dev/null)
    if [ -n "$MNR_LOCKS" ]; then
      [ -n "$MNR_SECTION" ] || MNR_SECTION=$'\n## Migration numbers (BH-7365)\n\n'
      MNR_SECTION+="$(sed 's/^/- /' <<<"$MNR_LOCKS")"$'\n'
    fi
    PREPR_SECTION="${PREPR_SECTION:-}${MNR_SECTION}"
  fi
fi
# <<< migration renumber (BH-7365)
# >>> caller check (BH-5791)
# After #4332 merged main, bin/data-lane-apply.sh still read the old pause
# file. So, after the rebase or merge of main above (the final tree), list
# every caller of each interface this diff changes as ported or left alone,
# with a reason, in the PR body (PR_BODY_FOR prints CALLERS_SECTION). Item 13
# of prompts/lead-review-checklist.md tells the lead to check that list.
# It never fails the build and never calls RESULT: one pipeline.log line, and
# a missing lib leaves CALLERS_SECTION empty. CALLER_CHECK_MAX_LINES=0 is off.
CALLERS_SECTION=""
# shellcheck source=bin/lib/caller-check.sh
command -v cc_section >/dev/null 2>&1 || { [ -r "$HARNESS/bin/lib/caller-check.sh" ] && . "$HARNESS/bin/lib/caller-check.sh" 2>/dev/null; }
if ! command -v cc_section >/dev/null 2>&1 || [ ! -x "$HARNESS/bin/caller-check.sh" ]; then
  echo "$(STAMP) [$PROJECT/$KEY] caller check: lib missing on $(hostname) — the PR body lists no callers" >> "$BUILD/pipeline.log"
else
  cc_conf "$PROJECT"
  if [ "$CK_MAX_LINES" = 0 ]; then
    echo "$(STAMP) [$PROJECT/$KEY] caller check: off (CALLER_CHECK_MAX_LINES=0)" >> "$BUILD/pipeline.log"
  else
    CK_BASE=$(git merge-base "origin/$BASE" HEAD 2>/dev/null)
    CK_SUM=$("$HARNESS/bin/caller-check.sh" --repo . --base "${CK_BASE:-unresolved}" --head HEAD \
      --plan "$BUILD/plan.md" --out "$BUILD/callers.txt" 2>>"$BUILD/pipeline.log"); CK_RC=$?
    CALLERS_SECTION=$(cc_section "$BUILD/callers.txt" "$CK_MAX_LINES")
    echo "$(STAMP) [$PROJECT/$KEY] caller check: ${CK_SUM:-no summary} (rc=$CK_RC${CK_CONF_WARN:+, $CK_CONF_WARN})" >> "$BUILD/pipeline.log"
  fi
fi
# <<< caller check (BH-5791)
STAGE_END rebase "$T_REBASE"
# <<< pre-pr rebase

# >>> prepr late
# --- PRE-PR GATE, LATE PASS (BH-2021) ------------------------------------------
# The prepr gate above runs before the review fix rounds and the pre-PR rebase,
# and both can still move the head: #1983's raw rm came in with a review fix
# round and its sigpipe-negative hit with main's newer lint on the rebase. So
# the same gate runs again on the head that is pushed and opened as the PR,
# skipped when that head is the one already judged. The fix turn is shared with
# the first pass; a late fix commit is drift the head-bound gate re-reviews.
# No lib on the box: the first block already logged it, and this is a no-op.
command -v prepr_gate_late >/dev/null 2>&1 && prepr_gate_late . "$BASE" "$BUILD"
# <<< prepr late

# >>> rules pack block
# BH-3513: a rules pack still red after the prepr fix turn stops here, including one
# that went red on the late pass, before the tier/size/migration gates and PR create.
command -v rules_pack_block >/dev/null 2>&1 && rules_pack_block pr
# <<< rules pack block

# --- Tier classification: mechanical gate AND Fable's judgment must both say tier-1 ---
# MEASURED, 2026-09-14, before anything here was touched: bin/size-scope.sh
# --diff on a real project-5 tree is 0.16s, bin/size-threshold.sh 0.007s and
# bin/scope-gate.sh 0.002s. The "~10 minutes of post-review size/scope work"
# is therefore not size or scope work, and backgrounding a 0.16s measurement
# would have bought nothing while putting a git read next to the rebase above.
# So this window is INSTRUMENTED rather than reordered: the STAGE-TIMING lines
# through to the settle name which stage actually holds those minutes, and the
# next pass aims at that instead of at the two scripts whose names were nearest.
T_TIER=$(STAGE_START)
TIER=1
# >>> changed files (BH-7114; tests/evidence-files-base.bh-7114-test.sh drives the tier lines)
# This build's own diff, from its merge base with origin/$BASE. The local $BASE
# ref is shared by every worktree and stale after the rebase above, so
# `$BASE...HEAD` listed sibling PRs' files here, in the tier pattern and in
# changed-files.txt. A box mid-sync with no lib keeps the old line.
if [ -r "$HARNESS/bin/lib/diff-base.sh" ]; then
  # shellcheck source=bin/lib/diff-base.sh
  . "$HARNESS/bin/lib/diff-base.sh"
fi
if declare -F diff_changed_files >/dev/null 2>&1; then
  CHANGED=$(diff_changed_files "$BASE")
else
  CHANGED=$(git diff --name-only "$BASE"...HEAD)
fi
# <<< changed files
# Here-string, not `echo | grep -q`: under pipefail the pipeline is 141 when
# grep matches early and the producer still has bytes to write, so a big diff
# that DID touch schema/auth stayed TIER=1 and auto-merged (BH-806).
PAT='schema\.prisma|prisma/schema/.+\.prisma$|migrations?/|\.sql$|middleware|auth|permission|role|billing|stripe|invoice|payment|payout|\.github/workflows|\.env|vercel\.json|cron'
grep -qiE "$PAT" <<<"$CHANGED" && TIER=2
# WHICH pattern matched, for the console's one-line reason. Captured beside the
# boolean above rather than folded into it: the tier decision must keep reading
# off exactly the expression it always did.
# Two statements, not `grep -oiE ... | head -1`: head exits at the first line
# and the producing grep dies of SIGPIPE, the same early-exit pipeline this
# ticket is auditing. `%%$'\n'*` takes the first match of the capture, which
# is exactly what head -1 printed.
TIER_HITS=$(grep -oiE "$PAT" <<<"$CHANGED"); TIER_HIT=${TIER_HITS%%$'\n'*}
# >>> diff size note
# THE RAW DIFF SIZE IS A REPORT, NOT A TIER (BH-5292, the operator 2026-10-07). This
# used to force tier 2 past 400 changed lines: a line count is not itself harmful, and
# what IS risky (auth, billing, schema, workflows, env) is the path rule above,
# which still decides. Since BH-4572 the tier gates nothing (BH-5035 removed
# the tier_gate_mode opt-in), but it still picks who merges a tier-1 APPROVE
# here and what the console reads, so the line is GONE, not left inert: the
# size now rides the PR as a note ("large diff: N lines", the RESULT/evidence
# channel below) and the console's tier event as a metric. The spec artifact
# is excluded: a 200-line plan.md is not 200 lines of blast radius — the same
# "spec text is not code" rule the review prompt and the merge sweep's
# added-line scan follow.
DELTA=$(git diff --shortstat "$BASE"...HEAD -- . ':(exclude).harness/specs' | grep -oE '[0-9]+ (insertion|deletion)' | grep -oE '[0-9]+' | awk '{s+=$1} END{print s+0}')
DIFF_NOTE=""
case "${DELTA:-}" in ''|*[!0-9]*) ;; *)
  if [ "$DELTA" -gt 400 ]; then
    DIFF_NOTE=" | large diff: $DELTA lines (a note, not a tier)"
    echo "$(STAMP) [$PROJECT/$KEY] DIFF: large diff: $DELTA lines changed (reported, no tier change)" >> "$BUILD/pipeline.log"
  fi ;;
esac
# <<< diff size note
# >>> live emit tier
type LIVE >/dev/null 2>&1 && LIVE tier "$TIER" \
  "tier $TIER: ${TIER_HIT:+touches $TIER_HIT; }${DELTA:-?} line(s) changed"
# <<< live emit tier
# >>> size posthoc
# --- What actually shipped, measured (2026-09-12) ----------------------------
# The size gate at PLAN time judges an ESTIMATE. This judges the fact. By the
# time it can, the code is written — so this one NEVER BLOCKS: refusing a PR
# here would strand finished work on a branch nobody merges, and the estimate
# being wrong is a planning finding, not a reason to throw the diff away.
#
# 2x the threshold is the line. Slightly over is an estimate being an estimate;
# at twice the decomposition threshold the plan was not optimistic, it was wrong
# about what the ticket was — and the reviewer is about to read a diff nobody
# sized. Measured in PRODUCT lines through the same bin/size-scope.sh the plan
# gate used, so "600 product lines" means the same thing on both sides.
#
# THE NOTE IS NOT GUARDED BY THE FLAG, only the demotion is — the rule the scope
# gate already follows. A reviewer facing a 1,400-line PR has to be told it is a
# 1,400-line PR whether or not the fleet is enforcing anything.
#
# Since BH-5292 the raw-delta heuristic above no longer demotes anything, so
# this is the only size-based demotion left, and only while size enforcement
# is armed. It names the reason — "1,412 product lines, over 2x the line
# threshold" — and it is the row that makes the estimate-versus-reality gap
# visible at all.
SIZE_NOTE=""
SP_LIMITS=$("$HARNESS/bin/size-threshold.sh" "$PROJECT" 2>/dev/null)
SP_MAXL=$(printf '%s' "$SP_LIMITS" | awk '{print $1}')
# Fallback of the row size_gate.lines when size-threshold.sh gives no number.
case "${SP_MAXL:-}" in ''|*[!0-9]*) SP_MAXL=1200 ;; esac
SP_BOUND=$(( SP_MAXL * 2 ))
SP_OUT=$("$HARNESS/bin/size-scope.sh" --diff "$BASE" . 2>/dev/null)
SP_LINES=$(sed -n 's/^SIZE_PRODUCT_LINES:[[:space:]]*//p' <<<"$SP_OUT" | tail -1)
SP_FILES=$(sed -n 's/^SIZE_PRODUCT_FILES:[[:space:]]*//p' <<<"$SP_OUT" | tail -1)
case "${SP_LINES:-}" in ''|*[!0-9]*) SP_LINES="" ;; esac
case "${SP_FILES:-}" in ''|*[!0-9]*) SP_FILES="?" ;; esac
# An unmeasurable diff demotes NOTHING. An unreadable diff is not a small diff,
# and it is not a large one either — and a demotion nobody can point at a number
# for is a demotion a reviewer cannot act on.
if [ -z "$SP_LINES" ]; then
  echo "$(STAMP) [$PROJECT/$KEY] SIZE: the shipped diff could not be measured against $BASE — no size note on this PR" >> "$BUILD/pipeline.log"
elif [ "$SP_LINES" -gt "$SP_BOUND" ]; then
  # Read exactly as the plan-time gate reads it — one switch, one spelling of
  # "on", now literally one implementation (`# >>> size enforce switch`), which
  # is what keeps the flag, the per-project override and the armed default from
  # meaning one thing at plan time and another in the PR body. This block is
  # extracted and driven on its own by tests/size-gate-test.sh, so it CALLS the
  # resolver rather than carrying a variable down from a block a resumed build
  # may not have run; the call is memoized, so this costs nothing.
  SG_SWITCH_RESOLVE
  SP_ENFORCE="$SG_ENFORCE"
  if [ "$SP_ENFORCE" = 1 ]; then
    if [ "$TIER" = "1" ]; then
      TIER=2; SIZE_NOTE=" | SIZE: $SP_LINES product lines across $SP_FILES file(s) — over 2x the $SP_MAXL-line threshold ($SP_BOUND) — recorded tier-2 (risk signal)"
    else
      SIZE_NOTE=" | SIZE: $SP_LINES product lines across $SP_FILES file(s) — over 2x the $SP_MAXL-line threshold ($SP_BOUND) — already tier-$TIER"
    fi
  else
    SIZE_NOTE=" | SIZE: $SP_LINES product lines across $SP_FILES file(s) — over 2x the $SP_MAXL-line threshold ($SP_BOUND), tier-2 eligible (size enforcement OFF via $SG_SWITCH_SRC, warn only)"
  fi
  echo "$(STAMP) [$PROJECT/$KEY] SIZE: shipped $SP_LINES product lines in $SP_FILES file(s), over 2x the $SP_MAXL-line threshold — the plan's estimate was wrong about this ticket" >> "$BUILD/pipeline.log"
else
  echo "$(STAMP) [$PROJECT/$KEY] SIZE: shipped $SP_LINES product lines in $SP_FILES file(s) (bound $SP_BOUND)" >> "$BUILD/pipeline.log"
fi
# <<< size posthoc
tail -2 "$BUILD/review.md" | grep -q 'TIER: 1' || TIER=2
# Judge provenance (2026-08-03): tier-1 needs its verdicts authored by the PRIMARY
# review lane (Fable on claude). A review served by a fallback/survival runner still
# gates the build, but its APPROVE never auto-merges — the judge node is the one
# place a cheaper lane costs everything.
for RM in "$BUILD"/review-run.txt.runner "$BUILD"/review2-run.txt.runner "$BUILD"/security-review-run.txt.runner "$BUILD"/security-review2-run.txt.runner "$BUILD"/refute-review-run.txt.runner "$BUILD"/refute-review2-run.txt.runner; do
  [ -f "$RM" ] || continue
  # The PAIR, not the runner word (2026-09-16): the tier-3 lane runs the stage's
  # own Claude model through OpenRouter, and a Claude read is a Claude read
  # whichever CLI carried it. Everything else demotes exactly as before.
  rp_out_is_claude "${RM%.runner}" && continue
  echo "$(STAMP) [$PROJECT/$KEY] review served by $(rp_out_label "${RM%.runner}") — demoted to tier 2 (judge provenance)" >> "$BUILD/pipeline.log"; TIER=2
done
# >>> lens restored tier (tests/lens-restore.bh-11583-test.sh runs this block)
# BH-11583 (slice 2c): a lens artifact restored from another machine's record
# has no runner marker in this build dir, so the loop above cannot prove its
# judge. A build with a restored lens never merges at tier 1.
if [ -s "$BUILD/lens-restored.tsv" ]; then
  [ "$TIER" = "1" ] && echo "$(STAMP) [$PROJECT/$KEY] a review lens was restored from another machine's record ($(cut -f1 "$BUILD/lens-restored.tsv" | sort -u | paste -sd, -)) — demoted to tier 2 (judge provenance not on this machine)" >> "$BUILD/pipeline.log"
  TIER=2
fi
# <<< lens restored tier
# >>> automerge pause
# BH-1285: the tier-1 merge below is a box-side merge writer too, so it honours
# the console pause rows (flag_active) and the project pause.
# Demoted to tier 2 it lands only through bin/merge-queue.sh, which holds both.
# automerge-disabled-<project> is the Project page toggle (#2322). Since
# BH-4153 these are harness_flags rows read by flag_active, and an unreadable
# one is ON (fails closed); the file is read only when no client is loaded.
for RB_PF in automerge-disabled "automerge-disabled-$PROJECT" "paused-$PROJECT"; do
  if { command -v flag_active >/dev/null 2>&1 && flag_active "$RB_PF" >/dev/null 2>&1; } \
     || { ! command -v flag_active >/dev/null 2>&1 && [ -f "$HARNESS/flags/$RB_PF" ]; }; then
    [ "$TIER" = "1" ] && echo "$(STAMP) [$PROJECT/$KEY] $RB_PF is on — tier-1 merge held, demoted to tier 2" >> "$BUILD/pipeline.log"
    TIER=2
  fi
done
# <<< automerge pause

# >>> migration gate
# --- GATE: migration appliability (2026-08-14) --------------------------------
# New scripts/migrations/*.sql get a mechanical statement lint BEFORE the PR:
# SQL outside the conservative endpoint-appliable allowlist (DO blocks,
# functions/triggers, destructive statements, GRANTs...) forces tier 2 and a
# MIGRATION GATE section in the PR body, so a human sees the SQL before merge.
# Never blocks the PR — TK-90's DO-guarded migration stalled ~8h at APPLY time
# because nothing checked appliability at BUILD time, and TK-64's finance
# tables sat unapplied for days while deployed code threw on every load.
#
# What is REPORTED is wider than what is LINTED (BH-1355). The lint's input is
# still added scripts/migrations/*.sql — that set is the app's own
# /api/internal/migrations allowlist — but a Prisma migration is schema too, and
# the gate used to answer `none` on a PR that shipped one (project-5 #3082).
# bin/lib/migration-files.sh owns both queries and the reasons they differ.
MIG_NOTE=""; MIG_SECTION=""; MIG_FILES=""; ADDED_SQL=""
[ -r "$HARNESS/bin/lib/migration-files.sh" ] && . "$HARNESS/bin/lib/migration-files.sh"
if type migration_files_changed >/dev/null 2>&1; then
  MIG_FILES=$(migration_files_changed "$BASE" "$WT")
  ADDED_SQL=$(migration_sql_added "$BASE" "$WT")
fi
if [ -n "$MIG_FILES" ]; then
  echo "$(STAMP) [$PROJECT/$KEY] MIGRATION GATE: $(printf '%s\n' "$MIG_FILES" | grep -c .) migration file(s) in diff: $(printf '%s\n' "$MIG_FILES" | tr '\n' ' ' | sed 's/ *$//')" >> "$BUILD/pipeline.log"
fi
if [ -n "$ADDED_SQL" ] && ! "$HARNESS/bin/check-migration-appliable.sh" "$PROJECT" "$WT" $ADDED_SQL > "$BUILD/migration-gate.txt" 2>&1; then
  TIER=2
  NFLAG=$(grep -c 'FLAGGED' "$BUILD/migration-gate.txt" 2>/dev/null || echo "?")
  MIG_NOTE=" | MIGRATION GATE: $NFLAG statement(s) outside the appliable allowlist — tier 2"
  MIG_SECTION=$(printf '\n\nMIGRATION GATE: this PR ships migration SQL outside the endpoint-appliable allowlist — the apply needs the app'"'"'s own /api/internal/migrations endpoint (orchestrator judged apply, after the deploy serves), because no box holds production DB credentials. The merge is forced tier 2 for the same reason.\n\n```\n%s\n```' "$(head -c 1500 "$BUILD/migration-gate.txt")")
  echo "$(STAMP) [$PROJECT/$KEY] MIGRATION GATE: $NFLAG flagged statement(s) — forced tier 2" >> "$BUILD/pipeline.log"
fi
# <<< migration gate
# >>> contract-change gate (BH-9929)
# A contract-change STEP child (its ticket body has `Contract-step:`, filed by
# bin/lib/fc-contract-change.sh) runs bin/contract-change-gate.sh before any PR
# opens. The step's evidence lines (BACKUP, RESTORE-TESTED, BACKFILL-COUNTS,
# OLD-SHAPE-READS ...) are $BUILD/contract-step.md, which the build writes.
#   refused (rc 1) or could not run (rc 2, fail closed): no PR, nothing pushed,
#     REVIEW_BLOCKED with the first reason, exit 6 — the blocked ladder
#     (bin/blocked-resolver.sh) runs the fix round, as for the pre-push gate
#   pass: the migration gate above still forces tier 2 (contract SQL stays
#     FLAGGED for an ordinary path); the PR body gets a `## Contract step`
#     section with `CONTRACT STEP: <step> of #<parent>` and the evidence lines,
#     plus `CONTRACT-HUMAN-VERDICT: required` when the SQL drops a table, drops
#     a column or merges tables. The `contract step labels` block after the
#     create adds the labels and records the step row.
# The per-project switch off (or unreadable): an ordinary PR, today's path.
# Not a contract step, or no lib on the box: nothing here runs.
CCG_STEP=""; CCG_PARENT=""; CCG_CLASSES=""; CCG_HUMAN=0
# shellcheck source=bin/lib/contract-change.sh
[ -r "$HARNESS/bin/lib/contract-change.sh" ] && . "$HARNESS/bin/lib/contract-change.sh" 2>/dev/null
if command -v cc_step_of >/dev/null 2>&1 && [ -s "$BUILD/ticket-meta.json" ]; then
  jq -r '.body // ""' "$BUILD/ticket-meta.json" > "$BUILD/contract-step-body.md" 2>/dev/null
  CCG_STEP=$(cc_step_of "$BUILD/contract-step-body.md") || CCG_STEP=""
fi
if [ -n "$CCG_STEP" ]; then
  CCG_ON=0; cc_enabled "$PROJECT" || CCG_ON=$?
  if [ "$CCG_ON" != 0 ]; then
    echo "$(STAMP) [$PROJECT/$KEY] CONTRACT-CHANGE: step $CCG_STEP, but the lane is off for $PROJECT (cc_enabled rc=$CCG_ON) — an ordinary PR" >> "$BUILD/pipeline.log"
    CCG_STEP=""
  else
    CCG_PARENT=$(cc_parent_of "$BUILD/contract-step-body.md") || CCG_PARENT=""
    CCG_RC=0
    "$HARNESS/bin/contract-change-gate.sh" "$PROJECT" "$WT" "$BASE" "$CCG_STEP" "$BUILD/contract-step.md" \
      > "$BUILD/contract-gate.txt" 2>&1 || CCG_RC=$?
    if [ "$CCG_RC" != 0 ]; then
      CCG_WHY=$(sed -nE 's/^CONTRACT-GATE: (refused|could not run): //p' "$BUILD/contract-gate.txt" | head -1)
      [ -n "$CCG_WHY" ] || CCG_WHY="the gate ended rc=$CCG_RC with no reason line"
      echo "$(STAMP) [$PROJECT/$KEY] CONTRACT-CHANGE: the $CCG_STEP gate refused (rc=$CCG_RC): $CCG_WHY — no PR" >> "$BUILD/pipeline.log"
      command -v escalate_block >/dev/null 2>&1 && escalate_block "contract-change" \
        "The contract-change $CCG_STEP step gate refused: $CCG_WHY. All reasons: contract-gate.txt."
      RESULT "REVIEW_BLOCKED contract-change gate ($CCG_STEP): $CCG_WHY; see $BUILD/contract-gate.txt"
      exit 6
    fi
    # The same files the gate read: scripts/migrations/ AND the project's
    # migrations_glob row (cc_sql_added; project-6-os prisma/sql/). A row that
    # turned unreadable since the gate read it holds for a human: fail closed.
    CCG_FILES=$(cc_sql_added "$PROJECT" "$BASE" "$WT" 2>/dev/null) || CCG_HUMAN=1
    for _ccg_f in $CCG_FILES; do
      CCG_CLASSES="$CCG_CLASSES $(cc_classify_sql "$WT/$_ccg_f" 2>/dev/null | tr '\n' ' ')"
    done
    CCG_CLASSES=$(tr ' ' '\n' <<<"$CCG_CLASSES" | grep -v '^$' | sort -u | paste -sd' ' -)
    cc_human_class $CCG_CLASSES && CCG_HUMAN=1
    PREPR_SECTION="${PREPR_SECTION:-}"$'\n## Contract step\n\n'"CONTRACT STEP: $CCG_STEP of #${CCG_PARENT:-?}"$'\n'
    [ "$CCG_HUMAN" = 1 ] && PREPR_SECTION="${PREPR_SECTION}CONTRACT-HUMAN-VERDICT: required"$'\n'"This step drops a table, drops a column, merges tables or changes a column type (${CCG_CLASSES}). It merges only on the owner's human verdict (bin/lead-verdict.sh post --source human), in lane mode too."$'\n'
    [ "$CCG_STEP" = contract ] && PREPR_SECTION="${PREPR_SECTION}The apply path (migration-autopilot, or hotfix-migrate before the merge) applies this SQL to production only as this approved contract step: a --source human MERGE on the head for a drop-table, drop-column, merge or type class, the normal MERGE for a constraint, nullability or rename class. It records who approved it."$'\n'
    PREPR_SECTION="${PREPR_SECTION}"$'\n'"$(cat "$BUILD/contract-step.md" 2>/dev/null)"$'\n\n'"$(tail -1 "$BUILD/contract-gate.txt")"$'\n'
    echo "$(STAMP) [$PROJECT/$KEY] CONTRACT-CHANGE: the $CCG_STEP gate passed (classes: ${CCG_CLASSES:-none}; human verdict: $([ "$CCG_HUMAN" = 1 ] && echo required || echo no))" >> "$BUILD/pipeline.log"
  fi
fi
# <<< contract-change gate (BH-9929)

STAGE_END tier "$T_TIER"

# --- The judgement, recorded where it is MADE (BH-858) ------------------------
# Both facts the verdict row carries exist HERE: the word settled at the review
# stage, the tier four lines up. The only write used to be 500 lines down behind
# `[ -n "$PR_URL" ]`, so a build whose `gh pr create` died wrote PR_CREATE_FAILED
# and no verdict at all — a reviewer had read the diff and answered, and the
# answer was thrown away.
#
# PROVISIONAL, and that is the whole design: every demoter after this point (QA,
# E2E, red/VALIDATE, reopen-trust, repairs, scope, kind, head-bound) can still
# change the tier, so this row says `settled:false` and the merge readers treat
# it as "the ledger has nothing to say" until the block below settles it.
# docs/verification-map/verdict-ledger.md carries the reader table.
#
# STANDALONE ON PURPOSE: the word and the provenance are computed here rather
# than through a shared helper, because the suites extract each marked block and
# run it under `bash` on its own — a helper defined outside the markers would
# break every one of them.
# >>> verdict at review
if [ -n "${JOB_ID:-}" ] && command -v job_artifact_put >/dev/null 2>&1; then
  VERDICT_WORD=BLOCK
  # The shared reader (bin/lib/verdict-parse.sh, BH-1625): an anchored VERDICT
  # line in the final block, or BLOCK — including when the reader is missing.
  verdict_is APPROVE -L "$BUILD/review.md" 2>/dev/null && VERDICT_WORD=APPROVE
  # Provenance by the SAME rule the tier gate above applies: a Claude word only
  # when every review lane that ran was a Claude one.
  VERDICT_PROV=claude
  for _PRM in "$BUILD"/review-run.txt.runner "$BUILD"/review2-run.txt.runner \
              "$BUILD"/security-review-run.txt.runner "$BUILD"/security-review2-run.txt.runner \
              "$BUILD"/refute-review-run.txt.runner "$BUILD"/refute-review2-run.txt.runner; do
    [ -f "$_PRM" ] || continue
    rp_out_is_claude "${_PRM%.runner}" && continue
    VERDICT_PROV=$(rp_out_prov "${_PRM%.runner}"); break
  done
  # Empty is OMITTED, never written as "": a blank sha reads as a claim about the
  # head, and every reader downstream fails open on absence.
  VERDICT_RSHA=$(cat "$BUILD/review-head" 2>/dev/null || true)
  if job_artifact_put verdict "$VERDICT_WORD" \
      "$(jq -nc --arg t "$TIER" --arg p "$VERDICT_PROV" --arg r "$(basename "$BUILD")" \
          --arg s "$VERDICT_RSHA" \
          '{tier:$t,provenance:$p,record:$r,settled:false}
           + (if $s == "" then {} else {reviewed_sha:$s} end)' 2>/dev/null)" >/dev/null 2>&1; then
    echo "$(STAMP) [$PROJECT/$KEY] VERDICT: $VERDICT_WORD recorded provisionally (tier $TIER, provenance $VERDICT_PROV, reviewed sha ${VERDICT_RSHA:-none}) — the judgement is in the ledger before the PR exists" >> "$BUILD/pipeline.log"
  else
    echo "$(STAMP) [$PROJECT/$KEY] VERDICT: the provisional row was not written (job_artifact_put failed) — the settle write after the PR is the only copy" >> "$BUILD/pipeline.log"
  fi
  # BH-1026.2: THE TIER-2 HAND-OFF, AT THE MOMENT THE JUDGEMENT IS MADE. This
  # replaces the retired tier-2 merge sweep, which ran six times an hour on eight
  # boxes re-grepping builds/ for a VERDICT this process already holds in a
  # variable, and which is retired in the same change.
  #
  # THE GATE IS $VERDICT_WORD, never a grep over review.md. Four prompt bodies
  # in this file carry the literal sentence `Last line exactly VERDICT: APPROVE
  # or VERDICT: BLOCK`, so a text match enqueues blocked builds.
  #
  # TIER 1 IS EXCLUDED. This process merges a tier-1 PR itself further down and
  # its failure arm already enqueues; a row on a PR we are about to self-merge
  # is recorded by bin/merge-queue.sh as `dropped` — a PR that landed, written
  # into the ledger as not landed.
  #
  # NOTHING IS SILENT. The sweep used to be the retry and it is gone, so a
  # refused row falls back to the file this queue has always read and names the
  # PR in ALERTS either way.
  if [ "$VERDICT_WORD" = APPROVE ] && [ "${TIER:-}" != 1 ] \
     && command -v merge_queue_put >/dev/null 2>&1; then
    MQ_COM=0
    if command -v flag_active >/dev/null 2>&1 && flag_active conductor-owns-merges \
       || [ -f "$HARNESS/flags/conductor-owns-merges" ]; then MQ_COM=1; fi
    MQ_PRNUM=$(grep -oE '[0-9]+$' <<<"${PR_URL:-}")
    # THE LEAD FENCE (BH-1606): a LEAD PR goes on the box queue only on a lead/
    # human MERGE row standing on its live head — this build's APPROVE is never
    # that. to_lane_lead_hold reads the PR's author and live head itself and has
    # logged the one MERGE_HELD line. An UNREADABLE fence (rc 2) still enqueues:
    # bin/merge-queue.sh asks the same fence at landing and holds the entry
    # there, while skipping the enqueue would cost a pool PR its only hand-off
    # whenever the worker is down (the file fallback below exists for that).
    MQ_LEAD=1
    if [ "$MQ_COM" != 1 ] && [ -n "$MQ_PRNUM" ] && [ "${MQ_ENQUEUED:-}" != "$MQ_PRNUM" ] \
       && command -v to_lane_lead_hold >/dev/null 2>&1; then
      to_lane_lead_hold "$PROJECT" "${SLUG:-}" "$MQ_PRNUM" "" "" "$BUILD/pipeline.log"; MQ_LEAD=$?
      [ "$MQ_LEAD" = 2 ] && echo "$(STAMP) [$PROJECT/$KEY] the lead fence could not be read for #$MQ_PRNUM — enqueued anyway: bin/merge-queue.sh asks it again at landing and holds the entry there" >> "$BUILD/pipeline.log"
    fi
    if [ "$MQ_COM" = 1 ]; then
      echo "$(STAMP) [$PROJECT/$KEY] APPROVE not enqueued: flags/conductor-owns-merges is on — bin/merge-conductor.sh owns merges" >> "$BUILD/pipeline.log"
    elif [ -z "$MQ_PRNUM" ]; then
      echo "$(STAMP) [$PROJECT/$KEY] APPROVE with no PR number yet — the settle block's enqueue covers it once the PR is open" >> "$BUILD/pipeline.log"
    elif [ "${MQ_ENQUEUED:-}" = "$MQ_PRNUM" ]; then
      :
    elif [ "$MQ_LEAD" = 0 ]; then
      echo "$(STAMP) [$PROJECT/$KEY] APPROVE not enqueued: #$MQ_PRNUM is a lead PR with no lead MERGE verdict on its head — left for the lead" >> "$BUILD/pipeline.log"
    elif merge_queue_put "$PROJECT" "$MQ_PRNUM" "${SLUG:-}" "tier-$TIER APPROVE from $KEY" >/dev/null 2>&1; then
      MQ_ENQUEUED="$MQ_PRNUM"
      echo "$(STAMP) [$PROJECT/$KEY] APPROVE enqueued #$MQ_PRNUM on the merge queue" >> "$BUILD/pipeline.log"
    else
      if [ -z "${BUILDER_NO_MERGE:-}" ]; then
        mkdir -p "$HARNESS/state/merge-queue/$PROJECT"
        touch "$HARNESS/state/merge-queue/$PROJECT/$MQ_PRNUM"
        MQ_ENQUEUED="$MQ_PRNUM"
        echo "$(STAMP) [$PROJECT/$KEY] the merge_queue row was refused — wrote state/merge-queue/$PROJECT/$MQ_PRNUM instead" >> "$BUILD/pipeline.log"
      fi
      echo "$(STAMP) [merge-queue] $PROJECT #$MQ_PRNUM: the merge_queue row was refused at the APPROVE verdict (worker unreachable). Nothing re-offers this PR — the tier-2 sweep is retired: https://github.com/${SLUG:-unknown}/pull/$MQ_PRNUM" >> "$HARNESS/logs/ALERTS.log"
    fi
  fi
fi
# <<< verdict at review

T_PR=$(STAGE_START)
echo "$(STAMP) [$PROJECT/$KEY] PR (tier $TIER)" >> "$BUILD/pipeline.log"
# Push must succeed before a PR can exist — and a rejected push must be LOUD:
# --quiet swallowed rejections and the build sailed on to a PR_CREATED with an
# empty URL (the TK-122/TK-223 class). One retry for transient weather, then
# defer honestly so the watcher requeues.
# --force-with-lease, since 2026-08-29: the E2E smoke stage above pushes this
# branch before review so Vercel has something to build a preview from, and the
# pre-PR rebase then REWRITES those commits. A plain push is a non-fast-forward
# at that point and would be rejected, deferring the build with no PR — which is
# the bug the e2e push would otherwise have introduced on every UI build where
# main moved mid-build. The lease keeps the safety that matters: this branch is
# created and written by this pipeline alone, so the only thing a lease failure
# can mean is that something else touched it, and that still lands in the
# REJECTED path below rather than clobbering someone's work.
# THE TOKEN IS RE-READ HERE, not inherited from minute zero: this is the push the
# 2026-09-14 incident rejected, and the retry below re-reads it again because ten
# seconds is exactly long enough for a rotation to have landed.
# >>> pre-pr verify (BH-9434)
# The builder gate runs on the head that is pushed, after the pre-PR update
# onto origin/$BASE and every fix round (bin/lib/prepr-verify.sh pv_block).
# Red after its fix rounds: REVIEW_BLOCKED prepr-verify (exit 6). Could-not-run
# after its retry, or a rebase typecheck that did not finish: BUILD_DEFERRED
# (exit 3), one BOX FAULT alert. Nothing is pushed and no PR opens. The stops
# are settings rows run_build.verify.* (default on; 0 = the old behaviour).
if command -v pv_block >/dev/null 2>&1; then
  pv_block; _PV_RC=$?
  [ "$_PV_RC" = 0 ] || exit "$_PV_RC"
else
  echo "$(STAMP) [$PROJECT/$KEY] prepr-verify skipped (no lib bin/lib/prepr-verify.sh on $(hostname))" >> "$BUILD/pipeline.log"
fi
# <<< pre-pr verify (BH-9434)
# >>> pre-pr squash (tests/run-build-checkpoint.bh-1319-test.sh drives this block)
# Last call on tidying: normally a no-op, because the execute stage already
# squashed its own checkpoints. It matters for the build that took a fix round
# on a checkpoint-resumed branch, where the wip commits outlived that squash.
# A refusal here is recorded as the failed step (where=pr) and the push goes
# ahead with the wip commits — never fatal, docs/CHECKPOINTS.md.
CKPT_SQUASH_WIP || CKPT_SQUASH_REFUSED pr
# <<< pre-pr squash
# >>> prepush gate
# BH-7187 (HOTFIX TOC lever 1): every deterministic ratchet runs HERE, on the
# head that is about to be pushed, so a lint that used to fire only in the merge
# queue (9 of 10 rounds lost on 2026-10-16, about 35 min each) stops the push
# on the box. A checkout without an executable bin/prepush-gate.sh is not
# gated (every other project). The gate's rc is not read: its summary.tsv is,
# row by row. RED gets up to prepush.fix_rounds fix rounds on the box (BH-11803), then, still red, stops the push (exit 6, REVIEW_BLOCKED, the text
# names each component and its findings; with row prepush.at_bound = push the
# head is pushed red and named in the PR). COULD-NOT-RUN never stops it and
# never reads as green: it is logged and goes into the PR body.
# A stale schema-fragment stamp (a rebase moved main) is restamped once
# (bin/prepush-gate.sh --restamp, one commit, no SQL change) and the gate runs
# again, so that finding never costs a fix round.
# THE OFF SWITCH IS A SETTINGS ROW: prepush.gate_mode.<project>, then
# prepush.gate_mode = block (default) | warn (run, log, note in the PR, never
# stop the push) | off (do not run). A row that cannot be read, or holds any
# other value, is block: the gate fails closed (worker/jobs/schema.d seed).
_PPG_MODE=block
if command -v setting_get >/dev/null 2>&1; then
  _PPG_V=$(setting_get "prepush.gate_mode.$PROJECT" 2>/dev/null) || _PPG_V=$(setting_get prepush.gate_mode 2>/dev/null) || _PPG_V=block
  case "$(printf '%s' "$_PPG_V" | tr 'A-Z' 'a-z' | tr -d '[:space:]')" in warn) _PPG_MODE=warn ;; off) _PPG_MODE=off ;; esac
fi
echo "$(STAMP) [$PROJECT/$KEY] PREPUSH-GATE mode=$_PPG_MODE" >> "$BUILD/pipeline.log"
if [ -x bin/prepush-gate.sh ] && [ "$_PPG_MODE" != off ]; then
  _PPG="$BUILD/prepush-gate"
  # BH-11442: the gate run is timed off the soft-cap clock (ps_gate_run,
  # bin/lib/pool-stage.sh); no lib, the old command.
  # BH-11803: _PPG_SECS sums the wall time of every gate run (the time line).
  _PPG_SECS=0
  _ppg_run() {
    local _ppg_t0=$SECONDS
    # BH-11618: the checkout's gate gets the progress lib and this project's
    # stall windows (HARNESS_SGP_LIB, HARNESS_SGP_ROWS), so it can run each
    # component under sgp_run. No harness root: no prefix.
    local _ppg_env=()
    if [ -n "${HARNESS:-}" ] && [ -r "$HARNESS/bin/lib/suite-progress.sh" ]; then
      command -v sgp_rows >/dev/null 2>&1 || . "$HARNESS/bin/lib/suite-progress.sh"
      command -v sgp_rows >/dev/null 2>&1 \
        && _ppg_env=(env "HARNESS_SGP_LIB=$HARNESS/bin/lib/suite-progress.sh" "HARNESS_SGP_ROWS=$(sgp_rows)")
    fi
    if command -v ps_gate_run >/dev/null 2>&1; then
      ps_gate_run prepush ${_ppg_env[@]+"${_ppg_env[@]}"} bin/prepush-gate.sh --base "$BASE" --out "$_PPG" > "$BUILD/prepush-gate.txt" 2>&1
    else
      ${_ppg_env[@]+"${_ppg_env[@]}"} bin/prepush-gate.sh --base "$BASE" --out "$_PPG" > "$BUILD/prepush-gate.txt" 2>&1
    fi
    _PPG_SECS=$((${_PPG_SECS:-0} + SECONDS - _ppg_t0))
    # BH-11938: the gate-after hooks, after every run, so a red that a fix round
    # repairs is still seen. No lib on HARNESS: nothing happens.
    if [ -n "${HARNESS:-}" ] && [ -r "$HARNESS/bin/lib/gate-after.sh" ]; then
      command -v ga_fire >/dev/null 2>&1 || . "$HARNESS/bin/lib/gate-after.sh"
      command -v ga_fire >/dev/null 2>&1 && ga_fire run
    fi
  }
  _ppg_ids() { awk -F'\t' -v s="$1" '$2 == s { printf "%s%s%s", (n++ ? ", " : ""), $1, ($5 != $1 && s == "red" ? " [" $5 "]" : "") }' "$_PPG/summary.tsv" 2>/dev/null; }
  # BH-7210: catalog/ci-suite-durations.tsv is git-ignored (BH-5518), so a fresh
  # checkout has none, fast-lints finds an empty fast set and is could-not-run.
  # CI fetches it in its plan job; the builder fetches it here, bounded. A failed
  # or slow fetch changes nothing: fast-lints stays could-not-run, the push goes on.
  # PREPUSH_DURATIONS_FETCH_S is CI plumbing (env, code default 60), not a business knob.
  if [ ! -e catalog/ci-suite-durations.tsv ] && [ -x bin/ci-durations.sh ]; then
    _ppg_s=${PREPUSH_DURATIONS_FETCH_S:-60}; case "$_ppg_s" in ''|*[!0-9]*) _ppg_s=60 ;; esac
    _ppg_tmo=(); if command -v timeout >/dev/null 2>&1; then _ppg_tmo=(timeout "$_ppg_s"); elif command -v gtimeout >/dev/null 2>&1; then _ppg_tmo=(gtimeout "$_ppg_s"); fi
    ${_ppg_tmo[@]+"${_ppg_tmo[@]}"} bin/ci-durations.sh fetch --out catalog/ci-suite-durations.tsv > "$BUILD/ci-durations-fetch.txt" 2>&1; _ppg_frc=$?
    echo "$(STAMP) [$PROJECT/$KEY] PREPUSH-GATE durations fetch rc=$_ppg_frc file=$([ -s catalog/ci-suite-durations.tsv ] && echo present || echo absent)" >> "$BUILD/pipeline.log"
  fi
  _ppg_run
  if grep -q 'schema-fragment-name' "$_PPG/summary.tsv" 2>/dev/null && bin/prepush-gate.sh --restamp --base "$BASE" >> "$BUILD/prepush-gate.txt" 2>&1; then
    echo "$(STAMP) [$PROJECT/$KEY] PREPUSH-GATE restamped the schema fragments, running the gate again" >> "$BUILD/pipeline.log"
    _ppg_run
  fi
  _PPG_RED=$(_ppg_ids red)
  # BH-11803: up to prepush.fix_rounds fix rounds on the box before a red stops
  # the push (bin/lib/prepush-rounds.sh). Each round goes back to this build's
  # own execute session (resumed, LADDER_RESUME_SID) with the exact finding
  # lines; no resumable session is a fresh fix call. Only in block mode, and
  # only where the builder's CC runner exists. No lib on HARNESS: the values
  # before BH-11803 (1 round, a fresh fix call, block at the bound).
  _PPRD=0
  [ -n "${HARNESS:-}" ] && [ -r "$HARNESS/bin/lib/prepush-rounds.sh" ] && . "$HARNESS/bin/lib/prepush-rounds.sh" 2>/dev/null \
    && command -v pprd_rounds >/dev/null 2>&1 && _PPRD=1
  _PPG_ROUNDS=1; [ "$_PPRD" = 1 ] && _PPG_ROUNDS=$(pprd_rounds)   # fallback 1: row prepush.fix_rounds
  _ppg_fto=1800; command -v pv_int >/dev/null 2>&1 && _ppg_fto=$(pv_int fix_timeout_s 60 7200 1800)   # fallback: row run_build.verify.fix_timeout_s
  _ppg_r=0
  while [ -n "$_PPG_RED" ] && [ "$_PPG_MODE" = block ] && command -v CC >/dev/null 2>&1 && [ "$_ppg_r" -lt "$_PPG_ROUNDS" ]; do
    _ppg_r=$((_ppg_r + 1))
    _ppg_sid=""; [ "$_PPRD" = 1 ] && _ppg_sid=$(pprd_session "$BUILD")
    echo "$(STAMP) [$PROJECT/$KEY] PREPUSH-GATE round $_ppg_r/$_PPG_ROUNDS session=${_ppg_sid:-fresh} red=[${_PPG_RED}]" >> "$BUILD/pipeline.log"
    if [ "$_PPRD" = 1 ]; then
      _ppg_brief=$(pprd_brief "$BUILD/prepush-gate.txt" "$_PPG_RED" "${BRANCH:-HEAD}" "$BASE" "$_ppg_r" "$_PPG_ROUNDS")
    else
      _ppg_brief="The pre-push gate is red on branch ${BRANCH:-HEAD} in: $_PPG_RED. The findings are in $BUILD/prepush-gate.txt (and per component in $_PPG/). Fix every red finding in the repo. Never weaken, skip or delete a test to get green. A stale schema fragment stamp is fixed with 'bin/prepush-gate.sh --restamp --base $BASE'. Run 'bin/prepush-gate.sh --base $BASE' to check your work. Commit your work. Do NOT push."
    fi
    if [ -n "$_ppg_sid" ]; then
      LADDER_RESUME_SID="$_ppg_sid" CC fix "${EXECUTE_MODEL:-${FIX_MODEL:-}}" "$_ppg_fto" "$BUILD/prepush-fix-run-$_ppg_r.txt" "$_ppg_brief" || true
    else
      CC fix "${FIX_MODEL:-}" "$_ppg_fto" "$BUILD/prepush-fix-run-$_ppg_r.txt" "$_ppg_brief" || true
    fi
    _ppg_run
    _PPG_RED=$(_ppg_ids red)
  done
  # The time the gate runs added to this build, against prepush.time_budget_s.
  # A NOTE line, never a stop (BH-11582: no total-time kill).
  _ppg_bud=300; [ "$_PPRD" = 1 ] && _ppg_bud=$(pprd_budget_s)   # fallback 300: row prepush.time_budget_s
  if [ "$_PPRD" = 1 ]; then _ppg_word=$(pprd_budget_verdict "$_PPG_SECS" "$_ppg_bud"); elif [ "$_PPG_SECS" -le "$_ppg_bud" ]; then _ppg_word=within; else _ppg_word=over; fi
  echo "$(STAMP) [$PROJECT/$KEY] PREPUSH-GATE time=${_PPG_SECS}s budget=${_ppg_bud}s $_ppg_word" >> "$BUILD/pipeline.log"
  _PPG_CNR=$(_ppg_ids could-not-run)
  [ -s "$_PPG/summary.tsv" ] || _PPG_CNR="the gate itself (no summary.tsv; see prepush-gate.txt)"
  if command -v ga_fire >/dev/null 2>&1; then ga_fire done; fi   # BH-11938: a hook may append to _PPG_CNR
  echo "$(STAMP) [$PROJECT/$KEY] PREPUSH-GATE red=[${_PPG_RED}] could-not-run=[${_PPG_CNR}]" >> "$BUILD/pipeline.log"
  # BH-11803: still red at the bound in block mode. Row prepush.at_bound = push
  # sends the head out red: the PR body section and one PR comment (the
  # `prepush red comment` span) name each red check, one line goes to the box's
  # logs/prepush-gate.log and one prepush-red stage event to the job (the
  # counter, GET /api/prepush-red/count). Any other value, or no lib: block.
  PPG_RED_PUSHED=""; PPG_RED_ROUNDS="$_ppg_r"
  _ppg_atb=block
  [ -n "$_PPG_RED" ] && [ "$_PPG_MODE" = block ] && [ "$_PPRD" = 1 ] && _ppg_atb=$(pprd_at_bound)   # fallback block: row prepush.at_bound
  if [ -n "$_PPG_RED" ] && [ "$_PPG_MODE" = warn ]; then
    PREPR_SECTION="${PREPR_SECTION:-}"$'\n## Pre-push gate: red (mode warn)\n\n'"The pre-push gate was red in: $_PPG_RED. prepush.gate_mode is warn, so the push went on. See prepush-gate.txt in the build dir."$'\n'
  elif [ -n "$_PPG_RED" ] && [ "$_ppg_atb" = push ]; then
    PPG_RED_PUSHED="$_PPG_RED"
    PREPR_SECTION="${PREPR_SECTION:-}$(pprd_section "$_PPG_RED" "$_ppg_r")"$'\n'
    _ppg_rhead=$(git rev-parse HEAD 2>/dev/null) || _ppg_rhead=unknown
    echo "$(STAMP) [$PROJECT/$KEY] PREPUSH-GATE red at the bound ($_ppg_r round(s)), prepush.at_bound=push: the push goes on red=[${_PPG_RED}]" >> "$BUILD/pipeline.log"
    [ -n "${HARNESS:-}" ] && [ -d "$HARNESS/logs" ] && echo "$(STAMP) PREPUSH-RED-PUSHED project=$PROJECT key=$KEY head=${_ppg_rhead:0:12} ids=$_PPG_RED rounds=$_ppg_r" >> "$HARNESS/logs/prepush-gate.log"
    type LIVE >/dev/null 2>&1 && { LIVE prepush-red PREPUSH_RED_PUSHED "head=${_ppg_rhead:0:12} rounds=$_ppg_r red=$_PPG_RED" || true; }
  elif [ -n "$_PPG_RED" ]; then
    { echo "The pre-push gate is red in: $_PPG_RED"; grep -v '^prepush-gate: .* green ' "$BUILD/prepush-gate.txt" | sed -n '1,60p'; } > "$BUILD/prepush-gate-block.txt"
    [ -x "$HARNESS/bin/alert-line.sh" ] && "$HARNESS/bin/alert-line.sh" --project "$PROJECT" \
      "[$PROJECT/$KEY] BLOCKED: the pre-push gate is red in $_PPG_RED on this build's own diff (prepush-gate) (pr)"
    escalate_block "prepush-gate" "The pre-push gate is red in $_PPG_RED, so the push was refused. Findings: $(grep -c . "$BUILD/prepush-gate-block.txt") line(s) in prepush-gate-block.txt."
    RESULT "REVIEW_BLOCKED prepush-gate: red in $_PPG_RED; see $BUILD/prepush-gate-block.txt"
    exit 6
  fi
  if [ -n "$_PPG_CNR" ]; then
    # BH-10014: a component that hit the per-component timeout (rc 124) says so.
    _PPG_CNRW=$(awk -F'\t' '$2 == "could-not-run" { printf "%s%s%s", (n++ ? ", " : ""), $1, ($3 == 124 ? " (rc 124: timed out)" : "") }' "$_PPG/summary.tsv" 2>/dev/null)
    PREPR_SECTION="${PREPR_SECTION:-}"$'\n## Pre-push gate: could-not-run\n\n'"These components were could-not-run on the build box: ${_PPG_CNRW:-$_PPG_CNR}. They are not green. CI decides them."$'\n'
    # BH-10014: never a block, but countable across builds: one line per build
    # in the box's logs/prepush-gate.log (`grep -c PREPUSH-COULD-NOT-RUN`).
    [ -n "${HARNESS:-}" ] && [ -d "$HARNESS/logs" ] && echo "$(STAMP) PREPUSH-COULD-NOT-RUN project=$PROJECT key=$KEY ids=$_PPG_CNR" >> "$HARNESS/logs/prepush-gate.log"
  fi
  # BH-7289: the record of the suites the gate ran green on THIS head (no commit
  # comes between here and the push). A merge-queue batch drops them only when
  # every member's record matches its head (bin/ci-plan.sh, THE PREPUSH DROP).
  # No lib, no readable HEAD or no green suite writes nothing: the batch runs them.
  if [ -r bin/lib/prepush-record.sh ] && . bin/lib/prepush-record.sh 2>/dev/null && command -v ppr_write >/dev/null 2>&1 \
     && _ppg_head=$(git rev-parse HEAD 2>/dev/null) && _PPG_REC=$(ppr_write "$_PPG" "$_ppg_head" . 2>/dev/null); then
    PREPR_SECTION="${PREPR_SECTION:-}${_PPG_REC}"$'\n'
    echo "$(STAMP) [$PROJECT/$KEY] PREPUSH-GATE record head=${_ppg_head:0:12} suites=$(grep -c '^prepush-ran: ' <<<"$_PPG_REC")" >> "$BUILD/pipeline.log"
  fi
fi
# <<< prepush gate
# >>> selection gate (BH-8062)
# The merge-queue batch's selection for this head, on the fleet test host,
# before the push (bin/lib/selection-gate.sh). Red: GATE_RED, exit 6, nothing
# pushed, no PR. Otherwise the record rides in the PR body (PREPR_SECTION, so
# the settle stage's re-render keeps it) for the lead review. No lib: one line.
SG_MARKER=""
if [ -r "$HARNESS/bin/lib/selection-gate.sh" ] && . "$HARNESS/bin/lib/selection-gate.sh" 2>/dev/null && command -v sg_block >/dev/null 2>&1; then
  sg_block || exit 6
  [ -z "$SG_MARKER" ] || PREPR_SECTION="${PREPR_SECTION:-}"$'\n'"$SG_MARKER"$'\n'
else
  echo "$(STAMP) [$PROJECT/$KEY] SELECTION-GATE skipped (no bin/lib/selection-gate.sh in the harness)" >> "$BUILD/pipeline.log"
fi
# BH-11442: the last gate is green (a red one exited 6 above). From here to the
# PR create the soft cap is off (bin/lib/pool-stage.sh reads this like
# RB_PR_OPEN): a CAPPED at the pre-open PR-body fix threw a green round away.
RB_CAP_GATES_GREEN=1
[ -z "${POOL_SOFT_CAP_S:-}" ] || echo "$(STAMP) [$PROJECT/$KEY] SOFT CAP off: the last gate is green, the cap does not apply before the PR (BH-11442)" >> "$BUILD/pipeline.log"
# <<< selection gate
# >>> pr push
# The rejected line names the head this build made: the pool reap compares it
# with the remote branch, and a push that did land gets its PR from the hub.
# A branch-check verdict rides after the sha (BH-7946), only when a check ran:
# the reap (bin/lib/pool-push-rejected.sh) and bin/fly-pool.sh read the prefix,
# and the stranded watch reads `branch-check=foreign` to decide a hold.
# A resumed or published branch is pushed only as a fast-forward: when HEAD
# lost the remote head, nothing is pushed.
if [ "${TBR_PUBLISHED:-0}" = 1 ] && ! git merge-base --is-ancestor "$TBR_REMOTE" HEAD 2>/dev/null; then
  RB_BUILT_SHA=$(git rev-parse HEAD 2>/dev/null) || RB_BUILT_SHA=""
  echo "$(STAMP) [$PROJECT/$KEY] the push of $BRANCH at ${RB_BUILT_SHA:-an unreadable head} is NOT a fast-forward of origin/$BRANCH ($TBR_REMOTE) — nothing pushed, deferring (BH-7946)" >> "$BUILD/pipeline.log"
  RESULT "BUILD_DEFERRED push of $BRANCH rejected${RB_BUILT_SHA:+ at $RB_BUILT_SHA} branch-check=$TBR_VERDICT remote=$TBR_REMOTE not-fast-forward"; exit 3
fi
GH_LIVE
{ RB_PUSH -u pr-push && track_pushed; } || { sleep 10; GH_LIVE; RB_PUSH -u pr-push && track_pushed; } || {
  RB_BUILT_SHA=$(git rev-parse HEAD 2>/dev/null) || RB_BUILT_SHA=""
  echo "$(STAMP) [$PROJECT/$KEY] the push of $BRANCH at ${RB_BUILT_SHA:-an unreadable head} was REJECTED (a HOLD on the ticket, an unreadable hold, or the lease) — deferring, no PR claimed" >> "$BUILD/pipeline.log"
  RESULT "BUILD_DEFERRED push of $BRANCH rejected${RB_BUILT_SHA:+ at $RB_BUILT_SHA}${TBR_VERDICT:+ branch-check=$TBR_VERDICT remote=${TBR_REMOTE:-none}${TBR_DETAIL:+ $TBR_DETAIL}}"; exit 3
}
# <<< pr push
# >>> project-21 check (BH-8079)
# The project-21 dependency check of the pushed head, before the body renders. One
# call per head ($BUILD/project-21.json), a pipeline.log project-21 line for
# bin/project-21-daily.sh, and PROJECT_21_SECTION for PR_BODY_FOR. A tripwire: no path
# here stops the build (bin/lib/project-21.example project-21_build_run).
PROJECT_21_SECTION=""
# shellcheck source=bin/lib/project-21.example
if [ -r "$HARNESS/bin/lib/project-21.example" ] && . "$HARNESS/bin/lib/project-21.example" 2>/dev/null; then
  PROJECT_21_SECTION=$(project-21_build_run "$BUILD" . "$(STAMP) [$PROJECT/$KEY]") || PROJECT_21_SECTION=""
else
  echo "$(STAMP) [$PROJECT/$KEY] project-21 state=failed checked=0 affected=0 skipped=0 (bin/lib/project-21.example not loaded)" >> "$BUILD/pipeline.log"
fi
[ -n "$PROJECT_21_SECTION" ] && PROJECT_21_SECTION=$'\n'"$PROJECT_21_SECTION"
# <<< project-21 check (BH-8079)
# What/why for humans (the operator 2026-08-24: the body showed only models+cost —
# our own rule says what/why + verify evidence). Deterministic, no model call:
# the commit subjects are the WHAT, the plan's opening section is the WHY,
# validate.txt's size/presence is the verify pointer.
# `git log -12`, not `| head -12`: one line per commit, so -N IS the truncation,
# and head on a git pipe is a SIGPIPE race under pipefail (BH-1248).
# >>> pr what list (tests/run-build-pr-title.bh-1415-test.sh drives this block)
# THE BASE IS THE REMOTE REF, AND THE CUT IS THE MERGE BASE (BH-1415). `$BASE`
# is the LOCAL ref, which is fast-forwarded once at build start and never again,
# while the pre-PR block above rebases this branch onto **origin/$BASE**. After
# that rebase `$BASE..HEAD` lists everything main gained since the local ref last
# moved — so the 2026-09-22 wave's bodies listed `merge train: 1 approved PRs
# (#1362)`, `train: #1360` and other tickets' commits as this branch's work.
# origin/$BASE is resolved exactly as SCOPE_BASE resolves it above, and an
# unresolvable merge base falls back to the ref itself: today's behaviour, never
# an empty What.
WHAT_BASE="$BASE"
git rev-parse -q --verify "origin/$BASE" >/dev/null 2>&1 && WHAT_BASE="origin/$BASE"
WHAT_MB=$(git merge-base "$WHAT_BASE" HEAD 2>/dev/null)
[ -n "$WHAT_MB" ] || WHAT_MB="$WHAT_BASE"
# The spec commit is this pipeline's own artifact (`# >>> spec artifact` above),
# committed after execute. It is never the WHAT of the ticket.
WHAT_LIST=$(git log -12 --format='- %s' "$WHAT_MB..HEAD" \
  | grep -vxF -- "- spec($KEY): the plan this build was executed from")
# A bash regex on the variable, not `grep -q` on a pipe: grep closing a git pipe
# early answers 141 under pipefail and the warning would be swallowed. The
# subject is KEPT either way — a branch may legitimately carry one — and the
# line is what says the base resolution needs a look.
if [[ "$WHAT_LIST" =~ (^|$'\n')-\ (merge\ )?train: ]]; then
  echo "$(STAMP) [$PROJECT/$KEY] PR What list still carries a main-train subject after $WHAT_MB..HEAD — the base resolution is wrong" >> "$BUILD/pipeline.log"
fi
# <<< pr what list
WHY_EXCERPT=$(awk 'NR==1{next} /^## /{exit} {print}' "$BUILD/plan.md" 2>/dev/null | grep -v '^$' | head -8 | head -c 900)
VERIFY_LINE="Verification evidence: validate.txt ($(stat -c %s "$BUILD/validate.txt" 2>/dev/null || echo 0)B), red.txt ($(stat -c %s "$BUILD/red.txt" 2>/dev/null || echo 0)B), review.md on the build box ($(basename "$BUILD"))."
# >>> merge note fn
# A function because the body is rendered TWICE (SDLC item 2): once here, and
# once after the tier settles. A second copy of the sentence would let the two
# renders disagree about how this PR merges.
MERGE_NOTE_FOR() { # MERGE_NOTE_FOR <tier>
  if [ -n "${STACK_ON:-}" ]; then
    printf 'Tier %s, STACKED — NOT merged from here at any tier: the base is a feature branch. The merge conductor picks it up once GitHub retargets it to `%s`.' "$1" "${BASE_MAIN:-main}"
  elif [ "$1" = "1" ]; then
    printf 'Tier 1 (low-risk class) — auto-merging per standing policy.'
  else
    printf 'Tier 2 — risk class recorded; lands through the merge queue on the same gates as tier 1 (migration-gated PRs via the orchestrator'"'"'s judged apply).'
  fi
}
MERGE_NOTE=$(MERGE_NOTE_FOR "$TIER")
# <<< merge note fn
# The build's own bill, computed from the rows agent-call teed into this dir.
COST_LINE=""
if [ -f "$BUILD/cost.csv" ]; then
  # $13 is cost_usd. It was $NF until 2026-09-14, when the row grew session_id/
  # row_source/result_usd and the attribution tags and $NF became run_id.
  COST_LINE=$(awk -F, 'NR>1 {s[$4]+=$13; t+=$13; ti+=$9; to+=$10; cr+=$11; cw+=$12} END {if (t>0) {printf "AI cost to PR: $%.2f (", t; sep=""; for (k in s) {printf "%s%s $%.2f", sep, k, s[k]; sep=", "}; printf ") — tokens: %.0fk in / %.0fk out (cache %.1fM read, %.1fM write)", ti/1000, to/1000, cr/1000000, cw/1000000}}' "$BUILD/cost.csv" 2>/dev/null)
fi
# BH-6392: psc_test_change_section, the `## Test changes` lines PR_BODY_FOR
# prints. A missing lib leaves the body as it was.
# shellcheck source=bin/lib/pr-self-check.sh
command -v psc_test_change_section >/dev/null 2>&1 || { [ -r "$HARNESS/bin/lib/pr-self-check.sh" ] && . "$HARNESS/bin/lib/pr-self-check.sh" 2>/dev/null; }
# >>> files line (BH-10657; tests/estate-limits.bh-10657-test.sh drives this block)
# One line of file counts from the merge-base diff, for PR_BODY_FOR. Outside the
# evidence block on purpose: the suites that source that block leave it unset,
# and their body stays byte-identical. A missing lib or base leaves it empty;
# a files line never stops a PR.
FILES_SECTION=""
_PFL_BASE="origin/${BASE:-main}"
git rev-parse -q --verify "$_PFL_BASE^{commit}" >/dev/null 2>&1 || _PFL_BASE="${BASE:-main}"
# shellcheck source=bin/lib/pr-files-line.sh
if [ -r "${HARNESS:-}/bin/lib/pr-files-line.sh" ] && . "${HARNESS:-}/bin/lib/pr-files-line.sh" \
   && _PFL_LINE=$(pfl_line "$_PFL_BASE" 2>/dev/null) && [ -n "$_PFL_LINE" ]; then
  FILES_SECTION=$'\n'"$_PFL_LINE"$'\n'
fi
# <<< files line
# >>> evidence block
# --- The evidence a human merges on (SDLC item 2) ----------------------------
# The verification section of this body used to be "validate.txt (4812B)" — a
# byte count of a file only the build box can open. the operator merges tier-2 PRs from
# the PR page, so the harness was asking for trust in checks it never showed,
# which is the claim-discipline rule it enforces on every agent it runs.
#
# bin/evidence-summary.sh renders the block deterministically from files this
# pipeline already wrote — no model call, no extra cost. Two things have to be
# handed to it first, because they are the only facts that live in variables
# rather than in a file:
#   gates.json         each mechanical gate's OWN verdict (the rc it returned,
#                      the e2e word, the migration state), so the renderer maps
#                      one vocabulary instead of re-deriving five gates' output
#   changed-files.txt  this diff's file list, for planned-vs-actual
# Both are written unconditionally: a build that dies later still leaves a
# record an operator can render the same block from.
#
# Kill switch: EVIDENCE_BLOCK=0 (default 1) drops the block from the body, the
# artifact and evidence.md — everything else about the PR is byte-identical.
printf '%s\n' "$CHANGED" > "$BUILD/changed-files.txt"
# >>> gates json
# Four words, widest first, each overriding the last. `present` (BH-1355) is
# migration-shaped files in the diff that NOTHING linted — a Prisma migration,
# which the classifier's allowlist was never written against. It is a separate
# word from `clean` on purpose: `clean` means the classifier passed, and saying
# that about SQL nothing judged would be the second lie on the same row.
EVID_MIG=none
[ -n "${MIG_FILES:-}" ] && EVID_MIG=present
[ -n "${ADDED_SQL:-}" ] && EVID_MIG=clean
# A non-zero exit from check-migration-appliable.sh is not always a verdict: the
# classifier can also crash, and MIG_NOTE then reads "? statement(s)". Calling
# that `flagged` would tell the PR page that statements sat outside the
# allowlist when nothing ever judged them.
[ -n "${MIG_NOTE:-}" ] && { grep -q FLAGGED "$BUILD/migration-gate.txt" 2>/dev/null \
  && EVID_MIG=flagged || EVID_MIG=gate-failed; }
jq -nc --arg t "${TAMPER_RC:-}" --arg r "${REPRO_RC:-}" --arg i "${INTENT_RC:-}" \
       --arg e "${E2E_VERDICT:-not-run}" --arg m "$EVID_MIG" --arg mf "${MIG_FILES:-}" \
  '{tamper:$t,repro:$r,intent:$i,e2e:$e,migration:$m,
    migration_files:($mf|split("\n")|map(select(.!="")))}' > "$BUILD/gates.json" 2>/dev/null || true
# <<< gates json
EVIDENCE=""
if [ "${EVIDENCE_BLOCK:-1}" = 1 ]; then
  # At PR-open time the tier is NOT settled — QA, the E2E demoter, the red/
  # VALIDATE demoters and the head-bound gate all run after this point. Saying
  # so is the honest render; the settle pass below replaces it with the real one.
  EVIDENCE=$("$HARNESS/bin/evidence-summary.sh" "$BUILD" "$TIER" \
    "QA and the tier demoters run after this PR opens" provisional 2>/dev/null || true)
fi
# A blank line on BOTH sides, built WITHOUT a command substitution: $() strips
# the trailing newline, and markdown would then run the attribution footer
# straight onto the digest line.
EVIDENCE_SECTION=""
[ -n "$EVIDENCE" ] && EVIDENCE_SECTION=$'\n'"$EVIDENCE"$'\n'
# >>> evidence head (BH-5798)
# THE EVIDENCE NAMES THE HEAD IT RAN ON. bin/pr-self-check.sh (evidence-head)
# refuses a body whose evidence sha is not the head, or an ancestor the PR's
# files moved past: 15 review BLOCKs read a body about an older head.
if [ -n "$EVIDENCE_SECTION" ]; then
  _EV_HEAD=$(git rev-parse HEAD 2>/dev/null) || _EV_HEAD=""
  [ -n "$_EV_HEAD" ] && EVIDENCE_SECTION="${EVIDENCE_SECTION}<!-- evidence-head: $_EV_HEAD -->"$'\n'
fi
# <<< evidence head
# The sentence this item was filed to delete. Its numbers are now rows in the
# block (red.txt bytes, validate.txt bytes and its NOT RUN count), and the block
# names the record, so repeating them here is the byte count outliving its
# replacement. It stays as the fallback for a body rendered with the block
# switched off, where it is still the only pointer to the evidence files.
[ -n "$EVIDENCE" ] && VERIFY_LINE="Verification evidence: the Evidence block below, rendered from this build's own files (the adversarial review is \`review.md\` in that record on the build box)."
# Issue-driven projects (tracker github-issues): a "Closes #n" line in the
# body, so a merge closes the issue and the box's issue-fingerprint gate sees
# it move (2026-09-12: hand-merged project-5 PRs left their issues open all day
# and the tick answered "gate no-change" from 06:21Z to 14:49Z). The number is
# the KEY's (<PREFIX>-<n>), and only trk_gh_issue_number (bin/lib/tracker.sh,
# BH-7919) turns a KEY into one: a board, Jira or Linear project gets no line,
# even with fleet.conf column 4 `-` (CRO-12 is not issue #12). Fail-open: no
# tracker lib, no numeric key, no line — the body is byte-identical.
CLOSES_LINE=""; _CL_ISSUE=""
command -v trk_gh_issue_number >/dev/null 2>&1 || . "$HARNESS/bin/lib/tracker.sh" 2>/dev/null || true
if command -v trk_gh_issue_number >/dev/null 2>&1; then
  _CL_ISSUE=$(trk_gh_issue_number "$PROJECT" "$KEY" 2>/dev/null) || _CL_ISSUE=""
  [ -n "$_CL_ISSUE" ] && CLOSES_LINE="Closes #$_CL_ISSUE"
fi
# >>> partial build refs (BH-5798)
# A PARTIAL BUILD NEVER CLOSES ITS ISSUE. When the scored evidence
# (bin/lib/evidence.sh, $BUILD/evidence.json) has a REFUTED acceptance claim,
# the line says `Refs #n` and the body lists what is not met, so a merge leaves
# the issue open for the rest (11 review BLOCKs: "Closes" on a partial build).
# INCONCLUSIVE is not REFUTED and keeps Closes. No file, no jq: unchanged.
NOTMET_SECTION=""
if [ -n "$CLOSES_LINE" ] && [ -r "${BUILD:-}/evidence.json" ] && command -v jq >/dev/null 2>&1; then
  _NOTMET=$(jq -r '[.claims[]? | select(.verdict == "REFUTED")
      | "- [ ] claim \(.n): \(.claim // "" | .[0:200]) (not met: REFUTED\(if (.note // "") != "" then ", " + .note else "" end))"] | .[]' \
      "$BUILD/evidence.json" 2>/dev/null)
  if [ -n "$_NOTMET" ]; then
    CLOSES_LINE="Refs #${CLOSES_LINE#Closes #}"
    NOTMET_SECTION=$(printf '\n## Acceptance self-check\n\nNot every acceptance item is met, so this PR says Refs, not Closes, and a merge leaves the issue open. Not met:\n%s\n' "$_NOTMET")
  fi
fi
# <<< partial build refs
# >>> needs-human pr section
# BH-3433 (BH-3442): the needs-human release section for an issues board's PR
# body — empty until the release slice lands, so the body is byte-identical.
# Fail-open: sourced here only when review.sh's seam did not already load it.
command -v nh_pr_body_section >/dev/null 2>&1 \
  || { [ -r "$HARNESS/bin/lib/needs-human.sh" ] && . "$HARNESS/bin/lib/needs-human.sh" 2>/dev/null || true; }
NH_PR_SECTION=""
if [ -n "${_CL_ISSUE:-}" ] && command -v nh_pr_body_section >/dev/null 2>&1; then
  NH_PR_SECTION=$(nh_pr_body_section "$(git remote get-url origin 2>/dev/null | sed -E 's#(git@github.com:|https://github.com/)##; s#\.git$##')" "$_CL_ISSUE" 2>/dev/null || true)
fi
# <<< needs-human pr section
# The belt to that brace: after a VERIFIED tier-1 merge, comment on and close
# the issue explicitly — a squash by another actor may not carry the body.
# One pipeline.log line either way; never fails the build.
#
# A JIRA OR LINEAR TICKET (tracker_kind, BH-7921) has no Closes line and no
# GitHub close at merge, so this is its only close: the comment, then done,
# through the tracker contract (bin/lib/rb-tracker.sh rbt_close_out). The same
# two rules keep it open: a REFUTED claim in evidence.json (BH-5798) and a
# `SLICE: C<k> of ...` plan line (BH-2477).
CLOSE_ISSUE_AFTER_MERGE() { # CLOSE_ISSUE_AFTER_MERGE <pr-url>
  local _tf
  { declare -F rbt_tracked >/dev/null || . "$HARNESS/bin/lib/rb-tracker.sh" 2>/dev/null; } \
    && if rbt_tracked "$PROJECT"; then # the route: tracker_kind jira|linear
      if [ -r "$BUILD/evidence.json" ] && jq -e 'any(.claims[]?; .verdict == "REFUTED")' "$BUILD/evidence.json" >/dev/null 2>&1; then
        echo "$(STAMP) [$PROJECT/$KEY] left $KEY open after merge, a partial build (a REFUTED claim in evidence.json)" >> "$BUILD/pipeline.log"
        return 0
      fi
      if [ -r "$BUILD/plan.md" ] && grep -qE '^SLICE: C[0-9]+ of ' "$BUILD/plan.md" 2>/dev/null; then
        echo "$(STAMP) [$PROJECT/$KEY] left $KEY open after merge, slice delivered (SLICE line in plan.md)" >> "$BUILD/pipeline.log"
        return 0
      fi
      _tf=$(mktemp "${TMPDIR:-/tmp}/close-body.XXXXXX") || return 0
      printf 'Merged in %s (tier-1, reviewed and gated in this build). Closing this ticket.\n' "$1" > "$_tf"
      rbt_close_out "$PROJECT" "$TICKET" "$_tf" "$BUILD" \
        || echo "$(STAMP) [$PROJECT/$KEY] merged $1 but $KEY is not closed out on $RBT_KIND — the C2 close-out lanes of BH-7921 take it over" >> "$BUILD/pipeline.log"
      rm -f "$_tf"
      return 0
    fi
  [ -n "$CLOSES_LINE" ] || return 0
  # A `Refs` line (a partial build, BH-5798) never closes the issue.
  case "$CLOSES_LINE" in "Closes #"*) ;; *) return 0 ;; esac
  local n="${CLOSES_LINE#Closes #}" w
  # The close takes `ai-build` off with it (BH-637 §3b): the label is the
  # handoff, and an issue that is shipped but still carries it is what re-offers
  # finished work to every selector in the fleet. The strip word rides the log
  # line so `strip-failed` is greppable on a box. A tree without the lib keeps
  # exactly today's pair below.
  if command -v issue_close_shipped >/dev/null 2>&1; then
    # The PR url and this build's plan let the helper leave a merge that only
    # SLICED the issue open (BH-2477: a C<n> plan, open children).
    if w=$(issue_close_shipped "$SLUG" "$n" "Merged in $1 (tier-1, reviewed and gated in this build). Closing this issue." "$HARNESS" "$1" "$BUILD"); then
      case "$w" in
        kept-slice*) echo "$(STAMP) [$PROJECT/$KEY] left issue #$n open after merge, slice delivered ($w)" >> "$BUILD/pipeline.log" ;;
        *)           echo "$(STAMP) [$PROJECT/$KEY] closed issue #$n after merge (ai-build: $w)" >> "$BUILD/pipeline.log" ;;
      esac
    else
      echo "$(STAMP) [$PROJECT/$KEY] merged $1 but issue #$n could not be commented/closed — bin/reconcile-prs.sh re-reads merged PRs and closes it on a later tick" >> "$BUILD/pipeline.log"
    fi
    return 0
  fi
  # THE FALLBACK PAIR, OVER REST (BH-781). Comment first, close second, and the
  # close only counts when gh_rest_close's own re-read says `closed` — a 403 on
  # either leaves the issue OPEN with the line below, and bin/reconcile-prs.sh
  # re-reads merged PRs and closes it on a later tick. The body goes by FILE so
  # it never reaches argv or a process list.
  #
  # THE COMMENT IS POSTED EXACTLY ONCE, whatever retries the pair. Two calls in
  # place of one atomic `gh issue close --comment` means a POST that landed
  # under a PATCH that was refused is invisible to the next attempt, and the
  # next attempt would say the same sentence again on a client-visible thread
  # (TK-88). The marker lives in $HARNESS/state, not $BUILD, because a retry may
  # be a different build of the same ticket; it follows the POST, never the
  # attempt, so a rate-limited tick still leaves the issue explainable.
  local _cf _cm
  _cm="$HARNESS/state/merge-close-commented-${SLUG//\//_}-$n"
  # The marker is a D1 `commented` row too (BH-2317), so a wiped box does not
  # say it twice; bin/lib/comment-mark.sh has the read rule. A bin/ without the
  # lib (127) answers from the file alone, as before.
  declare -F cm_has >/dev/null || . "$HARNESS/bin/lib/comment-mark.sh" 2>/dev/null
  local _cmk="merge-close $SLUG $n" _cmrc=0
  cm_has "$_cmk" - "$_cm" 2>/dev/null || _cmrc=$?
  [ "$_cmrc" = 127 ] && { [ -e "$_cm" ] && _cmrc=0; }
  _cf=$(mktemp "${TMPDIR:-/tmp}/close-body.XXXXXX") || _cf=""
  if [ -n "$_cf" ]; then
    printf 'Merged in %s (tier-1, reviewed and gated in this build). Closing this issue.\n' "$1" > "$_cf"
    local _cok=0
    if [ "$_cmrc" = 0 ]; then
      _cok=1
    elif gh_rest_comment "$SLUG" "$n" "$_cf"; then
      mkdir -p "$HARNESS/state" 2>/dev/null || true
      cm_put "$_cmk" - "$_cm" 2>/dev/null || : > "$_cm" 2>/dev/null || true
      _cok=1
    fi
    if [ "$_cok" = 1 ] && gh_rest_close "$SLUG" "$n" issues; then
      echo "$(STAMP) [$PROJECT/$KEY] closed issue #$n after merge" >> "$BUILD/pipeline.log"
      # Its job is done the moment the issue is closed; a reopened issue closed
      # again later deserves its own comment rather than a silent close.
      cm_clear "$_cmk" "$_cm" 2>/dev/null || rm -f "$_cm" 2>/dev/null || true
    else
      echo "$(STAMP) [$PROJECT/$KEY] merged $1 but issue #$n could not be commented/closed — bin/reconcile-prs.sh re-reads merged PRs and closes it on a later tick" >> "$BUILD/pipeline.log"
    fi
    rm -f "$_cf"
  else
    echo "$(STAMP) [$PROJECT/$KEY] merged $1 but issue #$n could not be commented/closed — bin/reconcile-prs.sh re-reads merged PRs and closes it on a later tick" >> "$BUILD/pipeline.log"
  fi
}
# >>> assumptions section
# THE ASSUMPTIONS RIDE INTO THE PR (2026-09-13). On a GitHub-Issues lane the
# planner no longer parks on ambiguity — it picks the most conservative reading
# and writes it down (see "plan ambiguity rule" above). That list is worth
# nothing sitting in plan.md on a build box: the PR body is where a reviewer
# actually reads it and where a wrong assumption is cheap to correct. Lifted
# verbatim from the plan's '## ASSUMPTIONS' heading to the next heading. A plan
# with no such section (every board project, and any issue-lane plan that had
# nothing to assume) produces an empty string and the body is byte-identical.
ASSUMPTIONS_SECTION=""
_ASSUM=$(awk '/^##[[:space:]]*ASSUMPTIONS/{f=1;next} f&&/^##[[:space:]]/{exit} f' "$BUILD/plan.md" 2>/dev/null | head -c 1500)
[ -n "$(printf '%s' "$_ASSUM" | tr -d '[:space:]')" ] && \
  ASSUMPTIONS_SECTION=$(printf '\n## Assumptions\n\nThe ticket did not settle these; the plan took the most conservative reading and built. Correct any of them here and the fix is one comment.\n%s\n' "$_ASSUM")
# <<< assumptions section
# >>> spec changes section (BH-5799)
# The plan's '## Spec changes from comments' section rides into the PR body,
# so the lead review can compare it with the ticket thread (checklist item 1).
# Verbatim to the next '## ' heading, capped at 1500 bytes. A plan with no such
# section says so in one line: the reviewer must see that it is missing.
SPEC_CHANGES_SECTION=""
_SPECC=$(awk '/^##[[:space:]]*Spec changes from comments/{f=1;next} f&&/^##[[:space:]]/{exit} f' "$BUILD/plan.md" 2>/dev/null | head -c 1500)
if [ -n "$(printf '%s' "$_SPECC" | tr -d '[:space:]')" ]; then
  SPEC_CHANGES_SECTION=$(printf '\n## Spec changes from comments\n%s\n' "$_SPECC")
else
  SPEC_CHANGES_SECTION=$(printf "\n## Spec changes from comments\n\nThe plan carried no 'Spec changes from comments' section.\n")
fi
# <<< spec changes section (BH-5799)
# >>> repro section
# The pre-build repro's PR-body section (BH-2004). Empty with the stub render.
REPRO_SECTION=""
command -v pr_pr_section >/dev/null 2>&1 && REPRO_SECTION="$(pr_pr_section "$BUILD")"
# <<< repro section
# >>> stacked banner
# Every variable here is defaulted because this block sits INSIDE the evidence
# block, which tests/evidence-block-test.sh and tests/pr-body-closes-test.sh
# extract verbatim and source under `set -u` with only their own inputs.
# The one fact a reviewer of a stacked PR needs before reading anything else:
# the base is a feature branch, so the diff is only this ticket's change and the
# PR retargets itself when the parent lands. Empty on every ordinary build, and
# the body is then byte-identical.
STACK_SECTION=""
[ -n "${STACK_ON:-}" ] && STACK_SECTION=$(printf '\nSTACKED on `%s` (%s). This PR'"'"'s base is that branch, not `%s`, so the diff below is ONLY this ticket'"'"'s change — the parent'"'"'s work is already in the base. GitHub retargets this PR to `%s` when the parent merges and its branch is deleted; until then the merge conductor holds it as STACKED_WAIT and never merges a PR into a feature branch.\n' \
  "$STACK_ON" "${STACK_PARENT_PR:-the parent PR}" "${BASE_MAIN:-main}" "${BASE_MAIN:-main}")
# BH-9723: a stack adopted from a build_stacks row names its parent PR number.
[ -n "${STACK_ON:-}" ] && [ -n "${STACK_PARENT_N:-}" ] && STACK_SECTION=$(printf '%s\nStacked-on: #%s\n' "$STACK_SECTION" "$STACK_PARENT_N")
# <<< stacked banner
# >>> hotfix banner
# The first line of the body names it (#368). Defaulted INSIDE the evidence
# block's markers, because tests/pr-body-closes-test.sh and
# tests/evidence-block-test.sh source this region verbatim under `set -u` with
# only their own variables — and guarded on the lane's kill flag so that
# HOTFIX_LANE=0 renders the body this pipeline rendered before #368, byte for
# byte. The line COUNT does not change, so `Closes #n` is still line 2.
HOTFIX_PREFIX=""
if [ "${HOTFIX:-}" = 1 ]; then
  if ! command -v hotfix_lane_on >/dev/null 2>&1 \
     || [ "$(hotfix_lane_on "${HARNESS:-/root/harness}")" = 1 ]; then
    HOTFIX_PREFIX="HOTFIX: "
  fi
fi
# <<< hotfix banner
PR_BODY_FOR() { # PR_BODY_FOR <evidence-section>
  # The body's first line names the same subject the title does (BH-1415): it
  # read `git log -1` and printed `Ticket BH-<n> — spec(BH-<n>): …` on every
  # build of the 2026-09-22 wave. The `:-` default is mandatory, not tidiness —
  # tests/pr-body-closes-test.sh, tests/evidence-block-test.sh and
  # tests/hotfix-pr-label-test.sh source this block under `set -u` without
  # setting PR_SUBJECT, and for them the rendered body stays byte-identical.
  # Captured inside the function, so the fallback is still THIS call's HEAD;
  # head on a git pipe is a SIGPIPE race under pipefail (BH-1248).
  local EB_SUBJECT; EB_SUBJECT="${PR_SUBJECT:-}"
  [ -n "$EB_SUBJECT" ] || EB_SUBJECT=$(git log -1 --format=%s)
  EB_SUBJECT=${EB_SUBJECT:0:100}
  # A child slice never closes its parent (BH-1706): prepr_body_keywords turns
  # `Closes #<parent>` into `Part of #<parent>`. Without bin/lib/prepr-gate.sh
  # (the suites that source this block alone) the body passes through as is.
  local _KW=cat
  command -v prepr_body_keywords >/dev/null 2>&1 && _KW=prepr_body_keywords
  # BH-6392: the plan's tests-that-must-change and the commits' TEST-CHANGE:
  # lines, for the self-check's test-ownership rule. Empty without the lib.
  local TEST_CHANGE_SECTION=""
  if command -v psc_test_change_section >/dev/null 2>&1; then
    TEST_CHANGE_SECTION=$(psc_test_change_section "$BUILD/plan.md" "origin/${BASE:-main}")
  fi
  # BH-10112: the client's video points with a built / not built column, read
  # from the builder's $BUILD/video-points-built.tsv. Empty with no
  # $BUILD/video-context.json, so a body with no video is byte-identical.
  local VIDEO_SECTION=""
  if [ -s "${BUILD:-}/video-context.json" ]; then
    command -v vpp_render >/dev/null 2>&1 || . "$HARNESS/bin/lib/video-points-prompt.sh" 2>/dev/null
    command -v vpp_render >/dev/null 2>&1 \
      && VIDEO_SECTION=$(vpp_render pr "$BUILD/video-context.json" "$BUILD/plan.md" "$BUILD/video-points-built.tsv")
    [ -n "$VIDEO_SECTION" ] && VIDEO_SECTION="$VIDEO_SECTION"$'\n\n'
  fi
  printf '%sTicket %s — %s
%s%s
## What
%s

## Why
%s

%s
%s
%s

---
Plan: harness build %s. Planned on %s, executed on %s, adversarially reviewed on %s (VERDICT: %s). %s%s %s

<details><summary>Build context %s</summary>

Which rules and prompts produced this diff. Same signature = identical context; a different one means the rules or prompts moved between builds.

- context signature: `%s`
- harness commit: `%s`
- box: `%s`
- rules/bin in sync with checkout: %s
- checkout vs origin: %s

Full manifest (per-input digests): `%s/context.json` on the build box.

</details>
%s
🤖 Generated with [Claude Code](https://claude.com/claude-code)' \
    "$HOTFIX_PREFIX" "$KEY" "$EB_SUBJECT" "${CLOSES_LINE:+$CLOSES_LINE
}" "$STACK_SECTION" "$WHAT_LIST" "$WHY_EXCERPT" "$VERIFY_LINE" "$SPEC_LINE" "${ASSUMPTIONS_SECTION}${PREPR_SECTION:-}${REPRO_SECTION:-}${SPEC_CHANGES_SECTION:-}${FILES_SECTION:-}${PROJECT_21_SECTION:-}${NOTMET_SECTION:-}${NH_PR_SECTION:-}${CALLERS_SECTION:-}${TEST_CHANGE_SECTION:-}${VIDEO_SECTION:-}" "$(basename "$BUILD")" "$PLAN_MODEL" "$EXECUTE_MODEL" "$REVIEW_MODEL" "${EI_PR_VERDICT:-APPROVE}" "$MERGE_NOTE" "$MIG_SECTION" "$COST_LINE" \
    "$CTX_SIG" "$CTX_SIG" "$CTX_COMMIT" "$(hostname)" "$CTX_SYNC" "$CTX_FRESH" "$BUILD" "$1" \
    | "$_KW"
}
# <<< evidence block
# The last boundary before a PR exists (BH-1526): a ticket held during the
# review stands down here, with its branch pushed and no PR opened.
HOLD_STAGE_CHECK pr
# >>> pr open
GH_LIVE
# >>> pr create call
# WHERE THIS CREATE'S STDERR STARTS. The log is append-only and survives a
# RESUME_BUILD, so reading its tail would hand the PREVIOUS run's error to this
# run's failure line as if it were the reason — a lie about which create failed
# and why. Nothing is truncated (the file ships as a build artifact); the
# failure block below reads only the bytes this create wrote.
GH_ERR_AT=$(wc -c < "$BUILD/gh-stderr.log" 2>/dev/null | tr -d ' ')
# Hoisted out of the failure block below, because the ladder needs the slug too.
PCF_SLUG=$(git remote get-url origin 2>/dev/null | sed -E 's#(git@github.com:|https://github.com/)##; s#\.git$##')
# >>> pr create ladder (BH-848)
# ONE RUNG WAS THE BUG. `gh pr create` is GraphQL, and on a pool machine it runs
# on an App installation token whose GraphQL budget is chronically exhausted
# ("API rate limit already exceeded for installation ID 161623167"). The adopt
# that used to live here was `gh pr list` — GraphQL again, same bucket, same
# failure — so the build wrote PR_CREATE_FAILED while the PR itself got opened by
# a later path, and bin/merge-sweep.sh (line 1 must read `PR_CREATED https://`)
# never saw it. Ten CI-green APPROVE PRs in one day.
# bin/lib/gh-pr-create.sh climbs instead: GraphQL create, GraphQL adopt, REST
# adopt, REST create, then every other identity this box holds. REST and GraphQL
# are separate budgets (the same lesson BH-709 and BH-374 already taught the read
# paths).
# THE GRAPHQL ADOPT MOVED INTO THE LIB, IT DID NOT GO AWAY — it is rung
# graphql-adopt, above the kill flag, so PR_CREATE_REST_FALLBACK=0 leaves this
# call site doing create-then-adopt exactly as the else branch below does. An
# adopt out here as well would only spend the same exhausted budget twice.
# WHEN THE LIB IS ABSENT — an older tree mid-propagation — the else branch is the
# create and the GraphQL adopt exactly as they were before #848.
# shellcheck source=bin/lib/gh-pr-create.sh
[ -r "$HARNESS/bin/lib/gh-pr-create.sh" ] && . "$HARNESS/bin/lib/gh-pr-create.sh"
# >>> pr trailers (BH-3987)
# THE PR SAYS WHO BUILT IT. A `Harness-Job:` / `Harness-Ticket:` block goes at
# the foot of $BUILD/pr-body.md, after the footer, before either create below
# reads it. A box build's job id is $JOB_ID; a pool build (BUILDER_EXEC=1) has it
# in job.json; with neither it is `none`. A missing trailer never fails a build: with
# the lib absent the body opens as it always did, and a write that fails leaves
# the body untouched and says so once in pipeline.log.
# shellcheck source=bin/lib/pr-trailers.sh
[ -r "$HARNESS/bin/lib/pr-trailers.sh" ] && . "$HARNESS/bin/lib/pr-trailers.sh"
_pr_trailers_s1() {
  command -v pr_trailers_apply >/dev/null 2>&1 || return 0
  pr_trailers_apply "$BUILD/pr-body.md" "$(pr_trailers_job_for "$BUILD")" "$KEY" \
    || echo "$(STAMP) [$PROJECT/$KEY] pr trailers: could not write $BUILD/pr-body.md — PR opened without trailers" >> "$BUILD/pipeline.log"
  return 0
}
# <<< pr trailers
# >>> pr title subject (tests/run-build-pr-title.bh-1415-test.sh drives this block)
# THE TITLE IS THE TICKET, NOT THE LAST COMMIT (BH-1415). `git log -1` was the
# whole rule until this block, and the spec artifact stage commits
# `spec(<KEY>): the plan this build was executed from` AFTER execute — so on
# nearly every build HEAD *is* that commit and the PR was called
# `BH-<n>: spec(BH-<n>): the plan this build was executed from`. 33 of them in
# one wave on 2026-09-22.
#
# Three rungs, first non-empty wins:
#   1. the ticket's own title, which is what the PR is FOR;
#   2. the newest commit subject that is not the spec commit;
#   3. HEAD's subject — today's behaviour, so a build with no ticket-meta.json
#      and nothing but a spec commit still opens a PR with a name on it.
# The `$KEY: ` strip is not cosmetic: rung 2's subjects already start with the
# key, and the create below prefixes it again.
# git log is captured into a variable BEFORE the filter: head/grep on a git pipe
# is a SIGPIPE race under pipefail (BH-1248), and a 141 here would open the PR
# with an empty title.
PR_SUBJECT=$(jq -r '.title // ""' "$BUILD/ticket-meta.json" 2>/dev/null)
if [ -z "${PR_SUBJECT//[[:space:]]/}" ]; then
  PR_SUBJECTS=$(git log -12 --format=%s HEAD)
  PR_SUBJECT=$(printf '%s\n' "$PR_SUBJECTS" \
    | grep -vxF -- "spec($KEY): the plan this build was executed from" | sed -n 1p)
fi
[ -n "${PR_SUBJECT//[[:space:]]/}" ] || PR_SUBJECT=$(git log -1 --format=%s)
case "$PR_SUBJECT" in "$KEY: "*) PR_SUBJECT=${PR_SUBJECT#"$KEY: "} ;; esac
PR_SUBJECT=${PR_SUBJECT:0:80}
# <<< pr title subject
# The REST rung posts the body from a file, and `--body-file` is what rung 1
# wants anyway, so the body is written once and every rung reads the same bytes.
PR_BODY_FOR "$EVIDENCE_SECTION" > "$BUILD/pr-body.md"
# >>> self-check stop mark (BH-9434)
PV_SC_N0=$( { wc -l < "$BUILD/self-check-prepush.txt"; } 2>/dev/null | tr -d ' ' ); PV_SC_N0=${PV_SC_N0:-0}
# <<< self-check stop mark (BH-9434)
# >>> pr body fix round
# BH-5790 / BH-6393: THE BODY CARRIES WHAT THE LEAD REVIEW WOULD BLOCK ON, and
# the builder checks it before the hub does. Every row of
# catalog/pr-self-check.tsv runs on the final head and body (no --only: the
# same rules the worklist's self-check gate, bin/lib/lead-gates.d/75-self-check.sh,
# runs after the PR is open), at most 2 times:
#   - a plan-files refusal gets one reason line per unplanned file under
#     `## Files outside the plan`, from psc_plan_missing, with no model turn;
#   - a body-* refusal (Why, an acceptance section or gate table, the probe the
#     ticket names) buys ONE fix turn in the open phase that writes only the
#     missing sections to $BUILD/pr-body-fix.md, inserted here;
#   - what still refuses on the second check goes into the body under
#     `## Pre-open check: refusals left`. That heading must never match the
#     acceptance/self-check/evidence/why section matchers, or a finding would
#     score as a section.
# In the open phase a refusal that is left stops the build after this span
# (`# >>> self-check stop (BH-9434)`, row
# run_build.verify.stop_on_self_check_refusal; 0 = the PR opens with the
# findings, as before). The edit phase never stops. Phase `edit` is the settle
# stage's `gh pr edit` (bin/lib/rb/result.sh): its body is rendered fresh, so
# the open-time fix sections are inserted again, never bought again. One line
# per phase goes to $BUILD/self-check-prepush.txt. PR_SELF_CHECK=0 turns the
# step off together with the hub hold.
_pr_body_insert() { # <body-file> <section-file>
  # Before the footer (the `---` above "Plan: harness build"), so the added
  # sections sit with the body and the attribution footer stays last; no
  # footer = appended.
  awk -v f="$2" '
    { L[++n] = $0 }
    END {
      at = 0
      for (i = 1; i < n; i++) if (L[i] == "---" && L[i + 1] ~ /^Plan: harness build/) { at = i; break }
      for (i = 1; i <= n; i++) {
        if (i == at) { while ((getline x < f) > 0) print x; print "" }
        print L[i]
      }
      if (!at) { print ""; while ((getline x < f) > 0) print x }
    }' "$1" > "$1.new" && mv -f "$1.new" "$1"
}
_pr_self_check_prepush() { # <body-file> <open|edit>
  local body="$1" phase="${2:-open}" psc="$HARNESS/bin/pr-self-check.sh" tk="$BUILD/ticket-body.md"
  local b out rc ref miss k try=0 bought=0 verdict ids p subj n=0 fixed
  local rec="$BUILD/self-check-prepush.txt" fk wt wrc wo sk
  PSC_STACK_STOP=""
  if ! [ -x "$psc" ] || ! [ -s "$body" ]; then
    echo "$phase tries=0 verdict=could-not-run rules=-" >> "$rec"; return 0
  fi
  # The self-check's kill switch is the fix round's too (lead review
  # lr-5846): PR_SELF_CHECK=0 buys no FIX_MODEL turn. Env first, then the
  # lead-review lane registry; unread = on, like the self-check gate.
  k="${PR_SELF_CHECK:-}"
  [ -n "$k" ] || { command -v lane_knob >/dev/null 2>&1 && k=$(lane_knob lead-review PR_SELF_CHECK "${PROJECT:-}" 2>/dev/null); }
  if [ "$k" = 0 ]; then
    echo "$(STAMP) [${PROJECT:-?}/${KEY:-?}] pr body: the self-check is off (PR_SELF_CHECK=0); no fix round" >> "$BUILD/pipeline.log"
    return 0
  fi
  jq -r '.body // ""' "$BUILD/ticket-meta.json" > "$tk" 2>/dev/null || : > "$tk"
  b="origin/${BASE:-main}"; git rev-parse -q --verify "$b^{commit}" >/dev/null 2>&1 || b="${BASE:-main}"
  # psc_plan_missing lists the files plan-files refuses, uncut. A lib that will
  # not source writes no reason lines; the check itself still runs.
  command -v psc_plan_missing >/dev/null 2>&1 || . "$HARNESS/bin/lib/pr-self-check.sh" 2>/dev/null
  # Edit phase: put back the sections the open phase's fix turn wrote, unless
  # every line of them is already in the body.
  if [ "$phase" = edit ] && [ -s "$BUILD/pr-body-fix.md" ] \
     && grep -v '^[[:space:]]*$' "$BUILD/pr-body-fix.md" | grep -qvxF -f "$body"; then
    _pr_body_insert "$body" "$BUILD/pr-body-fix.md"
  fi
  while :; do
    try=$((try + 1))
    out=$(env -u PR_SELF_CHECK_ONLY PSC_PHASE="$phase" "$psc" check --repo . --base "$b" --head HEAD --body "$body" --ticket "$tk" ${KEY:+--key "$KEY"} 2>/dev/null); rc=$?
    if [ "$rc" != 0 ] && [ "$rc" != 1 ]; then
      echo "$(STAMP) [$PROJECT/$KEY] pr self-check: could not run ($phase): $(head -1 <<<"$out" | cut -c1-200)" >> "$BUILD/pipeline.log"
      echo "$phase tries=$try verdict=could-not-run rules=-" >> "$rec"
      return 0
    fi
    ref=$(sed -n 's/^REFUSE //p' <<<"$out")
    [ -n "$ref" ] && [ "$try" -lt 2 ] || break
    if grep -q '^plan-files:' <<<"$ref" && command -v psc_plan_missing >/dev/null 2>&1 \
       && miss=$(psc_plan_missing . "$b" HEAD "$body" "") && [ -n "$miss" ]; then
      { printf '## Files outside the plan\n\n'
        while IFS= read -r p; do
          [ -n "$p" ] || continue
          n=$((n + 1))
          subj=$(git log -1 --format=%s "$b..HEAD" -- "$p" 2>/dev/null | tr -d '`' | cut -c1-120)
          if [ -n "$subj" ]; then printf -- '- `%s`: changed in this build by "%s"; the plan'"'"'s Files to touch does not name it.\n' "$p" "$subj"
          else printf -- '- `%s`: changed in this build; the plan'"'"'s Files to touch does not name it.\n' "$p"; fi
        done <<<"$miss"; } > "$BUILD/pr-body-outside.md"
      _pr_body_insert "$body" "$BUILD/pr-body-outside.md"
      echo "$(STAMP) [$PROJECT/$KEY] pr self-check: wrote $n reason line(s) under Files outside the plan" >> "$BUILD/pipeline.log"
    fi
    miss=$(grep '^body-' <<<"$ref")
    if [ -n "$miss" ] && [ "$phase" = open ]; then
      bought=1
      rm -f "$BUILD/pr-body-fix.md"
      CC fix "$FIX_MODEL" 900 "$BUILD/pr-body-fix-run.txt" "The PR body at $body is missing sections the lead review would BLOCK on. Do NOT edit any repo file and do NOT commit. Write ONLY the missing sections, as markdown, to $BUILD/pr-body-fix.md, from the facts of this build. The body always has a '## Why' heading, so a body-why finding means its text is too thin; an acceptance finding wants a section that names the acceptance tests and their results (the plan at $BUILD/plan.md, the diff \`git diff $b...HEAD\`, the test output in $BUILD). Each one must be true: if a fact is not in the build record, say it was not run. Missing:
$miss"
      [ -s "$BUILD/pr-body-fix.md" ] && _pr_body_insert "$body" "$BUILD/pr-body-fix.md"
    fi
  done
  if [ "$bought" = 1 ]; then
    fixed=$(grep '^body-' <<<"$ref")
    if [ -z "$fixed" ]; then echo "$(STAMP) [$PROJECT/$KEY] pr body: fixed — the fix turn added the missing sections" >> "$BUILD/pipeline.log"
    else echo "$(STAMP) [$PROJECT/$KEY] pr body: still missing after the fix turn — $(tr '\n' ';' <<<"$fixed" | cut -c1-400)" >> "$BUILD/pipeline.log"; fi
  fi
  if [ -z "$ref" ]; then
    verdict=pass; ids=-
    echo "$(STAMP) [$PROJECT/$KEY] pr self-check: pass on try $try ($phase)" >> "$BUILD/pipeline.log"
  else
    verdict=refused; ids=$(sed 's/:.*//' <<<"$ref" | awk '!s[$0]++' | paste -sd, -)
    { printf '## Pre-open check: refusals left\n\n'
      printf 'The builder ran bin/pr-self-check.sh %s times on this head before it %s the PR. These findings are still open, and the lead review reads them:\n' \
        "$try" "$([ "$phase" = edit ] && echo updated || echo opened)"
      sed 's/^/- /' <<<"$ref"; } > "$BUILD/pr-body-findings.md"
    _pr_body_insert "$body" "$BUILD/pr-body-findings.md"
    echo "$(STAMP) [$PROJECT/$KEY] pr self-check: still refused after $try tries ($phase) — $ids; the findings are in the body" >> "$BUILD/pipeline.log"
  fi
  # >>> stack foreign check (BH-9598)
  # A BRANCH THAT CARRIES AN OPEN PARENT'S COMMITS DOES NOT OPEN FOR REVIEW.
  # project-6 #3662 (TK-3660) carried TK-3659's commits while #3661 was open,
  # and the refusal above was only a body section. Open phase only: for the
  # first foreign key with an open PR (bin/lib/wait-blocker.sh),
  # PSC_STACK_STOP="<KEY>\t<pr>\t<head ref>", and the create below opens a
  # draft and the build stands down as a stack-wait (`# >>> stack foreign
  # stop`). Every foreign key is checked: the list is read once, each key is a
  # cache lookup, and the refusal itself names at most 10 commits. An unreadable open-PR list stops too, with PR "?" (fail closed:
  # dfs_stop_check re-reads the parent before the next spawn). A foreign key
  # with no open PR (merged or closed) keeps the path above. Knob
  # STACK_FOREIGN_DRAFT (1; 0 = open the PR as before),
  # catalog/lanes.d/_lib.stale-parent.knobs.d/STACK_FOREIGN_DRAFT.json.
  if [ "$phase" = open ] && [ "$verdict" = refused ] && [ "${STACK_FOREIGN_DRAFT:-1}" != 0 ] \
     && grep -q '^foreign-commits:' <<<"$ref"; then
    command -v wb_foreign_keys >/dev/null 2>&1 || . "$HARNESS/bin/lib/wait-blocker.sh" 2>/dev/null
    if command -v wb_foreign_keys >/dev/null 2>&1 && wt=$(mktemp "${TMPDIR:-/tmp}/psc-wb.XXXXXX" 2>/dev/null); then
      while IFS= read -r fk; do
        [ -n "$fk" ] || continue
        # Into a file, not $( ): the open-PR list is read once per build.
        wb_open_pr "${PCF_SLUG:-}" "$fk" > "$wt"; wrc=$?
        wo=$(head -n 1 "$wt")
        case "$wrc" in
          0) PSC_STACK_STOP="$fk"$'\t'"${wo%%$'\t'*}"$'\t'"${wo#*$'\t'}"; break ;;
          2) PSC_STACK_STOP="$fk"$'\t?\t'"ticket/$(printf '%s' "$fk" | tr '[:upper:]' '[:lower:]')"; break ;;
        esac
      done < <(wb_foreign_keys "$ref")
      rm -f "$wt"
      if [ -n "$PSC_STACK_STOP" ]; then
        sk="${PSC_STACK_STOP%%$'\t'*}"
        echo "$(STAMP) [$PROJECT/$KEY] pr self-check: this branch carries commits of $sk, whose PR is open or unreadable ($(cut -f2 <<<"$PSC_STACK_STOP")) — the PR opens as a draft and the build stands down as a stack-wait" >> "$BUILD/pipeline.log"
      else
        echo "$(STAMP) [$PROJECT/$KEY] pr self-check: foreign-commits names no key with an open PR — no stack stop" >> "$BUILD/pipeline.log"
      fi
    fi
  fi
  # <<< stack foreign check (BH-9598)
  # The rec line keeps its BH-6393 shape (bin/pipeline-health.sh reads it);
  # the stop is the pipeline.log line above.
  echo "$phase tries=$try verdict=$verdict rules=$ids" >> "$rec"
  return 0
}
# >>> claim drift (BH-9440)
# A diff that changes files outside the list the plan stage claimed re-posts
# the union to its claim and asks the overlap guard again, BEFORE the PR
# opens (bin/lib/claim-drift.sh). A DEFER is a note in the body, never a stop.
# shellcheck source=bin/lib/claim-drift.sh
[ -r "$HARNESS/bin/lib/claim-drift.sh" ] && . "$HARNESS/bin/lib/claim-drift.sh" 2>/dev/null
if command -v claim_drift_check >/dev/null 2>&1; then
  claim_drift_check "$BUILD" "origin/$BASE" || :
  [ -s "$BUILD/claim-drift.md" ] && _pr_body_insert "$BUILD/pr-body.md" "$BUILD/claim-drift.md"
fi
# <<< claim drift
_pr_self_check_prepush "$BUILD/pr-body.md" open
# <<< pr body fix round
# >>> stack foreign draft body (BH-9598)
# The stop's draft says why it is a draft, and carries the marker the rebuild's
# supersede close reads (`# >>> stack foreign supersede`) and the pool's self
# open-PR gate reads (bin/fly-pool.sh, _POOL_PR_STOP).
if [ -n "${PSC_STACK_STOP:-}" ]; then
  IFS=$'\t' read -r _SFS_KEY _SFS_PR _SFS_REF <<<"$PSC_STACK_STOP"
  { printf "## Held: this branch carries an open parent's commits\n\n"
    printf 'This branch carries commits of %s, and its PR (#%s, %s) is not merged. So this PR is a draft: it gets no review and no merge-queue step. The pool holds %s as a stack-wait, and rebuilds it on %s after %s merges. The rebuild opens a new PR and closes this one.\n\n' \
      "$_SFS_KEY" "$_SFS_PR" "$_SFS_REF" "$KEY" "${BASE_MAIN:-main}" "$_SFS_KEY"
    printf '<!-- stack-foreign-stop: %s parent=%s -->\n' "$KEY" "$_SFS_KEY"; } > "$BUILD/pr-body-stack-stop.md"
  _pr_body_insert "$BUILD/pr-body.md" "$BUILD/pr-body-stack-stop.md"
fi
# <<< stack foreign draft body (BH-9598)
# >>> self-check stop (BH-9434)
# A self-check that still refuses after its tries opens no PR (the branch is
# already pushed): REVIEW_BLOCKED pr-self-check, exit 6. Row
# run_build.verify.stop_on_self_check_refusal=0 is the old behaviour.
if command -v pv_self_check_stop >/dev/null 2>&1; then
  pv_self_check_stop "${PV_SC_N0:-0}" || exit 6
fi
# <<< self-check stop (BH-9434)
# BH-6672: the body carries suite output and evidence; no token shape is sent.
RB_TOKEN_REDACT "$BUILD/pr-body.md"
# >>> pr-open hold gate (tests/pool-hold-yield.bh-6091-test.sh drives this block)
# THE HOLD IS READ AGAIN AT THE CREATE (BH-6091). HOLD_STAGE_CHECK pr ran
# before the PR-body model turn above, so it is not a write-time read. Held:
# RB_HOLD_YIELD exits 3 with `HOLD_YIELD <KEY> at pr-open`. Unreadable: no PR
# is opened, the branch is already pushed, and the next run reads it again.
RB_HOLD_GATE pr-open || {
  RESULT "BUILD_DEFERRED hold unreadable at pr-open — the branch is pushed, no PR opened"; exit 3
}
# <<< pr-open hold gate
if command -v gh_pr_create_ladder >/dev/null 2>&1 && [ -n "$PCF_SLUG" ]; then
  _pr_trailers_s1
  # The stack-foreign stop opens its PR as a draft (BH-9598): GPC_DRAFT=1 for
  # this one create only, unset right after.
  export GPC_DRAFT="${PSC_STACK_STOP:+1}"
  PR_URL=$(gh_pr_create_ladder "$PCF_SLUG" "$BRANCH" "$BASE" \
    "$KEY: $PR_SUBJECT" "$BUILD/pr-body.md" \
    "$BUILD/gh-stderr.log" "$BUILD/pipeline.log" "$PROJECT/$KEY")
  unset GPC_DRAFT
else
  _pr_trailers_s1
  PR_URL=$(gh pr create --head "$BRANCH" --base "$BASE" --title "$KEY: $PR_SUBJECT" --body-file "$BUILD/pr-body.md" ${PSC_STACK_STOP:+--draft} 2>>"$BUILD/gh-stderr.log")   # gh-guard-allow: a write, not a decision read
  # gh pr create fails when the head already has an open PR (continue-mode always,
  # retries sometimes). The PR existing IS success — adopt its URL instead of
  # shipping a PR_CREATED with an empty URL that no close-out handler can heal.
  if [ -z "$PR_URL" ]; then
    PR_URL=$(gh pr list --head "$BRANCH" --state open --json url -q '.[0].url' 2>/dev/null)   # gh-guard-allow: read not converted by BH-770.1; #770 tracks it
    [ -n "$PR_URL" ] && echo "$(STAMP) [$PROJECT/$KEY] pr create failed but open PR exists on $BRANCH — adopted $PR_URL" >> "$BUILD/pipeline.log"
  fi
fi
# <<< pr create ladder
# >>> pr create failed
# NO URL AND NO PR TO ADOPT: this build has no PR, and the only honest thing to
# do is say why in the words gh used (#574). PR_CREATE_ERR is what the RESULT
# ratchet at the top of this file folds into the terminal line, so the sweep
# escalates for the real reason instead of chasing a PR that was never opened.
# The ALERTS line is written HERE, before the RESULT, so a pipeline killed
# between the two still leaves the human-readable escalation on disk.
if [ -z "$PR_URL" ]; then
  PR_CREATE_ERR=$(tail -c "+$(( ${GH_ERR_AT:-0} + 1 ))" "$BUILD/gh-stderr.log" 2>/dev/null | tr '\n\t' '  ' | tr -s ' ' | tail -c 300)
  [ -n "${PR_CREATE_ERR// /}" ] || PR_CREATE_ERR="gh pr create returned no url and wrote no error"
  echo "$(STAMP) [$PROJECT/$KEY] PR CREATE FAILED on $BRANCH (base $BASE): $PR_CREATE_ERR — nothing to adopt, so this build has NO PR. Open it by hand with: gh pr create --head $BRANCH --base $BASE_MAIN -R $PCF_SLUG" >> "$ALERTS"
  echo "$(STAMP) [$PROJECT/$KEY] pr create failed and no open PR exists on $BRANCH: $PR_CREATE_ERR" >> "$BUILD/pipeline.log"
  # THE LEDGER ROW FOR "built, reviewed, no PR" (BH-614). The `result` artifact
  # carries line 1 and the `pr_url` one is guarded on a url, so nothing could
  # list these builds by branch. ref = the branch, because that is what an
  # operator opens the PR from by hand and what a rebuild targets. Written
  # before RESULT() like the ALERTS line above, and fail-open: a box with no
  # jobs worker records nothing and the build still ends the same way.
  if [ -n "${JOB_ID:-}" ] && command -v job_artifact_put >/dev/null 2>&1; then
    job_artifact_put pr_create_failed "$BRANCH" "$(jq -nc \
      --arg b "$(basename "$BUILD")" --arg br "$BRANCH" --arg base "$BASE" \
      --arg e "$(printf '%.900s' "$PR_CREATE_ERR")" \
      '{record:$b,branch:$br,base:$base,error:$e}' 2>/dev/null)" >/dev/null 2>&1 || true
  fi
fi
# <<< pr create failed
# <<< pr create call
# >>> stack foreign stop (BH-9598)
# The stop (`# >>> stack foreign check`): the PR is a draft, the RESULT is a
# stack-wait that names the parent (bin/lib/wait-blocker.sh wb_stop_line, read
# by defer_wait_key and _dfs_blocker; the self open-PR gate reads the draft's
# body marker), and the
# build exits 3. Everything after this point (labels, the board comment, the
# in-build lead review, the merge-queue step) does not run. An adopted PR that
# was not a draft is set back to draft. No ALERTS line: a wait is not a fault.
if [ -n "${PSC_STACK_STOP:-}" ]; then
  IFS=$'\t' read -r _SFS_KEY _SFS_PR _SFS_REF <<<"$PSC_STACK_STOP"
  _SFS_N=-
  if [ -n "$PR_URL" ]; then
    _SFS_N=$(grep -oE '[0-9]+$' <<<"$PR_URL"); [ -n "$_SFS_N" ] || _SFS_N=-
    if gh pr ready --undo "$PR_URL" >/dev/null 2>>"$BUILD/gh-stderr.log"; then   # gh-guard-allow: a write (draft), not a decision read; it has no REST form
      echo "$(STAMP) [$PROJECT/$KEY] stack foreign stop: $PR_URL is a draft" >> "$BUILD/pipeline.log"
    else
      echo "$(STAMP) [$PROJECT/$KEY] stack foreign stop: gh pr ready --undo $PR_URL did not answer 0 (a new draft is already a draft)" >> "$BUILD/pipeline.log"
    fi
  fi
  command -v wb_stop_line >/dev/null 2>&1 || . "$HARNESS/bin/lib/wait-blocker.sh" 2>/dev/null
  RESULT "$(wb_stop_line "$_SFS_REF" "$_SFS_PR" "$_SFS_N" "${BASE_MAIN:-main}")"
  exit 3
fi
# <<< stack foreign stop (BH-9598)
# THE PR IS OPEN from here on (BH-6091 review): a hold at a later write point
# (the QA fix push) yields that write only, and RESULT still says PR_CREATED.
[ -n "$PR_URL" ] && RB_PR_OPEN=1
# >>> stack foreign supersede (BH-9598)
# THE REBUILD CLOSES THE STOP DRAFT. A rebuild after the parent merged runs on
# ticket/<key>-rN (the stop's draft holds ticket/<key>). When its PR opens, an
# open DRAFT on ticket/<key> whose body has this key's stop marker is closed
# with a comment. A non-draft PR, or one with no marker, is never touched. A
# failed read or close is one pipeline.log line; the build result stands.
_SFS_KL=$(printf '%s' "$KEY" | tr '[:upper:]' '[:lower:]')
if [ -n "$PR_URL" ] && [ -z "${PSC_STACK_STOP:-}" ] && [ -n "${PCF_SLUG:-}" ] \
   && [[ "$BRANCH" =~ ^ticket/${_SFS_KL}(-r[0-9]+)$ ]] && command -v gh_rest >/dev/null 2>&1; then
  _SFS_T=$(mktemp "${TMPDIR:-/tmp}/sfs.XXXXXX" 2>/dev/null) || _SFS_T=""
  if [ -n "$_SFS_T" ] && gh_rest GET "repos/$PCF_SLUG/pulls?state=open&head=${PCF_SLUG%%/*}:ticket/${_SFS_KL}&per_page=100" > "$_SFS_T" 2>/dev/null; then
    for _SFS_N in $(jq -r --arg m "<!-- stack-foreign-stop: $KEY " \
        '.[]? | select(.draft == true and ((.body // "") | contains($m))) | .number' "$_SFS_T" 2>/dev/null); do
      printf 'Superseded by %s, rebuilt on %s after the parent merged.\n' "$PR_URL" "${BASE_MAIN:-main}" > "$_SFS_T.c"
      gh_rest_comment "$PCF_SLUG" "$_SFS_N" "$_SFS_T.c" >/dev/null 2>&1 || true
      if gh_rest_close "$PCF_SLUG" "$_SFS_N" pulls >/dev/null 2>&1; then
        echo "$(STAMP) [$PROJECT/$KEY] stack foreign supersede: closed draft #$_SFS_N (superseded by $PR_URL)" >> "$BUILD/pipeline.log"
      else
        echo "$(STAMP) [$PROJECT/$KEY] stack foreign supersede: could not close draft #$_SFS_N (HTTP ${GH_REST_STATUS:-000})" >> "$BUILD/pipeline.log"
      fi
      rm -f "$_SFS_T.c"
    done
  else
    echo "$(STAMP) [$PROJECT/$KEY] stack foreign supersede: the open PRs of ticket/${_SFS_KL} did not read (HTTP ${GH_REST_STATUS:-000}) — no draft closed" >> "$BUILD/pipeline.log"
  fi
  [ -n "$_SFS_T" ] && rm -f "$_SFS_T"
fi
# <<< stack foreign supersede (BH-9598)
# >>> pr labels (BH-7929)
# A ticket body line `PR-Labels: a, b` labels the PR it opens
# (bin/lib/rb-pr-labels.sh). First after the create, so the labels land before
# the first CI run reads them; an unknown label is one pipeline.log line.
if [ -n "$PR_URL" ]; then
  # shellcheck source=bin/lib/rb-pr-labels.sh
  command -v prl_apply >/dev/null 2>&1 || { [ -r "$HARNESS/bin/lib/rb-pr-labels.sh" ] && . "$HARNESS/bin/lib/rb-pr-labels.sh"; }
  command -v prl_apply >/dev/null 2>&1 && prl_apply "$PROJECT" "$PR_URL" "$BUILD/ticket-meta.json" "$BUILD/pipeline.log"
fi
# <<< pr labels
# --- THE LABEL FOLLOWS THE WORK (#368, hotfix lane 1/3) ----------------------
# A SEPARATE REST WRITE, never a `--label` flag on the create above. That flag
# fails the whole CREATE when the label does not exist in the target repo, which
# would turn a missing label into a lost PR; POST issues/<n>/labels is the path
# bin/lib/merge-conductor-lib.sh already uses (gh pr edit --add-label broke on
# every example-org PR on 2026-09-13). Child #2's merge rule keys on this label,
# so a failed write is ONE ALERTS line naming the command that fixes it — and
# never a failed build: the PR is open either way, and a label is not worth
# throwing a finished diff away over.
#
# ticket-meta.json is read as the second opinion because a RESUME_BUILD (or a
# build whose early detection ran while gh was down) can reach this point with
# HOTFIX empty and the label sitting right there in the fetched issue.
HF_PR=0
[ "${HOTFIX:-}" = 1 ] && HF_PR=1
if [ "$HF_PR" = 0 ] && command -v hotfix_meta_is >/dev/null 2>&1; then
  hotfix_meta_is "$BUILD/ticket-meta.json" "$HARNESS" && HF_PR=1
fi
if command -v hotfix_lane_on >/dev/null 2>&1 && [ "$(hotfix_lane_on "$HARNESS")" = 0 ]; then HF_PR=0; fi
# BH-8150: the PR record writer. Without it each GitHub write below runs as
# before and nothing is recorded.
# shellcheck source=bin/lib/pr-record-write.sh
command -v prr_write >/dev/null 2>&1 || . "$HARNESS/bin/lib/pr-record-write.sh" 2>/dev/null \
  || { prr_write() { shift 4; "$@"; }; prr_note_push() { return 0; }; prr_now() { return 0; }; }
PRR_SLUG=$(sed -nE 's#^https://github.com/([^/]+/[^/]+)/pull/[0-9]+$#\1#p' <<<"${PR_URL:-}")
PRR_NUM=$(sed -nE 's#^https://github.com/[^/]+/[^/]+/pull/([0-9]+)$#\1#p' <<<"${PR_URL:-}")
if [ -n "$PR_URL" ] && [ "$HF_PR" = 1 ]; then
  HOTFIX=1
  HF_LABEL=$(hotfix_label "$HARNESS")
  # The slug comes off the PR URL itself rather than from git: it is the repo
  # the PR was actually opened in, which is the only one this write may touch.
  HF_SLUG=$(sed -nE 's#^https://github.com/([^/]+/[^/]+)/pull/[0-9]+$#\1#p' <<<"$PR_URL")
  HF_NUM=$(grep -oE '[0-9]+$' <<<"$PR_URL")
  if [ -n "$HF_SLUG" ] && [ -n "$HF_NUM" ] \
     && prr_write "$HF_SLUG" "$HF_NUM" labels - gh api -X POST "repos/$HF_SLUG/issues/$HF_NUM/labels" -f "labels[]=$HF_LABEL" >/dev/null 2>&1; then
    echo "$(STAMP) [$PROJECT/$KEY] labelled $PR_URL '$HF_LABEL'" >> "$BUILD/pipeline.log"
  else
    echo "$(STAMP) [$PROJECT/$KEY] HOTFIX $PR_URL could NOT be labelled '$HF_LABEL' — the hotfix merge rule keys on this label, so it will be treated as an ordinary PR until somebody adds it. If the label does not exist in the repo: gh label create $HF_LABEL -R ${HF_SLUG:-<slug>}" >> "$ALERTS"
  fi
  hotfix_announce "$HARNESS" "$PROJECT" "$KEY" pr_open "PR opened $PR_URL" >/dev/null 2>&1 || true
fi
# >>> contract step labels (BH-9929)
# The labels a contract step PR carries, as ONE separate REST write after the
# create (the hotfix label's path): `contract-step:<step>`, and
# `contract-change:human` when the gate block above found a drop-table,
# drop-column, merge or type class (bin/lib/lead-authority.sh holds such a PR for a
# human verdict; the PR body's CONTRACT-HUMAN-VERDICT line is the same signal,
# so a failed label write does not open the hold). Then the step row is
# recorded (cc_record, bin/lib/contract-change-record.sh). A failed label write
# is one ALERTS line; a failed record is one pipeline.log line. Never a failed
# build: the PR is open either way.
if [ -n "$PR_URL" ] && [ -n "${CCG_STEP:-}" ]; then
  CCG_SLUG=$(sed -nE 's#^https://github.com/([^/]+/[^/]+)/pull/[0-9]+$#\1#p' <<<"$PR_URL")
  CCG_NUM=$(sed -nE 's#^https://github.com/[^/]+/[^/]+/pull/([0-9]+)$#\1#p' <<<"$PR_URL")
  CCG_LARGS=(-f "labels[]=contract-step:$CCG_STEP")
  [ "${CCG_HUMAN:-0}" = 1 ] && CCG_LARGS+=(-f "labels[]=contract-change:human")
  if [ -n "$CCG_SLUG" ] && [ -n "$CCG_NUM" ] \
     && prr_write "$CCG_SLUG" "$CCG_NUM" labels - gh api -X POST "repos/$CCG_SLUG/issues/$CCG_NUM/labels" "${CCG_LARGS[@]}" >/dev/null 2>&1; then
    echo "$(STAMP) [$PROJECT/$KEY] CONTRACT-CHANGE: labelled $PR_URL contract-step:$CCG_STEP$([ "${CCG_HUMAN:-0}" = 1 ] && echo ' contract-change:human')" >> "$BUILD/pipeline.log"
  else
    echo "$(STAMP) [$PROJECT/$KEY] CONTRACT-CHANGE $PR_URL could NOT be labelled contract-step:$CCG_STEP — the autopilot keys a contract-step apply on this label, so it parks the SQL until somebody adds it (the human hold also reads the PR body)." >> "$ALERTS"
  fi
  # shellcheck source=bin/lib/contract-change-record.sh
  command -v cc_record >/dev/null 2>&1 || { [ -r "$HARNESS/bin/lib/contract-change-record.sh" ] && . "$HARNESS/bin/lib/contract-change-record.sh" 2>/dev/null; }
  if command -v cc_record >/dev/null 2>&1 && [ -n "${CCG_PARENT:-}" ]; then
    CCG_EV() { sed -nE "s/^[[:space:]]*(- )?$1:[[:space:]]*(.*[^[:space:]])[[:space:]]*\$/\\2/p" "$BUILD/contract-step.md" 2>/dev/null | head -1; }
    cc_record "$PROJECT" "$CCG_PARENT" "$CCG_STEP" pr_url="$PR_URL" head_sha="$(git rev-parse HEAD 2>/dev/null)" \
      classes="${CCG_CLASSES:-}" backup_ref="$(CCG_EV BACKUP)" restore_ref="$(CCG_EV RESTORE-TESTED)" verdict=pending \
      >/dev/null 2>&1 || echo "$(STAMP) [$PROJECT/$KEY] CONTRACT-CHANGE: the step row was not recorded (cc_record failed); the autopilot treats a missing row as not approved" >> "$BUILD/pipeline.log"
  fi
fi
# <<< contract step labels (BH-9929)
# >>> full-ci label (BH-7241)
# The target repo's full-CI label, when its own lane classifier says the PR
# needs the full lane (bin/lib/rb-full-ci-label.sh). Off unless the project's
# FULL_CI_LABEL row is set; a failed write is one pipeline.log line.
if [ -n "$PR_URL" ]; then
  # shellcheck source=bin/lib/rb-full-ci-label.sh
  command -v fcl_apply >/dev/null 2>&1 || { [ -r "$HARNESS/bin/lib/rb-full-ci-label.sh" ] && . "$HARNESS/bin/lib/rb-full-ci-label.sh"; }
  command -v fcl_apply >/dev/null 2>&1 && fcl_apply "$PROJECT" "$PR_URL" "$PWD" "$BASE" "$BUILD/pipeline.log"
fi
# <<< full-ci label
# >>> tracker link pr (BH-7921)
# On a Jira or Linear project the PR goes onto the ticket through the tracker
# contract (bin/lib/rb-tracker.sh rbt_link_pr: a Linear attachment, a Jira
# `PR: <url>` comment), and then the ticket moves to review. A GitHub issue
# needs neither: the body's Closes/Refs line links it. A failed step is one
# pipeline.log line; it never fails the build.
if [ -n "$PR_URL" ]; then
  { declare -F rbt_tracked >/dev/null || . "$HARNESS/bin/lib/rb-tracker.sh" 2>/dev/null; } \
    && rbt_tracked "$PROJECT" && rbt_link_pr "$PROJECT" "$TICKET" "$PR_URL" "$BUILD" # the route: tracker_kind jira|linear
fi
# <<< tracker link pr
STAGE_END pr-open "$T_PR"
# >>> live emit pr
# THE #745 FINDING, as code: a build whose `gh pr create` failed must never emit
# a PR as opened, and must never post an empty url as if it were one. Same split
# the tier-2 close-out below makes between `pr_created` and `pr_create_failed`.
if type LIVE >/dev/null 2>&1; then
  if [ -n "$PR_URL" ]; then
    LIVE pr_opened "" "PR opened: $PR_URL"
  else
    LIVE pr_opened failed "no PR could be opened: ${PR_CREATE_ERR:-gh pr create produced no url}"
  fi
fi
# <<< live emit pr
# >>> prepush red comment (BH-11803)
# The head went out red at the pre-push round bound (PPG_RED_PUSHED, set by the
# `prepush gate` span when prepush.at_bound is push): one PR comment names each
# red check. A failed write is one pipeline.log line, never fatal: the PR body
# section names the checks too.
if [ -n "${PPG_RED_PUSHED:-}" ] && [ -n "${PR_URL:-}" ]; then
  _ppc_head=$(git rev-parse HEAD 2>/dev/null) || _ppc_head=unknown
  if command -v pprd_comment >/dev/null 2>&1 \
     && prr_write "$PRR_SLUG" "$PRR_NUM" comment - gh pr comment "$PR_URL" --body "$(pprd_comment "$PPG_RED_PUSHED" "${PPG_RED_ROUNDS:-1}" "$_ppc_head")" >/dev/null 2>>"$BUILD/gh-stderr.log"; then   # gh-guard-allow: a write, not a decision read
    echo "$(STAMP) [$PROJECT/$KEY] PREPUSH-RED comment posted on $PR_URL red=[$PPG_RED_PUSHED]" >> "$BUILD/pipeline.log"
  else
    echo "$(STAMP) [$PROJECT/$KEY] PREPUSH-RED comment not posted on $PR_URL red=[$PPG_RED_PUSHED] (see gh-stderr.log)" >> "$BUILD/pipeline.log"
  fi
fi
# <<< prepush red comment (BH-11803)
# <<< pr open

# --- Phase 7: the PR is an ARTIFACT of this claim -----------------------------
# Recorded the moment the URL exists — before QA, before the tier settles — so a
# build that dies after this point still leaves the ledger able to answer WHICH
# job made this PR. That lookup is the whole basis of bin/merge-sweep.sh reading
# a verdict rather than scraping one. Fail-open: no claim, no worker or no
# client means no artifact and nothing about this build changes.
if [ -n "$PR_URL" ] && [ -n "${JOB_ID:-}" ] && command -v job_artifact_put >/dev/null 2>&1; then
  job_artifact_put pr_url "$PR_URL" \
    "$(jq -nc --arg b "$(basename "$BUILD")" --arg br "$BRANCH" '{record:$b,branch:$br}' 2>/dev/null)" \
    >/dev/null 2>&1 || true
fi

# --- Preview QA (2026-07-27): drive the Vercel preview deployment before any merge.
# UI-touching diffs only; fail-open on infra (no preview / protected URL -> skipped).
# A QA FAIL gets one fix round; still failing -> demote to tier 2, which means
# the build session may not merge it — the hub's sweep and conductor still do.
T_QA=$(STAGE_START)
QA_UI=0   # 1 = a UI file changed and preview QA ran or was tried (BH-11926)
SLUG=$(git remote get-url origin | sed -E 's#(git@github.com:|https://github.com/)##; s#\.git$##')
# BH-7970: the QA prompt text lives in prompts/stages/qa.md; its slots are
# ${BRANCH}, ${SP_PREVIEW_URL} and ${BUILD}. Same signature, same bytes.
. "$HARNESS/bin/lib/stage-prompt.sh" 2>/dev/null || sp_render() { echo "stage-prompt: bin/lib/stage-prompt.sh not loaded" >&2; return 1; }
# BH-10112: the client's look points with their stills, then the video frames
# to open (BH-8845). Empty with no $BUILD/video-context.json (same bytes).
SP_QA_VIDEO=$({ command -v vpp_render >/dev/null 2>&1 || . "$HARNESS/bin/lib/video-points-prompt.sh" 2>/dev/null; } && vpp_render qa "$BUILD/video-context.json" "$BUILD/plan.md")
QA_PROMPT_FOR() { local SP_PREVIEW_URL=$1; sp_render qa; }
# >>> preview-qa mode (BH-3438): catalog/preview-qa.conf names the projects whose
# previews cannot sign anyone in. Their QA drives signed out instead of spending
# the session on a sign-in that fails and ends screens=0. The text goes AFTER
# QA_PROMPT_FOR's own, which it overrides where they disagree; a missing lib
# reads `auth`, the prompt as before. The tier-1 gate in result.sh keys the
# demotion on the same registry, never on what the QA session writes.
. "$HARNESS/bin/lib/preview-qa-mode.sh" 2>/dev/null || preview_qa_mode() { echo auth; }
# shellcheck source=bin/lib/spec-trace.sh
[ -r "$HARNESS/bin/lib/spec-trace.sh" ] && . "$HARNESS/bin/lib/spec-trace.sh" 2>/dev/null
QA_PROMPT_MODE() {
  QA_PROMPT_FOR "$1"
  # BH-6485: a ticket with `Reference:` lines gets the light/dark x 1440/390
  # reference shots asked for by name. No such lines: nothing is printed.
  command -v st_qa_note >/dev/null 2>&1 && [ -n "$(st_parse reference "$BUILD/ticket-meta.json" 2>/dev/null)" ] \
    && printf ' %s' "$(st_qa_note "$BUILD/ticket-meta.json")"
  [ "$(preview_qa_mode "$PROJECT")" = signed-out ] || return 0
  printf ' %s' "SIGNED-OUT PREVIEW: this project's previews have no sign-in (no Clerk key on the Vercel preview). Do NOT attempt a Clerk sign-in even if QA_* env vars are set. Drive / and every \"## QA screens\" route signed out. A route that lands on /sign-in is recorded 'not covered (auth-walled on preview)': not a defect and not a counted screen. Count only screens that rendered signed out. Write a line \"QA AUTH: signed-out\" above the MAP ENTRIES line."
}
# <<< preview-qa mode
if [ -n "$PR_URL" ] && grep -qiE '\.(tsx|jsx|css)$|(^|/)app/|(^|/)components/|(^|/)pages/' <<<"$(git diff --name-only "$BASE"...HEAD)"; then
  SHA=$(git rev-parse HEAD); QA_UI=1
  # wait-preview.sh's stderr goes to its own file first, so the reason a skip
  # skipped can ride onto qa.md and the PR; pipeline.log still gets every line.
  PREVIEW_URL=$("$HARNESS/bin/wait-preview.sh" "$SLUG" "$SHA" 600 2>"$BUILD/wait-preview.err"); WP_RC=$?
  cat "$BUILD/wait-preview.err" >> "$BUILD/pipeline.log" 2>/dev/null
  if [ "$WP_RC" = 0 ]; then
    echo "$(STAMP) [$PROJECT/$KEY] PREVIEW QA ($QA_MODEL) $PREVIEW_URL" >> "$BUILD/pipeline.log"
    # >>> qa template check (BH-7970): no prompts/stages/qa.md means no QA
    # session at all, never an empty prompt. The PR is already open, so the
    # build does not end: QA records a FAIL with zero coverage and the PR drops
    # to tier 2, the same as a QA that failed.
    QA_TEMPLATE_MISSING=""
    if ! sp_render qa SP_QA_CHECK 2>>"$BUILD/pipeline.log"; then
      QA_TEMPLATE_MISSING=1
      echo "$(STAMP) [$PROJECT/$KEY] BUILD_REFUSED prompt template missing (qa): no QA session, QA: FAIL, tier 2" >> "$BUILD/pipeline.log"
      echo "$(STAMP) [$PROJECT/$KEY] BUILD_REFUSED prompt template missing (qa): no prompts/stages/qa.md on $(hostname); preview QA did not run and the PR is tier 2" >> "$ALERTS"
      printf '%s\n' "BUILD_REFUSED prompt template missing (qa): no QA session ran." "MAP ENTRIES: none" "QA COVERAGE: screens=0 flows=0 shots=0" "QA: FAIL" > "$BUILD/qa.md"
      TIER=2
    fi
    # <<< qa template check
    [ -n "$QA_TEMPLATE_MISSING" ] || BB qa "$TIER"
    [ -n "$QA_TEMPLATE_MISSING" ] || CC qa "$QA_MODEL" 1800 "$BUILD/qa-run.txt" "$(QA_PROMPT_MODE "$PREVIEW_URL")"
    if [ -z "$QA_TEMPLATE_MISSING" ] && ! tail -1 "$BUILD/qa.md" 2>/dev/null | grep -q 'QA: PASS'; then
      echo "$(STAMP) [$PROJECT/$KEY] QA FAIL -> fix round" >> "$BUILD/pipeline.log"
      # BH-10204: bin/verify-repair.sh --build reads the repair's base here.
      git rev-parse HEAD > "$BUILD/repair-base.sha" 2>/dev/null || rm -f "$BUILD/repair-base.sha"
      CC fix "$FIX_MODEL" 4800 "$BUILD/qa-fix-run.txt" "Address every defect in $BUILD/qa.md (browser QA of the preview deployment) on branch $BRANCH (plan: $BUILD/plan.md). Keep tests green; ${RT_FIX_VERIFY_LINE:-'npm run build' must pass.} Commit your work. Do NOT push: the harness pushes $BRANCH after this session, through its hold check."
      GH_LIVE
      QF_AT=$(prr_now); QF_LEASE=$(git rev-parse -q --verify "refs/remotes/origin/$BRANCH" 2>/dev/null) || QF_LEASE=new
      { RB_PUSH qa-fix 2>/dev/null && track_pushed && prr_note_push "$PRR_SLUG" "$PRR_NUM" "$QF_AT" "$PWD" "$BRANCH" "$QF_LEASE"; } || true
      SHA=$(git rev-parse HEAD)
      PREVIEW_URL=$("$HARNESS/bin/wait-preview.sh" "$SLUG" "$SHA" 600 2>"$BUILD/wait-preview.err"); WP_RC=$?
      cat "$BUILD/wait-preview.err" >> "$BUILD/pipeline.log" 2>/dev/null
      if [ "$WP_RC" = 0 ]; then
        CC qa "$QA_MODEL" 1800 "$BUILD/qa2-run.txt" "$(QA_PROMPT_MODE "$PREVIEW_URL") Re-QA after fixes; append to $BUILD/qa.md."
      fi
      tail -1 "$BUILD/qa.md" 2>/dev/null | grep -q 'QA: PASS' || { TIER=2; echo "QA still failing after fix round — demoted to tier 2." >> "$BUILD/qa.md"; }
    fi
    # >>> reference shots (BH-6485)
    # The shots preview QA saved under qa-shots/ref/ go to a side branch, and
    # $BUILD/reference-shots.md (the PR body's "## Reference screenshots") is
    # written from what was pushed. Only for a ticket with `Reference:` lines;
    # it never moves the PR head and never ends the build.
    if command -v st_parse >/dev/null 2>&1 && [ -n "$(st_parse reference "$BUILD/ticket-meta.json" 2>/dev/null)" ]; then
      "$HARNESS/bin/reference-shots.sh" publish "$BUILD" . "${PCF_SLUG:-$SLUG}" "$KEY" "$(git merge-base "$BASE" HEAD 2>/dev/null || git rev-parse "$BASE" 2>/dev/null)" >/dev/null 2>&1 || true
    fi
    # <<< reference shots (BH-6485)
    prr_write "$PRR_SLUG" "$PRR_NUM" comment - gh pr comment "$PR_URL" --body "$(printf 'Preview QA (%s):\n%s' "$QA_MODEL" "$(tail -c 900 "$BUILD/qa.md" 2>/dev/null)")" 2>>"$BUILD/gh-stderr.log" || true   # gh-guard-allow: a write, not a decision read
  else
# >>> preview-qa skip reason (BH-3438): the fail-open line names why, from the
# last non-empty line wait-preview.sh wrote to stderr. The prefix is unchanged.
    WP_WHY=$(grep -v '^[[:space:]]*$' "$BUILD/wait-preview.err" 2>/dev/null | tail -1)
    echo "preview unavailable — QA skipped (fail-open): ${WP_WHY:-no reason given}" > "$BUILD/qa.md"
# <<< preview-qa skip reason
  fi
fi
# The preview QA result as a row bound to the sha it drove (BH-11926): evidence of
# the merge record's preview-qa gate. It never ends or changes the build.
if [ -n "$PR_URL" ]; then
  [ "$QA_UI" = 1 ] || SHA=$(git rev-parse HEAD)
  { command -v mr_qa_record >/dev/null 2>&1 || . "$HARNESS/bin/lib/merge-record.sh"; } 2>/dev/null \
    && mr_qa_record "${SLUG:-${PRR_SLUG:-}}" "$SHA" "$QA_UI" "${WP_RC:-}" "$BUILD/qa.md" || true
fi
STAGE_END qa "$T_QA"
} # end rb_pr
