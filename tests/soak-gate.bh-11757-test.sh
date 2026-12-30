#!/bin/bash
# tests/soak-gate.bh-11757-test.sh — BH-11757 (tracer BH-11759): the new-test
# soak gate, bin/soak-gate.sh.
#
# THE FEATURE UNDER TEST: `bin/soak-gate.sh --base <ref> [--project <p>]`
# selects the test files a PR added, changed or renamed (base...HEAD) and soaks
# each one. Exit 0 all pass / 1 any miss / 2 could-not-run.
#
# Selection:
#   S1  added tests/a.sh, modified tests/mc/b.sh, renamed tests/old.sh ->
#       tests/new.sh, added worker/jobs/test/x.test.js (no deps): each new path
#       gets a soak: line; tests/old.sh gets none
#   S2  added console-ui/src/y.test.js, console-ui has dependencies and no
#       node_modules: could-not-run (no node_modules in console-ui), rc 2
#   S3  deleted tests/gone.sh, added tests/lib/helper.sh, tests/fixtures/f.sh,
#       tests/lib/h.test.js, tests/fixtures/deep/k.test.ts:
#       "soak: no new or changed test files", rc 0
#   S4  added tests/README.md, tests/sub/deep.sh, bin/x.test.js: not selected;
#       a test added or changed only on the base branch is not selected
#       (three-dot range)
#   S5  chmod +x tests/a.sh only: not selected
#   S6  --base nosuchref: rc 2, "soak: could-not-run (base nosuchref not found)"
#
# Knobs (settings rows through a fake jobs client, SOAK_GATE_JOBS_CLIENT):
#   K1  ci.soak.enabled.cromford=0: "soak: off (ci.soak.enabled.cromford=0)",
#       rc 0, no file selected or run
#   K2  no client, --project zz: "soak: off (ci.soak.enabled.zz=0, fallback)";
#       no client, --project cromford: on, knobs from the fallbacks
#   K3  client exits 1 for every key: runs=5 parallel=2 source=fallback
#   K4  runs=3 parallel=0: source=row; runs=abc: runs=5; runs=0: runs=5;
#       parallel=-1: parallel=2; enabled=yes (bad value): fallback
#   K3/K4 also count the runs: fallbacks = 7 runs; runs=3 parallel=0 = "3/3 passed"
#
# Runner (BH-11759 T4):
#   R1  clean tests/clean.sh: "soak: 7/7 passed tests/clean.sh", rc 0
#   R2  tests/flaky.sh fails when its flock'd counter % 3 == 0: "soak: 5/7
#       passed tests/flaky.sh", rc 1; a passing file and a could-not-run file
#       in the same run keep rc 1 (a miss wins)
#   R3  a seam that returns 1: rc 1, "soak: static check failed", the file not
#       run; a seam that returns 0: rc 0; the seam gets <file> <base>
#   R4  a silent sleeping test, stall window 2 s: rc 2, could-not-run, no
#       "passed" line, the remaining runs not started
#   R5  HARNESS_SUITE_PROGRESS_FILE gets exactly "done tests/clean.sh run <i>",
#       i = 1..7, each once
#   K5  worker/jobs/schema.d composed by bin/schema-build.sh and applied to a
#       fresh sqlite db (sqlite3, else python3; skip with a reason if neither)
#       holds the 10 ci.soak.% seed rows with their values (TEST-CHANGE
#       BH-12035: ci.soak.jobs joined them)
#   C1  .github/workflows/harness-ci.yml holds one step "new-test soak
#       (BH-11757)" inside the lint: job, after fast always-lints, with the
#       pull_request + not-merge-queue condition
#   V1  fake gh and curl first on PATH: never called (0 vendor calls)
#
# Each case builds its own scratch repo under $T/<case>; the real gate runs
# from inside it. 0 network calls.
# Run: HARNESS_TEST_SANDBOX=1 bash tests/soak-gate.bh-11757-test.sh  (exit 0 = all pass)
set -uo pipefail
. "$(dirname "$0")/lib/scratch.sh" || exit 1
. "$(dirname "$0")/lib/wait-for.sh" || exit 1
DIR=$(cd "$(dirname "$0")/.." && pwd)
GATE="$DIR/bin/soak-gate.sh"
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); }
bad() { FAIL=$((FAIL+1)); echo "FAIL: $1"; }
[ -x "$GATE" ] || { echo "FAIL: $GATE missing or not executable"; exit 1; }
# V1: fake vendor CLIs first on PATH record any call.
VCALLS="$T/vendor.calls"
mkdir -p "$T/fakebin"
for v in gh curl; do
  printf '#!/bin/bash\necho "%s $*" >> "%s"\nexit 1\n' "$v" "$VCALLS" > "$T/fakebin/$v"
  chmod +x "$T/fakebin/$v"
