#!/bin/bash
# hub-load: the change is a call inside ac_cost_row_write and one inside the budget resolver, and only the real bin/agent-call.sh shows the row and the argv it produces
# tests/harness-core-cost.bh-10692-test.sh — BH-10692 (wave 3 of #10660): the
# typed cost row (harness-core/bin/hc.mjs cost-row), the shadow mode of
# HC_COST_IMPL and HC_BUDGET_IMPL, and hc.mjs shadow-report.
#
#   S1      cost-row.js holds no price literal, no env read, no clock, no file read
#   G1-G3   the registry defaults; 0 node starts by default; the knobs are fragments
#   C1      20 inputs over the real catalog: typed == cost_price_tokens
#   D       the difference table of hc_shadow_token
#   A1-A4   openrouter: a 0.01 difference, an equal result, no new file, typed
#   W1-W4   which rows are a cost case; a model with no price stays blank
#   F1-F5   no node, no CLI, rc 2, bad output, timeout: the shell value and `fail`
#   K1      TERM during an openrouter call in shadow: 1 row, 0 node starts
#   B1-B4   the budget in shadow: the shell budget is sent, the note has the verdict
#   R1 R2   the rows go through shadow-report; sub_usd still parses
#
# DRIVEN, NOT GREPPED: bin/agent-call.sh runs for real with a fake codex, grok
# and claude; the rows are read back from logs/cost.csv.
# MUTATION (D1): in ac_cost_row_write, take HC_COST_USD in shadow and A1 goes
# red; drop USD_FROM_TABLE and W1 goes red; write `eq` on a failure and F1-F5 go red.
# Run: HARNESS_TEST_SANDBOX=1 bash tests/harness-core-cost.bh-10692-test.sh
set -uo pipefail
. "$(dirname "$0")/lib/scratch.sh" || exit 1
. "$(dirname "$0")/lib/wait-for.sh" || exit 1
DIR=$(cd "$(dirname "$0")/.." && pwd)
. "$DIR/tests/lib/model-route-stub.sh" || exit 1
for tool in node jq python3 timeout pgrep; do
  command -v "$tool" >/dev/null 2>&1 || { echo "FAIL: harness-core-cost.bh-10692-test: $tool is required"; exit 1; }
done
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); }
bad() { FAIL=$((FAIL+1)); echo "FAIL: $*"; }
eq()  { if [ "$2" = "$3" ]; then ok; else bad "$1: expected '$3', got '$2'"; fi; }

# The sources this suite exercises, named by path (D41).
for SRC in "$DIR/harness-core/src/commands/cost-row.js" "$DIR/harness-core/src/commands/shadow-report.js" \
           "$DIR/harness-core/test/cost-row.test.js" "$DIR/harness-core/test/shadow-report.test.js" \
           "$DIR/harness-core/test/fixtures/cost-row-cases.js" "$DIR/harness-core/bin/hc.mjs" \
           "$DIR/bin/lib/harness-core.sh" "$DIR/bin/lib/cost-row.sh" "$DIR/bin/agent-call.sh" \
           "$DIR/catalog/lanes.d/_lib.harness-core.json" "$DIR/catalog/model-prices.json" \
           "$DIR/catalog/lanes.d/_lib.harness-core.knobs.d/HC_COST_IMPL.json" \
           "$DIR/catalog/lanes.d/_lib.harness-core.knobs.d/HC_SHADOW_DIFF_USD.json"; do
  [ -r "$SRC" ] || { echo "FAIL: harness-core-cost.bh-10692-test: missing $SRC"; exit 1; }
done
# Each case sets the HC_* env it means. CI runs this suite with
# HC_COST_IMPL=shell and typed, so the env it inherits is cleared first.
unset HC_BUDGET_IMPL HC_COST_IMPL HC_BIN HC_MODEL_PRICES HC_TIMEOUT_S HC_SHADOW_DIFF_USD MODEL_PRICES
HC="$DIR/harness-core/bin/hc.mjs"
H="$T/h"; FB="$T/fakebin"
export G="$T"   # the case group's own dir (see group)
mkdir -p "$H/bin/lib" "$H/flags" "$H/locks" "$H/logs" "$H/state" "$H/env" "$H/wt" "$H/.grok/bin" "$FB"
mrs_fixture "$H" testproj
mrs_fixture "$H" project-3

