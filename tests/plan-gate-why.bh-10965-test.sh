#!/bin/bash
# tests/plan-gate-why.bh-10965-test.sh — BH-10965: PLAN_MALFORMED said
# "0 of 3 task(s) still untraced" when a side check (not the task trace) made
# bin/plan-gate.sh return rc 2. The gate now names each check that refused
# (`PLAN_REFUSED_BY:`), counts a side check's rc 2 only with its own failing
# status line, and `bin/plan-gate.sh --why <plan-gate.txt>` writes the reason.
#
# Driven: bin/plan-gate.sh as installed by scratch_install_closure, and the
# shipped `# >>> plan gate` region of bin/lib/rb/plan.sh (flattened by rb_all),
# with the model call (CC), the beat and the ledger stubbed.
#   W1-W4, W7  the gate: refusing check names, no-finding rc 2 is not counted
#   R1-R6      --why on gate outputs and on handmade / archived outputs
#   E1-E3      the plan gate region: the PLAN_MALFORMED reason names the check
#   Z1         no model call: CC is a local stub
# No network, no model call. Run from anywhere:
#   HARNESS_TEST_SANDBOX=1 bash tests/plan-gate-why.bh-10965-test.sh
set -uo pipefail
. "$(dirname "$0")/lib/scratch.sh" || exit 1
DIR=$(cd "$(dirname "$0")/.." && pwd)
. "$DIR/tests/lib/rb-all.sh" || exit 1
unset PROJECT KEY BUILD PLAN_GATE_TICKET PLAN_GATE_CONTRACTS PLAN_GATE_HOTSPOTS PLAN_GATE_PERF PLAN_GATE_MAX_LIST
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); }
bad() { FAIL=$((FAIL+1)); echo "FAIL: $1"; }

mkdir -p "$T/h/state" "$T/h/logs"
scratch_install_closure bin/plan-gate.sh "$T/h" >/dev/null || { echo "FAIL: closure install"; exit 1; }
PG="$T/h/bin/plan-gate.sh"
# The failure-mode checklist is data the gate reads beside bin/ (not in the closure).
mkdir -p "$T/h/catalog" && cp "$DIR/catalog/plan-failure-modes.tsv" "$T/h/catalog/" || { echo "FAIL: catalog copy"; exit 1; }

# ── fixtures ────────────────────────────────────────────────────────────────
TASKS='## Tasks

### T1 — first
Do the first thing.
VALIDATE: `true`
SATISFIES: item 1

### T2 — second
VALIDATE: `true`
SATISFIES: item 2

### T3 — third
VALIDATE: `true`
SATISFIES: item 3
'
printf '# Plan\n\n## Summary\n\nA docs change.\n\n%s' "$TASKS" > "$T/clean.md"
printf '# Plan\n\n## Summary\n\nEdit bin/foo.sh to print one more line.\n\n%s' "$TASKS" > "$T/fm.md"
printf '# Plan\n\n## Summary\n\nEdit bin/foo.sh to print one more line.\n\n%s\n### T4 — fourth\nVALIDATE: `true`\n' "$TASKS" > "$T/fm-untraced.md"
printf '# Plan\n\n## Summary\n\nA docs change.\n\n%s\n## Verify\n\n- `for t in tests/*.sh; do bash "$t"; done`\n' "$TASKS" > "$T/vb.md"

gate() { # gate <plan> [env...] — sets GOUT, GRC
  local p="$1"; shift
  GOUT=$(env "$@" bash "$PG" "$p" 2>&1); GRC=$?
}

# ── W: the gate ─────────────────────────────────────────────────────────────
gate "$T/clean.md"
[ "$GRC" = 0 ] && [ "$(tail -n 1 <<<"$GOUT")" = 'PLAN_TRACE: ok' ] && ! grep -q '^PLAN_REFUSED_BY:' <<<"$GOUT" && ok \
  || bad "W1 a clean traced plan: rc 0, PLAN_TRACE: ok last, no PLAN_REFUSED_BY (rc $GRC): $GOUT"

