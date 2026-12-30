#!/bin/bash
# tests/fixround-fastlints.bh-10756-test.sh — BH-10756: a blocked-resolver fix
# round runs the pre-push fast lints (bin/fast-lints.sh --run --set
# catalog/prepush-fast-lints.d) on the head it pushes. A red set refuses the
# push. A could-not-run of a REQUIRED component (knob FRFL_REQUIRED, default
# rules-pack,fast-lints) refuses the push too.
#
#   F1  clean set: FAST_LINTS_EXIT: 0, no findings file
#   F2  red set: FAST_LINTS_EXIT: 1, findings name the red suite, one say line
#   F3  no bin/fast-lints.sh, or no catalog/prepush-fast-lints.d/*.txt: skipped
#   F4  a set past FRFL_BUDGET_S: could-not-run (rc 124), one countable
#       FIXROUND-FASTLINTS-COULD-NOT-RUN line; left=0 still bounds (b >= 1)
#   F5  TMPDIR is <od>/tmp during the run and removed after
#   F6  FRFL_BUDGET_S=0: skipped; FRFL_BUDGET_S=abc: runs (300 fallback)
#   F7  argv is exactly the pre-push gate's; rc 2 (missing suite): could-not-run
#   R1  default knob + a could-not-run pack, or a could-not-run set: refused
#   R2  default knob + both skipped: not refused
#   R3  default knob + RULES_PACK_EXIT: 0 / FAST_LINTS_EXIT: 1 / no lines: not refused
#   R4  FRFL_REQUIRED empty + both could-not-run: not refused
#   R5  FRFL_REQUIRED=fast-lints + only the pack could-not-run: not refused;
#       the space-separated list: refused
#   R6  an unknown id is noted and ignored; an unanchored could-not-run is no match
#   V1  the REAL resolver verify block: a red set is vrc 1; the order is
#       rules-pack, fast-lints, typecheck
#   V2  a clean set and a clean pack: vrc 0
#   V3  a could-not-run pack, default knob: vrc 1, REQUIRED_COULD_NOT_RUN line,
#       a "not pushed" line
#   V4  a could-not-run pack, FRFL_REQUIRED=fast-lints: vrc 0 (BH-10018 behavior)
#   V5  the REAL brief line carries a red round's fast-lints findings
#   M1  mutant: the FAST_LINTS_EXIT term cut from the driver: V1 sees vrc 0
#   M2  mutant: the REQUIRED_COULD_NOT_RUN term cut from the driver: V3 sees vrc 0
#   TS1 brvb_tail_skip reads a red set (and a refusal) as an earlier red step
#   B1  brlad_vb_rescore runs no main baseline on a red set or a refusal
#   BR1 bash -n and shellcheck -S error on the fragment
# Run from anywhere; exit 0 = all pass.
set -uo pipefail
. "$(dirname "$0")/lib/scratch.sh" || exit 1
. "$(dirname "$0")/lib/wait-for.sh" || exit 1
DIR=$(cd "$(dirname "$0")/.." && pwd)
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); }
bad() { FAIL=$((FAIL+1)); echo "FAIL: $1"; }

FRAG="$DIR/bin/blocked-resolver.d/bh-10756-fixround-fastlints.sh"
PFRAG="$DIR/bin/blocked-resolver.d/bh-10018-fixround-pack.sh"
BR="$DIR/bin/blocked-resolver.sh"
[ -r "$FRAG" ] || { echo "FAIL: $FRAG is missing"; echo "fixround-fastlints.bh-10756-test: 0 passed, 1 failed"; exit 1; }

