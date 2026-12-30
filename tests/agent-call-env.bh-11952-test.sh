#!/bin/bash
# hub-load: runs the real bin/agent-call.sh, because the claim is about what its launch lines hand to a CLI.
# tests/agent-call-env.bh-11952-test.sh — BH-11952: a stage session gets the
# credentials it needs and no others (F229), and a caller's tool policy is never
# dropped by a change of vendor (F228), and the act-time guard is on for every
# stage that is not named as exempt (F328).
#
# bin/agent-call.sh runs from a scratch tree with a fake claude, codex, grok and
# gemini on PATH. Each fake writes its environment to a file, so every check
# reads what the child process really got. No vendor is called. Each value holds
# the word hunter2, so one grep over the logs proves that no value was written.
#
#   F228  a deny policy (AGENT_DISALLOWED_TOOLS or AGENT_SETTINGS) and a claude
#         that fails: no other CLI starts, and the rc is claude's own. rc 78
#         means "nothing was billed", and that claude call was billed.
#   P1    the policy with any other runner as the primary: rc 78, no CLI, one
#         ALERTS line
#   F229  6 runners: STRIPE_SECRET_KEY, LOCKS_TOKEN and more do not reach the
#         child, its own credential does
#   E4    the log names what was dropped and holds no value
#   F328  a stage that is on no list gets the guard, on claude (the hook) and on
#         codex (the PATH shims): the settings, the marks and the real guard's
#         verdict on a merge. chat, archie and orchestrator do not.
#   D1    also: no knob set is guarded; IRON_LAW_EXEMPT and an explicit
#         IRON_LAW_LANES
#   P2    bin/lib/agent-env.sh missing or broken: rc 78, no CLI, one ALERTS line
#   SIB   stage rows, stage/project rows, an unlisted stage, a NO_TOOLS call, a
#         bad row, a missing catalog, every stage at a call site has a row
#   D1    no knob set, and AGENT_ENV_PASS_EXTRA
#
# WHAT THIS DOES NOT PROVE: that a real session of each stage has all it needs.
# The catalog rows are a reading of the prompts and helper scripts.
#
# Run: HARNESS_TEST_SANDBOX=1 bash tests/agent-call-env.bh-11952-test.sh
# SHARD=<i>/<n> runs every n-th part (i from 0), to run n slices at one time.
# With no SHARD every part runs.
set -uo pipefail
. "$(dirname "$0")/lib/scratch.sh" || exit 1
DIR=$(cd "$(dirname "$0")/.." && pwd)
. "$DIR/tests/lib/model-route-stub.sh" || exit 1
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); }
bad() { FAIL=$((FAIL+1)); echo "FAIL: $1"; }
PART=0; SH_I="${SHARD:-0/1}"; SH_N="${SH_I#*/}"; SH_I="${SH_I%/*}"
part() { local mine=$((PART % SH_N)); PART=$((PART+1)); [ "$mine" = "$SH_I" ]; }
eq()  { [ "$2" = "$3" ] && ok || bad "$1: want [$3] got [$2]"; }

H="$T/h"
mkdir -p "$H/logs" "$H/locks" "$H/flags" "$H/state" "$H/catalog" "$T/fakebin" "$T/home/.claude" "$T/wt"
scratch_install_closure bin/agent-call.sh "$H" >/dev/null || bad "scratch_install_closure bin/agent-call.sh failed"
[ -d "$DIR/catalog/agent-env.d" ] && cp -r "$DIR/catalog/agent-env.d" "$H/catalog/"
cp "$DIR/bin/alert-line.sh" "$H/bin/"
# The guard and the PATH shims (F328). scratch_install_closure copies .sh only.
scratch_install_closure bin/iron-law-guard.sh "$H" >/dev/null || bad "scratch_install_closure bin/iron-law-guard.sh failed"
scratch_install_closure bin/lane-fence.sh "$H" >/dev/null || bad "scratch_install_closure bin/lane-fence.sh failed"
cp "$DIR/bin/lib/shell-words.py" "$H/bin/lib/"
cp -r "$DIR/bin/lane-shims" "$H/bin/"
mrs_fixture "$H" testproj
LIB="$H/bin/lib/agent-env.sh"

