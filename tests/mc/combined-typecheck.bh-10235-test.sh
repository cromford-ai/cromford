#!/bin/bash
# hub-load: one driven run of bin/merge-conductor.sh whole with the real fragment; the gate sits in pr_worker and the tick end in tick_project, not in one library function
# tests/mc/combined-typecheck.bh-10235-test.sh — the conductor fragment
# bin/merge-conductor.d/bh-10235-combined-typecheck.sh (BH-10235): the gate in
# pr_worker, the tick end in tick_project, the hold comment, and one driven
# run of bin/merge-conductor.sh WHOLE with the real fragment and the real
# engine (bin/prequeue-combined.sh) on fixture repos.
#
#   G1 no finished run: hold, ready-why combined-typecheck-pending
#   G2 hold: hold, one comment naming both PRs and the error line
#   G3 hold-alone: red, a BLOCKED_HUMAN transition and one comment
#   G4 a verdict for an older head of the PR: pending hold
#   G5 enter: proceed, no comment, no ready-why
#   G6 knob 0: proceed, no state file
#   G7 no catalog file: proceed, no state file
#   G8 MC_ON_MACHINE=1: proceed, one `cct: off (lane-run machine)` line
#   G9 a verdict on another main: pending hold
#   G10 the wait bound: a head pending longer than one run's timeout
#       (MC_COMBINED_TYPECHECK_TIMEOUT_S) proceeds with one
#       COMBINED_TYPECHECK_WAIVED line; a younger pending head still holds;
#       a found verdict removes the pending mark
#   E1 the same set on two ticks: one engine start
#   E2 one queue-log line per finished run, with result= runs= secs=
#   E3 held=#12(collides #11)
#   E4 a dead pid and no done: could-not-run written by the next tick end
#   E5 could-not-run: every member proceeds
#   E6 prune removes what is older than KEEP_DAYS
#   E7 a fetch that fails: the set settles could-not-run on main "-", members proceed
#   E9 a busy git lock: main kept, no run, a hold stays held; E9b the wait
#      bound still releases a head with no verdict
#   E10 a failed fetch keeps main and a hold; a head with no verdict proceeds
#   E11 a fetch failing past one run's timeout settles on main "-": all proceed
#   E8 a QUEUED row is the prefix and never a candidate; MAX_SET defers the rest
#   C1 one comment per (PR, head, collider) over two ticks
#   C2 a failed post writes no mark, and the next tick posts again
#   C3 the marker <!-- combined-typecheck:<num>:<head>:<collider> -->
#   K1 the knob fallbacks with no row and no env
#   D1 driven whole: tick 1 holds #11 and #12 and starts one run; tick 2
#      enqueues #11 and holds #12 with one comment. Red if the T5 call site goes.
#   D2 driven whole: three compatible PRs enqueue on tick 2, engine runs=1
# Run: HARNESS_TEST_SANDBOX=1 bash tests/mc/combined-typecheck.bh-10235-test.sh
set -uo pipefail
. "$(dirname "$0")/../lib/scratch.sh" || exit 1
DIR=$(cd "$(dirname "$0")/../.." && pwd)
FRAG="$DIR/bin/merge-conductor.d/bh-10235-combined-typecheck.sh"
[ -f "$FRAG" ] && [ -f "$DIR/bin/prequeue-combined.sh" ] && [ -f "$DIR/bin/merge-conductor.sh" ] || { echo "FAIL: fragment, engine or conductor missing"; exit 1; }
command -v jq >/dev/null || { echo "jq missing — skipping"; exit 0; }
command -v git >/dev/null || { echo "git missing — skipping"; exit 0; }
command -v flock >/dev/null && command -v setsid >/dev/null || { echo "flock/setsid missing — skipping"; exit 0; }
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); }
bad() { FAIL=$((FAIL+1)); echo "FAIL: $1"; }

export GIT_CONFIG_GLOBAL="$T/gitconfig" GIT_CONFIG_NOSYSTEM=1
git config --global user.email t@example.com
git config --global user.name t
git config --global init.defaultBranch main
git config --global commit.gpgsign false
git config --global protocol.file.allow always

# ── a fixture repo: tc.sh is the type check (see tests/prequeue-combined.bh-10235-test.sh)
R="$T/repo"; git init -q "$R"; mkdir -p "$R/src/checkout"
cat > "$R/tc.sh" <<'EOF'
#!/bin/bash
for f in src/*.ts src/*/*.ts src/*/*/*.ts; do
  [ -f "$f" ] || continue
  grep -n "from '@/" "$f" | while IFS=: read -r l rest; do
    p=$(printf '%s' "$rest" | sed -n "s|.*from '@/\([^']*\)'.*|\1|p")
    [ -f "src/$p.ts" ] || echo "$f($l,1): error TS2307: Cannot find module '@/$p'"
  done
done > .tc.out
cat .tc.out; [ ! -s .tc.out ]; rc=$?; rm -f .tc.out; exit $rc
EOF
echo "export class CheckoutManager {}" > "$R/src/checkout/checkout-manager.ts"
echo "import { CheckoutManager } from '@/checkout/checkout-manager'" > "$R/src/app.ts"
printf '.tc.out\n' > "$R/.gitignore"
git -C "$R" add -A; git -C "$R" commit -qm main; MAIN=$(git -C "$R" rev-parse HEAD)
pr() {
  local n="$1"; shift
  git -C "$R" checkout -q -b "pr$n" "$MAIN"; ( cd "$R" && eval "$*" ) || bad "fixture pr $n"
  git -C "$R" add -A; git -C "$R" commit -qm "pr $n"
  printf -v "H$n" '%s' "$(git -C "$R" rev-parse HEAD)"; git -C "$R" checkout -q main
}
pr 11 "echo \"import { CheckoutManager } from '@/checkout/checkout-manager'\" > src/checkout.test.ts"
pr 12 'mkdir -p src/pipeline/checkout && git mv src/checkout/checkout-manager.ts src/pipeline/checkout/checkout-manager.ts && sed -i "s|@/checkout/checkout-manager|@/pipeline/checkout/checkout-manager|" src/app.ts'
pr 13 'echo "export const c = 1" > src/c.ts'
pr 14 'echo "export const d = 1" > src/d.ts'
pr 15 'echo "export const e = 1" > src/e.ts'
H11=${H11:-}; H12=${H12:-}; H13=${H13:-}; H14=${H14:-}; H15=${H15:-}
# The funnel checkout's view of main (the unit half's mc_funnel_repo is $R).
git -C "$R" update-ref refs/remotes/origin/main "$MAIN"