# --- S1 the module is pure ------------------------------------------------------
M="$DIR/harness-core/src/commands/cost-row.js"
grep -q 'export function run' "$M" && ok || bad "S1 cost-row.js has no run export"
CODE=$(grep -vE '^ *(//|/?\*)' "$M")
LIT=$(grep -nE '[0-9]e-[0-9]|0\.0[0-9]*[1-9]' <<<"$CODE" || true)
[ -z "$LIT" ] && ok || bad "S1 price literal in cost-row.js: $LIT"
IMP=$(grep -nE 'process\.|node:|Date|performance|Math\.random' <<<"$CODE" || true)
[ -z "$IMP" ] && ok || bad "S1 cost-row.js reads something that is not its input: $IMP"

# --- the fakes ------------------------------------------------------------------
# node: counts the starts, then runs the real one.
REALNODE=$(command -v node)
printf '#!/bin/sh\necho call >> "${G:-%s}/node-calls"\nexec "%s" "$@"\n' "$T" "$REALNODE" > "$FB/node"
calls() { if [ -f "$G/node-calls" ]; then wc -l < "$G/node-calls" | tr -d ' '; else echo 0; fi; }
SID=00000000-0000-0000-0000-00000000000c
cat > "$FB/codex" <<EOF
#!/bin/bash
echo "session id: $SID" >&2
if [ -n "\${CODEX_HOLD:-}" ]; then
  echo \$\$ > "\$G/child.pid"
  exec "$WF_HOLD" 30
fi
echo "openrouter answered"; exit "\${CODEX_EXIT:-0}"
EOF
printf '#!/bin/bash\necho "${CU_FIXTURE-1200 300 0 0}"\n' > "$H/bin/codex-usage.sh"
cat > "$H/.grok/bin/grok" <<'EOF'
#!/bin/bash
mkdir -p "$HOME/.grok/sessions/s-run"
cp "$GROK_FIXTURE" "$HOME/.grok/sessions/s-run/updates.jsonl"
echo "grok answered"
EOF
# claude: argv to $SINK, a transcript for its session (an executor turn and an
# advisor turn), then the envelope.
cat > "$FB/claude" <<'EOF'
#!/bin/bash
case " $* " in *" --help "*) printf -- '  --session-id <uuid>\n'; exit 0 ;; esac
printf '%s\n' "$@" >> "$SINK"
sid=""; prev=""
for a in "$@"; do case "$prev" in --session-id|--resume) sid="$a" ;; esac; prev="$a"; done
d="$HOME/.claude/projects/$(pwd | tr / -)"; mkdir -p "$d"
printf '{"type":"assistant","message":{"id":"m2","model":"claude-opus-5","usage":{"input_tokens":200,"output_tokens":20,"cache_read_input_tokens":0,"cache_creation_input_tokens":0,"iterations":[{"type":"message","input_tokens":200,"output_tokens":20},{"type":"advisor_message","model":"claude-fable-5-1","input_tokens":1000,"output_tokens":100,"cache_read_input_tokens":0,"cache_creation_input_tokens":0}]}}}\n' > "$d/$sid.jsonl"
printf '{"type":"result","is_error":false,"result":"ok","session_id":"%s","num_turns":1,"usage":{"input_tokens":200,"output_tokens":20},"total_cost_usd":0.0015}\n' "$sid"
EOF
printf '#!/bin/bash\necho metered\n' > "$H/bin/billing-mode.sh"
printf '#!/bin/bash\nexit 0\n' > "$H/bin/beat.sh"
printf '#!/bin/bash\nexit 0\n' > "$H/bin/alert-line.sh"
printf '#!/bin/bash\nexit 0\n' > "$H/bin/iron-law-guard.sh"
printf '#!/bin/bash\necho "test rules"\n' > "$H/bin/sync-agent-rules.sh"
chmod +x "$FB/"* "$H/bin/"*.sh "$H/.grok/bin/grok"
cat > "$T/prices.json" <<'EOF'
{"per_token": {
  "anthropic/claude-opus-5": {"prompt": 0.000005, "completion": 0.000025, "cache_read": 5e-7, "cache_write": 0.00000625},
  "claude-opus-5": {"prompt": 0.000005, "completion": 0.000025, "cache_read": 5e-7, "cache_write": 0.00000625},
  "claude-fable-5-1": {"prompt": 0.00001, "completion": 0.0001, "cache_read": 0.000001, "cache_write": 0.0000125},
  "grok-4.6": {"prompt": 0.000002, "completion": 0.000006, "cache_read": 5e-7, "cache_write": null, "cliff_tokens": 200000}
}}
EOF
echo '{"per_token": {"some-other-model": {"prompt": 0.000005, "completion": 0.000025}}}' > "$T/prices-none.json"
echo '{"lanes":[{"stage":"execute","project":"project-3","ceiling_tokens":8000000}]}' > "$T/budgets.json"
"$DIR/bin/lanes-build.sh" --root "$DIR" --to "$T/lanes.json" >/dev/null 2>&1 || bad "setup: lanes-build.sh could not compose the registry"
# --- G1 G3 the composed registry ------------------------------------------------------------
REG="$T/lanes.json"
knob() { jq -r --arg e "$1" '.libs[] | select(.id=="harness-core") | .knobs[] | select(.env==$e) | .default' "$REG"; }
eq "G1 HC_COST_IMPL default" "$(knob HC_COST_IMPL)" shell
eq "G1 HC_BUDGET_IMPL default" "$(knob HC_BUDGET_IMPL)" shell
eq "G1 HC_SHADOW_DIFF_USD default" "$(knob HC_SHADOW_DIFF_USD)" 0.005
INLINE=$(jq -r '.libs[] | select(.id=="harness-core") | .knobs[].env' "$DIR/catalog/lanes.d/_lib.harness-core.json" | LC_ALL=C sort | tr '\n' ' ')
eq "G3 the new knobs are fragments, not inline" "$INLINE" "HC_BUDGET_IMPL HC_TIMEOUT_S "
echo '{}' > "$T/accounts.json"
stub_cli() { printf '%s\n' "$2" > "$T/stub-$1.mjs"; echo "$T/stub-$1.mjs"; }
OFF=$(stub_cli off "process.stdout.write('{\"cost_usd\":\"0.023500\"}')")

