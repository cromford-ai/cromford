#!/bin/bash
# tests/fixround-pack.bh-10018-test.sh — BH-10018: a blocked-resolver fix round
# runs the rules pack once, first, with its own bound, on the head it pushes; a
# red pack refuses the push and feeds the next brief; a could-not-run is
# recorded and countable and refuses nothing.
#
#   THE INCIDENT. Fix rounds pushed plan-diff-bind reds to #9569, #9920, #9917:
#   the pack ran last inside bin/ci-local.sh's 900 s budget, died rc 124, and
#   could-not-run refused nothing. #9477: plan-diff-bind skipped and read green.
#
#   P1  red pack: RULES_PACK_EXIT: 1, the findings printed and kept
#   P2  clean pack: RULES_PACK_EXIT: 0, last round's findings removed
#   P3  a pack past its bound: could-not-run (rc 124), one countable
#       FIXROUND-PACK-COULD-NOT-RUN line; FRPK_BUDGET_S bounds it
#   P4  no bin/rules-pack.sh: skipped, FRPK_RAN unset
#   P5  TMPDIR is inside the run's own work dir, which is gone after the round
#   P6  a `skip (...)` line of the pack becomes a RULES_PACK_NOTE line
#   P7  the pack is called with CI's args: --runner local --tree <snapshot>
#       --base origin/<base> --skip determinism
#   V1  the REAL resolver verify block: a red pack is vrc=1 and a "not pushed"
#       line; ci-local then runs with --skip-rules-pack
#   V2  a could-not-run pack is vrc=0 (recorded, not a refusal)
#   V3  the REAL brief line carries the last round's findings
#   M1  mutant: the RULES_PACK_EXIT grep cut from the resolver fails V1
#   T1  a red pack is an earlier red step for the verify tail (BH-10245):
#       brvb_tail_skip skips the selection gate; a clean pack does not
#   B1  a red pack is this branch's red: brlad_vb_rescore runs no main
#       baseline (BH-9437); the same out with a clean pack reaches the baseline
# Run from anywhere; exit 0 = all pass.
set -uo pipefail
. "$(dirname "$0")/lib/scratch.sh" || exit 1
. "$(dirname "$0")/lib/wait-for.sh" || exit 1
DIR=$(cd "$(dirname "$0")/.." && pwd)
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); }
bad() { FAIL=$((FAIL+1)); echo "FAIL: $1"; }

FRAG="$DIR/bin/blocked-resolver.d/bh-10018-fixround-pack.sh"
BR="$DIR/bin/blocked-resolver.sh"
[ -r "$FRAG" ] || { echo "FAIL: $FRAG is missing"; echo "fixround-pack.bh-10018-test: 0 passed, 1 failed"; exit 1; }

# TEST-CHANGE (BH-11949): the pack used to run from the worktree, as the caller,
# with the caller's environment. main's copy now runs as nobody with an emptied
# environment on a snapshot. So the worktree is a git checkout whose origin/main
# carries the pack, $PACK reaches it as the tracked file `mode` (FV writes it),
# and it records into a dir nobody can write. Every verdict asserted is the same;
# P5 and P7 name the snapshot instead of `.` and <out>/tmp.
# A fake worktree. origin/main's bin/rules-pack.sh acts on $PACK
# (red|clean|slow|skip), records its argv and TMPDIR, and leaves a file in TMPDIR.
WT="$T/wt"; mkdir -p "$WT/bin" "$T/rec"; chmod 777 "$T/rec"
cp "$WF_HOLD" "$T/wf-hold"; chmod 755 "$T/wf-hold"
{ printf '#!/bin/bash\nPACK=$(cat mode) PACK_LOG=%q WF_HOLD=%q\n' "$T/rec/pack" "$T/wf-hold"; cat <<'SH'
out=""; a="$*"; while [ $# -gt 0 ]; do case "$1" in --out) out="$2"; shift 2 ;; *) shift ;; esac; done
printf '%s\n' "$a" > "$PACK_LOG.argv"; printf '%s\n' "${TMPDIR:-}" > "$PACK_LOG.tmpdir"
[ -n "${TMPDIR:-}" ] && mkdir -p "$TMPDIR/rules-pack.x" && : > "$TMPDIR/rules-pack.x/left"
mkdir -p "$out"
case "${PACK:-clean}" in
  red)   echo "plan-diff-bind: changed-not-planned bin/x.sh .harness/specs/BH-1/plan.md" > "$out/findings.txt"
         echo "rules-pack: red: 1 finding(s)"; exit 1 ;;
  slow)  "$WF_HOLD" 5; exit 0 ;;  # determinism: ok race-sleep the stub pack outlasts FRPK_BUDGET_S=1 on purpose; nothing waits on it
  skip)  echo "plan-diff-bind: skip (no plan at HEAD)" >&2; echo "rules-pack: clean"; exit 0 ;;
  *)     echo "rules-pack: clean"; exit 0 ;;
