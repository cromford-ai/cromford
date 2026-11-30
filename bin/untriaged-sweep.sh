#!/bin/bash
# Untriaged-ticket sweep (the operator request, 2026-07-29, after the project-2 thinking-param
# outage): app-side triage can fail SILENTLY (budget cap Jul 24, API 400 Jul 29),
# and box watchers' no-change gates skip their own 1h null-verdict check. This
# hub-side sweep asks each board directly: any client-filed ticket >1h old with
# no triage verdict? One beat + one ALERTS line per ticket, ever (state-deduped).
# Cron: */30 on the hub.
set -uo pipefail
# HARNESS is overridable for the same reason bin/fly-pool-tick.sh took that
# seam: a suite that cannot point this lane at a scratch tree cannot drive the
# SHIPPED script at all, and tests/untriaged-sweep-gate-test.sh is what proves
# a stopped switch really stops every board sweep. Cron sets it nowhere, so
# the hub resolves the same /root/harness it always did.
H="${HARNESS:-/root/harness}"
. "${HARNESS:-/root/harness}/bin/lib/env-path.sh" 2>/dev/null || . "$(dirname "${BASH_SOURCE[0]}")/lib/env-path.sh" 2>/dev/null || harness_env_dir() { printf '%s\n' "${1:-${HARNESS:-/root/harness}}/env"; }; HENV=$(harness_env_dir "$H")
STATE=$H/state/untriaged-alerted.txt; touch "$STATE"
mark() { echo "$1" >> "$STATE"; }   # one key per line: <project>:<ticket id>, or <project>:field:<field>
STAMP() { date -u '+%Y-%m-%d %H:%M:%SZ'; }
sweep() { # project base token prefix — the read is bin/lib/untriaged-board-read.sh
  local P=$1 BASE=$2 TOK=$3 PFX=$4 TICKETS
  TICKETS=$(ut_inapp_untriaged "$P" "$BASE" "$TOK" "$PFX" 3600) || return 0
  [ -n "$TICKETS" ] || return 0
  while IFS=$'\t' read -r TID NUM _TS TITLE; do
    [ -n "$TID" ] || continue
    grep -q "^$P:$TID$" "$STATE" && continue
    echo "$(STAMP) [$P] ticket #$NUM untriaged >1h (app triage may be silently failing): $TITLE" >> "$H/logs/ALERTS.log"
    "$H/bin/beat.sh" "$(jq -nc --arg p "$P" --arg akey "untriaged:$P:$TID" \
      --arg l "UNTRIAGED >1h: $P #$NUM — $TITLE. App triage may be silently failing; check runtime logs / re-trigger." \
      '{kind:"fleet_alert",project:$p,akey:$akey,line:$l}')" >/dev/null 2>&1
    mark "$P:$TID"
  done <<< "$TICKETS"
}

# WHICH boards: the registry (BH-10837). A project with a board_token_env
# field (`# @project-field` lines, bin/fleet-conf.sh --projects-with-field) is
# an in-app board; its env-var names are board_base_env and board_token_env and
# its API path is the board_prefix column. No fixed project list in this file.
# The list is read here, for the env load; a failed read is reported below the
# lane gate, so a stopped lane writes nothing.
FC=""; BOARDS=""; BOARDS_OK=0
for _P in "$H/bin/fleet-conf.sh" "$(dirname "${BASH_SOURCE[0]}")/fleet-conf.sh"; do
  [ -x "$_P" ] && { FC="$_P"; break; }
done
[ -n "$FC" ] && BOARDS=$("$FC" --projects-with-field board_token_env 2>/dev/null) && BOARDS_OK=1
# Each board's API path comes through the tracker seam (tracker_board_prefix),
# never a direct fleet-conf read (tests/tracker-direct-calls-ratchet.bh-7919).
# No seam means no path: the "cannot read the registry project list" alert runs.
# shellcheck source=bin/lib/tracker.sh
. "$H/bin/lib/tracker.sh" 2>/dev/null || . "$(dirname "${BASH_SOURCE[0]}")/lib/tracker.sh" 2>/dev/null || true
declare -F tracker_board_prefix >/dev/null 2>&1 || BOARDS_OK=0

