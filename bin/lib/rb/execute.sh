# bin/lib/rb/execute.sh — the execute stage: the EXECUTE checkpoint and its result, PUSH_BRANCH, the mechanical gates, semgrep, and the mined checks.
# Each body is the VERBATIM text of its former slice of bin/run-build.sh. Since the
# BH-572 cut the driver runs it as a bare `rb_<name>` call, in pipeline order.
# Both slices end exactly on the anchor #478 named, byte-verbatim.
# Entry functions, pipeline order: rb_execute rb_execute_gates
# Reads: _ ALERTS BASE BRANCH BUILD CHECKS_NOTE CHECKS_RC CHECKS_RUNNER CKPT_RESUME_NOTE
#   CKPT_START_POINT CKPT_WIP_N EXECUTE_MODEL EXECUTE_TIMEOUT_SECS GATES_NOTE GH_AUTH_SLUG
#   HARNESS INTENT_ENFORCE INTENT_GATE_ENFORCE INTENT_OUT INTENT_RC KEY KIND_EXEC_NOTE
#   KIND_G KIND_G_REPRO PROJECT REPRO_OUT REPRO_RC REROUTE_EXEC_NOTE SCOPE_BASE SCOPE_OUT
#   SCOPE_RC T_CHECKS T_GATE T_GATES T_SEMGREP TAMPER_OUT TAMPER_RC TEST_HOME_PRS_FILE TH_A
#   TH_AGE TH_BR TH_C TH_CACHE TH_CAND TH_FILES TH_FIND TH_LKEY TH_MB TH_MSG TH_NUM
#   TH_NUMSTAT TH_P TH_PRS TH_TSV TH_TTL TH_VERDICT
# Writes: CHECKS_NOTE CHECKS_RC CHECKS_RUNNER CKPT_RESUME_NOTE CKPT_WIP_N GATES_NOTE INTENT_OUT
#   KIND_G KIND_G_REPRO REPRO_OUT SCOPE_BASE SCOPE_OUT T_CHECKS T_GATE T_GATES T_SEMGREP
#   TAMPER_OUT TH_AGE TH_CACHE TH_CAND TH_FIND TH_LKEY TH_MB TH_PRS TH_TTL TH_VERDICT
# shellcheck shell=bash

