#!/bin/bash
# tests/nightly-recheck.bh-11924-test.sh — BH-11924: a nightly ticket whose
# suite is green on current main is closed with the proof. It is not a request
# for a person (#11893 ended EXECUTE_EMPTY twice and then NEEDS_HUMAN).
#
# Drives the real bin/prebuild-repro.sh through the `prebuild repro (BH-2004)`
# block of bin/lib/rb/plan.sh, the real `execute result` block of
# bin/lib/rb/execute.sh, bin/lib/nightly-recheck.sh and ee_stop_check, on a
# scratch repo with a bare origin and the shared fake gh. 0 network calls.
#   R1  green before the plan: closed with sha, command, exit code and seconds;
#       no plan call
#   R2  red before the plan, green at the empty execute: BUILD_DEFERRED
#       nightly-green; ee_stop_check counts 0; no NEEDS_HUMAN, no label
#   R3  red both times: EXECUTE_EMPTY, as before
#   R4  the rule table: which ticket is a nightly ticket to recheck
#   R5  the RESULT line passes bin/result-prefix-ok.sh
#   R6  a refused close: the retry RESULT, which does not say closed
#   R7  NIGHTLY_RECHECK=0 runs no suite
# Run: HARNESS_TEST_SANDBOX=1 bash tests/nightly-recheck.bh-11924-test.sh
# hub-load: bin/prebuild-repro.sh and the execute lib run for real here; no hub loop script runs
set -uo pipefail
. "$(dirname "$0")/lib/scratch.sh" || exit 1
SRC=$(cd "$(dirname "$0")/.." && pwd)
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); }
bad() { FAIL=$((FAIL+1)); echo "FAIL: $1"; }
eq()  { [ "$2" = "$3" ] && ok || bad "$1: want '$3', got '$2'"; }
command -v jq >/dev/null || { echo "FAIL: jq is required"; exit 1; }
[ -f "$SRC/bin/lib/nightly-recheck.sh" ] || bad "bin/lib/nightly-recheck.sh does not exist"
unset HARNESS H HARNESS_ENV_DIR HARNESS_SECRET GH_TOKEN GITHUB_TOKEN NIGHTLY_RECHECK NR_GIT_DIR
export GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@t GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@t
S=tests/a-test.sh

# ── the scratch harness ─────────────────────────────────────────────────────
TPL="$T/tpl"; mkdir -p "$TPL"
for f in bin/prebuild-repro.sh bin/kind-gate.sh bin/lib/execute-empty.sh bin/lib/nightly-recheck.sh; do
  [ -f "$SRC/$f" ] && { scratch_install_closure "$f" "$TPL" >/dev/null || bad "could not install the closure of $f"; }