done
export PATH="$T/fakebin:$PATH"

# g <repo> <cmd...> — git in the scratch repo, quiet, fixed identity.
g() { local r="$1"; shift; git -C "$r" -c user.name=t -c user.email=t@t -c init.defaultBranch=base "$@" >/dev/null 2>&1; }
# mkrepo <case> — a scratch repo with branch `base` checked out; prints its path.
mkrepo() {
  local r="$T/$1"; mkdir -p "$r"; g "$r" init -q -b base
  printf '#!/bin/bash\nexit 0\n' > "$r/README.txt"
  g "$r" add -A; g "$r" commit -q -m base
  echo "$r"
}
# put <repo> <path> [content] — write a passing test file.
put() { mkdir -p "$(dirname "$1/$2")"; printf '%s\n' "${3:-exit 0}" > "$1/$2"; }
# branch <repo> — start the PR branch off base.
branch() { g "$1" checkout -q -b pr; }
commit() { g "$1" add -A; g "$1" commit -q -m "$2"; }
# gate <repo> [args...] — run the real gate from inside the repo; output in
# $OUT, rc in $RC.
gate() {
  local r="$1"; shift
  OUT=$(cd "$r" && HARNESS_TEST_SANDBOX=1 bash "$GATE" "$@" 2>&1); RC=$?
}
has()  { grep -qxE -- "$2" <<<"$OUT" && ok || bad "$1: no line /$2/ in: $OUT"; }
hasnt(){ grep -qE -- "$2" <<<"$OUT" && bad "$1: unexpected /$2/ in: $OUT" || ok; }
rc_is(){ [ "$RC" = "$2" ] && ok || bad "$1: rc $RC, want $2 ($OUT)"; }

# ---- S1 ----
r=$(mkrepo s1)
put "$r" tests/mc/b.sh; put "$r" tests/old.sh 'echo old; exit 0'; commit "$r" seed
branch "$r"
put "$r" tests/a.sh
put "$r" tests/mc/b.sh 'echo changed; exit 0'
g "$r" mv tests/old.sh tests/new.sh
put "$r" worker/jobs/test/x.test.js "require('node:test')('x', () => {});"
printf '{"name":"jobs"}\n' > "$r/worker/jobs/package.json"
commit "$r" s1
gate "$r" --base base
for f in tests/a.sh tests/mc/b.sh tests/new.sh worker/jobs/test/x.test.js; do
  has "S1 $f" "soak: .* ${f//./\\.}"
done
hasnt "S1 old path" 'tests/old\.sh'
hasnt "S1 no-file line" 'no new or changed test files'

# ---- S2 ----
r=$(mkrepo s2); branch "$r"
put "$r" console-ui/src/y.test.js "require('node:test')('y', () => {});"
printf '{"name":"ui","dependencies":{"left-pad":"1.0.0"}}\n' > "$r/console-ui/package.json"
commit "$r" s2
gate "$r" --base base
has "S2 line" 'soak: could-not-run \(no node_modules in console-ui\) console-ui/src/y\.test\.js'
rc_is "S2 rc" 2
hasnt "S2 never pass" 'passed'

# ---- S3 ----
r=$(mkrepo s3); put "$r" tests/gone.sh; commit "$r" seed; branch "$r"
g "$r" rm -q tests/gone.sh
put "$r" tests/lib/helper.sh; put "$r" tests/fixtures/f.sh; put "$r" tests/fixtures/deep/g.sh
# .test.js shapes match tests/**/*.test.js, so only the lib/fixtures exclude drops them.
put "$r" tests/lib/h.test.js; put "$r" tests/fixtures/deep/k.test.ts
commit "$r" s3
gate "$r" --base base
has "S3 none" 'soak: no new or changed test files'
rc_is "S3 rc" 0
hasnt "S3 names" 'gone\.sh|helper\.sh|f\.sh|g\.sh|h\.test|k\.test'

