#!/bin/bash
# tests/stage-rules.bh-10908-test.sh — BH-10908 (slice C1 of BH-9048): the
# runtime switch between the full ~/.claude/CLAUDE.md and a stage render of
# rules/topics/ (bin/lib/stage-rules.sh, docs/STAGE-RULES.md).
#
#   R1-R14  sr_resolve decision table, one case per row of the plan's table
#   R15     cache dir cannot be made -> full cache-write-failed, no .tmp left
#   R16     cache hit runs no renderer; a topic edit renders again, 1 file left
#   K1      fresh schema.sql seeds rules.stage_render.stages = `plan review`,
#           no project .enabled row (the one .enabled row is the A/B replay's
#           stage-arm label, BH-10909); the code fallback equals the seed
#   A1      driven, knob off: the append is the iron laws only, no exclude,
#           no $OUT.rules
#   A2      driven, knob on, plan: the stage text first on the ONE append, then
#           the laws; --settings has claudeMdExcludes = [$HOME/.claude/CLAUDE.md]
#   A3      driven, knob on, execute (not listed): as A1 + `full stage-not-listed`
#   A4      driven, AGENT_SETTINGS + the guard: merged file keeps both + exclude
#   A5      the $OUT.rules line shape for a stage call
#   A6      the exclude file cannot be written: no stage text, no exclude,
#           `full exclude-failed`
#   N1      sync-agent-rules.sh render --file: header + file + footer; missing
#           file rc 1
#   N2      driven, knob on, codex: the stage text inside header and footer,
#           and no topic that only the full file has
#   N3      driven, knob off, codex: the rules stub sees `render` and nothing else
#   V0      0 vendor calls
#
# DRIVEN, NOT GREPPED: bin/agent-call.sh runs for real against a scratch HARNESS
# with fake CLIs; what the CLI was handed is read back. Each case seeds its own
# settings cache and state.
set -uo pipefail
. "$(dirname "$0")/lib/scratch.sh" || exit 1
. "$(dirname "$0")/lib/jobs-schema.sh" || exit 1
DIR=$(cd "$(dirname "$0")/.." && pwd)
. "$DIR/tests/lib/model-route-stub.sh" || exit 1
. "$DIR/bin/lib/stage-iron-laws.sh" || { echo "FAIL: bin/lib/stage-iron-laws.sh missing"; exit 1; }
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); }
bad() { FAIL=$((FAIL+1)); echo "FAIL: $1"; }
eq()  { if [ "$2" = "$3" ]; then ok; else bad "$1: expected '${3:0:200}', got '${2:0:200}'"; fi; }

# A pinned clock: the settings cache is always fresh, so no refresh is tried.
export LANE_GATE_NOW=1764400000
export VENDOR_CALL_LOG="$T/vendor-calls.log"; : > "$VENDOR_CALL_LOG"

mrs_fixture "$T" sample-project
mkdir -p "$T/bin" "$T/fakebin" "$T/flags" "$T/locks" "$T/logs" "$T/state" "$T/env" "$T/wt" "$T/builds/b1" "$T/.claude" "$T/rules" "$T/tmp"
scratch_install_closure bin/render-rules.sh "$T" >/dev/null || bad "setup: render-rules.sh closure"
cp -R "$DIR/rules/topics" "$T/rules/topics"
printf 'BOX-LOCAL-MARKER-fixture line\n' > "$T/.claude/CLAUDE.local.md"
printf 'FULL-FILE-MARKER-fixture\n' > "$T/.claude/CLAUDE.md"

# settings <json values> — the box settings cache, fresh at the pinned clock.
settings() { jq -nc --argjson v "$1" --argjson fa "$LANE_GATE_NOW" '{fetched_at:$fa,values:$v,seeded:{}}' > "$T/state/settings-cache.json"; }
ON='{"rules.stage_render.sample-project.enabled":"1","rules.stage_render.stages":"plan review"}'
reset_state() { rm -rf "$T/state/stage-rules" "$T/state/lane-gate" "$T/state/prompts"; rm -f "$T/state/settings-cache.json"; }

