#!/bin/bash
# bin/ticket-lease.sh — BH-10647: take, renew, give back or read the ticket
# custody lease from a session that is not the pool (a Mac session). The lease
# is the same row the pool claims before it spawns (BH-9554 ticket_custody,
# docs/CUSTODY.md), so while a Mac session holds it the pool skips the ticket
# with a LEASE_HELD line, and while the pool holds it this script answers rc 9.
#
# Usage:
#   bin/ticket-lease.sh claim   <project> <KEY> [--lane L] [--lease-s N]
#   bin/ticket-lease.sh renew   <project> <KEY> [--lane L] [--lease-s N]
#   bin/ticket-lease.sh release <project> <KEY> [--lane L] [--next ACTION]
#   bin/ticket-lease.sh who     <project> <KEY>
#
#   --lane     the lane that holds the lease; default mac
#   --lease-s  the lease in seconds; absent = the settings row custody.lease_s
#   --next     the next action for the custodian on release; default wait
#
# claim takes state building, next action reoffer (the pool's claim).
#
# Output, one line on stdout:
#   claim   rc 0  LEASE_TAKEN <KEY> <lane> <until>
#   renew   rc 0  LEASE_RENEWED <KEY> <lane> <until>
#   release rc 0  LEASE_RELEASED <KEY> <lane> next=<action>
#   claim   rc 9  LEASE_HELD <owner> <until>
#   renew, release rc 9  LEASE_NOT_OWNER <owner> <until>
#   who     rc 0  OWNER <owner|none> until=<until|-> owned=<true|false> state=<state>
#   any verb rc 2 OWNER none  (no custody row for this ticket)
#
# Exit code = the jobs client's custody rc: 0 done, 9 refused, 2 no row,
# 1 the jobs DB did not answer (the client writes one alert line), 3 bad
# arguments (one usage line on stderr, no request).
#
# It runs bin/jobs-client.sh next to it, so it works from a Mac checkout of
# this repo. The client finds JOBS_URL and HARNESS_SECRET as it always does.
set -uo pipefail

ROOT=$(cd "$(dirname "$0")/.." && pwd) || exit 1
export HARNESS="${HARNESS:-$ROOT}"

usage() {
  echo "usage: ticket-lease.sh claim|renew|release|who <project> <KEY> [--lane L] [--lease-s N] [--next ACTION]" >&2
  exit 3
}

VERB="${1:-}"
case "$VERB" in claim|renew|release|who) ;; *) usage ;; esac
[ $# -ge 3 ] && [ -n "${2:-}" ] && [ -n "${3:-}" ] || usage
PROJ="$2"; KEY="$3"; shift 3
LANE=mac; LEASE=""; NEXT=wait
while [ $# -gt 0 ]; do
  [ $# -ge 2 ] && [ -n "$2" ] || usage
  case "$1:$VERB" in
    --lane:claim|--lane:renew|--lane:release) LANE="$2" ;;
    --lease-s:claim|--lease-s:renew) [[ $2 =~ ^[0-9]{1,9}$ ]] || usage; LEASE="$2" ;;
    --next:release) NEXT="$2" ;;
    *) usage ;;
  esac
  shift 2
done

# word <jq filter> — one printable word from the answer, or `-`.
word() {
  local v
  v=$(jq -r "$1 // \"-\"" <<<"$OUT" 2>/dev/null | head -n 1 | tr -cd '[:alnum:]._:-' | cut -c1-80)
  printf '%s' "${v:--}"
}

ARGS=()
case "$VERB" in
  claim)   ARGS=(claim "$PROJ" "$KEY" "$LANE" building reoffer --evidence "ticket-lease $LANE") ;;
  renew)   ARGS=(renew "$PROJ" "$KEY" "$LANE") ;;
  release) ARGS=(release "$PROJ" "$KEY" "$LANE" "$NEXT" --evidence "ticket-lease $LANE") ;;
  who)     ARGS=(row "$PROJ" "$KEY") ;;
esac
[ -n "$LEASE" ] && ARGS+=(--lease-s "$LEASE")

RC=0
OUT=$(bash "$ROOT/bin/jobs-client.sh" custody "${ARGS[@]}") || RC=$?

case "$RC:$VERB" in
  0:claim)   echo "LEASE_TAKEN $KEY $LANE $(word .row.lease_expires_at)" ;;
  0:renew)   echo "LEASE_RENEWED $KEY $LANE $(word .row.lease_expires_at)" ;;
  0:release) echo "LEASE_RELEASED $KEY $LANE next=$(word .row.next_action)" ;;
  0:who)
    o=$(word .row.owner_lane); [ "$o" = - ] && o=none
    echo "OWNER $o until=$(word .row.lease_expires_at) owned=$(word "(.owned|tostring)") state=$(word .row.state)" ;;
  9:claim)   echo "LEASE_HELD $(word .owner_lane) $(word .lease_expires_at)" ;;
  9:*)       echo "LEASE_NOT_OWNER $(word .owner_lane) $(word .lease_expires_at)" ;;
  2:*)       echo "OWNER none" ;;
esac
exit "$RC"
