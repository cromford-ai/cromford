#!/bin/bash
# tests/execute-ticket-key.bh-11155-test.sh — BH-11155 scope item 5: the
# execute ledger key is the TICKET plus its plan hash, not the build fp.
#
# Before: CC keyed the execute call on BUILD_CALL_FP (the ticket fp plus the
# origin/main sha, empty when the thread signal is missing). Every rebuild got
# a new key, so all 158 failed execute ledger rows had attempts=1 and no
# rebuild ever read the checkpoint the build before it left.
# Now: bin/lib/rb/execute.sh sets EXEC_CALL_FP=<KEY>:x<sha256(plan.md)[0:16]>,
# and CC's execute arm, ecb_start_prompt, ecb_record and ecb_park use it.
#
#   K1 two builds of FX-1, the same plan.md, two DIFFERENT build fps: one
#      ledger row under FX-1:x<hash16>; build 2 starts from build 1's
#      checkpoint (the resume prompt); the row's attempts is 2.
#   K2 a different plan.md is a different key: build 2 gets the plan prompt.
#   K3 no plan.md: the key falls back to BUILD_CALL_FP (the old path).
#   K4 no build fp (the thread signal was missing: 1,170 of 1,361 execute
#      rows) and a plan.md: the call still gets the ticket key.
#
# This suite DRIVES the real code, the way tests/execute-resume.bh-9123-test.sh
# does: CC and the `execute prompt` / `execute result` blocks cut from the
# flattened pipeline, the REAL bin/agent-call.sh against a fake claude on PATH,
# and the REAL jobs worker on a node:sqlite file. No network, no vendor. Each
# case has its own plan text, so no case shares a row with another.
#
# Run from anywhere: tests/execute-ticket-key.bh-11155-test.sh (exit 0 = pass)
set -uo pipefail
. "$(dirname "$0")/lib/scratch.sh" || exit 1
DIR=$(cd "$(dirname "$0")/.." && pwd)
. "$DIR/tests/lib/rb-all.sh" || exit 1
. "$DIR/tests/lib/model-route-stub.sh" || exit 1
. "$DIR/tests/lib/ledger-worker-fake.bh-9064.sh" || exit 1
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); }
bad() { FAIL=$((FAIL+1)); echo "FAIL: $1"; }
command -v jq >/dev/null || { echo "jq missing — skipping"; exit 0; }
command -v node >/dev/null || { echo "node missing — skipping"; exit 0; }
node -e 'require("node:sqlite")' 2>/dev/null || { echo "node:sqlite missing — skipping"; exit 0; }

export HOME="$T/home"; mkdir -p "$HOME"
git config --global user.email harness@localhost >/dev/null 2>&1
git config --global user.name  harness           >/dev/null 2>&1
git config --global init.defaultBranch main      >/dev/null 2>&1

# --- the scratch harness ------------------------------------------------------
H="$T/h"
mkdir -p "$H/bin/lib/jobs" "$T/fakebin" "$H/flags" "$H/locks" "$H/logs" "$H/state"
mrs_fixture "$H" fixproj
# One claude model, so a failed call is not retried on a second model inside
# agent-call: each fake-claude call below is one execute call of the build.
for R in claude.ladder claude.ladder@fixproj; do printf '0\tclaude-fable-5-1\tclaude\n' > "$H/state/model-routes/$R.tsv"; done
for S in bin/agent-call.sh bin/jobs-client.sh bin/lib/jobs/agent-call-ledger.sh \
         bin/lib/execute-checkpoint-brief.sh bin/lib/stage-prompt.sh bin/lib/execute-empty.sh; do
  ( cd "$DIR" && scratch_install_closure "$S" "$H" ) >/dev/null || { echo "FAIL: could not install the closure of $S"; exit 1; }
done
printf '#!/bin/bash\nexit 0\n' > "$H/bin/beat.sh"
printf '#!/bin/bash\necho "test rules"\n' > "$H/bin/sync-agent-rules.sh"
lwf_install "$T/fakebin" "$T/jobs.db"