# ---- S4 ----
r=$(mkrepo s4); put "$r" tests/keep.sh; commit "$r" seed; branch "$r"
put "$r" tests/README.md '# readme'; put "$r" tests/sub/deep.sh; put "$r" bin/x.test.js
put "$r" tests/mc/notes.md '# notes'
commit "$r" s4
# A test added or changed on base after the branch point is not this PR's
# change (a two-dot range would show tests/keep.sh as M).
g "$r" checkout -q base; put "$r" tests/mainonly.sh; put "$r" tests/keep.sh 'echo main; exit 0'
commit "$r" mainonly; g "$r" checkout -q pr
gate "$r" --base base
has "S4 none" 'soak: no new or changed test files'
rc_is "S4 rc" 0
hasnt "S4 names" 'README|deep\.sh|x\.test\.js|notes\.md|mainonly|keep\.sh'

# ---- S5 ----
r=$(mkrepo s5); put "$r" tests/a.sh; commit "$r" seed; branch "$r"
chmod +x "$r/tests/a.sh"; commit "$r" chmod
[ -n "$(git -C "$r" diff --name-only base...HEAD)" ] && ok || bad "S5 fixture: chmod made no diff (core.fileMode off?)"
gate "$r" --base base
has "S5 none" 'soak: no new or changed test files'
rc_is "S5 rc" 0
# Control: a content change to the same file IS selected.
put "$r" tests/a.sh 'echo now; exit 0'; commit "$r" content
gate "$r" --base base
has "S5 control" 'soak: .* tests/a\.sh'

# ---- S6 ----
r=$(mkrepo s6); branch "$r"; put "$r" tests/a.sh; commit "$r" s6
gate "$r" --base nosuchref
rc_is "S6 rc" 2
has "S6 line" 'soak: could-not-run \(base nosuchref not found\)'
gate "$r"
rc_is "S6 no --base rc" 2

