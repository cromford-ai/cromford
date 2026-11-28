#!/bin/bash
# tests/pool-cap-brief.bh-9778-test.sh — BH-9778: what a soft-capped machine
# writes in brief.md (bin/lib/pool-stage.sh ps_cap_fire), and how the next
# round reads it.
#
# PINNED:
#   S1-S4  the cap signature's progress, from ps_cap_fire on a real worktree and
#          a bare remote: a clean pushed round with no commit since boot ->
#          none; a cap checkpoint that committed new files -> new; a round
#          whose first checkpoint tree differs from HEAD -> new (and one whose
#          first checkpoint IS the head tree -> none); a base git cannot read
#          -> unknown.
#   B1-B5  the hand-over note (bin/lib/cap-handover-note.sh) from
#          tests/fixtures/bh-9778/transcript-capped.jsonl: the command running
#          at the cap with its elapsed seconds, the finished suites with pass /
#          fail (exit 1), the `impact-gate: done` lines; SUITES_MAX caps the
#          list; no transcript -> one line; the hub's 1500-byte cut keeps the
#          note; the next round's EXECUTE prompt (the real rb_execute and
#          prompts/stages/execute.md) carries `Running at the cap: ...`.
#   M1-M6  the suite-command matcher: positives and negatives.
# Run from anywhere: bash tests/pool-cap-brief.bh-9778-test.sh   (exit 0 = pass)
set -uo pipefail
. "$(dirname "$0")/lib/scratch.sh" || exit 1
DIR=$(cd "$(dirname "$0")/.." && pwd)
PASS=0; FAIL=0
ok(){ PASS=$((PASS+1)); }
bad(){ FAIL=$((FAIL+1)); echo "FAIL: $1"; }
command -v jq >/dev/null || { echo "jq missing — skipping"; exit 0; }
command -v git >/dev/null || { echo "git missing — skipping"; exit 0; }
export HOME="$T/home"; mkdir -p "$HOME"
PSL="$DIR/bin/lib/pool-stage.sh"
CHN="$DIR/bin/lib/cap-handover-note.sh"
TR="$DIR/tests/fixtures/bh-9778/transcript-capped.jsonl"
SID=fixture-session-bh9778
# The fixture's slow suite starts at 2026-11-24T01:05:00Z (epoch 1795482300).
CAP_NOW=$((1795482300 + 1234))

. "$(dirname "$0")/lib/rb-execute-fixture.bh-9778.sh" || exit 1
HC="$T/hc"; mkdir -p "$HC/logs"
scratch_install_closure bin/lane-checkpoint.sh "$HC" >/dev/null || { echo "closure install of bin/lane-checkpoint.sh failed"; exit 1; }
NOW=$(date +%s)
OLD="@$((NOW - 9000))"   # before this machine booted (uptime 7300)
NEW1="@$((NOW - 6000))"; NEW2="@$((NOW - 3000))"

# fire <name> <setup-fn> [ENV=val ...] -> runs ps_cap_fire execute; FB, FW set
fire() {
  local n="$1" setup="$2"; shift 2
  rbx_repo "$T/$n"; FW="$T/$n/wt"; FB="$T/$n/build"; mkdir -p "$FB"
  : > "$FB/pipeline.log"; printf '# Plan\n' > "$FB/plan.md"
  "$setup" "$FW" "$FB"
  ( HARNESS="$HC"; BUILD="$FB"; WT="$FW"; BRANCH=ticket/bh-7; BASE=main; PROJECT=project-5; KEY=BH-7
    export POOL_SOFT_CAP_S=7200 PS_UPTIME_S=7300 LANE_GATE_DISABLE=1 CHN_NOW="$CAP_NOW" CLAUDE_PROJECTS_DIR="$T/no-projects"
    export GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@t GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@t
    [ "$#" -gt 0 ] && export "$@"
    STAMP() { echo now; }; RESULT() { echo "$*" > "$BUILD/RESULT"; }
    preplan_record() { return 1; }; preplan_put() { return 1; }
    . "$PSL"; ps_cap_fire execute )
}
prog() { sed -nE 's/^- cap-signature: stage=execute cap=7200 tree=([0-9a-f]{40}) progress=([a-z]+)$/\2/p' "$FB/brief.md" 2>/dev/null; }
sigtree() { sed -nE 's/^- cap-signature: .* tree=([0-9a-f]{40}) .*/\1/p' "$FB/brief.md" 2>/dev/null; }
commit_at() { # commit_at <wt> <date> <file> <text>
  printf '%s\n' "$4" > "$1/$3"; rbx_git -C "$1" add -A && GIT_COMMITTER_DATE="$2" rbx_git -C "$1" commit -qm "wip: checkpoint $3"
}
push() { git -C "$1" push -q origin ticket/bh-7 2>/dev/null; }

