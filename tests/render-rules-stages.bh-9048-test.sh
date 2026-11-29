#!/bin/bash
# tests/render-rules-stages.bh-9048-test.sh — the per-stage rule render.
#
# Each rules/topics/*.md may carry a `stages: <list>` front-matter line (line 1)
# and an empty line 2. bin/render-rules.sh strips it before it composes, so the
# full rules/CLAUDE.md is the same bytes with or without it. `--stage <name>`
# prints one stage render; `--write` also writes rules/stages/<stage>.md for
# every declared stage; `--check` also compares every stage file present.
#
# Every case drives the REAL script (`bin/render-rules.sh --root <scratch>`) and
# asserts on printed bytes, exit codes and the files it wrote.
#
# Run: HARNESS_TEST_SANDBOX=1 bash tests/render-rules-stages.bh-9048-test.sh
set -uo pipefail
. "$(dirname "$0")/lib/scratch.sh" || exit 1
DIR=$(cd "$(dirname "$0")/.." && pwd)
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); }
bad() { FAIL=$((FAIL+1)); echo "FAIL: $1"; }
eq()  { [ "$2" = "$3" ] && ok || bad "$1: want [$3] got [$2]"; }
has()   { grep -qxF -- "$2" "$1" 2>/dev/null; }   # <file> <exact line>
RR="$DIR/bin/render-rules.sh"

# topic <tree> <file> <stages line or ""> <heading> — a topic with one body line
topic() {
  local p="$T/$1/rules/topics/$2"
  mkdir -p "$(dirname "$p")"
  { [ -z "$3" ] || printf '%s\n\n' "$3"; printf '%s\nbody of %s\n' "$4" "$4"; } > "$p"
}
# mk <tree> — the standard fixture: stage set {execute lead-review plan review}
mk() {
  topic "$1" 00-intro.md 'stages: all' '# Preamble'
  topic "$1" 10-rev.md 'stages: review' '## Rev'
  topic "$1" 20-all.md 'stages: all' '## Everywhere'
  topic "$1" 30-exec.md 'stages: plan,execute' '## Exec'
  topic "$1" 40-lead.md 'stages: lead-review' '## Lead'
  topic "$1" 50-none.md '' '## NoLine'
}
rr() { "$RR" --root "$T/$1" "${@:2}"; }   # rr <tree> <args...>
sums() { (cd "$T/$1" && find . -type f | LC_ALL=C sort | xargs sha256sum); }

# ── B0 the script parses ─────────────────────────────────────────────────────
bash -n "$RR" && ok || bad "B0 bash -n $RR"

# ── F1 front matter does not change the full render ──────────────────────────
mk f1a
topic f1b 00-intro.md '' '# Preamble'
topic f1b 10-rev.md '' '## Rev'
topic f1b 20-all.md '' '## Everywhere'
topic f1b 30-exec.md '' '## Exec'
topic f1b 40-lead.md '' '## Lead'
topic f1b 50-none.md '' '## NoLine'
rr f1a > "$T/f1a.out"; RC=$?; eq "F1 rc with front matter" "$RC" 0
rr f1b > "$T/f1b.out"; eq "F1 rc without front matter" "$?" 0
cmp -s "$T/f1a.out" "$T/f1b.out" && ok || bad "F1 full render differs with front matter: $(diff "$T/f1b.out" "$T/f1a.out" | head -5)"
grep -q '^stages:' "$T/f1a.out" && bad "F1 a stages: line leaked into the full render" || ok
rr f1a --write; eq "F1 --write rc" "$?" 0
cmp -s "$T/f1a/rules/CLAUDE.md" "$T/f1b.out" && ok || bad "F1 written rules/CLAUDE.md differs"

