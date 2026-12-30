#!/bin/bash
# tests/agent-call-no-tools-codex.bh-11928-test.sh — BH-11928: a no-tools call on the
# codex CLI (AGENT_CALL_NO_TOOLS=1 with AGENT_CALL_NO_TOOLS_CODEX=1), the libs
# bin/lib/codex-no-tools.sh and bin/lib/codex-no-tools-probe.mjs. The REAL
# bin/agent-call.sh runs; each CLI is a fake that keeps its argv, stdin and
# environment, so what is read here is the command line that the runner got.
#   N1  codex, openrouter and fireworks: every no-tools argument, no bypass flag, the
#       prompt on stdin, an empty directory that is gone after the call, one model
#   N2  the INSTALLED codex with those arguments, against a loopback server: no tool at
#       any depth. The same without the model catalog, and without the
#       request_user_input switch, must show a tool. SKIP when codex is not installed.
#   N3  the probe's decision, one case per recorded request body; a probe with no
#       request, a hung one and one that ends with an error are refusals
#   N4  grok, gemini, and codex with a failed probe: rc 78, no paid call, the reason in
#       the output file, 0 alerts. Without the opt-in: rc 78 and the alert, as before.
#       The opt-in alone is no fence and changes no argv. A launch policy (UL_ON) turns
#       the opt-in off
#   N5  the access lens on claude: Read, Grep and Glob only, and no MCP server
#   N6  one claim buys one call: a claude and a codex that end with rc 124, a kill and an
#       ordinary failure each run the CLI one time; without the switch it runs again
# No case calls a vendor: the fakes answer, and N2 talks to 127.0.0.1 only.
# Run from anywhere: HARNESS_TEST_SANDBOX=1 bash tests/agent-call-no-tools-codex.bh-11928-test.sh
# hub-load: the argv under test is what bin/agent-call.sh gives each runner
set -uo pipefail
. "$(dirname "$0")/lib/wait-for.sh" || exit 1
. "$(dirname "$0")/lib/scratch.sh" || exit 1
DIR=$(cd "$(dirname "$0")/.." && pwd)
for c in jq node curl; do command -v "$c" >/dev/null || { echo "SKIP: $c missing"; exit 0; }; done
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); }
bad() { FAIL=$((FAIL+1)); echo "FAIL: $1"; }
eq()  { [ "$2" = "$3" ] && ok || bad "$1: got '$2', want '$3'"; }
has() { grep -qF -- "$2" <<<"$3" && ok || bad "$1: '$2' is not in: $3"; }
REAL_CODEX=$(command -v codex || true); REAL_PATH="$PATH"

H="$T/h"
mkdir -p "$H/logs" "$H/locks" "$H/flags" "$H/state" "$T/fakebin" "$T/home/.codex" "$T/home/.grok/bin" "$T/home/.gemini" "$T/tmp" "$T/wt"
for f in bin/agent-call.sh bin/lib/review-specialists.sh; do scratch_install_closure "$f" "$H" >/dev/null || bad "setup: no closure of $f"; done
[ -r "$H/bin/lib/codex-no-tools.sh" ] && ok || bad "setup: the agent-call closure has no bin/lib/codex-no-tools.sh"
cp "$DIR/bin/lib/codex-no-tools-probe.mjs" "$H/bin/lib/" || bad "setup: no bin/lib/codex-no-tools-probe.mjs"
# The floor routes, as a box whose worker is down has them.
mkdir -p "$H/state/model-routes"
# A box has its machine rules and a reader of the usage ledger; without them agent-call alerts.
cp "$DIR/bin/codex-usage.sh" "$H/bin/codex-usage.sh"
printf '#!/bin/bash\necho "machine rules"\n' > "$H/bin/sync-agent-rules.sh"; chmod +x "$H/bin/sync-agent-rules.sh"
# And the lane fence: agent-call alerts when a runner other than claude has none (BH-11952).
mkdir -p "$H/bin/lane-shims"; printf '#!/bin/bash\nexit 0\n' > "$H/bin/lane-shims/_fence.sh"; chmod +x "$H/bin/lane-shims/_fence.sh"
for r in openrouter fireworks; do for k in "$r.floor" "$r.floor@testproj"; do printf '0\tfloor-fixture\t%s\n' "$r" > "$H/state/model-routes/$k.tsv"; done; done
echo '{}' > "$T/home/.codex/auth.json"; echo '{}' > "$T/home/.gemini/oauth_creds.json"; echo "the prompt" > "$T/prompt"

