# >>> pool cap rounds alert (BH-11442)
# pool_cap_rounds_alert — the reap's CAPPED arm (pool_stage_reoffer, fragment
# 3300) calls it once per capped round. Reads the reap's P, KEY and HARNESS.
#
# It counts this key's hub build dirs, $HARNESS/builds/pool-<P>-<KEY>-<stamp>
# (the current $LOCAL is one of them), whose RESULT line 1 is a CAPPED line.
# When that count EQUALS the knob, it writes ONE alert line with the summed
# cost of those rounds: column 13 (cost_usd) of each dir's cost.csv, the
# bin/lib/builder-direct.sh reader. The exact-equal rule is the dedup: the
# next cap is count N+1 and writes nothing, and a key already past N writes
# nothing. The --id akey dedups a repeat of the same count.
#
# The alert stops nothing: no queue row, counter or state file is read or
# written here, and it returns 0 on every path.
#
# Knob: POOL_CAP_ALERT_ROUNDS (row lane.fly-pool.<p>.pool_cap_alert_rounds,
# catalog/lanes.d/fly-pool.knobs.d/). 4 is the documented fallback of that
# row; a value that is not a whole number falls back to 4; 0 is off.
pool_cap_rounds_alert() {
  local at="${POOL_CAP_ALERT_ROUNDS:-4}" d l n=0 m=0 sum
  local -a dirs=()
  [[ "$at" =~ ^[0-9]+$ ]] || at=4
  [ "$at" -ge 1 ] || return 0
  { [ -n "${HARNESS:-}" ] && [ -n "${P:-}" ] && [ -n "${KEY:-}" ]; } || return 0
  for d in "$HARNESS/builds/pool-$P-$KEY-"[0-9]*; do
    [ -d "$d" ] || continue
    l=$(head -1 "$d/RESULT" 2>/dev/null)
    case "$l" in CAPPED|"CAPPED "*) dirs+=("$d") ;; *) continue ;; esac
  done
  n=${#dirs[@]}
  [ "$n" = "$at" ] || return 0
  sum=0
  for d in "${dirs[@]}"; do
    [ -f "$d/cost.csv" ] || continue
    m=$((m + 1))
    sum=$(awk -F, -v s="$sum" 'NR > 1 { s += $13 } END { printf "%.4f", s }' "$d/cost.csv" 2>/dev/null) || sum=0
  done
  sum=$(awk -v s="$sum" 'BEGIN { printf "%.2f", s }')
  HARNESS="$HARNESS" "$HARNESS/bin/alert-line.sh" --id "pool-cap-rounds-$P-$KEY" --project "$P" \
    "[pool/$P] $KEY: $n capped rounds, \$$sum summed cost ($m of $n rounds had a cost.csv). The cap stops nothing; the ticket is re-offered as before (BH-11442)." >/dev/null 2>&1 || true
  return 0
}
# <<< pool cap rounds alert