# ac <stage> <project> <model> [ENV=VAL ...] — one real agent-call, fresh ledger.
ac() {
  local st="$1" pj="$2" m="$3"; shift 3
  rm -f "$H/logs/cost.csv" "$H/logs/harness-core.log" "$G/node-calls" "$G/child.pid"
  scratch_rm "$H/.claude"; scratch_rm "$H/.grok/sessions"; : > "$G/sink"
  # Written per call: a slow run must not outlive the cache and add a miss marker.
  jq -n --argjson fa "$(date -u +%s)" '{fetched_at:$fa,values:{"advisor.project-3":"fable"},seeded:{}}' > "$H/state/settings-cache.json"
  ( cd "$H/wt" || exit 9
    exec env -u ACCOUNT_ROUTING -u RUNNER_EVAL_FALLBACK -u FIREWORKS_API_KEY -u XAI_API_KEY -u GROK_CODE_XAI_API_KEY \
      -u OPENROUTER_API_KEY -u CLAUDE_CODE_OAUTH_TOKEN -u ANTHROPIC_API_KEY -u CODEX_API_KEY -u OPENAI_API_KEY \
      -u HARNESS_SECRET -u CLAUDE_CONFIG_DIR -u LANE_GATE_DISABLE -u AGENT_CALL_ROW_NOTE -u AGENT_CALL_BUDGET_USD \
      -u HARNESS_TICKET -u AGENT_CALL_TICKET -u CODEX_HOLD -u AGENT_SYSTEM_APPEND -u AGENT_CALL_NO_TOOLS \
      PATH="$FB:$PATH" HARNESS="$H" HOME="$H" SINK="$G/sink" JOBS_URL='' HUB_BUILD_OK=1 \
      LADDER_BACKOFF_SECS=0 LADDER_TIER2_GROK=0 LADDER_SAME_RETRIES=0 LANE_REGISTRY="$T/lanes.json" \
      AUTH_ACCOUNTS_CATALOG="$T/accounts.json" MODEL_PRICES="$T/prices.json" CONTEXT_BUDGETS="$T/budgets.json" \
      HC_BIN="$HC" HC_MODEL_PRICES="$DIR/catalog/model-prices.json" HC_TIMEOUT_S=60 "$@" \
      bash "$DIR/bin/agent-call.sh" "$st" "$pj" "$m" 600 "$H/out.txt" hello >/dev/null 2>&1 )
}
or()     { ac eval testproj claude-opus-5 RUNNER_EVAL=openrouter AGENT_CALL_RUNNERS=openrouter OPENROUTER_API_KEY=sk-or-fixture OPENROUTER_FALLBACK=always "$@"; }
grok()   { ac triage testproj grok-4.6 RUNNER_TRIAGE=grok RUNNER_TRIAGE_FALLBACK=grok "$@"; }
claude() { ac execute project-3 claude-opus-5 RUNNER_EXECUTE=claude RUNNER_EXECUTE_FALLBACK=none "$@"; }
nrows() { awk -F, '$1 != "ts" && NF > 1' "$H/logs/cost.csv" 2>/dev/null | grep -c . || true; }
# c <header-name> [stage] — one field of the last row (of that stage), by name.
c() {
  awk -F, -v name="$1" -v st="${2:-}" 'NR==1{for(i=1;i<=NF;i++){ if($i==name) k=i; if($i=="stage") s=i } next}
    (st=="" || $s==st){v=$k} END{print v}' "$H/logs/cost.csv" 2>/dev/null
}
# n <pattern> [stage] — how many note tokens match.
n() { c note "${2:-}" | tr ';' '\n' | grep -cE "$1" || true; }