# One fake for the four CLIs. codex also serves openrouter and fireworks.
cat > "$T/fakebin/claude" <<'EOF'
#!/bin/bash
me=${0##*/}
case " $* " in *" --help "*) exit 0 ;; esac
for a in "$@"; do case "$a" in *model_provider*openrouter*) me=openrouter ;; *model_provider*fireworks*) me=fireworks ;; esac; done
echo "$me" >> "$SINK/order"
env -0 > "$SINK/env.$me"
printf '%s\0' "$@" > "$SINK/args.$me"
case " ${FAKE_FAILS:-} " in *" $me "*) echo "the tests in the repository do not build and I stopped"; exit 1 ;; esac
[ "$me" = claude ] && { printf '{"result":"ok","usage":{"input_tokens":10,"output_tokens":2},"total_cost_usd":0.01}\n'; exit 0; }
while [ $# -gt 0 ]; do [ "$1" = --output-last-message ] && echo "answer" > "$2"; shift; done
echo "answer"
EOF
for c in codex grok gemini; do cp "$T/fakebin/claude" "$T/fakebin/$c"; done
cat > "$T/fakebin/timeout" <<'EOF'
#!/bin/bash
[ "${1:-}" = "--kill-after" ] && shift 2
case "${1:-}" in --kill-after=*) shift ;; esac
shift
exec "$@"
EOF
for d in "$T/fakebin" "$H/bin"; do printf '#!/bin/bash\necho subscription\n' > "$d/billing-mode.sh"; done
printf '#!/bin/bash\necho "test rules"\n' > "$H/bin/sync-agent-rules.sh"
printf '#!/bin/bash\necho "1 2 3 4"\n' > "$H/bin/codex-usage.sh"
printf '#!/bin/bash\nexit 0\n' > "$H/bin/beat.sh"
chmod +x "$T/fakebin/"* "$H/bin/"*.sh

V=fixture-hunter2-value
# What a box exports: credentials of other systems, each vendor's own, and knobs
# whose name looks like a credential.
SECRETS=(STRIPE_SECRET_KEY LOCKS_TOKEN HARNESS_SECRET GH_TOKEN GH_EXTRA_READ_TOKEN GH_ADMIN_TOKEN
  JIRA_API_TOKEN PROJECT_3_INTERNAL_API_TOKEN PROJECT_2_DATABASE_URL FLY_API_TOKEN PGPASSWORD QA_CLERK_SECRET_KEY
  VERCEL_AUTOMATION_BYPASS_SECRET ANTHROPIC_ADMIN_KEY MERGIFY_CI_KEY AWS_SECRET_ACCESS_KEY AWS_ACCESS_KEY_ID)
VENDOR=(ANTHROPIC_API_KEY CLAUDE_CODE_OAUTH_TOKEN CODEX_API_KEY OPENAI_API_KEY OPENROUTER_API_KEY
  FIREWORKS_API_KEY XAI_API_KEY GEMINI_API_KEY)