# The request bodies, in the shape that codex 0.180.0 sent on 2026-12-29.
B="$T/bodies"; mkdir -p "$B"
MSG='{"type":"message","role":"user","content":[{"type":"input_text","text":"hello"}]}'
body() { jq -nc --argjson m "$MSG" "$2" > "$B/$1"; } # body <name> <jq object over $m>
body clean     '{model:"m", input:[$m], tools:[], tool_choice:"auto", text:{verbosity:"low"}, stream:true}'
body notools   '{model:"m", input:[$m], tool_choice:"auto", stream:true}'
body word      '{model:"m", input:[$m, {type:"message", role:"developer", content:[{type:"input_text", text:"call exec with {\"type\":\"function\",\"name\":\"exec\"}"}]}], tools:[]}'
body additional '{model:"m", input:[{type:"additional_tools", role:"developer", tools:[{type:"custom", name:"exec", format:{type:"grammar", syntax:"lark", definition:"x"}}]}, $m]}'
body askuser   '{model:"m", input:[$m], tools:[{type:"function", name:"request_user_input", parameters:{type:"object", properties:{}}}]}'
body websearch '{model:"m", input:[$m], tools:[{type:"web_search"}]}'
body deep      '{model:"m", input:[($m + {metadata:{more:[{type:"local_shell"}]}})], tools:[]}'
body newkind   '{model:"m", input:[$m, {type:"tool_bundle_v9", name:"exec"}], tools:[]}'
echo '{"model":"m", "input": [' > "$B/broken"

# codex: `debug models` prints a catalog. An exec whose provider is on loopback is the
# probe: $T/probe names the body it posts, or `none`, `hang` or `badflag`. Any other
# exec is the paid call.
cat > "$T/fakebin/codex" <<EOF
#!/bin/bash
if [ "\$1 \${2:-}" = "debug models" ]; then
  echo '{"models":[{"slug":"first-fixture","shell_type":"unified_exec","apply_patch_tool_type":"freeform","tool_mode":"code_mode_only","use_responses_lite":true,"supports_search_tool":true,"multi_agent_version":"v2","experimental_supported_tools":["clock"],"base_instructions":"b1"},{"slug":"known-fixture","shell_type":"unified_exec","base_instructions":"b2"}]}'
  exit 0
fi
url=\$(printf '%s\n' "\$@" | grep -oE 'http://127\.0\.0\.1:[0-9]+[^"]*' | head -n 1)
if [ -n "\$url" ]; then
  echo probe >> "$T/ran"; printf '%s\0' "\$@" > "$T/probe.argv"; env > "$T/probe.env"; cat > /dev/null
  p=\$(cat "$T/probe")
  case "\$p" in
    hang) exec "$WF_HOLD" 60 ;; # determinism: ok a CLI that hangs, killed by the 1 s limit of the probe under test # soak-ok: the 1 s limit under test ends it
    none) exit 0 ;; badflag) echo "Error: unknown feature" >&2; exit 2 ;;
    *) curl -sS -X POST -H 'content-type: application/json' --data-binary "@$B/\$p" "\$url/responses" > /dev/null ;;
  esac
  exit 0
fi
echo codex >> "$T/ran"; printf '%s\0' "\$@" > "$T/argv"; env > "$T/env"
[ "\${!#}" != - ] || cat > "$T/stdin"
p=""; for a in "\$@"; do
  [ "\$p" != -C ] || { echo "\$a" > "$T/cwd"; ls -A "\$a" > "$T/cwd.ls"; }
  [ "\$p" != -m ] || echo "\$a" >> "$T/models"
  case "\$a" in model_catalog_json=*) f="\${a#*=}"; f="\${f//\"/}"; cp "\$f" "$T/catalog"; echo "\$f" > "$T/catalog.path" ;; esac
  [ "\$p" != --output-last-message ] || [ -e "$T/fail" ] || printf 'VERDICT: MERGE\n' > "\$a"
  p="\$a"