gate "$T/fm.md"; printf '%s\n' "$GOUT" > "$T/w2.txt"
[ "$GRC" = 2 ] && grep -qx 'PLAN_REFUSED_BY: failure-modes' <<<"$GOUT" && grep -qx 'PLAN_UNTRACED: 0' <<<"$GOUT" && ok \
  || bad "W2 0 untraced + failure modes gap: rc 2, PLAN_REFUSED_BY: failure-modes (rc $GRC): $GOUT"
[ "$(tail -n 1 <<<"$GOUT")" = 'PLAN_TRACE: untraced' ] && [ "$(tail -n 2 <<<"$GOUT" | head -n 1)" = 'PLAN_REFUSED_BY: failure-modes' ] && ok \
  || bad "W2 PLAN_REFUSED_BY sits just before PLAN_TRACE, which stays last: $GOUT"

gate "$T/fm-untraced.md"; printf '%s\n' "$GOUT" > "$T/w3.txt"
[ "$GRC" = 2 ] && grep -qx 'PLAN_REFUSED_BY: trace failure-modes' <<<"$GOUT" && ok \
  || bad "W3 an untraced task + failure modes gap: PLAN_REFUSED_BY: trace failure-modes (rc $GRC): $GOUT"

gate "$T/vb.md"; printf '%s\n' "$GOUT" > "$T/w4.txt"
[ "$GRC" = 2 ] && grep -qx 'PLAN_VERIFY_BUDGET: over' <<<"$GOUT" && grep -qx 'PLAN_REFUSED_BY: verify-budget' <<<"$GOUT" \
  && [ "$(tail -n 1 <<<"$GOUT")" = 'PLAN_TRACE: untraced' ] && ok \
  || bad "W4 a Verify list over budget: PLAN_REFUSED_BY: verify-budget, PLAN_TRACE last (rc $GRC): $GOUT"

# W7: a side check that returns rc 2 with no failing status line is a tool
# error, not a finding. Stub libs in a copy of the closure.
cp -a "$T/h" "$T/h7"
cat > "$T/h7/bin/lib/plan-failure-modes.sh" <<'EOS'
pfm_check() { return 2; }
EOS
GOUT=$(bash "$T/h7/bin/plan-gate.sh" "$T/fm.md" 2>&1); GRC=$?
[ "$GRC" = 0 ] && [ "$(tail -n 1 <<<"$GOUT")" = 'PLAN_TRACE: ok' ] \
  && grep -q '^  NOTE: failure-modes check returned rc 2 with no finding; not counted$' <<<"$GOUT" \
  && ! grep -q '^PLAN_REFUSED_BY:' <<<"$GOUT" && ok \
  || bad "W7 rc 2 with no finding: rc 0, PLAN_TRACE: ok, a NOTE line (rc $GRC): $GOUT"
cat > "$T/h7/bin/lib/plan-failure-modes.sh" <<'EOS'
pfm_check() { echo "PLAN_FAILURE_MODES: missing"; return 0; }
EOS
cat > "$T/h7/bin/lib/coverage-rows.sh" <<'EOS'
cr_plan_check() { echo "PLAN_COVERAGE: short (not enforced, COVERAGE_ROWS_ENFORCE=0)"; return 2; }
EOS
echo '{"body":"x"}' > "$T/tk.json"
GOUT=$(PLAN_GATE_TICKET="$T/tk.json" bash "$T/h7/bin/plan-gate.sh" "$T/fm.md" 2>&1); GRC=$?
[ "$GRC" = 0 ] && grep -q '^  NOTE: coverage check returned rc 2 with no finding; not counted$' <<<"$GOUT" \
  && ! grep -q '^PLAN_REFUSED_BY:' <<<"$GOUT" && ok \
  || bad "W7 near misses (a not-enforced status line with rc 2; a failing status with rc 0) do not refuse (rc $GRC): $GOUT"
