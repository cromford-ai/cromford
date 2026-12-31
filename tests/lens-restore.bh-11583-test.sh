#!/bin/bash
# tests/lens-restore.bh-11583-test.sh — BH-11583 slice 2c, part H: the next
# machine of a gate-only retry restores the review lens artifacts from the
# pool record of the machine the hub named, and the review stage's own resume
# check then skips those lenses.
#
# Before: the next machine ran each review lens again for a tree that the
# first machine had approved, because the artifacts were not on it.
#
# ANY DOUBT = THE LENS RUNS. Most cases here are doubt cases.
#   U   pcf_record_line: when the hub writes the record line.
#   R   pcf_lens_restore, driven with the real pool_record_get_exact over a
#       fixture _jobs_req: the restore and each doubt case.
#   A   the real review-lens block of bin/lib/rb/review.sh: a restored lens
#       buys 0 reviewer calls; a doubt buys each of them.
#   T   the tier block of bin/lib/rb/pr.sh: a restored lens is never tier 1.
#   F   the hub, driven through the real bin/fly-pool.sh reap: line 2 of
#       cap_brief, and a machine cannot write that line.
# Run from anywhere: bash tests/lens-restore.bh-11583-test.sh   (exit 0 = pass)
set -uo pipefail
. "$(dirname "$0")/lib/scratch.sh" || exit 1
DIR=$(cd "$(dirname "$0")/.." && pwd)
# shellcheck source=tests/lib/verdict-fixture.sh
. "$(dirname "$0")/lib/verdict-fixture.sh" || exit 1
vpf_export || exit 1
. "$DIR/tests/lib/rb-all.sh" || exit 1
PASS=0; FAIL=0
ok(){ PASS=$((PASS+1)); }
bad(){ FAIL=$((FAIL+1)); echo "FAIL: $1"; }
command -v jq >/dev/null || { echo "jq missing — skipping"; exit 0; }
command -v git >/dev/null || { echo "git missing — skipping"; exit 0; }
export GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=/dev/null
PCF="$DIR/bin/lib/pool-cap-forward.sh"
REC="$DIR/bin/lib/pool-record.sh"
has() { grep -qF -- "$2" "$1" 2>/dev/null; }   # has <file> <fixed text>
MID=1234567890abcd
BD=proj-K-1-202612110100
OTHER=2222222222222222222222222222222222222222

# shellcheck source=/dev/null
. "$PCF" 2>/dev/null || bad "0: bin/lib/pool-cap-forward.sh does not source"
# shellcheck source=/dev/null
. "$REC" 2>/dev/null || bad "0: bin/lib/pool-record.sh does not source"
if ! command -v pcf_lens_restore >/dev/null 2>&1 || ! command -v pcf_record_line >/dev/null 2>&1 \
   || ! command -v pool_record_get_exact >/dev/null 2>&1; then
  bad "0: no pcf_lens_restore / pcf_record_line (bin/lib/pool-cap-forward.sh) or pool_record_get_exact (bin/lib/pool-record.sh)"
  echo "PASS=$PASS FAIL=$FAIL"; exit 1
fi

# ══ U: the hub's record line ════════════════════════════════════════════════
[ "$(pcf_record_line review,security 1 "$MID" "$BD"$'\t'"e2e.md")" = "cap-record: machine=$MID build=$BD" ] && ok \
  || bad "U1: lenses + a result read from the record gives the line: '$(pcf_record_line review,security 1 "$MID" "$BD"$'\t'"e2e.md")'"
[ -z "$(pcf_record_line none 1 "$MID" "$BD")" ] && ok || bad "U2: no lens to carry: no line"
[ -z "$(pcf_record_line review 0 "$MID" "$BD")" ] && ok || bad "U3: the result was not read from the record: no line"
[ -z "$(pcf_record_line review 1 "$MID" "")" ] && ok || bad "U4: no build dir: no line"
[ -z "$(pcf_record_line review 1 "bad id" "$BD")" ] && ok || bad "U5: a machine id that is not a plain name: no line"
[ -z "$(pcf_record_line review 1 "$MID" "../x")" ] && ok || bad "U6: a build dir that is not a plain name: no line"
[ -z "$(pcf_record_line review,all 1 "$MID" "$BD")" ] && ok || bad "U7: a lens list with an unknown lens: no line"