# group <name> <function> — runs the cases of one function in a subshell with its
# own copy of the root, so the groups share no ledger. At most one group per CPU
# runs at a time.
GROUPS_RUN=""; MAXJ=$(nproc 2>/dev/null || echo 2)
group() {
  GROUPS_RUN="$GROUPS_RUN $1"
  while [ "$(jobs -rp | wc -l)" -ge "$MAXJ" ]; do wait -n; done
  ( PASS=0; FAIL=0; export G="$T/g-$1"; mkdir -p "$G"; cp -a "$H" "$G/h"; H="$G/h"
    "$2"
    echo "$PASS $FAIL" > "$G/counts" ) > "$T/g-$1.log" 2>&1 &
}

# --- the lib alone: C1 and D ------------------------------------------------------
g_lib() {
  export HARNESS="$H" HC_BIN="$HC" PATH="$FB:$PATH" MODEL_PRICES="$DIR/catalog/model-prices.json" HC_TIMEOUT_S=60
  . "$DIR/bin/lib/cost-row.sh" || exit 1
  . "$DIR/bin/lib/harness-core.sh" || exit 1
  rm -f "$G/node-calls"
  while IFS='|' read -r m i o cr cw ttl; do
    S=$(cost_price_tokens "$m" "$i" "$o" "$cr" "$cw" "$ttl")
    hc_cost_apply "$m" "$i" "$o" "$cr" "$cw" "$ttl" "$S" subscription
    awk -v a="$S" -v b="$HC_COST_USD" 'BEGIN{d=a-b; if(d<0)d=-d; exit !(a!="" && b!="" && d<=0.0000011)}' \
      && ok || bad "C1 $m $i/$o/$cr/$cw/$ttl: shell '$S' typed '$HC_COST_USD'"
    eq "C1 $m $i token" "$HC_COST_TOKEN" hc_cost:eq
  done <<'EOF'
claude-opus-5|1200|300|0|0|
claude-opus-5|1|0|0|0|
claude-opus-5|812345|65432|7654321|234567|5m
claude-opus-5|812345|65432|7654321|234567|1h
claude-opus-5|812345|65432|7654321|234567|mixed
claude-opus-5-5|250000000|1|1|1|
claude-sonnet-5|33333|777|123457|999|1h
claude-haiku-5-5|7|3|11|13|
claude-haiku-4-5|99999|1001|0|55555|1h
claude-fable-5-1|4321|1234|987654|43210|5m
gpt-6-astra|500000|20000|400000|0|
gpt-5.6-sol|654321|4321|600001||
gpt-5.2-codex|402118|11003|128044|2011|
grok-4.6|150000|4000|50000||
grok-4.6|150001|4000|50000||
grok-4.7|8051080|78236|7067136||
google/gemini-3.7-flash|777777|8888|99999|123456|
accounts/fireworks/models/glm-5p2|1000001|2003|3000005||
deepseek/deepseek-v4-flash|1234567|7654|321||
x-ai/grok-4.7||12|||
EOF
  eq "C1 the CLI ran once per input" "$(calls)" 20

  t() { eq "D cost '$1' vs '$2'" "$(hc_shadow_token cost "$1" "$2")" "$3"; }
  t 0.013500 0.023500 hc_cost:diff:typed=0.023500
  t 1.000000 1.005001 hc_cost:diff:typed=1.005001
  t 1.005001 1.000000 hc_cost:diff:typed=1.000000
  t "" 0.013500 hc_cost:diff:typed=0.013500
  t 0.013500 0.013500 hc_cost:eq
  t 1.000000 1.005000 hc_cost:eq
  t "" "" hc_cost:eq
  eq "D budget over"  "$(hc_shadow_token budget 52.50 52.51 cap=2000000:floor=25)" hc_budget:diff:shell=52.50:typed=52.51:cap=2000000:floor=25
  eq "D budget float noise" "$(hc_shadow_token budget 52.50 52.505 cap=1:floor=25)" hc_budget:eq
  eq "D a wider threshold row" "$(HC_SHADOW_DIFF_USD=0.02 hc_shadow_token cost 0.013500 0.023500)" hc_cost:eq
  eq "D threshold 0" "$(HC_SHADOW_DIFF_USD=0 hc_shadow_token cost 1.000000 1.000001)" hc_cost:diff:typed=1.000001
  for v in abc -1 1e9 ""; do
    eq "D a bad threshold '$v' is 0.005" "$(HC_SHADOW_DIFF_USD="$v" hc_shadow_token cost 0.013500 0.023500)" hc_cost:diff:typed=0.023500
  done
  eq "D front: no sub_usd" "$(hc_note_front 'price_v:3' hc_cost:eq)" 'hc_cost:eq;price_v:3'
  eq "D front: an empty note" "$(hc_note_front '' hc_cost:eq)" hc_cost:eq
  eq "D front: sub_usd stays first" "$(hc_note_front 'sub_usd:0.1;price_v:3' hc_budget:eq)" 'sub_usd:0.1;hc_budget:eq;price_v:3'
  eq "D front: sub_usd alone" "$(hc_note_front 'sub_usd:0.1' hc_budget:eq)" 'sub_usd:0.1;hc_budget:eq'
  i=0
  for body in '{"cost_usd":""}' '{"cost_usd":"NaN"}' '{"cost_usd":"-1.000000"}' '{"cost_usd":"1e3"}' '{"cost_usd":0.0135}' '{"cost_usd":null}' '0.013500' ''; do
    i=$((i+1)); B=$(stub_cli "bad$i" "process.stdout.write('$body')")
    HC_BIN="$B" hc_cost_apply claude-opus-5 1200 300 0 0 "" 0.013500 metered
    eq "F4 body '$body'" "$HC_COST_USD|$HC_COST_TOKEN" "|hc_cost:fail:bad-output"
  done
  # A missing price is an answer only when the shell found none either.
  hc_cost_apply no-such-model 1 1 0 0 "" "" metered
  eq "D no price on both sides" "$HC_COST_USD|$HC_COST_TOKEN" "|hc_cost:eq"
  hc_cost_apply no-such-model 1 1 0 0 "" 0.100000 metered
  eq "D a shell price and no typed price is a failure" "$HC_COST_USD|$HC_COST_TOKEN" "|hc_cost:fail:rc=2"
  hc_cost_apply claude-opus-5 1.5 1 0 0 "" "" metered
  eq "D a bad count is a failure, not a missing price" "$HC_COST_USD|$HC_COST_TOKEN" "|hc_cost:fail:rc=2"
  # No table at all is could-not-run, not a verdict; no root and no HC_BIN is no CLI.
  MODEL_PRICES="$T/absent.json" hc_cost_apply claude-opus-5 1 1 0 0 "" 0.1 metered
  eq "D no table" "$HC_COST_USD|$HC_COST_TOKEN" "|hc_cost:fail:no-table"
  unset HARNESS HC_BIN H
  hc_cost_apply claude-opus-5 1 1 0 0 "" 0.1 metered
  eq "D no root" "$HC_COST_USD|$HC_COST_TOKEN" "|hc_cost:fail:no-cli"
}

