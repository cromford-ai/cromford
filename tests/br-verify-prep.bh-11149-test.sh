#!/bin/bash
# tests/br-verify-prep.bh-11149-test.sh — BH-11149: a fix round's verify runs
# the repo's CI typecheck script on a prepared round tree, and a failed round
# records its verify reason and tells the PR once.
#
# THE INCIDENT (2026-11-30, project-6). Ten PRs reached the review fix cap
# with every round `agent rc=0, verify rc=1 — no verified commit`. The verify
# ran plain `npm run typecheck` (tsc out of heap; CI runs `typecheck:ci`) on a
# `git worktree add` tree with no node_modules and no generated Prisma client.
# Nothing on the record or the PR said why.
#
#   V1  (the REPRO) the REAL driver's typecheck step, cut from
#       bin/blocked-resolver.sh, on a tree with `typecheck` and `typecheck:ci`:
#       npm runs `typecheck:ci`, never plain `typecheck`
#   V2  only `typecheck` -> `run typecheck`. V3 none -> no-typecheck-script,
#       no npm call. V3b a bad knob word -> the default and one say line.
#       V3c the knob names `typecheck` only -> `run typecheck`
#   V4  prepare: root + workspace node_modules linked from the repo checkout;
#       a tree with its own node_modules is left alone; BR_VERIFY_PREPARE=0
#       links nothing
#   V5  the root postinstall runs once, before the typecheck, under the same
#       verify budget (no raise); postinstall rc 1 is evidence, not a red step.
#       V5b a Prisma generator with no output is not run into a linked node_modules
#   V6  brlad_vb_build (the main baseline) runs the prepare and `typecheck:ci`
#   V7  brvp_fail_reason: the reason table, near misses included. V7b a
#       verify rc 0 never reads the markers (the no-commit tail instead)
#   V8  brvp_round_failed: the attempt detail carries ` · verify: <why>`,
#       fixrounds +1, verify_fail set, one PR comment with the reason
#       V8b verify rc 0: no unit marker is blamed
#   V9  BR_FIX_HERE=1: the record is written, no comment
#   V10 the REAL driver's failed-round line goes through brvp_round_failed
#   Z   no vendor call (gh, curl, agent)
# Run: HARNESS_TEST_SANDBOX=1 bash tests/br-verify-prep.bh-11149-test.sh
set -uo pipefail
. "$(dirname "$0")/lib/scratch.sh" || exit 1
DIR=$(cd "$(dirname "$0")/.." && pwd)
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); }
bad() { FAIL=$((FAIL+1)); echo "FAIL: br-verify-prep.bh-11149: $1"; }
command -v jq >/dev/null || { echo "FAIL: jq missing"; exit 1; }
. "$DIR/tests/lib/br-9437.sh" || exit 1
export GIT_CONFIG_NOSYSTEM=1
DRIVER="$DIR/bin/blocked-resolver.sh"
FRAG="$DIR/bin/blocked-resolver.d/bh-11149-verify-prep.sh"
CTFRAG="$DIR/bin/blocked-resolver.d/bh-11149-cap-terminal.sh"
[ -r "$FRAG" ] && ok || bad "V0 $FRAG is missing"
[ -r "$CTFRAG" ] && ok || bad "V0 $CTFRAG is missing"
for k in BR_VERIFY_TYPECHECK_SCRIPTS BR_VERIFY_PREPARE; do
  [ -r "$DIR/catalog/lanes.d/blocked-resolver.knobs.d/$k.json" ] && ok || bad "V0 the knob row $k is missing"
done

bl9_extract "$DIR" "$T" br_record br_load br_save br_file br_set_field br_num br_json_edit br_fix_cap \
  br_slug_of_url br_pr_comment || exit 1
bl9_tripwire "$T" || exit 1

# npm: logs "<cwd> <args>"; `run postinstall` exits with $T/pi-rc (default 0).
cat > "$T/fakebin/npm" <<EOF
#!/bin/bash
printf '%s %s\n' "\$PWD" "\$*" >> "$T/npm.log"
case "\$*" in
  "run postinstall") echo "prisma generate fixture"; exit "\$(cat "$T/pi-rc" 2>/dev/null || echo 0)" ;;
