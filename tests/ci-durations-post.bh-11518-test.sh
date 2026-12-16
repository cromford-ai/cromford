#!/bin/bash
# tests/ci-durations-post.bh-11518-test.sh — bin/ci-durations.sh post makes a
# missing JOBS_URL or token visible under GitHub Actions, and a post round-trips
# through the real worker into fetch (BH-11518).
#
#   D1  configured, GITHUB_ACTIONS=true: post --run-id 11518001 to the REAL
#       worker (tests/lib/ci-durations-worker.bh-5653.mjs over node:sqlite)
#       -> "posted run 11518001: 2 rows", no ::warning::; then fetch writes
#       `# source: api` with the two rc 0 suites at their seconds, not the rc 1 one
#   D2  not configured, no GITHUB_ACTIONS -> rc 0, stdout is exactly the old
#       skip line, and the worker gets no request
#   D3  not configured under GITHUB_ACTIONS=true (no token; empty JOBS_URL with
#       a token) -> 2 lines: the old line first, then one ::warning:: that names
#       JOBS_URL and CI_DURATIONS_TOKEN; still rc 0 and no request
#   D4  GITHUB_ACTIONS=false -> no ::warning::
#   D5  the token is in no output file
set -uo pipefail
. "$(dirname "$0")/lib/scratch.sh" || exit 1
DIR=$(cd "$(dirname "$0")/.." && pwd)
"$DIR/bin/llm-sites-build.sh" --compose --repo "$DIR" >/dev/null || { echo "FAIL: cannot compose catalog/llm-sites.json"; exit 1; }
[ -f "$DIR/catalog/lanes.json" ] || "$DIR/bin/lanes-build.sh" --root "$DIR" --write >/dev/null || { echo "FAIL: cannot compose catalog/lanes.json"; exit 1; }
CDS="$DIR/bin/ci-durations.sh"
SRV="$DIR/tests/lib/ci-durations-worker.bh-5653.mjs"
PASS=0 FAIL=0
ok()  { PASS=$((PASS + 1)); echo "  ok   $1"; }
bad() { FAIL=$((FAIL + 1)); echo "  FAIL $1"; }
command -v node >/dev/null 2>&1 && command -v python3 >/dev/null 2>&1 || { echo "SKIP: node/python3 missing"; exit 0; }
TOK=fixture-ci-token
OLD='ci-durations: post skipped, not configured (no JOBS_URL or token)'
mkdir -p "$T/h" "$T/td"
# HARNESS is a scratch tree with no env/global.env, so no live secret is read.
export HARNESS="$T/h" CI_DURATIONS_CACHE="$T/cache/api.tsv" CI_DURATIONS_GH="$T/no-gh"
unset CI_DURATIONS_TOKEN HARNESS_SECRET GITHUB_ACTIONS
printf 'tests/alpha-test.sh\t12.5\t0\ntests/beta-test.sh\t3\t0\ntests/broken-test.sh\t40\t1\n' > "$T/td/shard-0.tsv"

PIDS=()
# srv <name> worker|canned [<status> <body file>] -> PORT, or rc 3 (no node:sqlite)
srv() {
  local n="$1"; shift
  : > "$T/$n.log"; : > "$T/$n.port"
  node "$SRV" "$1" "$T/$n.log" "${@:2}" > "$T/$n.port" 2> "$T/$n.err" &
  local pid=$!; PIDS+=("$pid")
  for _ in $(seq 1 100); do [ -s "$T/$n.port" ] && break; kill -0 "$pid" 2>/dev/null || break; sleep 0.05; done
  PORT=$(head -1 "$T/$n.port")
  if [ -z "$PORT" ]; then wait "$pid"; return $?; fi
}
stop_all() { local p; for p in "${PIDS[@]}"; do kill "$p" 2>/dev/null; done; }

echo "D1: post to the real worker, then fetch reads it back"
srv w1 worker; src=$?
if [ "$src" = 3 ]; then
  echo "SKIP D1: node:sqlite unavailable in this runtime"
elif [ -z "$PORT" ]; then
  bad "D1 the worker did not start: $(cat "$T/w1.err")"
else
  W1="$PORT"
  GITHUB_ACTIONS=true JOBS_URL="http://127.0.0.1:$W1" CI_DURATIONS_TOKEN=$TOK "$CDS" post --run-id 11518001 --timings-dir "$T/td" > "$T/d1.out" 2> "$T/d1.err"; rc=$?
  [ "$rc" = 0 ] && ok "D1 post rc 0" || bad "D1 post rc=$rc $(cat "$T/d1.out" "$T/d1.err")"
  grep -qxF 'ci-durations: posted run 11518001: 2 rows' "$T/d1.out" && ok "D1 posted 2 rows" || bad "D1 out: $(cat "$T/d1.out" "$T/d1.err")"
  grep -q '::warning::' "$T/d1.out" "$T/d1.err" && bad "D1 a configured post warned: $(cat "$T/d1.out")" || ok "D1 no warning when configured"
  JOBS_URL="http://127.0.0.1:$W1" CI_DURATIONS_TOKEN=$TOK "$CDS" fetch --out "$T/d1.tsv" --root "$DIR" > "$T/d1f.out" 2> "$T/d1f.err"; rc=$?
  [ "$rc" = 0 ] && ok "D1 fetch rc 0" || bad "D1 fetch rc=$rc $(cat "$T/d1f.out" "$T/d1f.err")"
  [ "$(head -1 "$T/d1.tsv")" = "# source: api" ] && ok "D1 fetch source=api" || bad "D1 first line: $(head -1 "$T/d1.tsv") $(cat "$T/d1f.out" "$T/d1f.err")"
  python3 - "$T/d1.tsv" <<'PY' && ok "D1 fetch holds alpha 12.5 and beta 3 from run 11518001, not the rc 1 suite" || bad "D1 rows: $(cat "$T/d1.tsv")"