# ════════════════════════════════════════════════════════════════════════════
# Unit half: the fragment sourced with the conductor's helpers stubbed.
# ════════════════════════════════════════════════════════════════════════════
U="$T/u"; mkdir -p "$U/h/catalog/combined-typecheck.d" "$U/h/locks"
scratch_install_closure bin/prequeue-combined.sh "$U/h" >/dev/null || exit 1
printf '{"cmd":"bash tc.sh","runner":"local"}\n' > "$U/h/catalog/combined-typecheck.d/demo.json"
SLUG=example-org/demo-os
CD="$U/state/combined/example-org_demo-os"
# ush <commands> — run commands in a shell with the fragment and the stubs.
ush() {
  env -u MC_COMBINED_TYPECHECK -u MC_ON_MACHINE MC_H="$U/h" MC_STATE_DIR="$U/state" MC_ROWS="$U/rows.tsv" \
    MC_LOG="$U/mc.log" P=demo PROVIDER=mergify MC_TICK_ID="${TICK:-t1}" U="$U" R="$R" FRAG="$FRAG" KNOB="${KNOB:-1}" \
    MC_ON_MACHINE="${ONM:-}" GHREST="$DIR/bin/lib/gh-rest.sh" bash -c '
    . "$GHREST" || exit 8
    mc_log() { echo "$*" >> "$MC_LOG"; }
    lane_knob() { [ "$2" = MC_COMBINED_TYPECHECK ] && printf "%s" "$KNOB"; [ "$2" = MC_COMBINED_TYPECHECK_KEEP_DAYS ] && printf "%s" "${KEEP:-}"; return 0; }
    mc_ready_why() { printf "%s\t%s\t%s\t%s\n" "$1" "$2" "$3" "$4" >> "$U/why.tsv"; }
    mc_transition() { printf "%s\t%s\t%s\t%s\n" "$1" "$2" "$3" "$4" >> "$U/trans.tsv"; }
    mc_attempt_has() { grep -qxF "$1" "$U/attempts" 2>/dev/null; }
    mc_attempt_put() { echo "$1" >> "$U/attempts"; }
    mc_use_token() { :; }
    gh_rest() { [ -e "$U/ghfail" ] && { GH_REST_STATUS=502; return 1; }; local b=""; for a in "$@"; do case "$a" in body=@*) b=$(cat "${a#body=@}") ;; esac; done
      { echo "=== $1 $2"; echo "$b"; } >> "$U/posts"; return 0; }
    mc_git_locked() { shift; [ -e "$U/lockbusy" ] && return 99; "$@"; }
    mc_funnel_repo() { [ -e "$U/fetchfail" ] && return 1; MC_FUNNEL_WT="$R"; MC_REMOTE=origin; }
    mc_merge_tree_fetch() { return 0; }
    mc_git_auth_clear() { :; }
    . "$FRAG" || exit 9
    '"$1"
}
ureset() { scratch_rm "$U/state"; rm -f "$U/why.tsv" "$U/trans.tsv" "$U/attempts" "$U/posts" "$U/mc.log" "$U/ghfail" "$U/fetchfail" "$U/lockbusy"; : > "$U/rows.tsv"; }
gate() { ush "HOTFIX_THIS=0; mc_cct_gate demo $SLUG $1 $2 $SLUG#$1; echo \$CCT_VERDICT"; }
tickend() { ush "mc_cct_tick_end $SLUG"; }
# waitdone — wait for every started run to have done (the engine is detached).
waitdone() { local i; for i in $(seq 1 120); do
  local open=0 r; for r in "$CD"/runs/*/; do [ -e "$r/started" ] && [ ! -e "$r/done" ] && open=1; done
  [ "$open" = 0 ] && return 0; sleep 0.5; done; return 1; }
# fakerun <fp> <main> <result> <verdict lines...> — a finished run dir.
fakerun() {
  local rd="$CD/runs/$1" m="$2" res="$3"; shift 3; mkdir -p "$rd"; echo "$m" > "$rd/main"; : > "$rd/prefix"; : > "$rd/verdict.tsv"; : > "$rd/candidates"
  local l; for l in "$@"; do printf '%s\n' "$l" | tr ' ' '\t' >> "$rd/verdict.tsv"; printf '%s\n' "$l" | awk '{print $1, $2}' >> "$rd/candidates"; done
  echo "result=$res runs=3 secs=4 main=${m:0:12} set=- prefix=-" > "$rd/summary"; : > "$rd/started"; : > "$rd/done"
  echo "src/checkout.test.ts(1,1): error TS2307: Cannot find module '@/checkout/checkout-manager'" > "$rd/12.errors"; cp "$rd/12.errors" "$rd/13.errors"
}
whyk() { awk -F'\t' -v k="$SLUG#$1" '$1==k {print $3}' "$U/why.tsv" 2>/dev/null | tail -1; }
nposts() { grep -c '^=== POST' "$U/posts" 2>/dev/null || true; }

# G1 nothing finished
ureset
[ "$(gate 11 "$H11")" = hold ] && [ "$(whyk 11)" = combined-typecheck-pending ] && ok || bad "G1: pending hold (why $(cat "$U/why.tsv" 2>/dev/null))"
[ -s "$CD/cand.t1/11" ] && [ "$(cut -f1,2 "$CD/cand.t1/11")" = "11	$H11" ] && ok || bad "G1: the head joins this tick's candidate set"

# G2 hold, collider 11
ureset; mkdir -p "$CD"; echo "$MAIN" > "$CD/main"
fakerun aa "$MAIN" held:1 "11 $H11 enter -" "12 $H12 hold 11"
[ "$(gate 12 "$H12")" = hold ] && [ "$(whyk 12)" = combined-typecheck ] && ok || bad "G2: hold, ready-why combined-typecheck (why $(cat "$U/why.tsv" 2>/dev/null))"
[ "$(nposts)" = 1 ] && grep -q '^=== POST repos/example-org/demo-os/issues/12/comments' "$U/posts" && ok || bad "G2: one comment on #12 ($(cat "$U/posts" 2>/dev/null))"
grep -q 'main + #11 type-checks red when #12 is added. It collides with #11.' "$U/posts" && ok || bad "G2: the comment names both PRs ($(cat "$U/posts" 2>/dev/null))"
grep -q "error TS2307: Cannot find module '@/checkout/checkout-manager'" "$U/posts" && ok || bad "G2: the comment quotes the error line"
# C3 the marker
grep -qx "<!-- combined-typecheck:12:$H12:11 -->" "$U/posts" && ok || bad "C3: the marker line"
# C1 the next tick: no second comment
gate 12 "$H12" >/dev/null
[ "$(nposts)" = 1 ] && ok || bad "C1: one comment per (PR, head, collider) over two ticks (got $(nposts))"
# G5 the entering member
[ "$(gate 11 "$H11")" = proceed ] && [ -z "$(whyk 11)" ] && ok || bad "G5: enter proceeds with no ready-why"
[ "$(nposts)" = 1 ] && ok || bad "G5: no comment for an entering PR"
# G4 an older head of #12
[ "$(gate 12 "$H13")" = hold ] && [ "$(whyk 12)" = combined-typecheck-pending ] && ok || bad "G4: an older head's verdict is not a match"
# G9 the same verdict on another main
echo "$H14" > "$CD/main"
[ "$(gate 11 "$H11")" = hold ] && [ "$(whyk 11)" = combined-typecheck-pending ] && ok || bad "G9: a verdict on another main is not a match"

# C2 a failed post: no mark, the next tick posts
ureset; mkdir -p "$CD"; echo "$MAIN" > "$CD/main"; fakerun aa "$MAIN" held:1 "11 $H11 enter -" "12 $H12 hold 11"
touch "$U/ghfail"
[ "$(gate 12 "$H12")" = hold ] && ok || bad "C2: the hold stands when the post fails"
grep -q . <<<"$(ls "$CD/commented/" 2>/dev/null)" && bad "C2: no mark after a failed post" || ok
grep -q 'COMBINED_TYPECHECK comment NOT posted' "$U/mc.log" && ok || bad "C2: one NOT posted line"
rm -f "$U/ghfail"; gate 12 "$H12" >/dev/null
[ "$(nposts)" = 1 ] && ls "$CD/commented/" | grep -q "12_${H12}_11" && ok || bad "C2: the next tick posts and marks"

# G3 hold-alone
ureset; mkdir -p "$CD"; echo "$MAIN" > "$CD/main"; fakerun aa "$MAIN" held:1 "11 $H11 enter -" "13 $H13 hold-alone -"
[ "$(gate 13 "$H13")" = red ] && ok || bad "G3: red"
awk -F'\t' -v k="$SLUG#13" '$1==k && $2=="BLOCKED_HUMAN" && $3 ~ /^combined-typecheck-red: / && $4==h' h="$H13" "$U/trans.tsv" 2>/dev/null | grep -q . \
  && ok || bad "G3: BLOCKED_HUMAN combined-typecheck-red (got $(cat "$U/trans.tsv" 2>/dev/null))"
[ "$(nposts)" = 1 ] && grep -q 'type-checks red merged onto main' "$U/posts" && ok || bad "G3: one comment ($(cat "$U/posts" 2>/dev/null))"

# E5 could-not-run and base-red: every member proceeds
for res in could-not-run base-red; do
  # base-red keeps a hold-conflict row (the engine's conflict pass runs first);
  # the summary's result still lets that member proceed.
  ureset; mkdir -p "$CD"; echo "$MAIN" > "$CD/main"; fakerun aa "$MAIN" "$res" "11 $H11 enter -" "12 $H12 hold-conflict 11"
  [ "$(gate 12 "$H12")" = proceed ] && [ ! -e "$U/trans.tsv" ] && [ ! -e "$U/posts" ] && ok || bad "E5: $res proceeds"
done

# G6 knob 0, G7 no catalog file, G8 lane-run machine
ureset
[ "$(KNOB=0 gate 11 "$H11")" = proceed ] && [ ! -e "$U/state" ] && ok || bad "G6: knob 0 proceeds and writes nothing"
mv "$U/h/catalog/combined-typecheck.d/demo.json" "$U/demo.json"
[ "$(gate 11 "$H11")" = proceed ] && [ ! -e "$U/state" ] && ok || bad "G7: no catalog file proceeds and writes nothing"
mv "$U/demo.json" "$U/h/catalog/combined-typecheck.d/demo.json"
[ "$(ush 'PROVIDER=native; mc_cct_gate demo '"$SLUG"' 11 '"$H11"' k; echo $CCT_VERDICT')" = proceed ] && [ ! -e "$U/state" ] && ok || bad "G6: a non-mergify provider proceeds"
[ "$(ONM=1 gate 11 "$H11")" = proceed ] && [ ! -e "$U/state" ] && ok || bad "G8: a lane-run machine proceeds"
ONM=1 gate 11 "$H11" >/dev/null
[ "$(grep -c 'cct: off (lane-run machine)' "$U/mc.log")" = 1 ] && ok || bad "G8: one off line over two calls (got $(grep -c 'cct: off' "$U/mc.log"))"

# E1/E2/E3: two ticks on one set, the real engine
ureset
gate 11 "$H11" >/dev/null; gate 12 "$H12" >/dev/null; tickend
[ "$(grep -c 'COMBINED_TYPECHECK_START' "$U/mc.log")" = 1 ] && ok || bad "E1: one start on tick 1 ($(cat "$U/mc.log"))"
[ ! -d "$CD/cand.t1" ] && ok || bad "E1: the tick end removes its candidate dir"
waitdone && ok || bad "E1: the run finished ($(cat "$CD"/runs/*/engine.log 2>/dev/null))"
TICK=t2 gate 11 "$H11" >/dev/null; TICK=t2 gate 12 "$H12" >/dev/null; TICK=t2 tickend
[ "$(grep -c 'COMBINED_TYPECHECK_START' "$U/mc.log")" = 1 ] && ok || bad "E1: still one start after tick 2 (same set)"
[ "$(ls -d "$CD"/runs/*/ | wc -l)" = 1 ] && ok || bad "E1: one run dir"
L=$(grep ' COMBINED_TYPECHECK set=' "$U/mc.log")
[ "$(grep -c . <<<"$L")" = 1 ] && ok || bad "E2: one queue-log line for the run (got $L)"
case "$L" in "$SLUG COMBINED_TYPECHECK set="*" main=${MAIN:0:12} candidates=#11,#12 prefix=- result=held:1 runs="*" secs="*" held=#12(collides #11)") ok ;;
  *) bad "E2/E3: the log line (got '$L')" ;; esac