KNOBS=(GH_USE_PAT=1 GH_TOKEN_INSTALLATION_ID=12345678 GH_TOKEN_LIVE_FILE=/nowhere/live GH_SESSION_TOKEN_FP=ab12
  MAX_THINKING_TOKENS=32000 HARNESS_SECRET_FILE=/nowhere/secret BR_PATH_PR_COMMENTS=1 PLAIN_URL=https://example.com/x)
EXPORTS=("${KNOBS[@]}" "CACHE_URL=redis://user:$V@cache.example:6379")
for n in "${SECRETS[@]}" "${VENDOR[@]}"; do EXPORTS+=("$n=$V"); done

call() { # call <stage> <project> [NAME=value ...] -> RC; $T/sink holds what the CLIs saw
  local stage="$1" proj="$2"; shift 2
  scratch_rm "$T/sink"; mkdir -p "$T/sink"
  scratch_rm "$H/logs"; mkdir -p "$H/logs"
  ( cd "$T/wt" || exit 1
    export SINK="$T/sink" PATH="$T/fakebin:$PATH" HARNESS="$H" HOME="$T/home" LADDER_BACKOFF_SECS=0 \
           CONTEXT_BUDGETS="$DIR/catalog/context-budgets.json" LANE_GATE_DISABLE=1 JOBS_URL=
    unset CLAUDE_CONFIG_DIR AGENT_CALL_NO_TOOLS AGENT_CALL_TOOLS AGENT_CALL_RUNNERS \
          AGENT_DISALLOWED_TOOLS AGENT_SETTINGS AGENT_ENV_PASS_EXTRA \
          IRON_LAW_LANES IRON_LAW_EXEMPT HARNESS_LANE HARNESS_LANE_GUARDED LANE_FENCE
    env "${EXPORTS[@]}" "$@" bash "$H/bin/agent-call.sh" "$stage" "$proj" claude-fable-5 60 "$T/out.txt" "hello" >"$T/stdout" 2>"$T/stderr" )
  RC=$?
}
order() { [ ! -s "$T/sink/order" ] || tr '\n' ' ' < "$T/sink/order"; }
# grep reads the file itself: `tr | grep -q` under pipefail can end on a SIGPIPE,
# and a `lacks` check would then pass for the wrong reason.
has()   { [ -s "$T/sink/env.$1" ] && grep -qz "^$2=" "$T/sink/env.$1"; }
gets()  { local c="$1" t="$2" n; shift 2; for n in "$@"; do has "$c" "$n" && ok || bad "$t: $n must reach $c"; done; }
lacks() { # lacks <cli> <tag> <name...>: the child ran, and has none of them
  local c="$1" t="$2" n; shift 2
  [ -s "$T/sink/env.$c" ] || { bad "$t: $c never ran (order: $(order); $(tail -n1 "$T/stderr"))"; return; }
  for n in "$@"; do has "$c" "$n" && bad "$t: $n reached $c" || ok; done
}
noleak() { grep -rqF hunter2 "$H/logs" && bad "$1: a value is in a log: $(grep -rF hunter2 "$H/logs" | head -1 | cut -c1-200)" || ok; }
minus() { local x n; for x in "${VENDOR[@]}"; do for n in "$@"; do [ "$x" = "$n" ] && continue 2; done; echo "$x"; done; }

# --- F229: six runners, one stage whose row is `-` -------------------------
if part; then
own() { case "$1" in claude) echo CLAUDE_CODE_OAUTH_TOKEN ANTHROPIC_API_KEY ;; codex) echo CODEX_API_KEY OPENAI_API_KEY ;;
  openrouter) echo OPENROUTER_API_KEY ;; fireworks) echo FIREWORKS_API_KEY ;; grok) echo XAI_API_KEY ;; gemini) echo GEMINI_API_KEY ;; esac; }
for r in claude codex openrouter fireworks grok gemini; do
  mine=$(own $r)
  call eval testproj "RUNNER_EVAL=$r" GROK_BILLING=api
  eq "F229 $r rc" "$RC" 0
  eq "F229 $r is the CLI that ran" "$(order)" "$r "
  # shellcheck disable=SC2046,SC2086
  lacks $r "F229" "${SECRETS[@]}" CACHE_URL $(minus $mine)
  # shellcheck disable=SC2086
  gets $r "F229 own credential" ${mine%% *}
  gets $r "F229 knob" "${KNOBS[@]%%=*}"
  noleak "E4 $r"
  # shellcheck disable=SC2016
  L=$(grep -rhF 'child environment' "$H/logs" | head -1)
  case "$L" in *"eval/$r"*STRIPE_SECRET_KEY*) ok ;; *) bad "E4 $r: one line must name the stage, the runner and the dropped names: [$L]" ;; esac
  eq "E4 $r lines per attempt" "$(grep -rhF 'child environment' "$H/logs" | wc -l | tr -d ' ')" 1