# --- G2 the default starts no node -------------------------------------------------
g_a() {
or; eq "G2 rc" "$?" 0
eq "G2 node starts by default" "$(calls)" 0
eq "G2 the shell price" "$(c cost_usd)" 0.013500
eq "G2 no hc_ token" "$(n '^hc_')" 0
FILES_SHELL=$(cd "$H" && find . -type f | LC_ALL=C sort)
or HC_COST_IMPL=Typed; eq "G2 any other value is shell" "$(calls)|$(c cost_usd)" "0|0.013500"

# --- A1-A4 openrouter ----------------------------------------------------------------
or HC_COST_IMPL=shadow HC_BIN="$OFF"; eq "A1 rc" "$?" 0
eq "A1 1 row" "$(nrows)" 1
eq "A1 the shell value is on the row" "$(c cost_usd)" 0.013500
eq "A1 exactly 1 difference" "$(n '^hc_cost:diff:typed=0\.023500$')|$(n '^hc_')" "1|1"
tail -1 "$H/logs/cost.csv" > "$T/row-a1"; head -1 "$H/logs/cost.csv" > "$T/row-hdr"
or HC_COST_IMPL=shadow
eq "A2 the shell value is on the row" "$(c cost_usd)" 0.013500
eq "A2 1 case, 0 differences" "$(n '^hc_cost:eq$')|$(n '^hc_')" "1|1"
eq "A2 1 node start" "$(calls)" 1
tail -1 "$H/logs/cost.csv" > "$T/row-a2"
eq "A3 a shadow run makes no new file" "$(cd "$H" && find . -type f | LC_ALL=C sort)" "$FILES_SHELL"
or HC_COST_IMPL=typed HC_BIN="$OFF"
eq "A4 typed: the typed value is on the row" "$(c cost_usd)|$(n '^hc_')" "0.023500|0"
or HC_COST_IMPL=typed
eq "A4 typed with the real CLI" "$(c cost_usd)|$(calls)" "0.013500|1"
[ ! -e "$H/logs/harness-core.log" ] && ok || bad "A4 a typed success must log nothing: $(cat "$H/logs/harness-core.log")"
}

