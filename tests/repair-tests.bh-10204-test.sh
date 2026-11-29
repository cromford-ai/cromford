#!/bin/bash
# tests/repair-tests.bh-10204-test.sh — BH-10204: a repair runs only the tests
# its changed files map to, plus the tests that failed on the earlier head.
#
#   L1-L6  bin/lib/repair-tests.sh: knobs, rt_has_selector, rt_failed_from_log,
#          rt_tree_commit
#   S1-S9  bin/lib/test-select.sh: the project selector (scripts/ci/plan.mjs),
#          --failed, TEST_SELECT_REASON_FILE
#   W1-W9  bin/verify-repair.sh, run as a process (AT-1..AT-4, AT-6, AT-7)
#   R1-R7  HARNESS_SUITE_RUN, the real block lifted from the flattened pipeline,
#          in phase fix/head/lenses
#   P1     the rendered fix-round prompt names the wrapper
#
# npm and node are stubs on PATH / TEST_SELECT_NODE that record their argv. No
# network, no vendor. Each case builds its own fixture repo under $T.
set -uo pipefail
. "$(dirname "$0")/lib/scratch.sh" || exit 1
DIR=$(cd "$(dirname "$0")/.." && pwd)
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); }
bad() { FAIL=$((FAIL+1)); echo "FAIL: $1"; }
unset REPAIR_SELECT REPAIR_SUITE_GUARD REPAIR_GUARD_FULL_SCRIPTS TEST_SELECT_PLAN_TIMEOUT_S VERIFY_REPAIR_TIMEOUT_S \
  VERIFY_GUARD_SOURCES VERIFY_GUARD_MAX TEST_SELECT TEST_SELECT_EFFECTIVE REPAIR_SELECT_EFFECTIVE CI_LOCALE \
  POOL_TEST_POSTGRES SCOPE_BASE SUITE_RUN_BASE TEST_SELECT_REASON_FILE TEST_SELECT_NODE
NOW=1795651200
export GIT_AUTHOR_DATE="2026-11-26T10:00:00Z" GIT_COMMITTER_DATE="2026-11-26T10:00:00Z"
export GIT_AUTHOR_NAME=fixture GIT_AUTHOR_EMAIL=fixture@example.com GIT_COMMITTER_NAME=fixture GIT_COMMITTER_EMAIL=fixture@example.com
export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1

H="$T/h"; mkdir -p "$H/state" "$T/fakebin" "$T/tmp"
for f in bin/verify-repair.sh bin/lib/repair-tests.sh bin/lib/test-select.sh bin/lib/verify-guards.sh bin/lib/verify-run.sh bin/lib/lane-gate.sh; do
  scratch_install_closure "$f" "$H" > /dev/null || bad "setup: cannot install $f"
done
# The CI-locale and Postgres blocks stay no-ops: this suite is about the selection.
rm -f "$H/bin/lib/ci-env.sh" "$H/bin/lib/pg-test.sh" "$H/bin/lib/suite-preflight.sh"
mkdir -p "$H/catalog/lanes.d"; cp "$DIR/catalog/lanes.d/_lib.repair-tests.json" "$H/catalog/lanes.d/"
printf '#!/bin/bash\n[ "$2" = board_prefix ] && echo FX\nexit 0\n' > "$H/bin/fleet-conf.sh"; chmod +x "$H/bin/fleet-conf.sh"
HARNESS_TEST_SANDBOX=1 "$DIR/bin/lanes-build.sh" --root "$DIR" > "$T/lanes.json" 2> "$T/lanes.err" \
  && [ -s "$T/lanes.json" ] && ok || bad "setup: could not compose the lanes registry: $(head -3 "$T/lanes.err")"
export LANE_REGISTRY="$T/lanes.json" LANE_GATE_NOW="$NOW"
settings() { printf '{"fetched_at":%s,"values":%s,"seeded":{}}\n' "$NOW" "$1" > "$H/state/settings-cache.json"; }
settings '{}'
RT="$H/bin/lib/repair-tests.sh"; TS="$H/bin/lib/test-select.sh"; VR="$H/bin/verify-repair.sh"