esac
exit 0
EOF
# timeout: logs its arguments, then runs the command (the budget is the claim).
cat > "$T/fakebin/timeout" <<EOF
#!/bin/bash
printf 'timeout %s\n' "\$*" >> "$T/timeout.log"
[ "\${1:-}" = -k ] && shift 2
shift
exec "\$@"
EOF
chmod +x "$T/fakebin/npm" "$T/fakebin/timeout"

# The repo checkout: root scripts typecheck, typecheck:ci, postinstall; one
# workspace with its own nested node_modules (npm nests on a version conflict).
R="$T/repos/tproj"
mkdir -p "$R/packages/a"
git init -q -b main "$R"
printf '{"name":"t","workspaces":["packages/*"],"scripts":{"typecheck":"tsc --noEmit","typecheck:ci":"tsc --noEmit -p tsconfig.ci.json","postinstall":"prisma generate"}}\n' > "$R/package.json"
printf '{"name":"a"}\n' > "$R/packages/a/package.json"
git -C "$R" add -A
git -C "$R" -c user.name=fixture -c user.email=fixture@example.com commit -qm init
mkdir -p "$R/node_modules/.bin" "$R/packages/a/node_modules/ajv"
MSHA=$(git -C "$R" rev-parse HEAD)
WTN=0
# newwt — a fresh round tree in $W (in this shell: the counter must move).
newwt() { WTN=$((WTN+1)); W="$T/wt$WTN"; git -C "$R" worktree add -q --detach "$W" "$MSHA" >/dev/null 2>&1 || bad "setup: worktree add $W"; }

# The typecheck step, cut from the REAL driver (echo "== typecheck ==" up to the unit header).
awk '/^    echo "== typecheck =="$/{f=1} f&&/^    echo "== unit =="$/{exit} f' "$DRIVER" > "$T/block.sh"
grep -q 'TYPECHECK_EXIT' "$T/block.sh" && ok || bad "V1 the typecheck step was not found in the driver"

# run_block <wt> [env...] — the cut step, with the fragment loaded as the driver loads it.
run_block() {
  local wt="$1"; shift
  ( export PATH="$T/fakebin:$PATH" "$@"
    LOG="$T/say.txt"; REPOS="$T/repos"; p=tproj; vkg=60; vleft=""
    say() { printf '%s\n' "$*" >> "$LOG"; }
    brvb_left() { echo 777; }
    brvb_spent() { return 1; }
    for f in "$DIR"/bin/blocked-resolver.d/bh-11149-*.sh; do [ -r "$f" ] && . "$f"; done
    . "$T/block.sh"
  ) > "$T/v.out" 2>&1
}
CLR() { : > "$T/npm.log"; : > "$T/timeout.log"; : > "$T/say.txt"; rm -f "$T/pi-rc"; }

# ── V1: the REPRO — CI's typecheck script, not plain typecheck ─────────────
CLR; newwt; run_block "$W"
grep -qxF "$W run typecheck:ci" "$T/npm.log" && ok || bad "V1 the verify must run \`npm run typecheck:ci\` (CI's script); npm ran: $(cat "$T/npm.log")"
grep -qxF "$W run typecheck" "$T/npm.log" && bad "V1 plain \`npm run typecheck\` must not run when typecheck:ci exists (it runs out of heap in project-6)" || ok
grep -qx 'TYPECHECK_EXIT: 0' "$T/v.out" && ok || bad "V1 TYPECHECK_EXIT: 0, got: $(grep EXIT "$T/v.out")"

# ── V4/V5 on the V1 run: prepare + postinstall + budget ─────────────────────
[ -L "$W/node_modules" ] && [ "$(readlink "$W/node_modules")" = "$R/node_modules" ] && ok || bad "V4 the root node_modules is linked from the repo checkout"
[ -L "$W/packages/a/node_modules" ] && [ "$(readlink "$W/packages/a/node_modules")" = "$R/packages/a/node_modules" ] && ok \
  || bad "V4 the workspace's nested node_modules is linked too"
[ "$(grep -c ' run postinstall$' "$T/npm.log")" = 1 ] && ok || bad "V5 one postinstall run, got: $(cat "$T/npm.log")"
[ "$(grep -n ' run postinstall$' "$T/npm.log" | cut -d: -f1)" = 1 ] && [ "$(grep -n ' run typecheck:ci$' "$T/npm.log" | cut -d: -f1)" = 2 ] && ok \
  || bad "V5 the postinstall runs before the typecheck: $(cat "$T/npm.log")"
