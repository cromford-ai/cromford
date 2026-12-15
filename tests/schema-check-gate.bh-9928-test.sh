#!/bin/bash
# tests/schema-check-gate.bh-9928-test.sh — the schema check in a project build,
# bin/lib/schema-check-gate.sh (scg_gate_note) and its call in rb_execute_gates
# (bin/lib/rb/execute.sh), BH-9928.
#
#   G1  no .schema-check/config.json -> "not applicable", the script never runs
#       (a stub script that writes a marker proves it); a config.json.bak does
#       not count as a config.
#   G2  the clean fixture -> "SCHEMA CHECK: clean", $BUILD/schema-check.txt
#       holds the script's output, the knobs were applied.
#   G3  the fail fixture -> "SCHEMA CHECK: RED", [BLOCK red-build], "do not
#       re-judge" and the exact finding line.
#   G4  bin/schema-check missing -> could not run, never clean.
#   G5  a stub that runs past SCHEMA_CHECK_TIMEOUT_S=1 -> could not run (rc=124).
#   G6  50 findings with SCHEMA_CHECK_NOTE_MAX_LINES=3 -> 3 lines plus "47 more".
#   G7  the rb_execute_gates block, as tests/lib/rb-all.sh composes the
#       pipeline, sources the lib, calls scg_gate_note with the checkout and
#       $BASE, and appends SCG_NOTE to GATES_NOTE; with the lib missing it says
#       could not run.
#   G8  --base is passed through to the script.
# Run from anywhere: tests/schema-check-gate.bh-9928-test.sh   (exit 0 = all pass)
set -uo pipefail
. "$(dirname "$0")/lib/scratch.sh" || exit 1
DIR=$(cd "$(dirname "$0")/.." && pwd)
. "$DIR/tests/lib/rb-all.sh" || exit 1
. "$DIR/tests/lib/wait-for.sh" || exit 1
export WF_HOLD
LIB="$DIR/bin/lib/schema-check-gate.sh"
FX="$DIR/tests/fixtures/schema-check.bh-9928"
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); }
bad() { FAIL=$((FAIL+1)); echo "FAIL: $1"; }
[ -n "${T:-}" ] && [ -d "$T" ] || { echo "FAIL: no scratch dir"; exit 1; }

. "$LIB" || { echo "FAIL: $LIB does not source"; exit 1; }
# the knob step is lib_env_apply (bin/lib/lane-gate.sh); this stub records the id
lib_env_apply() { echo "$1" >> "$T/knobs-applied"; }
unset SCHEMA_CHECK_TIMEOUT_S SCHEMA_CHECK_NOTE_MAX_LINES

# stubh <dir> <body> — a harness tree whose bin/schema-check is a stub script
stubh() {
  mkdir -p "$1/bin"
  printf '#!/bin/bash\necho "$*" > "%s/args"\ntouch "%s/ran"\n%s\n' "$1" "$1" "$2" > "$1/bin/schema-check"
  chmod +x "$1/bin/schema-check"
}
# project <dir> [fixture] — a checkout copy (no fixture: a bare repo dir)
project() { mkdir -p "$1"; [ -z "${2:-}" ] || cp -R "$FX/$2/." "$1/"; }

# --- G1 ---------------------------------------------------------------------
stubh "$T/h1" 'echo "SCHEMA_CHECK: clean (stub)"; exit 0'
project "$T/p1"
mkdir -p "$T/b1"
HARNESS="$T/h1" BUILD="$T/b1" scg_gate_note "$T/p1" origin/main
[ "$SCG_NOTE" = "SCHEMA CHECK: not applicable to p1 (no .schema-check/config.json)" ] && [ "$SCG_RC" = na ] && ok || bad "G1 note [$SCG_NOTE] rc [$SCG_RC]"
[ ! -e "$T/h1/ran" ] && ok || bad "G1 the script ran on a project with no config"
mkdir -p "$T/p1/.schema-check"; echo '{}' > "$T/p1/.schema-check/config.json.bak"
HARNESS="$T/h1" BUILD="$T/b1" scg_gate_note "$T/p1" origin/main
[ "$SCG_RC" = na ] && [ ! -e "$T/h1/ran" ] && ok || bad "G1b a config.json.bak ran the script: [$SCG_NOTE]"