# --- W1-W4 the cost case ---------------------------------------------------------------
g_w() {
printf '{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"s-1","update":{"sessionUpdate":"usage","usage":{"inputTokens":120000,"outputTokens":4000,"cachedReadTokens":50000,"costUsdTicks":500000000}}}}\n' > "$T/grok.jsonl"
grok GROK_FIXTURE="$T/grok.jsonl" HC_COST_IMPL=shadow
eq "W1 grok priced from the table is a case" "$(c runner)|$(c cost_usd)|$(n '^hc_cost:eq$')" "grok|0.289000|1"
grok GROK_FIXTURE="$T/grok.jsonl" HC_COST_IMPL=typed HC_BIN="$OFF"
eq "W1 grok typed" "$(c cost_usd)" 0.023500
grok GROK_FIXTURE="$T/grok.jsonl" HC_COST_IMPL=shadow MODEL_PRICES="$T/prices-none.json"
eq "W1b grok on the vendor's ticks is not a case" "$(c cost_usd)|$(n '^hc_')|$(calls)" "0.050000|0|0"
claude HC_COST_IMPL=shadow
eq "W2 a transcript-priced row is not a case" "$(c row_source execute)|$(n '^hc_' execute)|$(calls)" "transcript|0|0"
for impl in shadow typed; do
  or HC_COST_IMPL=$impl MODEL_PRICES="$T/prices-none.json"
  eq "W3 $impl: a model with no price stays blank" "$(c cost_usd)|$(n '^UNPRICED:no-price:')" "|1"
done
or HC_COST_IMPL=shadow MODEL_PRICES="$T/prices-none.json"
eq "W3 both sides have no price: equal" "$(n '^hc_cost:eq$')" 1
or HC_COST_IMPL=typed MODEL_PRICES="$T/prices-none.json" HC_BIN="$OFF"
eq "W3 typed never prices a row the shell left blank" "$(c cost_usd)|$(n '^UNPRICED:no-price:')" "|1"
or HC_COST_IMPL=shadow CU_FIXTURE="" CODEX_EXIT=1
eq "W4 a failed call with no tokens is not a case" "$(n '^hc_')|$(calls)" "0|0"
}