# The npm stub: records its argv, prints FAIL lines from $STUB_FAILS, exits $STUB_RC.
cat > "$T/fakebin/npm" <<EOF
#!/bin/bash
printf '%s\n' "npm \$*" >> "$T/npm.log"
[ -n "\${STUB_FAILS:-}" ] && printf ' FAIL  %s > a case\n' \$STUB_FAILS
exit "\${STUB_RC:-0}"
EOF
# The node stub for scripts/ci/plan.mjs: records argv and the --changed file,
# prints $T/plan.out, exits $T/plan.rc (or sleeps with PLAN_SLEEP).
cat > "$T/fakebin/node-plan" <<EOF
#!/bin/bash
printf '%s\n' "\$*" >> "$T/node.log"
while [ \$# -gt 0 ]; do [ "\$1" = --changed ] && cp "\$2" "$T/node.changed"; shift; done
[ -n "\${PLAN_SLEEP:-}" ] && sleep "\$PLAN_SLEEP"
cat "$T/plan.out"
exit "\$(cat "$T/plan.rc" 2>/dev/null || echo 0)"
EOF
chmod +x "$T/fakebin/npm" "$T/fakebin/node-plan"
plan() { printf '%s\n' "$1" > "$T/plan.out"; printf '%s' "${2:-0}" > "$T/plan.rc"; : > "$T/node.log"; rm -f "$T/node.changed"; }

fx() { scratch_rm "$1"; mkdir -p "$1"; git -C "$1" init -q -b main; FX="$1"; }
put() { mkdir -p "$FX/$(dirname -- "$1")"; printf '%s\n' "$2" > "$FX/$1"; }
commit() { git -C "$FX" add -A && git -C "$FX" -c commit.gpgsign=false commit -q -m "$1"; git -C "$FX" rev-parse HEAD; }
in_h() { ( cd "$1" && shift && env HARNESS="$H" PROJECT=fx TMPDIR="$T/tmp" "$@" ); }

# ═══ L: the lib ═══════════════════════════════════════════════════════════════
# L1 knob defaults from the registry, with no row and no env; env and rows win.
got=$(in_h "$T" bash -c '. "$0"; for k in REPAIR_SELECT REPAIR_SUITE_GUARD REPAIR_GUARD_FULL_SCRIPTS TEST_SELECT_PLAN_TIMEOUT_S VERIFY_REPAIR_TIMEOUT_S; do printf "%s=%s\n" $k "$(rt_knob $k)"; done' "$RT")
want=$'REPAIR_SELECT=1\nREPAIR_SUITE_GUARD=1\nREPAIR_GUARD_FULL_SCRIPTS=build,test,test:unit,test:e2e,test:integration,test:all,e2e,ci\nTEST_SELECT_PLAN_TIMEOUT_S=120\nVERIFY_REPAIR_TIMEOUT_S=1500'
[ "$got" = "$want" ] && ok || bad "L1 defaults: got [$got]"
got=$(in_h "$T" REPAIR_SELECT=0 bash -c '. "$0"; rt_knob REPAIR_SELECT; rt_on && echo on || echo off' "$RT")
[ "$got" = $'0off' ] && ok || bad "L1 env REPAIR_SELECT=0: got [$got]"
settings '{"lib.repair-tests.fx.repair_select":"0"}'
got=$(in_h "$T" bash -c '. "$0"; rt_on && echo on || echo off' "$RT")
[ "$got" = off ] && ok || bad "L1 project row repair_select=0: got [$got]"
settings '{}'

# L2 rt_has_selector table (plan Failure modes 2).
hs() { in_h "$1" bash -c '. "$0"; rt_has_selector . HEAD && echo "yes $RT_SELECTOR_WHY" || echo "no"' "$RT"; }
fx "$T/l2a"; put scripts/ci/plan.mjs x; commit b >/dev/null; [ "$(hs "$T/l2a")" = "yes scripts/ci/plan.mjs" ] && ok || bad "L2 plan.mjs: $(hs "$T/l2a")"
fx "$T/l2b"; put tests/impact-map.json '{}'; commit b >/dev/null; [ "$(hs "$T/l2b")" = "yes tests/impact-map.json" ] && ok || bad "L2 impact-map: $(hs "$T/l2b")"
fx "$T/l2c"; put tests/static-guards.txt x; commit b >/dev/null; [ "$(hs "$T/l2c")" = "yes tests/static-guards.txt" ] && ok || bad "L2 static-guards.txt: $(hs "$T/l2c")"
fx "$T/l2d"; put tests/static-guards/a.test.ts x; commit b >/dev/null; [ "$(hs "$T/l2d")" = "yes tests/static-guards/" ] && ok || bad "L2 static-guards/: $(hs "$T/l2d")"
fx "$T/l2e"; [ "$(hs "$T/l2e")" = no ] && ok || bad "L2 empty repo: $(hs "$T/l2e")"
fx "$T/l2f"; put scripts/ci/plan.js x; put tests/impact-map.json.bak x; put scripts/ci/lane.mjs x; commit b >/dev/null
put scripts/ci/plan.mjs x    # on disk only, not in the tree
[ "$(hs "$T/l2f")" = no ] && ok || bad "L2 negatives: $(hs "$T/l2f")"

# L3 rt_failed_from_log table (plan Failure modes 4).
fx "$T/l3"; for f in tests/a.test.ts tests/b.test.js tests/c-test.sh e2e/x.spec.ts e2e/y.spec.ts tests/p.test.ts tests/ok.test.ts tests/rc0-test.sh tests/name.test.ts; do put "$f" x; done
ln -s a.test.ts "$T/l3/tests/link.test.ts"; commit b >/dev/null
cat > "$T/l3.log" <<'EOF'
2026-11-26T10:00:01Z  FAIL  tests/a.test.ts > suite > fails
 FAIL  |unit| tests/p.test.ts > x
FAIL tests/b.test.js (5.2 s)
--- tests/c-test.sh rc=1 (3s)
  ✘  3 [chromium] › e2e/x.spec.ts:12:5 › logs in (2.1s)
  1) [chromium] › e2e/y.spec.ts:4:3 › opens
PASS tests/ok.test.ts
--- tests/rc0-test.sh rc=0
 ✓ tests/name.test.ts > FAIL handling works
 FAIL  ../outside.test.ts > x
 FAIL  /abs/z.test.ts > x
 FAIL  tests/link.test.ts > x
 FAIL  tests/absent.test.ts > x
  ✓  2 [chromium] › e2e/ok.spec.ts:1:1 › fine
EOF
printf '\033[31m FAIL \033[39m tests/a.test.ts > colored\n' >> "$T/l3.log"
got=$(in_h "$T" bash -c '. "$0"; rt_failed_from_log "$1" "$2"' "$RT" "$T/l3.log" "$T/l3")
[ "$got" = $'e2e/x.spec.ts\ne2e/y.spec.ts\ntests/a.test.ts\ntests/b.test.js\ntests/c-test.sh\ntests/p.test.ts' ] && ok || bad "L3 parser: got [$got]"
got=$(in_h "$T" bash -c '. "$0"; rt_failed_from_log - "$1"' "$RT" "$T/l3" < "$T/l3.log")
[ "$(printf '%s\n' "$got" | wc -l)" = 6 ] && ok || bad "L3 stdin: got [$got]"

