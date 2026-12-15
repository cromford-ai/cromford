# shellcheck shell=bash
# bin/lib/schema-check-gate.sh — the schema check in a project build, before
# the review and the first push (BH-9928). Sourced, never run. Defining a
# function is its only effect at source time.
#
# scg_gate_note <checkout> <base>
#   Runs $HARNESS/bin/schema-check on <checkout> (ratchet against <base>) when
#   the checkout carries .schema-check/config.json, writes its output to
#   $BUILD/schema-check.txt, and sets:
#     SCG_NOTE  the paragraph rb_execute_gates appends to GATES_NOTE
#     SCG_RC    the script's rc; "na" when the project has no config
#   Returns 0 on every path and never stops the build: the review BLOCK
#   ([BLOCK red-build]) and the project's own CI step are the gates. "Could not
#   run" is never written as clean.
#
# Knobs (catalog/lanes.d/_lib.schema-check-gate.json), applied here through
# lib_env_apply schema-check-gate, fail-open:
#   SCHEMA_CHECK_TIMEOUT_S       settings row lib.schema-check-gate.schema_check_timeout_s
#   SCHEMA_CHECK_NOTE_MAX_LINES  settings row lib.schema-check-gate.schema_check_note_max_lines
# The format and the rules: docs/SCHEMA-CHECK.md.

scg_gate_note() {
  local co="${1:-.}" base="${2:-}" root="${HARNESS:-${H:-}}" out rc max to all repo
  SCG_NOTE="" SCG_RC=""
  repo=$(basename "$(cd "$co" 2>/dev/null && pwd)" 2>/dev/null)
  if [ ! -f "$co/.schema-check/config.json" ]; then
    SCG_RC=na
    SCG_NOTE="SCHEMA CHECK: not applicable to ${repo:-this repo} (no .schema-check/config.json)"
    return 0
  fi
  if [ -z "$root" ] || [ ! -x "$root/bin/schema-check" ]; then
    SCG_RC=127
    SCG_NOTE="SCHEMA CHECK: could not run (bin/schema-check missing on this box) — nothing was checked; do not read this as passed."
    return 0
  fi
  if [ "${LANE_GATE_DISABLE:-0}" != 1 ]; then
    command -v lib_env_apply >/dev/null 2>&1 || . "$root/bin/lib/lane-gate.sh" 2>/dev/null || true
    command -v lib_env_apply >/dev/null 2>&1 && { lib_env_apply schema-check-gate || true; }
  fi
  # 120 s is the fallback of settings row lib.schema-check-gate.schema_check_timeout_s
  to=${SCHEMA_CHECK_TIMEOUT_S:-120}
  case "$to" in ''|*[!0-9]*|0) to=120 ;; esac
  # 40 lines is the fallback of settings row lib.schema-check-gate.schema_check_note_max_lines
  max=${SCHEMA_CHECK_NOTE_MAX_LINES:-40}
  case "$max" in ''|*[!0-9]*|0) max=40 ;; esac
  out="${BUILD:-}"
  if [ -n "$out" ] && [ -d "$out" ]; then out="$out/schema-check.txt"; else out=$(mktemp) || return 0; fi
  if [ -n "$base" ]; then
    timeout "$to" "$root/bin/schema-check" --root "$co" --base "$base" > "$out" 2>&1
  else
    timeout "$to" "$root/bin/schema-check" --root "$co" > "$out" 2>&1
  fi
  rc=$?
  SCG_RC=$rc
  case "$rc" in
    0) SCG_NOTE="SCHEMA CHECK: clean — $(grep '^SCHEMA_CHECK: ' "$out" | tail -1)" ;;
    1) all=$(grep '^schema-check: [a-z-]*: ' "$out" | grep -vc '^schema-check: note: ')
       case "$all" in ''|*[!0-9]*) all=0 ;; esac
       SCG_NOTE="SCHEMA CHECK: RED. This is the project's required CI check and it fails on this head. Each line below is [BLOCK red-build]. Quote it in your findings; do not re-judge it. The fix is on each line; a real exception is an allow.tsv row with an owner and a reason."$'\n'"$(grep '^schema-check: [a-z-]*: ' "$out" | grep -v '^schema-check: note: ' | head -n "$max")"
       [ "$all" -gt "$max" ] && SCG_NOTE="$SCG_NOTE"$'\n'"$((all - max)) more (all $all are in schema-check.txt)."
       SCG_NOTE="$SCG_NOTE"$'\n'"$(grep '^SCHEMA_CHECK: ' "$out" | tail -1)" ;;
    *) SCG_NOTE="SCHEMA CHECK: could not run (rc=$rc) — nothing was checked; do not read this as passed:"$'\n'"$(head -5 "$out")" ;;
  esac
  [ -n "${BUILD:-}" ] && [ -d "${BUILD:-}" ] || rm -f "$out"
  return 0
}