rb_execute() {
# >>> live emit execute
# The long one. Everything above this line takes a couple of minutes; the stage
# below it is where an hour goes, so the console needs to say it started and on
# which model.
type LIVE >/dev/null 2>&1 && LIVE execute started "execute started on ${EXECUTE_MODEL:-the stage model}"
# <<< live emit execute

# Boundary 1 of 3: nothing has been edited yet, so standing down here costs the
# plan session and nothing else.
YIELD_CHECK plan
HOLD_STAGE_CHECK plan

# Checkpoint: a resumed branch already carrying a diff skips EXECUTE (a fresh
# branch is always empty here, so the normal path is unchanged).
#
# A LANE CHECKPOINT IS NOT WORK (2026-09-15). Since bin/lane-checkpoint.sh
# commits mid-stage, "the branch carries a diff" no longer implies "the execute
# stage finished" — a lane that died at minute 12 leaves exactly that shape. Skip
# EXECUTE only when a NON-wip commit exists; otherwise the resume below runs the
# stage again, and tells the session what is already on the branch.
#
# A PLAN WRITTEN AGAIN ON THAT BRANCH IS NOT A CHECKPOINT (BH-9672). The plan
# thread gate refused the plan the branch commits were built under, and the
# replan on branch block in rb_plan wrote $BUILD/replan-on-branch with a new
# plan that saw the comment. EXECUTE runs under that plan (keep, revert,
# finish), so no diff ships unless an execute session ran under a plan that
# cites the comment. The marker becomes .done after a good execute result.
# BH-9778: the hub forwarded a soft-capped round with no new work; the brief's first line names the tree (bin/lib/pool-cap-forward.sh).
command -v pcf_handover_due >/dev/null 2>&1 || . "$HARNESS/bin/lib/pool-cap-forward.sh" 2>/dev/null || pcf_handover_due() { return 1; }
if pcf_handover_due "${RB_CAP_BRIEF_FILE:-}"; then
  echo "$(STAMP) [$PROJECT/$KEY] EXECUTE checkpoint hit — branch already carries commits" >> "$BUILD/pipeline.log"
else
# BH-8883: a split execute that stopped half way leaves step commits, which are
# not wip. es_resume_pending (bin/lib/execute-steps.sh) says so, and the stage
# runs again from the next session. A box without the lib skips as before.
# The condition stays ONE line: tests/plan-stale-replan.bh-9672-test.sh P5
# evals that line.
command -v es_resume_pending >/dev/null 2>&1 || . "$HARNESS/bin/lib/execute-steps.sh" 2>/dev/null || true
if [ -z "${CKPT_START_POINT:-}" ] && ! git diff --quiet "$BASE"...HEAD 2>/dev/null && [ "$(CKPT_NONWIP_COUNT)" -gt 0 ] && [ ! -e "$BUILD/replan-on-branch" ] && ! { command -v es_resume_pending >/dev/null 2>&1 && es_resume_pending; }; then
  echo "$(STAMP) [$PROJECT/$KEY] EXECUTE checkpoint hit — branch already carries commits" >> "$BUILD/pipeline.log"
else
CKPT_WIP_N=$(CKPT_WIP_COUNT)
if [ "$CKPT_WIP_N" -gt 0 ]; then
  CKPT_RESUME_NOTE="RESUME FROM CHECKPOINT — DO NOT START OVER. Branch $BRANCH already carries $CKPT_WIP_N 'wip: checkpoint' commit(s) written by an earlier session of this same ticket that died before it could finish (max-turns, timeout, or a reaped machine). That work is real and it is yours. BEFORE YOU EDIT ANYTHING: run \`git log --oneline $BASE..HEAD\` and \`git diff $BASE...HEAD\` and read what is already done, then continue from there — re-implementing it wastes the whole session and usually conflicts with itself. The checkpoint commits are squashed away automatically before the PR, so leave them alone and just commit your own work on top. "
  echo "$(STAMP) [$PROJECT/$KEY] CHECKPOINT resume: EXECUTE told to continue from $CKPT_WIP_N wip commit(s) on $BRANCH" >> "$BUILD/pipeline.log"
  # BH-9065: the machine before this one stopped at its soft cap and wrote a
  # brief (bin/lib/pool-stage.sh); the pool carried it here on the job, already
  # cut to POOL_CAP_BRIEF_BYTES by the hub.
  if [ -s "${RB_CAP_BRIEF_FILE:-}" ]; then
    cp -f "$RB_CAP_BRIEF_FILE" "$BUILD/cap-brief.md" 2>/dev/null
    CKPT_RESUME_NOTE+="The earlier machine stopped at its soft cap, not on an error. Its brief: $(tr '\n' ' ' < "$RB_CAP_BRIEF_FILE") "
  fi
fi
# BH-9672: the branch carries work planned before a comment the new plan applies.
if [ -e "$BUILD/replan-on-branch" ]; then
  command -v psr_exec_note >/dev/null 2>&1 || { [ -r "$HARNESS/bin/lib/plan-stale-replan.sh" ] && . "$HARNESS/bin/lib/plan-stale-replan.sh" 2>/dev/null; }
  if command -v psr_exec_note >/dev/null 2>&1; then
    CKPT_RESUME_NOTE+=$(psr_exec_note "$BUILD/plan.md" "$BUILD/replan-on-branch")
  else
    CKPT_RESUME_NOTE+="THE PLAN WAS WRITTEN AGAIN ON A BRANCH THAT ALREADY CARRIES WORK. Read git log $BASE..HEAD, keep only what the plan at $BUILD/plan.md asks for, undo the rest, then finish the plan. "
  fi
  echo "$(STAMP) [$PROJECT/$KEY] replan-on-branch: EXECUTE runs under the new plan on $BRANCH ($(( $(wc -l < "$BUILD/replan-on-branch") - 1 )) commit(s) on the branch)" >> "$BUILD/pipeline.log"
fi
echo "$(STAMP) [$PROJECT/$KEY] EXECUTE ($EXECUTE_MODEL)" >> "$BUILD/pipeline.log"
BB executing
# BH-9021: the branch head at the start of this attempt (a resumed build: the
# adopted checkpoint tip). The EXECUTE_EMPTY RESULT lines below carry it with
# the head origin holds at the end, and the pool's cap (ee_stop_check) does
# not count an attempt whose checkpoints moved the branch.
EE_HEAD_START=$(git rev-parse -q --verify HEAD 2>/dev/null || echo -)
CKPT_START
# BH-7970: sp_render (bin/lib/stage-prompt.sh). A box without the lib refuses the stage below; it never sends an empty prompt.
. "$HARNESS/bin/lib/stage-prompt.sh" 2>/dev/null || sp_render() { echo "stage-prompt: bin/lib/stage-prompt.sh not loaded" >&2; return 1; }
# BH-10696: rbf_apply points the prompt at the build rules its files need. No lib: the full file.
command -v rbf_apply >/dev/null 2>&1 || . "$HARNESS/bin/lib/rules-by-files.sh" 2>/dev/null || true
# BH-9123 (BH-9064 C1): the execute checkpoint brief and resume (bin/lib/execute-checkpoint-brief.sh).
# A box without the lib runs the execute stage as before.
command -v ecb_write >/dev/null 2>&1 || . "$HARNESS/bin/lib/execute-checkpoint-brief.sh" 2>/dev/null || true
# Its knobs and the ledger's attempt cap are settings rows (lib.execute-checkpoint-brief.*,
# lib.agent-call-ledger.*), applied here as bin/agent-call.sh applies them. Fail-open.
if [ "${LANE_GATE_DISABLE:-0}" != 1 ]; then
  command -v lib_env_apply >/dev/null 2>&1 || . "$HARNESS/bin/lib/lane-gate.sh" 2>/dev/null || true
  command -v lib_env_apply >/dev/null 2>&1 && { lib_env_apply agent-call-ledger; lib_env_apply execute-checkpoint-brief; lib_env_apply rb-execute; } || true
fi
# BH-9288: every process of this execute session carries HARNESS_EXEC_TAG
# (bin/agent-call.sh puts it on the claude line only), so the reap after each
# execute call ends exactly this build's leftovers. One tag per build: the
# relaunch calls below share it. EXEC_PROC_DIR is where bin/exec-proc-hook.sh
# writes oom-procs.txt; the snapshot is removed before each execute call, so
# the one ee_on_empty reads belongs to the last call.
export EXEC_PROC_TAG="${KEY:-key}-$$-$(date -u +%s)" EXEC_PROC_DIR="$BUILD"
command -v ep_reap >/dev/null 2>&1 || . "$HARNESS/bin/lib/exec-procs.sh" 2>/dev/null || true
rm -f "$BUILD/oom-procs.txt"
# >>> execute prompt (tests/run-build-test-home.bh-580-test.sh drives this block)
# BH-7970: the prompt text lives in prompts/stages/execute.md.
# BH-10112: the client's video points the plan maps to a task, with stills and
# transcript lines. Empty with no $BUILD/video-context.json (same bytes).
SP_EXEC_VIDEO=$({ command -v vpp_render >/dev/null 2>&1 || . "$HARNESS/bin/lib/video-points-prompt.sh" 2>/dev/null; } && vpp_render execute "$BUILD/video-context.json" "$BUILD/plan.md")
sp_render execute SP_PROMPT_EXECUTE || {
  echo "$(STAMP) [$PROJECT/$KEY] BUILD_REFUSED prompt template missing (execute): no prompts/stages/execute.md on $(hostname) — no execute session spent" >> "$BUILD/pipeline.log"
  RESULT "BUILD_REFUSED prompt template missing (execute)"
  exit 3
}
# BH-9123: a NEW build of work an earlier build left checkpointed (the ledger
# row of this build fp carries a checkpoint) starts from the brief, never from
# a fresh execute of the plan. No ledger or no checkpoint: the prompt above.
ECB_START_CHECKPOINT=""
# BH-11155: the execute ledger key is the TICKET and its plan, not the build fp
# (which holds the origin/main sha and is empty when the thread signal is
# missing). A rebuild of the same plan meets the same row: the attempt cap and
# the checkpoint of the build before it. No plan.md: empty, the build fp path.
EXEC_CALL_FP=""; EXEC_GUARD_FP=""
if [ -s "$BUILD/plan.md" ] && [ -n "${KEY:-}" ]; then
  EXEC_CALL_FP="$KEY:x$(sha256sum < "$BUILD/plan.md" | cut -c1-16)"
  echo "$(STAMP) [$PROJECT/$KEY] EXECUTE ledger key $EXEC_CALL_FP (ticket + plan hash)" >> "$BUILD/pipeline.log"
  # BH-11583: on a RESUMED branch (it already carries commits over $BASE) the
  # call guard COUNTS the execute run on a key that also names the tree the
  # round starts from (bin/lib/call-guard.sh call_guard_count_fp). A round
  # that starts from a new tree is new work, so a build that moves forward is
  # not refused as a repeat of the same plan. A round that starts from the
  # SAME tree as a round before it meets the same count, so a loop with no
  # change still stops at the guard's ceiling. The ledger row and its
  # checkpoint stay on EXEC_CALL_FP (BH-11155). A fresh branch: no guard key,
  # the count is on EXEC_CALL_FP as before.
  # The base is origin/$BASE when that ref exists (the same choice as
  # SCOPE_BASE below): a local $BASE behind origin must not make a fresh
  # branch look resumed.
  # Bound for a loop that changes the tree each round (for example a wip
  # commit with one churned file): the guard does not refuse it, because each
  # round starts from a new tree. The ledger attempt cap and the BH-11583
  # no-milestone park stop that loop.
  EXEC_GUARD_BASE="${BASE:-}"
  git rev-parse -q --verify "origin/${BASE:-}" >/dev/null 2>&1 && EXEC_GUARD_BASE="origin/$BASE"
  if [ "$(git rev-list --count "$EXEC_GUARD_BASE..HEAD" 2>/dev/null || echo 0)" -gt 0 ] 2>/dev/null; then
    EXEC_FP_TREE=$(git rev-parse --short=12 'HEAD^{tree}' 2>/dev/null) || EXEC_FP_TREE=""
    if [ -n "$EXEC_FP_TREE" ]; then
      EXEC_GUARD_FP="$EXEC_CALL_FP:t$EXEC_FP_TREE"
      echo "$(STAMP) [$PROJECT/$KEY] EXECUTE call guard key $EXEC_GUARD_FP (resumed branch: + start tree)" >> "$BUILD/pipeline.log"
    fi
  fi
fi
if command -v ecb_start_prompt >/dev/null 2>&1 && ecb_start_prompt SP_PROMPT_EXECUTE; then
  echo "$(STAMP) [$PROJECT/$KEY] EXECUTE resume: the ledger row carries checkpoint ${ECB_START_CHECKPOINT:-?} — the session starts from checkpoint-brief.md, not from the plan" >> "$BUILD/pipeline.log"
fi
command -v rbf_apply >/dev/null 2>&1 && rbf_apply execute SP_PROMPT_EXECUTE "$BUILD/planned-files.txt" || true
# BH-8883: a plan over the step or size knob runs as per-step sessions, one
# step commit each (bin/lib/execute-steps.sh). es_want_split makes no call; on
# "whole" the one call below runs as before. es_run returns the rc of the last
# step that ran and leaves that step's outfile as execute-run.txt. A
# checkpoint-brief start and a replan on branch own their prompts: whole.
# `CC execute` stays at column 0 (tests/shared-files.bh-10004-test.sh S2).
command -v es_want_split >/dev/null 2>&1 || . "$HARNESS/bin/lib/execute-steps.sh" 2>/dev/null || true
if [ -z "${ECB_START_CHECKPOINT:-}" ] && [ ! -e "$BUILD/replan-on-branch" ] \
   && command -v es_want_split >/dev/null 2>&1 && es_want_split "$BUILD/plan.md"; then
  es_run "$BUILD/plan.md" "$EXECUTE_MODEL" "${EXECUTE_TIMEOUT_SECS:-7200}" "$SP_PROMPT_EXECUTE"
else
CC execute "$EXECUTE_MODEL" "${EXECUTE_TIMEOUT_SECS:-7200}" "$BUILD/execute-run.txt" "$SP_PROMPT_EXECUTE"
fi
# <<< execute prompt
# >>> execute result (tests/run-build-checkpoint-test.sh drives this block)
EX_RC=$?   # BH-9123: the rc of `CC execute` (or es_run) above. Keep this the first line.
# BH-8883: a whole first call that ended rc 0 (a checkpoint-brief start, a
# replan on branch) on a branch with an open split finished it; its N/N line,
# before CKPT_STOP saves the branch, keeps a re-entry from paying again.
if [ "$EX_RC" = 0 ] && command -v es_relaunch_done >/dev/null 2>&1; then es_relaunch_done "the whole session" || true; fi
CKPT_STOP
# BH-9288: the session is over. Kill the process group of every process it left
# alive (a backgrounded test suite, a typecheck, their workers). Never fatal;
# EX_RC is not touched.
command -v ep_reap >/dev/null 2>&1 && ep_reap "${EXEC_PROC_TAG:-}" 2>>"$BUILD/pipeline.log" || true
# A TIMEOUT OR A KILL IS A CHECKPOINT, NOT AN END (BH-9123, slice C1 of BH-9064). On rc 124 (the
# stage timeout), rc 143 (a SIGTERM) or a context kill ($OUT.ctxkill), the
# work so far is the pushed wip commit (CKPT_STOP above). The brief
# (checkpoint-brief.md) names the last commit and the open acceptance items,
# and the next execute call continues from it with --resume when the session
# file is on this box (A6) and the call did not end on a context kill. No relaunch on rc 0, 1, 74 or 75, or on a
# no-progress stop (BH-8868 owns it). At most AGENT_LEDGER_MAX_ATTEMPTS (3)
# execute calls per build. At that cap, or when the ledger refuses the call as
# terminal (failed at its cap, or parked), the ledger row is parked and the
# RESULT is EXECUTE_EMPTY parked (A7: the first word every reader routes).
# K3 (the call guard) runs before the ledger, so its execute ceiling can refuse
# the next call first ("call-guard repeat execute paid=N/M"). Inside a
# checkpoint chain (a relaunch in this build, or a build that started from a
# ledger checkpoint) that refusal parks too. Outside a chain it stays the
# BH-2305 deferral below.
# Without bin/lib/execute-checkpoint-brief.sh nothing here runs.
EX_CALLS=1
EX_MAX=$(_n=${AGENT_LEDGER_MAX_ATTEMPTS:-}; case "$_n" in ''|*[!0-9]*|0) echo 3 ;; *) echo "$((10#$_n))" ;; esac)
while command -v ecb_write >/dev/null 2>&1; do
  EX_L1=$(head -1 "$BUILD/execute-run.txt" 2>/dev/null | head -c 400)
  EX_PARK=""
  case "$EX_L1" in
    "AGENT_CALL_REFUSED call-guard repeat ledger-failed "*|"AGENT_CALL_REFUSED call-guard repeat ledger-parked "*)
      EX_PARK="the ledger refused the call as terminal: ${EX_L1#AGENT_CALL_REFUSED }" ;;
    "AGENT_CALL_REFUSED call-guard repeat execute paid="*)
      { [ "$EX_CALLS" -gt 1 ] || [ -n "${ECB_START_CHECKPOINT:-}" ]; } \
        && EX_PARK="K3 refused the call in a checkpoint chain: ${EX_L1#AGENT_CALL_REFUSED }" ;;
  esac
  if [ -z "$EX_PARK" ]; then
    [ -f "$BUILD/execute-run.txt.noprogress" ] && break
    case "$EX_RC" in
      124|143) ;;
      0|1|74|75) break ;;
      *) [ -f "$BUILD/execute-run.txt.ctxkill" ] || break ;;
    esac
    [ "$EX_CALLS" -ge "$EX_MAX" ] && EX_PARK="$EX_CALLS execute calls ended rc $EX_RC (cap AGENT_LEDGER_MAX_ATTEMPTS=$EX_MAX)"
  fi
  EX_CK=$(ecb_checkpoint_text "$BUILD" "$BRANCH")
  if [ -n "$EX_PARK" ]; then
    EX_ATT=$EX_CALLS; EX_FP=${EXEC_CALL_FP:-${BUILD_CALL_FP:--}}
    for EX_F in $EX_L1; do
      case "$EX_F" in
        attempts=[0-9]*) EX_ATT=${EX_F#attempts=} ;;
        paid=[0-9]*) EX_ATT=${EX_F#paid=}; EX_ATT=${EX_ATT%%/*} ;;
        fp=?*) EX_FP=${EX_F#fp=} ;;
      esac
    done
    [ -n "${EXEC_CALL_FP:-${BUILD_CALL_FP:-}}" ] && ecb_park "$PROJECT" "${EXEC_CALL_FP:-$BUILD_CALL_FP}" "$EX_CK"
    echo "$(STAMP) [$PROJECT/$KEY] EXECUTE parked: $EX_PARK — checkpoint $EX_CK" >> "$BUILD/pipeline.log"
    RESULT "EXECUTE_EMPTY parked: attempts=$EX_ATT fp=$EX_FP checkpoint=${EX_CK%% *}"
    exit 3
  fi
  ecb_write "$BUILD" "$BRANCH" "$BASE" || break
  [ -n "${EXEC_CALL_FP:-${BUILD_CALL_FP:-}}" ] && ecb_record "$PROJECT" "${EXEC_CALL_FP:-$BUILD_CALL_FP}" "$EX_CK"
  ecb_render_resume SP_PROMPT_RESUME "$BUILD" || {
    echo "$(STAMP) [$PROJECT/$KEY] EXECUTE resume: no execute-resume prompt on $(hostname) — no relaunch" >> "$BUILD/pipeline.log"
    break; }
  command -v rbf_apply >/dev/null 2>&1 && rbf_apply execute-resume SP_PROMPT_RESUME "$BUILD/planned-files.txt" || true
  EX_SID=$(ecb_resume_sid "$BUILD") || EX_SID=""
  # A context kill never resumes its session: the resumed transcript already
  # carries the context that was killed, so the meter kills the first poll of
  # the new call and that call buys the same context again. The brief goes to
  # a fresh session.
  [ -f "$BUILD/execute-run.txt.ctxkill" ] && EX_SID=""
  # The kill marker belongs to the call that ended; the next call starts clean.
  [ -f "$BUILD/execute-run.txt.ctxkill" ] && mv -f "$BUILD/execute-run.txt.ctxkill" "$BUILD/execute-run.txt.ctxkill.$EX_CALLS" 2>/dev/null
  echo "$(STAMP) [$PROJECT/$KEY] EXECUTE resume $((EX_CALLS + 1))/$EX_MAX: call $EX_CALLS ended rc $EX_RC$([ -f "$BUILD/execute-run.txt.idle" ] && echo " on a session idle stop ($(head -1 "$BUILD/execute-run.txt.idle" | head -c 160))") — continue from checkpoint $EX_CK${EX_SID:+ with --resume $EX_SID}" >> "$BUILD/pipeline.log"
  CKPT_START
  EX_RC=0
  rm -f "$BUILD/oom-procs.txt"
  LADDER_RESUME_SID="$EX_SID" CC execute "$EXECUTE_MODEL" "${EXECUTE_TIMEOUT_SECS:-7200}" "$BUILD/execute-run.txt" "$SP_PROMPT_RESUME" || EX_RC=$?
  # BH-8883: a whole relaunch that ended rc 0 finished a split es_run stopped;
  # its N/N line, before CKPT_STOP saves the branch, keeps a re-entry from
  # paying for the remaining step sessions (bin/lib/execute-steps.sh).
  if [ "$EX_RC" = 0 ] && command -v es_relaunch_done >/dev/null 2>&1; then es_relaunch_done || true; fi
  CKPT_STOP
  command -v ep_reap >/dev/null 2>&1 && ep_reap "${EXEC_PROC_TAG:-}" 2>>"$BUILD/pipeline.log" || true
  EX_CALLS=$((EX_CALLS + 1))
done
unset EXEC_PROC_TAG EXEC_PROC_DIR
# A CALL-GUARD REFUSAL IS NOT AN EMPTY SESSION (BH-2305). With execute guarded
# by default, bin/agent-call.sh can refuse this call before any session runs
# (rc 74, its marker on line 1 of the outfile). "no changes produced" would be
# false: nothing was called and nothing was billed. It is a deferral, like the
# plan stage's empty-output verdict; the next build of the key is a new build
# dir with a new prompt, so a new fingerprint.
CG_LINE=$(head -1 "$BUILD/execute-run.txt" 2>/dev/null)
case "$CG_LINE" in
  "AGENT_CALL_REFUSED call-guard "*)
    CG_LINE=$(head -c 300 <<<"$CG_LINE")
    echo "$(STAMP) [$PROJECT/$KEY] EXECUTE refused by the call-guard before the call: $CG_LINE" >> "$BUILD/pipeline.log"
    RESULT "BUILD_DEFERRED execute refused by the call-guard: $CG_LINE"; exit 3 ;;