# ── S1 / S2 / M membership in the written stage files ────────────────────────
S="$T/f1a/rules/stages"
eq "S1 stage set" "$(cd "$S" 2>/dev/null && ls *.md | tr '\n' ' ')" "execute.md lead-review.md plan.md review.md "
has "$S/review.md" '## Rev' && ok || bad "S1 review.md lacks the stages: review topic"
has "$S/execute.md" '## Rev' && bad "S1 execute.md carries the stages: review topic" || ok
for s in execute lead-review plan review; do
  has "$S/$s.md" '# Preamble' && ok || bad "S2 $s.md lacks the preamble"
  has "$S/$s.md" '## Everywhere' && ok || bad "S2/M4 $s.md lacks the stages: all topic"
  has "$S/$s.md" '## NoLine' && ok || bad "M5 $s.md lacks the topic with no stages: line"
  grep -q '^stages:' "$S/$s.md" && bad "S2 a stages: line leaked into $s.md" || ok
done
has "$S/plan.md" '## Exec' && has "$S/execute.md" '## Exec' && ok || bad "M1 plan,execute topic missing from plan.md or execute.md"
has "$S/review.md" '## Exec' && bad "M1 plan,execute topic leaked into review.md" || ok
has "$S/lead-review.md" '## Lead' && ok || bad "M2 lead-review.md lacks the lead-review topic"
has "$S/review.md" '## Lead' && bad "M2 'review' matched inside 'lead-review'" || ok
has "$S/lead-review.md" '## Rev' && bad "M2 'lead-review' matched the review topic" || ok

# M3 fix vs fix-round (whole-word membership)
topic m3 00-intro.md '' '# P'
topic m3 10-a.md 'stages: fix' '## Fix'
topic m3 20-b.md 'stages: fix-round' '## FixRound'
rr m3 --write; eq "M3 --write rc" "$?" 0
has "$T/m3/rules/stages/fix.md" '## Fix' && ok || bad "M3 fix.md lacks its topic"
has "$T/m3/rules/stages/fix.md" '## FixRound' && bad "M3 'fix' matched inside 'fix-round'" || ok
has "$T/m3/rules/stages/fix-round.md" '## Fix' && bad "M3 fix-round.md carries the fix topic" || ok

# M6 the preamble is in every stage, whatever it declares
topic m6 00-intro.md 'stages: triage' '# OnlyTriagePreamble'
topic m6 10-a.md 'stages: plan' '## A'
rr m6 --write; eq "M6 --write rc" "$?" 0
has "$T/m6/rules/stages/plan.md" '# OnlyTriagePreamble' && ok || bad "M6 plan.md lacks the preamble"
[ -f "$T/m6/rules/stages/triage.md" ] && ok || bad "M6 the preamble's own stage word is not in the set"

# ── C1 the Contents list of a stage file ─────────────────────────────────────
eq "C1 review.md contents" "$(grep '^- \[' "$S/review.md" | tr '\n' '|')" \
  "- [Rev](#rev)|- [Everywhere](#everywhere)|- [NoLine](#noline)|"
eq "C1 full contents" "$(grep '^- \[' "$T/f1a/rules/CLAUDE.md" | wc -l | tr -d ' ')" 5

# ── S3 --stage print ─────────────────────────────────────────────────────────
rr f1a --stage nosuch > "$T/s3.out" 2> "$T/s3.err"; eq "S3 unknown stage rc" "$?" 2
grep -q 'unknown stage nosuch' "$T/s3.err" && ok || bad "S3 stderr: $(cat "$T/s3.err")"
[ -s "$T/s3.out" ] && bad "S3 unknown stage printed a render" || ok
rr f1a --stage all > /dev/null 2>&1; eq "S3 'all' is not a stage" "$?" 2
rr f1a --stage review > "$T/s3r.out"; eq "S3 --stage review rc" "$?" 0
cmp -s "$T/s3r.out" "$S/review.md" && ok || bad "S3 --stage review stdout differs from review.md"
has "$T/s3r.out" '## Exec' && bad "S3 --stage review printed the plan,execute topic" || ok
rr f1a --stage > /dev/null 2>&1; eq "S3 --stage with no name" "$?" 2

