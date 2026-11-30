#!/bin/bash
# tests/fix-round-pool-default.bh-10089-test.sh — BH-10089: a pool-routed
# project with no lane_placement.blocked-resolver-fix.<p> row runs its fix
# rounds on the Fly pool (frp_placed, bin/lib/fix-round-pool.sh), and one alert
# names the placement and the run limit when queued fix rounds wait too long
# (frw_check, bin/lib/fix-round-wait.sh).
#
#   D1-D13  the frp_placed decision table: the default, an explicit row, near
#           misses, halted/fly1/local/unreadable routing, hub_only, the knob,
#           a settings outage, another project's row, an empty row.
#   A1-A12  frw_check: one alert past the limit, no second alert, the near
#           miss, junk enqueued_at, two projects, another box's row, a cut
#           list (and it resolves nothing, A7b), a read outage, the
#           resolve, the knob off, a failed send, an illegal project name.
#   K1      the two knob files: defaults 1 and 120, both in the lane registry.
#   S1      the composed jobs schema seeds the cromford row once.
#   P1      the state path fragment composes.
#
# The real libs are sourced; setting_get, queue_routing_facts, lane_knob and
# _jobs_req are function stubs over files in $T. bin/lane-alert.sh is a stub
# that records its argv. The clock is pinned (FRW_NOW). 0 network calls.
#   HARNESS_TEST_SANDBOX=1 bash tests/fix-round-pool-default.bh-10089-test.sh
set -uo pipefail
. "$(dirname "$0")/lib/scratch.sh" || exit 1
DIR=$(cd "$(dirname "$0")/.." && pwd)
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); }
bad() { FAIL=$((FAIL+1)); echo "FAIL: $1"; }
eq()  { if [ "$2" = "$3" ]; then ok; else bad "$1: got '$2' want '$3'"; fi; }
for c in jq; do command -v "$c" >/dev/null || { echo "$c missing — skipping"; exit 0; }; done

H="$T/h"
NOW=1764072000   # 2025-11-25T12:00:00Z, fixed
fresh() {
  scratch_rm "$H" 2>/dev/null
  mkdir -p "$H/bin/lib" "$H/state" "$H/logs"
  rm -f "$T"/settings.tsv "$T"/settings.fail "$T"/alerts "$T"/alert.rc "$T"/req.log "$T"/read.json "$T"/read.fail "$T"/lib.log
  : > "$T/settings.tsv"
  cat > "$H/bin/lane-alert.sh" <<EOF
#!/bin/bash
printf '%s\n' "\$*" >> "$T/alerts"
[ -e "$T/alert.rc" ] && exit "\$(cat "$T/alert.rc")"
exit 0
EOF
  chmod +x "$H/bin/lane-alert.sh"
}
setting() { printf '%s\t%s\n' "$1" "$2" >> "$T/settings.tsv"; }

# The stubs every case shares. ROUTING (empty = unreadable), KNOB (unset = 1),
# LIM (unset = 120) come from the caller's environment.
STUBS='
_jobs_req() { printf "%s\n" "$*" >> "$T/req.log"; [ -e "$T/read.fail" ] && return 1; cat "$T/read.json" 2>/dev/null; }
setting_get() {
  local v
  [ -e "$T/settings.fail" ] && return 1
  _setting_key_ok "$1" || return 1
  grep -q "^$1	" "$T/settings.tsv" || return 2
  v=$(awk -F "\t" -v k="$1" "\$1 == k {print \$2; exit}" "$T/settings.tsv")
  printf "%s" "$v"
}
lane_knob() {
  case "$2" in
    FIX_ROUND_POOL_DEFAULT)   printf "%s" "${KNOB-1}" ;;
    FIX_ROUND_WAIT_ALERT_MIN) printf "%s" "${LIM-120}" ;;
  esac
}
queue_routing_facts() { [ -n "${ROUTING:-}" ] || return 1; printf "%s\n" "$ROUTING"; }
frc_log() { printf "%s\n" "$*" >> "$T/lib.log"; }
'
# place <project> — prints "<rc>|<FRP_WHY>" from the real frp_placed
place() {
  ( export HARNESS="$H" T
    . "$DIR/bin/lib/jobs/settings.sh"
    eval "$STUBS"
    . "$DIR/bin/lib/lane-placement.sh"
    . "$DIR/bin/lib/fix-round-pool.sh"
    frp_placed "$1"; rc=$?
    printf '%s|%s' "$rc" "${FRP_WHY:-}" )
}
rcof() { printf '%s' "${1%%|*}"; }