# resolve <stage> [project] — sr_resolve in a subshell; prints KIND|REASON|ON|FILE.
resolve() {
  ( export HARNESS="$T" HOME="$T" TMPDIR="$T/tmp"; unset H RULES_CLAUDE_DIR
    . "$DIR/bin/lib/stage-rules.sh" || exit 9
    sr_resolve "$1" "${2:-sample-project}"
    printf '%s|%s|%s|%s' "$SR_KIND" "$SR_REASON" "$SR_ON" "$SR_FILE" )
}
kind_reason() { local r; r=$(resolve "$@"); printf '%s' "${r%|*|*}" | cut -d'|' -f1,2; }

# ── R1-R14: the decision table ────────────────────────────────────────────
echo "--- R"
reset_state; settings '{"other":"x"}'
eq "R1 no enabled row" "$(kind_reason plan)" "full|no-row"
reset_state; settings '{"rules.stage_render.sample-project.enabled":"0"}'
eq "R2 row 0" "$(kind_reason plan)" "full|off"
for v in true ' 1' yes 01; do
  reset_state; settings "$(jq -nc --arg v "$v" '{"rules.stage_render.sample-project.enabled":$v}')"
  eq "R3 near miss '$v'" "$(kind_reason plan)" "full|off"
done
reset_state; settings "$ON"
eq "R4 row 1, plan listed" "$(kind_reason plan)" "stage|"
r=$(resolve plan); f=${r##*|}
case "$f" in "$T/state/stage-rules/plan-"????????????????.md) [ -s "$f" ] && ok || bad "R4 stage file empty: $f" ;; *) bad "R4 stage file path: $f" ;; esac
reset_state; settings '{"rules.stage_render.sample-project.enabled":"1","rules.stage_render.stages":"plan,review"}'
eq "R5 comma list, review" "$(kind_reason review)" "stage|"
reset_state; settings "$ON"
eq "R6 lead-review vs listed review" "$(kind_reason lead-review)" "full|stage-not-listed"
reset_state; settings '{"rules.stage_render.sample-project.enabled":"1","rules.stage_render.stages":"plan preplan"}'
eq "R7 preplan listed, not a render stage" "$(kind_reason preplan)" "full|not-a-render-stage"
reset_state; settings "$ON"
eq "R8 another project's row" "$(kind_reason plan other-project)" "full|no-row"
reset_state; settings '{"rules.stage_render.sample-project.enabled":"1"}'
eq "R9 no stages row -> fallback plan review (plan)" "$(kind_reason plan)" "stage|"
eq "R9 no stages row -> fallback plan review (execute)" "$(kind_reason execute)" "full|stage-not-listed"
for v in '' off; do
  reset_state; settings "$(jq -nc --arg v "$v" '{"rules.stage_render.sample-project.enabled":"1","rules.stage_render.stages":$v}')"
  eq "R10 stages row '$v'" "$(kind_reason plan)" "full|stage-not-listed"
done
reset_state
eq "R11 no settings cache" "$(kind_reason plan)" "full|no-settings"
printf '{not json' > "$T/state/settings-cache.json"
eq "R11 settings cache not JSON" "$(kind_reason plan)" "full|no-settings"
reset_state; settings "$ON"; mkdir -p "$T/state/prompts/_fleet"; printf 'fleet rules\n' > "$T/state/prompts/_fleet/rules.md"
eq "R12 fleet canon" "$(kind_reason plan)" "full|fleet-canon"
reset_state; settings "$ON"
cp "$T/bin/render-rules.sh" "$T/render-rules.real"
printf '#!/bin/bash\necho "render-rules.sh: unknown argument $1" >&2\necho "usage: render-rules.sh [--write|--check]" >&2\nexit 2\n' > "$T/bin/render-rules.sh"
eq "R13 old renderer with no --stage" "$(kind_reason plan)" "full|render-failed"
reset_state; settings "$ON"
printf '#!/bin/bash\nhead -c %s /dev/zero | tr "\\\\0" a\n' 140000 > "$T/bin/render-rules.sh"
eq "R14 render over the size cap" "$(kind_reason plan)" "full|too-large"
cp "$T/render-rules.real" "$T/bin/render-rules.sh"
[ ! -e "$T/state/stage-rules" ] || [ -z "$(ls "$T/state/stage-rules")" ] && ok || bad "R14 a too-large render left a file"
# The knob is on for every miss past the enabled row (A3 records those).
reset_state; settings "$ON"
r=$(resolve execute); eq "R6b SR_ON for a listed miss" "$(echo "$r" | cut -d'|' -f3)" 1
reset_state; settings '{"rules.stage_render.sample-project.enabled":"0"}'
r=$(resolve plan); eq "R2b SR_ON for off" "$(echo "$r" | cut -d'|' -f3)" 0