import sys
rows = {}
for line in open(sys.argv[1]):
    if line.startswith("#") or not line.strip():
        continue
    f = line.rstrip("\n").split("\t")
    rows[f[0]] = (float(f[1]), int(f[2]))
assert rows.get("tests/alpha-test.sh") == (12.5, 11518001), rows
assert rows.get("tests/beta-test.sh") == (3.0, 11518001), rows
assert "tests/broken-test.sh" not in rows, rows
PY
  grep -q '^GET /api/ci/suite-durations auth=yes$' "$T/w1.log" && ok "D1 the fetch asked the worker" || bad "D1 log: $(cat "$T/w1.log")"
fi

printf '{}' > "$T/empty.json"
srv c2 canned 200 "$T/empty.json"; C2="$PORT"

echo "D2: not configured outside Actions -> the old line only"
JOBS_URL="http://127.0.0.1:$C2" "$CDS" post --run-id 11518002 --timings-dir "$T/td" > "$T/d2.out" 2> "$T/d2.err"; rc=$?
[ "$rc" = 0 ] && ok "D2 rc 0" || bad "D2 rc=$rc"
[ "$(cat "$T/d2.out")" = "$OLD" ] && ok "D2 stdout is exactly the old skip line" || bad "D2 out: $(cat "$T/d2.out" "$T/d2.err")"

echo "D3: not configured under GITHUB_ACTIONS=true -> one ::warning::"
GITHUB_ACTIONS=true JOBS_URL="http://127.0.0.1:$C2" "$CDS" post --run-id 11518003 --timings-dir "$T/td" > "$T/d3a.out" 2> "$T/d3a.err"; rc=$?
GITHUB_ACTIONS=true JOBS_URL= CI_DURATIONS_TOKEN=$TOK "$CDS" post --run-id 11518003 --timings-dir "$T/td" > "$T/d3b.out" 2> "$T/d3b.err"; rc2=$?
for c in a:$rc b:$rc2; do
  f="$T/d3${c%%:*}.out"; r="${c#*:}"
  [ "$r" = 0 ] && ok "D3${c%%:*} rc 0" || bad "D3${c%%:*} rc=$r"
  [ "$(grep -c . "$f")" = 2 ] && ok "D3${c%%:*} exactly 2 lines" || bad "D3${c%%:*} lines: $(cat "$f")"
  [ "$(sed -n 1p "$f")" = "$OLD" ] && ok "D3${c%%:*} the old line comes first" || bad "D3${c%%:*} line 1: $(sed -n 1p "$f")"
  L2=$(sed -n 2p "$f")
  case "$L2" in
    "::warning::ci-durations: post skipped"*JOBS_URL*CI_DURATIONS_TOKEN*) ok "D3${c%%:*} line 2 is a ::warning:: naming JOBS_URL and CI_DURATIONS_TOKEN" ;;
    *) bad "D3${c%%:*} line 2: $L2" ;;
  esac
done
[ ! -s "$T/c2.log" ] && ok "D2/D3 the worker received no request" || bad "D2/D3 requests: $(cat "$T/c2.log")"

echo "D4: GITHUB_ACTIONS=false -> no warning"
GITHUB_ACTIONS=false JOBS_URL= CI_DURATIONS_TOKEN=$TOK "$CDS" post --run-id 11518004 --timings-dir "$T/td" > "$T/d4.out" 2> "$T/d4.err"; rc=$?
[ "$rc" = 0 ] && [ "$(cat "$T/d4.out")" = "$OLD" ] && ok "D4 GITHUB_ACTIONS=false: the old line only" || bad "D4 rc=$rc $(cat "$T/d4.out" "$T/d4.err")"
grep -q '::warning::' "$T/d2.out" "$T/d4.out" && bad "D4 a warning outside Actions" || ok "D4 no ::warning:: outside Actions"

echo "D5: the token is never printed"
leak=$(grep -lF "$TOK" "$T"/d*.out "$T"/d*.err "$T"/d1.tsv 2>/dev/null)
[ -z "$leak" ] && ok "D5 the token is in no output" || bad "D5 the token leaked into: $leak"

stop_all
echo "PASS=$PASS FAIL=$FAIL"
[ "$FAIL" = 0 ]