# A fake worktree. Its bin/fast-lints.sh acts on $FL (red|clean|slow|missing),
# records its argv and TMPDIR, and leaves a file in TMPDIR. Its
# bin/rules-pack.sh acts on $PACK (clean|slow).
WT="$T/wt"; mkdir -p "$WT/bin" "$WT/catalog/prepush-fast-lints.d"
printf '# a set row\ntests/a-test.sh\n' > "$WT/catalog/prepush-fast-lints.d/a.txt"
cat > "$WT/bin/fast-lints.sh" <<'SH'
#!/bin/bash
printf '%s\n' "$*" > "$FL_LOG.argv"; printf '%s\n' "${TMPDIR:-}" > "$FL_LOG.tmpdir"
[ -n "${TMPDIR:-}" ] && mkdir -p "$TMPDIR/fl.x" && : > "$TMPDIR/fl.x/left"
case "${FL:-clean}" in
  red)     echo "fast-lints: done tests/a-test.sh rc=1 0s"; echo "fast-lints: done tests/b-test.sh rc=0 0s"
           printf -- '--- tests/a-test.sh ---\nFAIL: a row is wrong\n--- end ---\n' >&2; exit 1 ;;
  slow)    exec "$WF_HOLD" 5 ;;  # determinism: ok race-sleep the stub set outlasts FRFL_BUDGET_S=1 on purpose; nothing waits on it
  missing) echo "fast-lints: done tests/gone-test.sh rc=127 0s"; echo "fast-lints: tests/gone-test.sh is not a file" >&2; exit 2 ;;
  *)       echo "fast-lints: done tests/a-test.sh rc=0 0s"; exit 0 ;;
esac
SH
# TEST-CHANGE (BH-11949): the pack used to run from the worktree with the caller's
# environment. main's copy now runs as nobody on a snapshot, so the worktree is a
# git checkout whose origin/main carries the pack, and $PACK reaches it as the
# tracked file `mode` (rver writes it). No assertion changed.
cp "$WF_HOLD" "$T/wf-hold"; chmod 755 "$T/wf-hold"
{ printf '#!/bin/bash\nPACK=$(cat mode) WF_HOLD=%q\n' "$T/wf-hold"; cat <<'SH'
out=""; while [ $# -gt 0 ]; do case "$1" in --out) out="$2"; shift 2 ;; *) shift ;; esac; done
mkdir -p "$out"
case "${PACK:-clean}" in
  slow) exec "$WF_HOLD" 5 ;;  # determinism: ok race-sleep the stub pack outlasts FRPK_BUDGET_S=1 on purpose; nothing waits on it
  *)    echo "rules-pack: clean"; exit 0 ;;
esac
SH
} > "$WT/bin/rules-pack.sh"
chmod +x "$WT/bin/fast-lints.sh" "$WT/bin/rules-pack.sh"; echo clean > "$WT/mode"
git init -q -b main "$WT"; git -C "$WT" add -A
git -C "$WT" -c user.name=t -c user.email=t@example.com commit -qm base; git -C "$WT" update-ref refs/remotes/origin/main HEAD
export FL_LOG="$T/fl"

# shellcheck source=bin/blocked-resolver.d/bh-10756-fixround-fastlints.sh
. "$FRAG" || { echo "FAIL: the fragment did not source"; exit 1; }
say() { printf '%s\n' "$*" >> "$T/say.txt"; }
OD="$T/st/tproj/TK-1.fast-lints"
unset FRFL_BUDGET_S FRFL_REQUIRED

# ── F: the step ─────────────────────────────────────────────────────────────
: > "$T/say.txt"
FL=clean frfl_verify_lines "$WT" "$OD" > "$T/f1.txt" 2>&1
[ "$(head -1 "$T/f1.txt")" = "== fast-lints ==" ] && [ "$(tail -1 "$T/f1.txt")" = "FAST_LINTS_EXIT: 0" ] && ok || bad "F1: a clean set must be exit 0 (got '$(cat "$T/f1.txt")')"
[ -e "$OD/findings.txt" ] && bad "F1: a clean round leaves no findings" || ok

FL=red frfl_verify_lines "$WT" "$OD" > "$T/f2.txt" 2>&1
[ "$(tail -1 "$T/f2.txt")" = "FAST_LINTS_EXIT: 1" ] && ok || bad "F2: a red set must be exit 1 (got '$(cat "$T/f2.txt")')"
grep -q 'tests/a-test.sh rc=1' "$OD/findings.txt" 2>/dev/null && grep -q 'FAIL: a row is wrong' "$OD/findings.txt" && ok || bad "F2: findings must name the red suite and its log"
grep -q 'tests/b-test.sh' "$OD/findings.txt" && bad "F2: a green suite is not a finding" || ok
[ "$(grep -c 'pre-push fast lints are red .* not pushed' "$T/say.txt")" = 1 ] && ok || bad "F2: one 'not pushed' line (say: $(cat "$T/say.txt"))"
frfl_brief "$OD" | grep -q 'THE PRE-PUSH FAST LINTS WERE RED ON THE LAST ROUND' && ok || bad "F2: the brief must carry the findings"

