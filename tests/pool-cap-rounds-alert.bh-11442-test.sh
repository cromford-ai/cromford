#!/bin/bash
# tests/pool-cap-rounds-alert.bh-11442-test.sh — BH-11442 item 4, the hub side:
# when a key reaches N capped rounds (knob POOL_CAP_ALERT_ROUNDS, default 4)
# the reap writes ONE alert line with the summed cost of those rounds. The alert
# stops nothing: no queue row, counter or state file is touched.
#
# PINNED:
#   N1  rounds 1-3 write no line; the 4th writes exactly 1 line, with the
#       --id pool-cap-rounds-<p>-<KEY> and the summed cost $12.50
#       (2.00 + 3.50 + 3.00 + 4.00, column 13 of each round's cost.csv);
#       QROW is never called.
#   N2  the 5th writes none; a key at 69 caps writes none.
#   N3  dirs of BH-905010 do not count for BH-90501.
#   N4  a GATE_RED dir and a PR_CREATED dir of the same key do not count.
#   N5  POOL_CAP_ALERT_ROUNDS=0 is off: none at 4.
#   N6  a capped dir with no cost.csv: the line says `3 of 4 rounds had a cost.csv`.
#   N7  POOL_CAP_ALERT_ROUNDS=abc falls back to 4.
#   W1  the render bin/fly-pool.sh calls pool_cap_rounds_alert inside
#       pool_stage_reoffer, and holds the function.
# Run from anywhere: bash tests/pool-cap-rounds-alert.bh-11442-test.sh   (exit 0 = pass)
set -uo pipefail
. "$(dirname "$0")/lib/scratch.sh" || exit 1
DIR=$(cd "$(dirname "$0")/.." && pwd)
PASS=0; FAIL=0
ok(){ PASS=$((PASS+1)); }
bad(){ FAIL=$((FAIL+1)); echo "FAIL: $1"; }
FRAG="$DIR/config/fly-pool.d/3365-bh-11442-cap-rounds-alert.sh"
[ -r "$FRAG" ] && ok || bad "N0: config/fly-pool.d/3365-bh-11442-cap-rounds-alert.sh is missing"

H="$T/hub"; mkdir -p "$H/bin" "$H/builds"
printf '#!/bin/bash\nprintf "%%s\\n" "$*" >> "%s/alerts.log"\n' "$T" > "$H/bin/alert-line.sh"; chmod +x "$H/bin/alert-line.sh"
SEQ=0
# mkround <key> <result line> [cost|none] -> a hub build dir, its path in ML
# (no subshell: SEQ must advance so each round has its own stamp)
mkround() {
  SEQ=$((SEQ+1)); local d; d="$H/builds/pool-cromford-$1-2026120510$(printf '%02d' "$SEQ")"
  mkdir -p "$d"; printf '%s\n' "$2" > "$d/RESULT"
  if [ "${3:-none}" != none ]; then
    printf 'ts,stage,project,key,model,runner,in,out,cache_r,cache_w,secs,rc,cost_usd,extra\n' > "$d/cost.csv"
    printf 'x,execute,cromford,%s,m,r,1,1,0,0,10,0,%s,e\n' "$1" "$3" >> "$d/cost.csv"
  fi
  ML="$d"
}
# reap <key> <local dir> [VAR=val ...] — the reap's call, as the CAPPED arm makes it.
reap() {
  local k="$1" l="$2"; shift 2
  ( HARNESS="$H"; P=cromford; KEY="$k"; LOCAL="$l"
    [ "$#" -gt 0 ] && export "$@"
    QROW() { echo "QROW $*" >> "$T/qrow.log"; }
    say() { :; }
    . "$FRAG"; pool_cap_rounds_alert; echo "rc=$?" >> "$T/rc.log" )
}
lines() { grep -c "pool-cap-rounds-cromford-$1\b" "$T/alerts.log" 2>/dev/null || true; }
: > "$T/alerts.log"; : > "$T/qrow.log"; : > "$T/rc.log"

# N1, N2: one key, five capped rounds.
K=BH-90501; i=0
for c in 2.00 3.50 3.00 4.00 1.00; do
  i=$((i+1)); mkround "$K" "CAPPED stage=execute after=730${i}s" "$c"; L=$ML; reap "$K" "$L"
  n=$(lines "$K")
  case "$i" in
    1|2|3) [ "$n" = 0 ] && ok || bad "N1: round $i must write no line (got $n)" ;;
    4) [ "$n" = 1 ] && ok || bad "N1: the 4th capped round writes exactly 1 line (got $n)" ;;
    5) [ "$n" = 1 ] && ok || bad "N2: the 5th capped round writes none (lines now $n)" ;;
  esac
