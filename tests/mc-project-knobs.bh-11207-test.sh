#!/bin/bash
# tests/mc-project-knobs.bh-11207-test.sh — BH-11207 items 2 and 3.
#
# Item 2: the merge conductor applies lane.merge-conductor.<project>.* rows for
# each project it ticks. The driver's lane_env_apply runs once with no project;
# mc_tick_fanout (bin/lib/mc/tick-scope.sh) now runs
# `lane_env_apply merge-conductor "$P"` in each per-project subshell.
#   K1  lane row mc_step_timeout_s=600, row for a =900: a sees 900, b sees 600
#   K2  lane row only: a 600, b 600
#   K3  no rows: both UNSET (env untouched)
#   K4  a row for project ab only (+ lane row 600): a 600, b 600
#   K5  lane_env_apply not defined: both projects tick, rc 0
#   K6  K1's rows + mc_prequeue_call_budget_s=1000: the real _pq_budget_s
#       answers 675 in a, 450 in b
#   KM1 mutation: the new line deleted from a copy of tick-scope.sh: a sees 600
#
# Item 3: pq_ir_map (bin/lib/mc-prequeue.d/impact-reuse.sh) removes the map
# temp files a killed build left, older than MC_PREQUEUE_IMPACT_MAP_BUILD_S.
#   G1  pq-ti-map.<sha1>.tmp.111 (empty) and .tmp.112 (data), mtime 2020: gone,
#       one `tmp-gc removed=2` line
#   G2  the old inline name tick-9.pq-ti-map.<sha1>.tmp.113, mtime 2020: gone
#   G3  pq-ti-map.<sha2>.tmp.114, mtime now (a live build): kept
#   G4  other.tmp.5, a map of another sha and a .building dir (2020): kept
#   G5  pq_ir_map still answers rc 1, empty stdout, and starts one build
#   GM1 mutation: the _pq_ir_tmp_gc call deleted from a copy: G1 goes red
#
# No network: the settings cache is fresh at LANE_GATE_NOW, and a stub
# _jobs_req counts calls (want 0).
# Run from anywhere: HARNESS_TEST_SANDBOX=1 bash tests/mc-project-knobs.bh-11207-test.sh
set -uo pipefail
. "$(dirname "$0")/lib/scratch.sh" || exit 1
SRC=$(cd "$(dirname "$0")/.." && pwd)
DIR="$SRC"   # tests/lib/rendered.sh reads $DIR as the repo root
. "$(dirname "$0")/lib/rendered.sh" || exit 1
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); }
bad() { FAIL=$((FAIL+1)); echo "FAIL: $1"; }
command -v jq >/dev/null || { echo "jq missing — skipping"; exit 0; }
command -v flock >/dev/null || { echo "flock missing — skipping"; exit 0; }
command -v git >/dev/null || { echo "git missing — skipping"; exit 0; }

TS="$DIR/bin/lib/mc/tick-scope.sh"
IR="$DIR/bin/lib/mc-prequeue.d/impact-reuse.sh"
PQ="$DIR/bin/lib/mc-prequeue.sh"
[ -r "$TS" ] && [ -r "$IR" ] && [ -r "$PQ" ] || { echo "FAIL: a lib under test is missing"; exit 1; }

# ── K. per-project knob rows in the fan-out ─────────────────────────────────
NOW=1760000000
HH="$T/h"
mkdir -p "$HH/bin/lib" "$HH/state" "$HH/logs" "$HH/catalog" "$HH/flags"
scratch_install_closure bin/lib/lane-gate.sh "$HH" >/dev/null || { echo "FAIL: closure install of bin/lib/lane-gate.sh"; exit 1; }
cp "$(rendered_registry)" "$HH/catalog/lanes.json"
jq -e '[.. | objects | select(.env? == "MC_STEP_TIMEOUT_S")] | length > 0' "$HH/catalog/lanes.json" >/dev/null 2>&1 \
  || { echo "FAIL: the registry has no MC_STEP_TIMEOUT_S knob"; exit 1; }