# ── S4 a new stage word needs no other edit ──────────────────────────────────
mk s4; topic s4 60-new.md 'stages: newstage' '## New'
rr s4 --write; eq "S4 --write rc" "$?" 0
has "$T/s4/rules/stages/newstage.md" '## New' && ok || bad "S4 newstage.md not written"

# ── P front-matter decisions ─────────────────────────────────────────────────
# p_keep <n> <stages line> <stage that must carry it>
p_keep() {
  topic "p$1" 00-intro.md '' '# P'; topic "p$1" 10-x.md "$2" '## X'
  rr "p$1" --write 2> "$T/p$1.err"; eq "P$1 '$2' rc" "$?" 0
  has "$T/p$1/rules/stages/$3.md" '## X' && ok || bad "P$1 '$2' not in $3.md"
}
topic p1 00-intro.md '' '# P'; topic p1 10-x.md 'stages: all' '## X'
rr p1 --write; eq "P1 'stages: all' rc" "$?" 0
[ -e "$T/p1/rules/stages" ] && bad "P1 'all' alone made a stage dir" || ok
topic p1 20-y.md 'stages: plan' '## Y'; rr p1 --write
has "$T/p1/rules/stages/plan.md" '## X' && ok || bad "P1 stages: all topic not in plan.md"
p_keep 2 'stages: plan,execute,review' execute
p_keep 3 'stages: plan execute' execute
p_keep 4 'stages: review, lead-review' lead-review
has "$T/p4/rules/stages/review.md" '## X' && ok || bad "P4 'review, lead-review' not in review.md"
# p_refuse <n> <line1> [<line2>]
p_refuse() {
  mkdir -p "$T/p$1/rules/topics"; printf '# P\n' > "$T/p$1/rules/topics/00-intro.md"
  printf '%s\n%s\n## X\nbody\n' "$2" "${3:-}" > "$T/p$1/rules/topics/10-x.md"
  rr "p$1" > "$T/p$1.out" 2> "$T/p$1.err"; eq "P$1 '$2' rc" "$?" 3
  grep -q 'rules/topics/10-x.md:' "$T/p$1.err" && ok || bad "P$1 stderr names no file: $(cat "$T/p$1.err")"
  [ -s "$T/p$1.out" ] && bad "P$1 printed a render" || ok
}
p_refuse 5 'stages:'
p_refuse 6 'stages: all,plan'
p_refuse 7 'stages: Plan'
p_refuse 8 'stages: plan' 'not empty'
# P9 a capital S is not front matter: line 1 is then not a heading
mkdir -p "$T/p9/rules/topics"; printf '# P\n' > "$T/p9/rules/topics/00-intro.md"
printf 'Stages: all\n\n## X\n' > "$T/p9/rules/topics/10-x.md"
rr p9 > /dev/null 2> "$T/p9.err"; eq "P9 'Stages: all' rc" "$?" 3
grep -q "10-x.md:1: a topic after the first must begin with a '## ' heading" "$T/p9.err" && ok || bad "P9 stderr: $(cat "$T/p9.err")"
# P10 stages: on line 3+ is body text, kept verbatim, and the topic counts as all
topic p10 00-intro.md '' '# P'
printf '## X\nbody\nstages: plan\n' > "$T/p10/rules/topics/10-x.md"
topic p10 20-y.md 'stages: review' '## Y'
rr p10 --write; eq "P10 rc" "$?" 0
has "$T/p10/rules/CLAUDE.md" 'stages: plan' && ok || bad "P10 body stages: line dropped from the full render"
has "$T/p10/rules/stages/review.md" '## X' && ok || bad "P10 a body stages: line was read as front matter"
[ -f "$T/p10/rules/stages/plan.md" ] && bad "P10 a body stages: line added a stage" || ok