# L4-L6 rt_tree_commit: the working tree, with no ref, index or stash change.
fx "$T/l4"; put src/a.ts 1; put .gitignore node_modules; commit b >/dev/null
put src/a.ts 2; put src/new.ts n; mkdir -p "$T/l4/node_modules"; echo x > "$T/l4/node_modules/dep.js"
git -C "$T/l4" add src/a.ts   # one staged change, so the index is not trivially empty
before=$(cd "$T/l4" && git status --porcelain; git stash list; git rev-parse HEAD; git for-each-ref; md5sum .git/index)
c=$(in_h "$T/l4" bash -c '. "$0"; rt_tree_commit .' "$RT")
after=$(cd "$T/l4" && git status --porcelain; git stash list; git rev-parse HEAD; git for-each-ref; md5sum .git/index)
[ "$before" = "$after" ] && ok || bad "L4 the repo changed: before [$before] after [$after]"
[ "$(git -C "$T/l4" show "$c:src/a.ts" 2>/dev/null)" = 2 ] && ok || bad "L5 the uncommitted change is not in the commit"
[ "$(git -C "$T/l4" show "$c:src/new.ts" 2>/dev/null)" = n ] && ok || bad "L5 the untracked file is not in the commit"
git -C "$T/l4" cat-file -e "$c:node_modules/dep.js" 2>/dev/null && bad "L5 an ignored file is in the commit" || ok
[ "$(git -C "$T/l4" rev-parse "$c^")" = "$(git -C "$T/l4" rev-parse HEAD)" ] && ok || bad "L5 parent is not HEAD"
[ -z "$(git -C "$T/l4" stash list)" ] && ok || bad "L6 a stash entry appeared"
fx "$T/l6"; put a x; commit b >/dev/null
[ "$(in_h "$T/l6" bash -c '. "$0"; rt_tree_commit .' "$RT")" = "$(git -C "$T/l6" rev-parse HEAD)" ] && ok || bad "L6 a clean tree must print HEAD"

# ═══ S: test-select.sh ════════════════════════════════════════════════════════
# sel <repo> <base> [extra args...] — sets SO, SE, SR (rc), RFL (reason file line).
sel() {
  local r="$1" b="$2"; shift 2
  rm -f "$T/rf"
  SO=$(in_h "$r" TEST_SELECT_NODE="$T/fakebin/node-plan" TEST_SELECT_REASON_FILE="$T/rf" "$TS" . "$b" HEAD "$@" 2> "$T/se"); SR=$?
  SE=$(cat "$T/se"); RFL=$(cat "$T/rf" 2>/dev/null)
}
# A project with plan.mjs and an own map that would answer differently.
pproj() {
  fx "$1"; put scripts/ci/plan.mjs '// fixture'; put src/a.ts 1; put src/b.ts 1
  put tests/a.test.ts x; put tests/b.test.ts x; put tests/own.test.ts x
  put tests/impact-map.json '{"src/a.ts":["tests/own.test.ts"]}'
  PB=$(commit base); put src/a.ts 2; commit head >/dev/null
}
# S1 plan "files" -> that list; argv is only --changed <file>; reason file.
pproj "$T/s1"; plan '{"plan":"files","reason":"lane.mjs map: src/a.ts","files":["tests/a.test.ts"]}'
sel "$T/s1" "$PB"
[ "$SR" = 0 ] && [ "$SO" = tests/a.test.ts ] && ok || bad "S1 list: rc $SR [$SO] [$SE]"
[ "$RFL" = "selected 1: project selector: lane.mjs map: src/a.ts" ] && ok || bad "S1 reason file: [$RFL]"
grep -qxE "scripts/ci/plan\.mjs --changed [^ ]+" "$T/node.log" && ok || bad "S1 argv: $(cat "$T/node.log")"
[ "$(cat "$T/node.changed" 2>/dev/null)" = src/a.ts ] && ok || bad "S1 the changed file holds [$(cat "$T/node.changed" 2>/dev/null)]"
printf 'tests/b.test.ts\n' > "$T/failed1.txt"
plan '{"plan":"files","reason":"r","files":["tests/a.test.ts"]}'
sel "$T/s1" "$PB" --failed "$T/failed1.txt"
grep -qxE "scripts/ci/plan\.mjs --changed [^ ]+ --failed $T/failed1\.txt" "$T/node.log" && ok || bad "S1 --failed argv: $(cat "$T/node.log")"
[ "$SO" = $'tests/a.test.ts\ntests/b.test.ts' ] && ok || bad "S1 --failed joins the plan's list: [$SO]"
# S2 plan "all" -> FULL with the selector's reason.
plan '{"plan":"all","reason":"a shared module changed"}'
sel "$T/s1" "$PB"
[ "$SR" = 2 ] && [ -z "$SO" ] && [ "$SE" = "FULL: project selector: a shared module changed" ] && ok || bad "S2: rc $SR [$SO] [$SE]"
[ "$RFL" = "FULL: project selector: a shared module changed" ] && ok || bad "S2 reason file: [$RFL]"
# S3 (AT-2) own map, an unmapped source path -> FULL.
fx "$T/s3"; put src/a.ts 1; put src/z.ts 1; put tests/a.test.ts x; put tests/impact-map.json '{"src/a.ts":["tests/a.test.ts"]}'
B=$(commit base); put src/z.ts 2; commit head >/dev/null
sel "$T/s3" "$B"
[ "$SR" = 2 ] && [ "$SE" = "FULL: unmappable change src/z.ts" ] && ok || bad "S3: rc $SR [$SE]"
# S4 (AT-3) plan "files": [] -> FULL; own map with a source that has no test -> FULL.
plan '{"plan":"files","reason":"nothing","files":[]}'
sel "$T/s1" "$PB"
[ "$SR" = 2 ] && [ "$SE" = "FULL: project selector returned no files" ] && ok || bad "S4 plan empty: rc $SR [$SE]"
plan '{"plan":"files","reason":"gone","files":["tests/deleted.test.ts"]}'
sel "$T/s1" "$PB"
[ "$SR" = 2 ] && [ -z "$SO" ] && ok || bad "S4 plan names only a file not at head: rc $SR [$SO] [$SE]"
fx "$T/s4"; put src/lonely.ts 1; put tests/impact-map.json '{}'; B=$(commit base); put src/lonely.ts 2; commit head >/dev/null
sel "$T/s4" "$B"
[ "$SR" = 2 ] && [ -z "$SO" ] && ok || bad "S4 own map, no test: rc $SR [$SO] [$SE]"
# S5 (AT-4) a failed path the change does not map is in the list.
fx "$T/s5"; put src/a.ts 1; put tests/a.test.ts x; put tests/far.test.ts x; put tests/impact-map.json '{"src/a.ts":["tests/a.test.ts"]}'
B=$(commit base); put src/a.ts 2; commit head >/dev/null
printf 'tests/far.test.ts\n../escape.test.ts\ntests/not-there.test.ts\n-rf\n' > "$T/failed5.txt"
sel "$T/s5" "$B" --failed "$T/failed5.txt"
[ "$SR" = 0 ] && [ "$SO" = $'tests/a.test.ts\ntests/far.test.ts' ] && ok || bad "S5: rc $SR [$SO] [$SE]"
[ "$RFL" = "selected 2: own map (1 changed source path(s))" ] && ok || bad "S5 reason file: [$RFL]"
# S6 plan rc 1 / timeout / bad JSON / unknown plan -> the own map answers.
for shape in rc1 timeout badjson some; do
  case "$shape" in
    rc1) plan '{"plan":"files","files":["tests/a.test.ts"]}' 1; why='rc 1' ;;
    timeout) plan '{"plan":"files","files":["tests/a.test.ts"]}'; why='timeout after 1s' ;;
    badjson) plan 'not json'; why='not a JSON object' ;;
    some) plan '{"plan":"some"}'; why="unknown plan 'some'" ;;
  esac
  if [ "$shape" = timeout ]; then
    settings '{"lib.repair-tests.test_select_plan_timeout_s":"1"}'
    rm -f "$T/rf"
    SO=$(in_h "$T/s1" PLAN_SLEEP=5 TEST_SELECT_NODE="$T/fakebin/node-plan" TEST_SELECT_REASON_FILE="$T/rf" "$TS" . "$PB" HEAD 2>"$T/se"); SR=$?
    RFL=$(cat "$T/rf" 2>/dev/null); SE=$(cat "$T/se"); settings '{}'
  else
    sel "$T/s1" "$PB"
  fi
  # The own map: tests/impact-map.json plus the name convention (src/a.ts -> tests/a.test.ts).
  [ "$SR" = 0 ] && [ "$SO" = $'tests/a.test.ts\ntests/own.test.ts' ] && ok || bad "S6 $shape: own map must answer: rc $SR [$SO] [$SE]"
  [ "$RFL" = "selected 2: project selector unusable ($why); own map used" ] && ok || bad "S6 $shape reason file: [$RFL]"