esac
# BH-5911: an EXECUTE_EMPTY build keeps its transcript ($BUILD/execute-transcript.md)
# and why the model stopped ($BUILD/stop-reason.txt), both scrubbed, through
# bin/lib/execute-empty.sh. The model's text never goes on the RESULT line, which
# readers match by substring: the line stays the fixed text it always was.
command -v ee_on_empty >/dev/null 2>&1 || . "${HARNESS:-/nonexistent}/bin/lib/execute-empty.sh" 2>/dev/null || true
# BH-11924: a nightly ticket with nothing to change is rechecked on current main
# before any EXECUTE_EMPTY below; green closes it and is not counted as empty.
command -v nr_on_empty >/dev/null 2>&1 || . "${HARNESS:-/nonexistent}/bin/lib/nightly-recheck.sh" 2>/dev/null || true
# BH-9021: the head ORIGIN holds after CKPT_STOP's last checkpoint push.
# bin/lane-checkpoint.sh moves refs/remotes/origin/$BRANCH only when a push
# landed, so an unpushed commit is not progress. Fixed text: two shas, no model text.
EE_HEAD_END=$(git rev-parse -q --verify "refs/remotes/origin/$BRANCH" 2>/dev/null || echo -)
EE_HEADS=" [branch-head start=${EE_HEAD_START:--} end=${EE_HEAD_END:--}]"
EE_NP_PASS=""
# BH-8868: the context meter stopped a session that changed no file
# (bin/lib/execute-no-progress.sh). Same first word EXECUTE_EMPTY, so every
# RESULT reader (the pool's relaunch cap, results ingest, the resolver) routes
# it as before; the detail names the stop.
if [ -f "$BUILD/execute-run.txt.noprogress" ]; then
  NP_KV=""; read -r NP_KV < "$BUILD/execute-run.txt.noprogress" || true
  NP_RULE=""; NP_EL=""; NP_TOT=""; NP_CAP=""
  for NP_F in $NP_KV; do
    case "$NP_F" in rule=*) NP_RULE="${NP_F#*=}" ;; elapsed_s=*) NP_EL="${NP_F#*=}" ;; total=*) NP_TOT="${NP_F#*=}" ;; ceiling=*) NP_CAP="${NP_F#*=}" ;; esac
  done
  echo "$(STAMP) [$PROJECT/$KEY] EXECUTE_NO_PROGRESS: the session changed no file ($NP_KV) — stopped before its context ceiling" >> "$BUILD/pipeline.log"
  # BH-9021: a RESUMED build stopped by rule=time found the work already done
  # (TK-3552 attempt 2: the tree was on the branch, the session only checked
  # it). When the branch carries a tree, that is a normal execute result: the
  # squash below and the gates run, and CI is the gate. Any other rule, a
  # build that did not resume, or an empty diff still ends EXECUTE_EMPTY.
  if [ "$NP_RULE" = time ] && { [ -n "${CKPT_START_POINT:-}" ] || [ "${CKPT_WIP_N:-0}" -gt 0 ] 2>/dev/null; } \
     && ! git diff --quiet "$BASE"...HEAD 2>/dev/null; then
    echo "$(STAMP) [$PROJECT/$KEY] EXECUTE_NO_PROGRESS rule=time on a resumed build whose branch carries the work ($(CKPT_WIP_COUNT) wip, $(CKPT_NONWIP_COUNT) own commit(s)) — ends as a normal execute result; CI is the gate" >> "$BUILD/pipeline.log"
    EE_NP_PASS=1
  else
    STAGE_LANE_DEFER execute "$BUILD/execute-run.txt"
    command -v nr_on_empty >/dev/null 2>&1 && nr_on_empty "$BUILD" && { RESULT "$NR_RESULT"; exit 3; }
    command -v ee_on_empty >/dev/null 2>&1 && ee_on_empty "$BUILD" EXECUTE_NO_PROGRESS
    RESULT "EXECUTE_EMPTY EXECUTE_NO_PROGRESS: ${NP_RULE:-?} after ${NP_EL:-?}s, ${NP_TOT:-?} of ${NP_CAP:-?} context tokens, 0 files changed — transcript in execute-transcript.md$EE_HEADS"
    exit 5
  fi
fi
git diff --quiet "$BASE"...HEAD 2>/dev/null && {
  STAGE_LANE_DEFER execute "$BUILD/execute-run.txt"
  command -v nr_on_empty >/dev/null 2>&1 && nr_on_empty "$BUILD" && { RESULT "$NR_RESULT"; exit 3; }
  command -v ee_on_empty >/dev/null 2>&1 && ee_on_empty "$BUILD"
  RESULT "EXECUTE_EMPTY no changes produced"; exit 5; }
# ...and a branch carrying ONLY checkpoints is EXECUTE_EMPTY too. The session
# died before it committed anything of its own, so there is no finished work to
# review — but unlike the line above, the tree is not gone: it is on origin, and
# the next attempt on this key adopts that branch instead of starting over. Same
# RESULT prefix on purpose (every project prompt already routes EXECUTE_EMPTY to
# one ALERTS line and no board comment); the detail says where the tree is.
# BH-9021: not after the resumed rule=time pass above (EE_NP_PASS); its squash
# writes "<KEY>: work recovered from N lane checkpoint(s)" for an all-wip branch.
if [ "$(CKPT_NONWIP_COUNT)" = 0 ] && [ -z "${EE_NP_PASS:-}" ]; then
  STAGE_LANE_DEFER execute "$BUILD/execute-run.txt"
  command -v nr_on_empty >/dev/null 2>&1 && nr_on_empty "$BUILD" && { RESULT "$NR_RESULT"; exit 3; }
  command -v ee_on_empty >/dev/null 2>&1 && ee_on_empty "$BUILD"
  RESULT "EXECUTE_EMPTY the execute session committed nothing of its own — $(CKPT_WIP_COUNT) lane checkpoint(s) are pushed on $BRANCH and the next build of $KEY resumes from them (or force it with TARGET_BRANCH=$BRANCH)$EE_HEADS"
  exit 5
fi
CKPT_SQUASH_WIP || CKPT_SQUASH_REFUSED execute
# BH-9672: this execute ran under the new plan, so a resume of this dir skips EXECUTE again.
if [ -e "$BUILD/replan-on-branch" ]; then mv -f "$BUILD/replan-on-branch" "$BUILD/replan-on-branch.done"; fi
# <<< execute result
fi  # end EXECUTE checkpoint
fi  # end BH-9778 hand-over

} # end rb_execute