s1() { commit_at "$1" "$OLD" feature.txt old-work; push "$1"; }
fire s1 s1
[ "$(prog)" = none ] && [ "$(sigtree)" = "$(git -C "$FW" rev-parse 'HEAD^{tree}')" ] && [ "$(cat "$FB/RESULT" 2>/dev/null)" = "CAPPED stage=execute after=7300s" ] && ok \
  || bad "S1: a clean pushed round with no commit since boot -> progress=none, the head tree: '$(prog)' $(cat "$FB/brief.md" 2>/dev/null) / $(cat "$FB/pipeline.log")"
s2() { commit_at "$1" "$OLD" feature.txt old-work; push "$1"; printf 'uncommitted\n' > "$1/new.txt"; }
fire s2 s2
[ "$(prog)" = new ] && ok || bad "S2: a cap checkpoint that committed new files -> progress=new: '$(prog)' $(cat "$FB/brief.md" 2>/dev/null)"
s3() { commit_at "$1" "$NEW1" feature.txt first; commit_at "$1" "$NEW2" more.txt second; push "$1"; }
fire s3 s3
[ "$(prog)" = new ] && ok || bad "S3: the round's first checkpoint tree differs from HEAD -> progress=new: '$(prog)'"
s3b() { commit_at "$1" "$OLD" feature.txt old-work; commit_at "$1" "$NEW1" feature.txt restored; push "$1"; }
fire s3b s3b
[ "$(prog)" = none ] && ok || bad "S3b: the round's first checkpoint IS the head tree (the BH-7921 restore) -> progress=none: '$(prog)'"
fire s4 s1 BASE=no-such-base
grep -q '^- cap-signature: stage=execute cap=7200 tree=[0-9a-f]\{40\} progress=unknown$' "$FB/brief.md" 2>/dev/null && ok \
  || bad "S4: git cannot read the base -> progress=unknown: $(cat "$FB/brief.md" 2>/dev/null)"
[ "$(cat "$FB/RESULT" 2>/dev/null)" = "CAPPED stage=execute after=7300s" ] && ok || bad "S5: the RESULT text is unchanged"

# ══ B: the hand-over note ═══════════════════════════════════════════════════
withtr() { # the build's newest session names the fixture transcript; harness-suite.txt has a gate line
  mkdir -p "$T/cfg/projects/-fixture-wt"; cp "$TR" "$T/cfg/projects/-fixture-wt/$SID.jsonl"
  printf '%s\t%s\n' "$SID" "$T/cfg" > "$2/execute-run.txt.session"
  printf 'old-session\t%s\n' "$T/cfg" > "$2/plan-run.txt.session"; touch -d '2 hours ago' "$2/plan-run.txt.session"
  printf 'impact-gate: running up to 2 of 2 selected suites\nimpact-gate: done tests/gate-a-test.sh rc=0\n' > "$2/harness-suite.txt"
  s1 "$1"
}
fire b1 withtr
BR="$FB/brief.md"; cp "$BR" "$T/b1-brief.md"
grep -qx 'Running at the cap: bash tests/slow-suite-test.sh (1234s)' "$BR" && ok \
  || bad "B1: the brief names the command running at the cap and its elapsed seconds: $(cat "$BR")"
