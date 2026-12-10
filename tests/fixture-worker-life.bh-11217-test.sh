#!/bin/bash
# tests/fixture-worker-life.bh-11217-test.sh — BH-11217: the life of the jobs
# fixture worker tests/lib/project-lease.bh-6883.mjs is a knob,
# PL_FIXTURE_LIFE_S (positive integer, default 180), and the migration-lane
# fixture tests/lib/migration-lane.bh-8704.sh starts it with 900 s. Before
# this, the worker always exited after 180 s, and a migration-lane suite that
# ran longer on a slow host got curl rc 7 on every later case.
#
#   W1  no PL_FIXTURE_LIFE_S: GET /__life answers 180
#   W2  PL_FIXTURE_LIFE_S=2: /__life answers 2, and the worker exits in 10 s
#   W3  "", 0, abc, -5, 1.5: /__life answers 180 each
#   W4  the worker of the sourced migration-lane fixture: /__life answers 900
#
# Each case starts its own worker on port 0 in its own dir. Only 127.0.0.1.
# Run from anywhere: HARNESS_TEST_SANDBOX=1 bash tests/fixture-worker-life.bh-11217-test.sh
set -uo pipefail
# shellcheck source=tests/lib/scratch.sh
. "$(dirname "$0")/lib/scratch.sh" || exit 1
DIR=$(cd "$(dirname "$0")/.." && pwd)
SRV="$DIR/tests/lib/project-lease.bh-6883.mjs"
FIX="$DIR/tests/lib/migration-lane.bh-8704.sh"
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); echo "  ok   $1"; }
bad() { FAIL=$((FAIL+1)); echo "  FAIL $1"; }
for c in node jq curl; do
  command -v "$c" >/dev/null 2>&1 || { echo "SKIP: $c missing"; exit 0; }
done
node -e "import('node:sqlite').then(()=>process.exit(0),()=>process.exit(3))" 2>/dev/null \
  || { echo "SKIP: node:sqlite unavailable in this runtime"; exit 0; }

# The worker imports two git-ignored renders. CI writes them before the tests
# (config/harness-ci/160-tests-shard/150-*); a fresh checkout has neither.
# Same step as tests/lib/human-gate-harness.sh.
[ -f "$DIR/catalog/lanes.json" ] || (cd "$DIR" && bin/lanes-build.sh --write) > "$T/lanes.out" 2>&1 \
  || { echo "setup: bin/lanes-build.sh --write failed: $(tail -3 "$T/lanes.out")"; exit 1; }
[ -f "$DIR/catalog/llm-sites.json" ] || (cd "$DIR" && bin/llm-sites-build.sh --compose) > "$T/ls.out" 2>&1 \
  || { echo "setup: bin/llm-sites-build.sh --compose failed: $(tail -3 "$T/ls.out")"; exit 1; }

PIDS=()
trap 'for p in "${PIDS[@]}"; do kill "$p" 2>/dev/null; done' EXIT

# start_worker <dir> [life]: starts one worker; prints "<pid> <port>".
# With no second argument PL_FIXTURE_LIFE_S is unset.
start_worker() {
  local d="$1"; mkdir -p "$d"; : > "$d/srv.port"
  if [ "$#" -ge 2 ]; then
    PL_FIXTURE_LIFE_S="$2" node "$SRV" "$d/srv.log" > "$d/srv.port" 2> "$d/srv.err" &
  else
    ( unset PL_FIXTURE_LIFE_S; exec node "$SRV" "$d/srv.log" > "$d/srv.port" 2> "$d/srv.err" ) &
  fi
  local pid=$!
  for _ in $(seq 1 200); do [ -s "$d/srv.port" ] && break; kill -0 "$pid" 2>/dev/null || break; sleep 0.05; done
  echo "$pid $(head -1 "$d/srv.port")"
}
life_of() { curl -s -m 5 "http://127.0.0.1:$1/__life" | jq -r '.life_s // "none"' 2>/dev/null; }

echo "W1 no PL_FIXTURE_LIFE_S: the default life is 180"
read -r P1 PORT1 < <(start_worker "$T/w1"); PIDS+=("$P1")
got=$(life_of "$PORT1")
[ "$got" = 180 ] && ok "W1 /__life=180" || bad "W1 /__life=$got (want 180; err: $(cat "$T/w1/srv.err"))"
kill "$P1" 2>/dev/null

echo "W2 PL_FIXTURE_LIFE_S=2: the life is 2 and the worker exits on time"
read -r P2 PORT2 < <(start_worker "$T/w2" 2); PIDS+=("$P2")
got=$(life_of "$PORT2")
[ "$got" = 2 ] && ok "W2 /__life=2" || bad "W2 /__life=$got (want 2)"
gone=0
for _ in $(seq 1 100); do kill -0 "$P2" 2>/dev/null || { gone=1; break; }; sleep 0.1; done
[ "$gone" = 1 ] && ok "W2 worker exited within 10 s" || { bad "W2 worker still alive after 10 s"; kill "$P2" 2>/dev/null; }

echo "W3 an invalid PL_FIXTURE_LIFE_S uses 180"
i=0
for v in "" 0 abc -5 1.5; do
  i=$((i+1))
  read -r P3 PORT3 < <(start_worker "$T/w3-$i" "$v"); PIDS+=("$P3")
  got=$(life_of "$PORT3")
  [ "$got" = 180 ] && ok "W3 '$v' -> /__life=180" || bad "W3 '$v' -> /__life=$got (want 180)"
  kill "$P3" 2>/dev/null
done

echo "W4 the migration-lane fixture starts its worker with a life of 900"
got=$(
  # The fixture uses $T and installs its own EXIT trap that stops its worker.
  T="$T/w4"; mkdir -p "$T"
  unset ML_FIXTURE_LIFE_S PL_FIXTURE_LIFE_S
  # shellcheck source=tests/lib/migration-lane.bh-8704.sh
  . "$FIX" > "$T/fixture.out" 2>&1 || exit 1
  curl -s -m 5 "$JOBS_URL/__life" | jq -r '.life_s // "none"' 2>/dev/null
)
if grep -q '^SKIP' "$T/w4/fixture.out" 2>/dev/null; then
  echo "  skip W4: $(grep '^SKIP' "$T/w4/fixture.out" | head -1)"
else
  [ "$got" = 900 ] && ok "W4 migration-lane worker /__life=900" \
    || bad "W4 migration-lane worker /__life=$got (want 900; $(head -3 "$T/w4/fixture.out" 2>/dev/null))"
fi

echo "fixture-worker-life.bh-11217: $PASS passed, $FAIL failed"
[ "$FAIL" = 0 ]
