#!/bin/bash
# tests/schema-shape-law.bh-9925-test.sh — BH-9925 C0: the SCHEMA AND HOT FILES
# law reaches the 6 model stages, rules/CLAUDE.md and the root CLAUDE.md; the
# plan gate refuses a plan that adds a table with no `## Tables looked at`
# list; `[BLOCK schema-shape]` stands as an ALWAYS-BLOCK class.
#
#   L1  the fragment: stages line, no tab/CR, the title 1 time per stage
#   L2  the rules topic carries the full law (title, PLAN, REVIEW) and the
#       section the fragment points to; the render is fresh. The fragment is a
#       short form: the full text does not fit the stage budget
#       (tests/stage-iron-laws.bh-6557-test.sh A7, 5% of the smallest target)
#   L3  the root CLAUDE.md section; its first fenced block is unchanged
#   L4  one marker per comment rule group, in the topic and the root CLAUDE.md
#   G1  the real gate, a model plus a list: ok, rc as the plan without it
#   G2  the same without the list: rc 2, the UNTRACED line, missing; T-a..T-e
#   G3  near misses N-a..N-g: n/a
#   G4  section shapes S-1..S-4
#   G5  knob 0: NOTE, rc 0
#   G6  knob `maybe`: enforces, TL_CONF_WARN; catalog default = lib default
#   R1  rl_line_blocks on a [BLOCK schema-shape] line
#   R2  the class is named in every class list; topic 13 = its fragment
#   R3  _dp_droppable schema-shape
#   R4  no schema-check script is added (items 10, 12, 15 are #9928)
# No network, no clock, no box file: fixtures in $T.
# Run from anywhere: HARNESS_TEST_SANDBOX=1 bash tests/schema-shape-law.bh-9925-test.sh
set -uo pipefail
. "$(dirname "$0")/lib/scratch.sh" || exit 1
DIR=$(cd "$(dirname "$0")/.." && pwd)
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); }
bad() { FAIL=$((FAIL+1)); echo "FAIL: $1"; }
command -v jq >/dev/null 2>&1 || { echo "jq missing — skipping"; exit 0; }
unset PLAN_TABLES_LOOKED_AT_ENFORCE PLAN_GATE_PERF PLAN_GATE_HOTSPOTS PLAN_GATE_TICKET PLAN_GATE_CONTRACTS PLAN_FAILURE_MODES_CATALOG

FRAG="$DIR/prompts/iron-laws.d/20261124-schema-shape.md"
TOPIC="$DIR/rules/topics/19-schema-and-hot-files.md"
TITLE='SCHEMA AND HOT FILES (iron law, BH-9925, 2026-11-23)'

# ============================================================================
# L — the law text
# ============================================================================
[ -r "$FRAG" ] && ok || bad "L1: fragment missing: $FRAG"
[ "$(head -1 "$FRAG")" = 'stages: preplan plan execute fix review lead-review' ] && ok || bad "L1: line 1 of the fragment: $(head -1 "$FRAG")"
[ -z "$(sed -n 2p "$FRAG")" ] && ok || bad "L1: line 2 of the fragment must be empty"
tabs=$(grep -sc $'\t\|\r' "$FRAG"); [ "$tabs" = 0 ] && ok || bad "L1: the fragment has $tabs line(s) with a tab or CR"
for st in preplan plan execute fix review lead-review; do
  txt=$(bash -c '. "$0/bin/lib/stage-iron-laws.sh" && sil_text "$1" "$0/prompts/iron-laws.d"' "$DIR" "$st")
  n=$(grep -cF "$TITLE" <<<"$txt")
  [ "$n" = 1 ] && ok || bad "L1: stage $st carries the title $n time(s), want 1"
  grep -qF 'PLAN: a plan that adds a table' <<<"$txt" && ok || bad "L1: stage $st has no PLAN line"
  grep -qF 'REVIEW: `[BLOCK schema-shape]`' <<<"$txt" && ok || bad "L1: stage $st has no REVIEW line"
done
for st in qa prodqa triage ""; do
  txt=$(bash -c '. "$0/bin/lib/stage-iron-laws.sh" && sil_text "$1" "$0/prompts/iron-laws.d"' "$DIR" "$st")
  n=$(grep -cF "$TITLE" <<<"$txt")
  [ "$n" = 0 ] && ok || bad "L1: stage '$st' carries the title $n time(s), want 0"
done