# ── D1-D13: the decision table ───────────────────────────────────────────────
fresh; OUT=$(ROUTING='pool|0' place p)
eq "D1 no row + pool|0 + default on: THE POINT, the pool" "$(rcof "$OUT")" 0
[[ "$OUT" == *"no project row; pool-routed (pool|0), FIX_ROUND_POOL_DEFAULT=1"* ]] && ok || bad "D1 FRP_WHY names the default: $OUT"
grep -q "p: no placement row, pool-routed: fix rounds go to the Fly pool (default)" "$T/lib.log" 2>/dev/null && ok || bad "D1 one log line: $(cat "$T/lib.log" 2>/dev/null)"

fresh; setting lane_placement.blocked-resolver-fix.p fly; OUT=$(ROUTING='pool|0' place p)
eq "D2 row fly + pool|0: the pool" "$(rcof "$OUT")" 0
[[ "$OUT" == *"lane_placement.blocked-resolver-fix.p=fly"* ]] && ok || bad "D2 FRP_WHY names the row: $OUT"

fresh; setting lane_placement.blocked-resolver-fix.p ' FLY '; OUT=$(KNOB=0 ROUTING='pool|0' place p)
eq "D3 row ' FLY ' with the knob off: the pool (an explicit row ignores the knob)" "$(rcof "$OUT")" 0

fresh; setting lane_placement.blocked-resolver-fix.p box:box-project-6-os-1; OUT=$(ROUTING='pool|0' place p)
eq "D4 row box:<name> + pool|0: the box" "$(rcof "$OUT")" 1
[[ "$OUT" == *"lane_placement.blocked-resolver-fix.p='box:box-project-6-os-1' (explicit row)"* ]] && ok || bad "D4 FRP_WHY names the explicit row: $OUT"

fresh; setting lane_placement.blocked-resolver-fix.p box; OUT=$(ROUTING='pool|0' place p)
eq "D5 row box + pool|0: the box" "$(rcof "$OUT")" 1

for v in hub flyy fly-dedicated; do
  fresh; setting lane_placement.blocked-resolver-fix.p "$v"; OUT=$(ROUTING='pool|0' place p)
  eq "D6 row '$v' (near miss) + pool|0: the box" "$(rcof "$OUT")" 1
done

fresh; OUT=$(ROUTING='pool|1' place p)
eq "D7 no row + halted pool: the box" "$(rcof "$OUT")" 1
[[ "$OUT" == *"routing 'pool|1'"* ]] && ok || bad "D7 FRP_WHY names the routing: $OUT"

for r in 'fly1|0' 'local|0' ''; do
  fresh; OUT=$(ROUTING="$r" place p)
  eq "D8 no row + routing '${r:-unreadable}': the box" "$(rcof "$OUT")" 1
  [ -s "$T/lib.log" ] && bad "D8 ($r) no log line for a project that is not pool-routed: $(cat "$T/lib.log")" || ok
done

fresh; setting lane_placement.blocked-resolver-fix.hub_only "reads hub state"; OUT=$(ROUTING='pool|0' place p)
eq "D9 no row + a hub_only row: the box" "$(rcof "$OUT")" 1
[[ "$OUT" == *"hub_only: reads hub state"* ]] && ok || bad "D9 FRP_WHY names hub_only: $OUT"

for k in 0 '' abc; do
  fresh; OUT=$(KNOB="$k" ROUTING='pool|0' place p)
  eq "D10 no row + knob '$k': the box" "$(rcof "$OUT")" 1
  [[ "$OUT" == *"FIX_ROUND_POOL_DEFAULT='$k'"* ]] && ok || bad "D10 ($k) FRP_WHY names the knob: $OUT"
done

fresh; : > "$T/settings.fail"; OUT=$(ROUTING='pool|0' place p)
eq "D11 a settings outage: the box (never read as no row)" "$(rcof "$OUT")" 1
[[ "$OUT" == *"settings unreadable"* ]] && ok || bad "D11 FRP_WHY: $OUT"

fresh
setting lane_placement.blocked-resolver-fix.project-3 fly
setting lane_placement.blocked-resolver-fix fly
setting lane_placement.default fly
OUT=$(ROUTING='local|0' place p)
eq "D12 another project's row, the lane row, the default row + local: the box" "$(rcof "$OUT")" 1

fresh; setting lane_placement.blocked-resolver-fix.p ''; OUT=$(ROUTING='pool|0' place p)
eq "D13 an empty explicit row: the box" "$(rcof "$OUT")" 1

fresh; OUT=$(ROUTING='pool|0' place 'Bad/Name')
eq "D14 a project name that is not a settings key part: the box" "$(rcof "$OUT")" 1