r=$(sed -n 's/.* runs=\([0-9]*\) .*/\1/p' <<<"$L"); s=$(cat "$CD"/runs/*/summary)
case "$s" in "result=held:1 runs=$r "*) ok ;; *) bad "E2: runs= is the summary's (log $r, summary $s)" ;; esac
TICK=t3 gate 12 "$H12" >/dev/null
[ "$(whyk 12)" = combined-typecheck ] && ok || bad "E1: the gate reads the finished run"

# E4 a dead pid and no done
ureset; mkdir -p "$CD/runs/dead"; echo "$MAIN" > "$CD/runs/dead/main"; printf '11 %s\n' "$H11" > "$CD/runs/dead/candidates"; : > "$CD/runs/dead/prefix"
date +%s > "$CD/runs/dead/started"; bash -c 'exit 0' & dp=$!; wait "$dp"; echo "$dp" > "$CD/runs/dead/pid"
tickend
[ -e "$CD/runs/dead/done" ] && case "$(cat "$CD/runs/dead/summary")" in "result=could-not-run runs=0 "*"why=timeout") true ;; *) false ;; esac \
  && ok || bad "E4: could-not-run written ($(cat "$CD/runs/dead/summary" 2>/dev/null))"
grep -q 'COMBINED_TYPECHECK set=dead main=.* result=could-not-run .* why=timeout' "$U/mc.log" && ok || bad "E4: one log line ($(cat "$U/mc.log"))"
echo "$MAIN" > "$CD/main"
[ "$(gate 11 "$H11")" = proceed ] && ok || bad "E4/E5: the settled member proceeds"
# A live pid is not settled, and no second run starts beside it.
ureset; mkdir -p "$CD/runs/live"; echo "$MAIN" > "$CD/runs/live/main"; printf '11 %s\n' "$H11" > "$CD/runs/live/candidates"; : > "$CD/runs/live/prefix"
date +%s > "$CD/runs/live/started"; sleep 30 & lp=$!; echo "$lp" > "$CD/runs/live/pid"
gate 12 "$H12" >/dev/null; tickend
[ ! -e "$CD/runs/live/done" ] && ! grep -q COMBINED_TYPECHECK_START "$U/mc.log" 2>/dev/null && ok || bad "E4: a live run is left alone and no second run starts"
kill "$lp" 2>/dev/null; wait "$lp" 2>/dev/null

# G10 the wait bound: never held pending for longer than one run's timeout
ureset
[ "$(gate 11 "$H11")" = hold ] && [ -e "$CD/pending/11_$H11" ] && ok || bad "G10: the first pending tick writes the pending mark ($(ls "$CD/pending" 2>/dev/null))"
touch -d '19 minutes ago' "$CD/pending/11_$H11"
[ "$(gate 11 "$H11")" = hold ] && ok || bad "G10: 19 minutes pending (under 1200 s) still holds"
touch -d '21 minutes ago' "$CD/pending/11_$H11"
: > "$U/why.tsv"
[ "$(gate 11 "$H11")" = proceed ] && [ -z "$(whyk 11)" ] && ok || bad "G10: 21 minutes pending (over 1200 s) proceeds"
[ "$(gate 11 "$H11")" = proceed ] && [ "$(grep -c "COMBINED_TYPECHECK_WAIVED" "$U/mc.log")" = 1 ] && ok || bad "G10: one WAIVED line over two ticks (got $(grep -c COMBINED_TYPECHECK_WAIVED "$U/mc.log" 2>/dev/null))"
[ -s "$CD/cand.t1/11" ] && ok || bad "G10: a waived head still joins the candidate set"
[ "$(gate 12 "$H12")" = hold ] && ok || bad "G10: another head, pending for seconds, still holds"
echo "$MAIN" > "$CD/main"; fakerun fpw "$MAIN" green "12 $H12 enter -"
[ "$(gate 12 "$H12")" = proceed ] && [ ! -e "$CD/pending/12_$H12" ] && ok || bad "G10: a found verdict removes the pending mark"
mkdir -p "$CD/pending"; : > "$CD/pending/99_old"; touch -d '10 days ago' "$CD/pending/99_old"
tickend
[ ! -e "$CD/pending/99_old" ] && ok || bad "G10: an old pending mark is pruned"

# E6 prune
ureset; mkdir -p "$CD/runs/old" "$CD/runs/new" "$CD/cand.old" "$CD/commented"; : > "$CD/commented/12_x_11"
touch -d '10 days ago' "$CD/runs/old" "$CD/cand.old" "$CD/commented/12_x_11"
tickend
[ ! -e "$CD/runs/old" ] && [ ! -e "$CD/cand.old" ] && [ ! -e "$CD/commented/12_x_11" ] && [ -d "$CD/runs/new" ] && ok || bad "E6: old state pruned, new kept ($(ls -R "$CD"))"
mkdir -p "$CD/runs/old"; touch -d '10 days ago' "$CD/runs/old"
KEEP=30 tickend
[ -d "$CD/runs/old" ] && ok || bad "E6: KEEP_DAYS from the knob"

# E7 a fetch that fails
ureset; touch "$U/fetchfail"
gate 11 "$H11" >/dev/null; tickend
[ "$(cat "$CD/main" 2>/dev/null)" = - ] && ok || bad "E7: main is - after a failed fetch"
grep -q "COMBINED_TYPECHECK set=.* result=could-not-run .* why=fetch" "$U/mc.log" && ok || bad "E7: a could-not-run line ($(cat "$U/mc.log"))"
TICK=t2 gate 11 "$H11" | grep -qx proceed && ok || bad "E7: the member proceeds next tick"

# E9 a busy git lock: no fetch, no run, main kept; a hold stays held
ureset; mkdir -p "$CD"; echo "$MAIN" > "$CD/main"; fakerun aa "$MAIN" held:1 "11 $H11 enter -" "12 $H12 hold 11"
gate 12 "$H12" >/dev/null; gate 13 "$H13" >/dev/null; touch "$U/lockbusy"; tickend
[ "$(cat "$CD/main" 2>/dev/null)" = "$MAIN" ] && ok || bad "E9: main kept on a busy lock (got $(cat "$CD/main" 2>/dev/null))"
[ "$(ls "$CD/runs")" = aa ] && ok || bad "E9: no run settled on a busy lock ($(ls "$CD/runs"))"
grep -q "COMBINED_TYPECHECK lock busy" "$U/mc.log" && ok || bad "E9: one lock-busy line ($(cat "$U/mc.log"))"
: > "$U/why.tsv"
[ "$(TICK=t2 gate 12 "$H12")" = hold ] && [ "$(whyk 12)" = combined-typecheck ] && ok || bad "E9: the hold stands the next tick (why $(cat "$U/why.tsv"))"
# E9b the wait bound still releases a head with no verdict while the lock stays busy
[ "$(TICK=t2 gate 13 "$H13")" = hold ] && ok || bad "E9b: a head with no verdict waits"
touch -d '21 minutes ago' "$CD/pending/13_$H13"; TICK=t2 tickend
[ "$(TICK=t3 gate 13 "$H13")" = proceed ] && grep -q "COMBINED_TYPECHECK_WAIVED on ${H13:0:8}" "$U/mc.log" && ok || bad "E9b: past the bound it proceeds ($(cat "$U/mc.log"))"

# E10 a failed fetch with a hold on the current main: main kept, the hold
# stays held; a head with no verdict settles could-not-run and proceeds
ureset; mkdir -p "$CD"; echo "$MAIN" > "$CD/main"; fakerun aa "$MAIN" held:1 "11 $H11 enter -" "12 $H12 hold 11"
gate 12 "$H12" >/dev/null; gate 13 "$H13" >/dev/null; touch "$U/fetchfail"; tickend
[ "$(cat "$CD/main" 2>/dev/null)" = "$MAIN" ] && ok || bad "E10: main kept on a failed fetch (got $(cat "$CD/main" 2>/dev/null))"
[ -e "$CD/fetchfail" ] && ok || bad "E10: the first failure writes the fetchfail mark"
: > "$U/why.tsv"
[ "$(TICK=t2 gate 12 "$H12")" = hold ] && [ "$(whyk 12)" = combined-typecheck ] && ok || bad "E10: the hold stands the next tick (why $(cat "$U/why.tsv"))"
[ "$(TICK=t2 gate 13 "$H13")" = proceed ] && ok || bad "E10: a head with no verdict proceeds (could-not-run)"
grep -q "COMBINED_TYPECHECK set=.* candidates=#13 .*result=could-not-run .* why=fetch" "$U/mc.log" && ok || bad "E10: the could-not-run run holds only #13 ($(cat "$U/mc.log"))"
# E11 the fetch has failed for longer than one run's timeout: the set settles
# on main "-" and the held PR proceeds (no hold outlives the bound)
touch -d '21 minutes ago' "$CD/fetchfail"; TICK=t2 tickend
[ "$(cat "$CD/main" 2>/dev/null)" = - ] && ok || bad "E11: main is - past the bound"
[ "$(TICK=t3 gate 12 "$H12")" = proceed ] && ok || bad "E11: the held PR proceeds past the bound"

# E8 the prefix and MAX_SET
ureset; printf '%s#10\tQUEUED\t0\t%s\t-\t-\t-\t-\n%s#11\tQUEUED\t0\t%s\t-\t-\t-\t-\n' "$SLUG" "$H14" "$SLUG" "$H11" > "$U/rows.tsv"
for n in 11 13 15 12; do v="H$n"; gate "$n" "${!v}" >/dev/null; done
printf '14\t%s\t1\n' "$H14" > "$CD/cand.t1/14"   # a hotfix row heads the order
ush "MC_COMBINED_TYPECHECK_MAX_SET=2; lane_knob() { [ \"\$2\" = MC_COMBINED_TYPECHECK ] && printf 1; [ \"\$2\" = MC_COMBINED_TYPECHECK_MAX_SET ] && printf 2; return 0; }; mc_cct_tick_end $SLUG"
grep -q "COMBINED_TYPECHECK_START set=.* candidates=#14,#12 prefix=#10,#11 deferred=2" "$U/mc.log" && ok || bad "E8: hotfix first, QUEUED is prefix, MAX_SET defers (got $(grep START "$U/mc.log"))"
waitdone

# K1 the fallbacks
K1=$(env -u MC_COMBINED_TYPECHECK -u MC_COMBINED_TYPECHECK_TIMEOUT_S -u MC_COMBINED_TYPECHECK_MAX_PROBES -u MC_COMBINED_TYPECHECK_MAX_SET \
  -u MC_COMBINED_TYPECHECK_ERR_LINES -u MC_COMBINED_TYPECHECK_KEEP_DAYS FRAG="$FRAG" bash -c '. "$FRAG"; lane_knob() { printf ""; }
  for k in "" _TIMEOUT_S _MAX_PROBES _MAX_SET _ERR_LINES _KEEP_DAYS; do
    case "$k" in "") f=0 ;; _TIMEOUT_S) f=1200 ;; _MAX_PROBES) f=12 ;; _MAX_SET) f=10 ;; _ERR_LINES) f=20 ;; _KEEP_DAYS) f=7 ;; esac
    printf "%s " "$(_mc_cct_knob "MC_COMBINED_TYPECHECK$k" "$f")"; done')
[ "$K1" = "0 1200 12 10 20 7 " ] && ok || bad "K1: fallbacks (got '$K1')"
for k in MC_COMBINED_TYPECHECK MC_COMBINED_TYPECHECK_TIMEOUT_S MC_COMBINED_TYPECHECK_MAX_PROBES MC_COMBINED_TYPECHECK_MAX_SET MC_COMBINED_TYPECHECK_ERR_LINES MC_COMBINED_TYPECHECK_KEEP_DAYS; do
  d=$(jq -r '.default' "$DIR/catalog/lanes.d/merge-conductor.knobs.d/$k.json" 2>/dev/null)
  case "$k" in MC_COMBINED_TYPECHECK) e=0 ;; *_TIMEOUT_S) e=1200 ;; *_MAX_PROBES) e=12 ;; *_MAX_SET) e=10 ;; *_ERR_LINES) e=20 ;; *_KEEP_DAYS) e=7 ;; esac
  [ "$d" = "$e" ] && ok || bad "K1: registry default of $k is $e (got '$d')"
done
grep -q "('lane.merge-conductor.project-3.mc_combined_typecheck','1'" "$DIR"/worker/jobs/schema.d/*-bh-10235-combined-typecheck-knobs.sql && ok || bad "K1: the project-3 seed row"
[ "$(jq -r '.cmd' "$DIR/catalog/combined-typecheck.d/project-3.json")" = "pnpm typecheck" ] && ok || bad "K1: the project-3 catalog file"

# ════════════════════════════════════════════════════════════════════════════
# Driven half (D1, D2): bin/merge-conductor.sh WHOLE (the scaffold of
# tests/conductor-queue-on-prequeue.bh-6924-test.sh), the real fragment, the
# real engine. GitHub is a stub; the origin is a bare repo on this box.
# ════════════════════════════════════════════════════════════════════════════
. "$DIR/tests/lib/gh-list-bridge.sh" || exit 1
. "$DIR/tests/lib/verdict-fixture.sh" || exit 1
vpf_export || exit 1
git config --global "url.$T/origin.git.insteadOf" "https://x-access-token@github.com/$SLUG.git"
git config --global "url.$T/origin.git.insteadOf" "https://github.com/$SLUG.git" --add
git init -q --bare "$T/origin.git"
git -C "$R" push -q "$T/origin.git" "$MAIN:refs/heads/main" "$H11:refs/pull/11/head" "$H12:refs/pull/12/head" \
  "$H13:refs/pull/13/head" "$H14:refs/pull/14/head" "$H15:refs/pull/15/head" || exit 1
export HARNESS="$T/h"
mkdir -p "$T/h/bin/lib" "$T/h/logs" "$T/h/state" "$T/h/flags" "$T/h/locks" "$T/h/builds" "$T/h/env" "$T/h/tmp" "$T/fakebin" "$T/repos" \
  "$T/h/catalog/combined-typecheck.d"
cat > "$T/h/bin/lib/ticket-ownership.sh" <<'EOF'
to_lane_hold() { return 1; }
to_lane_lead_fence() { TO_LEAD_CLEARED=0; return 1; }
to_lead_merge_hold() { return 1; }
EOF
cat > "$T/h/bin/lib/block-gate.sh" <<'EOF'
bg_enforce() { return 0; }
bg_scan_read() { return 0; }
bg_scan() { return 0; }
bg_why() { echo "BLOCK by fixture"; }
bg_reason() { echo "BLOCK by fixture"; }
bg_refuse() { return 0; }
EOF
: > "$T/h/bin/lib/pr-snapshot.sh"
scratch_install_closure bin/merge-conductor.sh "$T/h" >/dev/null || exit 1
scratch_install_closure bin/jobs-client.sh "$T/h" >/dev/null || exit 1
scratch_install_closure bin/prequeue-combined.sh "$T/h" >/dev/null || exit 1
# The driver globs merge-conductor.d/*.sh, so the closure walk of the driver
# does not reach the fragment: install it by name.
( cd "$DIR" && scratch_install_closure bin/merge-conductor.d/bh-10235-combined-typecheck.sh "$T/h" ) >/dev/null || { echo "FAIL: fragment install"; exit 1; }
scratch_rm "$T/h/bin/lib/gh-limit-logger.sh"
cp "$DIR/bin/fleet-conf.sh" "$T/h/bin/" || exit 1
cp "$DIR/tests/lib/rest-emit.sh" "$T/fakebin/restpr" && chmod +x "$T/fakebin/restpr" || exit 1
for s in agent-call beat deploy-request pre-arm-guards codegraph-ensure; do printf '#!/bin/bash\nexit 0\n' > "$T/h/bin/$s.sh"; chmod +x "$T/h/bin/$s.sh"; done
printf '#!/bin/bash\necho "[lane-alert] $*" >> "%s/h/logs/ALERTS.log"\n' "$T" > "$T/h/bin/lane-alert.sh"; chmod +x "$T/h/bin/lane-alert.sh"
printf 'demo %s - - 2 box-demo\n' "$SLUG" > "$T/h/fleet.conf"; export FLEET_CONF="$T/h/fleet.conf"
: > "$T/h/env/global.env"
printf '{"cmd":"bash tc.sh","runner":"local"}\n' > "$T/h/catalog/combined-typecheck.d/demo.json"
jq -n --argjson fa "$(date -u +%s)" '{fetched_at:$fa, values:{"lane.merge-conductor.demo.mc_combined_typecheck":"1"}, seeded:{}}' > "$T/h/state/settings-cache.json"
MGFY_YML=$(printf 'queue_rules:\n  - name: default\n    merge_method: squash\n' | base64 | tr -d '\n')
MCD="$T/h/state/merge-conductor"
UP="https://github.com/$SLUG/pull"

# The stub gh: the open PR list is $T/prs (one number per line).
cat > "$T/fakebin/gh" <<EOF
#!/bin/bash
MN=\$(cat "$T/main")
hd() { git -C "$T/origin.git" rev-parse "refs/pull/\$1/head"; }
case "\$*" in
  *"auth token"*) echo tok-fixture ;;
  *"api rate_limit"*) echo '{"resources":{"core":{"remaining":5000,"limit":5000,"reset":2000000000},"graphql":{"remaining":5000,"limit":5000,"reset":2000000000}}}' ;;
  *"api -i -X GET repos/$SLUG/commits/main"|*"api -i -X GET repos/$SLUG/commits/main "*) restpr --raw 200 "{\"sha\":\"\$MN\"}" ;;
  *"api -i -X GET repos/$SLUG/compare/"*) restpr --raw 200 '{"status":"ahead","ahead_by":1}' ;;
  *"api -i -X GET repos/$SLUG/rulesets"*) restpr --raw 200 '[]' ;;
  *"api -i -X GET repos/$SLUG/contents/.mergify.yml"*) restpr --raw 200 '{"content":"$MGFY_YML"}' ;;
  *"actions/runs?head_sha="*) restpr --raw 200 '{"workflow_runs":[{"id":1,"name":"CI","status":"completed","conclusion":"success","run_started_at":"2026-10-05T01:00:00Z"}]}' ;;
  *"check-runs?check_name="*) restpr --raw 200 '{"check_runs":[{"name":"Build + Unit tests","status":"completed","conclusion":"success","started_at":"2026-10-05T01:00:00Z"}]}' ;;
  *"api -i -X GET repos/"*"/commits/"*"/check-runs"*) restpr --raw 200 '{"total_count":1,"check_runs":[{"name":"Build + Unit tests","status":"completed","conclusion":"success","started_at":"2026-10-05T01:00:00Z"}]}' ;;
  *"/comments -f body=@mergifyio"*|*"/issues/"*"/labels"*) printf '%s\n' "\$*" >> "$T/c-enq.txt"; restpr --raw 201 '{"id":901}' ;;
  *"api -i -X POST repos/"*"/issues/"*"/comments"*|*"api -X POST repos/"*"/issues/"*"/comments"*)
    case "\$*" in *mergifyio*) printf '%s\n' "\$*" >> "$T/c-enq.txt" ;;
      *) b=\$(printf '%s' "\$*" | sed -n 's/.*body=@\([^ ]*\).*/\1/p'); { echo "=== \$*"; [ -r "\$b" ] && cat "\$b"; } >> "$T/c-posts.txt" ;; esac
    restpr --raw 201 '{"id":1}' ;;
  *"pr merge"*) printf '%s\n' "\$*" >> "$T/c-enq.txt"; exit 0 ;;
  *"/pulls/"*"/merge"|*"/pulls/"*"/merge "*) printf '%s\n' "\$*" >> "$T/c-enq.txt"; restpr --raw 200 '{"merged":true}' ;;
  *"api -i -X GET repos/"*"/issues/"*"/comments"*) restpr --raw 200 '[]' ;;
  *"api -i -X GET repos/"*"/pulls -f state="*) restpr --raw 200 '[]' ;;
  *"api -i -X GET repos/$SLUG/pulls/"*"v3.diff"*) restpr --diff ;;
  *"api -i -X GET repos/"*"/pulls/"*"/files"*) restpr --raw 200 '[]' ;;
  *"api -i -X GET repos/$SLUG/pulls/"*)
    n=\$(printf '%s' "\$*" | sed -n 's|.*repos/$SLUG/pulls/\([0-9]*\).*|\1|p')
    restpr OPEN "\$(hd "\$n")" "ticket/bh-\$n" main "" MERGEABLE CLEAN operator "" "Closes #\$n" ;;
  *"api repos/$SLUG -q .id"*) echo 1 ;;
  *"pr list -R $SLUG --state open"*)
    sep=""; printf '['
    while read -r n; do [ -n "\$n" ] || continue
      printf '%s{"number":%s,"url":"$UP/%s","headRefOid":"%s","headRefName":"ticket/bh-%s","baseRefName":"main","isDraft":false,"mergeStateStatus":"CLEAN","mergeable":"MERGEABLE","state":"OPEN","isInMergeQueue":false,"labels":[]}' "\$sep" "\$n" "\$n" "\$(hd "\$n")" "\$n"; sep=,
    done < "$T/prs"; printf ']\n' ;;
  *"pr list"*"--state closed"*) : ;;