done
A=$(grep "pool-cap-rounds-cromford-$K" "$T/alerts.log" | head -1)
case "$A" in *"--id pool-cap-rounds-cromford-$K --project cromford"*) ok ;; *) bad "N1: --id and --project: '$A'" ;; esac
case "$A" in *"$K: 4 capped rounds, \$12.50 summed cost (4 of 4 rounds had a cost.csv)"*) ok ;; *) bad "N1: count and summed cost \$12.50: '$A'" ;; esac
case "$A" in *"stops nothing"*) ok ;; *) bad "N1: the line says the cap stops nothing: '$A'" ;; esac
[ ! -s "$T/qrow.log" ] && ok || bad "N1: the alert moves no queue row: $(cat "$T/qrow.log")"
[ "$(grep -cv '^rc=0$' "$T/rc.log")" = 0 ] && ok || bad "N1: pool_cap_rounds_alert returns 0 always: $(cat "$T/rc.log")"
# N2b: a key with 69 caps writes none.
K=BH-90502; for i in $(seq 1 69); do mkround "$K" "CAPPED stage=execute after=7300s" 1.00; L=$ML; done
reap "$K" "$L"; [ "$(lines "$K")" = 0 ] && ok || bad "N2b: a key at 69 caps writes no line"
# N3: BH-905030's dirs do not count for BH-90503.
for i in 1 2 3 4; do mkround BH-905030 "CAPPED stage=execute after=7300s" 1.00; done
mkround BH-90503 "CAPPED stage=execute after=7300s" 1.00; L=$ML; reap BH-90503 "$L"
[ "$(lines BH-90503)" = 0 ] && ok || bad "N3: dirs of BH-905030 counted for BH-90503"
# N4: GATE_RED and PR_CREATED dirs do not count.
K=BH-90504
mkround "$K" "GATE_RED 1 red: tests/x.sh; see gate.txt" 1.00; mkround "$K" "PR_CREATED https://example.invalid/pr/1" 1.00
for i in 1 2 3; do mkround "$K" "CAPPED stage=fix after=7300s" 1.00; L=$ML; done
reap "$K" "$L"; [ "$(lines "$K")" = 0 ] && ok || bad "N4: a GATE_RED or PR_CREATED dir counted as a cap"
mkround "$K" "CAPPED stage=fix after=7300s" 1.00; L=$ML; reap "$K" "$L"
[ "$(lines "$K")" = 1 ] && ok || bad "N4b: the 4th real cap of that key writes 1 line"
# N5: knob 0 is off.
K=BH-90505; for i in 1 2 3 4; do mkround "$K" "CAPPED stage=execute after=7300s" 1.00; L=$ML; done
reap "$K" "$L" POOL_CAP_ALERT_ROUNDS=0; [ "$(lines "$K")" = 0 ] && ok || bad "N5: POOL_CAP_ALERT_ROUNDS=0 writes no line"
# N6: a capped dir with no cost.csv.
K=BH-90506; mkround "$K" "CAPPED stage=execute after=7300s" none
for i in 1 2 3; do mkround "$K" "CAPPED stage=execute after=7300s" 1.25; L=$ML; done
reap "$K" "$L"
A=$(grep "pool-cap-rounds-cromford-$K" "$T/alerts.log" | head -1)
case "$A" in *"4 capped rounds, \$3.75 summed cost (3 of 4 rounds had a cost.csv)"*) ok ;; *) bad "N6: a missing cost.csv is named: '$A'" ;; esac
# N7: a malformed knob falls back to 4.
K=BH-90507; for i in 1 2 3 4; do mkround "$K" "CAPPED stage=execute after=7300s" 1.00; L=$ML; done
reap "$K" "$L" POOL_CAP_ALERT_ROUNDS=abc; [ "$(lines "$K")" = 1 ] && ok || bad "N7: POOL_CAP_ALERT_ROUNDS=abc falls back to 4"
K=BH-90508; for i in 1 2; do mkround "$K" "CAPPED stage=execute after=7300s" 1.00; L=$ML; done
reap "$K" "$L" POOL_CAP_ALERT_ROUNDS=2; [ "$(lines "$K")" = 1 ] && ok || bad "N7b: POOL_CAP_ALERT_ROUNDS=2 alerts at the 2nd cap"