# ══ R: the restore, driven ══════════════════════════════════════════════════
export HARNESS="$T/h" TMPDIR="$T/tmp"
mkdir -p "$HARNESS/bin" "$TMPDIR" "$T/fix" "$T/src"
cp "$DIR/bin/result-prefix-ok.sh" "$HARNESS/bin/" && chmod +x "$HARNESS/bin/result-prefix-ok.sh"
FIX="$T/fix"
# The jobs API, as a fixture: a GET prints $FIX/get-answer with rc $FIX/get-rc.
_jobs_req() {
  echo "$1 $2" >> "$FIX/calls"
  local rc; rc=$(cat "$FIX/get-rc" 2>/dev/null || echo 0)
  [ "$rc" = 0 ] && [ "$1" = GET ] && cat "$FIX/get-answer"
  return "$rc"
}
REPO="$T/repo"
mkdir -p "$REPO"
( cd "$REPO" || exit 1
  git init -q -b main; git config user.email t@example.com; git config user.name tester
  echo base > README.md; git add -A; git -c commit.gpgsign=false commit -qm base
  git checkout -q -b feat; echo x > a.txt; git add -A; git -c commit.gpgsign=false commit -qm work ) >/dev/null 2>&1
TREE=$(git -C "$REPO" rev-parse 'HEAD^{tree}')
HEAD=$(git -C "$REPO" rev-parse HEAD)
# src <result line> <pass rows: "lens:tree ..."> — the record's files, in $T/src
src() {
  scratch_rm "$T/src"; mkdir -p "$T/src"
  printf '%s\n' "$1" > "$T/src/RESULT"
  local r; : > "$T/src/lens-pass.tsv"
  for r in $2; do printf '%s\t%s\n' "${r%%:*}" "${r#*:}" >> "$T/src/lens-pass.tsv"; done
  printf 'finding\nTIER: 1\nVERDICT: APPROVE\n' > "$T/src/review.md"
  printf 'sec finding\nVERDICT: APPROVE\n' > "$T/src/security-review.md"
  printf 'refute finding\nVERDICT: APPROVE\n' > "$T/src/refute-review.md"
}
# mkrec [machine] [build dir] — the GET answer, in the worker's shape, from $T/src
mkrec() {
  local f
  for f in "$T/src"/*; do
    jq -nc --arg n "$(basename "$f")" --arg b "$(base64 -w0 "$f")" '{name:$n, body:$b, bytes:($b|length), skipped:0}'
  done | jq -sc --arg m "${1:-$MID}" --arg d "${2:-$BD}" \
    '{record:{build_dir:$d, machine:$m, posted_at:"2026-12-11T00:00:00Z", files:.}}' > "$FIX/get-answer"
}
ALL="review:$TREE security:$TREE refute:$TREE"
B="$T/build"
BR="$T/brief.md"
brief() { printf '%s\n' "$@" '# Gate-retry brief — K-1' > "$BR"; }   # brief <line 1> [line 2]
D1="cap-forward: gate tree=$TREE lenses=review,security,refute"
D2="cap-record: machine=$MID build=$BD"
# rs [VAR=val ...] -> runs pcf_lens_restore in the worktree; prints its output, then `rc=<n>`
rs() {
  scratch_rm "$B"; mkdir -p "$B"; : > "$FIX/calls"; echo 0 > "$FIX/get-rc"
  [ -n "${GET_RC:-}" ] && echo "$GET_RC" > "$FIX/get-rc"
  [ -n "${OWN:-}" ] && printf 'own\nVERDICT: BLOCK\n' > "$B/$OWN"
  ( cd "${WT:-$REPO}" || exit 9
    export BUILD="$B" BASE="${BASE_REF:-main}" PROJECT=proj KEY=K-1 RB_CAP_BRIEF_FILE="$BR"
    [ "${KNOB_OFF:-0}" = 1 ] && lane_knob() { echo 0; }
    pcf_lens_restore; echo "rc=$?" )
}
none_restored() { # none_restored <case> <out> — nothing in the build dir but what the case put there
  local left; left=$(ls "$B" | grep -v -x -e pipeline.log -e "${OWN:-pipeline.log}" | paste -sd, -)
  [ "$2" = "rc=1" ] && [ -z "$left" ] && ok || bad "$1: nothing may be restored (out '$2', build dir has: $left)"
  [ -z "$(ls "$TMPDIR" | grep -e lens-restore -e pool-record-get)" ] && ok || bad "$1: a temp file is left: $(ls "$TMPDIR")"
}

src "CAPPED stage=gate after=5400s" "$ALL"; mkrec; brief "$D1" "$D2"
OUT=$(rs)
[ "$OUT" = "review,security,refute"$'\n'"rc=0" ] && ok || bad "R1: all 3 lenses are restored: '$OUT' / $(cat "$B/pipeline.log" 2>/dev/null)"
cmp -s "$T/src/review.md" "$B/review.md" && cmp -s "$T/src/security-review.md" "$B/security-review.md" && cmp -s "$T/src/refute-review.md" "$B/refute-review.md" && ok \
  || bad "R1b: the build dir holds the record's own artifacts, byte for byte: $(ls "$B")"
[ "$(cat "$B/review-head" 2>/dev/null)" = "$HEAD" ] && ok || bad "R1c: review-head is this HEAD: '$(cat "$B/review-head" 2>/dev/null)'"
[ "$(cut -f1-4 "$B/lens-restored.tsv" 2>/dev/null | paste -sd'|' -)" = "review"$'\t'"$TREE"$'\t'"$MID"$'\t'"$BD|security"$'\t'"$TREE"$'\t'"$MID"$'\t'"$BD|refute"$'\t'"$TREE"$'\t'"$MID"$'\t'"$BD" ] && ok \
  || bad "R1d: lens-restored.tsv has one row per lens (lens, tree, machine, build): $(cat "$B/lens-restored.tsv" 2>/dev/null)"
[ "$(cat "$FIX/calls")" = "GET /api/pool/records?project=proj&key=K-1&machine=$MID&build_dir=$BD" ] && ok \
  || bad "R1e: exactly one read, of exactly that machine and build dir: $(cat "$FIX/calls")"
[ "$(grep -c 'LENS RESTORED ' "$B/pipeline.log")" = 3 ] && ok || bad "R1f: one LENS RESTORED log line per lens: $(cat "$B/pipeline.log")"
[ ! -e "$B/lens-pass.tsv" ] && [ ! -e "$B/RESULT" ] && ok || bad "R1g: the record's pass rows and RESULT are not copied into this build dir: $(ls "$B")"
[ -z "$(ls "$TMPDIR" | grep -e lens-restore -e pool-record-get)" ] && ok || bad "R1h: a temp file is left: $(ls "$TMPDIR")"

# The doubt cases. Each restores nothing.
brief "$D1"; OUT=$(rs); none_restored "R2 (no record line)" "$OUT"
[ ! -s "$FIX/calls" ] && has "$B/pipeline.log" "names no record" && ok || bad "R2b: no read, and one log line with the reason: $(cat "$FIX/calls") / $(cat "$B/pipeline.log" 2>/dev/null)"
for l2 in "cap-record: machine=a/b build=$BD" "cap-record: machine=$MID build=../x" "cap-record: machine=$MID" " $D2" "cap-record: machine=$MID build=$BD extra"; do
  brief "$D1" "$l2"; OUT=$(rs); none_restored "R3 (bad record line '$l2')" "$OUT"
done
brief "# Gate-retry brief" "$D1" "$D2"; OUT=$(rs); none_restored "R4 (the directive is not line 1)" "$OUT"
brief "cap-forward: gate tree=$TREE lenses=none" "$D2"; OUT=$(rs); none_restored "R5 (lenses=none)" "$OUT"
[ ! -s "$B/pipeline.log" ] && [ ! -s "$FIX/calls" ] && ok || bad "R5b: a directive with no lens is the older path: no log line, no read"
brief "cap-forward: gate tree=$TREE" "$D2"; OUT=$(rs); none_restored "R6 (no lens list)" "$OUT"
brief "cap-forward: gate tree=$OTHER lenses=review,security,refute" "$D2"; OUT=$(rs); none_restored "R7 (another tree than HEAD's)" "$OUT"
[ ! -s "$FIX/calls" ] && ok || bad "R7b: no read for another tree"
brief "$D1" "$D2"
echo dirty > "$REPO/untracked.txt"; OUT=$(rs); rm -f "$REPO/untracked.txt"; none_restored "R8 (a dirty worktree)" "$OUT"
OUT=$(BASE_REF=feat rs); none_restored "R9 (no diff against the base)" "$OUT"
OUT=$(BASE_REF=no-such-ref rs); none_restored "R9b (the base cannot be read)" "$OUT"
OUT=$(GET_RC=1 rs); none_restored "R10 (the read failed)" "$OUT"
OUT=$(GET_RC=2 rs); none_restored "R11 (no such record)" "$OUT"
mkrec other-machine; OUT=$(rs); none_restored "R12 (the answer is another machine's record)" "$OUT"
mkrec "$MID" proj-K-1-202612110200; OUT=$(rs); none_restored "R13 (the answer is another build dir's record)" "$OUT"
printf 'not json' > "$FIX/get-answer"; OUT=$(rs); none_restored "R14 (an answer that is not a record)" "$OUT"
for r in "CAPPED stage=execute after=7300s" "BUILD_DEFERRED K-1 gate could not run" "PR_OPENED https://example.invalid/pr/1"; do
  src "$r" "$ALL"; mkrec; OUT=$(rs); none_restored "R15 (RESULT '$r' is not a gate hand-off)" "$OUT"
done
src "CAPPED stage=gate after=5400s" ""; rm -f "$T/src/lens-pass.tsv"; mkrec; OUT=$(rs); none_restored "R16 (the record has no lens-pass.tsv)" "$OUT"
src "CAPPED stage=gate after=5400s" "review:$OTHER security:$OTHER refute:$OTHER"; mkrec; OUT=$(rs); none_restored "R17 (pass rows for another tree)" "$OUT"
src "CAPPED stage=gate after=5400s" "$ALL"; mkrec; OUT=$(KNOB_OFF=1 rs); none_restored "R18 (POOL_LENS_RESTORE=0)" "$OUT"
[ ! -s "$FIX/calls" ] && ok || bad "R18b: the switch off makes no read"
OUT=$( cd "$REPO" && BUILD=/dev BASE=main PROJECT=proj KEY=K-1 RB_CAP_BRIEF_FILE="$BR" pcf_lens_restore; echo "rc=$?" )
[ "$OUT" = "rc=1" ] && [ ! -e /dev/review.md ] && [ ! -e /dev/lens-restored.tsv ] && ok || bad "R19: a build dir under /dev is refused, nothing is written there: '$OUT'"

# Per lens: only the lens with every condition is restored.
src "CAPPED stage=gate after=5400s" "review:$TREE security:$OTHER refute:$TREE"; mkrec
OUT=$(rs)
[ "$OUT" = "review,refute"$'\n'"rc=0" ] && [ ! -e "$B/security-review.md" ] && ok || bad "R20: a pass row for another tree leaves that lens to run: '$OUT' $(ls "$B")"
src "CAPPED stage=gate after=5400s" "$ALL"; rm -f "$T/src/refute-review.md"; : > "$T/src/security-review.md"; mkrec
OUT=$(rs)
[ "$OUT" = "review"$'\n'"rc=0" ] && [ ! -e "$B/security-review.md" ] && [ ! -e "$B/refute-review.md" ] && ok \
  || bad "R21: a lens with no artifact, or an empty one, in the record runs: '$OUT' $(ls "$B")"
src "CAPPED stage=gate after=5400s" "$ALL"; mkrec
jq -c '.record.files |= map(if .name == "review.md" then .body = null | .skipped = 1 else . end)' "$FIX/get-answer" > "$FIX/x" && mv "$FIX/x" "$FIX/get-answer"
OUT=$(rs)
[ "$OUT" = "security,refute"$'\n'"rc=0" ] && [ ! -e "$B/review.md" ] && ok || bad "R22: an artifact the record skipped (too large) is not restored: '$OUT' $(ls "$B")"
mkrec; brief "cap-forward: gate tree=$TREE lenses=review" "$D2"
OUT=$(rs)
[ "$OUT" = "review"$'\n'"rc=0" ] && [ ! -e "$B/security-review.md" ] && [ ! -e "$B/refute-review.md" ] && ok \
  || bad "R23: only a lens the directive names is restored: '$OUT' $(ls "$B")"
brief "$D1" "$D2"
OUT=$(OWN=security-review.md rs)
[ "$OUT" = "review,refute"$'\n'"rc=0" ] && [ "$(head -1 "$B/security-review.md")" = own ] && ok \
  || bad "R24: this build dir's own artifact is never replaced: '$OUT' / $(cat "$B/security-review.md" 2>/dev/null)"
# The record line is only read as line 2.
printf '%s\n%s\n%s\n' "$D1" "- note" "$D2" > "$BR"; OUT=$(rs); none_restored "R25 (the record line is not line 2)" "$OUT"

# ══ A: the real review-lens block ═══════════════════════════════════════════
RB_ALL=$(rb_all "$DIR" "$T/run-build.all.sh")
mkdir -p "$T/bin" "$T/logs" "$T/state" "$T/locks"
scratch_install_closure bin/lib/stage-prompt.sh "$T" >/dev/null || bad "A0: could not install bin/lib/stage-prompt.sh into the scratch harness"
mkdir -p "$T/prompts/stages"; cp "$DIR"/prompts/stages/*.md "$T/prompts/stages/"
cp "$DIR/bin/result-prefix-ok.sh" "$T/bin/"
printf '#!/bin/bash\nexit 0\n' > "$T/bin/findings-log.sh"; chmod +x "$T/bin/findings-log.sh"
awk '/^# >>> review lenses/{f=1;next} /^# <<< review lenses/{exit} f' "$RB_ALL" > "$T/lenses.sh"
awk '/^# >>> stage timing/{f=1;next} /^# <<< stage timing/{exit} f' "$RB_ALL" > "$T/timing.sh"
awk '/^# >>> harness suite run/{f=1;next} /^# <<< harness suite run/{exit} f' "$RB_ALL" > "$T/suite-run.sh"
[ -s "$T/lenses.sh" ] && [ -s "$T/timing.sh" ] && [ -s "$T/suite-run.sh" ] && ok || bad "A0: could not extract the review-lens, stage-timing or suite-run block"
has "$T/lenses.sh" pcf_lens_restore && ok || bad "A0b: the review-lens block does not call pcf_lens_restore"
LREPO="$T/lrepo"
mkdir -p "$LREPO"
( cd "$LREPO" || exit 1
  git init -q -b main; git config user.email t@example.com; git config user.name tester
  echo base > README.md; git add -A; git -c commit.gpgsign=false commit -qm base
  git checkout -q -b feat
  for f in src/middleware.ts prisma/schema.prisma app/page.tsx; do mkdir -p "$(dirname "$f")"; echo x >> "$f"; done
  git add -A; git -c commit.gpgsign=false commit -qm work ) >/dev/null 2>&1
LTREE=$(git -C "$LREPO" rev-parse 'HEAD^{tree}')
LD1="cap-forward: gate tree=$LTREE lenses=review,security,refute"
LALL="review:$LTREE security:$LTREE refute:$LTREE"
# run [VAR=val ...] -> the lens block on $LREPO; prints the RESULT or "none"
run() {
  scratch_rm "$T/lbuild"; mkdir -p "$T/lbuild"; : > "$T/cc.log"; : > "$FIX/calls"; echo 0 > "$FIX/get-rc"
  ( cd "$LREPO" || exit 1
    env HARNESS="$T" BUILD="$T/lbuild" PROJECT=proj KEY=K-1 BASE=main BRANCH=feat TMPDIR="$TMPDIR" \
        REVIEW_MODEL=rm FIX_MODEL=fm CCLOG="$T/cc.log" FIXDIR="$FIX" PCFLIB="$PCF" RECLIB="$REC" JOBSLIB="$DIR/bin/lib/jobs/jobs.sh" SRCDIR="$T/src" \
        REOPEN_HOT=0 REOPEN_NOTE="" KIND_SKIP_SECLENS=0 REOPEN_EXTRA_LENS=0 \
        GATES_NOTE="" SPEC_DIR=.harness/specs CG_ORIENT=x RB_CAP_BRIEF_FILE="$BR" \
        "$@" \
    bash -c '
      set -uo pipefail
      STAMP() { echo TS; }
      RESULT() { echo "$*" > "$BUILD/RESULT"; }
      BB() { :; }
      PUSH_BRANCH() { :; }
      # TEST-CHANGE (BH-11957): a restored lens counts only with the ledger row the first machine wrote
      # for this head and this file, so the fixture ledger holds that row for each record artifact.
      JOBS_BOX=fixture; . "$JOBSLIB"
      _jobs_req() {
        case "$1 $2" in
          "PUT /api/ledger") return 0 ;;
          "GET /api/ledger?kind=lens_checkpoint&key=proj%2FK-1%3A$(git rev-parse HEAD)%3A"*)
            local l="${2##*%3A}" f; [ "$l" = review ] && f=review.md || f="$l-review.md"
            [ -f "$SRCDIR/$f" ] || return 2
            printf "{\"ledger\":{\"status\":\"approved\",\"detail\":\"%s\"}}" "$(sha256sum "$SRCDIR/$f" | cut -d" " -f1)"; return 0 ;;
        esac
        echo "$1 $2" >> "$FIXDIR/calls"
        local rc; rc=$(cat "$FIXDIR/get-rc" 2>/dev/null || echo 0)
        [ "$rc" = 0 ] && [ "$1" = GET ] && cat "$FIXDIR/get-answer"
        return "$rc"
      }
      # The stubbed reviewer: one line per call, and an APPROVE artifact.
      CC() {
        local base; base=$(basename "$4")
        echo "$base" >> "$CCLOG"
        case "$base" in
          review-run.txt)          printf "new finding\nTIER: 1\nVERDICT: APPROVE\n" > "$BUILD/review.md" ;;
          security-review-run.txt) printf "new finding\nVERDICT: APPROVE\n" > "$BUILD/security-review.md" ;;
          refute-review-run.txt)   printf "new finding\nVERDICT: APPROVE\n" > "$BUILD/refute-review.md" ;;
        esac
      }
      . "$PCFLIB"; . "$RECLIB"
      . "$1"
      . "$2"
      . "$0"
    ' "$T/lenses.sh" "$T/timing.sh" "$T/suite-run.sh" >/dev/null 2>&1 )
  cat "$T/lbuild/RESULT" 2>/dev/null || echo none
}
calls() { paste -sd, - < "$T/cc.log"; }
lens_calls() { grep -c -e '^review-run.txt$' -e '^security-review-run.txt$' -e '^refute-review-run.txt$' "$T/cc.log"; }
for par in 1 0; do
  # Control: an ordinary brief. Each of the 3 lenses is bought.
  printf '# Soft-cap brief — K-1\n' > "$BR"
  OUT=$(run LENSES_PARALLEL=$par)
  [ "$OUT" = none ] && [ "$(lens_calls)" = 3 ] && ok || bad "A1 (parallel=$par): with no directive each lens runs: result=$OUT calls=$(calls)"
  # The hand-over with the record: 0 reviewer calls, and the artifacts are the record's.
  src "CAPPED stage=gate after=5400s" "$LALL"; mkrec; brief "$LD1" "$D2"
  OUT=$(run LENSES_PARALLEL=$par)
  [ "$OUT" = none ] && [ "$(lens_calls)" = 0 ] && ok || bad "A2 (parallel=$par): each lens restored from the record: 0 reviewer calls: result=$OUT calls=$(calls) / $(cat "$T/lbuild/pipeline.log" 2>/dev/null)"
  cmp -s "$T/src/review.md" "$T/lbuild/review.md" && cmp -s "$T/src/refute-review.md" "$T/lbuild/refute-review.md" && ok \
    || bad "A2b (parallel=$par): the review stage kept the record's artifacts: $(ls "$T/lbuild")"
  [ "$(grep -c . "$T/lbuild/lens-restored.tsv" 2>/dev/null)" = 3 ] && ok || bad "A2c (parallel=$par): lens-restored.tsv names the 3 lenses"
  # Doubt: the directive with no record line. Each lens runs.
  brief "$LD1"
  OUT=$(run LENSES_PARALLEL=$par)
  [ "$OUT" = none ] && [ "$(lens_calls)" = 3 ] && ok || bad "A3 (parallel=$par, doubt): a directive with no record line buys each lens: result=$OUT calls=$(calls)"
  # Doubt: the record cannot be read. Each lens runs.
  brief "$LD1" "$D2"
  OUT=$(run LENSES_PARALLEL=$par FIXDIR="$T/no-such-fix")
  [ "$OUT" = none ] && [ "$(lens_calls)" = 3 ] && ok || bad "A4 (parallel=$par, doubt): a record that cannot be read buys each lens: result=$OUT calls=$(calls)"
  # One lens with a pass row for another tree: that lens runs, the others do not.
  src "CAPPED stage=gate after=5400s" "review:$LTREE security:$OTHER refute:$LTREE"; mkrec
  OUT=$(run LENSES_PARALLEL=$par)
  [ "$OUT" = none ] && [ "$(calls)" = security-review-run.txt ] && ok || bad "A5 (parallel=$par): only the lens with no pass row for this tree runs: result=$OUT calls=$(calls)"
  # A restored artifact is read on THIS machine: one that does not approve is not a skip.
  src "CAPPED stage=gate after=5400s" "$LALL"; printf 'finding\nVERDICT: BLOCK\n' > "$T/src/security-review.md"; mkrec
  OUT=$(run LENSES_PARALLEL=$par)
  grep -qx security-review-run.txt "$T/cc.log" && ! grep -qx review-run.txt "$T/cc.log" && ! grep -qx refute-review-run.txt "$T/cc.log" && ok \
    || bad "A6 (parallel=$par): a restored artifact with no APPROVE is not a pass: the security lens runs: result=$OUT calls=$(calls)"
done

# ══ T: a restored lens is never tier 1 ══════════════════════════════════════
awk '/^# >>> lens restored tier/{f=1;next} /^# <<< lens restored tier/{exit} f' "$RB_ALL" > "$T/tier.sh"
[ -s "$T/tier.sh" ] && ok || bad "T0: could not extract the lens-restored tier block from bin/lib/rb/pr.sh"
tier() { ( BUILD="$1"; PROJECT=proj; KEY=K-1; TIER="$2"; STAMP() { echo TS; }; . "$T/tier.sh"; echo "$TIER" ); }
mkdir -p "$T/tb1" "$T/tb2"
printf 'review\t%s\t%s\t%s\n' "$TREE" "$MID" "$BD" > "$T/tb1/lens-restored.tsv"
[ "$(tier "$T/tb1" 1)" = 2 ] && has "$T/tb1/pipeline.log" "demoted to tier 2" && ok || bad "T1: a build with a restored lens is demoted from tier 1, with a log line"
[ "$(tier "$T/tb2" 1)" = 1 ] && [ ! -e "$T/tb2/pipeline.log" ] && ok || bad "T2: a build with no restored lens keeps its tier"

# ══ F: the hub reap, driven ═════════════════════════════════════════════════
mkdir -p "$T/reg/catalog"; cp -r "$DIR/catalog/lanes.d" "$T/reg/catalog/"
bash "$DIR/bin/lanes-build.sh" --root "$T/reg" --write >/dev/null 2>&1 || bad "F0: lanes-build.sh --write failed on a scratch copy"
REG="$T/reg/catalog/lanes.json"
[ "$(jq -r '.lanes[]? | select(.id == "fly-pool") | .knobs[]? | select(.env == "POOL_LENS_RESTORE") | "\(.default) \(.zero_means)"' "$REG" 2>/dev/null)" = "1 off" ] && ok \
  || bad "K1: the fly-pool lane has the knob POOL_LENS_RESTORE, default 1, 0 = off"
unset HARNESS P PDIR
. "$(dirname "$0")/lib/pool-stage-fixture.bh-9065.sh" || exit 1
mkdir -p "$T/tmp" "$T/rec"
# The jobs API for the hub: GET /api/pool/records answers $T/rec/<machine>.json, else 404.
_jobs_req() {
  case "$1 $2" in
    "GET /api/pool/records?"*)
      local m; m=$(printf '%s' "$2" | sed -n 's/.*[?&]machine=\([^&]*\).*/\1/p')
      [ -f "$REC_FIX/$m.json" ] || return 2
      cat "$REC_FIX/$m.json"; return 0 ;;
    "POST /api/pool/records/reaped") return 0 ;;
  esac
  return 1
}
export -f _jobs_req
W1=aaaaaaaaaaaaaaaa
HBD=project-5-BH-2-202612110100
# hub <key> <lenses> <record|ssh> [own-line] -> one `CAPPED stage=gate` reap
hub() {
  local k="$1" l="$2" how="$3" own="${4:-}" f
  reset_case; [ -e "$H/state/pool-cap-sigs" ] && scratch_rm "$H/state/pool-cap-sigs"
  scratch_rm "$T/rec"; mkdir -p "$T/rec"
  machine "$MID" "$k" compute "CAPPED stage=gate after=5400s" 4 1 2
  { printf '# Gate-retry brief — %s\n' "$k"
    [ -z "$own" ] || printf '%s\n' "$own"
    pcf_sig_line gate 7200 "$TREE" none
    pcf_gate_line "builder gate" "DATABASE_URL (suite rc 124)" "$TREE" "$W1" 0 unknown "$l"
  } > "$T/brief/$MID"
  if [ "$how" = record ]; then
    scratch_rm "$T/src"; mkdir -p "$T/src"
    printf 'CAPPED stage=gate after=5400s\n' > "$T/src/RESULT"; cp "$T/brief/$MID" "$T/src/brief.md"
    for f in "$T/src"/*; do
      jq -nc --arg n "$(basename "$f")" --arg b "$(base64 -w0 "$f")" '{name:$n, body:$b, bytes:($b|length), skipped:0}'
    done | jq -sc --arg m "$MID" --arg d "$HBD" --arg at "$(date -u '+%Y-%m-%dT%H:%M:%SZ')" \
      '{record:{build_dir:$d, machine:$m, posted_at:$at, files:.}}' > "$T/rec/$MID.json"
  fi
  run_pool POOL_SPAWN=0 POOL_RECORD_READ=1 REC_FIX="$T/rec" TMPDIR="$T/tmp"
}
cb() { jq -r '.cap_brief' "$QD/$1.json" 2>/dev/null; }
hub BH-2 review,security record
[ "$(cb BH-2 | sed -n 1p)" = "cap-forward: gate tree=$TREE lenses=review,security" ] && [ "$(cb BH-2 | sed -n 2p)" = "cap-record: machine=$MID build=$HBD" ] && ok \
  || bad "F1: lenses + a result read from the record: line 2 of cap_brief names the machine and its build dir: $(cb BH-2 | head -3) / $(log)"
[ "$(cb BH-2 | grep -c '^cap-record:')" = 1 ] && ok || bad "F1b: exactly one record line"
hub BH-3 none record
[ "$(cb BH-3 | sed -n 1p)" = "cap-forward: gate tree=$TREE lenses=none" ] && [ "$(cb BH-3 | grep -c '^cap-record:')" = 0 ] && ok \
  || bad "F2: no lens to carry: no record line: $(cb BH-3 | head -3)"
hub BH-4 review ssh
[ "$(cb BH-4 | sed -n 1p)" = "cap-forward: gate tree=$TREE lenses=review" ] && [ "$(cb BH-4 | grep -c '^cap-record:')" = 0 ] && ok \
  || bad "F3 (doubt): the result came over ssh, not from the record: no record line: $(cb BH-4 | head -3)"
# A machine's brief that carries its own record line: the hub drops it.
hub BH-5 review ssh "cap-record: machine=evil build=evil-dir"
[ -s "$QD/BH-5.json" ] && [ "$(cb BH-5 | grep -c '^cap-record:')" = 0 ] && ok \
  || bad "F4: a record line written by a machine never reaches the next machine: $(cb BH-5 | head -4)"
hub BH-6 review record "cap-record: machine=evil build=evil-dir"
[ "$(cb BH-6 | grep '^cap-record:')" = "cap-record: machine=$MID build=$HBD" ] && ok \
  || bad "F5: with a record, the only record line is the hub's: $(cb BH-6 | head -4)"

echo "PASS=$PASS FAIL=$FAIL"
[ "$FAIL" = 0 ]