grep -qx 'Last command: bash tests/slow-suite-test.sh (1234s, running at the cap)' "$BR" && ok || bad "B1b: the last command line: $(cat "$BR")"
grep -qx -- '- bash tests/pool-cap-forward.bh-9778-test.sh — pass (42s)' "$BR" \
  && grep -qx -- '- HARNESS_TEST_SANDBOX=1 bash tests/fly-pool-soft-cap.bh-9065-test.sh — fail (exit 1, 70s)' "$BR" && ok \
  || bad "B1c: 2 finished suites with pass and fail (exit 1): $(cat "$BR")"
grep -q 'cat tests/fly-pool-soft-cap' "$BR" && bad "B1d: a cat of a suite file is not a suite run" || ok
grep -qx -- '- impact-gate: done tests/gate-a-test.sh rc=0' "$BR" && ok || bad "B1e: the impact-gate done line is listed: $(cat "$BR")"
awk '/cap-signature/{s=NR} /^Hand-over note/{h=NR} /^Last pipeline lines/{p=NR} END{exit !(s && h && p && s < h && h < p)}' "$BR" && ok \
  || bad "B1f: order: bullets, cap-signature, hand-over note, then the pipeline lines: $(cat "$BR")"
fire b2 withtr POOL_CAP_BRIEF_SUITES_MAX=1
[ "$(grep -cE ' — (pass|fail)|^- impact-gate: done' "$FB/brief.md")" = 1 ] && grep -q '2 more not listed' "$FB/brief.md" && ok \
  || bad "B2: POOL_CAP_BRIEF_SUITES_MAX=1 keeps 1 suite line and counts the rest: $(cat "$FB/brief.md")"
fire b3 s1
grep -qx 'Agent transcript: not found on this machine' "$FB/brief.md" && ! grep -q 'Running at the cap' "$FB/brief.md" && ok \
  || bad "B3: no transcript -> the one line: $(cat "$FB/brief.md")"
head -c 1500 "$T/b1-brief.md" > "$T/b4-cut.md"
grep -q 'Running at the cap: bash tests/slow-suite-test.sh' "$T/b4-cut.md" && grep -q 'fail (exit 1' "$T/b4-cut.md" && ok \
  || bad "B4: the hub's 1500-byte cut (POOL_CAP_BRIEF_BYTES) keeps the note: $(wc -c < "$T/b1-brief.md") bytes"
# B5: the next round's prompt. The machine adopts the wip branch; the brief has
# no directive (the hub offered the round again), so EXECUTE runs with it.
rbx_repo "$T/b5"; commit_at "$T/b5/wt" "$NEW1" feature.txt wip
rbx_run "$T/b5/wt" "$T/b5/build" "$T/b4-cut.md"
grep -q 'Running at the cap: bash tests/slow-suite-test.sh' "$T/b5/build/cc-prompt" 2>/dev/null \
  && grep -q 'fly-pool-soft-cap.bh-9065-test.sh — fail (exit 1' "$T/b5/build/cc-prompt" && ok \
  || bad "B5: the next round's EXECUTE prompt carries the hand-over note: calls=$(cat "$T/b5/build/cc-calls" 2>/dev/null) $(head -c 600 "$T/b5/build/cc-prompt" 2>/dev/null)"

# ══ M: the suite-command matcher ════════════════════════════════════════════
# shellcheck source=/dev/null
. "$CHN" 2>/dev/null || bad "M0: bin/lib/cap-handover-note.sh does not source"
for c in 'bash tests/x-test.sh' 'bin/test-impact-gate.sh --base origin/main' 'npm test -- a.test.ts' \
         'cd /w && HARNESS_TEST_SANDBOX=1 bash tests/y.bh-1-test.sh' 'npx vitest run src/a.test.ts' 'python3 -m pytest -q' './tests/z-test.sh'; do
  chn_is_suite "$c" && ok || bad "M1-M3: '$c' is a suite run"
done
for c in 'cat tests/x-test.sh' 'git log -- tests/' 'ls tests' 'grep -n foo tests/x-test.sh' 'sed -n 1,9p bin/test-impact-gate.sh'; do
  chn_is_suite "$c" && bad "M4-M6: '$c' is not a suite run" || ok
done

echo "pool-cap-brief (BH-9778): $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
