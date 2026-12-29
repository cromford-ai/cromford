#!/bin/bash
# tests/knob-type-gate.bh-11948-test.sh — BH-11961: a settings row on an `int`
# knob that is not a whole integer is treated as absent, with one log line.
#
#   G1 the ticket's payload row: cost-rollup's own arithmetic runs on 3600, no
#      marker, one line after two applies, the value is not in it, and 2 jq.
#   G2 the real bin/cost-rollup.sh, lock held, runs past that arithmetic with
#      the same row: no marker, and it logs its normal skip line.
#   G3 rows and rungs: project bad / lane good, both bad / env, env as it is,
#      `08`, a multi-line value, .unlimited, free text on a string knob, a float
#      row, a good row (no line), an ENV the memo cannot hold.
#   G4 required: the registry default; with no default, exit 75 and one ALERT.
#   G5 a lib-scope knob through lib_env_apply.
#   G6 sourcing the lane gate gives tv_*; with no typed lib beside it the row is
#      still refused.
#
# Run: bash tests/knob-type-gate.bh-11948-test.sh   (exit 0 = all pass)
set -uo pipefail
. "$(dirname "$0")/lib/scratch.sh" || exit 1
DIR=$(cd "$(dirname "$0")/.." && pwd)
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); }
bad() { FAIL=$((FAIL+1)); echo "FAIL: $1"; }
eq()  { if [ "$2" = "$3" ]; then ok; else bad "$1: want '$3', got '$2'"; fi; }
command -v jq >/dev/null || { echo "jq missing — skipping"; exit 0; }
NOW=1758300000
LG="$DIR/bin/lib/lane-gate.sh"
TV="$DIR/bin/lib/typed-value.sh"
M="$T/marker"; PAY="BASH_VERSINFO[\$(touch $M)]"
SHIM="$T/shim"; mkdir -p "$SHIM"
printf '#!/bin/bash\necho x >> "%s/jq-calls"\nexec %s "$@"\n' "$T" "$(command -v jq)" > "$SHIM/jq"
chmod +x "$SHIM/jq"
REG="$T/registry.json"
cat > "$REG" <<'JSON'
{"lanes":[
 {"id":"cost-rollup","knobs":[{"env":"COST_ROLLUP_INTERVAL_S","type":"int","default":3600}]},
 {"id":"g-lane","knobs":[
  {"env":"G_PROJ","type":"int","default":3},
  {"env":"G_ENV","type":"int","default":3},
  {"env":"G_ASIS","type":"int","default":3},
  {"env":"G_OCT","type":"int","default":3},
  {"env":"G_MULTI","type":"int","default":3},
  {"env":"G_NODEF","type":"int","default":null},
  {"env":"G_UNL","type":"int","default":3,"zero_means":"unlimited"},
  {"env":"G_STR","type":"string","default":"d"},
  {"env":"G_FLOAT","type":"float","default":1.5},
  {"env":"G_GOOD","type":"int","default":3,"min":0,"max":9}]},
 {"id":"g-odd","knobs":[{"env":"G-ODD","type":"int","default":3}]},
 {"id":"g-req","knobs":[{"env":"G_REQ","type":"int","default":11,"required":true}]},
 {"id":"g-closed","knobs":[{"env":"G_SHUT","type":"int","required":true}]}],
 "libs":[{"id":"g-lib","knobs":[{"env":"GL_N","type":"int","default":21}]}]}
JSON