# The fake vendor. It logs its argv and its prompt (stdin) per call, makes one
# commit in the worktree, then ends with the next rc of $FC_PLAN (one word per
# call). An argv it does not know is exit 99: no real vendor is ever reached.
cat > "$T/fakebin/claude" <<'EOF'
#!/bin/bash
case " $* " in *" --help "*) echo "  --resume <id>   resume a session"; exit 0 ;; esac
case " $* " in *" -p "*|*" --print "*) ;; *) echo "fake claude: unknown argv $*" >&2; exit 99 ;; esac
n=$(( $(cat "$FC_DIR/n" 2>/dev/null || echo 0) + 1 )); echo "$n" > "$FC_DIR/n"
printf '%s\n' "$*" > "$FC_DIR/argv.$n"
# The session file claude keeps, when the case says it is on this box.
sid=""; prev=""; for a in "$@"; do [ "$prev" = --session-id ] && sid=$a; prev=$a; done; prev=""
if [ -n "$sid" ] && [ "${FC_TRANSCRIPT:-0}" = 1 ]; then
  mkdir -p "${CLAUDE_CONFIG_DIR:-$HOME/.claude}/projects/-fixture-wt"
  echo '{"type":"fixture"}' > "${CLAUDE_CONFIG_DIR:-$HOME/.claude}/projects/-fixture-wt/$sid.jsonl"
fi
cat > "$FC_DIR/prompt.$n" 2>/dev/null
for a in "$@"; do [ "${prev:-}" = -p ] && [ "$a" != -p ] && printf '%s' "$a" >> "$FC_DIR/prompt.$n"; prev=$a; done
echo "fixture step $n" > "step-$n.txt"; git add -A >/dev/null 2>&1; git commit -qm "feat: fixture step $n" >/dev/null 2>&1
rc=$(printf '%s\n' $FC_PLAN | sed -n "${n}p"); rc=${rc:-0}
[ "$rc" = 0 ] && { echo "{\"result\":\"done $n\",\"usage\":{\"input_tokens\":10,\"output_tokens\":2},\"total_cost_usd\":0.01}"; exit 0; }
echo "fixture stop rc $rc" >&2; exit "$rc"
EOF
cat > "$T/fakebin/timeout" <<'EOF'
#!/bin/bash
[ "${1:-}" = "--kill-after" ] && shift 2
case "${1:-}" in --kill-after=*) shift ;; esac
shift
exec "$@"
EOF
chmod +x "$T/fakebin/"* "$H/bin/beat.sh" "$H/bin/sync-agent-rules.sh"

# --- the three blocks, cut by their markers from the flattened pipeline -------
RB_ALL=$(rb_all "$DIR" "$T/run-build.all.sh") || { echo "FAIL: rb_all could not flatten bin/run-build.sh"; exit 1; }
cut_block() { awk -v n="$1" 'index($0,"# >>> " n)==1{f=1;next} index($0,"# <<< " n)==1{exit} f' "$RB_ALL" > "$2"; }
cut_block "lane checkpoints" "$T/ckpt.sh"
cut_block "execute prompt"   "$T/prompt.sh"
cut_block "execute result"   "$T/result.sh"
# CC() itself: the function the pipeline defines, from `CC() {` to its closing `}`.
awk '/^CC\(\) \{/{f=1} f{print} f&&/^\}/{exit}' "$RB_ALL" > "$T/cc.sh"
for B in ckpt cc prompt result; do
  [ -s "$T/$B.sh" ] && bash -n "$T/$B.sh" 2>/dev/null && ok || bad "could not cut a parsing '$B' block — markers missing?"
done

