#!/bin/bash
# tests/workflow-actions-pinned.bh-10531-test.sh — BH-10531 item 13 (ported from
# the #9272 Cromford PR 6 test): every third-party action in harness-ci.yml,
# ci-image.yml and the SOURCE fragments of harness-ci.yml (config/harness-ci/)
# is pinned to a full 40-hex commit SHA with a `# vX.Y.Z` comment. A moved tag
# then cannot change what CI runs, and a later `bin/render-ci-workflow.sh
# --write` cannot bring `@v4` back. Local actions (`./...`) and `docker://`
# images are out of scope.
set -uo pipefail
DIR=$(cd "$(dirname "$0")/.." && pwd)
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); }
bad() { FAIL=$((FAIL+1)); echo "FAIL: $1"; }

# bash regex, no pipe into grep -q (a SIGPIPE race under pipefail).
PIN_RE='^[A-Za-z0-9_.-]+/[A-Za-z0-9_./-]+@[0-9a-f]{40}\ #\ v[0-9]+\.[0-9]+\.[0-9]+[[:space:]]*$'
USES_RE='^[[:space:]-]*(- )?uses:[[:space:]]+(.*)$'

# ── A. the rule itself: near misses are red, the pinned form is green ────────
SHA40=11d5960a326750d5838078e36cf38b85af677262
for ref in 'actions/checkout@v4' 'actions/checkout@main' \
           "actions/checkout@${SHA40:0:39} # v4.4.0" "actions/checkout@$SHA40" \
           "actions/checkout@$SHA40 # v4"; do
  [[ $ref =~ $PIN_RE ]] && bad "A: near miss passes the pin rule: $ref" || ok
done
for ref in "actions/checkout@$SHA40 # v4.4.0" "actions/cache/restore@$SHA40 # v4.3.0"; do
  [[ $ref =~ $PIN_RE ]] && ok || bad "A: pinned form fails the pin rule: $ref"
done

# ── B. every workflow and fragment line ──────────────────────────────────────
# check_file <label> <file>: every `uses:` line in the file is pinned.
check_file() {
  local label=$1 f=$2 line ref n=0
  [ -f "$f" ] || { bad "$label: $f is missing"; return; }
  while IFS= read -r line; do
    [[ $line =~ $USES_RE ]] || continue
    n=$((n+1)); ref=${BASH_REMATCH[2]}
    case "$ref" in ./*|docker://*) continue ;; esac
    if [[ $ref =~ $PIN_RE ]]; then ok
    else bad "$label: not pinned to a SHA with a # vX.Y.Z comment: $ref"; fi
  done < "$f"
  [ "$n" -gt 0 ] && ok || bad "$label: no uses: lines found (the check read nothing)"
}

check_file harness-ci.yml "$DIR/.github/workflows/harness-ci.yml"
check_file ci-image.yml "$DIR/.github/workflows/ci-image.yml"
NFRAG=0
for frag in "$DIR"/config/harness-ci/*.yml "$DIR"/config/harness-ci/*/*.yml; do
  [ -f "$frag" ] || continue
  # A fragment with no `uses:` line is normal: check only the ones that have one.
  if grep -qE '^[[:space:]-]*(- )?uses:[[:space:]]' "$frag"; then
    NFRAG=$((NFRAG+1))
    check_file "config/harness-ci/${frag#"$DIR"/config/harness-ci/}" "$frag"
  fi
done
[ "$NFRAG" -gt 0 ] && ok || bad "B: no config/harness-ci fragment holds a uses: line (the glob read nothing)"

# BH-10006: the determinism checkout keeps its fetch-depth 2 beside the pin.
grep -q 'fetch-depth: 2' "$DIR/config/harness-ci/130-determinism/010-checkout.yml" && ok \
  || bad "B: 130-determinism/010-checkout.yml lost its BH-10006 fetch-depth: 2"

# ── C. the committed render equals the source ────────────────────────────────
if [ -x "$DIR/bin/render-ci-workflow.sh" ]; then
  RO=$(HARNESS_TEST_SANDBOX=1 "$DIR/bin/render-ci-workflow.sh" --check 2>&1); RC=$?
  [ "$RC" = 0 ] && ok || bad "C: render-ci-workflow.sh --check rc=$RC: ${RO:0:400}"
else bad "C: bin/render-ci-workflow.sh is missing"; fi

echo "workflow-actions-pinned: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