# F5 TMPDIR per round, removed.
[ "$(cat "$FL_LOG.tmpdir")" = "$OD/tmp" ] && ok || bad "F5: TMPDIR must be $OD/tmp (got $(cat "$FL_LOG.tmpdir"))"
[ -e "$OD/tmp" ] && bad "F5: the per-round TMPDIR must be removed after the run" || ok

# F7 argv; rc 2 is could-not-run.
grep -qx -- "--run --set catalog/prepush-fast-lints.d --out $OD/run" "$FL_LOG.argv" && ok || bad "F7: argv must be the pre-push gate's (got $(cat "$FL_LOG.argv"))"
FL=missing frfl_verify_lines "$WT" "$OD" > "$T/f7.txt" 2>&1
tail -1 "$T/f7.txt" | grep -q '^FAST_LINTS_EXIT: could-not-run (rc 2, ' && ok || bad "F7: rc 2 must be could-not-run (got '$(tail -1 "$T/f7.txt")')"
[ -e "$OD/findings.txt" ] && bad "F7: a could-not-run round leaves no findings" || ok

# F4 the bound.
: > "$T/say.txt"
FL=slow FRFL_BUDGET_S=1 frfl_verify_lines "$WT" "$OD" > "$T/f4.txt" 2>&1
tail -1 "$T/f4.txt" | grep -q '^FAST_LINTS_EXIT: could-not-run (rc 124, ' && ok || bad "F4: a set past its bound must be could-not-run rc 124 (got '$(tail -1 "$T/f4.txt")')"
[ "$(grep -c 'FIXROUND-FASTLINTS-COULD-NOT-RUN' "$T/say.txt")" = 1 ] && ok || bad "F4: one countable could-not-run line (say: $(cat "$T/say.txt"))"
t0=$(date +%s); FL=slow frfl_verify_lines "$WT" "$OD" 0 > "$T/f4b.txt" 2>&1; el=$(( $(date +%s) - t0 ))
tail -1 "$T/f4b.txt" | grep -q '^FAST_LINTS_EXIT: could-not-run (rc 124, ' && [ "$el" -lt 5 ] && ok || bad "F4: left=0 must still bound the run at >= 1 s (${el}s, '$(tail -1 "$T/f4b.txt")')"

# F6 the budget knob.
FRFL_BUDGET_S=0 FL=clean frfl_verify_lines "$WT" "$OD" > "$T/f6.txt" 2>&1
[ "$(tail -1 "$T/f6.txt")" = "FAST_LINTS_EXIT: skipped (FRFL_BUDGET_S=0)" ] && ok || bad "F6: budget 0 must skip (got '$(cat "$T/f6.txt")')"
FRFL_BUDGET_S=abc FL=clean frfl_verify_lines "$WT" "$OD" > "$T/f6b.txt" 2>&1
[ "$(tail -1 "$T/f6b.txt")" = "FAST_LINTS_EXIT: 0" ] && ok || bad "F6: a non-numeric budget must run on the 300 fallback (got '$(cat "$T/f6b.txt")')"

# F3 no set in the repo.
frfl_verify_lines "$T/no-wt" "$OD" > "$T/f3.txt" 2>&1
tail -1 "$T/f3.txt" | grep -q '^FAST_LINTS_EXIT: skipped (no pre-push fast-lints set in this repo)' && ok || bad "F3: no bin/fast-lints.sh must be skipped (got '$(cat "$T/f3.txt")')"
WT2="$T/wt2"; mkdir -p "$WT2/bin" "$WT2/catalog/prepush-fast-lints.d"; cp "$WT/bin/fast-lints.sh" "$WT2/bin/"
frfl_verify_lines "$WT2" "$OD" > "$T/f3b.txt" 2>&1
tail -1 "$T/f3b.txt" | grep -q '^FAST_LINTS_EXIT: skipped' && ok || bad "F3: an empty set dir must be skipped (got '$(cat "$T/f3b.txt")')"

