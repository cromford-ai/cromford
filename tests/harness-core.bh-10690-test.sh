#!/bin/bash
# hub-load: reads bin/agent-call.sh only to awk-extract the real _budget_for body (as tests/outcome-contracts-test.sh does) and greps the harness-core copy line in bin/harness-sync.sh; no hub script runs
# tests/harness-core.bh-10690-test.sh — BH-10690 (wave 1 of #10660): the
# harness-core package, its CLI bin/hc.mjs, and the opt-in typed path inside
# _budget_for (HC_BUDGET_IMPL=typed, default shell).
#
#   S1  package shape, then node --test over harness-core/test/*.test.js
#       (fails on 0 passed or any skipped)
#   S2  the CLI missing: the shell result plus exactly 1 log line (no-cli);
#       S2b no node on PATH: the shell result plus 1 line (no-node)
#   S3  equality: for 3 fixed lanes, typed == shell == the hardcoded value
#   S4  the knob gate: only the exact value `typed` spawns node
#   S5  bad answers from the CLI: each prints the shell result, never "", and
#       writes 1 log line
#   S6  the registry default is shell, HC_TIMEOUT_S default matches the code
#   S7  harness-sync's copy line copies harness-core/ without node_modules/
#   S8  no price literal in budget-for.js; no basis block -> no-prices fallback
#   S9  the rendered CI workflow runs the package checks and the 2x loop
#
# _budget_for is the REAL function, extracted from bin/agent-call.sh with the
# same awk as tests/outcome-contracts-test.sh, and it runs the REAL CLI.
# Run: HARNESS_TEST_SANDBOX=1 bash tests/harness-core.bh-10690-test.sh   (exit 0 = pass)
set -uo pipefail
. "$(dirname "$0")/lib/scratch.sh" || exit 1
DIR=$(cd "$(dirname "$0")/.." && pwd)
command -v node >/dev/null 2>&1 || { echo "harness-core.bh-10690-test: SKIPPED — node is not installed on this box"; exit 0; }
command -v jq >/dev/null 2>&1 || { echo "FAIL: harness-core.bh-10690-test: jq is required"; exit 1; }

PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); }
bad() { FAIL=$((FAIL+1)); echo "FAIL: $*"; }

# The sources this suite exercises, named by path so bin/test-impact.sh maps a
# change to any of them onto this suite (D41).
for SRC in "$DIR/harness-core/package.json" "$DIR/harness-core/package-lock.json" \
           "$DIR/harness-core/tsconfig.json" "$DIR/harness-core/tsconfig.negative.json" \
           "$DIR/harness-core/README.md" "$DIR/harness-core/bin/hc.mjs" \
           "$DIR/harness-core/src/errors.js" "$DIR/harness-core/src/cents.js" \
           "$DIR/harness-core/src/commands/budget-for.js" "$DIR/harness-core/src/commands/cost-row.js" \
           "$DIR/harness-core/src/commands/classify.js" \
           "$DIR/harness-core/test/budget-for.test.js" "$DIR/harness-core/test/cli.test.js" \
           "$DIR/harness-core/test/cents.test.js" "$DIR/harness-core/test/fixtures/budget-for-cases.js" \
           "$DIR/harness-core/test/typecheck-negative.mjs" "$DIR/harness-core/test/typecheck-negative/bad-fixture.js" \
           "$DIR/catalog/lanes.d/_lib.harness-core.json" "$DIR/catalog/model-prices.json" \
           "$DIR/bin/agent-call.sh" "$DIR/bin/harness-sync.sh"; do
  [ -r "$SRC" ] || { echo "FAIL: harness-core.bh-10690-test: missing $SRC"; exit 1; }
done
# Each case sets the HC_* env it means. CI's 2x loop (shell, typed) also runs
# this suite, so the env it inherits is cleared first.
unset HC_BUDGET_IMPL HC_BIN HC_MODEL_PRICES HC_TIMEOUT_S
HC="$DIR/harness-core/bin/hc.mjs"
PRICES="$DIR/catalog/model-prices.json"

