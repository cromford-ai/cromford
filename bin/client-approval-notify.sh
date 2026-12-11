#!/bin/bash
# bin/client-approval-notify.sh <project> <ticket_key>
#
# BH-11645 (BH-9887 scope 3, the rest of BH-9900). The board's notify call
# (POST /webhooks/board, change approval.decided) writes a wake row of kind
# client-approval. The hub's wake loop (bin/lib/wake-class-client-approval.sh)
# launches this script once per (project, ticket key), cooled and capped.
#
# WHAT IT DOES. It finds the open C0 markers of that ticket
# (state/client-approval/<project>/*.json: v 1, ticket_id equal to the key with
# case ignored, no close, status done|sent, ca_take_due says due when poll_s
# is ignored). For at most client_approval_board.notify_max_heads of them,
# newest updated_at first, it runs bin/client-approval-take.sh in the
# foreground with CA_TAKE_NOTIFY=1. The take then ignores poll_s for that one
# run. Every other rule of the take stays: the lock, the terminal takes,
# absent_recheck_s, the worker request, publish and the hold comment.
#
# THE BOX ASSERTS NOTHING. This script writes no marker. The take script asks
# the jobs worker, the worker reads the board, and only that answer writes the
# take. A lost notify costs nothing: the conductor poll (bh-9900 fragment)
# still asks every poll_s.
#
# Log: logs/client-approval.log (`notify <key>: ...`). The lines say what was
# asked, never the answer. Exit 0 on every path but bad arguments (2).
set -uo pipefail
HARNESS="${HARNESS:-/root/harness}"
SELF="$(cd "$(dirname "$0")" && pwd)"
LIB="$SELF/lib"
[ -r "$LIB/client-approval.sh" ] || LIB="$HARNESS/bin/lib"
LOG="$HARNESS/logs/client-approval.log"
ca_log() { mkdir -p "${LOG%/*}" 2>/dev/null; printf '%s client-approval: %s\n' "$(date -u '+%F %TZ')" "$*" >> "$LOG" 2>/dev/null; }

# Code fallback of the settings row client_approval_board.notify_max_heads
# (worker/jobs/schema.d/*-bh-11645-client-approval-notify-seed.sql).
CA_NOTIFY_MAX_HEADS_DEFAULT=3

PROJ="${1:-}"; KEY="${2:-}"
bad_args() { ca_log "notify: bad arguments ($1): nothing done"; echo "usage: $0 <project> <ticket_key>" >&2; exit 2; }
[[ "$PROJ" =~ ^[A-Za-z0-9_.-]+$ ]] || bad_args project
[[ "$KEY" =~ ^[A-Za-z0-9._-]{1,48}$ ]] || bad_args ticket_key
FCS="$HARNESS/bin/fleet-conf.sh"; [ -x "$FCS" ] || FCS="$SELF/fleet-conf.sh"
SLUG=$("$FCS" "$PROJ" repo 2>/dev/null) || SLUG=""
[ -n "$SLUG" ] || bad_args "project not in fleet.conf"

# shellcheck source=bin/lib/client-approval.sh
. "$LIB/client-approval.sh" || { ca_log "notify $KEY: no lib, nothing asked"; exit 0; }
# shellcheck source=/dev/null
[ -r "$HARNESS/bin/jobs-client.sh" ] && . "$HARNESS/bin/jobs-client.sh" >/dev/null 2>&1
set +e

if ! ca_enabled "$SLUG"; then
  ca_log "notify $KEY: switch ${CA_SWITCH:-unreadable} for $SLUG, nothing asked"
  exit 0
fi
MAX_HEADS=$(ca_knob notify_max_heads "$CA_NOTIFY_MAX_HEADS_DEFAULT")
RECHECK_S=$(ca_knob absent_recheck_s "$CA_ABSENT_RECHECK_S_DEFAULT")
TAKE="$SELF/client-approval-take.sh"
MDIR="$(_ca_root)/state/client-approval/$PROJ"

# The candidates, one "<updated_at>\t<pr>\t<head>" line each. The grep is a
# cheap first pass over the C0 dir (bounded by the C0 prune); the jq select
# is the rule. ca_mark_write writes compact JSON, so the grep sees the field.
CANDS=""
if [ -d "$MDIR" ]; then
  while IFS= read -r f; do
    [ -n "$f" ] || continue
    m=$(ca_mark_read "$f") || continue
    line=$(printf '%s' "$m" | jq -r --arg k "$(printf '%s' "$KEY" | tr 'A-Z' 'a-z')" --arg p "$PROJ" '
      select((.ticket_id | type) == "string" and (.ticket_id | ascii_downcase) == $k
             and .close == null and (.status == "done" or .status == "sent")
             and (.project // $p) == $p
             and ((.pr | tostring) | test("^[0-9]{1,9}$"))
             and ((.head // "") | test("^[0-9a-fA-F]{40}$")))
      | "\(.updated_at // 0 | floor? // 0)\t\(.pr)\t\(.head)"' 2>/dev/null) || continue
    [ -n "$line" ] || continue
    ca_take_due "$m" 0 "$RECHECK_S" || continue
    CANDS+="$line"$'\n'
  done < <(grep -liF -- "\"ticket_id\":\"$KEY\"" "$MDIR"/*.json 2>/dev/null)
fi

TOTAL=$(printf '%s' "$CANDS" | grep -c .)
if [ "$TOTAL" = 0 ]; then
  ca_log "notify $KEY: no open request for this ticket (the conductor poll covers a late one)"
  exit 0
fi
N=0
while IFS=$'\t' read -r _ pr head; do
  [ -n "$pr" ] || continue
  [ "$N" -ge "$MAX_HEADS" ] && break
  N=$((N+1))
  CA_TAKE_NOTIFY=1 "$TAKE" "$PROJ" "$SLUG" "$pr" "$head" </dev/null >/dev/null 2>&1 \
    || ca_log "notify $KEY: the take of PR $pr head ${head:0:12} exited rc $?"
done < <(printf '%s' "$CANDS" | sort -t$'\t' -k1,1nr -k2,2nr)
ca_log "notify $KEY: asked $N of $TOTAL open head(s) (the take script logs each answer)"
exit 0