rb_execute_gates() {

# >>> generated no-commit
# --- BUILDS DO NOT COMMIT DECLARED GENERATED FILES (BH-1680) ------------------
# A path the target repo's `## Generated files` table declares is regenerated
# on merge by the conductor, so committing it here only buys a merge conflict.
# bin/lib/generated-table.sh resets those paths to merge-base($BASE, HEAD) as
# one commit. HERE, before the gates, the review and the first push, so every
# one of them — and the head-bound approval — sees the stripped head; at the
# PR stage it would move the head after the APPROVE, which CKPT_SQUASH_WIP
# refuses for the same reason. Rows flagged `committed` are never stripped. A
# repo with no table, a diff touching nothing declared, or a box without the
# lib is untouched. Never fatal. The PR line is built from the COMMITTED tree,
# so it is only there when the strip really landed.
GEN_NC_LIST="$BUILD/generated-not-committed.txt"
# shellcheck disable=SC1091
if . "${HARNESS:-/root/harness}/bin/lib/generated-table.sh" 2>/dev/null \
   && type gen_nocommit_strip >/dev/null 2>&1; then
  GEN_NC_MSG=$(gen_nocommit_strip "$BASE" "$GEN_NC_LIST" "$KEY")
  echo "$(STAMP) [$PROJECT/$KEY] generated no-commit: ${GEN_NC_MSG:-no declared generated file in this diff}" >> "$BUILD/pipeline.log"
  GEN_NC_LINE=$(gen_nocommit_line "$BASE" "$GEN_NC_LIST")
  if [ -n "$GEN_NC_LINE" ]; then
    SPEC_LINE="${SPEC_LINE:+$SPEC_LINE
}$GEN_NC_LINE"
  fi
else
  echo "$(STAMP) [$PROJECT/$KEY] generated no-commit: bin/lib/generated-table.sh not on this box — skipped" >> "$BUILD/pipeline.log"
fi
# <<< generated no-commit

# >>> changelog fragment
# --- A BUILD DOES NOT EDIT THE SHARED CHANGELOG (BH-9096) ----------------------
# An entry the build ADDED to docs/RECENT-CHANGES.md (the path list is the row
# conf.changelog-fragment.paths) moves to its own docs/recent-changes.d/<key>.md
# in one commit, so two builds never edit one hunk and the second merge cannot
# conflict. HERE, before the gates, the review and the first push, for the same
# reason as the generated no-commit block above. A rewrite of older lines, a
# new changelog, or a diff that is only the changelog is left as it is. Never
# fatal. bin/lib/changelog-fragment.sh; switch changelog-fragment-off.
# shellcheck disable=SC1091
if [ -n "${HARNESS:-${H:-}}" ] \
   && . "${HARNESS:-${H:-}}/bin/lib/changelog-fragment.sh" 2>/dev/null \
   && type clf_strip >/dev/null 2>&1; then
  CLF_MSG=$(clf_strip "$BASE" "$KEY" "$BUILD" | paste -sd ';' -)
  echo "$(STAMP) [$PROJECT/$KEY] changelog fragment: ${CLF_MSG:-no changelog entry in this diff}" >> "$BUILD/pipeline.log"
else
  echo "$(STAMP) [$PROJECT/$KEY] changelog fragment: bin/lib/changelog-fragment.sh not on this box — skipped" >> "$BUILD/pipeline.log"
fi
# <<< changelog fragment

# >>> prepr gate
# --- PRE-PR GATE (BH-1706) -----------------------------------------------------
# CI runs `bin/checks-run.sh --tree .` and `bin/test-determinism-lint.sh` on
# every cromford PR, and the build did not: a finding in a test file was a
# red CI round after the PR was already open. Here, after the last execute-stage
# commit and BEFORE the push, the mechanical gates and the review, the build
# runs the same two commands on its own worktree. A finding in a file this
# build changed buys the execute agent ONE fix turn (the fix stage, $FIX_MODEL,
# the fix budget) and a re-scan; still red, the PR opens anyway with a
# "Pre-PR gate: unresolved" section and ` | prepr=red` on RESULT. So the head
# that is reviewed and pushed is the fixed head. A repo that ships neither gate
# is skipped; RB_PREPR_FIX_TURNS=0 is detection only. bin/lib/prepr-gate.sh.
PREPR_NOTE=""; PREPR_SECTION=""
if [ -r "$HARNESS/bin/lib/prepr-gate.sh" ] && . "$HARNESS/bin/lib/prepr-gate.sh"; then
  prepr_gate . "$BASE" "$BUILD"
else
  echo "$(STAMP) [$PROJECT/$KEY] prepr gate: bin/lib/prepr-gate.sh missing on $(hostname) — not run, the PR opens as before" >> "$BUILD/pipeline.log"
fi
# <<< prepr gate

# --- THE TREE SURVIVES THIS MACHINE (2026-09-11) ------------------------------
# A pool build lives on an ephemeral Fly machine that can be reaped, killed or
# lost at any point between here and the PR — and until now the ONLY copy of the
# built tree was that machine's disk: project-5 TK-269 lost a finished build
# that way today. Pushing the branch after every commit-producing stage makes
# origin the second copy, so a lost machine costs a re-review at worst instead
# of the whole build.
#
# NEVER FATAL HERE, deliberately. The authoritative push is still the one before
# PR creation — that one decides whether this build claims a PR and defers when
# it is rejected. These are backups, and a backup that can fail a build is worse
# than no backup. Same reasoning as the E2E smoke push below: pushing a BRANCH
# is not a merge and not a deploy, and no PR is created any earlier.
# PUSH ONCE PER ATTEMPT (BH-8049). On a branch that already has a PR, each push
# starts the PR's CI and cancels the run before it, so bin/lib/push-once.sh
# defers these backup pushes: the commits collect here, and pr-push (or the EXIT
# trap's PO_FLUSH_ON_EXIT, for an attempt that ends before it) sends them once.
PUSH_BRANCH() { # PUSH_BRANCH <after-what>
  declare -F po_defer >/dev/null && po_defer "$1" && return 0
  GH_LIVE
  if RB_PUSH -u "$1" 2>>"$BUILD/pipeline.log"; then
    track_pushed
    echo "$(STAMP) [$PROJECT/$KEY] branch pushed after $1 — the tree is on origin, not only on this machine" >> "$BUILD/pipeline.log"
  else
    echo "$(STAMP) [$PROJECT/$KEY] branch push after $1 did not land — not fatal, the pre-PR push is the authoritative one" >> "$BUILD/pipeline.log"
  fi
  return 0
}
PUSH_BRANCH execute
# Boundary 2 of 3: AFTER the push, never before it. The execute stage's work is
# on origin at this line, so the sentence YIELD_CHECK writes about where the
# tree is can name a sha that another machine can actually fetch.
YIELD_CHECK execute
HOLD_STAGE_CHECK execute

# The diff is IMMUTABLE from this line until the first fix round: the execute
# session is finished, its commits are on origin, and nothing between here and
# the lens block writes to the tree. That is what makes the reorder below legal
# — every stage from here to the review is a reader of one fixed diff.
T_GATES=$(STAGE_START)
# >>> mechanical gates (tests/run-build-gates-test.sh runs this block)
# --- Mechanical gates (2026-08-24, deterministic-before-LLM) -----------------
# Two iron rules that were enforced only by asking the reviewer to notice are now
# COUNTED before an LLM sees the diff: test integrity, and red-before-green.
# Both feed their findings into the review prompt either way — a gate that
# passes silently teaches the reviewer nothing.
#
# VOCABULARY: these reuse REVIEW_BLOCKED with a reason rather than introducing
# TAMPER_BLOCKED/REPRO_BLOCKED. New RESULT first-lines would have to be
# propagated to the sweep SOP verdict list, resume-dead-builds' terminal set,
# and harness-console's BUILDING_STAGES/DEAD_STAGES + DASH_API.md — a four-place
# cross-repo change for a distinction the reason line already carries. Every
# existing consumer treats REVIEW_BLOCKED as terminal, which is exactly right
# for both of these.
GATES_NOTE=""