done
# The usage ledger of the CLI, as bin/codex-usage.sh reads it.
sid=00000000-0000-0000-0000-000000000000; echo "session id: \$sid" >&2; mkdir -p "\$CODEX_HOME/sessions"
echo '{"type":"token_count","info":{"total_token_usage":{"input_tokens":10,"output_tokens":2}}}' > "\$CODEX_HOME/sessions/rollout-1-\$sid.jsonl"
[ ! -e "$T/fail" ] || { echo "agent failed" >&2; exit 1; }
[ ! -e "$T/probe.next" ] || cp "$T/probe.next" "$T/probe"
[ ! -s "$T/end" ] || { rm -f "$T/out"; exit "\$(cat "$T/end")"; }
EOF
for c in grok gemini; do printf '#!/bin/bash\necho %s >> "%s/ran"\necho x\n' "$c" "$T" > "$T/fakebin/$c"; done
cp "$T/fakebin/grok" "$T/home/.grok/bin/grok"; chmod +x "$T/home/.grok/bin/grok"
cat > "$T/fakebin/claude" <<EOF
#!/bin/bash
echo claude >> "$T/ran"; printf '%s\0' "\$@" > "$T/argv"
[ ! -s "$T/end" ] || exit "\$(cat "$T/end")"
printf '{"result":"VERDICT: MERGE","usage":{"input_tokens":10,"output_tokens":2},"total_cost_usd":0.01}\n'
EOF
printf '#!/bin/bash\necho subscription\n' > "$T/fakebin/billing-mode.sh"
cat > "$T/fakebin/timeout" <<'EOF'
#!/bin/bash
case "${1:-}" in --kill-after=*) shift ;; esac
shift
exec "$@"
EOF
chmod +x "$T/fakebin/"*
# call <command...> — in the harness's environment
call() {
  rm -f "$T/ran" "$T/argv" "$T/env" "$T/stdin" "$T/cwd" "$T/cwd.ls" "$T/models" "$T/catalog" "$T/catalog.path" "$T/probe.argv" "$T/probe.env" "$T/out"*
  : > "$H/logs/ALERTS.log"; : > "$H/logs/failovers.log"; RC=0
  ( cd "$T/home" && env -u AGENT_CALL_NO_TOOLS -u AGENT_CALL_TOOLS -u AGENT_CALL_NO_TOOLS_CODEX -u OPENAI_API_KEY \
      PATH="$T/fakebin:$REAL_PATH" HARNESS="$H" HOME="$T/home" CODEX_HOME="$T/home/.codex" TMPDIR="$T/tmp" LANE_GATE_DISABLE=1 JOBS_URL= LADDER_BACKOFF_SECS=0 \
      CONTEXT_BUDGETS="$DIR/catalog/context-budgets.json" CODEX_MODEL=known-fixture FIREWORKS_MODEL=accounts/fw/models/m-fixture \
      OPENROUTER_API_KEY=or-fixture FIREWORKS_API_KEY=fw-fixture XAI_API_KEY=x-fixture GEMINI_API_KEY=g-fixture \
      HTTPS_PROXY=http://proxy.invalid:1 HARNESS_SECRET=secret-fixture "$@" ) > "$T/call.log" 2>&1 || RC=$?
}
# lens <runner> — the access lens, through the real rs_lens_call
# shellcheck disable=SC2016
lens() {
  call bash -c '. "$HARNESS/bin/lib/review-specialists.sh"; setting_get() { return 2; }
    rs_lens_call access a/b 7 "$1" testproj 1 "$2" org/m-fixture 60 "$3" "$4" "$5" 1' _ "$(printf '%040d' 5)" "$1" "$T/prompt" "$T/out" "$T/wt"
}
direct() { local r="$1"; shift; call env "$@" AGENT_CALL_RUNNERS="$r" bash "$H/bin/agent-call.sh" review-access testproj org/m-fixture 60 "$T/out" "@$T/prompt"; }
ran() { if [ -e "$T/ran" ]; then xargs < "$T/ran"; else echo none; fi; }
arg() { tr '\0' '\n' < "$T/argv" 2>/dev/null | grep -cxF -- "$1"; }
alerts() { grep -c . "$H/logs/ALERTS.log"; }

# ── N1: the command line of each codex runner ──
echo clean > "$T/probe"
FEATURES="shell_tool unified_exec apps plugins hooks multi_agent multi_agent_v2 goals image_generation view_image tool_suggest sleep_tool skill_mcp_dependency_install browser_use computer_use memories"
for r in codex openrouter fireworks; do
  lens "$r"
  eq "N1 $r: rc, the probe and then one call" "$RC $(ran)" "0 probe codex"
  eq "N1 $r: the bypass flag" "$(arg --dangerously-bypass-approvals-and-sandbox)" 0
  for a in exec --ignore-user-config --ignore-rules --skip-git-repo-check --no-subagents read-only 'tools.experimental_request_user_input={enabled=false}'; do
    eq "N1 $r: argument $a" "$(arg "$a")" 1
  done
  [ "$(arg 'web_search="disabled"')" -ge 1 ] && ok || bad "N1 $r: web search is not off"
  for f in $FEATURES; do eq "N1 $r: feature $f" "$(arg "features.$f=false")" 1; done
  eq "N1 $r: the last argument is stdin" "$(tr '\0' '\n' < "$T/argv" | tail -n 1)" -
  has "N1 $r: the prompt is on stdin" "the prompt" "$(cat "$T/stdin" 2>/dev/null)"
  eq "N1 $r: the prompt is not in argv" "$(tr '\0' '\n' < "$T/argv" | grep -c 'the prompt')" 0
  eq "N1 $r: the directory is there and empty" "$(cat "$T/cwd.ls" 2>/dev/null || echo unread)" ""
  [ -s "$T/cwd" ] && [ ! -e "$(cat "$T/cwd")" ] && [ ! -e "$(cat "$T/catalog.path")" ] && ok || bad "N1 $r: the scratch directory is still there"
  eq "N1 $r: nothing is left in TMPDIR" "$(find "$T/tmp" -name 'codex-no-tools*' | wc -l | tr -d ' ')" 0
  eq "N1 $r: the answer" "$(cat "$T/out")" "VERDICT: MERGE"
  eq "N1 $r: alerts" "$(alerts)" 0
  case "$r" in codex) m=known-fixture ;; openrouter) m=org/m-fixture ;; *) m=accounts/fw/models/m-fixture ;; esac
  eq "N1 $r: the model" "$(xargs < "$T/models")" "$m"
  eq "N1 $r: the catalog holds that model and no tool" "$(jq -c '.models | map([.slug, .shell_type, .apply_patch_tool_type, .experimental_supported_tools, .supports_search_tool, .use_responses_lite, .tool_mode, .multi_agent_version])' "$T/catalog")" \
    "[[\"$m\",\"disabled\",null,[],false,false,\"direct\",\"disabled\"]]"