# ---- knobs: a fake jobs client answers from $T/knobs/<key> ----
# A key with no file is "no row" (rc 2); KNOB_FAIL=1 makes every read rc 1.
# Every call is logged to $T/knobs.calls.
FJC="$T/fake-jobs-client.sh"
cat > "$FJC" <<'FAKE'
#!/bin/bash
echo "$*" >> "$KNOB_DIR/../knobs.calls"
[ "${KNOB_FAIL:-0}" = 1 ] && exit 1
[ "$1" = setting-get ] || exit 1
[ -f "$KNOB_DIR/$2" ] || exit 2
cat "$KNOB_DIR/$2"
FAKE
chmod +x "$FJC"
KD="$T/knobs"; mkdir -p "$KD"
knobs() { rm -f "$KD"/*; local kv; for kv in "$@"; do printf '%s\n' "${kv#*=}" > "$KD/${kv%%=*}"; done; }
# kgate <repo> [args...] — the gate with the fake client; stderr kept apart.
kgate() {
  local r="$1"; shift
  OUT=$(cd "$r" && HARNESS_TEST_SANDBOX=1 SOAK_GATE_JOBS_CLIENT="$FJC" KNOB_DIR="$KD" \
    bash "$GATE" "$@" 2>"$T/kerr"); RC=$?
  ERR=$(cat "$T/kerr")
}
errhas(){ grep -qxE -- "$2" <<<"$ERR" && ok || bad "$1: no stderr line /$2/ in: $ERR"; }

r=$(mkrepo k); branch "$r"
put "$r" tests/k.sh 'echo run >> "$(dirname "$0")/../k.count"; exit 0'
commit "$r" k

# ---- K1 ----
knobs ci.soak.enabled.cromford=0
kgate "$r" --base base --project cromford
has "K1 off" 'soak: off \(ci\.soak\.enabled\.cromford=0\)'
rc_is "K1 rc" 0
hasnt "K1 no select" 'soak: selected|passed|could-not-run'
[ ! -e "$r/k.count" ] && ok || bad "K1: the test file ran while the knob was off"
grep -qx 'setting-get ci.soak.enabled.cromford' "$T/knobs.calls" && ok || bad "K1: enabled row not read"

# ---- K2 ----
gate "$r" --base base --project zz
has "K2 zz off" 'soak: off \(ci\.soak\.enabled\.zz=0, fallback\)'
rc_is "K2 zz rc" 0
gate "$r" --base base --project cromford
hasnt "K2 bh on" 'soak: off'
has "K2 bh selected" 'soak: selected tests/k\.sh'
has "K2 bh knobs" 'soak: knobs runs=5 parallel=2 source=fallback'
# A row for an unknown project turns it on.
knobs ci.soak.enabled.zz=1
kgate "$r" --base base --project zz
hasnt "K2 zz row on" 'soak: off'
errhas "K2 zz row knobs" 'soak: knobs runs=5 parallel=2 source=fallback'

# ---- K3 ----
knobs ci.soak.enabled.cromford=1 ci.soak.runs=3 ci.soak.parallel=1
OUT=$(cd "$r" && HARNESS_TEST_SANDBOX=1 SOAK_GATE_JOBS_CLIENT="$FJC" KNOB_DIR="$KD" KNOB_FAIL=1 \
  bash "$GATE" --base base 2>"$T/kerr"); RC=$?; ERR=$(cat "$T/kerr")
hasnt "K3 on" 'soak: off'
errhas "K3 knobs" 'soak: knobs runs=5 parallel=2 source=fallback'
rm -f "$r/k.count"
OUT=$(cd "$r" && HARNESS_TEST_SANDBOX=1 SOAK_GATE_JOBS_CLIENT="$FJC" KNOB_DIR="$KD" KNOB_FAIL=1 \
  bash "$GATE" --base base 2>/dev/null); RC=$?
has "K3 7/7" 'soak: 7/7 passed tests/k\.sh'
[ "$(wc -l < "$r/k.count" 2>/dev/null || echo 0)" -eq 7 ] && ok || bad "K3: want 7 runs, got $(wc -l < "$r/k.count" 2>/dev/null)"
# The same unreadable client for project zz falls back to off.
OUT=$(cd "$r" && HARNESS_TEST_SANDBOX=1 SOAK_GATE_JOBS_CLIENT="$FJC" KNOB_DIR="$KD" KNOB_FAIL=1 \
  bash "$GATE" --base base --project zz 2>&1); RC=$?
has "K3 zz off" 'soak: off \(ci\.soak\.enabled\.zz=0, fallback\)'

# ---- K4 ----
knobs ci.soak.enabled.cromford=1 ci.soak.runs=3 ci.soak.parallel=0
kgate "$r" --base base
errhas "K4 rows" 'soak: knobs runs=3 parallel=0 source=row'
has "K4 3/3" 'soak: 3/3 passed tests/k\.sh'
rc_is "K4 rc" 0
knobs ci.soak.runs=abc ci.soak.parallel=1
kgate "$r" --base base
errhas "K4 runs=abc" 'soak: knobs runs=5 parallel=1 source=fallback'
knobs ci.soak.runs=0 ci.soak.parallel=-1
kgate "$r" --base base
errhas "K4 runs=0 parallel=-1" 'soak: knobs runs=5 parallel=2 source=fallback'
knobs ci.soak.enabled.cromford=yes ci.soak.runs=4 ci.soak.parallel=3
kgate "$r" --base base
hasnt "K4 bad enabled -> fallback on" 'soak: off'
errhas "K4 runs=4 parallel=3" 'soak: knobs runs=4 parallel=3 source=row'
knobs ci.soak.enabled.zz=maybe
kgate "$r" --base base --project zz
has "K4 bad enabled zz -> fallback off" 'soak: off \(ci\.soak\.enabled\.zz=0, fallback\)'

# ---- seam: the seam is defined and is clean on no added lines ----
SEAM="$DIR/bin/lib/soak-static.sh"
r=$(mkrepo seam)
SEAM_OUT=$(cd "$r" && bash -c '. "$1" && soak_static_check tests/x.sh HEAD; echo "rc=$?"' _ "$SEAM" 2>&1)
[ "$SEAM_OUT" = "rc=0" ] && ok || bad "seam: soak_static_check on no added lines said: $SEAM_OUT"

# ---- R1 + R5 ----
r=$(mkrepo r1); branch "$r"
put "$r" tests/clean.sh 'echo clean; exit 0'
commit "$r" r1
OUT=$(cd "$r" && HARNESS_TEST_SANDBOX=1 HARNESS_SUITE_PROGRESS_FILE="$T/r5.progress" bash "$GATE" --base base 2>&1); RC=$?
has "R1 line" 'soak: 7/7 passed tests/clean\.sh'
rc_is "R1 rc" 0
want=$(for i in 1 2 3 4 5 6 7; do echo "done tests/clean.sh run $i"; done)
got=$(sort -t' ' -k4,4n "$T/r5.progress" 2>/dev/null)
[ "$got" = "$want" ] && ok || bad "R5: progress file is: $(cat "$T/r5.progress" 2>/dev/null)"

# ---- R2 ----
r=$(mkrepo r2); branch "$r"
put "$r" tests/flaky.sh '#!/bin/bash
c="$(dirname "$0")/../flaky.count"
exec 9>"$c.lock"; flock 9
n=$(( $(cat "$c" 2>/dev/null || echo 0) + 1 )); echo "$n" > "$c"
flock -u 9
echo "flaky run $n"
[ $((n % 3)) -ne 0 ]'
put "$r" tests/good.sh 'exit 0'
# A could-not-run file in the same run: the miss still wins (rc 1, not 2).
put "$r" console-ui/src/z.test.js "require('node:test')('z', () => {});"
printf '{"name":"ui","dependencies":{"left-pad":"1.0.0"}}\n' > "$r/console-ui/package.json"
commit "$r" r2
gate "$r" --base base
has "R2 line" 'soak: 5/7 passed tests/flaky\.sh'
has "R2 good" 'soak: 7/7 passed tests/good\.sh'
has "R2 cnr" 'soak: could-not-run \(no node_modules in console-ui\) console-ui/src/z\.test\.js'
rc_is "R2 rc (a miss wins)" 1
grep -qE '^  \| flaky run [36]$' <<<"$OUT" && ok || bad "R2: no tail of the failing run in: $OUT"

# ---- R3: the seam is called with <file> <base>; a finding is a miss ----
r=$(mkrepo r3); branch "$r"
put "$r" tests/s.sh 'echo run >> "$(dirname "$0")/../s.count"; exit 0'
commit "$r" r3
GB="$T/r3gate"; mkdir -p "$GB"
scratch_install_closure bin/soak-gate.sh "$GB" > "$T/r3.closure" || bad "R3: closure install failed"
seam() {
  cat > "$GB/bin/lib/soak-static.sh" <<SEAM
soak_static_check() { echo "\$*" >> "$T/r3.args"; [ "$1" = 0 ] || echo "soak-static: \$1:1: fake finding"; return $1; }
SEAM
}
seam 1
OUT=$(cd "$r" && HARNESS_TEST_SANDBOX=1 bash "$GB/bin/soak-gate.sh" --base base 2>&1); RC=$?
rc_is "R3 finding rc" 1
has "R3 finding line" 'soak: static check failed tests/s\.sh'
has "R3 seam output" 'soak-static: tests/s\.sh:1: fake finding'
[ ! -e "$r/s.count" ] && ok || bad "R3: the file ran after a static finding"
seam 0
OUT=$(cd "$r" && HARNESS_TEST_SANDBOX=1 bash "$GB/bin/soak-gate.sh" --base base 2>&1); RC=$?
rc_is "R3 clean rc" 0
has "R3 clean line" 'soak: 7/7 passed tests/s\.sh'
[ "$(sort -u "$T/r3.args")" = "tests/s.sh base" ] && ok || bad "R3: seam args were: $(cat "$T/r3.args")"
# The shipped seam, on a clean file: rc 0.
rm -f "$GB/bin/lib/soak-static.sh"
scratch_install_closure bin/soak-gate.sh "$GB" > "$T/r3.closure" || bad "R3: closure reinstall failed"
OUT=$(cd "$r" && HARNESS_TEST_SANDBOX=1 bash "$GB/bin/soak-gate.sh" --base base 2>&1); RC=$?
rc_is "R3 placeholder rc" 0

# ---- R4: a run with no progress is could-not-run, never a pass ----
r=$(mkrepo r4); branch "$r"
put "$r" tests/hang.sh 'echo run >> "$(dirname "$0")/../hang.count"; exec "$WF_HOLD" 60'   # determinism: ok the hang IS the fixture; the 2 s stall window stops it
commit "$r" r4
OUT=$(cd "$r" && HARNESS_TEST_SANDBOX=1 HARNESS_SGP_ROWS="suite_stall_s=2 suite_stall_cpu_s=0 suite_stall_cpu_only_s=0" \
  bash "$GATE" --base base 2>&1); RC=$?
rc_is "R4 rc" 2
has "R4 line" 'soak: could-not-run \(run 1 stalled\) tests/hang\.sh'
hasnt "R4 never pass" 'passed'
[ "$(wc -l < "$r/hang.count" 2>/dev/null || echo 0)" -eq 1 ] && ok || bad "R4: want 1 run started, got $(wc -l < "$r/hang.count" 2>/dev/null)"

# ---- K5: the seed rows, composed and applied to a fresh sqlite db ----
K5SQL="$T/k5.schema.sql"; K5DB="$T/k5.db"
if ( cd "$DIR" && HARNESS_TEST_SANDBOX=1 bash bin/schema-build.sh --to "$K5SQL" ) > "$T/k5.sb.out" 2>&1 && [ -s "$K5SQL" ]; then
  ok
  k5_q="SELECT key||'='||value||' '||actor FROM settings WHERE key LIKE 'ci.soak.%' ORDER BY key"
  if command -v sqlite3 >/dev/null 2>&1; then
    K5ROWS=$(sqlite3 "$K5DB" < "$K5SQL" 2>"$T/k5.err" && sqlite3 "$K5DB" "$k5_q" 2>>"$T/k5.err"); K5RC=$?
  elif command -v python3 >/dev/null 2>&1; then
    K5ROWS=$(python3 -I -c 'import sqlite3,sys
c=sqlite3.connect(sys.argv[1]); c.executescript(open(sys.argv[2]).read())
for (r,) in c.execute(sys.argv[3]): print(r)' "$K5DB" "$K5SQL" "$k5_q" 2>"$T/k5.err"); K5RC=$?
  else
    K5RC=skip; echo "K5: SKIP (neither sqlite3 nor python3 on PATH)"
  fi
  if [ "$K5RC" != skip ]; then
    want=$(printf '%s\n' \
      'ci.soak.enabled.cromford=1 seed' 'ci.soak.enabled.project-4=0 seed' \
      'ci.soak.enabled.project-6=0 seed' 'ci.soak.enabled.project-1=0 seed' \
      'ci.soak.enabled.project-3=0 seed' 'ci.soak.enabled.project-2=0 seed' \
      'ci.soak.enabled.project-5=0 seed' 'ci.soak.jobs=6 seed' 'ci.soak.parallel=2 seed' 'ci.soak.runs=5 seed')
    [ "$K5RC" = 0 ] && [ "$K5ROWS" = "$want" ] && ok \
      || bad "K5: rc $K5RC, rows: [$K5ROWS] err: $(head -c 300 "$T/k5.err")"
  fi
else
  bad "K5: bin/schema-build.sh --to failed: $(head -c 300 "$T/k5.sb.out")"
fi

# ---- C1: the CI step sits in the lint: job, after fast always-lints, PRs only ----
WF="$DIR/.github/workflows/harness-ci.yml"
C1=$(awk '
  /^  [A-Za-z0-9_-]+:[[:space:]]*$/ { job=$1; sub(":","",job) }
  job=="lint" && /^      - name: fast always-lints( \(BH-3860\))?[[:space:]]*$/ { fast=NR }
  /^      - name: new-test soak \(BH-11757\)[[:space:]]*$/ { n++; at=NR; injob=job; want_if=1; next }
  want_if && /^      - name:/ { want_if=0 }
  want_if && /^        if:/ { cond=$0; want_if=0 }
  END { printf "count=%d job=%s after_fast=%s if=%s\n", n, injob, (fast && at>fast ? "yes" : "no"), cond }
' "$WF")
grep -q '^count=1 job=lint after_fast=yes ' <<<"$C1" && ok || bad "C1: step placement: $C1"
grep -qF "if: github.event_name == 'pull_request' && !startsWith(github.head_ref, 'mergify/merge-queue/')" <<<"$C1" \
  && ok || bad "C1: step condition: $C1"

# ---- V1 ----
[ ! -e "$VCALLS" ] && ok || bad "V1: vendor calls: $(cat "$VCALLS")"

echo "soak-gate.bh-11757: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