# W1: the render wires it into the CAPPED arm.
FN=$(sed -n '/^pool_stage_reoffer() {/,/^}/p' "$DIR/bin/fly-pool.sh")
grep -q 'pool_cap_rounds_alert' <<<"$FN" && ok || bad "W1: pool_stage_reoffer in bin/fly-pool.sh does not call pool_cap_rounds_alert"
grep -q '^pool_cap_rounds_alert() {' "$DIR/bin/fly-pool.sh" && ok || bad "W1b: bin/fly-pool.sh does not define pool_cap_rounds_alert (render not written)"

# D1: DRIVEN (`bash bin/fly-pool.sh project-5`, fake fly, the BH-9065 fixture):
# the reap of the 4th CAPPED machine of BH-2 writes the alert line to
# logs/ALERTS.log and still requeues the key, counters unchanged.
command -v git >/dev/null || { echo "git missing — skipping D1"; echo "pool-cap-rounds-alert.bh-11442: $PASS passed, $FAIL failed"; [ "$FAIL" = 0 ]; exit; }
mkdir -p "$T/reg/catalog"; cp -r "$DIR/catalog/lanes.d" "$T/reg/catalog/"
bash "$DIR/bin/lanes-build.sh" --root "$T/reg" --write >/dev/null 2>&1 || bad "D0: lanes-build.sh --write failed on a scratch copy"
REG="$T/reg/catalog/lanes.json"
. "$(dirname "$0")/lib/pool-stage-fixture.bh-9065.sh" || exit 1
reset_case
for i in 1 2 3; do
  d="$H/builds/pool-project-5-BH-2-20261201000$i"; mkdir -p "$d"; printf 'CAPPED stage=execute after=7300s\n' > "$d/RESULT"
  printf 'h1,h2,h3,h4,h5,h6,h7,h8,h9,h10,h11,h12,cost_usd\n1,2,3,4,5,6,7,8,9,10,11,12,2.50\n' > "$d/cost.csv"
done
machine 1234567890abcd BH-2 compute "CAPPED stage=execute after=7300s" 4 1 2
printf '# Soft-cap brief — BH-2\n- capped at stage: execute\n' > "$T/brief/1234567890abcd"
: > "$H/logs/ALERTS.log"
run_pool POOL_SPAWN=0
n=$(grep -c 'pool-cap-rounds\|BH-2: 4 capped rounds' "$H/logs/ALERTS.log" 2>/dev/null); n=${n:-0}
# The reap writes the 4th round's own fly cost row (a few cents) into its cost.csv.
[ "$n" -ge 1 ] && grep -qE 'BH-2: 4 capped rounds, \$7\.5[0-9] summed cost \(4 of 4 rounds had a cost.csv\)' "$H/logs/ALERTS.log" && ok \
  || bad "D1: the driven reap of the 4th cap writes the alert: $(cat "$H/logs/ALERTS.log" 2>/dev/null) / $(log)"
[ "$(jq -c '[.attempt,.deferrals,.deaths,.stage]' "$QD/BH-2.json" 2>/dev/null)" = '[2,4,1,"execute"]' ] && ok \
  || bad "D1b: the key is still requeued, counters unchanged: $(cat "$QD/BH-2.json" 2>/dev/null)"
# D2: the 5th cap of the same key writes no new line. The 4th round's dir is
# renamed to an earlier stamp: the reap names $LOCAL by the minute.
rm -f "$QD/BH-2.json"; : > "$H/logs/ALERTS.log"
for d in "$H/builds/pool-project-5-BH-2-"*; do
  case "$d" in *-20261201000[123]) ;; *) mv "$d" "$H/builds/pool-project-5-BH-2-202612010004" ;; esac
done
machine 1234567890abcd BH-2 compute "CAPPED stage=execute after=7300s" 4 1 2
printf '# Soft-cap brief — BH-2\n- capped at stage: execute\n' > "$T/brief/1234567890abcd"
run_pool POOL_SPAWN=0
grep -q 'capped rounds' "$H/logs/ALERTS.log" && bad "D2: the 5th cap must write no line: $(cat "$H/logs/ALERTS.log")" || ok
[ -s "$QD/BH-2.json" ] && ok || bad "D2b: the 5th cap is still requeued"

echo "pool-cap-rounds-alert.bh-11442: $PASS passed, $FAIL failed"
[ "$FAIL" = 0 ]
