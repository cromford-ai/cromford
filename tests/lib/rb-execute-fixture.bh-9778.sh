#!/bin/bash
# tests/lib/rb-execute-fixture.bh-9778.sh — drive the REAL rb_execute
# (bin/lib/rb/execute.sh) up to its first model call, in a scratch git repo.
# Sourced after tests/lib/scratch.sh (needs $T and $DIR); never run on its own.
#
#   rbx_repo <dir>           a repo on main with one commit, origin a bare repo,
#                            then branch ticket/bh-7 checked out
#   rbx_run <wt> <build> [brief-file] [ENV=val ...]
#                            runs rb_execute in a subshell, cwd <wt>. CC is a
#                            stub: it appends its stage to <build>/cc-calls,
#                            writes the prompt to <build>/cc-prompt and ends the
#                            subshell (rc 77), so nothing past the first model
#                            call runs. rb_execute returning writes
#                            <build>/rbx-returned. The real stage-prompt lib
#                            renders the prompt (prompts/stages/execute.md).
# The scratch HARNESS ($T/rbx-h) carries the closure of bin/lib/pool-cap-forward.sh
# and bin/lib/stage-prompt.sh, nothing else, so every other soft source in
# rb_execute finds nothing and is skipped.
RBX_H="$T/rbx-h"
mkdir -p "$RBX_H/logs"
scratch_install_closure bin/lib/pool-cap-forward.sh "$RBX_H" >/dev/null || { echo "closure install of bin/lib/pool-cap-forward.sh failed"; exit 1; }
scratch_install_closure bin/lib/stage-prompt.sh "$RBX_H" >/dev/null || { echo "closure install of bin/lib/stage-prompt.sh failed"; exit 1; }

rbx_git() { git -c user.email=t@t -c user.name=t "$@"; }

rbx_repo() {
  local d="$1"
  mkdir -p "$d"
  git init -q --bare "$d/remote.git"
  git init -q "$d/wt"
  printf 'base\n' > "$d/wt/base.txt"
  rbx_git -C "$d/wt" add -A && rbx_git -C "$d/wt" commit -qm base && git -C "$d/wt" branch -M main
  git -C "$d/wt" remote add origin "$d/remote.git" && git -C "$d/wt" push -q origin main 2>/dev/null
  git -C "$d/wt" checkout -q -b ticket/bh-7
}

rbx_run() {
  local wt="$1" b="$2" brief="${3:-}"
  shift 2; [ "$#" -gt 0 ] && shift
  mkdir -p "$b"; : > "$b/pipeline.log"; rm -f "$b/cc-calls" "$b/cc-prompt" "$b/rbx-returned"
  printf '# Plan\n' > "$b/plan.md"
  ( cd "$wt" || exit 2
    HARNESS="$RBX_H"; BUILD="$b"; BASE=main; BRANCH=ticket/bh-7; PROJECT=project-5; KEY=BH-7
    EXECUTE_MODEL=fixture-model; LANE_GATE_DISABLE=1; SP_STAGES_DIR="$DIR/prompts/stages"; RB_CAP_BRIEF_FILE="$brief"; CKPT_START_POINT=""
    [ "$#" -gt 0 ] && export "$@"
    LIVE() { :; }; YIELD_CHECK() { :; }; HOLD_STAGE_CHECK() { :; }; BB() { :; }; CKPT_START() { :; }
    STAMP() { echo now; }; RESULT() { echo "$*" > "$BUILD/RESULT"; }
    # The two counters, verbatim from bin/lib/rb/plan.sh.
    CKPT_WIP_COUNT()    { git log --format=%s "$BASE..HEAD" 2>/dev/null | grep -c  '^wip: checkpoint ' ; }
    CKPT_NONWIP_COUNT() { git log --format=%s "$BASE..HEAD" 2>/dev/null | grep -vc '^wip: checkpoint ' ; }
    CC() { echo "$1" >> "$BUILD/cc-calls"; printf '%s' "$5" > "$BUILD/cc-prompt"; exit 77; }
    # shellcheck source=/dev/null
    . "$DIR/bin/lib/rb/execute.sh"
    rb_execute
    : > "$BUILD/rbx-returned" )
}