cat > "$T/h7/bin/lib/plan-failure-modes.sh" <<'EOS'
pfm_check() { echo "PLAN_FAILURE_MODES: ok"; return 2; }
EOS
GOUT=$(bash "$T/h7/bin/plan-gate.sh" "$T/fm.md" 2>&1); GRC=$?
[ "$GRC" = 0 ] && ok || bad "W7 rc 2 with PLAN_FAILURE_MODES: ok does not refuse (rc $GRC): $GOUT"

# ── R: --why ────────────────────────────────────────────────────────────────
NOT0='(^|[^0-9])0 of [0-9]+ task'
why() { bash "$PG" --why "$1" 2>&1; }
W=$(why "$T/w2.txt")
case "$W" in "after one repair pass, the failure modes are still incomplete (decision rule, exit paths, "*) ok ;;
  *) bad "R1 --why on W2 names the failure modes and their labels: $W" ;; esac
grep -Eq "$NOT0" <<<"$W" && bad "R1 --why never says 0 of N: $W" || ok
W=$(why "$T/w3.txt")
case "$W" in "after one repair pass, 1 of 4 task(s) still untraced (T4 — fourth); the failure modes are still incomplete ("*) ok ;;
  *) bad "R2 --why on W3 names the trace and the failure modes: $W" ;; esac
W=$(why "$T/w4.txt")
[ "$W" = 'after one repair pass, the Verify list is still over budget (1 hit(s))' ] && ok || bad "R3 --why on W4: $W"

cat > "$T/r4.txt" <<'EOF'
PLAN_TASKS: 3
PLAN_UNTRACED: 0
PLAN_TRACE_LINES: validate=3 satisfies=3
  UNTRACED: spec trace — S2: no line
  UNTRACED: spec trace — S3: no line
PLAN_SPEC_TRACE: missing
  UNTRACED: coverage — '## Requirements coverage' has 3 row(s), the ticket's Scope has 4 item(s)
PLAN_COVERAGE: short
  UNTRACED: shared contract — sc-1: list it (triggered by bin/x.sh); list it under '## Shared contracts'
PLAN_CONTRACTS: unlisted
  UNTRACED: outcome replay — no 'Target metric: <id> from <n> to <n>' line
PLAN_OUTCOME_REPLAY: missing
PLAN_REFUSED_BY: spec-trace coverage shared-contracts outcome-replay
PLAN_TRACE: untraced
EOF
W=$(why "$T/r4.txt")
[ "$W" = "after one repair pass, the spec trace is still missing (2 gap(s)); the coverage table is still short (3 row(s) for 4 scope item(s)); shared contracts still unlisted (sc-1); the outcome replay is still missing (no 'Target metric: <id> from <n> to <n>' line)" ] && ok \
  || bad "R4 --why names spec trace, coverage, contracts and outcome replay: $W"

# R5: an archived output written before PLAN_REFUSED_BY existed.
grep -v '^PLAN_REFUSED_BY:' "$T/w2.txt" > "$T/r5.txt"
W=$(why "$T/r5.txt")
case "$W" in "after one repair pass, the failure modes are still incomplete ("*) ok ;; *) bad "R5 an archived output derives the check from its status line: $W" ;; esac
grep -Eq "$NOT0" <<<"$W" && bad "R5 never 0 of N: $W" || ok

printf 'PLAN_TASKS: 3\nPLAN_UNTRACED: 0\nPLAN_TRACE: untraced\n' > "$T/r6.txt"
W=$(why "$T/r6.txt")
[ "$W" = 'after one repair pass, the plan gate refused the plan (rc 2) and named no check; see plan-gate.txt' ] && ok \
  || bad "R6 nothing named: the 'named no check' text: $W"