grep -q 'PREPARE_POSTINSTALL_EXIT: 0' "$T/v.out" && ok || bad "V5 PREPARE_POSTINSTALL_EXIT: 0 in the verify output"
[ "$(grep -c -- '^timeout -k 60 777 npm run ' "$T/timeout.log")" = 2 ] && ok \
  || bad "V5 both commands run under the verify budget brvb_left gives (777 s, no raise): $(cat "$T/timeout.log")"
grep -q '^PREPARE| prisma generate fixture' "$T/v.out" && ok || bad "V5 the postinstall output is kept, prefixed PREPARE|: $(cat "$T/v.out")"
CLR; newwt; echo 1 > "$T/pi-rc"; run_block "$W"
grep -qx 'PREPARE_POSTINSTALL_EXIT: 1' "$T/v.out" && grep -qx 'TYPECHECK_EXIT: 0' "$T/v.out" && ok \
  || bad "V5 a failed postinstall is evidence only, the typecheck decides: $(grep EXIT "$T/v.out")"

# ── V5b: a Prisma generator with no output would write into the SHARED
#    node_modules through the link — the postinstall is skipped; with an
#    output outside node_modules it runs.
CLR; newwt; printf 'generator client {\n  provider = "prisma-client-js"\n}\n' > "$W/schema.prisma"; git -C "$W" add schema.prisma; run_block "$W"
grep -q ' run postinstall$' "$T/npm.log" && bad "V5b a generator with no output: no postinstall into the shared node_modules: $(cat "$T/npm.log")" || ok
grep -q '^PREPARE: postinstall skipped: schema.prisma' "$T/v.out" && grep -qxF "$W run typecheck:ci" "$T/npm.log" && ok \
  || bad "V5b one PREPARE skip line, the typecheck still runs: $(cat "$T/v.out")"
CLR; newwt; printf 'generator client {\n  provider = "prisma-client-js"\n  output   = "../src/__generated__/client"\n}\n' > "$W/schema.prisma"; git -C "$W" add schema.prisma; run_block "$W"
[ "$(grep -c ' run postinstall$' "$T/npm.log")" = 1 ] && ok || bad "V5b an output outside node_modules: the postinstall runs: $(cat "$T/npm.log")"

# ── V2/V3: the script choice ────────────────────────────────────────────────
mkdir -p "$T/only-tc" "$T/none" "$T/str"
printf '{"scripts":{"typecheck":"tsc"}}\n' > "$T/only-tc/package.json"
printf '{"scripts":{"build":"next build"}}\n' > "$T/none/package.json"
printf '{"scripts":{"lint":"echo typecheck:ci","typecheck":"tsc"}}\n' > "$T/str/package.json"
CLR; run_block "$T/only-tc" BR_VERIFY_PREPARE=0
grep -qxF "$T/only-tc run typecheck" "$T/npm.log" && ok || bad "V2 only \`typecheck\` -> run typecheck: $(cat "$T/npm.log")"
CLR; run_block "$T/str" BR_VERIFY_PREPARE=0
grep -qxF "$T/str run typecheck" "$T/npm.log" && ok || bad "V2 a typecheck:ci string inside another script is not a script key: $(cat "$T/npm.log")"
CLR; run_block "$T/none" BR_VERIFY_PREPARE=0
grep -qx 'TYPECHECK_EXIT: no-typecheck-script' "$T/v.out" && ok || bad "V3 no script -> TYPECHECK_EXIT: no-typecheck-script: $(cat "$T/v.out")"
[ ! -s "$T/npm.log" ] && ok || bad "V3 no npm call: $(cat "$T/npm.log")"
CLR; newwt; run_block "$W" 'BR_VERIFY_TYPECHECK_SCRIPTS=bad;rm typecheck'
grep -qxF "$W run typecheck:ci" "$T/npm.log" && ok || bad "V3b a bad knob word -> the default list: $(cat "$T/npm.log")"
[ "$(grep -c 'BR_VERIFY_TYPECHECK_SCRIPTS' "$T/say.txt")" = 1 ] && ok || bad "V3b one say line names the knob: $(cat "$T/say.txt")"
CLR; newwt; run_block "$W" BR_VERIFY_TYPECHECK_SCRIPTS=typecheck
grep -qxF "$W run typecheck" "$T/npm.log" && ok || bad "V3c the knob row picks the script: $(cat "$T/npm.log")"

