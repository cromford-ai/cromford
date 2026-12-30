#!/bin/bash
# shellcheck shell=bash
# bin/lib/cli-end-reason.sh — the claude CLI's own end reason for a call that
# exited non-zero, as one cost-row note field. Sourced by bin/agent-call.sh,
# never run.
#
# WHY. In the week to 2026-11-28, 131 execute rows with rc 1 cost $742.07, and
# $506.82 of it had no stored cause: agent-call kept the CLI rc and the usage,
# and dropped the envelope's .subtype / .is_error and the stderr file. This lib
# keeps the cause on the row, so a later read can group the spend by it
# (GET /api/metrics/rc-spend reads the `end=` field). See
# docs/notes/2026-11-28-BH-10764-rc1-spend.md.
#
# cer_note <envelope.json> <stderr-file> <rc>
#   Prints `end=<subtype|none>/<is_error 0|1|->/<err1>`, and nothing when rc
#   is 0 or empty.
#   subtype   the envelope's .subtype, "none" when there is no envelope or no
#             subtype.
#   is_error  1 or 0 from the envelope's .is_error, "-" when it is absent.
#   err1      the first non-empty line of the stderr file, else the envelope's
#             .result when .is_error is true, else "-". Scrubbed (tokens and
#             email addresses), `;` `,` `=` and control characters folded to a
#             space, cut to CLI_END_ERR_MAX characters.
#   Pure jq and shell, no network. Always returns 0: it never fails the caller.
#
# Knob: CLI_END_ERR_MAX (int, default 120). The settings row is
# lib.cli-end-reason.cli_end_err_max (catalog/lanes.d/_lib.cli-end-reason.json).

_cer_root() { printf '%s' "${HARNESS:-${H:-}}"; }

# _cer_scrub — stdin -> stdout. bin/transcript-scrub.sh when this box has it
# (the env-value layer plus the token shapes); the token shapes inline when it
# does not. Email addresses are masked in both cases.
_cer_scrub() {
  local root s
  root=$(_cer_root)
  s="${root:+$root/bin/transcript-scrub.sh}"
  if [ -n "$s" ] && [ -x "$s" ]; then
    "$s" 2>/dev/null
  else
    sed -E \
      -e 's/([Bb]earer|BEARER)[[:space:]]+[A-Za-z0-9._~+/=-]{8,}/\1 [REDACTED]/g' \
      -e 's/sk-[A-Za-z0-9_-]{16,}/[REDACTED]/g' \
      -e 's/(gh[pousr]_)[A-Za-z0-9]{20,}/\1[REDACTED]/g' \
      -e 's/eyJ[A-Za-z0-9_-]{10,}\.[A-Za-z0-9_-]{10,}\.[A-Za-z0-9_-]{6,}/[REDACTED]/g' 2>/dev/null
  fi | sed -E 's/[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\.[A-Za-z]{2,}/[EMAIL]/g' 2>/dev/null
}

cer_note() {
  local env="${1:-}" errf="${2:-}" rc="${3:-}" sub="none" ie="-" err="" max
  case "$rc" in ''|0) return 0 ;; esac
  # The fallback 120 names its row: lib.cli-end-reason.cli_end_err_max.
  max="${CLI_END_ERR_MAX:-120}"
  case "$max" in ''|*[!0-9]*) max=120 ;; esac
  [ "$max" -ge 1 ] 2>/dev/null || max=120
  if [ -n "$env" ] && [ -s "$env" ]; then
    local s i
    s=$(jq -r 'if type == "object" then (.subtype // empty) else empty end' "$env" 2>/dev/null | head -1)
    i=$(jq -r 'if type == "object" and (.is_error | type) == "boolean" then (if .is_error then 1 else 0 end) else empty end' "$env" 2>/dev/null | head -1)
    s=$(printf '%s' "$s" | tr -cd 'A-Za-z0-9_.:-' | cut -c1-40)
    [ -n "$s" ] && sub="$s"
    case "$i" in 0|1) ie="$i" ;; esac
  fi
  if [ -n "$errf" ] && [ -r "$errf" ]; then
    err=$(grep -m1 -v '^[[:space:]]*$' "$errf" 2>/dev/null)
  fi
  if [ -z "$err" ] && [ "$ie" = 1 ]; then
    err=$(jq -r '.result // empty | tostring' "$env" 2>/dev/null | grep -m1 -v '^[[:space:]]*$')
  fi
  if [ -n "$err" ]; then
    err=$(head -1 <<<"$err" | _cer_scrub | head -1 \
      | tr ';,=\t\r' '     ' | tr -d '"' | tr -s ' ' | sed -E 's/^ +//; s/ +$//' | cut -c1-"$max")
  fi
  [ -n "$err" ] || err="-"
  printf 'end=%s/%s/%s' "$sub" "$ie" "$err"
  return 0
}

# cer_success_rc1 <envelope.json> <rc>
#   True (0) only when rc is exactly 1 AND the envelope is an object with
#   subtype "success", is_error false and a non-empty .result. That is a
#   session the CLI itself reports as finished, which still exited 1. In the
#   week to 2026-11-28 that shape (groups 1, 3, 5, 6, 8 of the BH-10764 note)
#   cost $506.82, and agent-call routed each one as a failed call: the claude
#   ladder re-bought the whole session on the next model family. The caller
#   records such a call as finished (rc 0, `cli_rc=1` on the note).
#   False (1) on any other input: no envelope, bad JSON, is_error true, any
#   other subtype, an empty result, any rc that is not 1.
cer_success_rc1() {
  local env="${1:-}" rc="${2:-}"
  [ "$rc" = 1 ] || return 1
  [ -n "$env" ] && [ -s "$env" ] || return 1
  jq -e 'type == "object" and .subtype == "success" and .is_error == false
         and ((.result // "") | type == "string" and length > 0)' "$env" >/dev/null 2>&1
}

# cer_stopped_done <envelope.json> <rc> <marker 0|1> <ere>
#   True (0) when a call that was STOPPED had already finished its answer
#   (BH-12040): the caller named the last line of a finished answer (<ere>, env
#   AGENT_CALL_DONE_RE of bin/agent-call.sh), the call ended on a timeout or a
#   kill (rc 124, 137, 143) or on a stop of the harness (<marker> 1), the
#   envelope is a success with is_error false and a string result, and the last
#   non-empty line of that result matches <ere>. A verdict with more text after
#   it can be cut text, so it is not finished. False (1) on any other input.
cer_stopped_done() {
  local env="${1:-}" rc="${2:-}" marker="${3:-0}" ere="${4:-}" last
  [ -n "$ere" ] || return 1
  case "$rc" in 124|137|143) ;; *) [ "$marker" = 1 ] || return 1 ;; esac
  [ -n "$env" ] && [ -s "$env" ] || return 1
  last=$(jq -r 'if type == "object" and .subtype == "success" and .is_error == false and (.result | type) == "string"
                then .result else empty end' "$env" 2>/dev/null | tr -d '\r' | awk 'NF { l = $0 } END { print l }')
  [ -n "$last" ] || return 1
  grep -qE -- "$ere" <<<"$last" 2>/dev/null
}

# cer_rc1_as_finished_on — the switch for cer_success_rc1's caller. Knob
# CLI_RC1_AS_FINISHED (0 or 1). The fallback 1 names its row:
# lib.cli-end-reason.cli_rc1_as_finished. Any value that is not 0 reads as 1.
cer_rc1_as_finished_on() {
  [ "${CLI_RC1_AS_FINISHED:-1}" != 0 ]
}
