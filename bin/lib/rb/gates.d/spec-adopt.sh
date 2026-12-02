# shellcheck shell=bash
# Sourced by rb_gate_claim_and_workspace in bin/lib/rb/gates.sh at its call site, never run (BH-8930: gates.d).
# >>> spec adopt
# A SPEC-ONLY BRANCH IS ADOPTED, NOT BUILT BESIDE (#9406 item 6). A build that
# pushed its spec commit and died leaves origin/<branch> with only
# `spec(<KEY>): ...` commits. The checkpoint adopt above wants wip commits, so
# this build used to cut <branch>-rN beside it and plan again from scratch
# (TK-3686). bin/lib/spec-adopt.sh (sa_find) decides; here we keep the NAME
# (the -rN cut below skips on SA_ADOPTED) and seed $BUILD/plan.md from the
# branch tip. The branch itself is re-cut from $BASE, not checked out at its
# tip: a spec commit is a non-wip commit, and execute.sh and the plan stage
# read "the branch has a diff" as "work is already here". The first RB_PUSH
# replaces the spec commit under a lease on its sha (refs/remotes/origin/<b>,
# set by sa_find's fetch), and rb_spec_artifact commits the same plan again.
# plan-thread-at = the fork date, the earliest the plan could have been
# written, so the plan thread gate refuses the plan on any newer comment and
# the build plans fresh. Kill switch: lane_switch spec-adopt-off. Any no, any
# failed read: nothing is written and the build goes on as before.
SA_ADOPTED=""
if [ -z "$CKPT_START_POINT" ] && [ ! -s "$BUILD/plan.md" ]; then
  # shellcheck source=bin/lib/lane-switch.sh
  command -v lane_switch >/dev/null 2>&1 || . "$HARNESS/bin/lib/lane-switch.sh" 2>/dev/null \
    || lane_switch() { [ -e "$HARNESS/flags/$1" ]; }
  # shellcheck source=bin/lib/spec-adopt.sh
  command -v sa_find >/dev/null 2>&1 || . "$HARNESS/bin/lib/spec-adopt.sh" 2>/dev/null
  if lane_switch spec-adopt-off file; then
    echo "$(STAMP) [$PROJECT/$KEY] SPEC ADOPT off (switch spec-adopt-off)" >> "$BUILD/pipeline.log"
  elif ! command -v sa_find >/dev/null 2>&1; then
    echo "$(STAMP) [$PROJECT/$KEY] SPEC ADOPT skipped: bin/lib/spec-adopt.sh not on this box" >> "$BUILD/pipeline.log"
  elif SA_LINE=$(sa_find "$WT" "$CKPT_LOOKUP" "$KEY" "$BASE"); then
    IFS=$'\t' read -r SA_BR SA_SHA SA_DIR SA_FORK <<<"$SA_LINE"
    if git show "$SA_SHA:$SA_DIR/plan.md" > "$BUILD/plan.md.sa-tmp" 2>/dev/null && [ -s "$BUILD/plan.md.sa-tmp" ]; then
      mv -f "$BUILD/plan.md.sa-tmp" "$BUILD/plan.md"
    fi
    rm -f "$BUILD/plan.md.sa-tmp"
    if [ -s "$BUILD/plan.md" ]; then
      git show "$SA_SHA:$SA_DIR/requirements.md" > "$BUILD/requirements.md" 2>/dev/null || rm -f "$BUILD/requirements.md"
      printf '%s\n' "$SA_FORK" > "$BUILD/plan-thread-at"
      printf 'MISS plan seeded from the spec commit on origin/%s (BH-10522)\n' "$SA_BR" > "$BUILD/preplan-outcome"
      printf '%s\t%s\t%s\n' "$SA_BR" "$SA_SHA" "$SA_FORK" > "$BUILD/spec-adopt"
      BRANCH="$SA_BR"; SA_ADOPTED=1
      echo "$(STAMP) [$PROJECT/$KEY] SPEC ADOPT: origin/$SA_BR carries only spec($KEY) commit(s) and no PR — keeping the name, plan seeded from ${SA_SHA:0:8}:$SA_DIR/plan.md, branch re-cut from $BASE (the first push replaces the spec commit under a lease on ${SA_SHA:0:8})" >> "$BUILD/pipeline.log"
    else
      echo "$(STAMP) [$PROJECT/$KEY] SPEC ADOPT failed: could not read $SA_DIR/plan.md at ${SA_SHA:0:8} — building as before" >> "$BUILD/pipeline.log"
    fi
  else
    echo "$(STAMP) [$PROJECT/$KEY] SPEC ADOPT no: $SA_LINE" >> "$BUILD/pipeline.log"
  fi
fi
# <<< spec adopt