# ── V4: a tree with its own node_modules, and the knob off ──────────────────
CLR; newwt; mkdir -p "$W/node_modules"; run_block "$W"
[ -d "$W/node_modules" ] && [ ! -L "$W/node_modules" ] && [ ! -e "$W/packages/a/node_modules" ] && ok \
  || bad "V4 a tree with its own node_modules is left alone"
CLR; newwt; run_block "$W" BR_VERIFY_PREPARE=0
[ ! -e "$W/node_modules" ] && ok || bad "V4 BR_VERIFY_PREPARE=0 links nothing"
grep -q ' run postinstall$' "$T/npm.log" && bad "V4 BR_VERIFY_PREPARE=0 runs no postinstall" || ok

# ── V6: the main baseline runs the same prepare and script ──────────────────
CLR; newwt; run_block "$W"; CLR
mkdir -p "$T/tmp"
( export PATH="$T/fakebin:$PATH" TMPDIR="$T/tmp"
  LOG="$T/say.txt"; REPOS="$T/repos"; ST="$T/st"
  say() { printf '%s\n' "$*" >> "$LOG"; }
  for f in "$DIR"/bin/blocked-resolver.d/bh-9437-red-sig.sh "$DIR"/bin/blocked-resolver.d/bh-9437-verify-baseline.sh \
           "$DIR"/bin/blocked-resolver.d/bh-11149-*.sh; do [ -r "$f" ] && . "$f"; done
  brlad_vb_build "$W" "$MSHA" "$T/base.txt" ) > "$T/v6.out" 2>&1
grep -qE '/br-vbase\.[^ ]*/main run typecheck:ci$' "$T/npm.log" && ok || bad "V6 the main baseline runs typecheck:ci: $(cat "$T/npm.log")"
grep -qE '/br-vbase\.[^ ]*/main run typecheck$' "$T/npm.log" && bad "V6 the main baseline must not run plain typecheck" || ok
grep -qE '/br-vbase\.[^ ]*/main run postinstall$' "$T/npm.log" && ok || bad "V6 the main baseline runs the prepare (postinstall): $(cat "$T/npm.log")"
grep -qx 'TYPECHECK_EXIT: 0' "$T/base.txt" 2>/dev/null && ok || bad "V6 the baseline file has TYPECHECK_EXIT: 0: $(cat "$T/base.txt" "$T/v6.out" 2>/dev/null)"