# _pq_budget_s and pq_knob, the real functions, without sourcing the whole gate.
sed -n '/^pq_knob() {$/,/^}$/p; /^_pq_budget_s() {$/,/^}$/p' "$PQ" > "$T/pq-fns.sh"
[ "$(grep -c '^}$' "$T/pq-fns.sh")" = 2 ] || { echo "FAIL: pq_knob or _pq_budget_s not found in mc-prequeue.sh"; exit 1; }

NCASE=0
# kcase <rows-json> — a fresh case dir C (fleet a and b) and a settings cache
# holding <rows-json> (an object key -> value), fetched at NOW.
kcase() {
  NCASE=$((NCASE+1)); C="$T/k$NCASE"
  mkdir -p "$C/bin" "$C/tick" "$C/locks" "$C/state/gh-etag/counts"
  printf '#!/bin/bash\ncase "$1" in --projects) printf "a\\nb\\n" ;; *) [ "${2:-}" = repo ] && printf "example-org/%%s\\n" "$1" ;; esac\n' > "$C/bin/fleet-conf.sh"
  chmod +x "$C/bin/fleet-conf.sh"
  scratch_rm "$HH/state/lane-gate"; : > "$T/calls"
  jq -nc --argjson fa "$NOW" --argjson v "$1" '{fetched_at:$fa, values:$v, seeded:{}}' > "$HH/state/settings-cache.json"
}
# kfan <ts-file> <tick-body> [nolg] — the driver's project-less lane_env_apply,
# then mc_tick_fanout from <ts-file>; tick_project runs <tick-body> and writes
# "<project> <value>" lines to $C/seen.txt. nolg: lane_env_apply is not defined.
kfan() {
  local ts="$1" body="$2" nolg="${3:-}"
  env -u MC_STEP_TIMEOUT_S -u MC_PREQUEUE_CALL_BUDGET_S HARNESS="$HH" LANE_GATE_NOW="$NOW" \
    CALLS="$T/calls" C="$C" TSF="$ts" BODY="$body" NOLG="$nolg" PQF="$T/pq-fns.sh" bash -c '
    set -uo pipefail
    _jobs_req() { echo "$1 $2" >> "$CALLS"; return 1; }
    if [ -z "$NOLG" ]; then . "$HARNESS/bin/lib/lane-gate.sh" || exit 9; lane_env_apply merge-conductor; fi
    . "$PQF"; PQ_KNOB_DEFAULTS=""
    H="$C"; MC_TICK_DIR="$C/tick"; MC_LOCK_DIR="$C/locks"; MC_FLEET_SWEEPS=1; MC_ONLY_KEYS=""
    mc_log() { printf "%s\n" "$*" >> "$C/log.txt"; }
    mc_safe_name() { printf "%s" "$1"; }
    gh_rest_etag_report() { :; }
    eval "tick_project() { $BODY; }"
    . "$TSF" || exit 8
    mc_tick_fanout
    echo "$?" > "$C/rc"' 2>"$C/err.txt"
}
seen() { sed -n "s/^$1 //p" "$C/seen.txt" 2>/dev/null; }
# shellcheck disable=SC2016
STEP='printf "%s %s\n" "$1" "${MC_STEP_TIMEOUT_S:-UNSET}" >> "$C/seen.txt"'
ROWS_K1='{"lane.merge-conductor.mc_step_timeout_s":"600","lane.merge-conductor.a.mc_step_timeout_s":"900"}'

