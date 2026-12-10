# shellcheck shell=bash
# Sourced by rb_gate_claim_and_workspace in bin/lib/rb/gates.sh at its call site, never run (BH-8930: gates.d).
# >>> build stack adopt
# THE RE-OFFER OF A STACKED OVERLAP BUILD (BH-9723). A build whose plan
# overlapped an open same-repo PR ended `BUILD_DEFERRED restack on <branch>`
# and left a build_stacks row `stacked` (bin/lib/build-stack.sh bs_try, in
# `# >>> plan overlap`). Here, on the re-offer and before any plan is bought,
# that row becomes STACK_BASE / STACK_PARENT_PR, so the `stacked child builds`
# arm right below makes the base switch exactly as for a Blocked-by child:
# there is no second base-switch path. STACK_ADOPTED tells that arm's stack
# plan gate that the overlap is the reason for the stack. A launcher-passed
# STACK_BASE wins, a hotfix never stacks, and a `held` row that reaches this
# point moves to `replanned` (its hold was released, so it builds on main).
# Off (STACKED_BUILDS=0, flags/stacked-builds-off, build_stack.enabled=0), no
# lib or no row: nothing changes.
STACK_ADOPTED=""; STACK_PARENT_N="${STACK_PARENT_N:-}"
if [ -z "${STACK_BASE:-}" ] && [ "${HOTFIX:-}" != 1 ]; then
  # shellcheck source=bin/lib/build-stack.sh
  command -v bs_adopt >/dev/null 2>&1 || . "$HARNESS/bin/lib/build-stack.sh" 2>/dev/null
  if command -v bs_adopt >/dev/null 2>&1 && BSA=$(bs_adopt "$PROJECT" "${GH_AUTH_SLUG:-}" "$KEY" 2>>"$BUILD/pipeline.log"); then
    IFS=$'\t' read -r STACK_BASE STACK_PARENT_PR STACK_PARENT_N <<<"$BSA"
    STACK_ADOPTED=1
    echo "$(STAMP) [$PROJECT/$KEY] build stack: $KEY adopts its build_stacks row — STACK_BASE=$STACK_BASE (PR #$STACK_PARENT_N)" >> "$BUILD/pipeline.log"
  fi
fi
# <<< build stack adopt