# ── V7: the reason table ────────────────────────────────────────────────────
reason() { ( say() { :; }; [ -r "$FRAG" ] && . "$FRAG"; printf '%b' "$1" > "$T/r.out"; brvp_fail_reason "$T/r.out" "${2:-0}" ) 2>/dev/null; }
r=$(reason '== typecheck ==\n<--- Last few GCs --->\nFATAL ERROR: Reached heap limit Allocation failed - JavaScript heap out of memory\nTYPECHECK_EXIT: 134\n== unit ==\nUNIT_EXIT: 0\n')
case "$r" in "typecheck rc 134: FATAL ERROR: Reached heap limit"*) ok ;; *) bad "V7 heap: got '$r'" ;; esac
r=$(reason '== typecheck ==\nTYPECHECK_EXIT: 0\n== unit ==\n FAIL  tests/x.test.ts > adds\nUNIT_EXIT: 1\nBASELINE: could-not-run (x)\n')
case "$r" in "unit rc 1: FAIL  tests/x.test.ts > adds") ok ;; *) bad "V7 unit: got '$r'" ;; esac
r=$(reason '== typecheck ==\nTYPECHECK_EXIT: 10\n')
case "$r" in "typecheck rc 10"*) ok ;; *) bad "V7 rc is read whole (10, not 1): got '$r'" ;; esac
r=$(reason '== typecheck ==\nTYPECHECK_EXIT: 0\n== unit ==\nUNIT_EXIT: no-test-script\n== scratch-closure ==\nCLOSURE_LINT_EXIT: could-not-run\n== ci-local ==\nCI_LOCAL_EXIT: skipped (not on this box)\n')
[ "$r" = "no new commit on the head" ] && ok || bad "V7 near misses are never a reason: got '$r'"
r=$(reason '== ci-local ==\nCI-LOCAL lint: bad\nCI_LOCAL_EXIT: 1\n')
case "$r" in "ci-local rc 1"*) ok ;; *) bad "V7 ci-local: got '$r'" ;; esac
r=$(reason 'TYPECHECK_EXIT: 0\nREQUIRED_COULD_NOT_RUN: fast-lints\n')
case "$r" in *"could not run"*fast-lints*) ok ;; *) bad "V7 required could-not-run: got '$r'" ;; esac
r=$(reason 'TYPECHECK_EXIT: 0\nAUTHOR_MISMATCH: abc1234 someone@example.com;\n')
case "$r" in "author mismatch"*abc1234*) ok ;; *) bad "V7 author mismatch: got '$r'" ;; esac
r=$(reason 'TYPECHECK_EXIT: 0\nAUTHOR_CHECK: could-not-run\n')
case "$r" in *"author check could not run"*) ok ;; *) bad "V7 author check: got '$r'" ;; esac
r=$(reason 'TYPECHECK_EXIT: 0\nUNRESOLVED_PATHS: a.ts b.ts \n')
case "$r" in "unresolved merge paths: a.ts b.ts"*) ok ;; *) bad "V7 unresolved paths: got '$r'" ;; esac
r=$(reason 'TYPECHECK_EXIT: 1\n' 124)
[ "$r" = "agent timed out (rc 124)" ] && ok || bad "V7 agent 124 comes first: got '$r'"
r=$(reason 'TYPECHECK_EXIT: 1\n' 2)
[ "$r" = "agent rc 2" ] && ok || bad "V7 agent rc 2: got '$r'"
r=$(reason '== typecheck ==\nPREPARE| npm ERR! prisma error fixture\nsrc/a.ts(1,2): error TS2304: Cannot find name x\nTYPECHECK_EXIT: 2\n')
[ "$r" = "typecheck rc 2: src/a.ts(1,2): error TS2304: Cannot find name x" ] && ok || bad "V7 a PREPARE line is never the reason line: got '$r'"
r=$(reason '== unit ==\n\033[31mFAIL\033[0m a.test.ts\nUNIT_EXIT: 1\n')
[ "$r" = "unit rc 1: FAIL a.test.ts" ] && ok || bad "V7 ANSI codes are stripped: got '$r'"
LONG=$(printf 'error %0.s' {1..60})
r=$(reason "== unit ==\n$LONG\nUNIT_EXIT: 1\n")
# "unit rc 1: " is 11 chars, then at most 160 of the line.
[ "${#r}" -le 171 ] && [ "${#r}" -ge 100 ] && ok || bad "V7 the reason line is cut to 160 chars: ${#r}"

# V7b: a verify rc of 0 (brlad_vb_rescore cleared a red main shares) is never
#      read as a verify failure, whatever markers the output holds.
reason0() { ( say() { :; }; [ -r "$FRAG" ] && . "$FRAG"; printf '%b' "$1" > "$T/r.out"; brvp_fail_reason "$T/r.out" 0 0 "$2" ) 2>/dev/null; }
r=$(reason0 '== unit ==\n FAIL  tests/pg.test.ts\nUNIT_EXIT: 1\n' 'agent rc=0, verify rc=0 — no verified commit')
[ "$r" = "the verify passed; no new commit on the head" ] && ok || bad "V7b vrc 0 with UNIT_EXIT: 1 in the output: got '$r'"
r=$(reason0 'UNIT_EXIT: 1\n' 'agent rc=0, verify rc=0 — no verified commit · tree unchanged (2 empty commit(s)), not pushed')
[ "$r" = "the verify passed; own commits changed no file: tree unchanged (2 empty commit(s))" ] && ok || bad "V7b vrc 0, the no-change tail: got '$r'"
r=$(reason0 'UNIT_EXIT: 1\n' 'agent rc=0, verify rc=0 — no verified commit · fix-round-conflict failed lines=3')
[ "$r" = "the verify passed; no new commit on the head (fix-round-conflict failed lines=3)" ] && ok || bad "V7b vrc 0, the conflict tail: got '$r'"
r=$( ( say() { :; }; . "$FRAG"; printf 'UNIT_EXIT: 1\n' > "$T/r.out"; brvp_fail_reason "$T/r.out" 0 1 "x" ) 2>/dev/null)
[ "$r" = "unit rc 1" ] && ok || bad "V7b vrc 1 still reads the markers: got '$r'"