# K1
kcase "$ROWS_K1"; kfan "$TS" "$STEP"
[ "$(seen a)" = 900 ] && ok || bad "K1: project a's row: want 900, got '$(seen a)' ($(cat "$C/err.txt"))"
[ "$(seen b)" = 600 ] && ok || bad "K1: project b must not see a's row: want 600, got '$(seen b)'"
[ "$(cat "$C/rc" 2>/dev/null)" = 0 ] && ok || bad "K1: the fan-out returned '$(cat "$C/rc" 2>/dev/null)'"
[ "$(grep -c . "$T/calls")" = 0 ] && ok || bad "K1: want 0 settings GETs, got: $(cat "$T/calls")"
# K2
kcase '{"lane.merge-conductor.mc_step_timeout_s":"600"}'; kfan "$TS" "$STEP"
[ "$(seen a)" = 600 ] && [ "$(seen b)" = 600 ] && ok || bad "K2: lane row only: want a=600 b=600, got a='$(seen a)' b='$(seen b)'"
# K3
kcase '{}'; kfan "$TS" "$STEP"
[ "$(seen a)" = UNSET ] && [ "$(seen b)" = UNSET ] && ok || bad "K3: no rows: want both UNSET, got a='$(seen a)' b='$(seen b)'"
# K4
kcase '{"lane.merge-conductor.mc_step_timeout_s":"600","lane.merge-conductor.ab.mc_step_timeout_s":"900"}'; kfan "$TS" "$STEP"
[ "$(seen a)" = 600 ] && [ "$(seen b)" = 600 ] && ok || bad "K4: a row for ab applied to a or b: a='$(seen a)' b='$(seen b)'"
# K5
kcase "$ROWS_K1"; kfan "$TS" "$STEP" nolg
[ "$(seen a)" = UNSET ] && [ "$(seen b)" = UNSET ] && [ "$(cat "$C/rc" 2>/dev/null)" = 0 ] \
  && ok || bad "K5: no lane_env_apply: want both ticked UNSET and rc 0, got a='$(seen a)' b='$(seen b)' rc='$(cat "$C/rc" 2>/dev/null)'"
# K6
kcase '{"lane.merge-conductor.mc_step_timeout_s":"600","lane.merge-conductor.a.mc_step_timeout_s":"900","lane.merge-conductor.mc_prequeue_call_budget_s":"1000"}'
# shellcheck disable=SC2016
kfan "$TS" 'P="$1"; unset MC_WORKER_DEADLINE_AT; printf "%s %s\n" "$1" "$(_pq_budget_s)" >> "$C/seen.txt"'
[ "$(seen a)" = 675 ] && [ "$(seen b)" = 450 ] && ok || bad "K6: _pq_budget_s: want a=675 b=450, got a='$(seen a)' b='$(seen b)' ($(cat "$C/err.txt"))"
# KM1
sed '/lane_env_apply merge-conductor "\$P"$/d' "$TS" > "$T/ts-km1.sh"
if cmp -s "$TS" "$T/ts-km1.sh"; then
  bad "KM1: tick-scope.sh has no 'lane_env_apply merge-conductor \"\$P\"' line to delete"
else
  kcase "$ROWS_K1"; kfan "$T/ts-km1.sh" "$STEP"
  [ "$(seen a)" = 600 ] && ok || bad "KM1: with the line deleted a should read 600 (K1 must go red), got '$(seen a)'"
fi