done
# S7 a plan path that escapes, or is a flag -> FULL unsupported path.
for bad_path in '../x.test.ts' '-rf' '/etc/passwd'; do
  plan "{\"plan\":\"files\",\"reason\":\"r\",\"files\":[\"tests/a.test.ts\",\"$bad_path\"]}"
  sel "$T/s1" "$PB"
  [ "$SR" = 2 ] && [ "$SE" = "FULL: unsupported path" ] && [ -z "$SO" ] && ok || bad "S7 $bad_path: rc $SR [$SO] [$SE]"
done
plan '{"plan":"files","reason":"r","files":["tests/a.test.ts\nx"]}'
sel "$T/s1" "$PB"; [ "$SR" = 2 ] && [ "$SE" = "FULL: unsupported path" ] && ok || bad "S7 newline: rc $SR [$SE]"
# S8 an always-full path -> FULL before plan.mjs is called.
fx "$T/s8"; put scripts/ci/plan.mjs x; put src/a.ts 1; put tests/a.test.ts x; B=$(commit base); put package.json '{}'; commit head >/dev/null
plan '{"plan":"files","reason":"r","files":["tests/a.test.ts"]}'
sel "$T/s8" "$B"
[ "$SR" = 2 ] && [ "$SE" = "FULL: always-full path package.json" ] && [ ! -s "$T/node.log" ] && ok || bad "S8: rc $SR [$SE] node called: $(cat "$T/node.log")"
# S9 the 3-arg form is unchanged; a bad 4th/5th arg is rc 3.
sel "$T/s5" "$B" ; true
in_h "$T/s5" "$TS" . "$(git -C "$T/s5" rev-parse HEAD~1)" HEAD > "$T/s9.out" 2>&1; r=$?
[ "$r" = 0 ] && [ "$(cat "$T/s9.out")" = tests/a.test.ts ] && ok || bad "S9 3-arg: rc $r [$(cat "$T/s9.out")]"
in_h "$T/s5" "$TS" . HEAD~1 HEAD --failed > /dev/null 2> "$T/s9.err"; r=$?
[ "$r" = 3 ] && grep -q '^UNAVAILABLE: usage' "$T/s9.err" && ok || bad "S9 4 args: rc $r [$(cat "$T/s9.err")]"
in_h "$T/s5" "$TS" . HEAD~1 HEAD --other x > /dev/null 2>&1; r=$?
[ "$r" = 3 ] && ok || bad "S9 --other: rc $r"