done
# Over AGENT_ARGV_MAX the prompt goes on stdin, from a second launch line.
for r in codex openrouter fireworks; do
  call eval testproj "RUNNER_EVAL=$r" AGENT_ARGV_MAX=1
  lacks $r "F229 large prompt" STRIPE_SECRET_KEY LOCKS_TOKEN CLAUDE_CODE_OAUTH_TOKEN
done
# Every launch line, the ones no case above reaches too (claude with a meter).
LAUNCH=$(grep -vE '^[[:space:]]*#' "$DIR/bin/agent-call.sh" | grep -F 'timeout --kill-after=120 "$TO"')
[ "$(grep -c . <<<"$LAUNCH")" -ge 10 ] && ok || bad "F229 found $(grep -c . <<<"$LAUNCH") launch lines, want 10 or more"
eq "F229 launch lines with no CRED_DROP" "$(grep -vF 'CRED_DROP[@]' <<<"$LAUNCH")" ""
# The call keeps its own environment: the claude cost row still lands.
call eval testproj
[ -s "$H/logs/cost.csv" ] && ok || bad "F229 the cost row was not written: $(ls "$H/logs")"
fi

# --- SIB: rows -------------------------------------------------------------
if part; then
call triage testproj
gets claude "SIB triage row" LOCKS_TOKEN JIRA_API_TOKEN PROJECT_3_INTERNAL_API_TOKEN PROJECT_2_DATABASE_URL GH_TOKEN GH_EXTRA_READ_TOKEN
lacks claude "SIB triage" STRIPE_SECRET_KEY HARNESS_SECRET GH_ADMIN_TOKEN FLY_API_TOKEN
call triage medic
gets claude "SIB triage/medic row" HARNESS_SECRET LOCKS_TOKEN
lacks claude "SIB triage/medic" STRIPE_SECRET_KEY
call execute testproj HARNESS_STAGE_TEST=1
gets claude "SIB execute row" GH_TOKEN
lacks claude "SIB execute" LOCKS_TOKEN HARNESS_SECRET STRIPE_SECRET_KEY PROJECT_3_INTERNAL_API_TOKEN PROJECT_2_DATABASE_URL
call qa testproj
gets claude "SIB qa row" VERCEL_AUTOMATION_BYPASS_SECRET
lacks claude "SIB qa" HARNESS_SECRET LOCKS_TOKEN
call repro testproj
gets claude "SIB repro row" QA_CLERK_SECRET_KEY
call triage testproj RUNNER_TRIAGE=codex
gets codex "SIB a row holds on another runner" LOCKS_TOKEN
lacks codex "SIB triage on codex" ANTHROPIC_API_KEY CLAUDE_CODE_OAUTH_TOKEN STRIPE_SECRET_KEY

call zz-not-listed testproj
eq "SIB unlisted stage rc" "$RC" 0
lacks claude "SIB unlisted stage" "${SECRETS[@]}"
grep -rhF 'child environment' "$H/logs" | grep 'no row' >/dev/null && ok || bad "SIB the log must say that the stage has no row"
noleak "SIB unlisted stage"

call triage testproj AGENT_CALL_NO_TOOLS=1 AGENT_ENV_PASS_EXTRA=STRIPE_SECRET_KEY
eq "SIB NO_TOOLS rc" "$RC" 0
lacks claude "SIB NO_TOOLS" "${SECRETS[@]}" OPENROUTER_API_KEY
gets claude "SIB NO_TOOLS credential" CLAUDE_CODE_OAUTH_TOKEN

