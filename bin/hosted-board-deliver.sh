#!/bin/bash
# bin/hosted-board-deliver.sh — HUB, every minute (BH-8923, BH-7913.6): drain
# the hosted board's outgoing webhook deliveries.
#
# One POST /api/hosted-board-webhooks/drain through bin/jobs-client.sh. The
# worker does the work (worker/jobs/src/lib/hosted-board-webhooks.js drainDue):
# it reads the due rows (idx_hosted_board_deliveries_due), claims each one with a
# compare on next_at, sends the claimed rows signed, and records delivered, a
# retry with backoff, or dead. Every knob of the send (retries, backoff,
# timeout, rows per drain, claim lease) is a settings row read in the worker
# (hosted_board.webhook_*).
#
# THE CLIENT LIMIT. The worker answers after its sends end, and a receiver that
# hangs holds a send for hosted_board.webhook_timeout_ms. So the drain call
# waits HOSTED_BOARD_WEBHOOK_TIMEOUT_S (default 130 s, above the 120 s lease
# hosted_board.webhook_claim_s that bounds one drain), not the client's 8 s,
# and does not retry: a second drain would find the rows claimed. Two runs can
# overlap; the claim keeps a row in one of them.
#
# The answer is {due, claimed, delivered, retried, dead:[{id, project,
# webhookId, host, attempts}]}. `dead` lists every dead delivery whose alert is
# not confirmed, so an answer that is lost loses no alert: the next drain names
# the row again. For each one this lane writes ONE alert line, then confirms the
# ids with POST /api/hosted-board-webhooks/dead-alerted:
#   bin/alert-line.sh --id hosted-board-webhook-dead-<delivery id> --project <p>
#     "<p>: webhook delivery <id> to <host> is dead after <n> attempts"
# The --id makes a repeat of the same id one alert row (a confirm that failed).
#
# Before the drain it runs bin/hosted-board-pr-link.sh --deferred: the merged PR
# links that waited for a green production deploy, and the PR-link moves that
# were over the wake loop's per-drain cap. With this lane off they wait too.
#
# Log: logs/hosted-board-deliver.log, one line per run:
#   due=<n> claimed=<n> delivered=<n> retried=<n> dead=<n>
# or one `drain failed rc=<rc> http=<code>` line when the worker does not answer
# 2xx. That path exits 0 with no alert: the rows stay pending and the next
# minute drains them. A long worker outage is alerted by the lanes that depend
# on the worker, so this call runs with JOBS_ALERT=0.
#
# Off: bin/harness-ctl.sh off hosted-board-deliver (flags/lane-off-hosted-board-deliver
# or its settings row). Registry: catalog/lanes.d/hosted-board-deliver.json.
# Cron: cron/lanes/790-hosted-board-deliver.cron, behind the hub lease.
# Doc: docs/HOSTED-BOARD-WEBHOOKS.md. Every path exits 0.
set -uo pipefail
H="${HARNESS:-/root/harness}"

# >>> lane gate. Registry: catalog/lanes.json. Operator: bin/harness-ctl.sh off hosted-board-deliver.
# shellcheck disable=SC1091
. "$H/bin/lib/lane-gate.sh" 2>/dev/null || true
command -v lane_gate_or_exit >/dev/null 2>&1 && lane_gate_or_exit hosted-board-deliver
command -v lane_env_apply    >/dev/null 2>&1 && lane_env_apply    hosted-board-deliver
# <<< lane gate
# shellcheck source=bin/lib/lane-switch.sh
. "$H/bin/lib/lane-switch.sh" 2>/dev/null || true
command -v lane_switch >/dev/null 2>&1 || lane_switch() { [ -f "$H/flags/$1" ]; }   # no lib: the file
lane_switch lane-off-hosted-board-deliver && exit 0

LOG="$H/logs/hosted-board-deliver.log"
mkdir -p "$H/logs" 2>/dev/null
# The fleet-standard STAMP/log/say/die (estate-limits helper-def, BH-10657).
# shellcheck source=bin/lib/std/log.sh
. "$H/bin/lib/std/log.sh" 2>/dev/null || exit 0

# shellcheck source=bin/jobs-client.sh
. "$H/bin/jobs-client.sh" 2>/dev/null
declare -F _jobs_req >/dev/null 2>&1 || { say "drain failed: no jobs client"; exit 0; }

"$H/bin/hosted-board-pr-link.sh" --deferred >/dev/null 2>&1

# fallback 130: settings row lane.hosted-board-deliver.hosted_board_webhook_timeout_s
CT="${HOSTED_BOARD_WEBHOOK_TIMEOUT_S:-130}"
case "$CT" in ''|*[!0-9]*|0) CT=130 ;; esac
ST=$(mktemp "${TMPDIR:-/tmp}/hbd-status.XXXXXX" 2>/dev/null) || ST=/dev/null
OUT=$(JOBS_ALERT=0 JOBS_TIMEOUT="$CT" JOBS_RETRIES=0 JOBS_STATUS_FILE="$ST" _jobs_req POST /api/hosted-board-webhooks/drain '{}'); RC=$?
HTTP=$(sed -n 's/^http=//p' "$ST" 2>/dev/null | head -1)
[ "$ST" = /dev/null ] || rm -f "$ST"
if [ "$RC" -ne 0 ] || ! jq -e 'type == "object" and (.dead | type == "array")' >/dev/null 2>&1 <<<"$OUT"; then
  say "drain failed rc=$RC http=${HTTP:--}; rows stay pending, the next run retries"
  exit 0
fi

DEAD=$(jq -r '.dead | length' <<<"$OUT")
ALERTED=()
while IFS=$'\t' read -r id project host attempts; do
  [ -n "$id" ] || continue
  "$H/bin/alert-line.sh" --id "hosted-board-webhook-dead-$id" --project "$project" \
    "$project: webhook delivery $id to $host is dead after $attempts attempts" >/dev/null 2>&1 && ALERTED+=("$id")
done < <(jq -r '.dead[] | [(.id // ""), (.project // "-"), (.host // "-"), (.attempts // "-" | tostring)] | @tsv' <<<"$OUT")
if [ "${#ALERTED[@]}" -gt 0 ]; then
  JOBS_ALERT=0 _jobs_req POST /api/hosted-board-webhooks/dead-alerted \
    "$(jq -cn '{ids: $ARGS.positional}' --args "${ALERTED[@]}")" >/dev/null \
    || say "dead alerts not confirmed; the next run names them again"
fi

say "$(jq -r '"due=\(.due // 0) claimed=\(.claimed // 0) delivered=\(.delivered // 0) retried=\(.retried // 0)"' <<<"$OUT") dead=$DEAD"
exit 0