# ═══ W: bin/verify-repair.sh as a process ═════════════════════════════════════
UNITPKG='{"scripts":{"test:unit":"vitest run","build":"next build && vitest run"}}'
# wproj <dir> — a project with plan.mjs, node_modules (ignored) and the npm stub's scripts.
wproj() {
  fx "$1"; put .gitignore node_modules; put package.json "$UNITPKG"; put scripts/ci/plan.mjs x
  put src/a.ts 1; put src/b.ts 1; put tests/a.test.ts x; put tests/b.test.ts x; put tests/c.test.ts x
  put e2e/login.spec.ts x
  WB=$(commit base); mkdir -p "$1/node_modules"
}
vr() { # vr <repo> [args...] — sets VO (output), VRC
  local r="$1"; shift
  : > "$T/npm.log"
  VO=$(cd "$r" && env PATH="$T/fakebin:$PATH" HARNESS="$H" PROJECT=fx TMPDIR="$T/tmp" TEST_SELECT_NODE="$T/fakebin/node-plan" "$VR" "$@" 2>&1); VRC=$?
}
# W1 (AT-1) the selector's list runs, not the whole suite; the log shows the list and the reason.
wproj "$T/w1"; put src/a.ts 2; commit fix >/dev/null
plan '{"plan":"files","reason":"lane map: src/a.ts -> tests/a.test.ts","files":["tests/a.test.ts"]}'
vr "$T/w1" --base "$WB"
[ "$VRC" = 0 ] && ok || bad "W1 rc $VRC: $VO"
[ "$(cat "$T/npm.log")" = "npm run test:unit -- tests/a.test.ts" ] && ok || bad "W1 argv: $(cat "$T/npm.log")"
grep -qxF 'verify-repair: plan selected 1 test file(s): project selector: lane map: src/a.ts -> tests/a.test.ts' <<<"$VO" && ok || bad "W1 plan line: $VO"
grep -qxF 'verify-repair: file tests/a.test.ts' <<<"$VO" && ok || bad "W1 file line: $VO"
grep -qxF "verify-repair: base ${WB:0:12}, failed list 0 path(s)" <<<"$VO" && ok || bad "W1 base line: $VO"
grep -qxF 'verify-repair: exit 0' <<<"$VO" && ok || bad "W1 exit line: $VO"
# W1b a red file run is exit 1.
: > "$T/npm.log"; VO=$(cd "$T/w1" && env PATH="$T/fakebin:$PATH" HARNESS="$H" PROJECT=fx TMPDIR="$T/tmp" STUB_RC=1 TEST_SELECT_NODE="$T/fakebin/node-plan" "$VR" --base "$WB" 2>&1); VRC=$?
[ "$VRC" = 1 ] && grep -qxF 'verify-repair: exit 1' <<<"$VO" && ok || bad "W1b red: rc $VRC $VO"
# W2 (AT-2) plan all -> the whole suite, bare.
plan '{"plan":"all","reason":"unmapped path src/a.ts"}'
vr "$T/w1" --base "$WB"
[ "$(cat "$T/npm.log")" = "npm run test:unit" ] && ok || bad "W2 argv: $(cat "$T/npm.log")"
grep -qxF 'verify-repair: plan all: project selector: unmapped path src/a.ts' <<<"$VO" && ok || bad "W2 plan line: $VO"
# W3 (AT-3) plan files [] -> the whole suite; never an empty run with exit 0.
plan '{"plan":"files","reason":"none","files":[]}'
vr "$T/w1" --base "$WB"
[ "$(cat "$T/npm.log")" = "npm run test:unit" ] && ok || bad "W3 argv: $(cat "$T/npm.log")"
grep -qxF 'verify-repair: plan all: project selector returned no files' <<<"$VO" && ok || bad "W3 plan line: $VO"
plan '{"plan":"files","reason":"e2e only","files":["e2e/login.spec.ts"]}'
vr "$T/w1" --base "$WB"
[ "$(cat "$T/npm.log")" = "npm run test:unit" ] && ok || bad "W3 e2e-only selection must run the unit suite whole: $(cat "$T/npm.log")"
grep -qxF 'verify-repair: e2e spec left to CI: e2e/login.spec.ts' <<<"$VO" && ok || bad "W3 e2e line: $VO"
# W4 (AT-4) the build dir's failed list joins; base from repair-base.sha; uncommitted change counted.
wproj "$T/w4"; scratch_rm "$T/b4"; mkdir -p "$T/b4"; printf '%s\n' "$WB" > "$T/b4/repair-base.sha"
printf 'tests/b.test.ts\ne2e/login.spec.ts\n' > "$T/b4/failed-tests.txt"
put src/a.ts 2     # uncommitted
plan '{"plan":"files","reason":"map","files":["tests/a.test.ts"]}'
vr "$T/w4" --build "$T/b4"
[ "$(cat "$T/npm.log")" = "npm run test:unit -- tests/a.test.ts tests/b.test.ts" ] && ok || bad "W4 argv: $(cat "$T/npm.log") / $VO"
grep -qxF "verify-repair: base ${WB:0:12}, failed list 2 path(s)" <<<"$VO" && ok || bad "W4 base line: $VO"
[ "$(cat "$T/node.changed" 2>/dev/null)" = src/a.ts ] && ok || bad "W4 the uncommitted change did not reach the selector: [$(cat "$T/node.changed" 2>/dev/null)]"
grep -qxF 'verify-repair: e2e spec left to CI: e2e/login.spec.ts' <<<"$VO" && ok || bad "W4 e2e spec line: $VO"
[ -z "$(git -C "$T/w4" stash list)" ] && [ "$(git -C "$T/w4" status --porcelain)" = " M src/a.ts" ] && ok || bad "W4 the repo changed: $(git -C "$T/w4" status --porcelain)"
# W4b (fail-safe) the build dir marks the earlier red run as unknown (no
# failed test parsed from it) -> the whole suite, never the mapped set.
: > "$T/b4/failed-tests.unknown"
vr "$T/w4" --build "$T/b4"
[ "$(cat "$T/npm.log")" = "npm run test:unit" ] && ok || bad "W4b unknown red run must run the whole suite: $(cat "$T/npm.log") / $VO"
grep -qxF 'verify-repair: plan all: the earlier red run named no failed test' <<<"$VO" && ok || bad "W4b plan line: $VO"
rm -f "$T/b4/failed-tests.unknown"
# W5 no new commit + failed list -> only the failed files (own map: no plan.mjs).
fx "$T/w5"; put .gitignore node_modules; put package.json "$UNITPKG"; put tests/impact-map.json '{}'; put tests/a.test.ts x; put tests/b.test.ts x
W5B=$(commit base); mkdir -p "$T/w5/node_modules"; printf 'tests/b.test.ts\n' > "$T/failed-w5.txt"
vr "$T/w5" --base "$W5B" --failed "$T/failed-w5.txt"
[ "$(cat "$T/npm.log")" = "npm run test:unit -- tests/b.test.ts" ] && ok || bad "W5 argv: $(cat "$T/npm.log") / $VO"
# W6 (AT-6) REPAIR_SELECT=0 -> npm run build, as before.
vr "$T/w1" --base "$WB"; : > "$T/npm.log"
VO=$(cd "$T/w1" && env PATH="$T/fakebin:$PATH" HARNESS="$H" PROJECT=fx TMPDIR="$T/tmp" REPAIR_SELECT=0 "$VR" --base "$WB" 2>&1); VRC=$?
[ "$(cat "$T/npm.log")" = "npm run build" ] && [ "$VRC" = 0 ] && ok || bad "W6 argv: $(cat "$T/npm.log") rc $VRC"
grep -qxF 'verify-repair: off (REPAIR_SELECT=0): npm run build, as before' <<<"$VO" && ok || bad "W6 off line: $VO"
# W7 (AT-7) no selector and no map -> the whole suite.
fx "$T/w7"; put .gitignore node_modules; put package.json "$UNITPKG"; put src/a.ts 1; put tests/a.test.ts x; W7B=$(commit base); put src/a.ts 2; commit fix >/dev/null; mkdir -p "$T/w7/node_modules"
vr "$T/w7" --base "$W7B"
[ "$(cat "$T/npm.log")" = "npm run test:unit" ] && ok || bad "W7 argv: $(cat "$T/npm.log")"
grep -qxF 'verify-repair: plan all: no selector or map in this project' <<<"$VO" && ok || bad "W7 plan line: $VO"
# W8 no test script -> exit 3; a bad flag -> exit 2.
fx "$T/w8"; put package.json '{"scripts":{"lint":"eslint"}}'; put tests/impact-map.json '{}'; W8B=$(commit base)
vr "$T/w8" --base "$W8B"; [ "$VRC" = 3 ] && ok || bad "W8 no test script: rc $VRC $VO"
vr "$T/w8" --nope; [ "$VRC" = 2 ] && ok || bad "W8 bad flag: rc $VRC"
# W8b --dry-run prints the plan and runs nothing; a typecheck script runs first.
plan '{"plan":"files","reason":"map","files":["tests/a.test.ts"]}'
vr "$T/w1" --base "$WB" --dry-run
[ "$VRC" = 0 ] && [ ! -s "$T/npm.log" ] && grep -qF 'plan selected 1 test file(s)' <<<"$VO" && ok || bad "W8b dry-run: rc $VRC npm: $(cat "$T/npm.log") $VO"
fx "$T/w8c"; put .gitignore node_modules; put package.json '{"scripts":{"test:unit":"vitest run","typecheck":"tsc"}}'; put scripts/ci/plan.mjs x; put src/a.ts 1; put tests/a.test.ts x
W8CB=$(commit base); put src/a.ts 2; commit fix >/dev/null; mkdir -p "$T/w8c/node_modules"
vr "$T/w8c" --base "$W8CB"
[ "$(cat "$T/npm.log")" = $'npm run typecheck\nnpm run test:unit -- tests/a.test.ts' ] && ok || bad "W8c typecheck first: $(cat "$T/npm.log")"
vr "$T/w8c" --base "$W8CB" --skip-typecheck
[ "$(cat "$T/npm.log")" = 'npm run test:unit -- tests/a.test.ts' ] && ok || bad "W8c --skip-typecheck: $(cat "$T/npm.log")"
# W9 this harness's arm: bin/test-impact-gate.sh gets --base <sha>; a failed suite it did not run runs after.
fx "$T/w9"; mkdir -p "$T/w9/bin" "$T/w9/tests"
printf '#!/bin/bash\necho "gate $*" >> "%s/gate.log"\necho "--- tests/ran-test.sh rc=0"\nexit 0\n' "$T" > "$T/w9/bin/test-impact-gate.sh"; chmod +x "$T/w9/bin/test-impact-gate.sh"
printf '#!/bin/bash\necho "ran-suite" >> "%s/gate.log"\n' "$T" > "$T/w9/tests/ran-test.sh"
printf '#!/bin/bash\necho "missed-suite" >> "%s/gate.log"\n' "$T" > "$T/w9/tests/missed-test.sh"
W9B=$(commit base); : > "$T/gate.log"
printf 'tests/ran-test.sh\ntests/missed-test.sh\n' > "$T/failed-w9.txt"
vr "$T/w9" --base "$W9B" --failed "$T/failed-w9.txt"
[ "$(cat "$T/gate.log")" = $'gate --base '"$W9B"$'\nmissed-suite' ] && [ "$VRC" = 0 ] && ok || bad "W9 harness arm: rc $VRC gate.log [$(cat "$T/gate.log")] $VO"