esac
exit 0
EOF
chmod +x "$T/fakebin/gh"
cat > "$T/fakebin/curl" <<'EOF'
#!/bin/bash
URL="${!#}"; M=GET
while [ $# -gt 0 ]; do case "$1" in -X) M="$2"; shift 2 ;; *) shift ;; esac; done
case "$M $URL" in
  "PUT "*) printf '{"ok":true}\n200\n' ;;
  "GET "*/api/verdicts\?*) printf '{"standing":null}\n200\n' ;;
  *) printf '{"error":"not found"}\n404\n' ;;
esac
EOF
chmod +x "$T/fakebin/curl"
MCLOG="$T/h/logs/merge-conductor.log"
DCD="$MCD/combined/example-org_demo-os"
dreset() {
  rm -f "$T/tick.err"; : > "$T/c-enq.txt"; : > "$T/c-posts.txt"
  scratch_rm "$MCD"; scratch_rm "$T/h/tmp/conductor"; rm -f "$T/h/logs/"*.log; mkdir -p "$MCD"; : > "$MCD/pr-state.tsv"
  echo "$MAIN" > "$T/main"; printf '%s\n' "$@" > "$T/prs"
  rm -rf "$T/h/builds/"*; local n
  for n in "$@"; do
    local rec="$T/h/builds/pool-demo-BH-$n-20261005000$((n % 10))"; mkdir -p "$rec"
    echo "PR_CREATED $UP/$n" > "$rec/RESULT"; printf 'findings\nTIER: 2\nVERDICT: APPROVE\n' > "$rec/review.md"
    git -C "$T/origin.git" rev-parse "refs/pull/$n/head" > "$rec/reviewed-sha"; : > "$rec/pipeline.log"
  done
  touch "$T/h/flags/merge-conductor-actions" "$T/h/flags/merge-conductor-merge"
}
dtick() {
  ( cd "$T" && env PATH="$T/fakebin:$PATH" HARNESS="$T/h" HARNESS_SECRET=x JOBS_URL=http://worker.test GH_TOKEN=pat-fixture \
    MC_REPOS="$T/repos" MC_MERGE_BUDGET=5 MC_ENQUEUE_SETTLE=0 MC_MERGE_SETTLE=0 MC_MERGIFY_SETTLE=0 MC_MERGIFY_WAIT_S=0 MC_QUEUE_TTL=0 \
    MC_MAIN_RED_DETECT=0 MC_DETACHED_REBASE=0 PR_DEP_GATE_TICKET=0 MC_PREQUEUE_GATE=0 MC_PREQUEUE_FALLBACK=0 "$@" \
    bash "$T/h/bin/merge-conductor.sh" >/dev/null 2>"$T/tick.err" ) || { echo "tick rc=$? stderr:"; tail -5 "$T/tick.err"; }
}
dwait() { local i r open; for i in $(seq 1 120); do open=0
  for r in "$DCD"/runs/*/; do [ -e "$r/started" ] && [ ! -e "$r/done" ] && open=1; done
  [ "$open" = 0 ] && return 0; sleep 0.5; done; return 1; }
enq() { grep -c "issues/$1/comments\|issues/$1/labels\|pulls/$1/merge\|pr merge $UP/$1" "$T/c-enq.txt" 2>/dev/null || true; }
dwhy() { awk -F'\t' '{print $3}' "$MCD/ready-why/"*"$1"* 2>/dev/null | tail -1; }
cctlog() { grep 'COMBINED_TYPECHECK' "$MCLOG" 2>/dev/null; }

# D1 the #1712 + #1706 shape, driven whole.
dreset 11 12; dtick
[ "$(enq 11)" = 0 ] && [ "$(enq 12)" = 0 ] && ok || bad "D1 tick 1: nothing enqueued before a run finishes (enq $(cat "$T/c-enq.txt"); err $(tail -3 "$T/tick.err"))"
[ "$(dwhy 11)" = combined-typecheck-pending ] && [ "$(dwhy 12)" = combined-typecheck-pending ] && ok || bad "D1 tick 1: both held pending (why 11 '$(dwhy 11)' 12 '$(dwhy 12)'; log $(cctlog))"
[ "$(grep -c 'COMBINED_TYPECHECK_START' "$MCLOG" 2>/dev/null)" = 1 ] && ok || bad "D1 tick 1: one run started (log $(cctlog))"
dwait && ok || bad "D1: the run finished ($(cat "$DCD"/runs/*/engine.log 2>/dev/null))"
dtick
[ "$(enq 11)" -ge 1 ] && ok || bad "D1 tick 2: #11 enqueued (enq $(cat "$T/c-enq.txt"); why '$(dwhy 11)'; log $(cctlog); err $(tail -3 "$T/tick.err"))"
[ "$(enq 12)" = 0 ] && [ "$(dwhy 12)" = combined-typecheck ] && ok || bad "D1 tick 2: #12 held (enq $(cat "$T/c-enq.txt"); why '$(dwhy 12)')"
[ "$(grep -c '^=== .*issues/12/comments' "$T/c-posts.txt")" = 1 ] && grep -q 'It collides with #11.' "$T/c-posts.txt" \
  && grep -q "error TS2307: Cannot find module '@/checkout/checkout-manager'" "$T/c-posts.txt" && ok || bad "D1 tick 2: one comment on #12 naming #11 and the error ($(cat "$T/c-posts.txt"))"
grep -q "$SLUG COMBINED_TYPECHECK set=.* candidates=#11,#12 prefix=- result=held:1 runs=[0-9]* secs=[0-9]* held=#12(collides #11)" "$MCLOG" && ok || bad "D1: the queue-log line ($(cctlog))"
dtick
[ "$(grep -c '^=== .*issues/12/comments' "$T/c-posts.txt")" = 1 ] && ok || bad "D1 tick 3: no second comment"

# D2 three compatible PRs, driven whole.
dreset 13 14 15; dtick; dwait || bad "D2: the run finished"; dtick
[ "$(enq 13)" -ge 1 ] && [ "$(enq 14)" -ge 1 ] && [ "$(enq 15)" -ge 1 ] && ok || bad "D2: all three enqueued on tick 2 (enq $(cat "$T/c-enq.txt"); log $(cctlog))"
case "$(cat "$DCD"/runs/*/summary 2>/dev/null)" in "result=green runs=1 "*"set=#13,#14,#15 "*) ok ;; *) bad "D2: one green check (got $(cat "$DCD"/runs/*/summary 2>/dev/null))" ;; esac
[ -s "$T/c-posts.txt" ] && bad "D2: no hold comment" || ok

echo "combined-typecheck.bh-10235: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