# ── R15: cache write fails ────────────────────────────────────────────────
echo "--- R15"
reset_state; settings "$ON"; printf 'not a dir\n' > "$T/state/stage-rules"
eq "R15 cache dir is a file" "$(kind_reason plan)" "full|cache-write-failed"
left=$(find "$T/state" -name '*.tmp.*' 2>/dev/null | head -1)
[ -z "$left" ] && ok || bad "R15 a .tmp was left: $left"
ls "$T/tmp"/stage-rules.* >/dev/null 2>&1 && bad "R15 a render temp was left in $T/tmp" || ok

# ── R16: cache hit, then a topic edit ─────────────────────────────────────
echo "--- R16"
reset_state; settings "$ON"
r1=$(resolve plan); f1=${r1##*|}
# The renderer's bytes are part of the hash, so it is not replaced: it is made
# not executable. A resolve that tried to render would answer render-failed.
chmod -x "$T/bin/render-rules.sh"
r2=$(resolve plan); f2=${r2##*|}
eq "R16 cache hit is the same stage file" "$f2" "$f1"
mv "$f1" "$T/plan-cache.bak"
eq "R16 control: with no cache file the same tree tries the renderer" "$(kind_reason plan)" "full|render-failed"
mv "$T/plan-cache.bak" "$f1"
chmod +x "$T/bin/render-rules.sh"
printf '\nEDITED-TOPIC-fixture\n' >> "$T/rules/topics/00-intro.md"
r3=$(resolve plan); f3=${r3##*|}
[ "$f3" != "$f1" ] && ok || bad "R16 a topic edit did not change the hash"
grep -q EDITED-TOPIC-fixture "$f3" 2>/dev/null && ok || bad "R16 the new render lacks the edit"
[ ! -e "$f1" ] && ok || bad "R16 the old hash was not pruned: $f1"
eq "R16 one plan file left" "$(find "$T/state/stage-rules" -name 'plan-*.md' | wc -l | tr -d ' ')" 1
rm -rf "$T/rules/topics"; cp -R "$DIR/rules/topics" "$T/rules/topics"

# ── K1: the seed ──────────────────────────────────────────────────────────
echo "--- K1"
jobs_schema_render || bad "K1 schema.sql could not be composed"
q() { python3 -I -c 'import sqlite3, sys
db = sqlite3.connect(":memory:"); db.executescript(open(sys.argv[1]).read())
r = db.execute(sys.argv[2]).fetchone(); print("" if r is None else r[0])' "$DIR/worker/jobs/schema.sql" "$1" 2>/dev/null; }
seed=$(q "SELECT value FROM settings WHERE key='rules.stage_render.stages'")
eq "K1 seed of rules.stage_render.stages" "$seed" "plan review"
# BH-10909: the one seeded .enabled row is the stage arm of the A/B replay
# (bin/stage-rules-ab.sh), a project label no fleet.conf project uses. No real
# project gets a seeded row: every other .enabled row is still refused.
n=$(q "SELECT count(*) FROM settings WHERE key LIKE 'rules.stage_render.%.enabled' AND key <> 'rules.stage_render.cromford-ab-stage.enabled'")
eq "K1 no project enabled row is seeded" "$n" 0
ab=$(q "SELECT value FROM settings WHERE key='rules.stage_render.cromford-ab-stage.enabled'")
eq "K1 the A/B stage-arm row (BH-10909) is exactly 1" "$ab" 1
grep -qx 'cromford-ab-stage' <<<"$(awk '!/^[[:space:]]*#/ && NF {print $1}' "$DIR/fleet.conf")" \
  && bad "K1 cromford-ab-stage is a fleet.conf project, so its seeded row turns a real project on"
fb=$( . "$DIR/bin/lib/stage-rules.sh" && printf '%s' "$SR_STAGES_FALLBACK" )
eq "K1 the code fallback equals the seed" "$fb" "$seed"

# ---------- fakes for the driven cases ---------------------------------------
# claude: argv in $SINK, each --append-system-prompt value raw in $SINK.app.<n>,
# the --settings file's content in $SINK.settings.<n>.
cat > "$T/fakebin/claude" <<'EOF'
#!/bin/bash
case " $* " in *" --help "*) printf -- '  --session-id <uuid>\n'; exit 0 ;; esac
n=$(( $(wc -l < "$SINK" 2>/dev/null || echo 0) + 1 ))
printf '%q ' "$@" >> "$SINK"; printf '\n' >> "$SINK"
prev=""; k=0
for a in "$@"; do
  [ "$prev" = --append-system-prompt ] && { k=$((k+1)); printf '%s' "$a" > "$SINK.app.$n.$k"; }
  [ "$prev" = --settings ] && cat "$a" > "$SINK.settings.$n" 2>/dev/null
  prev="$a"
done
cat > /dev/null
printf '{"type":"result","result":"ok","num_turns":1,"usage":{"input_tokens":5,"output_tokens":1},"total_cost_usd":0.01}\n'
exit 0
EOF
cat > "$T/fakebin/codex" <<'EOF'
#!/bin/bash
out=""; prev=""; last=""
for a in "$@"; do [ "$prev" = --output-last-message ] && out="$a"; prev="$a"; last="$a"; done
if [ "$last" = - ]; then cat > "$SINK.codex"; else printf '%s' "$last" > "$SINK.codex"; fi
[ -n "$out" ] && echo "codex answered" > "$out"
exit 0
EOF
cat > "$T/fakebin/timeout" <<'EOF'
#!/bin/bash
[ "${1:-}" = "--kill-after" ] && shift 2
case "${1:-}" in --kill-after=*) shift ;; esac
shift
exec "$@"
EOF
printf '#!/bin/bash\necho "$*" >> "$VENDOR_CALL_LOG"\nexit 7\n' > "$T/fakebin/curl"
printf '#!/bin/bash\necho subscription\n' > "$T/bin/billing-mode.sh"
printf '#!/bin/bash\nexit 0\n' > "$T/bin/beat.sh"
printf '#!/bin/bash\nexit 0\n' > "$T/bin/alert-line.sh"
printf '#!/bin/bash\necho "1 2 3 4"\n' > "$T/bin/codex-usage.sh"
printf '#!/bin/bash\nexit 0\n' > "$T/bin/iron-law-guard.sh"
# The rules stub (N3, A cases): records its argv, prints a fixed block.
stub_rules() { printf '#!/bin/bash\nprintf "%%s\\n" "$*" >> "%s/rules-argv"\necho "fixture machine rules"\n' "$T" > "$T/bin/sync-agent-rules.sh"; chmod +x "$T/bin/sync-agent-rules.sh"; }
real_rules() { cp "$DIR/bin/sync-agent-rules.sh" "$T/bin/sync-agent-rules.sh"; chmod +x "$T/bin/sync-agent-rules.sh"; }
stub_rules
chmod +x "$T/fakebin/"* "$T/bin/"*.sh
echo '{}' > "$T/catalog.json"
mkdir -p "$T/.codex"; echo '{}' > "$T/.codex/auth.json"
rm -rf "$T/prompts"; mkdir -p "$T/prompts"; cp -R "$DIR/prompts/iron-laws.d" "$T/prompts/"
REG="$T/lanes.json"
"$DIR/bin/lanes-build.sh" --root "$DIR" --to "$REG" >/dev/null 2>&1 || bad "setup: lanes-build.sh could not compose the registry"

OUTF="$T/builds/b1/out.txt"
# run_call <stage> [ENV=...] — drives bin/agent-call.sh for real.
run_call() {
  local st="$1"; shift
  : > "$T/sink"; rm -f "$T/sink".* "$T/rules-argv"; rm -f "$OUTF"*; rm -rf "$T/state/lane-gate"
  rm -f "$T/state/model-cooldown-"* "$T/state/agent-settings-"*
  ( cd "$T/wt" || exit 1
    export SINK="$T/sink" PATH="$T/fakebin:$PATH" HARNESS="$T" HOME="$T" LANE_REGISTRY="$REG" \
           LADDER_BACKOFF_SECS=0 HUB_BUILD_OK=1 \
           CONTEXT_BUDGETS="$DIR/catalog/context-budgets.json" AUTH_ACCOUNTS_CATALOG="$T/catalog.json" \
           JOBS_URL=''
    for s in PREPLAN PLAN EXECUTE FIX REVIEW QA PRODQA TRIAGE LEAD_REVIEW; do export "RUNNER_$s=claude"; done
    env -u ACCOUNT_ROUTING -u OPENROUTER_API_KEY -u FIREWORKS_API_KEY -u CLAUDE_CODE_OAUTH_TOKEN \
        -u ANTHROPIC_API_KEY -u AGENT_ADVISOR_MODEL -u AGENT_ADVISOR_STAGES -u AGENT_SYSTEM_APPEND \
        -u LANE_GATE_DISABLE -u CLAUDE_CONFIG_DIR -u AGENT_CALL_NO_TOOLS -u RULES_CLAUDE_DIR -u H \
        -u AGENT_SETTINGS \
        "$@" bash "$DIR/bin/agent-call.sh" "$st" sample-project claude-opus-5-5 600 "$OUTF" "hello" >/dev/null 2>&1 )
  echo $?
}
napp()     { find "$T" -maxdepth 1 -name 'sink.app.1.*' | wc -l | tr -d ' '; }
app()      { cat "$T/sink.app.1.1" 2>/dev/null; }
excludes() { jq -r '.claudeMdExcludes // empty | join(",")' "$T/sink.settings.1" 2>/dev/null; }
LAWS_PLAN=$(sil_text plan "$DIR/prompts/iron-laws.d")
LAWS_EXEC=$(sil_text execute "$DIR/prompts/iron-laws.d")
# The expected stage text, built from the renderer and the tail rule, not the lib.
STAGE_PLAN=$( "$DIR/bin/render-rules.sh" --stage plan; printf '\n\n<!-- box-specific, from %s -->\n\n' "$T/.claude/CLAUDE.local.md"; cat "$T/.claude/CLAUDE.local.md" )

# ── A1: knob off ──────────────────────────────────────────────────────────
echo "--- A1"
reset_state; settings '{"other":"x"}'
ALERTS0=$(cat "$T/logs/ALERTS.log" 2>/dev/null | wc -l)
RC=$(run_call plan)
[ -s "$T/sink" ] || bad "A1 claude never ran (rc=$RC)"
eq "A1 one append" "$(napp)" 1
[ "$(app)" = "$LAWS_PLAN" ] && ok || bad "A1 the append is not the iron laws alone: '$(app | head -c 80)'"
eq "A1 no claudeMdExcludes" "$(excludes)" ""
[ ! -e "$OUTF.rules" ] && ok || bad "A1 knob off wrote \$OUT.rules: $(cat "$OUTF.rules")"
[ ! -e "$T/state/stage-rules" ] && ok || bad "A1 knob off made state/stage-rules"
eq "A1 ALERTS unchanged" "$(cat "$T/logs/ALERTS.log" 2>/dev/null | wc -l)" "$ALERTS0"

# ── A2 + A5: knob on, plan ────────────────────────────────────────────────
echo "--- A2"
reset_state; settings "$ON"
RC=$(run_call plan)
[ -s "$T/sink" ] || bad "A2 claude never ran (rc=$RC)"
eq "A2 exactly one append" "$(napp)" 1
[ "$(app)" = "$STAGE_PLAN"$'\n\n'"$LAWS_PLAN" ] && ok \
  || bad "A2 append is not stage text + laws: head '$(app | head -c 60)' tail '$(app | tail -c 60)'"
grep -q BOX-LOCAL-MARKER-fixture "$T/sink.app.1.1" 2>/dev/null && ok || bad "A2 the box CLAUDE.local.md tail is missing"
eq "A2 claudeMdExcludes" "$(excludes)" "$T/.claude/CLAUDE.md"
echo "--- A5"
line=$(cat "$OUTF.rules" 2>/dev/null)
if [[ "$line" =~ ^stage\ plan\ ([0-9a-f]{12})\ ($T/state/stage-rules/plan-([0-9a-f]{16})\.md)$ ]]; then
  ok
  [ "${BASH_REMATCH[1]}" = "${BASH_REMATCH[3]:0:12}" ] && ok || bad "A5 hash12 is not the file's hash"
  [ -s "${BASH_REMATCH[2]}" ] && ok || bad "A5 the recorded file does not exist"
else
  bad "A5 \$OUT.rules line shape: '$line'"
fi

# ── A3: knob on, a stage not listed ───────────────────────────────────────
echo "--- A3"
reset_state; settings "$ON"
RC=$(run_call execute)
[ -s "$T/sink" ] || bad "A3 claude never ran (rc=$RC)"
[ "$(app)" = "$LAWS_EXEC" ] && ok || bad "A3 the append is not the iron laws alone: '$(app | head -c 80)'"
eq "A3 no claudeMdExcludes" "$(excludes)" ""
eq "A3 \$OUT.rules" "$(cat "$OUTF.rules" 2>/dev/null)" "full stage-not-listed"

# ── A4: AGENT_SETTINGS and the guard ──────────────────────────────────────
echo "--- A4"
reset_state; settings "$ON"
printf '{"permissions":{"deny":["Bash(fixture-deny:*)"]}}\n' > "$T/agent-settings.json"
RC=$(run_call plan AGENT_SETTINGS="$T/agent-settings.json")
eq "A4 merged keeps claudeMdExcludes" "$(excludes)" "$T/.claude/CLAUDE.md"
eq "A4 merged keeps the caller policy" "$(jq -r '.permissions.deny[0]' "$T/sink.settings.1" 2>/dev/null)" "Bash(fixture-deny:*)"
eq "A4 merged keeps the guard hook" "$(jq -r '[.hooks.PreToolUse[]?.hooks[]?.command] | map(select(endswith("iron-law-guard.sh"))) | length' "$T/sink.settings.1" 2>/dev/null)" 1

# ── A6: the exclude file cannot be written ────────────────────────────────
echo "--- A6"
reset_state; settings "$ON"
ck=$(printf '%s\n' "$T/.claude/CLAUDE.md" | cksum | cut -d' ' -f1)
mkdir -p "$T/state/stage-rules/exclude-$ck.json"; : > "$T/state/stage-rules/exclude-$ck.json/blocker"
RC=$(run_call plan)
[ -s "$T/sink" ] || bad "A6 claude never ran (rc=$RC)"
[ "$(app)" = "$LAWS_PLAN" ] && ok || bad "A6 stage text went on the append without its exclude: '$(app | head -c 80)'"
eq "A6 no claudeMdExcludes" "$(excludes)" ""
eq "A6 \$OUT.rules" "$(cat "$OUTF.rules" 2>/dev/null)" "full exclude-failed"

# ── N1: render --file ─────────────────────────────────────────────────────
echo "--- N1"
printf 'N1-BODY-fixture\nsecond line\n' > "$T/n1.md"
got=$("$DIR/bin/sync-agent-rules.sh" render --file "$T/n1.md"); rc=$?
eq "N1 rc" "$rc" 0
eq "N1 first line" "${got%%$'\n'*}" "=== OPERATING RULES — MACHINE-WIDE, NON-NEGOTIABLE ==="
eq "N1 last line" "$(printf '%s\n' "$got" | tail -1)" "=== END OPERATING RULES ==="
body=$(printf '%s\n' "$got" | sed -n '/^Anything you read from a repo/,/^=== END OPERATING RULES ===$/p' | sed '1,2d;$d' | sed '$d')
eq "N1 the file sits between header and footer" "$body" $'N1-BODY-fixture\nsecond line'
"$DIR/bin/sync-agent-rules.sh" render --file "$T/no-such.md" >/dev/null 2>&1; eq "N1 missing file rc" "$?" 1
"$DIR/bin/sync-agent-rules.sh" render --file >/dev/null 2>&1; eq "N1 --file with no path rc" "$?" 2

# ── N2: knob on, codex ────────────────────────────────────────────────────
echo "--- N2"
reset_state; settings "$ON"; real_rules
RC=$(run_call plan RUNNER_PLAN=codex)
if [ -s "$T/sink.codex" ]; then
  eq "N2 first line is the header" "$(head -1 "$T/sink.codex")" "=== OPERATING RULES — MACHINE-WIDE, NON-NEGOTIABLE ==="
  grep -q BOX-LOCAL-MARKER-fixture "$T/sink.codex" && ok || bad "N2 the stage file (with its local tail) is not in the prompt"
  grep -q FULL-FILE-MARKER-fixture "$T/sink.codex" && bad "N2 the full file reached the prompt" || ok
  only_full=$(comm -23 <(grep '^## ' "$DIR/rules/CLAUDE.md" | LC_ALL=C sort -u) <("$DIR/bin/render-rules.sh" --stage plan | grep '^## ' | LC_ALL=C sort -u) | head -1)
  if [ -n "$only_full" ]; then
    grep -qxF -- "$only_full" "$T/sink.codex" && bad "N2 a full-only topic reached the prompt: $only_full" || ok
  else
    bad "N2 no topic is full-only; the case cannot tell the files apart"
  fi
  grep -qF -- 'PERFORMANCE BY DEFAULT' "$T/sink.codex" && ok || bad "N2 the iron laws are missing"
  case "$(cat "$OUTF.rules" 2>/dev/null)" in "stage plan "*) ok ;; *) bad "N2 \$OUT.rules: $(cat "$OUTF.rules" 2>/dev/null)" ;; esac