# --- S1 package shape + the node suite ----------------------------------------
PKG="$DIR/harness-core/package.json"
[ "$(jq -r '(.dependencies // {}) | length' "$PKG")" = 0 ] && ok || bad "S1 harness-core has runtime dependencies"
[ "$(jq -r '.devDependencies | keys | join(",")' "$PKG")" = typescript ] && ok || bad "S1 devDependencies must be typescript only"
[ "$(jq -r '.engines.node' "$PKG")" = ">=22" ] && ok || bad "S1 engines.node must be >=22"
[ "$(jq -r '.type' "$PKG")" = module ] && ok || bad "S1 type must be module"
TSC="$DIR/harness-core/tsconfig.json"
[ "$(jq -r '.compilerOptions.checkJs' "$TSC")" = true ] && ok || bad "S1 tsconfig checkJs must be true"
[ "$(jq -r '.compilerOptions.strict' "$TSC")" = true ] && ok || bad "S1 tsconfig strict must be true"
for d in src src/commands test bin; do [ -d "$DIR/harness-core/$d" ] && ok || bad "S1 missing dir harness-core/$d"; done

NLOG="$T/node.log"
( cd "$DIR/harness-core" && node --test --test-reporter=spec test/*.test.js ) >"$NLOG" 2>&1
NRC=$?
NPASS=$(sed -n 's/^[^ ]* pass \([0-9][0-9]*\)$/\1/p' "$NLOG" | tail -1)
NSKIP=$(sed -n 's/^[^ ]* skipped \([0-9][0-9]*\)$/\1/p' "$NLOG" | tail -1)
if [ "$NRC" -ne 0 ]; then cat "$NLOG"; bad "S1 node --test rc=$NRC"
elif [ -z "$NPASS" ] || [ -z "$NSKIP" ]; then cat "$NLOG"; bad "S1 no node test summary"
elif [ "$NPASS" -le 0 ]; then bad "S1 0 node tests passed"
elif [ "$NSKIP" != 0 ]; then bad "S1 $NSKIP node test(s) skipped"
else ok; fi

# --- the real _budget_for, against a fixture manifest --------------------------
awk '/^_budget_for\(\) \{/,/^\}$/' "$DIR/bin/agent-call.sh" > "$T/budget-for.sh"
grep -q 'HC_BUDGET_IMPL' "$T/budget-for.sh" \
  && ok || bad "could not extract the typed path of _budget_for from bin/agent-call.sh"
mkdir -p "$T/h/bin" "$T/h/logs" "$T/stub" "$T/nonode"
printf '#!/bin/sh\necho "$*" >> "%s/alerts.txt"\n' "$T" > "$T/h/bin/alert-line.sh"; chmod +x "$T/h/bin/alert-line.sh"
cat > "$T/budgets.json" <<'EOF'
{"lanes":[
  {"stage":"triage","project":"p1","ceiling_tokens":2000000},
  {"stage":"triage","project":"p2","ceiling_tokens":1234567},
  {"stage":"triage","project":"p3","ceiling_tokens":100000}
]}
EOF
HLOG="$T/h/logs/harness-core.log"
budget() { # budget <project>   (HC_* env from the caller)
  bash -c 'set -uo pipefail
    HARNESS="$1"; CONTEXT_BUDGETS="$2"
    . "$3"
    _budget_for triage "$4" claude' _ "$T/h" "$T/budgets.json" "$T/budget-for.sh" "$1"
}
loglines() { if [ -f "$HLOG" ]; then wc -l < "$HLOG" | tr -d ' '; else echo 0; fi; }

# --- S2 the CLI missing --------------------------------------------------------
SH=$(budget p1)
[ "$SH" = "52.50" ] && ok || bad "S2 shell result for p1 must be 52.50, got '$SH'"
L0=$(loglines)
OUT=$(HC_BUDGET_IMPL=typed HC_BIN="$T/nope.mjs" HC_MODEL_PRICES="$PRICES" budget p1)
[ "$OUT" = "$SH" ] && ok || bad "S2 CLI missing must give the shell result, got '$OUT'"
[ "$(( $(loglines) - L0 ))" = 1 ] && ok || bad "S2 CLI missing must write exactly 1 log line"
tail -1 "$HLOG" 2>/dev/null | grep -q 'budget-for typed failed (no-cli) stage=triage lane=triage/p1/claude; used shell result 52.50' \
  && ok || bad "S2 log line must name no-cli: $(tail -1 "$HLOG" 2>/dev/null)"

# S2b no node on PATH: every tool _budget_for runs, and no node.
for t in bash awk jq tr date mkdir timeout cat wc; do ln -sf "$(command -v "$t")" "$T/nonode/$t"; done
L0=$(loglines)
OUT=$(PATH="$T/nonode" HC_BUDGET_IMPL=typed HC_BIN="$HC" HC_MODEL_PRICES="$PRICES" budget p1)
[ "$OUT" = "52.50" ] && ok || bad "S2b no node must give the shell result, got '$OUT'"
[ "$(( $(loglines) - L0 ))" = 1 ] && tail -1 "$HLOG" | grep -q '(no-node)' \
  && ok || bad "S2b no node must write 1 no-node line: $(tail -1 "$HLOG" 2>/dev/null)"

# --- S3 equality, the real CLI against the real catalog ------------------------
L0=$(loglines)
for pair in p1:52.50 p2:32.41 p3:25.00; do
  p=${pair%%:*}; want=${pair#*:}
  S=$(budget "$p")
  Y=$(HC_BUDGET_IMPL=typed HC_BIN="$HC" HC_MODEL_PRICES="$PRICES" budget "$p")
  [ "$S" = "$want" ] && ok || bad "S3 $p shell '$S' != '$want'"
  [ "$Y" = "$want" ] && ok || bad "S3 $p typed '$Y' != '$want'"
done
[ "$(( $(loglines) - L0 ))" = 0 ] && ok || bad "S3 a typed success must log nothing: $(tail -3 "$HLOG")"

# --- S4 the knob gate: a stub node on PATH counts the spawns -------------------
REALNODE=$(command -v node)
printf '#!/bin/sh\necho call >> "%s/node-calls"\nexec "%s" "$@"\n' "$T" "$REALNODE" > "$T/stub/node"; chmod +x "$T/stub/node"
calls() { if [ -f "$T/node-calls" ]; then wc -l < "$T/node-calls" | tr -d ' '; else echo 0; fi; }
for v in UNSET "" shell shadow Typed "typed " 1; do
  rm -f "$T/node-calls"
  if [ "$v" = UNSET ]; then OUT=$(PATH="$T/stub:$PATH" HC_BIN="$HC" HC_MODEL_PRICES="$PRICES" budget p1)
  else OUT=$(PATH="$T/stub:$PATH" HC_BUDGET_IMPL="$v" HC_BIN="$HC" HC_MODEL_PRICES="$PRICES" budget p1); fi
  [ "$(calls)" = 0 ] && [ "$OUT" = "52.50" ] && ok || bad "S4 HC_BUDGET_IMPL='$v' must run shell only (calls=$(calls), out='$OUT')"
done
rm -f "$T/node-calls"
OUT=$(PATH="$T/stub:$PATH" HC_BUDGET_IMPL=typed HC_BIN="$HC" HC_MODEL_PRICES="$PRICES" budget p1)
[ "$(calls)" = 1 ] && [ "$OUT" = "52.50" ] && ok || bad "S4 typed must spawn node once (calls=$(calls), out='$OUT')"

# --- S5 bad answers from the CLI -----------------------------------------------
stub_cli() { # stub_cli <name> <js body>
  printf '%s\n' "$2" > "$T/stub-$1.mjs"; echo "$T/stub-$1.mjs"
}
S5_CASES=(
  "short|process.stdout.write('{\"budget_usd\":\"52.5\"}')|bad-output"
  "empty|process.stdout.write('{\"budget_usd\":\"\"}')|bad-output"
  "nan|process.stdout.write('{\"budget_usd\":\"NaN\"}')|bad-output"
  "neg|process.stdout.write('{\"budget_usd\":\"-1.00\"}')|bad-output"
  "exp|process.stdout.write('{\"budget_usd\":\"1e3\"}')|bad-output"
  "nul|process.stdout.write('{\"budget_usd\":null}')|bad-output"
  "num|process.stdout.write('{\"budget_usd\":52.5}')|bad-output"
  "errobj|process.stdout.write('{\"error\":\"x\"}')|bad-output"
  "notjson|process.stdout.write('52.50')|bad-output"
  "rc2|process.stdout.write('{\"budget_usd\":\"99.00\"}'); process.exitCode = 2|rc=2"
  "slow|setTimeout(() => process.stdout.write('{\"budget_usd\":\"99.00\"}'), 4000)|rc=124"
)
for c in "${S5_CASES[@]}"; do
  name=${c%%|*}; rest=${c#*|}; js=${rest%|*}; why=${rest##*|}
  B=$(stub_cli "$name" "$js")
  L0=$(loglines)
  OUT=$(HC_BUDGET_IMPL=typed HC_TIMEOUT_S=1 HC_BIN="$B" HC_MODEL_PRICES="$PRICES" budget p1)
  [ "$OUT" = "52.50" ] && ok || bad "S5 $name must print the shell result, got '$OUT'"
  [ "$(( $(loglines) - L0 ))" = 1 ] && ok || bad "S5 $name must write exactly 1 log line"
  tail -1 "$HLOG" | grep -qF "($why)" && ok || bad "S5 $name log must name ($why): $(tail -1 "$HLOG")"
done
# The good stub proves the stub path itself is read: a valid answer is used.
B=$(stub_cli good "process.stdout.write('{\"budget_usd\":\"99.00\"}')")
OUT=$(HC_BUDGET_IMPL=typed HC_BIN="$B" HC_MODEL_PRICES="$PRICES" budget p1)
[ "$OUT" = "99.00" ] && ok || bad "S5 a valid typed answer must be used, got '$OUT'"

# --- S6 the registry -----------------------------------------------------------
REG="$DIR/catalog/lanes.d/_lib.harness-core.json"
[ "$(jq -r '.libs[] | select(.id=="harness-core") | .knobs[] | select(.env=="HC_BUDGET_IMPL") | .default' "$REG")" = shell ] \
  && ok || bad "S6 HC_BUDGET_IMPL registry default must be shell"
TO_DEF=$(jq -r '.libs[] | select(.id=="harness-core") | .knobs[] | select(.env=="HC_TIMEOUT_S") | .default' "$REG")
[ "$TO_DEF" = 5 ] && grep -qF '${HC_TIMEOUT_S:-5}' "$DIR/bin/agent-call.sh" \
  && ok || bad "S6 HC_TIMEOUT_S registry default ($TO_DEF) must match the \${HC_TIMEOUT_S:-5} fallback"
grep -qE '^\[ "\$\{LANE_GATE_DISABLE:-0\}" = 1 \] \|\| \{ command -v lib_env_apply >/dev/null 2>&1 && lib_env_apply harness-core; \} \|\| true$' "$DIR/bin/agent-call.sh" \
  && ok || bad "S6 agent-call.sh must apply the harness-core knobs (lib_env_apply harness-core)"

# --- S7 harness-sync copies harness-core/ without node_modules/ ----------------
SYNC_LINE=$(grep -E '^\[ -d "\$CHECKOUT/harness-core" \] && rsync ' "$DIR/bin/harness-sync.sh")
if [ -z "$SYNC_LINE" ] || ! command -v rsync >/dev/null 2>&1; then
  bad "S7 no harness-core rsync line in bin/harness-sync.sh (or no rsync): '$SYNC_LINE'"
else
  mkdir -p "$T/ck/harness-core/bin" "$T/ck/harness-core/node_modules/typescript" "$T/sh"
  echo '// hc' > "$T/ck/harness-core/bin/hc.mjs"; echo x > "$T/ck/harness-core/node_modules/typescript/x"
  mkdir -p "$T/sh/harness-core/node_modules/kept"
  CHECKOUT="$T/ck" HARNESS="$T/sh" LOG="$T/sync.log" bash -c "$SYNC_LINE"
  [ -f "$T/sh/harness-core/bin/hc.mjs" ] && ok || bad "S7 harness-sync did not copy harness-core/bin/hc.mjs"
  [ ! -e "$T/sh/harness-core/node_modules/typescript" ] && ok || bad "S7 harness-sync copied node_modules/"
  [ -d "$T/sh/harness-core/node_modules/kept" ] && ok || bad "S7 --delete must keep the box's own node_modules/"
fi
# It sits before bin/ like agent-core (the reader must not be live first).
LN_HC=$(grep -nE '^\[ -d "\$CHECKOUT/harness-core" \]' "$DIR/bin/harness-sync.sh" | cut -d: -f1)
LN_BIN=$(grep -nE '^rsync -a "\$CHECKOUT/bin/" ' "$DIR/bin/harness-sync.sh" | cut -d: -f1 | head -1)
[ -n "$LN_HC" ] && [ -n "$LN_BIN" ] && [ "$LN_HC" -lt "$LN_BIN" ] && ok || bad "S7 the harness-core copy must run before bin/ (lines $LN_HC / $LN_BIN)"

# --- S8 no price literal; no basis block -> no-prices --------------------------
BF="$DIR/harness-core/src/commands/budget-for.js"
grep -q 'export function run' "$BF" && ok || bad "S8 budget-for.js has no run export (the literal check would pass on nothing)"
LIT=$(grep -v '^ *//' "$BF" | grep -v '^ *\*' | grep -nE '(^|[^0-9.])(15|75|0\.15)([^0-9]|$)')
[ -z "$LIT" ] && ok || bad "S8 price literal in budget-for.js: $LIT"
jq 'del(.budget_basis)' "$PRICES" > "$T/prices-nobasis.json"
L0=$(loglines)
OUT=$(HC_BUDGET_IMPL=typed HC_BIN="$HC" HC_MODEL_PRICES="$T/prices-nobasis.json" budget p1)
[ "$OUT" = "52.50" ] && ok || bad "S8 no basis block must give the shell result, got '$OUT'"
[ "$(( $(loglines) - L0 ))" = 1 ] && tail -1 "$HLOG" | grep -q '(no-prices)' \
  && ok || bad "S8 no basis block must write 1 no-prices line: $(tail -1 "$HLOG" 2>/dev/null)"
# The catalog basis equals the shell literals (the equality S3 relies on).
jq -e '.budget_basis.prompt_per_mtok == 15 and .budget_basis.completion_per_mtok == 75 and .budget_basis.output_share == 0.15' "$PRICES" >/dev/null \
  && ok || bad "S8 catalog budget_basis must equal the shell literals 15/75/0.15"

# --- S9 CI wiring in the rendered workflow -------------------------------------
WF="$DIR/.github/workflows/harness-ci.yml"
grep -q 'working-directory: harness-core' "$WF" && ok || bad "S9 the workflow has no harness-core step"
grep -qF 'npm run typecheck && npm test' "$WF" && ok || bad "S9 the workflow does not run npm run typecheck && npm test"
grep -qF 'grep -lw _budget_for tests/*.sh tests/mc/*.sh' "$WF" && ok || bad "S9 the workflow does not loop over the _budget_for suites"
grep -qF 'for impl in shell typed' "$WF" && grep -qF 'HC_BUDGET_IMPL=$impl' "$WF" \
  && ok || bad "S9 the workflow does not run each suite with shell and typed"

echo "harness-core.bh-10690-test: $PASS passed, $FAIL failed"
[ "$FAIL" = 0 ]
