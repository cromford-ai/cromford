# shellcheck shell=bash
# bin/lib/failover-cost-cap.sh — BH-11155: a vendor change that costs many
# times the first runner alerts, and over a second bound it does not run.
# Sourced by bin/agent-call.sh, never run. Defining functions is its only
# effect at source time.
#
# WHY. On 2026-11-24/25 project-3 triage on claude ended rc 1 in 3 s at 0 USD
# (447 rows). The ladder then ran Codex on the same fingerprint at 4.66 to
# 5.25 USD a call (449 calls, 18 to 20 times the claude triage median). No
# alert fired: the rung gate checked the route and the guard, never the cost.
#
# HOW. run_attempt calls fcc_gate in the rung gate when a rung already ran in
# this call (ANY_RAN) and the new runner is not the first runner that ran
# (FIRST_RAN_RUNNER). Same-vendor retries never change the runner, so they
# never reach the gate. fcc_gate compares the median rc-0 cost_usd of the stage
# on the two runners, read from the box's own logs/cost.csv (one tail, no
# network).
#
# THE KNOBS (catalog/lanes.d/_lib.failover-cost-cap.json; agent-call.sh runs
# lib_env_apply failover-cost-cap: settings row > env > registry):
#   FAILOVER_COST_ALERT_X       default 3. Over it: one warn alert per project,
#                               stage, runner and UTC day; the rung runs. 0 = off.
#   FAILOVER_COST_REFUSE_X      default 10. Over it: the rung does not run.
#                               0 = never refuse.
#   FAILOVER_COST_MIN_SAMPLES   default 5. Fewer rc-0 rows = unknown ratio.
#   FAILOVER_COST_HISTORY_ROWS  default 2000. Rows of logs/cost.csv read.
#
# THE FUNCTIONS
#   fcc_expected_usd <stage> <runner>   the median rc-0 cost_usd of the stage on
#                       the runner, %.6f. Nothing (rc 1) with too few samples
#                       or no logs/cost.csv.
#   fcc_decide <ratio|unknown> <alert_x> <refuse_x>   pure. Prints run, alert
#                       or refuse. Bounds are strict (>). unknown is alert:
#                       spend never goes unalerted, and it never refuses.
#   fcc_gate <stage> <project> <from-runner> <to-runner>   decides, sends the
#                       alert through bin/lane-alert.sh (the alert state machine
#                       keeps one open id a day; a repeat is counted, not sent),
#                       sets FCC_NOTE, FCC_RATIO and FCC_DECISION. rc 1 on
#                       refuse, else rc 0.

_fcc_int() { # _fcc_int <value> <fallback>
  case "${1:-}" in ''|*[!0-9]*) printf '%s' "$2" ;; *) printf '%s' "$((10#$1))" ;; esac
}

fcc_expected_usd() { # fcc_expected_usd <stage> <runner>
  local st="${1:-}" rn="${2:-}" csv rows min
  csv="${HARNESS:-}/logs/cost.csv"
  [ -n "${HARNESS:-}" ] && [ -r "$csv" ] || return 1
  # Fallback 2000: settings row lib.failover-cost-cap.failover_cost_history_rows.
  rows=$(_fcc_int "${FAILOVER_COST_HISTORY_ROWS:-2000}" 2000)
  # Fallback 5: settings row lib.failover-cost-cap.failover_cost_min_samples.
  min=$(_fcc_int "${FAILOVER_COST_MIN_SAMPLES:-5}" 5)
  [ "$min" -ge 1 ] || min=1
  # Columns 4 stage, 5 runner, 7 rc, 13 cost_usd. None of the first 13 is
  # quoted by cost_csv_field, so a plain comma split reads them.
  tail -n "$rows" "$csv" 2>/dev/null | awk -F, -v st="$st" -v rn="$rn" -v min="$min" '
    $4 == st && $5 == rn && $7 == "0" && $13 ~ /^[0-9]+(\.[0-9]+)?$/ { v[++n] = $13 + 0 }
    END {
      if (n < min) exit 1
      for (i = 2; i <= n; i++) { x = v[i]; j = i - 1; while (j >= 1 && v[j] > x) { v[j+1] = v[j]; j-- } v[j+1] = x }
      m = (n % 2) ? v[(n+1)/2] : (v[n/2] + v[n/2+1]) / 2
      printf "%.6f\n", m
    }'
}

fcc_decide() { # fcc_decide <ratio|unknown> <alert_x> <refuse_x>
  local r="${1:-unknown}" ax rx
  ax=$(_fcc_int "${2:-}" 3); rx=$(_fcc_int "${3:-}" 10)
  [ "$ax" -gt 0 ] || { echo run; return 0; }
  case "$r" in ''|*[!0-9.]*) echo alert; return 0 ;; esac
  awk -v r="$r" -v ax="$ax" -v rx="$rx" 'BEGIN {
    if (rx > 0 && r + 0 > rx + 0) print "refuse"
    else if (r + 0 > ax + 0) print "alert"
    else print "run"
  }'
}

fcc_gate() { # fcc_gate <stage> <project> <from-runner> <to-runner>
  local st="${1:-}" pj="${2:-}" from="${3:-}" to="${4:-}" ax rx ef et dec alerted=0 la
  FCC_NOTE=""; FCC_RATIO=unknown; FCC_DECISION=run
  # Fallback 3: settings row lib.failover-cost-cap.failover_cost_alert_x.
  ax=$(_fcc_int "${FAILOVER_COST_ALERT_X:-3}" 3)
  # Fallback 10: settings row lib.failover-cost-cap.failover_cost_refuse_x.
  rx=$(_fcc_int "${FAILOVER_COST_REFUSE_X:-10}" 10)
  [ "$ax" -gt 0 ] || return 0
  ef=$(fcc_expected_usd "$st" "$from" 2>/dev/null) || ef=""
  et=$(fcc_expected_usd "$st" "$to" 2>/dev/null) || et=""
  if [ -n "$ef" ] && [ -n "$et" ]; then
    FCC_RATIO=$(awk -v a="$et" -v b="$ef" 'BEGIN{ if (b + 0 <= 0) exit 1; printf "%.2f", a / b }' 2>/dev/null) || FCC_RATIO=unknown
  fi
  dec=$(fcc_decide "$FCC_RATIO" "$ax" "$rx")
  FCC_DECISION="$dec"
  if [ "$dec" != run ]; then
    alerted=1
    la="${HARNESS:-}/bin/lane-alert.sh"
    if [ -n "${HARNESS:-}" ] && [ -x "$la" ]; then
      HARNESS="$HARNESS" "$la" --severity warn --id "failover-cost:$pj:$st:$to:$(date -u +%F)" failover-cost \
        "[$pj] $st: vendor change $from -> $to at ${FCC_RATIO}x the $from cost per call (expected \$${et:-?} vs \$${ef:-?}; alert over ${ax}x, refuse over ${rx}x) — $( [ "$dec" = refuse ] && echo 'REFUSED, nothing was called on this rung' || echo 'the rung runs')" \
        >/dev/null 2>&1 || true
    fi
  fi
  FCC_NOTE="failover=$from>$to:ratio=$FCC_RATIO:alert=$alerted"
  [ "$dec" = refuse ] && return 1
  return 0
}