# ═══ R: HARNESS_SUITE_RUN in phase fix / head ═════════════════════════════════
. "$DIR/tests/lib/rb-all.sh" || exit 1
RB=$(rb_all "$DIR" "$T/run-build.all.sh")
awk '/^# >>> harness suite run/{f=1;next} /^# <<< harness suite run/{exit} f' "$RB" > "$T/suite-run.sh"
[ -s "$T/suite-run.sh" ] && ok || bad "setup: could not extract the harness-suite-run block"
BUILD="$T/build"
# suite <repo> <phase> <base> [env...] — keeps $BUILD between calls unless FRESH=1.
suite() {
  local repo="$1" phase="$2" base="$3"; shift 3
  [ "${FRESH:-1}" = 1 ] && { scratch_rm "$BUILD"; mkdir -p "$BUILD"; }
  : > "$T/npm.log"
  ( cd "$repo" || exit 1
    export PATH="$T/fakebin:$PATH" HARNESS="$H" BUILD PROJECT=fx KEY=FX-1 BASE="$base" ALERTS="$T/ALERTS.log" TMPDIR="$T/tmp"
    for kv in "$@"; do export "${kv?}"; done
    STAMP() { echo 2026-11-26T10:00:00Z; }
    # shellcheck source=/dev/null
    . "$T/suite-run.sh"
    HARNESS_SUITE_RUN "harness-suite-$phase.txt" "$phase" )
}
rproj() {
  fx "$1"; put package.json '{"scripts":{"test:unit":"vitest run"}}'
  put src/a.ts 1; put src/z.ts 1; put tests/a.test.ts x; put tests/b.test.ts x
  put tests/impact-map.json '{"src/a.ts":["tests/a.test.ts"],"src/z.ts":[]}'
  RB0=$(commit base); put src/a.ts 2; RB1=$(commit fix)
}
# R1 a non-GitHub project with a map, TEST_SELECT unset -> the fix phase selects.
rproj "$T/r1"; suite "$T/r1" fix "$RB0"
F="$BUILD/harness-suite-fix.txt"
[ "$(head -1 "$F")" = "HARNESS_SUITE: selected 1 of the suite — npm run test:unit" ] && ok || bad "R1 header: $(head -3 "$F")"
[ "$(cat "$T/npm.log")" = "npm run test:unit -- tests/a.test.ts" ] && ok || bad "R1 argv: $(cat "$T/npm.log")"
grep -qF 'REPAIR-SELECT effective=1 (tests/impact-map.json)' "$BUILD/pipeline.log" && ok || bad "R1 pipeline.log: $(cat "$BUILD/pipeline.log")"
grep -qF 'TEST-SELECT effective=0 (default: not a GitHub-Issues project' "$BUILD/pipeline.log" && ok || bad "R1 the TEST_SELECT default must stay off: $(cat "$BUILD/pipeline.log")"
suite "$T/r1" head "$RB0"
[ "$(head -1 "$BUILD/harness-suite-head.txt")" = "HARNESS_SUITE: selected 1 of the suite — npm run test:unit" ] && ok || bad "R1 head phase: $(head -1 "$BUILD/harness-suite-head.txt")"
# R2 (AT-6) REPAIR_SELECT=0 -> as today.
suite "$T/r1" fix "$RB0" REPAIR_SELECT=0
[ "$(head -1 "$F")" = "HARNESS_SUITE: full (TEST_SELECT=0) — npm run test:unit" ] && ok || bad "R2 header: $(head -1 "$F")"
[ "$(cat "$T/npm.log")" = "npm run test:unit" ] && ok || bad "R2 argv: $(cat "$T/npm.log")"
grep -qF 'REPAIR-SELECT effective=0 (REPAIR_SELECT=0)' "$BUILD/pipeline.log" && ok || bad "R2 pipeline.log: $(cat "$BUILD/pipeline.log")"
# R3 phase lenses is unchanged: full for a non-GitHub project.
suite "$T/r1" lenses "$RB0"
[ "$(head -1 "$BUILD/harness-suite-lenses.txt")" = "HARNESS_SUITE: full (TEST_SELECT=0) — npm run test:unit" ] && ok || bad "R3 header: $(head -1 "$BUILD/harness-suite-lenses.txt")"
grep -q 'REPAIR-SELECT' "$BUILD/pipeline.log" && bad "R3 lenses resolved REPAIR_SELECT" || ok
# R4 (AT-7) no selector or map -> full.
fx "$T/r4"; put package.json '{"scripts":{"test:unit":"vitest run"}}'; put src/a.ts 1; put tests/a.test.ts x; B=$(commit base); put src/a.ts 2; commit fix >/dev/null
suite "$T/r4" fix "$B"
[ "$(head -1 "$F")" = "HARNESS_SUITE: full (TEST_SELECT=0) — npm run test:unit" ] && ok || bad "R4 header: $(head -1 "$F")"
grep -qF 'REPAIR-SELECT effective=0 (no selector or map in this project)' "$BUILD/pipeline.log" && ok || bad "R4 pipeline.log: $(cat "$BUILD/pipeline.log")"
# R5 SUITE_RUN_BASE wins over BASE: from BASE the diff holds an unmapped change.
rproj "$T/r5"; RB5=$RB0; put src/z.ts 2; Z=$(commit z); put src/a.ts 3; commit fix2 >/dev/null
suite "$T/r5" fix "$RB5"
[ "$(head -1 "$F")" = "HARNESS_SUITE: full (FULL: unmappable change src/z.ts) — npm run test:unit" ] && ok || bad "R5 from BASE: $(head -1 "$F")"
suite "$T/r5" fix "$RB5" SUITE_RUN_BASE="$Z"
[ "$(head -1 "$F")" = "HARNESS_SUITE: selected 1 of the suite — npm run test:unit" ] && ok || bad "R5 from SUITE_RUN_BASE: $(head -1 "$F")"
# R6 a red run writes failed-tests.txt; the next fix run passes it; a green run empties it.
rproj "$T/r6"
suite "$T/r6" lenses "$RB0" STUB_RC=1 STUB_FAILS=tests/b.test.ts
[ "$(cat "$BUILD/failed-tests.txt" 2>/dev/null)" = tests/b.test.ts ] && ok || bad "R6 failed list: [$(cat "$BUILD/failed-tests.txt" 2>/dev/null)] $(cat "$BUILD/harness-suite-lenses.txt")"
FRESH=0 suite "$T/r6" fix "$RB0"
[ "$(cat "$T/npm.log")" = "npm run test:unit -- tests/a.test.ts tests/b.test.ts" ] && ok || bad "R6 --failed did not reach the run: $(cat "$T/npm.log")"
[ -e "$BUILD/failed-tests.txt" ] && [ ! -s "$BUILD/failed-tests.txt" ] && ok || bad "R6 a green run must empty the list: [$(cat "$BUILD/failed-tests.txt" 2>/dev/null)]"
printf 'tests/b.test.ts\n' > "$BUILD/failed-tests.txt"
FRESH=0 suite "$T/r6" fix "$RB0" REPAIR_SELECT=0
[ "$(cat "$BUILD/failed-tests.txt")" = tests/b.test.ts ] && ok || bad "R6 REPAIR_SELECT=0 must not touch the list"
# R7 265 guard paths stay selected with the VERIFY_GUARD_MAX default (1000).
rproj "$T/r7"; : > "$T/r7/tests/static-guards.txt"
for i in $(seq -w 1 265); do echo x > "$T/r7/tests/g$i.guard.test.ts"; echo "tests/g$i.guard.test.ts" >> "$T/r7/tests/static-guards.txt"; done
git -C "$T/r7" add -A; git -C "$T/r7" -c commit.gpgsign=false commit -q -m guards; B7=$(git -C "$T/r7" rev-parse HEAD); put src/a.ts 9; commit fix3 >/dev/null
suite "$T/r7" fix "$B7"
[ "$(head -1 "$F")" = "HARNESS_SUITE: selected 266 of the suite — npm run test:unit" ] && ok || bad "R7 header: $(head -2 "$F")"
# R8 (lead BLOCK, lr-10287-c01b00316faa) a caller under set -u with BASE unset
# and no selection (phase lenses, TEST_SELECT off) must not read $BASE: the
# pool-test-postgres / suite-preflight suites call the block that way.
scratch_rm "$BUILD"; mkdir -p "$BUILD"; : > "$T/npm.log"
( cd "$T/r1" || exit 1
  set -u; unset BASE SCOPE_BASE SUITE_RUN_BASE
  export PATH="$T/fakebin:$PATH" HARNESS="$H" BUILD PROJECT=fx KEY=FX-1 ALERTS="$T/ALERTS.log" TMPDIR="$T/tmp"
  STAMP() { echo 2026-11-26T10:00:00Z; }
  # shellcheck source=/dev/null
  . "$T/suite-run.sh"
  HARNESS_SUITE_RUN harness-suite-lenses.txt lenses ) > "$T/r8.out" 2>&1; R8RC=$?
