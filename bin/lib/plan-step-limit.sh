#!/bin/bash
# bin/lib/plan-step-limit.sh — a time limit on each deterministic step of the
# plan stage (BH-9778 item 4). Sourced by bin/lib/rb/plan.sh; never executed.
#
#   psl_run <step> [--rc N] -- <cmd> [args...]
#     Runs <cmd> under `timeout -k <grace> <limit>` (GNU timeout signals the
#     command's process group, so its git children end too). Always writes one
#     `STAGE-TIMING plan.<step> start=<t0> end=<t1> secs=<n>` line (through
#     STAGE_END when the caller has it). At the limit (rc 124 or 137) it writes
#     `plan step <step> hit its limit (<n>s, row lib.plan-steps.<p>.<env>) —
#     failed open, the plan stage goes on` and returns N (default 124), the
#     rc the call site already reads as "could not run". Else the step's own rc.
#     A shell function cannot run under timeout: pass a command (`env VAR=x
#     <script>` for a prefix).
#   psl_limit <step> -> the limit in seconds (0 = no limit); nothing for a step
#     this lib does not know.
#
# Steps and knobs (lib plan-steps, catalog/lanes.d/_lib.plan-steps.json; rows
# lib.plan-steps[.<project>].<env lowercased>):
#   design-collisions  PSL_COLLISIONS_S  bin/plan-collisions.sh
#   plan-gate          PSL_PLAN_GATE_S   bin/plan-gate.sh
#   size-gate          PSL_SIZE_GATE_S   bin/size-gate.sh
#   (all steps)        PSL_KILL_GRACE_S  the KILL after the TERM (timeout -k)
# The registry default reaches the env through lib_env_apply (the knobs are
# required, so a missing row exports the default). The constants in
# _psl_fallback are used only when the registry cannot be read.
# Reads BUILD, PROJECT, KEY, HARNESS. Never exits.
# shellcheck shell=bash

_psl_env() {
  case "${1:-}" in
    design-collisions) echo PSL_COLLISIONS_S ;;
    plan-gate)         echo PSL_PLAN_GATE_S ;;
    size-gate)         echo PSL_SIZE_GATE_S ;;
    *) return 1 ;;
  esac
}

# The documented fallbacks of the registry defaults (900, 300, 300; kill grace 10).
_psl_fallback() {
  case "${1:-}" in
    design-collisions) echo 900 ;;
    plan-gate|size-gate) echo 300 ;;
    *) return 1 ;;
  esac
}

_psl_apply() {
  [ "${LANE_GATE_DISABLE:-0}" != 1 ] || return 0
  command -v lib_env_apply >/dev/null 2>&1 || . "$HARNESS/bin/lib/lane-gate.sh" 2>/dev/null || return 0
  command -v lib_env_apply >/dev/null 2>&1 && lib_env_apply plan-steps "${PROJECT:-}"
  return 0
}

# psl_kill_grace -> the seconds between the TERM and the KILL at the limit.
psl_kill_grace() {
  local v
  [ -n "${_PSL_APPLIED:-}" ] || { _psl_apply; _PSL_APPLIED=1; }
  v="${PSL_KILL_GRACE_S:-}"
  [[ "$v" =~ ^[0-9]+$ ]] && [ "$v" -gt 0 ] || v=10
  printf '%s\n' "$v"
}

psl_limit() {
  local e v
  e=$(_psl_env "${1:-}") || return 0
  [ -n "${_PSL_APPLIED:-}" ] || { _psl_apply; _PSL_APPLIED=1; }
  v="${!e:-}"
  [[ "$v" =~ ^[0-9]+$ ]] || v=$(_psl_fallback "$1")
  printf '%s\n' "$v"
}

_psl_log() {
  [ -n "${BUILD:-}" ] || return 0
  local st
  if command -v STAMP >/dev/null 2>&1; then st=$(STAMP); else st=$(date -u '+%Y-%m-%d %H:%M:%SZ'); fi
  echo "$st [${PROJECT:-?}/${KEY:-?}] $*" >> "$BUILD/pipeline.log"
}

psl_run() {
  local step="${1:-}" frc=124 lim t0 t1 rc e
  shift
  while [ "$#" -gt 0 ] && [ "$1" != -- ]; do
    case "$1" in --rc) frc="${2:-124}"; shift 2 ;; *) shift ;; esac
  done
  [ "${1:-}" = -- ] && shift
  lim=$(psl_limit "$step")
  t0=$(date +%s)
  if [[ "$lim" =~ ^[0-9]+$ ]] && [ "$lim" -gt 0 ] && command -v timeout >/dev/null 2>&1; then
    timeout -k "$(psl_kill_grace)" "$lim" "$@"; rc=$?
  else
    "$@"; rc=$?
  fi
  if command -v STAGE_END >/dev/null 2>&1; then
    STAGE_END "plan.$step" "$t0"
  elif [ -n "${BUILD:-}" ]; then
    t1=$(date +%s); _psl_log "STAGE-TIMING plan.$step start=$t0 end=$t1 secs=$(( t1 - t0 ))"
  fi
  if [ -n "$lim" ] && [ "$lim" != 0 ] && { [ "$rc" = 124 ] || [ "$rc" = 137 ]; }; then
    e=$(_psl_env "$step")
    _psl_log "plan step $step hit its limit (${lim}s, row lib.plan-steps.${PROJECT:-<project>}.$(printf '%s' "$e" | tr '[:upper:]' '[:lower:]')) — failed open, the plan stage goes on"
    return "$frc"
  fi
  return "$rc"
}