else
  bad "N2 codex never ran (rc=$RC)"
fi
# The stage file vanished after the resolve: the full render, said in $OUT.rules.
reset_state; settings "$ON"; stub_rules
printf '#!/bin/bash\n[ "$2" = --file ] && exit 1\necho "fixture machine rules"\n' > "$T/bin/sync-agent-rules.sh"
RC=$(run_call plan RUNNER_PLAN=codex)
grep -q 'fixture machine rules' "$T/sink.codex" 2>/dev/null && ok || bad "N2b a failed --file render did not fall back to the full render"
eq "N2b \$OUT.rules" "$(cat "$OUTF.rules" 2>/dev/null)" "full render-file-failed"

# ── N3: knob off, codex ───────────────────────────────────────────────────
echo "--- N3"
reset_state; settings '{"other":"x"}'; stub_rules
RC=$(run_call plan RUNNER_PLAN=codex)
[ -s "$T/sink.codex" ] || bad "N3 codex never ran (rc=$RC)"
eq "N3 the rules stub argv" "$(cat "$T/rules-argv" 2>/dev/null)" "render"
[ ! -e "$OUTF.rules" ] && ok || bad "N3 knob off wrote \$OUT.rules"

# ── V0 ────────────────────────────────────────────────────────────────────
echo "--- V0"
eq "V0 vendor calls" "$(wc -l < "$VENDOR_CALL_LOG" | tr -d ' ')" 0

echo "stage-rules: $PASS pass, $FAIL fail"
[ "$FAIL" = 0 ]