[ -r "$TOPIC" ] && ok || bad "L2: rules topic missing: $TOPIC"
n=$(grep -cF "$TITLE" "$TOPIC"); [ "$n" = 1 ] && ok || bad "L2: the topic has the title $n time(s), want 1"
grep -qF 'PLAN: a plan that adds a table or a model carries a `## Tables looked at` section' "$TOPIC" && ok || bad "L2: the topic has no PLAN line"
grep -qF 'REVIEW: `[BLOCK schema-shape]`' "$TOPIC" && ok || bad "L2: the topic has no REVIEW line"
# A topic starts with a 2-line `stages:` front matter (BH-9048): the heading is line 3.
[ "$(sed -n 1p "$TOPIC")" = 'stages: plan execute review fix lead-review' ] && ok || bad "L2: topic front matter: $(sed -n 1p "$TOPIC")"
[ "$(sed -n 3p "$TOPIC")" = '## Schema and hot files (BH-9925)' ] && ok || bad "L2: topic heading: $(sed -n 3p "$TOPIC")"
grep -qF 'the "Schema and hot files" section of ~/.claude/CLAUDE.md' "$FRAG" && ok || bad "L2: the fragment does not point to the topic section"
grep -qxF '## Schema and hot files (BH-9925)' "$DIR/rules/CLAUDE.md" && ok || bad "L2: rules/CLAUDE.md has no 'Schema and hot files' section"
n=$(grep -cF "$TITLE" "$DIR/rules/CLAUDE.md"); [ "$n" = 1 ] && ok || bad "L2: rules/CLAUDE.md has the title $n time(s), want 1"
out=$(HARNESS_TEST_SANDBOX=1 "$DIR/bin/render-rules.sh" --root "$DIR" --check 2>&1); rc=$?
[ "$rc" = 0 ] && ok || bad "L2: render-rules --check rc $rc: $out"

n=$(grep -cxF '## Iron law: schema and hot files (BH-9925)' "$DIR/CLAUDE.md"); [ "$n" = 1 ] && ok || bad "L3: root CLAUDE.md heading count $n, want 1"
n=$(grep -cF "$TITLE" "$DIR/CLAUDE.md"); [ "$n" = 1 ] && ok || bad "L3: root CLAUDE.md title count $n, want 1"
first=$(awk '/^```/{if(f){exit} f=1; next} f{print; exit}' "$DIR/CLAUDE.md")
[[ $first == 'HARNESS_TEST_SANDBOX=1 bin/verification-map-build.sh --check'* ]] && ok || bad "L3: the first fenced block is no longer the Verification Contract: $first"

for m in 'A hot file is a file that more than 1 in 5' 'lists the existing tables that it looked at' \
  'Use one audit table for every feature' 'An audit row outlives the record' 'Use one once-ledger' \
  'A setting is a row, not a column' 'has no `misc` or `other` file' 'If a new table replaces an old one' \
  'Do not add a one-to-one side table' 'Do not clone a table' 'reads a registry table with one row per table' \
  'Store each step as a row'; do
  grep -qF -- "$m" "$TOPIC" && ok || bad "L4: the topic has no marker '$m'"
  grep -qF -- "$m" "$DIR/CLAUDE.md" && ok || bad "L4: the root CLAUDE.md has no marker '$m'"
done

# ============================================================================
# G — the plan gate (the real bin/plan-gate.sh)
# ============================================================================
GATE="$DIR/bin/plan-gate.sh"
LIB="$DIR/bin/lib/plan-tables-looked.sh"
# fx <name> <body> — a valid traced plan with <body> in the middle.
fx() {
  printf '# BH-1\n\n## Tasks\n\n### Task 1 — the lane\n- VALIDATE: `bash tests/x.sh`\n- SATISFIES: "the lane runs"\n\n%s\n\n## Acceptance tests\n- tests/x.sh\n\nSIZE: S\n' "$2" > "$T/$1.md"
}
gate() { G=$(env "${@:2}" "$GATE" "$1" 2>&1); GRC=$?; }
status() { sed -n 's/^PLAN_TABLES_LOOKED_AT: //p' <<<"$G"; }

MODEL=$'```prisma\nmodel HotFile {\n  id Int @id\n}\n```'
LIST=$'## Tables looked at\n\n- job_runs: per-run rows, wrong grain'
fx g0 'Nothing about tables here.'
gate "$T/g0.md"; RC0=$GRC
[ "$(status)" = n/a ] && ok || bad "G1: a plan with no table must be n/a: $G"
fx g1 "$MODEL"$'\n\n'"$LIST"
gate "$T/g1.md"
[ "$(status)" = ok ] && ok || bad "G1: model plus list must be ok: $G"
[ "$GRC" = "$RC0" ] && ok || bad "G1: rc $GRC differs from the plan without the model ($RC0)"

