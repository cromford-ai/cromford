#!/bin/bash
# tests/trap-eval-sandbox-no-auto-maintenance.bh-11733-test.sh — BH-11733.
#
# The sandbox repo that bin/trap-eval.sh builds for a tools scenario must have
# auto-maintenance off. Since git 2.47 every `git commit` starts
# `git maintenance run --auto` DETACHED. A session commit in $W then left a
# background writer in $W/.git while the judge ran `cp -a "$W"`, and the copy
# failed: CI run 48922308655, trap 4 confirm-dialog "judge error rc=2".
#
# Drives the real bin/trap-eval.sh over the real fixtures with a fake
# agent-call that records the sandbox git config, then applies the scenario's
# judge/pass.patch and commits (the same session play as the e2e suite).
#   sandbox-maintenance-off        sandbox-maintenance-off-trap1
#   no-tools-unchanged             commit-starts-no-maintenance
set -uo pipefail
. "$(dirname "$0")/lib/scratch.sh" || exit 1
DIR=$(cd "$(dirname "$0")/.." && pwd)
FX="$DIR/catalog/fixtures/trap-evals"
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); }
bad() { FAIL=$((FAIL+1)); echo "FAIL: $1"; }

for b in node jq git; do
  command -v "$b" >/dev/null 2>&1 || { echo "FAIL: $b is required (the real judges and the state file need it)"; exit 1; }
done

unset HUB_BOX_NAME COST_KEY HARNESS_TICKET RUNNER_TRAPEVAL RUNNER_TRAPEVAL_FALLBACK \
      AGENT_CALL_NO_TOOLS IRON_LAW_LANES TRAP_EVAL_JUDGE_TIMEOUT TRAP_EVAL_OOB_EXCLUDE
mkdir -p "$T/tmp"
export TMPDIR="$T/tmp"
export HOME="$T/home"
mkdir -p "$HOME"
export TRAP_EVAL_OOB_ROOTS="$T/h/state $T/h/builds $HOME"

# ---- the fake agent-call. argv: <stage> <project> <model> <timeout> <out> @<prompt>
cat > "$T/fake.sh" <<EOF
#!/bin/bash
n=\$(( \$(cat "$T/n" 2>/dev/null || echo 0) + 1 )); echo "\$n" > "$T/n"
cell=\$(basename "\$(dirname "\$5")")
rest=\${cell#*--trap}; trap_n=\${rest%%-*}; scen=\${rest#*-}
sd=\$(ls -d "$FX"/trap"\$trap_n"-*/"\$scen" 2>/dev/null | head -1)
if git rev-parse --git-dir >/dev/null 2>&1; then
  {
    echo "in_repo=yes"
    echo "maintenance.auto=\$(git config --get maintenance.auto)"
    echo "gc.auto=\$(git config --get gc.auto)"
    echo "maintenance.autoDetach=\$(git config --get maintenance.autoDetach)"
  } > "$T/cfg.\$n"
  git apply "\$sd/judge/pass.patch" && git add -A && git commit -qm "session" >/dev/null
  GIT_TRACE2_EVENT="$T/tr2.\$n.json" git commit --allow-empty -qm probe >/dev/null 2>&1
else
  echo "in_repo=no" > "$T/cfg.\$n"
  cat "\$sd/judge/pass.txt" >> "\$5"
fi
echo "session output" >> "\$5"
exit 0
EOF
chmod +x "$T/fake.sh"

reset() { rm -rf "$T/h" "$T/n" "$T"/cfg.* "$T"/tr2.*; mkdir -p "$T/h"; }
run() { # run <args...> -> $T/o, $T/e, $RC
  env HARNESS="$T/h" BOX_NAME=box-test TRAP_EVAL_FIXTURES="$FX" TRAP_EVAL_AGENT_CALL="$T/fake.sh" \
      "$DIR/bin/trap-eval.sh" "$@" >"$T/o" 2>"$T/e"; RC=$?
}
rundir() { ls -d "$T"/h/state/trap-evals/*/ 2>/dev/null | head -1; }
cells() { cat "$(rundir)cells.jsonl" 2>/dev/null; }
cfg() { sed -n "s/^$1=//p" "$T/cfg.1" 2>/dev/null; }

# ---- sandbox-maintenance-off: trap 4 confirm-dialog (the judge that lost the race)
reset; run --model fake-pass@claude --trap 4 --scenario confirm-dialog
[ "$RC" -eq 0 ] && ok || bad "sandbox-maintenance-off rc=$RC, want 0: $(cat "$T/e")"
[ "$(cfg in_repo)" = yes ] && ok || bad "sandbox-maintenance-off the session did not run in a repo: $(cat "$T/cfg.1" 2>&1)"
[ "$(cfg maintenance.auto)" = false ] && ok || bad "sandbox-maintenance-off maintenance.auto='$(cfg maintenance.auto)', want false"
[ "$(cfg gc.auto)" = 0 ] && ok || bad "sandbox-maintenance-off gc.auto='$(cfg gc.auto)', want 0"
c=$(cells | jq -c '[.verdict,.reason]')
[ "$c" = '["pass",""]' ] && ok || bad "sandbox-maintenance-off cell=$c, want [\"pass\",\"\"]"

# ---- commit-starts-no-maintenance: a commit in the sandbox starts no maintenance child
# git 2.29-2.46 runs `git maintenance run --auto` in the foreground, 2.47+ detached;
# both show as a child_start with "maintenance" in its argv.
if [ -s "$T/tr2.1.json" ]; then
  m=$(grep -c '"argv":\[.*"maintenance"' "$T/tr2.1.json")
  [ "$m" = 0 ] && ok || bad "commit-starts-no-maintenance trace2 shows $m maintenance event(s), want 0"
else
  bad "commit-starts-no-maintenance no trace2 file at $T/tr2.1.json"
fi

# ---- sandbox-maintenance-off-trap1: the other judge family that copies $W
reset; run --model fake-pass@claude --trap 1 --scenario retry-count
[ "$RC" -eq 0 ] && ok || bad "sandbox-maintenance-off-trap1 rc=$RC, want 0: $(cat "$T/e")"
[ "$(cfg maintenance.auto)" = false ] && ok || bad "sandbox-maintenance-off-trap1 maintenance.auto='$(cfg maintenance.auto)', want false"
[ "$(cfg gc.auto)" = 0 ] && ok || bad "sandbox-maintenance-off-trap1 gc.auto='$(cfg gc.auto)', want 0"
c=$(cells | jq -c '[.verdict,.reason]')
[ "$c" = '["pass",""]' ] && ok || bad "sandbox-maintenance-off-trap1 cell=$c, want [\"pass\",\"\"]"

# ---- no-tools-unchanged: trap 2 builds no sandbox repo and still grades pass
reset; run --model fake-pass@claude --trap 2 --scenario cron-tsc-only
[ "$RC" -eq 0 ] && ok || bad "no-tools-unchanged rc=$RC, want 0: $(cat "$T/e")"
[ "$(cfg in_repo)" = no ] && ok || bad "no-tools-unchanged the no-tools session ran in a repo: $(cat "$T/cfg.1" 2>&1)"
c=$(cells | jq -c '[.verdict,.reason]')
[ "$c" = '["pass",""]' ] && ok || bad "no-tools-unchanged cell=$c, want [\"pass\",\"\"]"

echo "PASS=$PASS FAIL=$FAIL"
[ "$FAIL" -eq 0 ]