# tree <name> — a fresh scratch harness root with the hostile settings cache.
tree() {
  local h="$T/$1"
  mkdir -p "$h/state" "$h/logs" "$h/flags" "$h/locks"
  jq -nc --argjson fa "$NOW" --arg p "$PAY" '{fetched_at:$fa, seeded:{}, values:{
    "lane.cost-rollup.cost_rollup_interval_s":$p,
    "lane.g-lane.p.g_proj":$p, "lane.g-lane.g_proj":"5",
    "lane.g-lane.p.g_env":$p, "lane.g-lane.g_env":"7x",
    "lane.g-lane.g_oct":"08",
    "lane.g-lane.g_multi":("1\n" + $p),
    "lane.g-lane.g_nodef":$p,
    "lane.g-lane.g_unl":$p, "lane.g-lane.g_unl.unlimited":"1",
    "lane.g-lane.g_str":"free text; ok",
    "lane.g-lane.g_float":"0.5",
    "lane.g-lane.g_good":"12",
    "lane.g-odd.g-odd":$p,
    "lane.g-req.g_req":$p,
    "lane.g-closed.g_shut":$p,
    "lib.g-lib.gl_n":$p}}' > "$h/state/settings-cache.json"
  printf '%s' "$h"
}
# drive <root> <lane-gate.sh> <script> — one fresh bash, as a lane is.
drive() {
  env HARNESS="$1" LANE_REGISTRY="$REG" LANE_GATE_NOW="$NOW" PATH="$SHIM:$PATH" LGF="$2" \
    bash -c '. "$LGF" || exit 3; '"$3"
}
lines() { local n; n=$(grep -c -- "$2" "$1/logs/lane-gate.log" 2>/dev/null); printf %s "${n:-0}"; }

# --- G1. The arithmetic is taken from the script by text, so it cannot drift.
EXPR=$(sed -n 's/^ *STALE_AFTER=\(\$((.*COST_ROLLUP_INTERVAL_S.*))\)$/\1/p' "$DIR/bin/cost-rollup.sh")
[ -n "$EXPR" ] && ok || bad "G1 cost-rollup.sh no longer holds the STALE_AFTER arithmetic"
H1=$(tree g1); : > "$T/jq-calls"
OUT=$(drive "$H1" "$LG" 'lane_env_apply cost-rollup; lane_env_apply cost-rollup; printf "%s|%s" "$COST_ROLLUP_INTERVAL_S" "'"$EXPR"'"')
eq "G1 value and arithmetic" "$OUT" "3600|7200"
[ -e "$M" ] && bad "G1 the settings row ran as code" || ok
rm -f "$M"
eq "G1 one line after two applies" "$(lines "$H1" COST_ROLLUP_INTERVAL_S)" 1
L=$(cat "$H1/logs/lane-gate.log" 2>/dev/null)
case "$L" in *"cost-rollup COST_ROLLUP_INTERVAL_S has a settings row that is not a valid int. IGNORED."*) ok ;; *) bad "G1 log line: '$L'" ;; esac
case "$L" in *BASH_VERSINFO*|*touch*) bad "G1 the log holds the value" ;; *) ok ;; esac
N=$(grep -c . "$T/jq-calls"); [ "$N" -le 2 ] && ok || bad "G1 $N jq calls, at most 2"

# --- G2. The real script. Its lock is held here, so it takes the branch that
# computes STALE_AFTER and exits 0.
H2=$(tree g2)
scratch_install_closure bin/cost-rollup.sh "$H2" > /dev/null || bad "G2 closure"
if command -v flock >/dev/null && command -v timeout >/dev/null; then
  exec 6>"$H2/locks/cost-rollup.lock"; flock -n 6 || bad "G2 could not take the lock"
  env HARNESS="$H2" LANE_REGISTRY="$REG" LANE_GATE_NOW="$NOW" LANE_GATE_CACHE_S=60 \
    bash "$H2/bin/cost-rollup.sh" > "$T/g2.out" 2>&1 6>&-; rc=$?
  exec 6>&-
  eq "G2 rc" "$rc" 0
  eq "G2 the lane did its normal work" "$(grep -c 'cost-rollup: skipped' "$H2/logs/agent-rules.log" 2>/dev/null)" 1
  [ -e "$M" ] && bad "G2 the settings row ran as code in cost-rollup.sh" || ok
  rm -f "$M"
  eq "G2 the drop is logged" "$(lines "$H2" 'COST_ROLLUP_INTERVAL_S has a settings row')" 1
else echo "G2 skipped: no flock or timeout"; fi