fx g2 "$MODEL"
gate "$T/g2.md"
[ "$GRC" = 2 ] && ok || bad "G2: model and no list must be rc 2 (got $GRC: $G)"
want=$(grep -n '^model HotFile {' "$T/g2.md" | cut -d: -f1)
grep -qF "  UNTRACED: tables looked at — the plan adds a table (line $want) and has no '## Tables looked at' list" <<<"$G" && ok || bad "G2: the UNTRACED line with line $want: $G"
[ "$(status)" = missing ] && ok || bad "G2: status must be missing: $G"
[ "$(tail -1 <<<"$G")" = 'PLAN_TRACE: untraced' ] && ok || bad "G2: PLAN_TRACE: untraced must be last: $G"
i=0
for body in $'```sql\nCREATE TABLE IF NOT EXISTS hot_file_run (\n  id INTEGER\n);\n```' \
  '- Add a new D1 table hot_file_run for the lane.' \
  '- T1: create table jobs_x with an id column.' \
  'T2 adds a new Prisma model OnceLedger.'; do
  i=$((i+1)); fx "t$i" "$body"; gate "$T/t$i.md"
  [ "$(status)" = missing ] && [ "$GRC" = 2 ] && ok || bad "G2: trigger case $i must be missing, rc 2 (got $GRC): $body :: $G"
done

i=0
for body in 'This plan adds no new D1 table.' \
  $'```sql\nCREATE INDEX IF NOT EXISTS idx_x ON jobs(status, at);\n```' \
  $'```sql\nCREATE TEMP TABLE t AS SELECT 1;\n```' \
  'The screen shows a new sortable table on the screen.' \
  $'## Remaining slices\n\n- C2: new D1 table for the report (C2)' \
  'Tag it with the model-id class; read the model_routes row.' \
  $'## Tables looked at\n\n- a new D1 table was not needed: job_runs fits'; do
  i=$((i+1)); fx "n$i" "$body"; gate "$T/n$i.md"
  [ "$(status)" = n/a ] && ok || bad "G3: near miss $i must be n/a: $body :: $G"
  grep -q 'UNTRACED: tables looked at' <<<"$G" && bad "G3: near miss $i has a tables-looked-at UNTRACED line: $G" || ok
done

fx s1 "$MODEL"$'\n\n## Tables looked at\n\n- job_runs: per-run rows, wrong grain'
fx s2 "$MODEL"$'\n\n## Tables looked at\n\nWe looked around.\n\n## Notes\n- x'
fx s3 "$MODEL"$'\n\n### Tables looked at\n\n| table | why not |\n|---|---|\n| job_runs | wrong grain |'
fx s4 "$MODEL"$'\n\n```md\n## Tables looked at\n- job_runs: wrong grain\n```'
fx s5 "$MODEL"$'\n\n### Tables looked at\n\n| table | why not |\n|---|---|'
for c in "s1 ok" "s2 missing" "s3 ok" "s4 missing" "s5 missing"; do
  set -- $c; gate "$T/$1.md"
  [ "$(status)" = "$2" ] && ok || bad "G4: section case $1 must be $2: $G"
done

out=$(PLAN_TABLES_LOOKED_AT_ENFORCE=0 bash -c '. "$0" && tl_conf && tl_plan_check "$1"' "$LIB" "$T/g2.md"); rc=$?
[ "$rc" = 0 ] && ok || bad "G5: knob 0 must be rc 0 (got $rc): $out"
grep -q '^  NOTE: tables looked at (PLAN_TABLES_LOOKED_AT_ENFORCE=0) — ' <<<"$out" && ok || bad "G5: the NOTE line: $out"
grep -qxF 'PLAN_TABLES_LOOKED_AT: missing (not enforced, PLAN_TABLES_LOOKED_AT_ENFORCE=0)' <<<"$out" && ok || bad "G5: the not-enforced status: $out"
grep -q 'UNTRACED' <<<"$out" && bad "G5: knob 0 must print no UNTRACED line: $out" || ok
gate "$T/g2.md" PLAN_TABLES_LOOKED_AT_ENFORCE=0
[ "$(status)" = 'missing (not enforced, PLAN_TABLES_LOOKED_AT_ENFORCE=0)' ] && ok || bad "G5: the gate with knob 0: $G"

