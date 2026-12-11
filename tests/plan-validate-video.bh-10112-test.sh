#!/bin/bash
# tests/plan-validate-video.bh-10112-test.sh — the video point check (BH-10112 T4).
#
# bin/lib/plan-validate.py --video-points <video-context.json> --plan-file <plan.md>
# reads every point id of the context and the plan's `## Video points` table,
# and fails a plan that leaves a point unmapped. bin/plan-gate.sh runs it when
# PLAN_GATE_VIDEO names a readable file and refuses the plan (rc 2).
#   V1  one point unmapped: rc 1, VPMISS V1-P3
#   V2  all 4 mapped (task ids, not in this ticket, overridden): rc 0, VPOK 4
#   V3  an id twice: VPDUP, last row wins, pass
#   V4  `not in this ticket:` with nothing after it: fail
#   V5  a task id that is not in the plan (T99): VPBAD
#   V6  a `### Video points` heading is read
#   V7  no Video points section: VPMISS for every id
#   V8  a context with no points: VPOK 0
#   G1  plan-gate with PLAN_GATE_VIDEO refuses V1's plan, names V1-P3
#   G2  plan-gate with PLAN_GATE_VIDEO passes V2's plan
#   G3  plan-gate with no PLAN_GATE_VIDEO (or an unreadable one) is unchanged
#   G4  the real `# >>> plan gate` block of bin/lib/rb/plan.sh with a stub CC:
#       V1's plan gets one repair pass whose prompt names V1-P3 and the
#       `## Video points` table (vpp_repair_note), then the build continues
# The context comes from the real writer, bin/ticket-video-context.sh.
# Run: HARNESS_TEST_SANDBOX=1 bash tests/plan-validate-video.bh-10112-test.sh
set -uo pipefail
. "$(dirname "$0")/lib/scratch.sh" || exit 1
DIR=$(cd "$(dirname "$0")/.." && pwd)
. "$DIR/tests/lib/rb-all.sh" || exit 1
PV="$DIR/bin/lib/plan-validate.py"
PG="$DIR/bin/plan-gate.sh"
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); }
bad() { FAIL=$((FAIL+1)); echo "FAIL: $1"; }
eq()  { if [ "$2" = "$3" ]; then ok; else bad "$1: expected '$3', got '$2'"; fi; }
has() { if grep -qF -- "$3" <<<"$2"; then ok; else bad "$1: '$3' not in: $2"; fi; }
hasnt() { if grep -qF -- "$3" <<<"$2"; then bad "$1: '$3' must not be in: $2"; else ok; fi; }

HARNESS="$T" bash "$DIR/bin/ticket-video-context.sh" x-os FX-1 \
  --json-in "$DIR/tests/fixtures/video/bh-10112/board-ticket.json" --no-fallback > "$T/vc.json" 2>/dev/null
eq "writer gives 4 points" "$(jq -r '[.videos[].points[].id] | join(" ")' "$T/vc.json" 2>/dev/null)" "V1-P1 V1-P2 V1-P3 V2-P1"

# plan <file> <video-points-section> — a plan the gate otherwise accepts.
plan() {
  cat > "$1" <<EOF
# Fixture plan

## Tasks

### T1. Members list
Do the list.
VALIDATE: bash tests/x-test.sh passes
SATISFIES: Scope 1 "members list"

### T2. Sort
Do the sort.
VALIDATE: bash tests/y-test.sh passes
SATISFIES: Scope 2 "sort"

$2
EOF
}
pv() { python3 -I "$PV" --video-points "$T/vc.json" --plan-file "$1"; }

# V1 — V1-P3 has no row.
plan "$T/p1.md" "## Video points

| id | mapping |
|---|---|
| V1-P1 | T1 |
| V1-P2 | T2 |
| V2-P1 | T1 |"
out=$(pv "$T/p1.md"); rc=$?
eq "V1 rc" "$rc" 1
has "V1 miss" "$out" "VPMISS V1-P3"
hasnt "V1 no ok" "$out" "VPOK"

# V2 — all four mapped.
plan "$T/p2.md" "## Video points

| id | mapping | note |
|---|---|---|
| V1-P1 | T1 | list |
| V1-P2 | T1, T2 | sort |
| V1-P3 | not in this ticket: billing board | |
| V2-P1 | overridden by the written spec: \"Keep the button copy\" | |"
out=$(pv "$T/p2.md"); rc=$?
eq "V2 rc" "$rc" 0
has "V2 ok" "$out" "VPOK 4"
hasnt "V2 no miss" "$out" "VPMISS"

# V3 — V1-P1 twice, last row wins.
plan "$T/p3.md" "## Video points

| id | mapping |
|---|---|
| V1-P1 | T99 |
| V1-P1 | T1 |
| V1-P2 | T2 |
| V1-P3 | T2 |
| V2-P1 | T1 |"
out=$(pv "$T/p3.md"); rc=$?
eq "V3 rc" "$rc" 0
has "V3 dup" "$out" "VPDUP V1-P1"
has "V3 ok" "$out" "VPOK 4"

# V4 — empty reason after `not in this ticket:`.
plan "$T/p4.md" "## Video points

| id | mapping |
|---|---|
| V1-P1 | T1 |
| V1-P2 | T2 |
| V1-P3 | not in this ticket: |
| V2-P1 | T1 |"
out=$(pv "$T/p4.md"); rc=$?
eq "V4 rc" "$rc" 1
has "V4 bad" "$out" "VPBAD V1-P3"

# V5 — T99 is no task in this plan.
plan "$T/p5.md" "## Video points