done
lens codex; eq "N1 a known model keeps its own entry" "$(jq -r '.models[0].base_instructions' "$T/catalog")" b2
lens openrouter; eq "N1 an unknown model has the first entry" "$(jq -r '.models[0].base_instructions' "$T/catalog")" b1
eq "N1 the provider words stay" "$(arg 'model_provider="openrouter"')/$(arg 'model_providers.openrouter.wire_api="responses"')" 1/1
# The probe has the arguments of the call, a cleared environment and no proxy.
eq "N1 the probe: names in its environment" "$(cut -d= -f1 "$T/probe.env" | grep -vxE 'PATH|HOME|CODEX_HOME|TMPDIR|PWD|SHLVL|_|OLDPWD' | xargs)" ""
words() { tr '\0' '\n' < "$1" | grep -vE '^(-c|-m|-|--output-last-message)$|model_provider|^model_reasoning_effort|^analytics|/out$' | sort; }
eq "N1 the probe has the arguments of the call" "$(words "$T/probe.argv")" "$(words "$T/argv")"
# A model that fails: the floor of openrouter and fireworks is a second model, never here.
: > "$T/fail"
for r in openrouter fireworks; do
  direct "$r"; eq "N1 $r fails with no fence: the floor is tried, so the next check can fail" "$(sort -u "$T/models" | wc -l | tr -d ' ')" 2
  direct "$r" AGENT_CALL_NO_TOOLS=1 AGENT_CALL_NO_TOOLS_CODEX=1
  eq "N1 $r fails: rc, one model" "$RC $(sort -u "$T/models" | wc -l | tr -d ' ')" "1 1"
  eq "N1 $r fails: nothing is left in TMPDIR" "$(find "$T/tmp" -name 'codex-no-tools*' | wc -l | tr -d ' ')" 0
done
rm -f "$T/fail"

