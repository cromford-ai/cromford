#!/bin/bash
# tests/metrics-collect-once.bh-11921-test.sh: bin/metrics-collect.sh records a
# build one time, for any number of build folders, and rotates the old
# logs/metrics.csv one time (BH-11921).
#
#   T1  3,000 folders of one project, 3 runs: 3,000 rows, not more
#   R1  a lost or cut seen file adds no row (a project, and the unresolved rows)
#   R2  the one-time rotation: the archive holds the old bytes, the unique rows
#       stay in their first order, a second run does not touch the archive
#   R3  a failed gzip: the CSV is unchanged, no archive, one alert; the next run
#       completes, and a leftover temp file does not count as done
#   R4  logs/metrics.csv read with the parse of bin/reopen-metrics.sh
# hub-load: the lane reads its project list through bin/fleet-conf.sh.
# Run: HARNESS_TEST_SANDBOX=1 bash tests/metrics-collect-once.bh-11921-test.sh
set -uo pipefail
. "$(dirname "$0")/lib/scratch.sh" || exit 1
DIR=$(cd "$(dirname "$0")/.." && pwd)
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); }
bad() { FAIL=$((FAIL+1)); echo "FAIL: $1"; }
eq()  { if [ "$2" = "$3" ]; then ok; else bad "$1: want [$3] got [$2]"; fi; }
[ -f "$DIR/bin/metrics-collect.sh" ] || { echo "FAIL: bin/metrics-collect.sh is missing"; exit 1; }
HDR="build_dir,project,key,started,pr_at,merged_at,result_kind,size,fix_rounds,conflict_defers,duration_min"
export PL_DISPATCH_SPREAD_PCT=0 LANE_GATE_DISABLE=1
unset FLEET_CONF REGISTRY_SOURCE PL_STATE_DIR PL_PROJECT PL_LANE 2>/dev/null || true

# rig <name>: a scratch harness with the real lane and its libs. Sets R.
rig() {
  R="$T/$1"
  mkdir -p "$R/bin" "$R/logs" "$R/state" "$R/builds" "$R/env" "$R/stub"
  printf '#!/bin/bash\nprintf "%%s\\n" "$*" >> "%s/alerts"\nexit 0\n' "$R" > "$R/bin/alert-line.sh"
  chmod +x "$R/bin/alert-line.sh"
  local s
  for s in bin/metrics-collect.sh bin/project-lane-run.sh bin/fleet-conf.sh bin/fleet-projects-or-alert.sh; do
    scratch_install_closure "$s" "$R" > "$R/closure.log" || bad "setup $1: the closure of $s"
  done
  printf 'p1 o/p1 - - 2 local\n' > "$R/fleet.conf"
}
run() { # run <rig> [args]: one collector run
  local r="$1"; shift
  HARNESS="$r" FLEET_CONF="$r/fleet.conf" PATH="$r/stub:$PATH" bash "$r/bin/metrics-collect.sh" "$@" >> "$r/run.out" 2>&1
}
mkbuild() { # mkbuild <rig> <dir> <RESULT word>
  mkdir -p "$1/builds/$2"
  printf '%s https://github.com/o/x/pull/1\n' "$3" > "$1/builds/$2/RESULT"
  printf '2026-10-13 01:00:00Z start\n2026-10-13 01:20:00Z [x] PR created\n2026-10-13 01:30:00Z end\n' > "$1/builds/$2/pipeline.log"
}
lines() { if [ -f "$1" ]; then grep -c . "$1"; else echo 0; fi; }
uniq_ids() { cut -d, -f1 "$1" 2>/dev/null | sort -u | grep -c .; }