| id | mapping |
|---|---|
| V1-P1 | T1 |
| V1-P2 | T99 |
| V1-P3 | T2 |
| V2-P1 | T1 |"
out=$(pv "$T/p5.md"); rc=$?
eq "V5 rc" "$rc" 1
has "V5 bad" "$out" "VPBAD V1-P2"

# V6 — a level-3 heading.
plan "$T/p6.md" "### Video points

| id | mapping |
|---|---|
| V1-P1 | T1 |
| V1-P2 | T2 |
| V1-P3 | T2 |
| V2-P1 | T1 |"
out=$(pv "$T/p6.md"); rc=$?
eq "V6 rc" "$rc" 0
has "V6 ok" "$out" "VPOK 4"

# V7 — no section at all; a table inside a fence does not count either.
plan "$T/p7.md" '```
| V1-P1 | T1 |
```'
out=$(pv "$T/p7.md"); rc=$?
eq "V7 rc" "$rc" 1
for id in V1-P1 V1-P2 V1-P3 V2-P1; do has "V7 miss $id" "$out" "VPMISS $id"; done

# V8 — a context with no points.
jq '.videos |= map(.points = [])' "$T/vc.json" > "$T/vc0.json"
out=$(python3 -I "$PV" --video-points "$T/vc0.json" --plan-file "$T/p7.md"); rc=$?
eq "V8 rc" "$rc" 0
has "V8 ok" "$out" "VPOK 0"

# V9 — an unreadable context is rc 2.
python3 -I "$PV" --video-points "$T/nope.json" --plan-file "$T/p2.md" >/dev/null 2>&1; rc=$?
eq "V9 rc" "$rc" 2

# G1 — the gate refuses p1.
out=$(PLAN_GATE_VIDEO="$T/vc.json" bash "$PG" "$T/p1.md"); rc=$?
eq "G1 rc" "$rc" 2
has "G1 miss" "$out" "PLAN_VIDEO_POINTS: miss"
has "G1 untraced" "$out" "UNTRACED: video point — V1-P3"
has "G1 trace" "$out" "PLAN_TRACE: untraced"

# G2 — the gate passes p2.
out=$(PLAN_GATE_VIDEO="$T/vc.json" bash "$PG" "$T/p2.md"); rc=$?
eq "G2 rc" "$rc" 0
has "G2 ok" "$out" "PLAN_VIDEO_POINTS: ok (4 points)"
has "G2 trace" "$out" "PLAN_TRACE: ok"

# G3 — no PLAN_GATE_VIDEO: no line, same bytes as an unreadable path.
a=$(env -u PLAN_GATE_VIDEO bash "$PG" "$T/p1.md"); rca=$?
b=$(PLAN_GATE_VIDEO="$T/nonexistent.json" bash "$PG" "$T/p1.md"); rcb=$?
eq "G3 rc unset" "$rca" 0
eq "G3 rc unreadable" "$rcb" 0
eq "G3 same bytes" "$a" "$b"
hasnt "G3 no line" "$a" "PLAN_VIDEO_POINTS"

# G4 — the plan stage's repair pass carries the video note.
H="$T/h"; mkdir -p "$H/state" "$H/logs"
scratch_install_closure bin/plan-gate.sh "$H" >/dev/null || bad "G4 setup: plan-gate closure install"
scratch_install_closure bin/lib/video-points-prompt.sh "$H" >/dev/null || bad "G4 setup: video-points-prompt closure install"
scratch_install_closure bin/lib/plan-validate.py "$H" >/dev/null || bad "G4 setup: plan-validate.py install"
HARNESS_TEST_SANDBOX=1 "$DIR/bin/lanes-build.sh" --root "$DIR" > "$T/lanes.json" 2>/dev/null || bad "G4 setup: lanes registry"
RB_ALL=$(rb_all "$DIR" "$T/run-build.all.sh")
awk '/^# >>> plan gate$/{f=1;next} /^# <<< plan gate$/{exit} f' "$RB_ALL" > "$T/pgblock.sh"
grep -q 'vpp_repair_note' "$T/pgblock.sh" && ok || bad "G4 setup: the plan gate block calls vpp_repair_note"
cat > "$T/drive.sh" <<'EOS'
set -uo pipefail
STAMP() { echo TS; }
RESULT() { echo "RESULT=$*"; }
BB() { :; }
CC() { printf '%s\n' "$5" >> "$CCLOG"; cp "$REPAIRED" "$BUILD/plan.md"; printf 'stub repair\n' > "$4"; }
. "$PGBLOCK"
echo CONTINUED
EOS
rm -rf "$T/b"; mkdir -p "$T/b"; cp "$T/p1.md" "$T/b/plan.md"; cp "$T/vc.json" "$T/b/video-context.json"
printf '{"body":"fixture"}\n' > "$T/b/ticket-meta.json"; : > "$T/cc.log"
o=$(env HARNESS="$H" BUILD="$T/b" PROJECT=x-os KEY=FX-1 TICKET=1 PLAN_MODEL=stub-model LANE_REGISTRY="$T/lanes.json" \
      ALERTS="$H/logs/ALERTS.log" CCLOG="$T/cc.log" PGBLOCK="$T/pgblock.sh" REPAIRED="$T/p2.md" bash "$T/drive.sh" 2>&1)
has "G4 the build continues" "$o" "CONTINUED"
eq "G4 one repair session" "$(grep -c 'Repair the plan' "$T/cc.log")" 1
has "G4 the repair prompt names the point" "$(cat "$T/cc.log")" "client video points: V1-P3."
has "G4 the repair prompt names the table" "$(cat "$T/cc.log")" "'## Video points' table"
has "G4 the second gate run passes the points" "$(cat "$T/b/plan-gate.txt")" "PLAN_VIDEO_POINTS: ok (4 points)"

echo "plan-validate-video: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