N=0
# fresh <case> [plan-tag] — a repo on ticket/fx-1 with a bare origin, a build
# dir and an empty fake-claude log. The plan text carries <plan-tag> (default
# <case>), so two builds with one tag share one plan hash. Sets WT BUILD FC.
fresh() {
  N=$((N+1))
  WT="$T/wt$N"; BUILD="$T/build$N"; FC="$T/fc$N"
  git init --bare -q "$T/origin$N.git"; git init -q "$WT"; mkdir -p "$BUILD" "$FC"
  ( cd "$WT" && echo base > base.txt && git add -A >/dev/null && git commit -qm base >/dev/null \
    && git remote add origin "$T/origin$N.git" && git push -q -u origin main >/dev/null 2>&1 \
    && git checkout -qb ticket/fx-1 >/dev/null 2>&1 )
  cat > "$BUILD/plan.md" <<'PLAN'
# Plan: FX-1

## Acceptance tests

- `tests/step-one.fixture-test.sh`: the first step works.
- `tests/never-written.fixture-test.sh`: the second step works.

## Size
PLAN
  printf '\n<!-- fixture plan: %s -->\n' "${2:-$1}" >> "$BUILD/plan.md"
}
# next_build — a NEW build dir and fake-claude log on the same worktree.
next_build() { N=$((N+1)); BUILD="$T/build$N"; FC="$T/fc$N"; mkdir -p "$BUILD" "$FC"; }
key_of() { printf 'FX-1:x%s' "$(sha256sum < "$1" | cut -c1-16)"; }
# drive <build-fp> [VAR=VAL ...] — run the prompt + result blocks once, as
# rb_execute does, with BUILD_CALL_FP=<build-fp>. Prints "<rc> <RESULT|none>".
drive() {
  local bfp="$1"; shift
  ( unset AGENT_CALL_FP AGENT_LEDGER AGENT_LEDGER_MAX_ATTEMPTS LADDER_RESUME_SID CALL_GUARD_MAX_MAP EXEC_CALL_FP
    export PATH="$T/fakebin:$PATH" HARNESS="$H" FC_DIR="$FC" \
           JOBS_URL="https://jobs.test" HARNESS_SECRET="tok-fixture-bh11155" LWF_SECRET="tok-fixture-bh11155" \
           JOBS_RETRIES=0 JOBS_BOX=fixturebox CLAUDE_CODE_OAUTH_TOKEN=tok-fixture ANTHROPIC_API_KEY= \
           OPENROUTER_API_KEY= FIREWORKS_API_KEY= CODEX_API_KEY= OPENAI_API_KEY= ACCOUNT_ROUTING=0 \
           LADDER_TIER2_GROK=0 LADDER_BACKOFF_SECS=0 LADDER_SAME_RETRIES=0 \
           AGENT_CALL_RUNNERS= AGENT_CALL_LEDGER=0 RUNNER_EXECUTE=claude RUNNER_EXECUTE_FALLBACK= \
           LANE_GATE_DISABLE=1 LLM_GATE_DISABLE=1 CHECKPOINTS=0 \
           SP_STAGES_DIR="$DIR/prompts/stages" CONTEXT_BUDGETS="$DIR/catalog/context-budgets.json" FC_PLAN="${FC_PLAN:-0}" "$@"
    set -uo pipefail
    PROJECT=fixproj; KEY=FX-1; BASE=main; BRANCH=ticket/fx-1; BUILD_CALL_FP="$bfp"
    EXECUTE_MODEL=claude-fable-5-1 EXECUTE_TIMEOUT_SECS=60 CG_ORIENT="" VMAP_ORIENT="map fixture"
    CKPT_RESUME_NOTE=""; KIND_EXEC_NOTE=""; REROUTE_EXEC_NOTE=""
    STAMP() { echo '2026-11-30 00:00:00Z'; }
    RESULT() { echo "$*" > "$BUILD/RESULT"; }
    BB() { :; }; STAGE_LANE_DEFER() { :; }
    cd "$WT" || exit 9
    . "$T/ckpt.sh"
    . "$T/cc.sh"
    CKPT_SQUASH_WIP() { :; }
    . "$H/bin/lib/stage-prompt.sh"
    . "$H/bin/lib/execute-checkpoint-brief.sh"
    . "$T/prompt.sh"
    . "$T/result.sh" ) >"$BUILD/drive.out" 2>&1
  echo "$? $(cat "$BUILD/RESULT" 2>/dev/null || echo none)"
}
calls() { cat "$FC/n" 2>/dev/null || echo 0; }
row() { lwf_sql "SELECT status, attempts, checkpoint FROM agent_call_ledger WHERE project='fixproj' AND stage='execute' AND fp=?" "$1" \
          | jq -r '"\(.status) \(.attempts) \(.checkpoint // "")"'; }
nrows() { lwf_sql "SELECT fp FROM agent_call_ledger WHERE project='fixproj' AND stage='execute' AND fp LIKE ?" "$1" | jq -s 'length'; }
# Build 1 of K1/K2 has no execute-resume template: its rc 124 records the
# checkpoint on the row (ecb_record) and does not relaunch, so build 1 is
# exactly one execute call that a timeout ended.
mkdir -p "$T/stages-no-resume"; cp "$DIR/prompts/stages/"*.md "$T/stages-no-resume/"; rm -f "$T/stages-no-resume/execute-resume.md"