# T1: about 100 s of CPU would go to pipeline.log dates, so these folders hold a
# RESULT only. It runs beside the other cases.
rig t1; T1R="$R"
(cd "$T1R/builds" && seq -f 'p1-BH-%.0f-202610130001' 1 3000 | xargs mkdir)
for d in "$T1R"/builds/*/; do echo PR_CREATED > "${d}RESULT"; done
( run "$T1R" p1; run "$T1R" p1; run "$T1R" p1 ) &
T1PID=$!

# R1: the row is the record, the seen file is a cache.
rig r1
for i in 1 10 2; do mkbuild "$R" "p1-BH-$i-202610130001" PR_CREATED; done
run "$R" p1
eq "R1 three folders, three rows" "$(lines "$R/state/metrics-collect/p1/rows.csv")" 3
rm -f "$R/state/metrics-collect/p1/seen.txt"
mkbuild "$R" "p1-BH-100-202610130001" PR_CREATED
run "$R" p1
eq "R1 seen.txt deleted: only the new folder adds a row" "$(cut -d, -f3 "$R/state/metrics-collect/p1/rows.csv" | paste -sd' ' -)" "BH-1 BH-10 BH-2 BH-100"
# An id that only the legacy file, or only the pre-BH-5944 CSV, holds.
rig r1b
mkbuild "$R" p1-BH-1-202610130001 PR_CREATED; mkbuild "$R" p1-BH-2-202610130001 PR_CREATED
{ echo "$HDR"; echo "p1-BH-1-202610130001,p1,BH-1,,,,PR_CREATED,,0,0,"; } > "$R/logs/metrics.csv"
run "$R" p1
eq "R1 a build in the old CSV only is not recorded again" "$(cut -d, -f3 "$R/state/metrics-collect/p1/rows.csv")" BH-2
rm -f "$R/state/metrics-collect/p1/seen.txt"
run "$R" p1
eq "R1 a build in legacy.csv only is not recorded again" "$(cut -d, -f3 "$R/state/metrics-collect/p1/rows.csv")" BH-2
# The unresolved rows: 2,100 seen lines, the 3 live folders are the oldest.
rig r1u
mkdir -p "$R/state/metrics-collect"
for i in 1 2 3; do mkbuild "$R" "zz-BH-$i-202610130001" PR_CREATED; echo "zz-BH-$i-202610130001"; done > "$R/state/metrics-collect/unresolved.seen.txt"
seq -f 'zz-OLD-%g' 1 2097 >> "$R/state/metrics-collect/unresolved.seen.txt"
run "$R"; run "$R"
eq "R1 an unresolved folder older than the last 2,000 is not recorded again" "$(lines "$R/state/metrics-collect/unresolved.csv")" 0

# R2: 5 unique rows and 95 duplicates.
old_csv() { # old_csv <file>: 100 rows, 5 unique, first order e d c b a
  local i k
  echo "$HDR" > "$1"
  for i in $(seq 1 20); do for k in e d c b a; do echo "old-$k,p1,BH-$k,2026-10-01 01:00:00Z,,,PR_MERGED,,0,0,10"; done; done >> "$1"
}
firsts() { tail -n +2 "$1" | cut -d, -f1 | paste -sd' ' -; }
rig r2
old_csv "$R/logs/metrics.csv"; cp "$R/logs/metrics.csv" "$R/before.csv"
run "$R"
A="$R/state/metrics-collect/archive/metrics-pre-bh-11921.csv.gz"
gzip -dc "$A" > "$R/unzipped.csv" 2>/dev/null
if cmp -s "$R/unzipped.csv" "$R/before.csv"; then ok; else bad "R2 the archive must unzip to the original bytes"; fi
eq "R2 the 5 unique rows stay, in the first order" "$(firsts "$R/logs/metrics.csv")" "old-e old-d old-c old-b old-a"
eq "R2 the header is line 1" "$(head -1 "$R/logs/metrics.csv")" "$HDR"
touch -d '2026-01-02 03:04:05Z' "$A" 2>/dev/null
S1=$(stat -c '%Y %s' "$A" 2>/dev/null; cksum < "$A" 2>/dev/null)
mkbuild "$R" p1-BH-9-202610130001 PR_CREATED
run "$R"
eq "R2 a second run leaves the archive as it is" "$(stat -c '%Y %s' "$A" 2>/dev/null; cksum < "$A" 2>/dev/null)" "$S1"
eq "R2 one archive file" "$(find "$R/state/metrics-collect/archive" -type f 2>/dev/null | wc -l | tr -d ' ')" 1
eq "R2 a new build is still added" "$(firsts "$R/logs/metrics.csv")" "old-e old-d old-c old-b old-a p1-BH-9-202610130001"

# R2b: the state of a box today: legacy.csv exists, and rows.csv, unresolved.csv
# and the CSV hold duplicates. One dispatch cleans all of them.
rig r2b
M="$R/state/metrics-collect"; mkdir -p "$M/p1"
old_csv "$R/logs/metrics.csv"; cp "$R/logs/metrics.csv" "$R/before.csv"
tail -n +2 "$R/logs/metrics.csv" > "$M/legacy.csv"
mkbuild "$R" p1-BH-7-202610130001 PR_CREATED
ROW7="p1-BH-7-202610130001,p1,BH-7,2026-10-13 01:00:00Z,2026-10-13 01:20:00Z,,PR_CREATED,,0,0,30"
{ echo "$ROW7"; echo "p1-BH-8-202610130001,p1,BH-8,,,,FAILED,,0,0,"; echo "$ROW7"; echo "$ROW7"; } > "$M/p1/rows.csv"
{ echo "zz-1,,zz-1,,,,FAILED,,0,0,"; echo "zz-1,,zz-1,,,,FAILED,,0,0,"; } > "$M/unresolved.csv"
# A project that left fleet.conf has no run of its own to clean its rows.
mkdir -p "$M/gone"
{ echo "gone-1,gone,X-1,,,,FAILED,,0,0,"; echo "gone-1,gone,X-1,,,,FAILED,,0,0,"; } > "$M/gone/rows.csv"
run "$R" --dispatch
for i in $(seq 1 150); do [ "$(lines "$M/p1/rows.csv")" = 2 ] && break; sleep 0.2; done  # soak-ok: the step of a bounded wait that ends when the detached run cleaned the rows
eq "R2b the project's own run removes its duplicate rows and keeps the order" "$(cut -d, -f3 "$M/p1/rows.csv" | paste -sd' ' -)" "BH-7 BH-8"
eq "R2b legacy.csv is unique" "$(lines "$M/legacy.csv")" 5
eq "R2b unresolved.csv is unique" "$(lines "$M/unresolved.csv")" 1
eq "R2b the aggregate is unique" "$(firsts "$R/logs/metrics.csv")" "old-e old-d old-c old-b old-a gone-1 p1-BH-7-202610130001 p1-BH-8-202610130001 zz-1"
gzip -dc "$M/archive/metrics-pre-bh-11921.csv.gz" > "$R/unzipped.csv" 2>/dev/null
if cmp -s "$R/unzipped.csv" "$R/before.csv"; then ok; else bad "R2b the archive must hold the CSV as it was before the dispatch"; fi

# R3: a gzip that fails.
rig r3
mkbuild "$R" p1-BH-1-202610130001 PR_CREATED
old_csv "$R/logs/metrics.csv"; cp "$R/logs/metrics.csv" "$R/before.csv"
printf '#!/bin/bash\necho partial\nexit 1\n' > "$R/stub/gzip"; chmod +x "$R/stub/gzip"
run "$R"; RC=$?
eq "R3 a failed gzip does not fail the run" "$RC" 0
if cmp -s "$R/logs/metrics.csv" "$R/before.csv"; then ok; else bad "R3 the CSV must be byte-identical after a failed gzip"; fi
eq "R3 no file stays in the archive dir" "$(find "$R/state/metrics-collect/archive" -type f 2>/dev/null | wc -l | tr -d ' ')" 0
eq "R3 one alert line" "$(lines "$R/alerts")" 1
grep -q -- '--id metrics-collect:rotate --severity warn' "$R/alerts" 2>/dev/null && ok || bad "R3 the alert has its fixed id and severity: $(cat "$R/alerts" 2>/dev/null)"
grep -qE '[0-9]+ (KB|MB)' "$R/alerts" 2>/dev/null && ok || bad "R3 the alert names the free space: $(cat "$R/alerts" 2>/dev/null)"
eq "R3 collection continues" "$(lines "$R/state/metrics-collect/p1/rows.csv")" 1
# A dispatch calls the aggregate two times. The project runs are stubbed out:
# each is a process of its own.
printf '#!/bin/bash\nexit 0\n' > "$R/bin/project-lane-run.sh"; rm -f "$R/alerts"
run "$R" --dispatch
eq "R3 one alert line per dispatch" "$(lines "$R/alerts")" 1
rm -f "$R/stub/gzip"
mkdir -p "$R/state/metrics-collect/archive"
printf 'half a gzip' > "$R/state/metrics-collect/archive/.metrics-pre-bh-11921.csv.gz.tmp"
run "$R"
gzip -dc "$R/state/metrics-collect/archive/metrics-pre-bh-11921.csv.gz" > "$R/unzipped.csv" 2>/dev/null
if cmp -s "$R/unzipped.csv" "$R/before.csv"; then ok; else bad "R3 the next run completes the rotation, also with a leftover temp file"; fi
eq "R3 then the CSV has the unique rows and the new one" "$(firsts "$R/logs/metrics.csv")" "old-e old-d old-c old-b old-a p1-BH-1-202610130001"

# R4: the reader's own count.
rig r4
for i in 1 2 3 4 5 6; do mkbuild "$R" "p1-BH-$i-202610130001" PR_MERGED; done
for i in 7 8; do mkbuild "$R" "p1-BH-$i-202610130001" FAILED; done
run "$R" p1; run "$R" p1
cat "$R/state/metrics-collect/p1/rows.csv" "$R/state/metrics-collect/p1/rows.csv" > "$R/dup" && cp "$R/dup" "$R/state/metrics-collect/p1/rows.csv"
run "$R" p1
READER=$(awk '/^    MG=\$\(awk/ { on = 1 } on { print } on && /metrics\.csv"/ { exit }' "$DIR/bin/reopen-metrics.sh")
if [ -n "$READER" ]; then ok; else bad "R4 bin/reopen-metrics.sh has no MG= reader"; fi
MG=$(H="$R" P=p1 SINCE=20261001 bash -c "$READER"'; echo "$MG"')
eq "R4 the reader of bin/reopen-metrics.sh counts each merged build one time" "$MG" 6

wait "$T1PID"
eq "T1 3,000 folders and 3 runs: 3,000 lines in rows.csv" "$(lines "$T1R/state/metrics-collect/p1/rows.csv")" 3000
eq "T1 3,000 unique build names" "$(uniq_ids "$T1R/state/metrics-collect/p1/rows.csv")" 3000
eq "T1 logs/metrics.csv: the header and 3,000 rows" "$(lines "$T1R/logs/metrics.csv")" 3001

echo "metrics-collect-once: $PASS passed, $FAIL failed"
[ "$FAIL" = 0 ]
