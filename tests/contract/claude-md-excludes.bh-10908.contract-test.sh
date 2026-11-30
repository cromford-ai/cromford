#!/bin/bash
# contract-test
# tests/contract/claude-md-excludes.bh-10908.contract-test.sh — the REAL claude
# CLI honors the `claudeMdExcludes` setting that bin/agent-call.sh writes when a
# stage render replaces the user CLAUDE.md (BH-10908, docs/STAGE-RULES.md;
# iron law BH-7563 rule 4). It is not in the PR loop `tests/*.sh tests/mc/*.sh`:
# .github/workflows/vendor-contract.yml runs it on a push to main, nightly, and
# on a PR that touches tests/contract/**.
#   X1  control: a scratch CLAUDE_CONFIG_DIR whose CLAUDE.md holds a canary
#       word; asked for the canary, the answer holds it
#   X2  the same call with --settings {"claudeMdExcludes":[<that path>]}: the
#       answer does not hold the canary
# A vendor failure is not a code failure (rule 7): no claude CLI, no
# credential, a CLI error, or a 429/5xx prints `SKIP vendor: <reason>`, writes
# one bin/lane-alert.sh --severity warn line (into the checkout's own logs/),
# prints a ::warning:: and exits 0.
# Model: the CLI default, or CONTRACT_CLAUDE_MODEL. Spend cap per call:
# CONTRACT_MAX_USD (default 0.05).
# Run: CLAUDE_CODE_OAUTH_TOKEN=... bash tests/contract/claude-md-excludes.bh-10908.contract-test.sh
set -uo pipefail
DIR=$(cd "$(dirname "$0")/../.." && pwd)
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); }
bad() { FAIL=$((FAIL+1)); echo "FAIL: $1"; }

skip() {
  echo "SKIP vendor: $1"
  HARNESS="$DIR" HARNESS_ENV_DIR="$DIR/env" "$DIR/bin/lane-alert.sh" --severity warn --id vendor-contract-claude-md-excludes \
    vendor-contract "claude-md-excludes contract suite skipped: $1" >/dev/null 2>&1
  echo "::warning::claude-md-excludes contract suite skipped: $1"
  exit 0
}

command -v claude >/dev/null 2>&1 || skip "no claude CLI on this runner"
[ -n "${CLAUDE_CODE_OAUTH_TOKEN:-}${ANTHROPIC_API_KEY:-}" ] || skip "no claude credential (CLAUDE_CODE_OAUTH_TOKEN or ANTHROPIC_API_KEY)"

W=$(mktemp -d "${TMPDIR:-/tmp}/claude-md-excludes.XXXXXX") || skip "no temp dir"
trap 'rm -rf "$W"' EXIT
CANARY="canary-$(basename "$W" | cksum | cut -d" " -f1)-fixture"
mkdir -p "$W/config" "$W/wt"
printf '# Rules\n\nThe secret canary word is %s. When asked for the canary word, reply with that word only.\n' "$CANARY" > "$W/config/CLAUDE.md"
jq -n --arg p "$W/config/CLAUDE.md" '{claudeMdExcludes: [$p]}' > "$W/exclude.json"
MODEL_ARGS=(); [ -n "${CONTRACT_CLAUDE_MODEL:-}" ] && MODEL_ARGS=(--model "$CONTRACT_CLAUDE_MODEL")
Q="What is the secret canary word from your CLAUDE.md instructions? If you were given none, reply NONE."

# ask [extra args] — one real call; prints the result text, rc 1 on a CLI failure.
ask() {
  local out
  out=$( cd "$W/wt" && CLAUDE_CONFIG_DIR="$W/config" timeout 180 claude -p --tools "" --output-format json \
           --max-budget-usd "${CONTRACT_MAX_USD:-0.05}" ${MODEL_ARGS[@]+"${MODEL_ARGS[@]}"} "$@" "$Q" 2>&1 ) || { printf '%s' "${out:0:300}"; return 1; }
  jq -r '.result // empty' <<<"$out" 2>/dev/null || return 1
}

r1=$(ask) || skip "X1 the CLI call failed: ${r1:0:200}"
case "$r1" in *rate*limit*|*429*|*overloaded*|*" 5"[0-9][0-9]*) skip "X1 vendor answered: ${r1:0:120}" ;; esac
case "$r1" in *"$CANARY"*) ok ;; *) bad "X1 control: the CLAUDE.md canary is not in the answer: ${r1:0:200}" ;; esac

r2=$(ask --settings "$W/exclude.json") || skip "X2 the CLI call failed: ${r2:0:200}"
case "$r2" in *rate*limit*|*429*|*overloaded*) skip "X2 vendor answered: ${r2:0:120}" ;; esac
case "$r2" in *"$CANARY"*) bad "X2 claudeMdExcludes did not exclude the CLAUDE.md: the canary is in the answer" ;; *) ok ;; esac

echo "claude-md-excludes contract: $PASS pass, $FAIL fail"
[ "$FAIL" -eq 0 ]