# --- G2 ---------------------------------------------------------------------
project "$T/p2" clone-suffix/pass
mkdir -p "$T/b2"; rm -f "$T/knobs-applied"
HARNESS="$DIR" BUILD="$T/b2" scg_gate_note "$T/p2" ""
case "$SCG_NOTE" in "SCHEMA CHECK: clean — SCHEMA_CHECK: clean ("*) ok ;; *) bad "G2 note [$SCG_NOTE]" ;; esac
[ "$SCG_RC" = 0 ] && grep -q '^SCHEMA_CHECK: clean' "$T/b2/schema-check.txt" && ok || bad "G2 rc [$SCG_RC] or no schema-check.txt"
[ "$(cat "$T/knobs-applied" 2>/dev/null)" = schema-check-gate ] && ok || bad "G2 knobs not applied through lib_env_apply schema-check-gate"

# --- G3 ---------------------------------------------------------------------
project "$T/p3" prefix-duplicate-index/fail
mkdir -p "$T/b3"
HARNESS="$DIR" BUILD="$T/b3" scg_gate_note "$T/p3" ""
L1=$(head -1 <<<"$SCG_NOTE")
[ "$SCG_RC" = 1 ] && case "$L1" in "SCHEMA CHECK: RED."*) true ;; *) false ;; esac && ok || bad "G3 rc [$SCG_RC] first line [$L1]"
grep -qF '[BLOCK red-build]' <<<"$L1" && grep -qF 'do not re-judge' <<<"$L1" && ok || bad "G3 the RED note lacks [BLOCK red-build] / do not re-judge: $L1"
LN=$(grep -n '@@index(\[a\])' "$T/p3/prisma/schema.prisma" | head -1 | cut -d: -f1)
grep -qx "schema-check: prefix-duplicate-index: Order: prisma/schema.prisma:$LN: index (a) is a left prefix of the index (a, b) on the same table — fix: drop this index; the longer index or unique on the same table already serves its queries" <<<"$SCG_NOTE" && ok || bad "G3 the finding line is not quoted: $SCG_NOTE"
grep -q '^schema-check: note:' <<<"$SCG_NOTE" && bad "G3 a note line is in the RED list" || ok
[ "$(tail -1 <<<"$SCG_NOTE" | cut -c1-17)" = "SCHEMA_CHECK: red" ] && ok || bad "G3 the summary line is not last: $(tail -1 <<<"$SCG_NOTE")"

# --- G4 ---------------------------------------------------------------------
mkdir -p "$T/h4/bin"
project "$T/p4" clone-suffix/pass
HARNESS="$T/h4" BUILD="$T/b2" scg_gate_note "$T/p4" origin/main
[ "$SCG_NOTE" = "SCHEMA CHECK: could not run (bin/schema-check missing on this box) — nothing was checked; do not read this as passed." ] && ok || bad "G4 note [$SCG_NOTE]"

# --- G5 ---------------------------------------------------------------------
stubh "$T/h5" 'exec "$WF_HOLD" 30'  # determinism: ok a stub that hangs; the 1 s timeout knob under test ends it, nothing waits on it
project "$T/p5" clone-suffix/pass
mkdir -p "$T/b5"
SCHEMA_CHECK_TIMEOUT_S=1 HARNESS="$T/h5" BUILD="$T/b5" scg_gate_note "$T/p5" origin/main
[ "$SCG_RC" = 124 ] && case "$SCG_NOTE" in "SCHEMA CHECK: could not run (rc=124)"*) true ;; *) false ;; esac && ok || bad "G5 rc [$SCG_RC] note [$SCG_NOTE]"
grep -q 'clean' <<<"$SCG_NOTE" && bad "G5 a timeout reads as clean" || ok