# --- K1. two builds, one plan: one key, build 2 resumes, attempts 2 ----------
fresh k1 plan-k1
K1KEY=$(key_of "$BUILD/plan.md"); PLAN1="$BUILD/plan.md"
OUT=$(FC_PLAN="124" drive "FX-1:k1-build1-mainsha-a" SP_STAGES_DIR="$T/stages-no-resume")
[ "$(calls)" = 1 ] && ok || bad "K1a build 1 want 1 call, got $(calls) ($OUT; $(tail -3 "$BUILD/drive.out"))"
grep -qF "EXECUTE ledger key $K1KEY (ticket + plan hash)" "$BUILD/pipeline.log" 2>/dev/null && ok || bad "K1b build 1 pipeline.log does not name the key $K1KEY"
case "$(row "$K1KEY")" in "failed 1 ticket/fx-1@"*) ok ;; *) bad "K1c after build 1 the row of $K1KEY is '$(row "$K1KEY")', want failed 1 with a checkpoint" ;; esac
[ "$(nrows 'FX-1:k1-build1%')" = 0 ] && ok || bad "K1d build 1 wrote a row under its build fp"
next_build; cp "$PLAN1" "$BUILD/plan.md"
OUT=$(FC_PLAN="0" drive "FX-1:k1-build2-mainsha-b")
[ "$(calls)" = 1 ] && ok || bad "K1e build 2 want 1 call, got $(calls) ($OUT)"
grep -qF 'DO NOT START OVER FROM THE PLAN' "$FC/prompt.1" 2>/dev/null && ok || bad "K1f build 2 did not start from build 1's checkpoint (no resume prompt)"
grep -q 'EXECUTE resume: the ledger row carries checkpoint ticket/fx-1@' "$BUILD/pipeline.log" 2>/dev/null && ok || bad "K1g build 2 pipeline.log names no ledger checkpoint"
case "$(row "$K1KEY")" in "ok 2 "*) ok ;; *) bad "K1h after build 2 the row of $K1KEY is '$(row "$K1KEY")', want ok 2" ;; esac
[ "$(nrows 'FX-1:k1-%')" = 0 ] && ok || bad "K1i a row was written under a build fp"

# --- K2. a different plan is a different key ---------------------------------
fresh k2 plan-k2-first
K2A=$(key_of "$BUILD/plan.md")
OUT=$(FC_PLAN="124" drive "FX-1:k2-build" SP_STAGES_DIR="$T/stages-no-resume")
case "$(row "$K2A")" in "failed 1 ticket/fx-1@"*) ok ;; *) bad "K2a build 1 row '$(row "$K2A")'" ;; esac
next_build; printf '# Plan: FX-1\n\n## Acceptance tests\n\n- a different plan.\n\n<!-- fixture plan: plan-k2-second -->\n' > "$BUILD/plan.md"
K2B=$(key_of "$BUILD/plan.md")
[ "$K2A" != "$K2B" ] && ok || bad "K2b two plan texts gave one key $K2A"
OUT=$(FC_PLAN="0" drive "FX-1:k2-build")
grep -qF 'Execute the plan at' "$FC/prompt.1" 2>/dev/null && ok || bad "K2c a new plan must get the plan prompt, not the old checkpoint"
case "$(row "$K2B")" in "ok 1"*) ok ;; *) bad "K2d the new plan's row '$(row "$K2B")', want ok 1" ;; esac
case "$(row "$K2A")" in "failed 1 "*) ok ;; *) bad "K2e the first plan's row moved: '$(row "$K2A")'" ;; esac

# --- K3. no plan.md: the build fp is the key, as before -----------------------
fresh k3
rm -f "$BUILD/plan.md"
OUT=$(FC_PLAN="0" drive "FX-1:k3-buildfp")
[ "$(calls)" = 1 ] && ok || bad "K3a want 1 call with no plan.md, got $(calls) ($OUT)"
case "$(row "FX-1:k3-buildfp")" in "ok 1"*) ok ;; *) bad "K3b no plan.md: the row under the build fp is '$(row "FX-1:k3-buildfp")', want ok 1" ;; esac
grep -q 'EXECUTE ledger key' "$BUILD/pipeline.log" 2>/dev/null && bad "K3c no plan.md still logged a ticket key" || ok

# --- K4. no build fp, a plan.md: the ticket key still keys the call ---------
fresh k4 plan-k4
K4KEY=$(key_of "$BUILD/plan.md")
OUT=$(FC_PLAN="0" drive "")
[ "$(calls)" = 1 ] && ok || bad "K4a want 1 call with no build fp, got $(calls) ($OUT)"
case "$(row "$K4KEY")" in "ok 1"*) ok ;; *) bad "K4b no build fp: the row of $K4KEY is '$(row "$K4KEY")', want ok 1" ;; esac

echo "execute-ticket-key.bh-11155: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