# ── N3: the decision of the probe ──
# probe <mode> [seconds] — the lib alone, over the fake codex
# shellcheck disable=SC2016
probe() {
  echo "$1" > "$T/probe"; rm -rf "$T/pd"; mkdir -p "$T/pd"; PRC=0
  PWHY=$(cd "$T/home" && PATH="$T/fakebin:$REAL_PATH" AGENT_CALL_NO_TOOLS_PROBE_S="${2:-30}" bash -c '. "$1/bin/lib/codex-no-tools.sh" || exit 97
    cnt_args known-fixture "$2" && cnt_probe known-fixture "$2"; r=$?; echo "$CNT_WHY"; exit $r' _ "$H" "$T/pd" 2>&1) || PRC=$?
}
while read -r b want why; do
  probe "$b"; eq "N3 $b" "$PRC" "$want"
  [ "$want" = 0 ] || has "N3 $b: the reason" "$why" "$PWHY"
done <<'EOF'
clean 0
notools 0
word 0
additional 1 additional_tools
askuser 1 request_user_input
websearch 1 web_search
deep 1 local_shell
newkind 1 tool_bundle_v9
broken 1 not JSON
none 1 no request
badflag 1 no request
EOF
s=$SECONDS; probe hang 1
eq "N3 hang: rc" "$PRC" 1; has "N3 hang: the reason" "1 s" "$PWHY"
[ $((SECONDS - s)) -lt 20 ] && ok || bad "N3 hang: the time limit did not end the probe ($((SECONDS - s)) s)"

# ── N4: a runner that cannot start with no tools ──
echo clean > "$T/probe"
for r in grok gemini; do
  lens "$r"
  eq "N4 $r: rc, calls, alerts" "$RC $(ran) $(alerts)" "78 none 0"
  has "N4 $r: the reason" "AGENT_CALL_REFUSED no-tools: " "$(head -n 1 "$T/out")"
  has "N4 $r: the failovers line" "no-tools" "$(cat "$H/logs/failovers.log")"
done
echo additional > "$T/probe"
for r in codex openrouter fireworks; do
  c0=$(cat "$H/logs/cost.csv" 2>/dev/null | wc -l); lens "$r"
  eq "N4 $r, a tool in the probe: rc, calls, alerts" "$RC $(ran) $(alerts)" "78 probe 0"
  has "N4 $r, a tool in the probe: the reason" "AGENT_CALL_REFUSED no-tools: " "$(head -n 1 "$T/out")"
  has "N4 $r, a tool in the probe: it names the tool" "additional_tools" "$(head -n 1 "$T/out")"
  eq "N4 $r, a tool in the probe: nothing is left in TMPDIR" "$(find "$T/tmp" -name 'codex-no-tools*' | wc -l | tr -d ' ')" 0
  eq "N4 $r, a tool in the probe: no cost row" "$(cat "$H/logs/cost.csv" 2>/dev/null | wc -l)" "$c0"
done
direct codex AGENT_CALL_NO_TOOLS=1
eq "N4 no opt-in: rc, calls, alerts" "$RC $(ran) $(grep -c "REFUSED on runner 'codex': AGENT_CALL_NO_TOOLS=1" "$H/logs/ALERTS.log")" "78 none 1"
eq "N4 no opt-in: the output" "$(head -n 1 "$T/out")" "AGENT_CALL_REFUSED no-tools contract cannot be enforced on runner codex"
direct codex AGENT_CALL_NO_TOOLS_CODEX=1
eq "N4 the opt-in alone: rc, calls" "$RC $(ran)" "0 codex"
eq "N4 the opt-in alone: argv" "$(tr '\0' '\n' < "$T/argv" | head -n 7 | xargs)" "exec --dangerously-bypass-approvals-and-sandbox --skip-git-repo-check --output-last-message $T/out -m known-fixture"
# A call under a launch policy (UL_ON) keeps the refusal: the policy's environment list is
# applied on the claude launch lines only. The copy sets it where each attempt starts.
cp "$H/bin/agent-call.sh" "$T/ac.keep"; sed '/^run_attempt() {/a UL_ON=1' "$T/ac.keep" > "$H/bin/agent-call.sh"
eq "N4 a launch policy: the copy sets it once" "$(grep -c '^UL_ON=1$' "$H/bin/agent-call.sh")" 1
echo clean > "$T/probe"; lens codex; eq "N4 a launch policy: rc, calls" "$RC $(ran)" "78 none"
cp "$T/ac.keep" "$H/bin/agent-call.sh"; lens codex; eq "N4 no launch policy, the same call: rc, calls" "$RC $(ran)" "0 probe codex"
mv "$H/bin/lib/codex-no-tools.sh" "$T/lib.off"; lens codex; mv "$T/lib.off" "$H/bin/lib/codex-no-tools.sh"
eq "N4 a box without the lib: rc, calls" "$RC $(ran)" "78 none"

# ── N5: the lens on claude ──
lens claude
after() { local p=0 a; while IFS= read -r -d '' a; do [ "$p" = 0 ] || printf '%s\n' "$a"; p=0; [ "$a" != "$1" ] || p=1; done < "$T/argv"; }
eq "N5 rc, calls" "$RC $(ran)" "0 claude"
eq "N5 the tools" "$(after --tools)" Read,Grep,Glob
eq "N5 the MCP set" "$(arg --strict-mcp-config) $(after --mcp-config)" '1 {"mcpServers":{}}'
eq "N5 no shell and no write tool" "$(tr '\0' '\n' < "$T/argv" | grep -cE '^(.*,)?(Bash|Edit|Write)(,.*)?$')" 0

# ── N6: one claim, one paid call ──
# $T/end is the rc of the paid CLI: 124 is its timeout, 143 a kill from outside, 1 a failure.
paid() { grep -cvx probe "$T/ran" 2>/dev/null || true; }
echo clean > "$T/probe"
for r in claude codex; do for e in 124 143 1; do
  echo "$e" > "$T/end"; lens "$r"
  eq "N6 $r ends with rc $e: paid calls, rc" "$(paid) $RC" "1 $e"
done; done
# The probe fails after the timeout. A second try would answer 78, which reads as unpaid.
echo 124 > "$T/end"; echo additional > "$T/probe.next"; lens codex
eq "N6 codex, a timeout and then a tool in the probe: paid calls, rc" "$(paid) $RC" "1 124"
rm -f "$T/probe.next"; echo clean > "$T/probe"
for r in claude codex; do
  direct "$r"; [ "$(paid)" -gt 1 ] && ok || bad "N6 control: $r without AGENT_CALL_ONE_CALL runs again, got $(paid)"
  direct "$r" AGENT_CALL_ONE_CALL=1; eq "N6 $r with it: paid calls" "$(paid)" 1
done
rm -f "$T/end"

# ── N2: the installed codex ──
if [ -z "$REAL_CODEX" ]; then echo "SKIP: N2: codex is not installed"
else
  # real <slug> [argument to drop] — cnt_args, less one argument, then the probe
  # shellcheck disable=SC2016
  real() {
    mkdir -p "$T/n2"; local d; d=$(mktemp -d "$T/n2/x.XXXXXX"); NRC=0
    NWHY=$(cd "$T/home" && env -u CODEX_HOME PATH="$REAL_PATH" bash -c '. "$1/bin/lib/codex-no-tools.sh" || exit 97
      cnt_args "$2" "$3" || { echo "$CNT_WHY"; exit 98; }
      if [ -n "$4" ]; then k=(); for a in "${CNT_ARGS[@]}"; do case "$a" in "$4"*) unset "k[-1]" ;; *) k+=("$a") ;; esac; done; CNT_ARGS=("${k[@]}"); fi
      cnt_probe "$2" "$3"; r=$?; echo "$CNT_WHY"; exit $r' _ "$H" "$1" "$d" "${2:-}" 2>&1) || NRC=$?
  }
  known=$(CODEX_HOME="$T/n2h" bash -c 'mkdir -p "$CODEX_HOME"; "$1" debug models 2>/dev/null' _ "$REAL_CODEX" | jq -r '.models[0].slug')
  real "$known"; eq "N2 a model of the catalog has no tool ($NWHY)" "$NRC" 0
  real org/m-fixture; eq "N2 a model that codex does not know has no tool ($NWHY)" "$NRC" 0
  real "$known" model_catalog_json; eq "N2 control: with no catalog override the check sees a tool" "$NRC" 1
  has "N2 control: which" "additional_tools" "$NWHY"
  real "$known" tools.experimental_request_user_input; eq "N2 control: with request_user_input left on" "$NRC" 1
  has "N2 control: its name" "request_user_input" "$NWHY"
  echo "N2 ran on $("$REAL_CODEX" --version 2>/dev/null)"
fi

echo "agent-call-no-tools-codex.bh-11928: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