# ── V8/V9: the failed-round record and the PR comment ──────────────────────
URL=https://github.com/o/r/pull/9
HEAD=$(printf 'c%.0s' {1..40})
RECF="$T/st/tproj/tproj-TP-9.json"
cat > "$T/drv.sh" <<EOF
set -u
PATH="$T/fakebin:\$PATH"
H="$T/h"; ST="$T/st"; LOG="$T/say.txt"; OBSERVE="\${OBSERVE:-0}"
STAMP() { echo 2026-11-30T12:00:00Z; }
say() { printf '%s\n' "\$*" >> "\$LOG"; }
mc_slug_of_url() { printf '%s' "\${1#https://github.com/}" | sed 's#/pull/.*##'; }
mc_num_of_url() { grep -oE '[0-9]+\$' <<<"\$1"; }
gh_rest_comment() { printf '%s %s\n' "\$1" "\$2" >> "$T/gh.txt"; cat "\$3" >> "$T/bodies.txt"; return 0; }
job_ledger_put() { return 0; }
. "$DIR/bin/lib/comment-mark.sh"
. "$T/fns.sh"
for f in "$DIR"/bin/blocked-resolver.d/bh-11149-*.sh "$DIR"/bin/blocked-resolver.d/bh-11152-fix-family.sh; do [ -r "\$f" ] && . "\$f"; done
EOF
RESET() { scratch_rm "$T/st" 2>/dev/null; mkdir -p "$T/st/tproj"; : > "$T/gh.txt"; : > "$T/bodies.txt"; : > "$T/say.txt"
  jq -nc --arg u "$URL" --arg h "$HEAD" '{project:"tproj",rkey:"tproj-TP-9",fixrounds:1,review_fix_heads:[$h],attempts:[
    {at:"2026-11-30T10:00:00Z",action:"fix-round",reason:"review-changes-requested",detail:"pushed aaaa111",url:$u}]}' > "$RECF"; }
printf '== typecheck ==\nFATAL ERROR: Reached heap limit Allocation failed - JavaScript heap out of memory\nTYPECHECK_EXIT: 134\n== unit ==\nUNIT_EXIT: 0\n' > "$T/v8.out"
RESET
( . "$T/drv.sh"; brvp_round_failed tproj tproj-TP-9 review-changes-requested "$URL" "$HEAD" 0 1 "$T/v8.out" \
    "agent rc=0, verify rc=1 — no verified commit" ); RC=$?
[ "$RC" = 0 ] && ok || bad "V8 rc 0 (the record was written), got $RC"
[ "$(jq -r '.attempts[-1].action' "$RECF")" = fix-round ] && ok || bad "V8 the last attempt is a fix-round row"
case "$(jq -r '.attempts[-1].detail' "$RECF")" in "agent rc=0, verify rc=1 — no verified commit · verify: typecheck rc 134: FATAL ERROR"*) ok ;;
  *) bad "V8 the detail carries the verify reason: $(jq -r '.attempts[-1].detail' "$RECF")" ;; esac
[ "$(jq -r '.fixrounds' "$RECF")" = 2 ] && ok || bad "V8 fixrounds moves by exactly 1: $(jq -r '.fixrounds' "$RECF")"
case "$(jq -r '.verify_fail // ""' "$RECF")" in "typecheck rc 134: FATAL ERROR"*) ok ;; *) bad "V8 verify_fail is set: $(jq -c . "$RECF")" ;; esac
[ "$(grep -c . "$T/gh.txt")" = 1 ] && ok || bad "V8 one PR comment, got $(grep -c . "$T/gh.txt")"
grep -q '<!-- harness-br-path: round-failed cccccccccccc-r2 -->' "$T/bodies.txt" && ok || bad "V8 the comment carries its marker line: $(cat "$T/bodies.txt")"
grep -q 'typecheck rc 134: FATAL ERROR' "$T/bodies.txt" && grep -q 'push a commit to this branch' "$T/bodies.txt" && ok \
  || bad "V8 the comment names the reason and what re-opens the round: $(cat "$T/bodies.txt")"