grep -q 'unbound variable' "$T/r8.out" && bad "R8 BASE unset under set -u: $(head -3 "$T/r8.out")" || ok
[ "$R8RC" = 0 ] && [ "$(cat "$T/npm.log")" = "npm run test:unit" ] && ok || bad "R8 rc $R8RC argv [$(cat "$T/npm.log")] $(head -3 "$T/r8.out")"
# R9 (lead NOTE, fail-safe) a red run whose output names no failed test (a
# compile error, an unknown reporter, a crash) must make the next fix run FULL:
# an unknown failure is never read as "nothing failed".
rproj "$T/r9"
suite "$T/r9" lenses "$RB0" STUB_RC=1
[ -e "$BUILD/failed-tests.unknown" ] && ok || bad "R9 a red run with no parsed test left no unknown marker"
FRESH=0 suite "$T/r9" fix "$RB0"
[ "$(cat "$T/npm.log")" = "npm run test:unit" ] && ok || bad "R9 the fix run after an unparsed red run must be full: $(cat "$T/npm.log")"
case "$(head -1 "$F")" in "HARNESS_SUITE: full (the earlier red run named no failed test)"*) ok ;; *) bad "R9 header: $(head -1 "$F")" ;; esac
[ ! -e "$BUILD/failed-tests.unknown" ] && ok || bad "R9 a green run must clear the unknown marker"
FRESH=0 suite "$T/r9" fix "$RB0"
[ "$(cat "$T/npm.log")" = "npm run test:unit -- tests/a.test.ts" ] && ok || bad "R9 after a green run the fix phase selects again: $(cat "$T/npm.log")"
# R9b a red run that names its failed test clears an old unknown marker.
: > "$BUILD/failed-tests.unknown"
FRESH=0 suite "$T/r9" lenses "$RB0" STUB_RC=1 STUB_FAILS=tests/b.test.ts
[ ! -e "$BUILD/failed-tests.unknown" ] && [ "$(cat "$BUILD/failed-tests.txt")" = tests/b.test.ts ] && ok || bad "R9b parsed red run: marker or list wrong"

# ═══ P: the rendered fix-round prompt ═════════════════════════════════════════
got=$(BUILD=/b/x BRANCH=ticket/fx-1 HARNESS="$T/no-harness" PROJECT="" bash -c '. "$0/bin/lib/stage-prompt.sh" && sp_render fix-round OUT && printf "%s" "$OUT"' "$DIR")
case "$got" in *'"$HARNESS/bin/verify-repair.sh" --build /b/x:'*) ok ;; *) bad "P1 the prompt does not name the wrapper: [$got]" ;; esac
case "$got" in *"npm run build' must pass"*) bad "P1 the prompt still says npm run build: [$got]" ;; *) ok ;; esac

echo "repair-tests.bh-10204: $PASS passed, $FAIL failed"
[ "$FAIL" = 0 ]