esac
SH
} > "$WT/bin/rules-pack.sh"
chmod +x "$WT/bin/rules-pack.sh"; echo clean > "$WT/mode"
git init -q -b main "$WT"; git -C "$WT" add -A
git -C "$WT" -c user.name=t -c user.email=t@example.com commit -qm base; git -C "$WT" update-ref refs/remotes/origin/main HEAD
PACK_LOG="$T/rec/pack"
FV() { printf '%s\n' "${PACK:-clean}" > "$WT/mode"; frpk_verify_lines "$@"; }

# shellcheck source=bin/blocked-resolver.d/bh-10018-fixround-pack.sh
. "$FRAG" || { echo "FAIL: the fragment did not source"; exit 1; }
say() { printf '%s\n' "$*" >> "$T/say.txt"; }
OD="$T/st/tproj/TK-1.rules-pack"

PACK=red FV "$WT" origin/main "$OD" > "$T/p1.txt" 2>&1
[ "$(tail -1 "$T/p1.txt")" = "RULES_PACK_EXIT: 1" ] && ok || bad "P1: a red pack must be exit 1 (got '$(cat "$T/p1.txt")')"
grep -q 'changed-not-planned' "$T/p1.txt" && [ -s "$OD/findings.txt" ] && ok || bad "P1: the findings must be printed and kept"
[ "${FRPK_RAN:-}" = 1 ] && ok || bad "P1: FRPK_RAN must be 1 after the pack ran"
frpk_brief "$OD" | grep -q 'THE RULES PACK WAS RED ON THE LAST ROUND' && ok || bad "P1: the next brief must carry the findings"
grep -qxE -- '--tree /.*/ptr\.[^/]*/repo --base origin/main --out /.*/ptr\.[^/]*/tmp/judge --runner local --skip determinism' "$PACK_LOG.argv"; p7=$?  # soak-ok: a pattern the argv must match; no path is opened
[ "$p7" = 0 ] && ok || bad "P7: the pack must get CI's args (argv: $(cat "$PACK_LOG.argv"))"

PACK=clean FV "$WT" origin/main "$OD" > "$T/p2.txt" 2>&1
[ "$(tail -1 "$T/p2.txt")" = "RULES_PACK_EXIT: 0" ] && ok || bad "P2: a clean pack must be exit 0"
[ -e "$OD/findings.txt" ] && bad "P2: a clean round must remove the last round's findings" || ok
[ -z "$(frpk_brief "$OD")" ] && ok || bad "P2: no brief text after a clean round"

# P5 TMPDIR per round, removed.
case "$(cat "$PACK_LOG.tmpdir")" in /*/ptr.*/tmp) ok ;; *) bad "P5: TMPDIR must be in the run's own work dir (got $(cat "$PACK_LOG.tmpdir"))" ;; esac
[ -e "$(cat "$PACK_LOG.tmpdir")" ] && bad "P5: the per-round TMPDIR must be removed after the pack" || ok

: > "$T/say.txt"
PACK=slow FRPK_BUDGET_S=1 FV "$WT" origin/main "$OD" > "$T/p3.txt" 2>&1
tail -1 "$T/p3.txt" | grep -q '^RULES_PACK_EXIT: could-not-run (rc 124, ' && ok || bad "P3: a pack past its bound must be could-not-run rc 124 (got '$(tail -1 "$T/p3.txt")')"
[ "$(grep -c 'FIXROUND-PACK-COULD-NOT-RUN' "$T/say.txt")" = 1 ] && ok || bad "P3: one countable could-not-run line (say: $(cat "$T/say.txt"))"

