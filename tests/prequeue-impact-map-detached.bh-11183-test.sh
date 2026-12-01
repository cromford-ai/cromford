#!/bin/bash
# tests/prequeue-impact-map-detached.bh-11183-test.sh — BH-11183: the
# pre-queue impact reuse never builds its test-impact map inside the gate.
#
# WHY. On the hub a map build takes about 2 minutes and the fast lint set
# spends about 125 s of the gate's 180 s call budget. The inline build was cut
# by the budget on every tick (2026-12-01: 55 empty .tmp maps, 0 maps, 206
# PREQUEUE_CALL_TIMEOUT call=resolve/impact-reuse lines since 11-27), so
# #11183, #11134 and others held READY and never reached their dispatch.
#
#   M1  no map: pq_ir_map answers rc 1 at once (well under the build's time)
#       and starts one build
#   M2  a second ask while that build runs starts no second build
#   M3  the build ends: the map is there, keyed by the root sha only, and a
#       later tick (another MC_TICK_ID) gets it with no new build
#   M4  a claim older than MC_PREQUEUE_IMPACT_MAP_BUILD_S (a dead build) is
#       taken again: one new build
#   M5  the root moves during the build: no map for the old sha, the claim
#       is gone
#
# Driven: the real impact-reuse.sh, a fake bin/test-impact.sh in a real git
# root that counts its builds and sleeps. No network.
set -uo pipefail
. "$(dirname "$0")/lib/scratch.sh" || exit 1
DIR=$(cd "$(dirname "$0")/.." && pwd)
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); }
bad() { FAIL=$((FAIL+1)); echo "FAIL: $1"; }
command -v git >/dev/null || { echo "git missing — skipping"; exit 0; }
LIB="${IR_LIB:-$DIR/bin/lib/mc-prequeue.d/impact-reuse.sh}"
[ -f "$LIB" ] || exit 1   # impact: bin/lib/mc-prequeue.d/impact-reuse.sh

R="$T/root"; mkdir -p "$R/bin" "$R/tests"
cat > "$R/bin/test-impact.sh" <<'EOF'
#!/bin/bash
out=""; while [ $# -gt 0 ]; do [ "$1" = --out ] && out="$2"; shift; done
echo build >> "$FAKE_COUNT"
sleep "${FAKE_SLEEP:-3}"
[ -f "$FAKE_MOVE" ] && git -C "$FAKE_ROOT" commit -q --allow-empty -m moved
printf 'tests/a.sh\tself\tbin/a.sh\n' > "$out"
EOF
chmod +x "$R/bin/test-impact.sh"
git -C "$R" init -q && git -C "$R" -c user.email=t@t -c user.name=t commit -q --allow-empty -m a
export GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@t GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@t
export FAKE_COUNT="$T/count" FAKE_MOVE="$T/move" FAKE_ROOT="$R" FAKE_SLEEP=3
export MC_TICK_DIR="$T/tick" MC_TICK_ID=tick-1
unset HARNESS_TEST_SANDBOX MC_PREQUEUE_IMPACT_MAP
: > "$FAKE_COUNT"

# The gate's helpers the map step reads; no settings row.
pq_knob() { printf ''; }
mc_safe_name() { printf '%s' "${1//[^A-Za-z0-9._-]/_}"; }
# shellcheck source=bin/lib/mc-prequeue.d/impact-reuse.sh
. "$LIB" || exit 1

builds() { wc -l < "$FAKE_COUNT" | tr -d ' '; }
wait_idle() { local i; for i in $(seq 1 40); do ls "$MC_TICK_DIR"/*.building >/dev/null 2>&1 || return 0; sleep 0.5; done; return 1; }
sha=$(git -C "$R" rev-parse HEAD)

# M1
t0=$SECONDS; rc=0; out=$(pq_ir_map "$R") || rc=$?; took=$((SECONDS - t0))
[ "$rc" = 1 ] && [ -z "$out" ] && [ "$took" -le 1 ] && ok || bad "M1: no map answers rc 1 at once (rc=$rc took=${took}s out=$out)"
sleep 0.5
[ "$(builds)" = 1 ] && ok || bad "M1: one build started (builds=$(builds))"
# M2
rc=0; pq_ir_map "$R" >/dev/null || rc=$?
[ "$rc" = 1 ] && [ "$(builds)" = 1 ] && ok || bad "M2: no second build while one runs (rc=$rc builds=$(builds))"
# M3
wait_idle || bad "M3: the build never ended"
MC_TICK_ID=tick-2; rc=0; out=$(pq_ir_map "$R") || rc=$?
[ "$rc" = 0 ] && [ "$out" = "$MC_TICK_DIR/pq-ti-map.${sha:0:12}" ] && [ -s "$out" ] && ok || bad "M3: a later tick gets the map (rc=$rc out=$out)"
[ "$(builds)" = 1 ] && ok || bad "M3: no new build (builds=$(builds))"
grep -q '\.tmp\.' <<<"$(ls "$MC_TICK_DIR")" && bad "M3: a .tmp file was left" || ok
# M4
git -C "$R" commit -q --allow-empty -m b; sha=$(git -C "$R" rev-parse HEAD)
mkdir "$MC_TICK_DIR/pq-ti-map.${sha:0:12}.building"; touch -t 202001010000 "$MC_TICK_DIR/pq-ti-map.${sha:0:12}.building"
rc=0; pq_ir_map "$R" >/dev/null || rc=$?; sleep 0.5
[ "$rc" = 1 ] && [ "$(builds)" = 2 ] && ok || bad "M4: a dead claim is taken again (rc=$rc builds=$(builds))"
wait_idle || bad "M4: the build never ended"
[ -s "$MC_TICK_DIR/pq-ti-map.${sha:0:12}" ] && ok || bad "M4: the map was written"
# M5
git -C "$R" commit -q --allow-empty -m c; sha=$(git -C "$R" rev-parse HEAD); touch "$FAKE_MOVE"
rc=0; pq_ir_map "$R" >/dev/null || rc=$?
wait_idle || bad "M5: the build never ended"
[ ! -e "$MC_TICK_DIR/pq-ti-map.${sha:0:12}" ] && [ ! -e "$MC_TICK_DIR/pq-ti-map.${sha:0:12}.building" ] && ok \
  || bad "M5: a map whose root moved is dropped and the claim is gone"

echo "prequeue-impact-map-detached.bh-11183: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