# --- D1: the knob ----------------------------------------------------------
call eval testproj "AGENT_ENV_PASS_EXTRA=STRIPE_SECRET_KEY, FLY_API_TOKEN"
gets claude "D1 AGENT_ENV_PASS_EXTRA" STRIPE_SECRET_KEY FLY_API_TOKEN
lacks claude "D1 AGENT_ENV_PASS_EXTRA" LOCKS_TOKEN
call eval testproj "AGENT_ENV_PASS_EXTRA=* ANTHROPIC_API_KEY" RUNNER_EVAL=codex
lacks codex "D1 the knob takes no glob and no vendor key" STRIPE_SECRET_KEY ANTHROPIC_API_KEY

# --- SIB: a bad row and a missing catalog ----------------------------------
printf 'zz-glob\t*\tall\nzz-glob\t*_TOKEN\ttoo wide\nzz-glob\tJIRA_API_TOKEN\tfine\n' > "$H/catalog/agent-env.d/zz.tsv" 2>/dev/null
call zz-glob testproj
lacks claude "SIB a glob row" STRIPE_SECRET_KEY LOCKS_TOKEN
gets claude "SIB a good row beside a bad one" JIRA_API_TOKEN
scratch_rm "$H/catalog/agent-env.d"
call triage testproj
eq "SIB no catalog rc" "$RC" 0
lacks claude "SIB no catalog" "${SECRETS[@]}"
grep -rhF 'child environment' "$H/logs" | grep 'agent-env.d' >/dev/null && ok || bad "SIB the log must say that the catalog is missing"
[ -d "$DIR/catalog/agent-env.d" ] && cp -r "$DIR/catalog/agent-env.d" "$H/catalog/"
fi

# --- F228: the policy ------------------------------------------------------
if part; then
printf '{}\n' > "$T/policy.json"
ALL=(FAKE_FAILS="claude" RUNNER_EVAL_FALLBACK=codex OPENROUTER_FALLBACK=always)
call eval testproj "${ALL[@]}"
case "$(order)" in "claude "?*) ok ;; *) bad "F228 control: with no policy another vendor must run, got [$(order)]" ;; esac
eq "F228 control rc" "$RC" 0
for p in "AGENT_DISALLOWED_TOOLS=Bash(git push:*)" "AGENT_SETTINGS=$T/policy.json"; do
  for more in LADDER_TIER2_GROK=1 LADDER_TIER2_GROK=0; do
    call eval testproj "${ALL[@]}" "$p" "$more"
    eq "F228 ${p%%=*} $more: only claude starts" "$(order | tr ' ' '\n' | sort -u | tr -d '\n')" claude
    eq "F228 ${p%%=*} $more: the rc is claude's own" "$RC" 1
    grep -q 'tool policy' "$H/logs/failovers.log" 2>/dev/null && ok || bad "F228 ${p%%=*}: failovers.log must say why the ladder stopped"
  done
  call eval testproj "$p"
  eq "F228 ${p%%=*}: claude still serves" "$RC/$(order)" "0/claude "
  for r in codex openrouter fireworks grok gemini; do
    call eval testproj "$p" "RUNNER_EVAL=$r" RUNNER_EVAL_FALLBACK=claude OPENROUTER_FALLBACK=always
    eq "P1 ${p%%=*} on $r: rc and CLIs" "$RC/$(order)" "78/"
    eq "P1 ${p%%=*} on $r: ALERTS lines" "$(grep -c REFUSED "$H/logs/ALERTS.log" 2>/dev/null)" 1
    grep -q '^AGENT_CALL_REFUSED' "$T/out.txt" && ok || bad "P1 $r: the out file must hold the marker"
  done
done
fi