PACK=skip FV "$WT" origin/main "$OD" > "$T/p6.txt" 2>&1
grep -q '^RULES_PACK_NOTE: plan-diff-bind: skip (no plan at HEAD)' "$T/p6.txt" && ok || bad "P6: a skip line must become a RULES_PACK_NOTE (got '$(cat "$T/p6.txt")')"

frpk_verify_lines "$T/no-wt" origin/main "$OD" > "$T/p4.txt" 2>&1
tail -1 "$T/p4.txt" | grep -q '^RULES_PACK_EXIT: skipped' && [ -z "${FRPK_RAN:-}" ] && ok || bad "P4: no pack in the repo must be skipped with FRPK_RAN unset"

# ── V: the real resolver verify block and brief line ───────────────────────
awk '/^  local vrc=0$/{f=1} f{print} f && /CI_LOCAL_EXIT: 1/ {exit}' "$BR" > "$T/br-verify.sh"
grep -q 'frpk_verify_lines "\$wt"' "$T/br-verify.sh" && grep -qF "|^RULES_PACK_EXIT: [1-9]|" "$T/br-verify.sh" && ok \
  || bad "V: the resolver verify block has no frpk_verify_lines call or no RULES_PACK_EXIT refusal"
# A stub ci-local lib: cl_verify_lines records its argv.
cat > "$T/cl-stub.sh" <<'SH'
cl_verify_lines() { printf '%s\n' "$*" >> "$CL_ARGV"; echo "== ci-local =="; echo "CI_LOCAL_EXIT: 0"; }
SH
export CL_ARGV="$T/cl.argv"
rver() { # rver <case> <verify-file> <PACK> — prints vrc
  local c="$1" f="$2"
  printf '%s\n' "$3" > "$WT/mode"
  OUTF="$T/$c.out" bash -c '
    . "$0" || exit 9; . "$4" || exit 9
    say() { printf "%s\n" "$*" >> "$OUTF.say"; }
    run() { local wt="$1" ST="$2" p=tproj ck=TK-1 out="$OUTF" rkey=r1 reason=red-ci-twice rc=0
      mkdir -p "$ST"
      . "$3"
      echo "$vrc"; }
    run "$1" "$2" "$3"' "$FRAG" "$WT" "$T/$c/st" "$f" "$T/cl-stub.sh" 2>"$T/$c.err"
}
: > "$CL_ARGV"
[ "$(rver v1 "$T/br-verify.sh" red)" = 1 ] && ok || bad "V1: a red pack must be vrc 1 ($(cat "$T/v1.err"))"
grep -q 'the rules pack is red .* not pushed' "$T/v1.out.say" 2>/dev/null && ok || bad "V1: no 'not pushed' line"
grep -q -- '--skip-rules-pack' "$CL_ARGV" && ok || bad "V1: ci-local must run with --skip-rules-pack after the pack ran (argv: $(cat "$CL_ARGV"))"
[ "$(PACK=x FRPK_BUDGET_S=1 rver v2 "$T/br-verify.sh" slow)" = 0 ] && ok || bad "V2: a could-not-run pack must be vrc 0"
# V2b: only RULES_PACK_EXIT: 1 is red. A clean pack and a budget-0 skip must leave vrc 0 (the verify regex term must not match them).
[ "$(PACK=clean rver v2b "$T/br-verify.sh" clean)" = 0 ] && ok || bad "V2b: a clean pack must be vrc 0"
[ "$(FRPK_BUDGET_S=0 rver v2c "$T/br-verify.sh" clean)" = 0 ] && grep -q 'RULES_PACK_EXIT: skipped (FRPK_BUDGET_S=0)' "$T/v2c.out" && ok || bad "V2c: a budget-0 skip must be vrc 0"
awk '/# <<< br ci-local brief/{f=1; next} f{print; exit}' "$BR" > "$T/brief-line.sh"
grep -q 'frpk_round_brief' "$T/brief-line.sh" && ok || bad "V3: the brief line after the ci-local brief must call frpk_round_brief"
got=$(bash -c '. "$1"; brief="BASE"; ST="$2"; p=tproj; ck=TK-1; . "$3"; printf "%s" "$brief"' _ "$FRAG" "$T/v1/st" "$T/brief-line.sh")
grep -q 'changed-not-planned' <<<"$got" && ok || bad "V3: the next brief must carry the red round's findings: [$got]"