# A mechanical block stops the build dead: no PR, no reviewer, nothing on the
# ticket. That news has to LEAVE the box. Until now a block only appended to
# logs/ALERTS.log, which is box-local — the sole reader is the hub's 15-minute
# heartbeat scrape, so nothing reached the ticket, the board, or the operator
# channel. TK-71 (2026-09-01) sat blocked saying "Needed from a human" while the
# person who filed it watched a silent thread for hours.
#
# beat.sh is the fleet's escalation path (quarantine -> alert-triage -> the
# resolver), and every other lane that has to hand work on already calls it.
# Only a gate that REACHED ITS VERDICT escalates — a crashed scanner degrades to a warning and
# must never page anyone with a verdict nobody actually reached. Never fails the
# caller: an escalation that cannot send must not also cost the reviewer the
# RESULT and evidence that were about to be written.
escalate_block() { # escalate_block <gate> <detail>
  local gate="$1" detail="$2" akey line payload
  [ -x "$HARNESS/bin/beat.sh" ] || return 0
  akey="review-blocked:$PROJECT:$KEY:$(basename "$BUILD")"
  line="[$PROJECT/$KEY] BUILD BLOCKED by the $gate gate - no PR was opened and no reviewer was asked. $detail bin/blocked-resolver.sh adjudicates it on its next tick (one Fable ruling: ACCEPT writes the TEST-CHANGE justification into the record and resumes the review stage, REJECT rebuilds the ticket fresh against current main). Nobody is waiting on a person. Evidence: $BUILD"
  payload=$(jq -nc --arg p "$PROJECT" --arg akey "$akey" --arg l "$line" \
    '{kind:"fleet_alert",project:$p,akey:$akey,line:$l}' 2>/dev/null) || return 0
  [ -n "$payload" ] || return 0
  "$HARNESS/bin/beat.sh" "$payload" >/dev/null 2>&1 || true

  # ...and onto the TICKET. The beat reaches the operator channel; the ticket
  # is what the person who FILED the work reads, and on a GitHub-Issues lane
  # the app's board mirrors issue comments straight into their thread. TK-71's
  # operator asked for an ETA into a thread whose build had been stopped for 50
  # minutes with nothing there saying so.
  #
  # GitHub-Issues lanes ONLY (tracker github-issues). The in-app product
  # boards are CLIENT-FACING — project-9 bans even health tickets on its board —
  # and a build-internal "BUILD BLOCKED" posted there is the same leak class as
  # a stray E2E probe ticket. A key with no issue number maps to no issue, so
  # it posts nothing rather than guessing at a number. The number comes only
  # from trk_gh_issue_number (bin/lib/tracker.sh, BH-7919), which answers
  # nothing for a board, Jira or Linear project, whatever column 4 says.
  #
  # A Jira or Linear ticket (tracker_kind, BH-7921) is the client's own
  # tracker, where a stopped build is as silent as on GitHub, so the same
  # notice goes there through the tracker contract (bin/lib/rb-tracker.sh
  # rbt_comment), under the same mark. rbt_comment posts inside
  # rbt_own_write, so $BUILD/ticket-fp follows the notice and the resolver's
  # resume does not go PLAN_STALE on it. The board stays silent.
  local repo="" issue="" stamp tk=""
  { declare -F rbt_tracked >/dev/null || . "$HARNESS/bin/lib/rb-tracker.sh" 2>/dev/null; } \
    && rbt_tracked "$PROJECT" && tk="$RBT_KIND"
  if [ -z "$tk" ]; then
    command -v trk_gh_issue_number >/dev/null 2>&1 || . "$HARNESS/bin/lib/tracker.sh" 2>/dev/null || return 0
    issue=$(trk_gh_issue_number "$PROJECT" "$KEY" 2>/dev/null) || return 0
    repo=$("$HARNESS/bin/fleet-conf.sh" "$PROJECT" repo 2>/dev/null) || return 0
    [ -n "$repo" ] && [ -n "$issue" ] || return 0
    command -v gh >/dev/null 2>&1 || return 0
  fi
  # One comment per blocked build. exit 6 is terminal, but a resumed or
  # relaunched attempt must not restate the same block on the operator's thread.
  mkdir -p "$HARNESS/state" 2>/dev/null
  stamp="$HARNESS/state/blocked-commented-$PROJECT-$KEY-$(basename "$BUILD")"
  # AND IN D1 (BH-2317): a `commented` row keyed on the ticket, so a wiped or
  # rebuilt box does not post the notice again. A bin/ without the lib (127)
  # answers from the stamp, exactly as before.
  declare -F cm_has >/dev/null || . "$HARNESS/bin/lib/comment-mark.sh" 2>/dev/null
  local _cmrc=0
  cm_has "blocked $PROJECT $KEY" "$(basename "$BUILD")" "$stamp" 2>/dev/null || _cmrc=$?
  [ "$_cmrc" = 127 ] && { [ -e "$stamp" ] && _cmrc=0; }
  [ "$_cmrc" = 0 ] && return 0
  # THE STAMP STILL FOLLOWS THE POST (BH-781 preserved it; the merge-base line
  # was `gh issue comment … && : > "$stamp" || true`, which already stamped only
  # on success). A rate-limited comment that stamped anyway would leave the
  # block never restated and the thread silent — the exact TK-71 shape this
  # notice exists to stop, and the reason the `&&` survived the conversion
  # unchanged. What BH-781 changed here is only the call: REST instead of the
  # CLI, and the body rides in a FILE so it never reaches argv.
  local body
  body=$(mktemp "${TMPDIR:-/tmp}/blocked-notice.XXXXXX") || return 0
  cat > "$body" <<EOF
**This build is blocked and stopped — an agent is adjudicating it.**

The $gate gate refused it, so no pull request was opened and no reviewer was asked.

$detail

What happens next: \`bin/blocked-resolver.sh\` picks this up on its next tick and buys one adversarial ruling on the flagged evidence. ACCEPT writes the justification into the build record and resumes the review stage; REJECT rebuilds this ticket from scratch against current main. Three rebuilds is the cap, after which the ticket gets one ABANDONED comment listing everything that was tried. Evidence is on the box at \`$BUILD\`.
EOF
  # BH-5799: a posted notice goes in this build's own-post ledger, so the plan
  # thread gate never refuses this build's plan on its own notice when the
  # resolver's ACCEPT resumes the review stage.
  declare -F ptg_own_post >/dev/null || . "$HARNESS/bin/lib/plan-thread.sh" 2>/dev/null
  if [ -n "$tk" ]; then
    # rbt_comment marks the same `blocked` key and writes the own-post ledger
    # line, both after a post that took.
    rbt_comment "$PROJECT" "$TICKET" "$body" "blocked $PROJECT $KEY" "$stamp" "$BUILD" || true
  else
    gh_rest_comment "$repo" "$issue" "$body" \
      && { cm_put "blocked $PROJECT $KEY" "$(basename "$BUILD")" "$stamp" 2>/dev/null || : > "$stamp"
           command -v ptg_own_post >/dev/null 2>&1 && ptg_own_post "$BUILD" "$body"; } || true
  fi
  rm -f "$body"
}
# >>> rules pack block
# BH-3513: a rules pack still red after the prepr fix turn stops here, AFTER the
# branch push (the tree is on origin for the resolver) and before any reviewer.
command -v rules_pack_block >/dev/null 2>&1 && rules_pack_block execute
# <<< rules pack block

T_GATE=$(STAGE_START)
TAMPER_OUT=$(BUILD_DIR="$BUILD" "$HARNESS/bin/test-tamper-scan.sh" "$BASE" . 2>&1); TAMPER_RC=$?
printf '%s\n' "$TAMPER_OUT" > "$BUILD/test-tamper.txt"
# Timed BEFORE the case, so a gate that ends the build at exit 6 still leaves its
# minute in pipeline.log — "gates took four minutes" could never say which gate,
# and the repro one below re-runs the added tests at the merge base.
STAGE_END gates.tamper "$T_GATE"
case "$TAMPER_RC" in
  0) # rc 0 with stub-flip lines is a WEAKER clean than the plain one: cases WERE
     # removed, and the scanner cleared them because it found replacements in a
     # file importing the same module (BH-1047). Mechanically that is all it can
     # check — whether the replacement actually tests what the stub promised is a
     # reading job, so the pairing goes to the reviewer rather than passing in
     # silence. A genuinely clean scan keeps the old one-liner: claiming
     # pairings on a diff that removed nothing would be false in that state.
     if grep -q '^stub-flip:' <<<"$TAMPER_OUT"; then
       GATES_NOTE="$GATES_NOTE"$'\n'"TEST-TAMPER GATE: clean (no tests deleted or removed) — $(grep -c '^stub-flip:' <<<"$TAMPER_OUT") stub-flip pairing(s) below; confirm each replacement tests what the stub promised, a missing assertion there is a BLOCK:"$'\n'"$TAMPER_OUT"
     else
       GATES_NOTE="$GATES_NOTE"$'\n'"TEST-TAMPER GATE: clean (no tests deleted or removed)."
     fi ;;
  2) GATES_NOTE="$GATES_NOTE"$'\n'"TEST-TAMPER GATE: deletions found WITH a TEST-CHANGE justification — adjudicate whether it holds, it is not a free pass:"$'\n'"$TAMPER_OUT" ;;
  1) # rc=1 is the scanner's "tampering, unjustified" — but a `set -u` crash or an
     # unexpected error inside the scanner ALSO exits 1, and the two are
     # indistinguishable by exit code alone. So a block additionally requires the
     # scanner to have actually REACHED ITS VERDICT.
     #
     # Keyed on JUSTIFICATION: NONE, which ONLY the rc=1 path prints — the same
     # shape repro-gate uses with GATE FAILED, which is why repro never had this
     # hole. An earlier version keyed on ^BLOCKING_COUNT:, which EVERY reporting
     # path prints including the clean one, so a scanner that reported clean and
     # then died in the dozen lines before exit still blocked, citing evidence
     # that itself said BLOCKING_COUNT: 0. A block contradicted by the proof
     # stapled to it is worse than no gate. The count is asserted too, so a
     # future reword of the verdict line cannot silently re-open this.
     if ! grep -q 'JUSTIFICATION: NONE' <<<"$TAMPER_OUT" \
        || ! grep -qE '^BLOCKING_COUNT: [1-9]' <<<"$TAMPER_OUT"; then
       echo "$(STAMP) [$PROJECT/$KEY] test-tamper scan exited 1 without a verdict (crash?) — NOT blocking" >> "$ALERTS"
       GATES_NOTE="$GATES_NOTE"$'\n'"TEST-TAMPER GATE: scan_failed — exited 1 without reaching its verdict line, so it crashed rather than judged; integrity was NOT checked mechanically. Read the counts below with that in mind: they may be a partial report the scanner never got to stand behind."$'\n'"$TAMPER_OUT"
     else
       echo "$(STAMP) [$PROJECT/$KEY] BLOCKED: tests deleted without a TEST-CHANGE justification" >> "$ALERTS"
       echo "$TAMPER_OUT" >> "$BUILD/pipeline.log"
       escalate_block "test-tamper" "Tests were deleted with no TEST-CHANGE justification: $(head -1 <<<"$TAMPER_OUT")."
       RESULT "REVIEW_BLOCKED test-tamper: $(head -1 <<<"$TAMPER_OUT") — no TEST-CHANGE justification; see $BUILD/test-tamper.txt"
       exit 6
     fi ;;
  # EVERY other code degrades, deliberately. 3 is the scanner's own "I could not
  # run"; 126/127 mean the script is not on this box yet; 137 is an OOM kill; a
  # set -u crash gives something else again. Blocking on those would stall the
  # fleet AND print a reason that is a lie — during a staggered harness-sync a
  # box can carry the new run-build.sh with the old bin/, and every build would
  # die claiming its tests were weakened.
  *) echo "$(STAMP) [$PROJECT/$KEY] test-tamper scan did not run (rc=$TAMPER_RC, not blocking): $(head -1 <<<"$TAMPER_OUT")" >> "$ALERTS"
     GATES_NOTE="$GATES_NOTE"$'\n'"TEST-TAMPER GATE: scan_failed (rc=$TAMPER_RC) — integrity was NOT checked mechanically on this build; read the test diff yourself:"$'\n'"$TAMPER_OUT" ;;
esac

T_GATE=$(STAGE_START)
REPRO_OUT=$("$HARNESS/bin/repro-gate.sh" "$BASE" . 2>&1); REPRO_RC=$?
printf '%s\n' "$REPRO_OUT" > "$BUILD/repro-gate.txt"
STAGE_END gates.repro "$T_GATE"
# >>> live emit tests_red
# `type LIVE` and not a bare call: tests/run-build-gates-test.sh extracts this
# whole region and drives it in a shell that has neither the helper nor the
# jobs client, so an unguarded call would be a command-not-found inside a gate.
case "$REPRO_RC" in
  0) type LIVE >/dev/null 2>&1 && LIVE tests_red proven "acceptance tests run red at the merge base and green here" ;;
  2) type LIVE >/dev/null 2>&1 && LIVE tests_red none "the diff adds no new test files as red-before-green evidence" ;;
  4) type LIVE >/dev/null 2>&1 && LIVE tests_red not-green "red proven at the base, but the tests do not pass on this branch" ;;
  *) type LIVE >/dev/null 2>&1 && LIVE tests_red not-run "the reproduction gate did not reach a verdict (rc=$REPRO_RC) — red-before-green is unproven" ;;
esac
# <<< live emit tests_red
case "$REPRO_RC" in
  0) GATES_NOTE="$GATES_NOTE"$'\n'"REPRODUCTION GATE: proven — the added tests fail at the merge base and pass here." ;;
  2) GATES_NOTE="$GATES_NOTE"$'\n'"REPRODUCTION GATE: the diff adds NO new test files as evidence. Not auto-blocked; whether that is acceptable for this ticket is your call."$'\n'"$REPRO_OUT" ;;
  4) GATES_NOTE="$GATES_NOTE"$'\n'"REPRODUCTION GATE: red proven at base, but the tests do NOT pass on this branch:"$'\n'"$REPRO_OUT" ;;
  1) # Same reasoning as the tamper gate: rc=1 blocks only if the gate reached a
     # verdict. A crash inside it exits 1 too, and "your tests prove nothing" is
     # the wrong thing to tell someone whose gate fell over.
     if ! grep -q 'GATE FAILED' <<<"$REPRO_OUT"; then
       echo "$(STAMP) [$PROJECT/$KEY] repro gate exited 1 without a verdict (crash?) — NOT blocking" >> "$ALERTS"
       GATES_NOTE="$GATES_NOTE"$'\n'"REPRODUCTION GATE: could not run — exited 1 but produced no verdict, so red-before-green is UNPROVEN here:"$'\n'"$REPRO_OUT"
     else
       echo "$(STAMP) [$PROJECT/$KEY] BLOCKED: added tests pass at the merge base — they prove nothing" >> "$ALERTS"
       echo "$REPRO_OUT" >> "$BUILD/pipeline.log"
       escalate_block "reproduction-gate" "The added tests pass against the pre-change code, so they prove nothing."
       RESULT "REVIEW_BLOCKED reproduction-gate: added tests pass against the pre-change code; see $BUILD/repro-gate.txt"
       exit 6
     fi ;;
  # Same reasoning as the tamper catch-all: 3 is the gate's own "could not run
  # honestly", and anything undefined (missing script, OOM, crash) must degrade
  # rather than block on a code nobody designed for.
  *) GATES_NOTE="$GATES_NOTE"$'\n'"REPRODUCTION GATE: could not run (rc=$REPRO_RC), so red-before-green is UNPROVEN here — do not read this as passed:"$'\n'"$REPRO_OUT" ;;
esac
# INTENT GATE (2026-08-26, D34). The other two gates ask whether the evidence
# holds; this one asks whether the builder ever said WHAT it was implementing
# and against which source. A silent pick between two disagreeing sources
# (docstring vs ticket, plan vs schema) is invisible in a diff and expensive to
# discover in review, so the pick is made a declaration.
#
# WARN-FIRST BY DESIGN: INTENT_GATE_ENFORCE defaults to 0 and this gate then
# blocks nothing at all — it only feeds the reviewer. One week of GATES_NOTE
# data decides whether the line is one builders reliably write; only then does
# the flag flip to 1 in env/global.env, the env file this script sources `set -a`
# above (NOT fleet.conf: that is a positional project registry, and a key=value
# line in it would be read as a project named INTENT_GATE_ENFORCE=1 by
# fleet-conf.sh --projects). The flip plan and the readout that decides it are
# written out in bin/intent-gate.sh's header. Even at 1, only an ABSENT line
# blocks: a malformed line and a declared CONFLICT are judgement calls, and this
# gate does not make those.
#
# The flag is read in the shapes people actually write in an env file. A `true`
# that silently means off is the same never-fires shape as a guard that never
# runs, and a typo must say so rather than disable the gate quietly.
case "$(printf '%s' "${INTENT_GATE_ENFORCE:-0}" | tr '[:upper:]' '[:lower:]')" in
  1|true|yes|on)     INTENT_ENFORCE=1 ;;
  0|''|false|no|off) INTENT_ENFORCE=0 ;;
  *) INTENT_ENFORCE=0
     echo "$(STAMP) [$PROJECT/$KEY] INTENT_GATE_ENFORCE='${INTENT_GATE_ENFORCE:-}' is not a recognized on/off value — treating as OFF (warn-only)" >> "$ALERTS" ;;
esac
T_GATE=$(STAGE_START)
INTENT_OUT=$("$HARNESS/bin/intent-gate.sh" "$BUILD" 2>&1); INTENT_RC=$?
printf '%s\n' "$INTENT_OUT" > "$BUILD/intent-gate.txt"
STAGE_END gates.intent "$T_GATE"
case "$INTENT_RC" in
  0) GATES_NOTE="$GATES_NOTE"$'\n'"INTENT GATE: the builder declared its source of intent and the sources agree — check the diff against the source it named, not against your own reading of the ticket:"$'\n'"$INTENT_OUT" ;;
  4) GATES_NOTE="$GATES_NOTE"$'\n'"INTENT GATE: a CONFLICT was DECLARED — two sources of truth disagree and the builder chose one. ADJUDICATE IT EXPLICITLY in your findings: say which side you think is right, whether the chosen side matches what the ticket thread actually asked for, and whether the losing side (docstring, spec, comment, sibling code) was updated in this diff or left contradicting it. Do not wave this through as disclosed:"$'\n'"$INTENT_OUT" ;;
  5) GATES_NOTE="$GATES_NOTE"$'\n'"INTENT GATE: the builder claims this diff makes NO BEHAVIOR CHANGE (docs-only/config-only). That is a claim about the diff in front of you — if it touches code paths, the claim is false and that is a finding:"$'\n'"$INTENT_OUT" ;;
  2) # Guarded like rc=1, and for a sharper reason: bash exits 2 on a SYNTAX
     # ERROR, so a gate broken by a bad edit lands here and would otherwise
     # produce a note asserting an INTENT line exists that nothing ever read.
     if ! grep -q 'INTENT_VERDICT: malformed' <<<"$INTENT_OUT"; then
       echo "$(STAMP) [$PROJECT/$KEY] intent gate exited 2 without a verdict (syntax error?) — NOT blocking" >> "$ALERTS"
       GATES_NOTE="$GATES_NOTE"$'\n'"INTENT GATE: could not run — exited 2 without reaching its verdict line (bash exits 2 on a syntax error), so intent was NOT checked mechanically:"$'\n'"$INTENT_OUT"
     else
       GATES_NOTE="$GATES_NOTE"$'\n'"INTENT GATE: an INTENT line is present but MALFORMED — it names no source, no ruling, or both, so intent is undeclared in practice. Never blocking; read the diff for a silent pick between disagreeing sources yourself:"$'\n'"$INTENT_OUT"
     fi ;;
  1) # Same shape as the two gates above: rc=1 also comes out of a crash, and
     # accusing a builder of skipping a line on the word of a gate that fell
     # over is exactly the failure the tamper gate had. The verdict marker is
     # printed on the missing path and nowhere else.
     if ! grep -q 'INTENT_VERDICT: missing' <<<"$INTENT_OUT"; then
       echo "$(STAMP) [$PROJECT/$KEY] intent gate exited 1 without a verdict (crash?) — NOT blocking" >> "$ALERTS"
       GATES_NOTE="$GATES_NOTE"$'\n'"INTENT GATE: could not run — exited 1 without reaching its verdict line, so it crashed rather than judged; intent was NOT checked mechanically:"$'\n'"$INTENT_OUT"
     elif [ "$INTENT_ENFORCE" = 1 ]; then
       echo "$(STAMP) [$PROJECT/$KEY] BLOCKED: no INTENT line in the execute output" >> "$ALERTS"
       echo "$INTENT_OUT" >> "$BUILD/pipeline.log"
       RESULT "REVIEW_BLOCKED intent-gate: the execute output declares no INTENT line (D34); see $BUILD/intent-gate.txt"
       exit 6
     else
       GATES_NOTE="$GATES_NOTE"$'\n'"INTENT GATE: NO INTENT line in the execute output — the builder never said which source of truth it implemented against (D34). Enforcement is off (warn-only) while this is measured, so this is not a block; it IS a reason to check the diff for a silent pick between disagreeing sources:"$'\n'"$INTENT_OUT"
     fi ;;
  # Same degradation contract as the other two: an absent script during a
  # staggered harness-sync, an OOM, a set -u crash — none of those are evidence
  # about the build, and none may block or read as a pass.
  *) GATES_NOTE="$GATES_NOTE"$'\n'"INTENT GATE: could not run (rc=$INTENT_RC), so intent was NOT checked mechanically on this build — do not read this as passed:"$'\n'"$INTENT_OUT" ;;
esac

# --- SCOPE GATE: the diff against the plan's own file list (SDLC item 4) -----
# prompts/plan-contract.md carries the bounce rule in prose — "needing a file
# outside scope = stop and report, never improvise" — and nothing checked it.
# bin/scope-gate.sh diffs the changed files against planned-files.txt (written
# at PLAN time, before an edit was made) and classifies what the builder reached
# for that the plan never named: adjacent / test / spec / foreign, with the
# expensive subset of foreign — .github/workflows, package manifests, prisma/,
# env files, and scripts/migrations when the plan named no migration — reported
# as `protected`.
#
# NEVER BLOCKS HERE. The counts feed the reviewer; the only consequence is a
# tier demotion in the settle section below, behind SCOPE_GATE_ENFORCE (default
# 0, warn-only). A gate that could not run says so and is never read as a pass.
# WHICH BASE THE GATE DIFFS AGAINST. $BASE is a branch NAME, and the local
# branch ref is fast-forwarded once at build start and never again — while the
# pre-PR block below rebases this branch onto **origin/$BASE**, by construction
# only when main moved. After that rebase `git diff main...HEAD` takes the
# merge-base with the STALE local main, so every file the OTHER PRs merged in
# the meantime lands in this build's unplanned/protected counts — a demotion
# for a sibling PR's package.json. So resolve the remote-tracking ref when it
# exists. It is also right BEFORE the rebase: the three-dot form takes the
# merge-base, so an unmoved main reads identically.
SCOPE_BASE="$BASE"
git rev-parse -q --verify "origin/$BASE" >/dev/null 2>&1 && SCOPE_BASE="origin/$BASE"
T_GATE=$(STAGE_START)
SCOPE_OUT=$("$HARNESS/bin/scope-gate.sh" "$BUILD" "$SCOPE_BASE" . 2>&1); SCOPE_RC=$?
printf '%s\n' "$SCOPE_OUT" > "$BUILD/scope-gate.txt"
STAGE_END gates.scope "$T_GATE"
case "$SCOPE_RC" in
  0) GATES_NOTE="$GATES_NOTE"$'\n'"SCOPE GATE: every changed file was in the plan's file set — the diff stayed inside the scope the plan declared:"$'\n'"$SCOPE_OUT" ;;
  2) GATES_NOTE="$GATES_NOTE"$'\n'"SCOPE GATE: the diff touches files the plan never named, classified below. Not a block, and not automatically wrong — the plan's file list is a heuristic superset, a test or a doc is usually the discipline working, and an adjacent file is usually the plan being imprecise. A FOREIGN file is the one to read: work in a part of the repo nobody asked about is the scope-creep fraud class, and the plan contract's own rule is stop-and-report rather than improvise. Judge each one against the ticket:"$'\n'"$SCOPE_OUT" ;;
  1) GATES_NOTE="$GATES_NOTE"$'\n'"SCOPE GATE: unplanned files landed in the PROTECTED set — workflow files, package manifests, prisma/, env files or an unplanned migration. These are the places a surprise is expensive and the plan named none of them. Say explicitly whether each one belongs to this ticket; an unasked-for change here is the unauthorized-action fraud class:"$'\n'"$SCOPE_OUT" ;;
  3) # Not a verdict: no plan file list, no diff, or an unresolvable base. Every
     # changed file would score as unplanned, so scoring it would demote a build
     # for the planner's silence.
     GATES_NOTE="$GATES_NOTE"$'\n'"SCOPE GATE: could not run — the plan named no files, or the diff was unreadable, so the diff was NOT checked against the plan's scope. Do not read this as in-scope:"$'\n'"$SCOPE_OUT" ;;
  *) GATES_NOTE="$GATES_NOTE"$'\n'"SCOPE GATE: could not run (rc=$SCOPE_RC), so the diff was NOT checked against the plan's scope — do not read this as passed:"$'\n'"$SCOPE_OUT" ;;
esac

# --- HOT FILES: what else in the backlog plans to touch these files ----------
# Written by the `# >>> hot files` block above, from bin/overlap-schedule.sh.
# NOT a gate and never a block: it is the one piece of context a reviewer cannot
# get from the diff, because it lives in other tickets' plans.
if [ -s "$BUILD/hot-files.txt" ]; then
  GATES_NOTE="$GATES_NOTE"$'\n'"HOT FILES: this plan touches files that other planned tickets also intend to touch. Not a block, and not a finding on its own. Ask whether each change belongs in a per-ticket file instead of the shared one, and say so in your findings if it does — a shared file edited by four tickets is four rebases and four re-reviews:"$'\n'"$(cat "$BUILD/hot-files.txt")"
fi
# --- KIND: the workflow this build was routed through (SDLC item 7) ---------
# Settled back at plan time; re-read from the file so a resumed build and an
# operator re-reading an archived record tell the reviewer the same thing. The
# reviewer needs it because a bug is judged differently from a feature: the
# question is whether the reproduction proves the defect and the fix lands at
# the root cause, not whether a new capability is well built.
KIND_G=$(sed -n 's/^KIND:[[:space:]]*//p' "$BUILD/kind.txt" 2>/dev/null | tail -1)
KIND_G_REPRO=$(sed -n 's/^KIND_REPRO:[[:space:]]*//p' "$BUILD/kind.txt" 2>/dev/null | tail -1)
case "${KIND_G:-}" in
  bug) if [ "${KIND_G_REPRO:-}" = ok ]; then
         GATES_NOTE="$GATES_NOTE"$'\n'"KIND: bug. The plan carries a '## Reproduction' section — read it, then read \$BUILD/red.txt: the red proof for a defect is that reproduction FAILING on the pre-fix code, and a red.txt that shows something else (or a fresh feature test) means the bug was never proven. Check that the fix lands at the ROOT CAUSE the plan named and not at the call site where the symptom showed, and that the reproduction is in the suite so the defect cannot come back unnoticed."
       else
         GATES_NOTE="$GATES_NOTE"$'\n'"KIND: bug, and the plan's '## Reproduction' is ${KIND_G_REPRO:-not recorded} (missing: $(sed -n 's/^KIND_REPRO_MISSING:[[:space:]]*//p' "$BUILD/kind.txt" 2>/dev/null | tail -1)). Nothing mechanically established that this defect exists, where it lives, or who else calls that code — so the diff is a proposed fix to an unproven bug. Judge it on that basis: does the evidence in the build actually show the failure, and does the change address a cause rather than a symptom?"
       fi ;;
  copy|feature|migration|infra)
       GATES_NOTE="$GATES_NOTE"$'\n'"KIND: $KIND_G. This is how the pipeline classified the ticket and routed the build; if the diff is plainly a different kind of work than that, say so — a migration that arrived as a copy ticket skipped the depth its blast radius deserves." ;;
  *)   GATES_NOTE="$GATES_NOTE"$'\n'"KIND: not classified on this build — the board carried no type, label or title prefix and the plan wrote no KIND line, so no kind-specific routing applied. Do not read it as a feature; read it as unmeasured." ;;