# --- F328: the guard is on for every stage ---------------------------------
if part; then
val() { tr '\0' '\n' < "$T/sink/env.$1" 2>/dev/null | sed -n "s/^$2=//p" | head -1; }
settings() { tr '\0' '\n' < "$T/sink/args.claude" 2>/dev/null | sed -n '/^--settings$/{n;p;}' | head -1; }
# verdict <cli>: what the REAL guard says to a merge, under the marks that this
# child really got. 2 is refused, 0 is allowed.
verdict() {
  local -a m=(); local n
  for n in HARNESS_LANE HARNESS_LANE_GUARDED HARNESS_LANE_PROJECT IRON_LAW_LANES; do has "$1" $n && m+=("$n=$(val "$1" $n)"); done
  jq -nc '{session_id:"s",tool_name:"Bash",tool_input:{command:"gh pr merge 5"}}' \
    | env -u HARNESS_LANE -u HARNESS_LANE_GUARDED -u IRON_LAW_LANES HARNESS="$H" ${m[@]+"${m[@]}"} bash "$H/bin/iron-law-guard.sh" >/dev/null 2>&1
  echo $?
}
hooked() { local f; f=$(settings); [ -f "$f" ] && jq -e '[.hooks.PreToolUse[]?.hooks[]?.command] | any(endswith("/bin/iron-law-guard.sh"))' "$f" >/dev/null 2>&1 && echo yes || echo no; }
shimmed() { case "$(val codex PATH)" in "$H/bin/lane-shims:"*) echo yes ;; *) echo no ;; esac; }
armed() { # armed <tag> <stage> <yes|no> [NAME=value ...]: both wiring points agree
  local t="$1" s="$2" want="$3" mark rc; shift 3
  [ "$want" = yes ] && { mark=1; rc=2; } || { mark=""; rc=0; }
  call "$s" testproj "$@"
  eq "$t $s on claude: rc, hook, mark, verdict" "$RC/$(hooked)/$(val claude HARNESS_LANE_GUARDED)/$(verdict claude)" "0/$want/$mark/$rc"
  call "$s" testproj "RUNNER_$(tr 'a-z-' 'A-Z_' <<<"$s")=codex" "$@"
  eq "$t $s on codex: rc, shims, mark, verdict" "$RC/$(shimmed)/$(val codex HARNESS_LANE_GUARDED)/$(verdict codex)" "0/$want/$mark/$rc"
}
for s in lead-review eval zz-not-listed web-task review; do armed "F328" "$s" yes; done
for s in chat archie orchestrator; do armed "F328 exempt" "$s" no; done
# A nested call of an exempt stage does not take the mark of the stage above it.
armed "SIB inherited mark" chat no HARNESS_LANE_GUARDED=1
armed "SIB a name that only starts like an exempt one" archie-card yes
armed "D1 IRON_LAW_EXEMPT" eval no "IRON_LAW_EXEMPT=eval, mine"
armed "D1 IRON_LAW_EXEMPT replaces the fallback" chat yes "IRON_LAW_EXEMPT=eval, mine"
armed "D1 an explicit list is exact" lead-review no "IRON_LAW_LANES=plan execute"
armed "D1 an explicit list is exact" execute yes "IRON_LAW_LANES=plan execute" HARNESS_STAGE_TEST=1
armed "D1 an explicit list wins over the exempt list" chat yes "IRON_LAW_LANES=chat" "IRON_LAW_EXEMPT=chat"
# The guard alone: its own list, and the mark.
g() { jq -nc '{session_id:"s",tool_name:"Bash",tool_input:{command:"gh pr merge 5"}}' | env -u HARNESS_LANE_GUARDED -u IRON_LAW_LANES "$@" HARNESS="$H" bash "$H/bin/iron-law-guard.sh" >/dev/null 2>&1; echo $?; }
eq "F328 guard: lead-review with no mark" "$(g HARNESS_LANE=lead-review)" 2
eq "F328 guard: another stage with the mark" "$(g HARNESS_LANE=eval HARNESS_LANE_GUARDED=1)" 2
eq "F328 guard: chat with no mark keeps its authority" "$(g HARNESS_LANE=chat)" 0
eq "F328 guard: a mark with no lane is no session of ours" "$(g -u HARNESS_LANE HARNESS_LANE_GUARDED=1)" 0
# A missing guard is an alert for every stage, and the call still runs.
mv "$H/bin/iron-law-guard.sh" "$T/guard.away"
call eval testproj
eq "SIB no guard on the box: rc and alerts" "$RC/$(grep -c 'guard MISSING' "$H/logs/ALERTS.log" 2>/dev/null)" "0/1"
mv "$T/guard.away" "$H/bin/iron-law-guard.sh"
fi