# --- G6 ---------------------------------------------------------------------
stubh "$T/h6" 'echo "schema-check: note: fixture note"; for i in $(seq 1 50); do echo "schema-check: clone-suffix: M$i: prisma/schema.prisma:$i: fixture — fix: fixture"; done; echo "SCHEMA_CHECK: red 50 finding(s) — clone-suffix(x50) (stub)"; exit 1'
project "$T/p6" clone-suffix/pass
mkdir -p "$T/b6"
SCHEMA_CHECK_NOTE_MAX_LINES=3 HARNESS="$T/h6" BUILD="$T/b6" scg_gate_note "$T/p6" origin/main
[ "$(grep -c '^schema-check: clone-suffix: ' <<<"$SCG_NOTE")" -eq 3 ] && ok || bad "G6 want 3 finding lines: $SCG_NOTE"
grep -q '^47 more (all 50 are in schema-check.txt)\.$' <<<"$SCG_NOTE" && ok || bad "G6 no '47 more' line: $SCG_NOTE"
[ "$(grep -c '^schema-check: clone-suffix: ' "$T/b6/schema-check.txt")" -eq 50 ] && ok || bad "G6 schema-check.txt does not hold all 50"

# --- G8 ---------------------------------------------------------------------
[ "$(cat "$T/h6/args")" = "--root $T/p6 --base origin/main" ] && ok || bad "G8 args [$(cat "$T/h6/args")]"

# --- G7 ---------------------------------------------------------------------
RB_ALL=$(rb_all "$DIR" "$T/run-build.all.sh")
awk '/^# --- SCHEMA CHECK \(BH-9928/{f=1} f{print} f && /SCHEMA-CHECK rc=/{exit}' "$RB_ALL" > "$T/scg-block.sh"
grep -q 'scg_gate_note \. "\$BASE"' "$T/scg-block.sh" && ok || bad "G7 the composed pipeline has no scg_gate_note call:"$'\n'"$(cat "$T/scg-block.sh")"
# the block sits inside rb_execute_gates, after the MINED CHECKS block
awk '/^rb_execute_gates\(\) \{/{g=1} g && /^# --- MINED CHECKS/{m=1} m && /^# --- SCHEMA CHECK \(BH-9928/{s=1} END{exit !s}' "$DIR/bin/lib/rb/execute.sh" && ok || bad "G7 the block is not after MINED CHECKS in rb_execute_gates"
mkdir -p "$T/h7/bin/lib" "$T/b7"
cat > "$T/h7/bin/lib/schema-check-gate.sh" <<'EOF'
scg_gate_note() { echo "$1 $2" > "$HARNESS/marker"; SCG_NOTE="SCHEMA CHECK: stub note"; SCG_RC=0; }
EOF
OUT=$(cd "$T/p2" && HARNESS="$T/h7" BUILD="$T/b7" BASE=origin/main PROJECT=fx KEY=FX-1 bash -c '
  STAMP() { echo stamp; }; GATES_NOTE="before"
  . "$1"; printf "%s" "$GATES_NOTE"' _ "$T/scg-block.sh")
[ "$(cat "$T/h7/marker" 2>/dev/null)" = ". origin/main" ] && ok || bad "G7 the stub lib was not called with (. \$BASE): [$(cat "$T/h7/marker" 2>/dev/null)]"
[ "$OUT" = $'before\nSCHEMA CHECK: stub note' ] && ok || bad "G7 GATES_NOTE [$OUT]"
grep -q 'SCHEMA-CHECK rc=0' "$T/b7/pipeline.log" && ok || bad "G7 no pipeline.log line"
mkdir -p "$T/h7b/bin/lib" "$T/b7b"
OUT=$(cd "$T/p2" && HARNESS="$T/h7b" BUILD="$T/b7b" BASE=origin/main PROJECT=fx KEY=FX-1 bash -c '
  STAMP() { echo stamp; }; GATES_NOTE="before"
  . "$1"; printf "%s" "$GATES_NOTE"' _ "$T/scg-block.sh")
grep -q '^SCHEMA CHECK: could not run (bin/lib/schema-check-gate.sh missing)' <<<"$OUT" && ok || bad "G7b a missing lib: [$OUT]"
grep -q 'SCHEMA-CHECK rc=lib-missing' "$T/b7b/pipeline.log" && ok || bad "G7b pipeline.log"

echo "schema-check-gate.bh-9928: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