# ── K --check over the stage files ───────────────────────────────────────────
mk k; rr k --write
rr k --check > "$T/k0.out"; eq "K0 clean --check rc" "$?" 0
printf 'hand edit\n' >> "$T/k/rules/stages/review.md"
rr k --check > "$T/k1.out"; eq "K1 stale stage file rc" "$?" 1
grep -qx 'DRIFT rules/stages/review.md' "$T/k1.out" && ok || bad "K1 stdout: $(head -3 "$T/k1.out")"
rr k --stage review --check > /dev/null; eq "K1 --stage review --check rc" "$?" 1
rr k --write; rr k --check > /dev/null; eq "K1 --write repairs it" "$?" 0
printf 'x\n' > "$T/k/rules/stages/ghost.md"
rr k --check > "$T/k2.out"; eq "K2 orphan rc" "$?" 1
grep -qx 'ORPHAN rules/stages/ghost.md' "$T/k2.out" && ok || bad "K2 stdout: $(cat "$T/k2.out")"
rr k --write; [ -e "$T/k/rules/stages/ghost.md" ] && bad "K2 --write left the orphan" || ok
rm -f "$T/k/rules/stages/"*.md
rr k --check > "$T/k4.out"; eq "K4 no stage file present rc" "$?" 0
[ -s "$T/k4.out" ] && bad "K4 printed: $(cat "$T/k4.out")" || ok
# K3 a tracked stage file
mk k3; rr k3 --write
git -C "$T/k3" init -q && git -C "$T/k3" add -f rules/stages/review.md
rr k3 --check > "$T/k3.out"; eq "K3 tracked stage file rc" "$?" 1
grep -q '^TRACKED rules/stages/review.md' "$T/k3.out" && ok || bad "K3 stdout: $(cat "$T/k3.out")"
# K5 a render failure in --check is 2, never 0
mk k5; rr k5 --write; printf 'stages:\n\n## Bad\n' > "$T/k5/rules/topics/90-bad.md"
rr k5 --check > /dev/null 2>&1; eq "K5 refused topic under --check" "$?" 2

# ── W --write ────────────────────────────────────────────────────────────────
mk w1; rr w1 --write; sums w1 > "$T/w1.before"
printf 'stages: all,plan\n\n## Bad\n' > "$T/w1/rules/topics/90-bad.md"
rr w1 --write 2> /dev/null; eq "W1 refused --write rc" "$?" 3
rm -f "$T/w1/rules/topics/90-bad.md"; sums w1 > "$T/w1.after"
cmp -s "$T/w1.before" "$T/w1.after" && ok || bad "W1 a refused --write changed a file"
topic w2 00-intro.md '' '# P'; topic w2 10-x.md '' '## X'
rr w2 --write; eq "W2 rc" "$?" 0
[ -e "$T/w2/rules/stages" ] && bad "W2 a tree with no stages: line made rules/stages/" || ok
mk w3; rr w3 --write; sums w3 > "$T/w3.a"
touch -d '2000-01-01 00:00:00' "$T/w3/rules/stages/"*.md
rr w3 --write; sums w3 > "$T/w3.b"
cmp -s "$T/w3.a" "$T/w3.b" && ok || bad "W3 a second --write changed bytes"
eq "W3 stage files not rewritten" "$(stat -c %Y "$T/w3/rules/stages/review.md")" "$(date -d '2000-01-01 00:00:00' +%s)"

# ── R1 --stage write/check round trip ────────────────────────────────────────
mk r1
rr r1 --stage review --write; eq "R1 --stage review --write rc" "$?" 0
eq "R1 only review.md written" "$(cd "$T/r1/rules/stages" && ls)" "review.md"
[ -e "$T/r1/rules/CLAUDE.md" ] && bad "R1 --stage --write wrote rules/CLAUDE.md" || ok
rr r1 --stage review --check; eq "R1 --stage review --check rc" "$?" 0
cmp -s <(rr r1 --stage review) "$T/r1/rules/stages/review.md" && ok || bad "R1 file differs from --stage review stdout"
rr r1 --stage plan --check > /dev/null; eq "R1 missing plan.md under --stage plan --check" "$?" 1

echo "render-rules-stages.bh-9048-test: $PASS pass, $FAIL fail"
[ "$FAIL" = 0 ]
