# shellcheck shell=bash
# bin/lib/resume-baseline.sh — BH-11155: the cost of a resumed claude leg is
# its own, not the session's. Sourced by bin/agent-call.sh, never run.
# Defining functions is its only effect at source time.
#
# WHY. A leg started with `claude --resume <sid>` writes into the same session
# transcript as the legs before it. cost_row_source read the whole transcript,
# so each leg after a resume wrote the cumulative session cost (464 of 466
# resumed pairs rose; sum minus max per session 1,801 USD in 7 days). The
# no-progress ceiling rule read the same whole-session total, so a session
# near its ceiling was stopped seconds after the resume.
#
# HOW. run_attempt reads the session's totals once, right before it starts a
# resumed leg (rsb_read). That line is the baseline. The row of the leg is the
# reading after the leg minus the baseline (rsb_delta). The no-progress rule
# gets the baseline's context tokens (rsb_tokens) and subtracts them.
#
# THE FUNCTIONS
#   rsb_read <sid> <cwd>   prints transcript-cost.sh's line for the session,
#                          with the flags cost_row_source uses. rc 1 and no
#                          output when the helper is missing, the transcript
#                          switch is off, or the read fails.
#   rsb_delta <base> <now> prints <now> with fields 1-5 (in, out, cache_read,
#                          cache_write, usd) and field 11 (sub usd) set to
#                          max(0, now - base). The other fields come from <now>.
#                          rc 1 when a line is empty.
#   rsb_tokens <line>      prints input + cache_read (the context meter's unit),
#                          or 0 when the line has no such numbers.
#   rsb_usd <line>         prints field 5 (usd) as %.6f, or nothing.

_RSB_LIB=$(cd "$(dirname "${BASH_SOURCE[0]}")" 2>/dev/null && pwd)

rsb_read() { # rsb_read <sid> <cwd>
  local sid="${1:-}" cwd="${2:-$PWD}" tcb line
  [ -n "$sid" ] || return 1
  if command -v cost_transcript_enabled >/dev/null 2>&1; then
    cost_transcript_enabled || return 1
  fi
  tcb="$_RSB_LIB/../transcript-cost.sh"
  [ -x "$tcb" ] || tcb="${HARNESS:-}/bin/transcript-cost.sh"
  [ -x "$tcb" ] || return 1
  line=$(eval "${ACCT_EXPORTS:-}"; "$tcb" "$sid" --cwd "$cwd" --price-version --subagent-usd 2>/dev/null) || return 1
  [ -n "$line" ] || return 1
  printf '%s\n' "$line"
}

rsb_delta() { # rsb_delta <base-line> <now-line>
  [ -n "${1:-}" ] && [ -n "${2:-}" ] || return 1
  awk -v b="$1" -v n="$2" 'BEGIN {
    nb = split(b, B, "|"); nn = split(n, N, "|")
    for (i = 1; i <= nn; i++) {
      v = N[i]
      if (i <= 4) {
        if (N[i] ~ /^[0-9]+$/ && B[i] ~ /^[0-9]+$/) { v = N[i] - B[i]; if (v < 0) v = 0; v = sprintf("%d", v) }
      } else if (i == 5 || i == 11) {
        if (N[i] ~ /^[0-9.]+$/ && B[i] ~ /^[0-9.]+$/) { v = N[i] - B[i]; if (v < 0) v = 0; v = sprintf("%.6f", v) }
      }
      printf "%s%s", (i > 1 ? "|" : ""), v
    }
    printf "\n"
  }'
}

rsb_tokens() { # rsb_tokens <line>
  local in cr
  IFS='|' read -r in _ cr _ <<<"${1:-}"
  case "${in}${cr}" in ''|*[!0-9]*) echo 0 ;; *) echo $(( in + cr )) ;; esac
}

rsb_usd() { # rsb_usd <line>
  local usd
  IFS='|' read -r _ _ _ _ usd _ <<<"${1:-}"
  case "$usd" in ''|*[!0-9.]*) return 1 ;; esac
  awk -v u="$usd" 'BEGIN{printf "%.6f\n", u}'
}