# ── G. dead map temp files ──────────────────────────────────────────────────
R="$T/root"; mkdir -p "$R/bin" "$R/tests"
cat > "$R/bin/test-impact.sh" <<'EOF'
#!/bin/bash
echo build >> "$FAKE_COUNT"
EOF
chmod +x "$R/bin/test-impact.sh"
git -C "$R" init -q && git -C "$R" -c user.email=t@t -c user.name=t commit -q --allow-empty -m a
sha=$(git -C "$R" rev-parse HEAD); s12=${sha:0:12}
S1=aaaaaaaaaaaa; S2=bbbbbbbbbbbb; S3=cccccccccccc
# gcase <ir-file> — a fresh tick dir with the G files; runs pq_ir_map once.
gcase() {
  local ir="$1"; G="$T/g$NCASE"; NCASE=$((NCASE+1))
  mkdir -p "$G/tick/pq-ti-map.$S3.building"
  : > "$G/tick/pq-ti-map.$S1.tmp.111"
  echo data > "$G/tick/pq-ti-map.$S1.tmp.112"
  echo data > "$G/tick/tick-9.pq-ti-map.$S1.tmp.113"
  echo data > "$G/tick/pq-ti-map.$S2.tmp.114"
  echo data > "$G/tick/other.tmp.5"
  echo map > "$G/tick/pq-ti-map.$S3"
  touch -t 202001010000 "$G/tick/pq-ti-map.$S1.tmp.111" "$G/tick/pq-ti-map.$S1.tmp.112" \
    "$G/tick/tick-9.pq-ti-map.$S1.tmp.113" "$G/tick/other.tmp.5" "$G/tick/pq-ti-map.$S3" "$G/tick/pq-ti-map.$S3.building"
  : > "$G/count"
  env -u HARNESS_TEST_SANDBOX -u MC_PREQUEUE_IMPACT_MAP MC_TICK_DIR="$G/tick" FAKE_COUNT="$G/count" G="$G" R="$R" IRF="$ir" bash -c '
    pq_knob() { printf ""; }
    mc_log() { printf "%s\n" "$*" >> "$G/log.txt"; }
    . "$IRF" || exit 8
    rc=0; out=$(pq_ir_map "$R") || rc=$?
    printf "%s\n" "$rc" > "$G/rc"; printf "%s" "$out" > "$G/out"'
  local i; for i in $(seq 1 40); do [ -e "$G/tick/pq-ti-map.$s12.building" ] || break; sleep 0.25; done
}
gone() { [ ! -e "$G/tick/$1" ]; }
gcase "$IR"
gone "pq-ti-map.$S1.tmp.111" && gone "pq-ti-map.$S1.tmp.112" && ok || bad "G1: old temp files left: $(ls "$G/tick")"
[ "$(grep -c '^PREQUEUE impact-map tmp-gc removed=3 older_than=900s$' "$G/log.txt" 2>/dev/null)" = 1 ] \
  && ok || bad "G1: want one 'tmp-gc removed=3 older_than=900s' line (two G1 files + the G2 file), got: $(cat "$G/log.txt" 2>/dev/null)"
gone "tick-9.pq-ti-map.$S1.tmp.113" && ok || bad "G2: the old inline-name temp file was left"
[ -e "$G/tick/pq-ti-map.$S2.tmp.114" ] && ok || bad "G3: a live build's temp file was removed"
[ -e "$G/tick/other.tmp.5" ] && [ -e "$G/tick/pq-ti-map.$S3" ] && [ -d "$G/tick/pq-ti-map.$S3.building" ] \
  && ok || bad "G4: a file outside the pattern was removed: $(ls "$G/tick")"
[ "$(cat "$G/rc")" = 1 ] && [ ! -s "$G/out" ] && [ "$(grep -c . "$G/count")" = 1 ] \
  && ok || bad "G5: want rc 1, empty stdout, one build; got rc=$(cat "$G/rc") out='$(cat "$G/out")' builds=$(grep -c . "$G/count")"
# GM1
sed '/^  _pq_ir_tmp_gc "\$MC_TICK_DIR" "\$t"$/d' "$IR" > "$T/ir-gm1.sh"
if cmp -s "$IR" "$T/ir-gm1.sh"; then
  bad "GM1: impact-reuse.sh has no '_pq_ir_tmp_gc \"\$MC_TICK_DIR\" \"\$t\"' line to delete"
else
  gcase "$T/ir-gm1.sh"
  gone "pq-ti-map.$S1.tmp.111" && bad "GM1: with the gc call deleted the temp file is still removed — G1 does not pin the call" || ok
fi

echo "mc-project-knobs.bh-11207: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