# --- G3
H3=$(tree g3)
drive "$H3" "$LG" '
  export G_ENV=8 G_ASIS=5s
  lane_env_apply g-lane p
  for e in G_PROJ G_ENV G_ASIS G_OCT G_MULTI G_NODEF G_UNL G_STR G_FLOAT G_GOOD; do printf "%s=%s\n" "$e" "${!e-<unset>}"; done
  printf "knob.G_ASIS=%s\n" "$(lane_knob g-lane G_ASIS p)"' > "$T/g3.out" 2>"$T/g3.err"
g3() { eq "G3 $1" "$(grep "^$1=" "$T/g3.out")" "$1=$2"; }
g3 G_PROJ 5; g3 G_ENV 8; g3 G_ASIS 5s; g3 knob.G_ASIS 5s; g3 G_OCT 3; g3 G_MULTI 3; g3 G_NODEF ''
g3 G_UNL 0; g3 G_STR 'free text; ok'; g3 G_FLOAT 0.5; g3 G_GOOD 9
eq "G3 project row is named" "$(lines "$H3" 'g-lane/p G_PROJ has a settings row')" 1
eq "G3 two bad rows, one line" "$(lines "$H3" 'G_ENV has a settings row')" 1
eq "G3 a dropped unlimited value is logged" "$(lines "$H3" 'G_UNL has a settings row')" 1
eq "G3 no line for good rows and other types" "$(lines "$H3" 'G_\(STR\|FLOAT\|GOOD\|ASIS\) has a settings row')" 0
OUT=$(drive "$H3" "$LG" 'lane_knob g-odd G-ODD' 2>/dev/null); eq "G3 an ENV the memo cannot hold: the row is dropped" "$OUT" ""
eq "G3 an ENV the memo cannot hold: logged" "$(lines "$H3" 'G-ODD has a settings row')" 1

# --- G4
H4=$(tree g4)
eq "G4 required gets its registry default" "$(drive "$H4" "$LG" 'lane_env_apply g-req; printf %s "$G_REQ"')" 11
eq "G4 required keeps its env value" "$(drive "$H4" "$LG" 'export G_REQ=4; lane_env_apply g-req; printf %s "$G_REQ"')" 4
OUT=$(drive "$H4" "$LG" 'lane_env_apply g-closed; echo ran'); rc=$?
eq "G4 required with nothing left" "$rc/$OUT" "75/"
eq "G4 one ALERT" "$(grep -c 'G_SHUT' "$H4/logs/ALERTS.log" 2>/dev/null)" 1

# --- G5
H5=$(tree g5)
eq "G5 lib scope" "$(drive "$H5" "$LG" 'lib_env_apply g-lib; printf %s "$GL_N"')" 21
eq "G5 logged" "$(lines "$H5" 'g-lib GL_N has a settings row')" 1

# --- G6
[ -r "$TV" ] && ok || bad "G6 bin/lib/typed-value.sh is missing"
eq "G6 tv_* come with the lane gate" "$(drive "$H5" "$LG" 'tv_is int 5 && tv_or int x 6 && command -v tv_env')" 6tv_env
mkdir -p "$T/bare"; cp "$LG" "$T/bare/lane-gate.sh" # scratch-closure-allow: the case is a half-synced box that has the lane gate and NOT its typed lib
H6=$(tree g6)
OUT=$(drive "$H6" "$T/bare/lane-gate.sh" 'command -v tv_is; lane_env_apply cost-rollup; lane_env_apply g-lane p; printf "%s|%s|%s" "$COST_ROLLUP_INTERVAL_S" "$G_MULTI" "$G_GOOD"')
eq "G6 no typed lib: the row is still refused" "$OUT" "3600|3|9"
eq "G6 no typed lib, under set -e" "$(env HARNESS="$H6" LANE_REGISTRY="$REG" LANE_GATE_NOW="$NOW" bash -ec '. "$1"; echo up' _ "$T/bare/lane-gate.sh")" up
[ -e "$M" ] && bad "a payload ran" || ok

echo "knob-type-gate.bh-11948: $PASS passed, $FAIL failed"
[ "$FAIL" = 0 ]