# EVERY ENV FILE FIRST, THEN THE GATE, THEN THE SWEEPS (BH-1165 review). The
# env files were once interleaved with the sweeps and the gate header sat after
# the third of them, so `harness-ctl all-off` stopped a QUARTER of this lane:
# the hub still curled three boards with each client's internal API token,
# wrote their ALERTS lines and beat for them, and only then logged
# `untriaged-sweep SKIPPED`. Each board's env file sets its own project-prefixed
# names, so loading them together hands each sweep exactly its own values.
set -a; . "$HENV/global.env" 2>/dev/null; set +a
for P in $BOARDS; do
  set -a; . "$HENV/$P.env" 2>/dev/null; set +a
done

# >>> lane gate (BH-1165) — one off-switch and one source of numbers for this
# lane. lane_gate_or_exit exits 0 when flags/all-off, flags/lane-off-untriaged-sweep
# (or a pause_flags row driving either) is set; lane_env_apply then puts this
# lane's settings rows into the environment its own ${KNOB:-default} reads use.
# Both fail OPEN: an unreachable worker leaves the lane exactly as it is today.
# It sits BELOW the env load (lane_env_apply's row would otherwise lose to
# global.env) and ABOVE every sweep (a stop must stop every board):
# sections 16 and 19 of tests/lanes-registry-test.sh hold both ends.
# Registry: catalog/lanes.json. Operator: bin/harness-ctl.sh off untriaged-sweep.
# shellcheck disable=SC1091
. "${HARNESS:-/root/harness}/bin/lib/lane-gate.sh" 2>/dev/null || true
command -v lane_gate_or_exit >/dev/null 2>&1 && lane_gate_or_exit untriaged-sweep
command -v lane_env_apply    >/dev/null 2>&1 && lane_env_apply    untriaged-sweep

# The board read (BH-2756), shared with bin/untriaged-digest.sh. Below the gate
# so a stopped switch stops before anything else loads.
# shellcheck source=bin/lib/untriaged-board-read.sh
. "${HARNESS:-/root/harness}/bin/lib/untriaged-board-read.sh" 2>/dev/null || . "$(dirname "${BASH_SOURCE[0]}")/lib/untriaged-board-read.sh" 2>/dev/null \
  || { echo "$(STAMP) [untriaged-sweep] cannot load bin/lib/untriaged-board-read.sh, no board swept" >> "$H/logs/ALERTS.log"; exit 0; }

[ "$BOARDS_OK" = 1 ] || {
  "$H/bin/alert-line.sh" "[untriaged-sweep] cannot read the registry project list (fleet-conf.sh --projects-with-field board_token_env), no board swept" >/dev/null 2>&1
  exit 0; }
[ -n "$BOARDS" ] || { echo "$(STAMP) 0 projects with board_token_env, no board swept" >> "$H/logs/untriaged-sweep.log"; exit 0; }
# bad_field <project> <field> — one ALERTS line per project and field, ever
# (the key sits in $STATE beside the ticket keys); the caller skips the project.
bad_field() {
  grep -qx "$1:field:$2" "$STATE" && return 0
  local fix="bin/registry.sh set-project-field $1 $2 <value>"
  [ "$2" = board-prefix ] && fix="bin/registry.sh add-project $1 ... --prefix <path> (the board-prefix column of its fleet.conf row)"
  "$H/bin/alert-line.sh" --project "$1" "[untriaged-sweep] project $1 has board_token_env but no valid $2 in the registry, board not swept; set it with: $fix" >/dev/null 2>&1
  mark "$1:field:$2"
}
NAME_RE='^[A-Z][A-Z0-9_]{0,63}$'
# A for loop, not `while read`: nothing a sweep runs can eat the list on stdin.
for P in $BOARDS; do
  TV=$("$FC" "$P" board_token_env 2>/dev/null) || TV=""
  BV=$("$FC" "$P" board_base_env 2>/dev/null) || BV=""
  BPR=$(tracker_board_prefix "$P" 2>/dev/null) || BPR=""
  if ! [[ "$TV" =~ $NAME_RE ]]; then bad_field "$P" board_token_env; continue; fi
  if ! [[ "$BV" =~ $NAME_RE ]]; then bad_field "$P" board_base_env; continue; fi
  if [ "${BPR#/}" = "$BPR" ]; then bad_field "$P" board-prefix; continue; fi
  sweep "$P" "${!BV:-}" "${!TV:-}" "$BPR"
done
exit 0
