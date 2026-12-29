#!/bin/bash
# bin/lib/assign-gate.sh — may this ticket start a build, by its assignee?
# (BH-8921, docs/HOSTED-BOARD-AGENTS.md)
#
# On a hosted board whose project has a builder agent, only a ticket assigned to
# a builder agent starts a build. bin/triage-gate.sh owns that rule; this lib asks
# it for the launch (bin/lib/rb/gates.sh) and the pool spawn (bin/fly-pool.sh).
# Both picks of bin/fly-dispatch.sh ask the whole gate instead, through
# bin/lib/dispatch-court.sh, with the same exemption for repair rows (BH-12021).
#
# assign_refused <project> <ticket-id> [KEY] — rc 0 only when the gate answers
# exactly `BLOCKED not-assigned-to-builder` to --assigned, the mode that no other
# reason (a harness comment, waitingOn, the verdict) can hide; rc 1 on every other answer and on a
# read that failed, so the caller goes on as before. A hosted-board ticket id is a
# UUID: any other id makes no call. Rebase and repair rows (RB-, RR-, LR-, CP-,
# OG-, FXR-) belong to a PR that is open already and are never refused.
assign_refused() {
  local p="${1:-}" t="${2:-}" g bin="${BIN:-}"
  case "${3:-}" in RB-*|RR-*|LR-*|CP-*|OG-*|FXR-*-*) return 1 ;; esac
  [[ "$t" =~ ^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$ ]] || return 1
  [ -n "$bin" ] || bin="${HARNESS:-${H:-}}/bin"
  g=$("$bin/triage-gate.sh" "$p" --assigned "$t" 2>/dev/null </dev/null) || return 1
  [ "$g" = "BLOCKED not-assigned-to-builder" ]
}