# M1: cut the refusal; V1 must see vrc 0.
sed 's/|^RULES_PACK_EXIT: \[1-9\]|/|/' "$BR" > "$T/br-mut.sh"
cmp -s "$BR" "$T/br-mut.sh" && bad "M1: the mutation changed nothing (no RULES_PACK_EXIT term in the verify grep)"
awk '/^  local vrc=0$/{f=1} f{print} f && /CI_LOCAL_EXIT: 1/ {exit}' "$T/br-mut.sh" > "$T/br-verify-mut.sh"
[ "$(rver m1 "$T/br-verify-mut.sh" red)" = 0 ] && ok || bad "M1: with the refusal cut, a red pack should leave vrc 0"

# T1: the verify tail (bh-9906-verify-budget.sh) reads a red pack as an earlier red step.
printf '== rules-pack ==\nRULES_PACK_EXIT: 1\n== ci-local ==\nCI_LOCAL_EXIT: 0\n' > "$T/t1.out"
printf '== rules-pack ==\nRULES_PACK_EXIT: 0\n== ci-local ==\nCI_LOCAL_EXIT: 0\n' > "$T/t1c.out"
t1=$(bash -c '. "$1" || exit 9; say() { :; }; BRVB_BUDGET=2700; BRVB_T0=$(date +%s); brvb_tail_skip selection-gate "$2"; echo "RC=$?"' _ "$DIR/bin/blocked-resolver.d/bh-9906-verify-budget.sh" "$T/t1.out" 2>&1)
grep -q '^SELECTION_GATE_EXIT: skipped (an earlier verify step is red: RULES_PACK_EXIT: 1)' <<<"$t1" && grep -qx 'RC=0' <<<"$t1" && ok \
  || bad "T1: a red pack must skip the selection gate (got [$t1])"
t1c=$(bash -c '. "$1" || exit 9; say() { :; }; BRVB_BUDGET=2700; BRVB_T0=$(date +%s); brvb_tail_skip selection-gate "$2"; echo "RC=$?"' _ "$DIR/bin/blocked-resolver.d/bh-9906-verify-budget.sh" "$T/t1c.out" 2>&1)
[ "$t1c" = "RC=1" ] && ok || bad "T1: a clean pack must let the selection gate run (got [$t1c])"

# B1: the baseline rescore (bh-9437-verify-baseline.sh) never lifts a red pack.
b1() { # b1 <out> — rc of brlad_vb_rescore on a worktree with no main ref
  bash -c '. "$1" || exit 9; . "$2" || exit 9; say() { :; }; ST="$4"; BR_VERIFY_ON_MAIN=1; brlad_vb_rescore tproj TK-1 "$5" "$3" origin/main' \
    _ "$DIR/bin/blocked-resolver.d/bh-9437-red-sig.sh" "$DIR/bin/blocked-resolver.d/bh-9437-verify-baseline.sh" "$1" "$T/b1st" "$T/no-wt" >/dev/null 2>&1
}
printf 'TYPECHECK_EXIT: 1\nRULES_PACK_EXIT: 1\nCI_LOCAL_EXIT: 0\n' > "$T/b1.out"
printf 'TYPECHECK_EXIT: 1\nRULES_PACK_EXIT: 0\nCI_LOCAL_EXIT: 0\n' > "$T/b1c.out"
b1 "$T/b1.out"; b1rc=$?; b1 "$T/b1c.out"
[ "$b1rc" = 1 ] && ! grep -q '^BASELINE' "$T/b1.out" && ok || bad "B1: a red pack must stop the rescore before any baseline (rc $b1rc, out [$(cat "$T/b1.out")])"
grep -q '^BASELINE' "$T/b1c.out" && ok || bad "B1 control: with a clean pack the rescore must reach the baseline step (out [$(cat "$T/b1c.out")])"

echo "fixround-pack.bh-10018-test: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