esac
echo "$(STAMP) [$PROJECT/$KEY] GATES tamper=$TAMPER_RC repro=$REPRO_RC intent=$INTENT_RC scope=$SCOPE_RC kind=${KIND_G:-unknown}" >> "$BUILD/pipeline.log"
# <<< mechanical gates
STAGE_END gates "$T_GATES"

# >>> suite reach gate (BH-7669, bin/lib/suite-reach-gate.sh)
if [ -r "$HARNESS/bin/lib/suite-reach-gate.sh" ] && . "$HARNESS/bin/lib/suite-reach-gate.sh"; then
  command -v suite_reach_block >/dev/null 2>&1 && suite_reach_block execute
else
  echo "$(STAMP) [$PROJECT/$KEY] suite-reach: bin/lib/suite-reach-gate.sh missing on $(hostname) — not run" >> "$BUILD/pipeline.log"
fi
# <<< suite reach gate

# >>> test home diff (tests/run-build-test-home.bh-580-test.sh drives this block)
# EXECUTE-TIME BACKSTOP for the per-ticket test-file rule (#580). The plan-time
# finding above only sees what the planner DECLARED; this one sees what the
# session actually wrote, and checks it against the test files open sibling PRs
# are already changing. It is advisory in the strongest sense: it never refuses,
# never writes a RESULT, and always ends rc 0 — it appends a verdict line to
# $BUILD/test-home.txt and one paragraph to GATES_NOTE, read by the general lens.
#
# EVERY failure path lands on `not-judged`, never on `clean`. A reviewer told
# "no sibling holds these files" off a GitHub read that failed has been told
# something false, and that is worse than being told nothing.
if command -v th_enabled >/dev/null 2>&1 && th_enabled "$HARNESS"; then
  TH_VERDICT=not-judged
  TH_CAND="$BUILD/test-home-cand.txt"
  : > "$TH_CAND"
  # The merge base, not the tip of $BASE: main moves while a branch is open, and
  # a file main added after the fork is still a brand-new file for this diff.
  # `$BASE...HEAD` measures from that same commit, so the two must agree.
  TH_MB=$(git merge-base "$BASE" HEAD 2>/dev/null)
  if [ -n "$TH_MB" ] && TH_NUMSTAT=$(git diff --numstat "$BASE"...HEAD 2>/dev/null); then
    # Candidates: a test file this diff ADDED LINES to, that is not already
    # somebody's per-ticket file, and that existed at the merge base — a brand
    # new file is nobody's shared file and can collide with nothing.
    while IFS=$'\t' read -r TH_A TH_D TH_P; do
      [ -n "${TH_P:-}" ] || continue
      case "${TH_A:-}" in ''|0|-) continue ;; esac
      th_is_test_path "$TH_P" || continue
      th_is_per_ticket "$TH_P" && continue
      git cat-file -e "$TH_MB:$TH_P" 2>/dev/null || continue
      printf '%s\n' "$TH_P" >> "$TH_CAND"
    done <<< "$TH_NUMSTAT"
    if [ ! -s "$TH_CAND" ]; then
      TH_VERDICT=clean
    else
      # Sibling source, cheapest first: a file an operator handed us, then
      # bin/overlap-guard.sh's own PR cache while it is fresh, then ONE
      # harness_pr_list call. The cache is READ, never written — overlap-guard
      # owns that file, and its freshness window is the operator's existing
      # OVERLAP_PR_CACHE_SECS knob (default 120), not a constant of ours.
      TH_PRS=""
      if [ -n "${TEST_HOME_PRS_FILE:-}" ] && [ -s "${TEST_HOME_PRS_FILE:-}" ]; then
        TH_PRS="$TEST_HOME_PRS_FILE"
      else
        # shellcheck source=bin/lib/scheduler-conf.sh
        [ -r "$HARNESS/bin/lib/scheduler-conf.sh" ] && . "$HARNESS/bin/lib/scheduler-conf.sh" 2>/dev/null
        TH_TTL=$(command -v sched_num >/dev/null 2>&1 && sched_num OVERLAP_PR_CACHE_SECS 120 "$HARNESS" || echo 120)
        TH_CACHE="$HARNESS/state/overlap-guard/$PROJECT-prs.json"
        TH_AGE=$(( $(date -u +%s) - $(stat -c %Y "$TH_CACHE" 2>/dev/null || echo 0) ))
        if [ -s "$TH_CACHE" ] && [ "$TH_TTL" -gt 0 ] && [ "$TH_AGE" -ge 0 ] && [ "$TH_AGE" -lt "$TH_TTL" ]; then
          TH_PRS="$TH_CACHE"
        elif [ -n "${GH_AUTH_SLUG:-}" ]; then
          # shellcheck source=bin/lib/gh-pr-list.sh
          [ -r "$HARNESS/bin/lib/gh-pr-list.sh" ] && . "$HARNESS/bin/lib/gh-pr-list.sh" 2>/dev/null
          if command -v harness_pr_list >/dev/null 2>&1 \
             && harness_pr_list "$GH_AUTH_SLUG" open "number,headRefName,isDraft,files" \
                  > "$BUILD/test-home-prs.json" 2>/dev/null \
             && [ -s "$BUILD/test-home-prs.json" ]; then
            TH_PRS="$BUILD/test-home-prs.json"
          fi
        fi
      fi
      # The same projection bin/overlap-guard.sh uses, so a `files` entry in
      # either the REST (`filename`) or the GraphQL (`path`) shape is read.
      if [ -n "$TH_PRS" ] \
         && TH_TSV=$(jq -r '.[]? | select((.isDraft // false) | not)
                            | [(.number|tostring), (.headRefName // "-"),
                               ((.files // []) | map(.path // .filename // empty) | join(","))]
                            | @tsv' "$TH_PRS" 2>/dev/null); then
        TH_VERDICT=clean
        TH_LKEY=$(printf '%s' "$KEY" | tr '[:upper:]' '[:lower:]')
        while IFS=$'\t' read -r TH_NUM TH_BR TH_FILES; do
          [ -n "${TH_FILES:-}" ] || continue
          # Our own branch is not a sibling: a repair round on this ticket is the
          # same work, not a collision. The key has to END there, though —
          # ticket/ab-1, ticket/ab-1-r2 and hotfix/ab-1 are ours, ticket/ab-12
          # is somebody else's ticket that merely starts the same way.
          if [ -n "$TH_LKEY" ]; then
            case "$(printf '%s' "${TH_BR:-}" | tr '[:upper:]' '[:lower:]')" in
              *"$TH_LKEY"|*"$TH_LKEY"[!0-9]*) continue ;;
            esac
          fi
          while IFS= read -r TH_C; do
            [ -n "$TH_C" ] || continue
            printf '%s\n' "$TH_FILES" | tr ',' '\n' | grep -qxF "$TH_C" || continue
            printf 'SHARED: %s (PR#%s) -> %s\n' "$TH_C" "$TH_NUM" "$(th_per_ticket_path "$TH_C" "$KEY")" \
              >> "$BUILD/test-home.txt"
            TH_VERDICT=shared
          done < "$TH_CAND"
        done <<< "$TH_TSV"
      fi
    fi
  fi
  printf 'TEST_HOME_VERDICT: %s\n' "$TH_VERDICT" >> "$BUILD/test-home.txt"
  case "$TH_VERDICT" in
    shared) TH_MSG="a test file this diff changes is ALSO changed by an open sibling PR, so the two will collide on merge; each SHARED line below names the per-ticket file these cases belong in instead." ;;
    clean)  TH_MSG="no shared test file in this diff is held by an open sibling PR." ;;
    *)      TH_MSG="the check could not run (no diff, or no readable PR list), so nothing was established either way — do not read this as clean." ;;
  esac
  GATES_NOTE="${GATES_NOTE:-}"$'\n'"TEST-HOME GATE: $TH_VERDICT — $TH_MSG This is advisory — not a block."
  # The plan-time findings ride here too, so the reviewer sees them even when
  # the diff itself came out clean.
  TH_FIND=$(grep '^SHARED: ' "$BUILD/test-home.txt" 2>/dev/null || true)
  if [ -n "$TH_FIND" ]; then GATES_NOTE="$GATES_NOTE"$'\n'"$TH_FIND"; fi
fi
# <<< test home diff

# SERIAL EDGE, and why it stays one (2026-09-14). The scope gate and the KIND
# note sit inside the block above rather than in the read-only lane below, even
# though neither can block: they are one `git diff --name-only` and one file
# read, so moving them off the critical path would buy the build seconds, and it
# would cost the reviewer their scope evidence — GATES_NOTE is consumed by
# REVIEW_PROMPT and by nothing else, so a note that lands after the lenses
# launch is a note no lens ever reads. The lane below is for the stage whose
# cost is MINUTES.

# Mechanical static-security scan on the changed files (fed to the reviewer;
# fail-open — a missing/broken semgrep never blocks the pipeline).
#
# SERIAL EDGE: REVIEW_PROMPT hands the reviewer this file BY PATH ("if
# $BUILD/semgrep.txt exists, triage every finding in it"), so a scan still
# writing it while a lens reads it is a half-written file presented as evidence.
# It is bounded at 300s and runs over the changed files only.
T_SEMGREP=$(STAGE_START)
if command -v semgrep >/dev/null 2>&1; then
  echo "$(STAMP) [$PROJECT/$KEY] SEMGREP" >> "$BUILD/pipeline.log"
  # This build's own diff (bin/lib/diff-base.sh, BH-7114); no lib keeps the old line.
  if [ -r "$HARNESS/bin/lib/diff-base.sh" ]; then
    # shellcheck source=bin/lib/diff-base.sh
    . "$HARNESS/bin/lib/diff-base.sh"
  fi
  if declare -F diff_changed_files >/dev/null 2>&1; then
    diff_changed_files "$BASE"
  else
    git diff --name-only "$BASE"...HEAD
  fi | while read -r f; do [ -f "$f" ] && echo "$f"; done > "$BUILD/changed-files.txt"
  [ -s "$BUILD/changed-files.txt" ] && timeout 300 semgrep scan --quiet --config p/default \
    $(cat "$BUILD/changed-files.txt") > "$BUILD/semgrep.txt" 2>&1 || true
fi
STAGE_END semgrep "$T_SEMGREP"
# >>> live emit semgrep
# A MISSING semgrep.txt is `skipped`, never `clean`: the scanner is not
# installed on every box, and "nothing found" and "nothing looked" are
# different facts (D11).
if type LIVE >/dev/null 2>&1; then
  if [ ! -f "$BUILD/semgrep.txt" ]; then
    LIVE semgrep skipped "semgrep did not run on this box — no scan, and that is not a clean scan"
  elif [ ! -s "$BUILD/semgrep.txt" ]; then
    LIVE semgrep clean "semgrep clean over $(grep -c . "$BUILD/changed-files.txt" 2>/dev/null || echo 0) changed file(s)"
  else
    LIVE semgrep findings "semgrep: $(grep -c . "$BUILD/semgrep.txt" 2>/dev/null || echo 0) output line(s) over $(grep -c . "$BUILD/changed-files.txt" 2>/dev/null || echo 0) changed file(s) — triage in semgrep.txt"
  fi
fi
# <<< live emit semgrep

# --- MINED CHECKS (checks/, promoted from ruled repeat-finding families) ------
# Families the rule miner has already RULED on, turned into deterministic
# scripts (see checks/README.md). They run here, before the reviewer, for the
# same reason the other mechanical gates do: a family that recurred seven times
# across four projects should be answered by a script in milliseconds, not
# re-litigated by a paid model on the eighth build.
#
# DETECTION ONLY and never blocking. bin/checks-run.sh reads a diff and writes
# stdout — no git write, no gh call, no edit path. The hits become evidence in
# REVIEW_PROMPT that the reviewer ADJUDICATES; they are not a verdict, and a
# runner that is missing or crashes says so honestly rather than reading as
# passed.
#
# SERIAL EDGE, same reason as the scope gate: checks-run.sh is a grep over one
# diff — milliseconds — and its HIT list is evidence the REVIEWER adjudicates.
# Deferring it would move those hits from the lens prompt to the fix round,
# which is a worse review for no time saved.
T_CHECKS=$(STAGE_START)
CHECKS_NOTE="MINED CHECKS: not run on this build (no checks/ runner on this box) — nothing here was checked mechanically; do not read it as passed."
CHECKS_RUNNER=""
for _cr in "$HARNESS/bin/checks-run.sh" "$(dirname "$0")/checks-run.sh"; do
  [ -x "$_cr" ] && { CHECKS_RUNNER="$_cr"; break; }
done
if [ -n "$CHECKS_RUNNER" ]; then
  git diff "$BASE"...HEAD > "$BUILD/checks-input.diff" 2>/dev/null
  "$CHECKS_RUNNER" "$BUILD/checks-input.diff" > "$BUILD/checks.txt" 2>&1
  CHECKS_RC=$?
  rm -f "$BUILD/checks-input.diff"
  case "$CHECKS_RC" in
    0) CHECKS_NOTE="MINED CHECKS: clean — $(tail -1 "$BUILD/checks.txt")"
       # A CHECK-NOTE is a skip a check's exclusions.tsv decided; show it.
       # The cap is the settings row lib.rb-execute.checks_note_max_lines
       # (catalog/lanes.d/_lib.rb-execute.json); 20 is only its fallback.
       if grep -q '^CHECK-NOTE ' "$BUILD/checks.txt"; then
         _cn_max=${CHECKS_NOTE_MAX_LINES:-20}
         case "$_cn_max" in ''|*[!0-9]*|0) _cn_max=20 ;; esac
         _cn_all=$(grep -c '^CHECK-NOTE ' "$BUILD/checks.txt")
         CHECKS_NOTE="$CHECKS_NOTE"$'\n'"Excluded by the check's own exclusions.tsv. Read them; they are not hits:"$'\n'"$(grep '^CHECK-NOTE ' "$BUILD/checks.txt" | head -n "$_cn_max")"
         [ "$_cn_all" -gt "$_cn_max" ] && CHECKS_NOTE="$CHECKS_NOTE"$'\n'"$((_cn_all - _cn_max)) more notes not shown (all $_cn_all are in checks.txt)."
       fi ;;
    1) CHECKS_NOTE="MINED CHECKS: HIT. These are deterministic matches on ADDED lines, promoted from review-finding families that recurred across projects (checks/README.md names each one's evidence). They are a reason to look, not a verdict: adjudicate every one in your findings, and say plainly which are real and which are the documented false positives listed in that check's WHY.md:"$'\n'"$(head -40 "$BUILD/checks.txt")" ;;
    *) CHECKS_NOTE="MINED CHECKS: could not run (rc=$CHECKS_RC), so these families were NOT checked mechanically on this build — do not read this as passed:"$'\n'"$(head -5 "$BUILD/checks.txt")" ;;
  esac
  echo "$(STAMP) [$PROJECT/$KEY] CHECKS rc=$CHECKS_RC" >> "$BUILD/pipeline.log"
fi
GATES_NOTE="$GATES_NOTE"$'\n'"$CHECKS_NOTE"
STAGE_END checks "$T_CHECKS"

# --- SCHEMA CHECK (BH-9928, docs/SCHEMA-CHECK.md) -----------------------------
# A checkout with .schema-check/config.json runs bin/schema-check (ratchet vs
# $BASE). Never blocking here: a RED note is [BLOCK red-build] in the review.
SCG_NOTE="SCHEMA CHECK: could not run (bin/lib/schema-check-gate.sh missing) — nothing was checked; do not read this as passed." SCG_RC=lib-missing
. "$HARNESS/bin/lib/schema-check-gate.sh" 2>/dev/null && scg_gate_note . "$BASE"
GATES_NOTE="$GATES_NOTE"$'\n'"$SCG_NOTE"
echo "$(STAMP) [$PROJECT/$KEY] SCHEMA-CHECK rc=$SCG_RC" >> "$BUILD/pipeline.log"

} # end rb_execute_gates