out=$(PLAN_TABLES_LOOKED_AT_ENFORCE=maybe bash -c '. "$0" && tl_conf && echo "WARN=$TL_CONF_WARN"; tl_plan_check "$1"' "$LIB" "$T/g2.md"); rc=$?
[ "$rc" = 2 ] && ok || bad "G6: knob maybe must enforce, rc 2 (got $rc): $out"
grep -q "^WARN=PLAN_TABLES_LOOKED_AT_ENFORCE='maybe' is not on/off" <<<"$out" && ok || bad "G6: TL_CONF_WARN must be set: $out"
cdef=$(jq -r '.libs[0].knobs[0].default' "$DIR/catalog/lanes.d/_lib.tables-looked-at.json")
ldef=$(bash -c '. "$0" && echo "$TL_DEFAULT_ENFORCE"' "$LIB")
[ -n "$cdef" ] && [ "$cdef" = "$ldef" ] && ok || bad "G6: catalog default '$cdef' != lib default '$ldef'"
out=$(bash -c '. "$0" && tl_plan_check "$1"' "$LIB" "$T/no-such-plan.md"); rc=$?
[ "$rc" = 0 ] && [ "$out" = 'PLAN_TABLES_LOOKED_AT: n/a' ] && ok || bad "G6: an unreadable plan must be n/a rc 0 (got $rc: $out)"

# ============================================================================
# R — the review class
# ============================================================================
blocks() { HARNESS="$1" bash -c 'unset REVIEW_LEVEL_MODE; . "$0/bin/lib/review-level.sh" || exit 9; rl_line_blocks "$1"' "$1" "$2"; }
R1LINE='- [BLOCK schema-shape] the new table hot_file_run has a writer in bin/hot-files.sh and no reader in the console or a job'
blocks "$DIR" "$R1LINE"; rc=$?
[ "$rc" = 0 ] && ok || bad "R1: a [BLOCK schema-shape] line must stand (rc $rc)"
blocks "$DIR" '- [BLOCK schema-shap] the new table hot_file_run has no reader'; rc=$?
[ "$rc" = 1 ] && ok || bad "R1: a misspelt class must not stand (rc $rc)"
blocks "$DIR" '- [BLOCK] a new table with no reader'; rc=$?
[ "$rc" = 1 ] && ok || bad "R1: an untagged line must not stand (rc $rc)"

col1=$(cut -f1 "$DIR/catalog/review-always-block.tsv" | grep -cx 'schema-shape')
[ "$col1" = 1 ] && ok || bad "R2: schema-shape is a column-1 row $col1 time(s), want 1"
for f in bin/review-prs.sh prompts/stages/review.md prompts/lead-review.md rules/topics/13-review-levels.md prompts/iron-laws.d/20261016-review-levels.md; do
  grep -q 'schema-shape' "$DIR/$f" && ok || bad "R2: $f does not name schema-shape"
done
# topic 13 has the stages: front matter and its heading (BH-9048): body from line 5.
cmp -s <(tail -n +5 "$DIR/rules/topics/13-review-levels.md") <(tail -n +3 "$DIR/prompts/iron-laws.d/20261016-review-levels.md") && ok || bad "R2: topic 13 body differs from the 20261016 fragment body"

bash -c '. "$0/bin/lib/review-disprove.sh" >/dev/null 2>&1; _dp_droppable schema-shape' "$DIR"; rc=$?
[ "$rc" = 0 ] && ok || bad "R3: _dp_droppable schema-shape rc $rc, want 0"
bash -c '. "$0/bin/lib/review-disprove.sh" >/dev/null 2>&1; _dp_droppable secret' "$DIR"; rc=$?
[ "$rc" = 1 ] && ok || bad "R3: _dp_droppable secret rc $rc, want 1"

if git -C "$DIR" rev-parse --verify -q origin/main >/dev/null; then
  base=$(git -C "$DIR" merge-base HEAD origin/main)
  nb=$(git -C "$DIR" ls-tree -r --name-only "$base" bin | grep -c 'schema-check')
  nh=$(git -C "$DIR" ls-files bin | grep -c 'schema-check'); nw=$(git -C "$DIR" ls-files --cached --others bin | grep -c 'schema-check')
  [ "$nh" = "$nb" ] && [ "$nw" -le "$nb" ] && ok || bad "R4: a schema-check script was added (base $nb, head $nh, tree $nw)"
else
  echo "R4: no origin/main ref, skipped"
fi

echo "schema-shape-law: $PASS passed, $FAIL failed"
[ "$FAIL" = 0 ]