# ── R: the required refusal ─────────────────────────────────────────────────
rr() { # rr <case> <out-text> [env...] — prints "RC=<n>" then the refusal's stdout
  local c="$1"; printf '%b' "$2" > "$T/$c.out"; shift 2
  env "$@" bash -c '. "$0" || exit 9; SAYF="$2.say"; say() { printf "%s\n" "$*" >> "$SAYF"; }; frfl_required_refuse "$1"; echo "RC=$?"' "$FRAG" "$T/$c.out" "$T/$c" 2>&1
}
PCNR='RULES_PACK_EXIT: could-not-run (rc 124, 300s)\n'
FCNR='FAST_LINTS_EXIT: could-not-run (rc 2, 1s)\n'
g=$(rr r1 "== rules-pack ==\n${PCNR}FAST_LINTS_EXIT: 0\n" -u FRFL_REQUIRED)
grep -qx 'RC=0' <<<"$g" && grep -qx 'REQUIRED_COULD_NOT_RUN: rules-pack (RULES_PACK_EXIT: could-not-run (rc 124, 300s))' <<<"$g" && ok || bad "R1: default knob + pack could-not-run must refuse (got [$g])"
grep -q 'rules-pack could not run .* not pushed' "$T/r1.say" 2>/dev/null && ok || bad "R1: a 'not pushed' line for the refusal"
g=$(rr r1b "RULES_PACK_EXIT: 0\n${FCNR}" -u FRFL_REQUIRED)
grep -qx 'RC=0' <<<"$g" && [ "$(grep -c '^REQUIRED_COULD_NOT_RUN: fast-lints ' <<<"$g")" = 1 ] && ok || bad "R1: default knob + set could-not-run must refuse once (got [$g])"
g=$(rr r2 'RULES_PACK_EXIT: skipped (no bin/rules-pack.sh in this repo)\nFAST_LINTS_EXIT: skipped (FRFL_BUDGET_S=0)\n' -u FRFL_REQUIRED)
[ "$g" = "RC=1" ] && ok || bad "R2: skipped must never refuse (got [$g])"
g=$(rr r3 'RULES_PACK_EXIT: 0\nFAST_LINTS_EXIT: 1\n' -u FRFL_REQUIRED)
[ "$g" = "RC=1" ] && ok || bad "R3: 0 and 1 are no could-not-run (got [$g])"
g=$(rr r3b 'TYPECHECK_EXIT: 0\n' -u FRFL_REQUIRED)
[ "$g" = "RC=1" ] && ok || bad "R3: no exit lines must not refuse (got [$g])"
g=$(rr r4 "${PCNR}${FCNR}" FRFL_REQUIRED=)
[ "$g" = "RC=1" ] && ok || bad "R4: an empty knob must refuse nothing (got [$g])"
g=$(rr r5 "${PCNR}FAST_LINTS_EXIT: 0\n" FRFL_REQUIRED=fast-lints)
[ "$g" = "RC=1" ] && ok || bad "R5: a pack could-not-run the knob does not name must not refuse (got [$g])"
g=$(rr r5b "${PCNR}${FCNR}" "FRFL_REQUIRED=rules-pack fast-lints")
grep -qx 'RC=0' <<<"$g" && [ "$(grep -c '^REQUIRED_COULD_NOT_RUN: ' <<<"$g")" = 2 ] && ok || bad "R5: the space-separated list must refuse both (got [$g])"
g=$(rr r6 "${PCNR}" FRFL_REQUIRED=rules-packx)
grep -qx 'RC=1' <<<"$g" && grep -qx 'REQUIRED_NOTE: unknown id rules-packx ignored' <<<"$g" && ok || bad "R6: a partial id is noted and ignored (got [$g])"
g=$(rr r6b '  x: RULES_PACK_EXIT: could-not-run (rc 1, 0s)\nRULES_PACK_EXIT: 0\n' -u FRFL_REQUIRED)
[ "$g" = "RC=1" ] && ok || bad "R6: an unanchored could-not-run must not match (got [$g])"

# ── V: the real resolver verify block and brief line ───────────────────────
awk '/^  local vrc=0$/{f=1} f{print} f && /CI_LOCAL_EXIT: 1/ {exit}' "$BR" > "$T/br-verify.sh"
grep -q 'frfl_verify_lines "\$wt"' "$T/br-verify.sh" && grep -qF '|^FAST_LINTS_EXIT: [1-9]|' "$T/br-verify.sh" && grep -qF '|^REQUIRED_COULD_NOT_RUN: |' "$T/br-verify.sh" && ok \
  || bad "V: the resolver verify block has no frfl_verify_lines call, no FAST_LINTS_EXIT term or no REQUIRED_COULD_NOT_RUN term"