# --- F1-F5 the typed side cannot answer ------------------------------------------------------
fail_case() { # fail_case <name> <why> [ENV=VAL ...]
  local name="$1" why="$2"; shift 2
  or HC_COST_IMPL=shadow "$@"
  eq "$name shadow keeps the shell value" "$(nrows)|$(c cost_usd)" "1|0.013500"
  eq "$name shadow says fail, never eq" "$(c note | tr ';' '\n' | grep '^hc_')" "hc_cost:fail:$why"
  [ ! -e "$H/logs/harness-core.log" ] && ok || bad "$name shadow must not log"
  or HC_COST_IMPL=typed "$@"
  eq "$name typed keeps the shell value" "$(nrows)|$(c cost_usd)|$(n '^hc_')" "1|0.013500|0"
  eq "$name typed writes 1 log line" "$(grep -cF "cost-row typed failed ($why)" "$H/logs/harness-core.log" 2>/dev/null)" 1
}
g_f1() {
# F1: every tool of this PATH and no node.
mkdir -p "$T/farm"
IFS=: read -ra PDIRS <<<"$PATH"
for ((i = ${#PDIRS[@]} - 1; i >= 0; i--)); do [ -d "${PDIRS[$i]}" ] && ln -sfn "${PDIRS[$i]}"/* "$T/farm/" 2>/dev/null; done
rm -f "$T/farm/node" "$T/farm/codex" "$T/farm/claude"; cp "$FB/codex" "$T/farm/codex"
fail_case F1 no-node PATH="$T/farm"
fail_case F2 no-cli HC_BIN="$T/nope.mjs"
}
g_f2() {
fail_case F3 rc=2 HC_BIN="$(stub_cli rc2 "process.stdout.write('{\"cost_usd\":\"0.013500\"}'); process.exitCode = 2")"
fail_case F3b rc=70 HC_BIN="$(stub_cli rc70 "process.exitCode = 70")"
}
g_f3() {
fail_case F4 bad-output HC_BIN="$(stub_cli bad "process.stdout.write('{\"cost_usd\":\"0.0135\"}')")"
fail_case F5 rc=124 HC_TIMEOUT_S=1 HC_BIN="$(stub_cli slow "setTimeout(() => process.stdout.write('{\"cost_usd\":\"0.013500\"}'), 4000)")"
}

# --- K1 a killed openrouter call never waits for node ---------------------------------------------
g_k() {
( or HC_COST_IMPL=shadow CODEX_HOLD=1 ) &
KP=$!
wait_file "$G/child.pid" 120 || true
# agent-call.sh is the exec'd child of ac's subshell: find it by its argv.
AP=$(pgrep -f "^bash $DIR/bin/agent-call.sh eval testproj claude-opus-5 600 $H/out.txt hello" | head -1)
[ -n "$AP" ] && kill -TERM "$AP" 2>/dev/null
wait "$KP"; KRC=$?
eq "K1 exit" "$KRC" 143
eq "K1 1 row at the shell price" "$(nrows)|$(c rc)|$(c cost_usd)" "1|143|0.013500"
eq "K1 0 node starts, no token" "$(calls)|$(n '^hc_')" "0|0"
[ -s "$G/child.pid" ] && kill -KILL "$(cat "$G/child.pid")" 2>/dev/null
}

# --- B1-B4 the budget in shadow -----------------------------------------------------------------------
g_b() {
argv_budget() { awk 'p{print; exit} $0=="--max-budget-usd"{p=1}' "$G/sink"; }
claude; eq "B0 the shell budget" "$(argv_budget)|$(calls)" "210.00|0"
HI=$(stub_cli hi "process.stdout.write('{\"budget_usd\":\"210.01\"}')")
claude HC_BUDGET_IMPL=shadow HC_BIN="$HI"
eq "B1 the call gets the shell budget" "$(argv_budget)" 210.00
eq "B1 1 difference with its inputs" "$(c note execute | tr ';' '\n' | grep '^hc_')" "hc_budget:diff:shell=210.00:typed=210.01:cap=8000000:floor=150"
eq "B1 1 node start" "$(calls)" 1
c note execute > "$T/note-b1"
eq "B3 the advisor row is there, with no budget token" "$(c model execute-advisor)|$(n '^hc_' execute-advisor)" "claude-fable-5-1|0"
claude HC_BUDGET_IMPL=shadow
eq "B2 equal budgets" "$(argv_budget)|$(c note execute | tr ';' '\n' | grep '^hc_')" "210.00|hc_budget:eq"
claude HC_BUDGET_IMPL=shadow HC_BIN="$T/nope.mjs"
eq "B4 a failed typed budget says fail" "$(argv_budget)|$(c note execute | tr ';' '\n' | grep '^hc_')" "210.00|hc_budget:fail:no-cli"
[ ! -e "$H/logs/harness-core.log" ] && ok || bad "B4 shadow must not log"
echo '{"lanes":[]}' > "$T/budgets-empty.json"
claude HC_BUDGET_IMPL=shadow CONTEXT_BUDGETS="$T/budgets-empty.json"
eq "B5 no manifest cap: no case" "$(c runner execute)|$(n '^hc_' execute)|$(calls)" "claude|0|0"
claude HC_BUDGET_IMPL=shadow AGENT_CALL_BUDGET_USD=7
eq "B5b an env budget is not a case" "$(argv_budget)|$(n '^hc_' execute)|$(calls)" "7|0|0"
}

group lib g_lib; group a g_a; group w g_w; group f1 g_f1; group f2 g_f2; group f3 g_f3; group k g_k; group b g_b
wait
for g in $GROUPS_RUN; do
  cat "$T/g-$g.log"
  if [ -s "$T/g-$g/counts" ]; then read -r p f < "$T/g-$g/counts"; PASS=$((PASS+p)); FAIL=$((FAIL+f)); else bad "group $g did not finish"; fi
done

# --- R1 R2 the readers -------------------------------------------------------------------------------------
cat "$T/row-hdr" "$T/row-a1" "$T/row-a2" | python3 -c '
import csv, json, sys
print(json.dumps({"cost_rows": [{k: (v if v != "" else None) for k, v in r.items()} for r in csv.DictReader(sys.stdin)]}))' > "$T/rows.json"
R=$(node "$HC" shadow-report < "$T/rows.json"); eq "R1 rc" "$?" 0
eq "R1 the real rows in the report" \
  "$(jq -r '[.rows,.cases,.differences,.failed,.unreadable,.largest_difference_usd,(.largest|length),.largest[0].inputs.model,.largest[0].inputs.input_tokens]|map(tostring)|join("|")' <<<"$R")" \
  "2|2|1|0|0|0.010000|1|anthropic/claude-opus-5|1200"
NOTE_B1=$(cat "$T/note-b1" 2>/dev/null)
SUB=$(cd "$DIR/bin" && python3 -c 'import sys, dora_subagent; print(dora_subagent.parse_sub_usd(sys.argv[1]))' "$NOTE_B1" 2>&1)
case "$NOTE_B1" in "sub_usd:"*";hc_budget:"*) ok ;; *) bad "R2 the note must start with sub_usd, then the budget token: '$NOTE_B1'" ;; esac
eq "R2 sub_usd still parses" "$SUB" 0.0

echo "harness-core-cost.bh-10692-test: $PASS passed, $FAIL failed"
[ "$FAIL" = 0 ]