# V8c (BH-11152, re-review of 06ef7fee7e46): 2 conflict rounds, then a failed review
#      round on this path. The comment gives the review family's count, not the total.
RESET
jq -c '.fixrounds = 2 | .fixrounds_review = 0 | .review_fix_heads = []' "$RECF" > "$T/r8c.json" && cp "$T/r8c.json" "$RECF"
( . "$T/drv.sh"; brvp_round_failed tproj tproj-TP-9 review-changes-requested "$URL" "$HEAD" 0 1 "$T/v8.out" "agent rc=0, verify rc=1 — no verified commit" )
[ "$(jq -r '"\(.fixrounds)/\(.fixrounds_review)"' "$RECF")" = 3/1 ] && ok || bad "V8c the record: total 3, review 1, got $(jq -r '"\(.fixrounds)/\(.fixrounds_review)"' "$RECF")"
grep -q '<!-- harness-br-path: round-failed cccccccccccc-r1 -->' "$T/bodies.txt" && grep -q 'Fix round 1 of ' "$T/bodies.txt" && ! grep -q 'Fix round 3 of ' "$T/bodies.txt" && ok \
  || bad "V8c conflict rounds do not count in the review round comment: $(cat "$T/bodies.txt")"
# V9: on the owning box the hub posts it (br_fix_adopt), the box does not.
RESET
( . "$T/drv.sh"; BR_FIX_HERE=1 brvp_round_failed tproj tproj-TP-9 review-changes-requested "$URL" "$HEAD" 0 1 "$T/v8.out" "agent rc=0, verify rc=1 — no verified commit" )
case "$(jq -r '.attempts[-1].detail' "$RECF")" in *" · verify: typecheck rc 134"*) ok ;; *) bad "V9 the box writes the reason into the record" ;; esac
[ ! -s "$T/gh.txt" ] && ok || bad "V9 BR_FIX_HERE=1 posts no comment: $(cat "$T/gh.txt")"

# V8b: verify rc 0 (red on main too), no commit: the record and the comment
#      never say the verify failed on a unit marker main shares.
printf '== unit ==\n FAIL  tests/pg.test.ts\nUNIT_EXIT: 1\n' > "$T/v8b.out"
RESET
( . "$T/drv.sh"; brvp_round_failed tproj tproj-TP-9 review-changes-requested "$URL" "$HEAD" 0 0 "$T/v8b.out" "agent rc=0, verify rc=0 — no verified commit" )
[ "$(jq -r '.verify_fail // ""' "$RECF")" = "the verify passed; no new commit on the head" ] && ok || bad "V8b verify_fail on a passed verify: $(jq -r '.verify_fail // ""' "$RECF")"
grep -q 'unit rc 1' "$T/bodies.txt" && bad "V8b the comment must not blame the unit suite: $(cat "$T/bodies.txt")" || ok

# ── V10: the REAL driver's failed-round line ───────────────────────────────
LINE=$(grep -m1 -F 'brvp_round_failed "$p" "$ck"' "$DRIVER")
[ -n "$LINE" ] && ok || bad "V10 bin/blocked-resolver.sh calls brvp_round_failed on the failed-round path"
case "$LINE" in *'|| br_record "$p" "$ck" fix-round'*) ok ;; *) bad "V10 the old br_record call stays as the fallback: $LINE" ;; esac
printf '%s\n' "$LINE" > "$T/line.sh"
RESET
( . "$T/drv.sh"; p=tproj; ck=tproj-TP-9; reason=review-changes-requested; url="$URL"; head="$HEAD"; rc=0; vrc=1; out="$T/v8.out"; cfail=""; nctail=""
  BR_FIX_HERE=1; . "$T/line.sh" )
case "$(jq -r '.attempts[-1].detail' "$RECF")" in "agent rc=0, verify rc=1 — no verified commit · verify: typecheck rc 134"*) ok ;;
  *) bad "V10 the driver's line records the reason: $(jq -r '.attempts[-1].detail' "$RECF")" ;; esac
[ "$(jq -r '.fixrounds' "$RECF")" = 2 ] && ok || bad "V10 the driver's line counts one round, not two: $(jq -r '.fixrounds' "$RECF")"

# ── Z: no vendor call ───────────────────────────────────────────────────────
[ "$(bl9_vendor_calls "$T")" = 0 ] && ok || bad "Z vendor calls: $(cat "$T/vendor.txt")"

echo "br-verify-prep.bh-11149: $PASS passed, $FAIL failed"
[ "$FAIL" = 0 ]