cat > "$T/cl-stub.sh" <<'SH'
cl_verify_lines() { echo "== ci-local =="; echo "CI_LOCAL_EXIT: 0"; }
SH
rver() { # rver <case> <verify-file> — prints vrc; FL, PACK and the knobs come from the env
  local c="$1" f="$2"
  printf '%s\n' "${PACK:-clean}" > "$WT/mode"
  OUTF="$T/$c.out" bash -c '
    . "$0" || exit 9; . "$1" || exit 9; . "$5" || exit 9
    say() { printf "%s\n" "$*" >> "$OUTF.say"; }
    run() { local wt="$2" ST="$3" p=tproj ck=TK-1 out="$OUTF" rkey=r1 reason=red-ci-twice rc=0
      mkdir -p "$ST"
      . "$4"
      echo "$vrc"; }
    run "$@"' "$PFRAG" "$FRAG" "$WT" "$T/$c/st" "$f" "$T/cl-stub.sh" 2>"$T/$c.err"
}
[ "$(FL=red PACK=clean rver v1 "$T/br-verify.sh")" = 1 ] && ok || bad "V1: a red set must be vrc 1 ($(cat "$T/v1.err"))"
order=$(grep -nE '^== (rules-pack|fast-lints|typecheck) ==$' "$T/v1.out" | cut -d' ' -f2 | tr '\n' ' ')
[ "$order" = "rules-pack fast-lints typecheck " ] && ok || bad "V1: want rules-pack, fast-lints, typecheck in that order (got '$order')"
grep -q 'pre-push fast lints are red .* not pushed' "$T/v1.out.say" 2>/dev/null && ok || bad "V1: no 'not pushed' line"
[ "$(FL=clean PACK=clean rver v2 "$T/br-verify.sh")" = 0 ] && ok || bad "V2: a clean set and a clean pack must be vrc 0 ($(cat "$T/v2.out"))"
[ "$(FL=clean PACK=slow FRPK_BUDGET_S=1 rver v3 "$T/br-verify.sh")" = 1 ] && ok || bad "V3: a could-not-run pack under the default knob must be vrc 1 ($(cat "$T/v3.out"))"
grep -q '^REQUIRED_COULD_NOT_RUN: rules-pack (RULES_PACK_EXIT: could-not-run (rc 124, ' "$T/v3.out" && ok || bad "V3: no REQUIRED_COULD_NOT_RUN line in the out ($(cat "$T/v3.out"))"
grep -q 'rules-pack could not run .* not pushed' "$T/v3.out.say" 2>/dev/null && ok || bad "V3: no 'not pushed' line"
[ "$(FL=clean PACK=slow FRPK_BUDGET_S=1 FRFL_REQUIRED=fast-lints rver v4 "$T/br-verify.sh")" = 0 ] && ok || bad "V4: a could-not-run pack the knob does not name must be vrc 0"
awk '/# <<< br ci-local brief/{f=1; next} f{print; exit}' "$BR" > "$T/brief-line.sh"
got=$(bash -c '. "$1"; . "$2"; brief="BASE"; ST="$3"; p=tproj; ck=TK-1; . "$4"; printf "%s" "$brief"' _ "$PFRAG" "$FRAG" "$T/v1/st" "$T/brief-line.sh")
grep -q 'THE PRE-PUSH FAST LINTS WERE RED' <<<"$got" && grep -q 'FAIL: a row is wrong' <<<"$got" && ok || bad "V5: the next brief must carry the red round's fast-lints findings: [$got]"

# M1: cut the FAST_LINTS_EXIT term; V1 must see vrc 0.
sed 's/|^FAST_LINTS_EXIT: \[1-9\]|/|/' "$BR" > "$T/br-mut1.sh"
cmp -s "$BR" "$T/br-mut1.sh" && bad "M1: the mutation changed nothing"
awk '/^  local vrc=0$/{f=1} f{print} f && /CI_LOCAL_EXIT: 1/ {exit}' "$T/br-mut1.sh" > "$T/br-verify-m1.sh"
[ "$(FL=red PACK=clean rver m1 "$T/br-verify-m1.sh")" = 0 ] && ok || bad "M1: with the term cut, a red set should leave vrc 0"
# M2: cut the REQUIRED_COULD_NOT_RUN term; V3 must see vrc 0.
sed 's/|^REQUIRED_COULD_NOT_RUN: |/|/' "$BR" > "$T/br-mut2.sh"
cmp -s "$BR" "$T/br-mut2.sh" && bad "M2: the mutation changed nothing"
awk '/^  local vrc=0$/{f=1} f{print} f && /CI_LOCAL_EXIT: 1/ {exit}' "$T/br-mut2.sh" > "$T/br-verify-m2.sh"
[ "$(FL=clean PACK=slow FRPK_BUDGET_S=1 rver m2 "$T/br-verify-m2.sh")" = 0 ] && ok || bad "M2: with the term cut, a could-not-run pack should leave vrc 0"