# ── A1-A12: the wait signal ──────────────────────────────────────────────────
iso() { date -u -d "@$1" +%Y-%m-%dT%H:%M:%S.000Z; }
# rows <json-array of [project, box, minutes-ago-or-junk]> [truncated]
rows() {
  jq -nc --argjson a "$1" --argjson now "$NOW" --argjson tr "${2:-false}" '
    {fix_round_jobs: [$a | to_entries[] | .value as $v | {id: (.key + 1), project: $v[0], box: $v[1], status: "queued",
       enqueued_at: (if ($v[2] | type) == "number" then (($now - $v[2] * 60) | todate | sub("Z$"; ".000Z")) else $v[2] end)}],
     truncated: $tr, as_of: "fixture"}' > "$T/read.json"
}
# frw <box> <runmax> <running> <may_wait>
frw() {
  ( export HARNESS="$H" T
    . "$DIR/bin/lib/jobs/settings.sh"
    eval "$STUBS"
    . "$DIR/bin/lib/lane-placement.sh"
    . "$DIR/bin/lib/fix-round-pool.sh"
    . "$DIR/bin/lib/fix-round-wait.sh"
    FRW_NOW=$NOW frw_check "$@" )
}
nal() { local n; n=$(grep -c . "$T/alerts" 2>/dev/null); echo "${n:-0}"; }
nreq() { local n; n=$(grep -c . "$T/req.log" 2>/dev/null); echo "${n:-0}"; }
export ROUTING='pool|0'

fresh; rows '[["p","b1",200],["p","b1",150],["p","b1",130]]'
frw b1 1 1 1
eq "A1 three rows past 120 min: THE POINT, one alert" "$(nal)" 1
AL=$(head -1 "$T/alerts" 2>/dev/null)
[[ "$AL" == "--id frc-wait:b1:p fix-round-claim "* ]] && ok || bad "A1 the alert id is frc-wait:b1:p: $AL"
[[ "$AL" == *"p: 3 fix round(s) queued on b1 for more than 120 min (oldest 200 min)"* ]] && ok || bad "A1 the count and the oldest age: $AL"
[[ "$AL" == *"Placement: pool (no project row; pool-routed (pool|0), FIX_ROUND_POOL_DEFAULT=1)"* ]] && ok || bad "A1 the placement: $AL"
[[ "$AL" == *"Run limit: FIX_ROUND_RUN_MAX=1, 1 running"* ]] && ok || bad "A1 the run limit: $AL"
[ -f "$H/state/fix-round-wait/p" ] && ok || bad "A1 the marker is written"
grep -q "^GET /api/fix-rounds?box=b1&status=queued&limit=500" "$T/req.log" && ok || bad "A1 one bounded read by box and status: $(cat "$T/req.log")"
eq "A1 one read" "$(nreq)" 1

frw b1 1 1 1
eq "A2 the second tick: no second alert" "$(nal)" 1

fresh; rows '[["p","b1",119],["p","b1",60]]'
frw b1 1 1 1
eq "A3 rows 119 min old (near miss): no alert" "$(nal)" 0

fresh; rows '[["p","b1","junk"],["p","b1",null],["p","b1",""]]'
frw b1 1 1 1
eq "A4 rows with no or junk enqueued_at: no alert" "$(nal)" 0

fresh; rows '[["p","b1",200],["q","b1",30]]'
frw b1 1 1 1
eq "A5 two projects, one old: one alert" "$(nal)" 1
grep -q 'frc-wait:b1:p ' "$T/alerts" && ok || bad "A5 the alert is for p: $(cat "$T/alerts")"
grep -q 'frc-wait:b1:q' "$T/alerts" && bad "A5 no alert for q" || ok

fresh; rows '[["p","b2",300]]'
frw b1 1 1 1
eq "A6 a row of another box is never counted" "$(nal)" 0

fresh; rows '[["p","b1",200]]' true
frw b1 1 1 1
grep -q '500+' "$T/alerts" && ok || bad "A7 a cut list says 500+: $(cat "$T/alerts" 2>/dev/null)"
# A7b: a cut list does not show every project, so an open marker of a project
# missing from it is not resolved.
rows '[["q","b1",30]]' true; rm -f "$T/alerts"
frw b1 1 1 1
eq "A7b a cut list resolves no marker" "$(nal)" 0
[ -f "$H/state/fix-round-wait/p" ] && ok || bad "A7b the marker of p stays after a cut list"

fresh; rows '[["p","b1",200]]'; frw b1 1 1 1
: > "$T/read.fail"; rm -f "$T/alerts"
frw b1 1 1 1
eq "A8 a read outage: no alert" "$(nal)" 0
[ -f "$H/state/fix-round-wait/p" ] && ok || bad "A8 the marker stays after a read outage (never read as 0 waiting)"
eq "A8 one log line" "$(grep -c "wait check: queue read failed, no alert change" "$T/lib.log" 2>/dev/null)" 1
printf 'not json' > "$T/read.json"; rm -f "$T/read.fail"
frw b1 1 1 1
eq "A8 an answer that is not a list: no alert" "$(nal)" 0
[ -f "$H/state/fix-round-wait/p" ] && ok || bad "A8 the marker stays after a junk answer"