done
mkdir -p "$TPL/bin/lib" "$TPL/logs" "$TPL/state" "$TPL/flags" "$TPL/env" "$TPL/builds" "$T/pb"
cat > "$TPL/bin/fleet-conf.sh" <<'SH'
#!/bin/bash
case "$1 ${2:-}" in "p repo") echo o/r ;; "p board_prefix") echo - ;; "--projects ") echo p ;; *) exit 1 ;; esac
SH
printf '#!/bin/bash\necho "$*" >> "$HARNESS/logs/holds"\n' > "$TPL/bin/needs-human-hold.sh"
printf '#!/bin/bash\necho "$*" >> "$HARNESS/logs/agent-calls"\n' > "$TPL/bin/agent-call.sh"
printf '#!/bin/bash\necho "$*" >> "$HARNESS/logs/alerts"\n' > "$TPL/bin/alert-line.sh"
printf '#!/bin/bash\necho "$*" >> "%s/net-calls"\nexit 7\n' "$T" > "$T/pb/curl"
printf '#!/bin/bash\nexec bash "%s/tests/lib/nightly-gh-patch.bh-11924.sh" "$@"\n' "$SRC" > "$T/pb/gh"
chmod +x "$TPL/bin"/*.sh "$T/pb"/*; : > "$T/net-calls"
awk 'index($0,"# >>> prebuild repro (BH-2004)")==1{f=1} f; index($0,"# <<< prebuild repro")==1{exit}' "$SRC/bin/lib/rb/plan.sh" > "$T/plan-block.sh"
awk 'index($0,"# >>> execute result")==1{f=1;next} index($0,"# <<< execute result")==1{exit} f' "$SRC/bin/lib/rb/execute.sh" > "$T/exec-block.sh"
grep -E '^CKPT_(WIP|NONWIP)_COUNT\(\)' "$SRC/bin/lib/rb/plan.sh" > "$T/ckpt.sh"
[ -s "$T/plan-block.sh" ] && [ -s "$T/exec-block.sh" ] && [ -s "$T/ckpt.sh" ] && ok || bad "could not read a pipeline block"

# The suite of the ticket: green when the file `green` is on main. It records
# that it ran and the environment it saw.
newcase() { # newcase <name> <green|red|skip>
  C="$T/$1"; H="$C/h"; B="$C/build"; mkdir -p "$C/comments" "$B"; cp -a "$TPL" "$H"
  git init -q --bare -b main "$C/origin.git"; git init -q -b main "$C/repo"
  mkdir -p "$C/repo/tests" "$C/repo/bin"
  printf '#!/bin/bash\necho run >> "%s/suite-runs"; env > "%s/suite-env"\n[ -f green ] || { echo "FAIL: x"; exit 1; }\ncat green\n' "$C" "$C" > "$C/repo/$S"
  printf '#!/bin/bash\necho x >> "%s/suite-runs"\n' "$C" > "$C/repo/bin/x.sh"
  ( cd "$C/repo" && git add -A && git commit -qm base && git remote add origin "$C/origin.git" && git push -q origin main && git checkout -q -b ticket/bh-7 ) 2>/dev/null
  turn "$2"; ticket "cromford[bot]" Bot "<!-- harness-nightly-red:$S -->"; printf '{"title":"Nightly: a red","labels":[],"body":""}\n' > "$B/ticket-meta.json"; }
turn() { # what main holds now, moved on origin by another clone
  local w="$C/push"; [ -d "$w" ] || git clone -q "$C/origin.git" "$w" 2>/dev/null
  ( cd "$w" && case "$1" in green) echo '3 passed, 0 failed' > green ;; skip) echo 'SKIP: no jq' > green ;; gone) git rm -q "$S" ;; *) echo "$1" > other ;; esac
    git add -A && git commit -qm "main: $1" && git push -q origin HEAD:main ) 2>/dev/null
  MAIN=$(git -C "$C/origin.git" rev-parse main); }
ticket() { # ticket <login> <type> <body> [title]
  jq -nc --arg l "$1" --arg y "$2" --arg b "$3" --arg t "${4:-Nightly: $S red on main}" \
    '[{number: 7, title: $t, body: ($b + "\nred"), state: "open", labels: [{name: "ai-build"}], user: {login: $l, type: $y}}]' > "$C/open.json"; }
gev() { env -u HARNESS_TEST_SANDBOX PATH="$T/pb:$PATH" HARNESS="$H" H="$H" HARNESS_ENV_DIR="$H/env" JOBS_URL= GH_TOKEN=gh-fixture-token GITHUB_TOKEN=gh-fixture-token \
  FAKE_SINK="$C/sink" FAKE_OPEN="$C/open.json" FAKE_COMMENTS="$C/comments" LANE_REGISTRY="$T/lanes.json" "$@"; }
bash "$SRC/bin/lanes-build.sh" --root "$SRC" --to "$T/lanes.json" >/dev/null 2>&1 || bad "could not compose the lane registry"
{ echo 'cd "$1" || exit 9; STAMP() { echo TS; }; RESULT() { echo "$*" > "$BUILD/RESULT"; }'; cat "$T/plan-block.sh"; echo 'echo plan-call >> "$BUILD/plan-calls"'; } > "$T/plan-run.sh"
{ echo 'set -uo pipefail; cd "$1" || exit 9
STAMP() { echo TS; }; RESULT() { echo "$*" > "$BUILD/RESULT"; }; STAGE_LANE_DEFER() { :; }; CKPT_STOP() { :; }; CKPT_SQUASH_WIP() { :; }; CKPT_SQUASH_REFUSED() { :; }
BASE=main BRANCH=ticket/bh-7'; cat "$T/ckpt.sh"; echo '. "$HARNESS/bin/lib/execute-empty.sh"'; cat "$T/exec-block.sh"; } > "$T/exec-run.sh"
plan() { gev "$@" PROJECT=p TICKET=7 KEY=BH-7 BUILD="$B" bash "$T/plan-run.sh" "$C/repo" > "$C/out" 2>&1; RC=$?; }
execb() { rm -f "$B/RESULT"; printf 'nothing to change\n' > "$B/execute-run.txt"; gev "$@" PROJECT=p TICKET=7 KEY=BH-7 BUILD="$B" bash "$T/exec-run.sh" "$C/repo" > "$C/out" 2>&1; RC=$?; }
recheck() { gev "$@" NR_LIB="$SRC/bin/lib/nightly-recheck.sh" bash -c 'cd "$1" && . "$HARNESS/bin/lib/nightly-recheck.sh" && nr_recheck p 7 BH-7 "$2"' _ "$C/repo" "$B" > "$C/out" 2>&1; RC=$?; }
r1() { head -1 "$B/RESULT" 2>/dev/null; }
state() { jq -r '.[0].state' "$C/open.json"; }
runs() { grep -c . "$C/suite-runs" 2>/dev/null || true; }
note() { jq -r '.[-1].body // empty' "$C/comments/7.json" 2>/dev/null; }

M="<!-- harness-nightly-red:$S -->"
t4() { eq "R4 $1" "$RC/$(runs)/$(state)" "$2"; }

g_r1() {
# ── R1, R5 ──────────────────────────────────────────────────────────────────
newcase r1 green; plan
eq "R1 the build ends deferred" "$RC" 3
eq "R1 RESULT" "$(r1)" "BUILD_DEFERRED nightly-green $S on ${MAIN:0:12}: ticket closed"
eq "R1 the ticket" "$(state)" closed
[ ! -e "$B/plan-calls" ] && [ ! -e "$H/logs/agent-calls" ] && ok || bad "R1 a plan or model call was made"
[ -e "$B/COMMENTED" ] && ok || bad "R1 no COMMENTED marker"
N=$(note)
for w in "$MAIN" "bash $S" "xit code: 0" "<!-- harness-nightly-green:$S -->"; do grep -qF -- "$w" <<<"$N" && ok || bad "R1 the comment has no '$w': $N"; done
grep -qE '[0-9]+ s(econds)?\b' <<<"$N" && ok || bad "R1 the comment has no seconds: $N"
eq "R1 the suite ran once, on main" "$(runs)" 1
eq "R1 no work tree is left" "$(git -C "$C/repo" worktree list | grep -c .)" 1
[ -s "$C/suite-env" ] && ! grep -qE '^(GH_TOKEN|GITHUB_TOKEN|HARNESS|H)=|fixture-token' "$C/suite-env" && ok || bad "R1 the suite saw a token or the harness root (or did not run)"
HARNESS="$SRC" bash "$SRC/bin/result-prefix-ok.sh" "$(r1)" && ok || bad "R5 result-prefix-ok refuses: $(r1)"

}
g_r2() {
# ── R2, R3 ──────────────────────────────────────────────────────────────────
newcase r2 red; plan
eq "R2 red on main: the plan runs" "$RC/$(grep -c . "$B/plan-calls" 2>/dev/null)/$(runs)" 0/1/1
eq "R2 red: the ticket stays open, no comment" "$(state)/$(note)" open/
turn green; execb
eq "R2 the empty execute ends deferred" "$RC" 3
eq "R2 RESULT" "$(r1)" "BUILD_DEFERRED nightly-green $S on ${MAIN:0:12}: ticket closed"
eq "R2 the ticket" "$(state)" closed
HARNESS="$SRC" bash "$SRC/bin/result-prefix-ok.sh" "$(r1)" && ok || bad "R5 result-prefix-ok refuses: $(r1)"
for k in 1 2; do mkdir -p "$H/builds/pool-p-BH-7-20261227000$k"; cp "$B/RESULT" "$H/builds/pool-p-BH-7-20261227000$k/RESULT" 2>/dev/null; done
gev bash -c '. "$HARNESS/bin/lib/execute-empty.sh"; ee_stop_check p BH-7 7' >/dev/null 2>&1; eq "R2 ee_stop_check counts 0" "$?" 0
[ ! -e "$H/logs/holds" ] && [ -z "$(grep -rl NEEDS_HUMAN "$B" "$H/builds" "$H/logs" 2>/dev/null)" ] && ok || bad "R2 a person was asked"
eq "R2 no label call" "$(grep -c '/labels' "$C/sink")" 0

newcase r2w red; plan; turn green
( cd "$C/repo" && echo a > a && git add -A && git commit -qm "wip: checkpoint execute a" )
execb; eq "R2 a branch with only checkpoints is rechecked too" "$(r1)" "BUILD_DEFERRED nightly-green $S on ${MAIN:0:12}: ticket closed"
newcase r2n green; rm -f "$B/RESULT"
printf 'rule=ceiling elapsed_s=24 total=2 ceiling=5\n' > "$B/execute-run.txt.noprogress"
execb; eq "R2 a no-progress stop is rechecked too" "$(r1)" "BUILD_DEFERRED nightly-green $S on ${MAIN:0:12}: ticket closed"

}
g_r3() {
newcase r3 red; plan; execb
eq "R3 red both times" "$RC/$(r1)" "5/EXECUTE_EMPTY no changes produced"
eq "R3 the ticket" "$(state)/$(runs)" open/2
eq "R3 no work tree is left" "$(git -C "$C/repo" worktree list | grep -c .)" 1

# ── R4 the rule table ───────────────────────────────────────────────────────
newcase r4a green; recheck; t4 "the App, marker, suite on main" 10/1/closed
newcase r4b green; ticket "github-actions[bot]" Bot "$M"; recheck; t4 "github-actions[bot]" 10/1/closed
newcase r4c green; ticket a-person User "$M"; recheck; t4 "a person's ticket" 0//open
newcase r4d green; ticket "other-app[bot]" Bot "$M"; recheck; t4 "another bot" 0//open
newcase r4e green; ticket "cromford[bot]" Bot "<!-- harness-nightly-red -->"; recheck; t4 "the run-level marker" 0//open
}
g_r4b() {
newcase r4f green; ticket "cromford[bot]" Bot "<!-- harness-nightly-red:tests/../bin/x.sh -->"; recheck; t4 "a path with .." 0//open
newcase r4g green; ticket "cromford[bot]" Bot "<!-- harness-nightly-red:tests/a-test.sh;touch \$HARNESS/pwned.sh -->"; recheck; t4 "a path with shell text" 0//open
newcase r4h gone; recheck; t4 "the suite is not on main" 0//open
newcase r4i green; ticket "cromford[bot]" Bot "$M" "A child: split of the nightly ticket"; recheck; t4 "a child that copied the marker" 0//open
newcase r4j skip; recheck; eq "R4 a suite that skips proves nothing" "$RC/$(state)" 21/open
newcase r4k green; git -C "$C/repo" remote set-url origin "$C/none.git"; recheck; eq "R4 main cannot be fetched" "$RC/$(runs)/$(state)" 21//open

}
g_r6() {
# ── R6, R7 ──────────────────────────────────────────────────────────────────
for w in FAKE_PATCH_STATUS=403 FAKE_PATCH_STUCK=1 FAKE_COMMENT_STATUS=500; do
  newcase "r6-${w%%=*}" green; plan "$w"
  eq "R6 $w: the retry RESULT" "$RC/$(r1)" "3/BUILD_DEFERRED nightly-green $S on ${MAIN:0:12}: ticket close failed, retrying next offer"
  [ ! -e "$B/COMMENTED" ] && [ ! -e "$B/prebuild-repro.txt" ] && ok || bad "R6 $w: the next offer would not retry"
  HARNESS="$SRC" bash "$SRC/bin/result-prefix-ok.sh" "$(r1)" && ok || bad "R5 result-prefix-ok refuses: $(r1)"
done
}
g_r7() {
newcase r7 green; plan NIGHTLY_RECHECK=0
eq "R7 the switch off: no suite, the plan runs" "$RC/$(runs)/$(state)/$(grep -c . "$B/plan-calls" 2>/dev/null)" 0//open/1
execb NIGHTLY_RECHECK=0; eq "R7 the switch off: EXECUTE_EMPTY as before" "$(r1)/$(runs)" "EXECUTE_EMPTY no changes produced/"
newcase r7r green; plan REPRO_GATE=0; eq "R7 REPRO_GATE=0 does not turn the recheck off" "$(state)" closed
}

# The groups share no data (each case has its own dir), so they run at once.
for g in g_r1 g_r2 g_r3 g_r4b g_r6 g_r7; do ( PASS=0; FAIL=0; "$g"; echo "$PASS $FAIL" > "$T/$g.count" ) > "$T/$g.log" 2>&1 & done
wait
for g in g_r1 g_r2 g_r3 g_r4b g_r6 g_r7; do
  cat "$T/$g.log"
  if read -r p f < "$T/$g.count"; then PASS=$((PASS + p)); FAIL=$((FAIL + f)); else bad "group $g did not finish"; fi
done 2>/dev/null

[ ! -s "$T/net-calls" ] && ok || bad "a network call was made: $(head -3 "$T/net-calls")"
echo "nightly-recheck: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