# ── TS1: the verify tail reads a red set and a refusal as an earlier red ───
tskip() { bash -c '. "$1" || exit 9; say() { :; }; BRVB_BUDGET=2700; BRVB_T0=$(date +%s); brvb_tail_skip selection-gate "$2"; echo "RC=$?"' _ "$DIR/bin/blocked-resolver.d/bh-9906-verify-budget.sh" "$1" 2>&1; }
printf 'RULES_PACK_EXIT: 0\nFAST_LINTS_EXIT: 1\n' > "$T/ts1.out"
printf 'RULES_PACK_EXIT: 0\nFAST_LINTS_EXIT: 0\n' > "$T/ts1c.out"
printf 'RULES_PACK_EXIT: could-not-run (rc 124, 300s)\nREQUIRED_COULD_NOT_RUN: rules-pack (x)\n' > "$T/ts1r.out"
g=$(tskip "$T/ts1.out")
grep -q '^SELECTION_GATE_EXIT: skipped (an earlier verify step is red: FAST_LINTS_EXIT: 1)' <<<"$g" && grep -qx 'RC=0' <<<"$g" && ok || bad "TS1: a red set must skip the selection gate (got [$g])"
g=$(tskip "$T/ts1r.out"); grep -qx 'RC=0' <<<"$g" && ok || bad "TS1: a refusal must skip the selection gate (got [$g])"
g=$(tskip "$T/ts1c.out"); [ "$g" = "RC=1" ] && ok || bad "TS1: a clean set must let the selection gate run (got [$g])"

# ── B1: the baseline rescore never lifts a red set or a refusal ────────────
b1() { bash -c '. "$1" || exit 9; . "$2" || exit 9; say() { :; }; ST="$4"; BR_VERIFY_ON_MAIN=1; brlad_vb_rescore tproj TK-1 "$5" "$3" origin/main' \
    _ "$DIR/bin/blocked-resolver.d/bh-9437-red-sig.sh" "$DIR/bin/blocked-resolver.d/bh-9437-verify-baseline.sh" "$1" "$T/b1st" "$T/no-wt" >/dev/null 2>&1; }
printf 'TYPECHECK_EXIT: 1\nFAST_LINTS_EXIT: 1\nCI_LOCAL_EXIT: 0\n' > "$T/b1.out"
printf 'TYPECHECK_EXIT: 1\nREQUIRED_COULD_NOT_RUN: rules-pack (x)\nCI_LOCAL_EXIT: 0\n' > "$T/b1r.out"
printf 'TYPECHECK_EXIT: 1\nFAST_LINTS_EXIT: 0\nCI_LOCAL_EXIT: 0\n' > "$T/b1c.out"
b1 "$T/b1.out"; b1rc=$?; b1 "$T/b1r.out"; b1rrc=$?; b1 "$T/b1c.out"
[ "$b1rc" = 1 ] && ! grep -q '^BASELINE' "$T/b1.out" && ok || bad "B1: a red set must stop the rescore before any baseline (rc $b1rc, out [$(cat "$T/b1.out")])"
[ "$b1rrc" = 1 ] && ! grep -q '^BASELINE' "$T/b1r.out" && ok || bad "B1: a refusal must stop the rescore before any baseline (rc $b1rrc)"
grep -q '^BASELINE' "$T/b1c.out" && ok || bad "B1 control: with a clean set the rescore must reach the baseline step (out [$(cat "$T/b1c.out")])"

# ── BR1: the fragment parses and lints ─────────────────────────────────────
bash -n "$FRAG" && ok || bad "BR1: bash -n failed"
if command -v shellcheck >/dev/null 2>&1; then shellcheck -S error "$FRAG" && ok || bad "BR1: shellcheck -S error failed"; fi

echo "fixround-fastlints.bh-10756-test: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