fresh; rows '[["p","b1",200]]'; frw b1 1 1 1
rows '[]'; frw b1 1 0 1
eq "A9 the condition ends: one resolve" "$(grep -c -- '--resolve --id frc-wait:b1:p ' "$T/alerts")" 1
[ -f "$H/state/fix-round-wait/p" ] && bad "A9 the marker is removed" || ok
frw b1 1 0 1
eq "A9 a third pass: no more lines" "$(nal)" 2
fresh; rows '[["p","b1",200]]'; frw b1 1 1 1
: > "$T/req.log"
frw b1 1 0 0
eq "A9 a 'none' claim (may_wait 0) resolves with no read" "$(grep -c -- '--resolve --id frc-wait:b1:p ' "$T/alerts")" 1
eq "A9 a 'none' claim reads nothing" "$(nreq)" 0

fresh; rows '[["p","b1",200]]'
LIM=0 frw b1 1 1 1
eq "A10 the knob 0: no read" "$(nreq)" 0
eq "A10 the knob 0: no alert" "$(nal)" 0

fresh; rows '[["p","b1",200]]'; echo 1 > "$T/alert.rc"
frw b1 1 1 1
[ -f "$H/state/fix-round-wait/p" ] && bad "A11 a failed send writes no marker" || ok
rm -f "$T/alert.rc"
frw b1 1 1 1
eq "A11 the next pass sends again" "$(nal)" 2
[ -f "$H/state/fix-round-wait/p" ] && ok || bad "A11 the marker after a good send"

fresh; rows '[["../x","b1",200]]'
frw b1 1 1 1
eq "A12 a project name that is not [A-Za-z0-9._-]+ is skipped" "$(nal)" 0
[ -e "$H/state/x" ] && bad "A12 nothing is written outside the marker dir" || ok

fresh; rows '[["p","b1",200]]'
setting lane_placement.blocked-resolver-fix.p box
frw b1 1 1 1
grep -q "Placement: box (lane_placement.blocked-resolver-fix.p='box' (explicit row))" "$T/alerts" && ok || bad "A13 a box placement is named: $(cat "$T/alerts" 2>/dev/null)"

# ── K1: the knob files ───────────────────────────────────────────────────────
KD="$DIR/catalog/lanes.d/fix-round-claim.knobs.d"
eq "K1 FIX_ROUND_POOL_DEFAULT default" "$(jq -r '.default' "$KD/FIX_ROUND_POOL_DEFAULT.json" 2>/dev/null)" 1
eq "K1 FIX_ROUND_WAIT_ALERT_MIN default" "$(jq -r '.default' "$KD/FIX_ROUND_WAIT_ALERT_MIN.json" 2>/dev/null)" 120
"$DIR/bin/lanes-build.sh" --root "$DIR" --to "$T/lanes.json" >/dev/null 2>&1 || bad "K1 the lane registry composes"
eq "K1 both knobs in the registry" \
  "$(jq -r '[.. | objects | select(.env? == "FIX_ROUND_POOL_DEFAULT" or .env? == "FIX_ROUND_WAIT_ALERT_MIN") | .env] | unique | join(",")' "$T/lanes.json" 2>/dev/null)" \
  "FIX_ROUND_POOL_DEFAULT,FIX_ROUND_WAIT_ALERT_MIN"

# ── S1: the seed row ─────────────────────────────────────────────────────────
SF=$(ls "$DIR"/worker/jobs/schema.d/*-bh-10089-blocked-resolver-fix-cromford-fly.sql 2>/dev/null | head -1)
[ -n "$SF" ] && ok || bad "S1 the seed fragment exists"
. "$(dirname "$0")/lib/jobs-schema.sh" && jobs_schema_render || { echo "FAIL: schema render"; exit 1; }
eq "S1 the composed schema seeds the cromford row once" \
  "$(grep -c "('lane_placement.blocked-resolver-fix.cromford','fly'," "$DIR/worker/jobs/schema.sql")" 1
[ -n "$SF" ] && grep -q "INSERT OR IGNORE INTO settings" "$SF" && ok || bad "S1 the seed is INSERT OR IGNORE"

# ── P1: the state path fragment ──────────────────────────────────────────────
eq "P1 the fragment names fix-round-wait box-local" \
  "$(jq -r '.[0] | "\(.path) \(.class)"' "$DIR/catalog/state-paths.d/10089-fix-round-wait-alert.json" 2>/dev/null)" "fix-round-wait box-local"
HARNESS_TEST_SANDBOX=1 "$DIR/bin/state-paths-build.sh" --check >/dev/null 2>&1 && ok || bad "P1 bin/state-paths-build.sh --check"

echo "fix-round-pool-default.bh-10089: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
