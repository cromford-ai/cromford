# shellcheck shell=bash
# bin/merge-conductor.d/bh-9900-client-approval-take.sh - THE CONDUCTOR POLLS
# THE CLIENT'S ANSWER FOR A HEAD CLIENT MODE WITHHOLDS (BH-9900, BH-9887 slice
# C1). Sourced by bin/merge-conductor.sh (the BH-7453 fragment block).
#
# mc_ca_take <owner/repo> <num> <head> <marker-file> — mc_ca_withheld
# (bin/merge-conductor.d/bh-9887-client-approval.sh) calls it on a head that
# la_decide still withholds (rc 1, actions=1) once the head's approval request
# is settled. It reads pr_worker's P (project) and KILL. When ca_take_due
# (bin/lib/client-approval.sh) says a take is due (a request the board took,
# no terminal take, the last take older than client_approval_board.poll_s), it
# spawns ONE detached bin/client-approval-take.sh <project> <slug> <pr> <head>
# and writes one `client-approval take spawned` line. That line says only
# STARTED: the child asks the jobs worker, which reads the board. The child is
# setsid, has no stdin and closes fds 6-9; it dedupes itself with flock -n.
# Once the approval clears the hold, la_decide is rc 0 and the poll stops by
# itself. The kill switch: a WOULD line, no spawn. Always rc 0.
# shellcheck source=bin/lib/client-approval.sh
[ -r "$H/bin/lib/client-approval.sh" ] && . "$H/bin/lib/client-approval.sh"

mc_ca_take() {
  local slug="${1:-}" num="${2:-}" head="${3:-}" mark="${4:-}" proj="${P:-}" root m poll absent
  command -v ca_take_due >/dev/null 2>&1 || return 0
  [ -n "$proj" ] && [ -n "$slug" ] && [ -n "$num" ] && [ -n "$head" ] && [ -n "$mark" ] || return 0
  m=$(ca_mark_read "$mark") || return 0
  poll=$(ca_knob poll_s "$CA_POLL_S_DEFAULT")
  absent=$(ca_knob absent_recheck_s "$CA_ABSENT_RECHECK_S_DEFAULT")
  ca_take_due "$m" "$poll" "$absent" || return 0
  if [ "${KILL:-0}" = 1 ]; then
    mc_log "$slug#$num WOULD spawn a client-approval take for ${head:0:8} (kill switch: nothing asked)"
    return 0
  fi
  root=$(_ca_root)
  [ -x "$root/bin/client-approval-take.sh" ] || { mc_log "$slug#$num client-approval: bin/client-approval-take.sh missing, no take"; return 0; }
  mkdir -p "$root/logs" 2>/dev/null
  ( HARNESS="$root" setsid "$root/bin/client-approval-take.sh" "$proj" "$slug" "$num" "$head" \
      </dev/null >>"$root/logs/client-approval.log" 2>&1 9>&- 8>&- 7>&- 6>&- & ) 2>/dev/null
  mc_log "client-approval take spawned for $slug#$num@${head:0:8}"
  return 0
}