W=$(why "$T/does-not-exist.txt"); WRC=$?
[ -z "$W" ] && [ "$WRC" = 0 ] && ok || bad "R6 an unreadable file prints nothing, rc 0 (rc $WRC): $W"
printf 'PLAN_TASKS: 0\nPLAN_UNTRACED: 0\n  UNTRACED: the whole plan — no VALIDATE and no SATISFIES lines anywhere\nPLAN_REFUSED_BY: trace\nPLAN_TRACE: untraced\n' > "$T/r6b.txt"
W=$(why "$T/r6b.txt")
[ "$W" = 'after one repair pass, the plan carries no VALIDATE/SATISFIES lines at all' ] && ok || bad "R6 no trace lines at all: $W"

# ── E: the shipped plan gate region ─────────────────────────────────────────
RB_ALL=$(rb_all "$DIR" "$T/run-build.all.sh")
awk '/^# >>> plan gate$/{f=1;next} /^# <<< plan gate$/{exit} f' "$RB_ALL" > "$T/pgblock.sh"
[ -s "$T/pgblock.sh" ] && ok || bad "E0 could not extract the plan gate region"
# Z1: the only CC in this suite is this stub; the repair leaves the plan as is.
cat > "$T/drive.sh" <<'EOS'
set -uo pipefail
STAMP() { echo TS; }
RESULT() { echo "RESULT=$*"; }
BB() { :; }
CC() { printf '%s\n' "$5" >> "$CCLOG"; printf 'stub repair\n' > "$4"; }
. "$PGBLOCK"
echo CONTINUED
EOS
drive() { # drive <plan> [env...]
  local pl="$1"; shift
  rm -rf "$T/b"; mkdir -p "$T/b"; cp "$pl" "$T/b/plan.md"
  : > "$T/cc.log"; : > "$T/h/logs/ALERTS.log"; rm -f "$T/h/state/plan-malformed.txt"
  ( env HARNESS="$T/h" BUILD="$T/b" PROJECT=widget-os KEY=WD-9 TICKET=1 PLAN_MODEL=stub-model \
        ALERTS="$T/h/logs/ALERTS.log" CCLOG="$T/cc.log" PGBLOCK="$T/pgblock.sh" "$@" bash "$T/drive.sh" 2>&1 )
}
OUT=$(drive "$T/fm.md")
R=$(grep '^RESULT=' <<<"$OUT")
case "$R" in "RESULT=PLAN_MALFORMED "*) ok ;; *) bad "E1 rc 2 twice ends PLAN_MALFORMED: $OUT" ;; esac
grep -q CONTINUED <<<"$OUT" && bad "E1 the build must not continue: $OUT" || ok
[ "$(grep -c 'Repair the plan' "$T/cc.log")" = 1 ] && ok || bad "E1 exactly one repair pass: $(cat "$T/cc.log")"
case "$R" in "RESULT=PLAN_MALFORMED after one repair pass, the failure modes are still incomplete (decision rule, "*) ok ;;
  *) bad "E2 the RESULT names the failure modes check: $R" ;; esac
grep -Eq "$NOT0" <<<"$R" && bad "E2 the RESULT never says '0 of N task(s)': $R" || ok
OUT=$(drive "$T/clean.md")
grep -q CONTINUED <<<"$OUT" && ! grep -q '^RESULT=' <<<"$OUT" && [ ! -s "$T/cc.log" ] && ok \
  || bad "E3 a clean traced plan continues with no repair session: $OUT"

# ── Z1: no model call ───────────────────────────────────────────────────────
[ "$(grep -c '^CC() {' "$0")" = 1 ] && ! grep -qE '(^|[^-])\b(claude|agent-call)[[:space:]]+-' "$0" && ok \
  || bad "Z1 the suite defines one CC stub and invokes no model CLI"

echo "plan-gate-why.bh-10965: $PASS passed, $FAIL failed"
[ "$FAIL" = 0 ]
