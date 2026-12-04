# >>> machines rows (BH-1035)
# --- Fly machine registry advisory row writes (BH-1056) -----------------------
# ADVISORY, FAIL-OPEN, FILE FIRST. Every call below happens AFTER the file write
# it mirrors, and none of them can change what this tick does: the flag being
# off, the contract not being sourced, a missing verb, or a worker that refuses
# all land on the same `return 0`. The file is authoritative this cycle, the row
# is the hub's copy of it.
MROWS=0
command -v machines_rows_on >/dev/null 2>&1 && machines_rows_on >/dev/null 2>&1 && MROWS=1
# One line per tick, not one per call: a worker that is down is down for every
# verb this tick tries, and eight identical lines say nothing the first did not.
MROW_FAIL_LOGGED=0
# machines_row <verb> <args...> — fail-open worker calls. Never changes caller rc.
machines_row() {
  [ "${MROWS:-0}" = 1 ] || return 0
  # A VERB THAT IS NOT THERE IS NOT A FAILURE (issue §1). A half-synced box has
  # no contract to call, which is the documented off state, not a worker refusal
  # — saying so would page for the flag being ahead of the sync.
  command -v "$1" >/dev/null 2>&1 || return 0
  if ! "$@" >/dev/null 2>&1; then
    if [ "${MROW_FAIL_LOGGED:-0}" = 0 ]; then
      say "machines row: $1 ${3:-} failed (worker unreachable or refused) — file is authoritative this cycle"
      MROW_FAIL_LOGGED=1
    fi
  fi
  return 0
}
# machines_row_close <machine-id> — close the row from DESTROY_* state.
# The state is computed from the rc destroy_machine actually answered with, read
# after the call and never before it: a row that says `destroyed` for a machine
# Fly refused to destroy is worse than no row at all.
machines_row_close() {
  local MID="$1" MCLOSE detail=""
  if [ "${DESTROY_GONE:-0}" = 1 ]; then MCLOSE=gone
  elif [ "${DESTROY_RC:-1}" = 0 ]; then MCLOSE=destroyed
  else MCLOSE=destroy_failed; detail="${DESTROY_ERR:-}"; fi
  machines_row machine_close "$P" "$APP" "$MID" "$MCLOSE" "$detail"
}
# <<< machines rows
# The hub half of a pool rebase (BH-486.2). Under REBASE_ON_POOL a machine in
# this pool does a rebase instead of a build, and the REAP hands its RESULT to
# mc_pool_rebase_apply (the RB-* stand-down arms call mc_pool_rebase_fail). A
# pool re-review (RR-*, BH-7635) goes to mc_pool_rereview_apply the same way,
# and its stand-down arms call mc_pool_rereview_fail.
# Type-guarded like every other lib here: a half-synced box defines nothing and
# the arm's own `command -v` miss is what reports it — one ALERTS line and a
# queue row that is never closed done — because a missing function must never read as
# "apply succeeded". No name in the lib or its guarded sub-sources
# (mc_*/_mc_*, plus the bg_*/pdg_*/rp_* and issue_close_shipped fallbacks)
# collides with one this file or its libs define (checked 2026-10-19).
# LAZY (BH-7428): the lib is ~45 files and 833 functions, 0.27 CPU s and 230
# forks per tick, and only the RB-* and RR-* arms use it. So each of those arms
# calls fp_mc_lib_load, and an idle or build-only tick never opens the file.
# The lib `exit 1`s when its mc/ modules do not load; the subshell probe keeps
# that exit from ending this tick mid-reap, and _FP_MC_LIB_TRIED stops a second
# probe in the same tick after a failure.
# shellcheck source=bin/lib/merge-conductor-lib.sh
fp_mc_lib_load() {
  command -v mc_pool_rebase_apply >/dev/null 2>&1 && return 0
  [ -z "${_FP_MC_LIB_TRIED:-}" ] || return 1
  _FP_MC_LIB_TRIED=1
  [ -r "$HARNESS/bin/lib/merge-conductor-lib.sh" ] || return 1
  ( . "$HARNESS/bin/lib/merge-conductor-lib.sh" ) >/dev/null 2>&1 </dev/null || return 1
  . "$HARNESS/bin/lib/merge-conductor-lib.sh" 2>/dev/null
}
# A builder's GitHub credential (2026-09-14, the operator: "every throughput ceiling is a
# bug"). Sourced for gh_auth_armed only — the token itself is minted per machine
# in spawn_one below, never once for the tick. Unarmed, this defines two functions
# and changes nothing.