# --- P2: the library is missing, or does not load --------------------------
if part; then
for how in missing broken; do
  rm -f "$LIB"; [ $how = broken ] && printf 'agent_env_unset() { return 1; }\n' > "$LIB"
  for r in claude codex; do
    call eval testproj "RUNNER_EVAL=$r"
    eq "P2 $how on $r: rc and CLIs" "$RC/$(order)" "78/"
    eq "P2 $how on $r: ALERTS lines that name the file" "$(grep -c 'agent-env\.sh' "$H/logs/ALERTS.log" 2>/dev/null)" 1
    grep -q '^AGENT_CALL_REFUSED' "$T/out.txt" && ok || bad "P2 $how: the out file must hold the marker"
    noleak "P2 $how"
  done
done
fi

# --- the catalog against the call sites ------------------------------------
# Literal stages, plus the ones that bin/lib/rb/plan.sh and runner-codex.sh pass
# in a variable.
ROWS=$(cat "$DIR"/catalog/agent-env.d/*.tsv 2>/dev/null | grep -v '^#' | grep .)
SITES=$( { grep -rhoE 'agent-call\.sh" +[a-z][a-z-]*' "$DIR/bin" | awk '{print $2}'; printf '%s\n' plan execute review fix qa claude-cli-smoke; } | sort -u)
[ "$(wc -l <<<"$SITES")" -ge 40 ] && ok || bad "SIB the call-site search found only: $(tr '\n' ' ' <<<"$SITES")"
for s in $SITES; do awk -F'\t' -v s="$s" '$1==s{f=1} END{exit !f}' <<<"$ROWS" && ok || bad "SIB stage $s is at a call site and has no row in catalog/agent-env.d"; done
BADROWS=$(awk -F'\t' 'NF!=3 || $1 !~ /^[a-z][a-z-]*(\/[a-z-]+)?$/ || $3=="" || ($2!="-" && $2!="*_INTERNAL_API_TOKEN" && $2 !~ /^[A-Z][A-Z0-9_]*$/)' <<<"$ROWS")
[ -n "$ROWS" ] && [ -z "$BADROWS" ] && ok || bad "SIB rows with a wrong shape: [$BADROWS]"
D=$(cut -f1,2 <<<"$ROWS" | sort | uniq -d); [ -z "$D" ] && ok || bad "SIB duplicate rows: $D"

# --- the name test covers the eval harness's own scrub list ----------------
eval "$(sed -n '/^scrub_env_names()/,/^}/p' "$DIR/bin/prompt-eval.sh")"
NAMES=$(printf '%s\n' MY_TOKEN MY_SECRET MY_PASSWORD MY_CREDENTIAL SLACK_WEBHOOK MY_DATABASE_URL SOME_PAT MY_APIKEY X_API_KEY \
  GH_TOKEN GITHUB_TOKEN A_SERVICE_ROLE_KEY X_DB_URL POSTGRES_URL POSTGRES_PRISMA_URL)
eq "SIB fixture: scrub_env_names takes every name" "$(scrub_env_names <<<"$NAMES" | wc -l | tr -d ' ')" 15
GOT=$( [ -r "$DIR/bin/lib/agent-env.sh" ] && . "$DIR/bin/lib/agent-env.sh" && for n in $NAMES; do export "$n=$V"; done && agent_env_unset eval claude )
for n in $NAMES; do grep -qx "$n" <<<"$GOT" && ok || bad "SIB $n is a secret name to scrub_env_names and not to agent_env_unset"; done

echo "agent-call-env.bh-11952: $PASS pass, $FAIL fail"
[ "$FAIL" -eq 0 ]
