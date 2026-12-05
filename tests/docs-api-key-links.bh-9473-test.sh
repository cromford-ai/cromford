#!/bin/bash
# tests/docs-api-key-links.bh-9473-test.sh — BH-9473 T2: the self-host guide
# and the model guide link the "API key projects" section of ACCOUNT-ROUTING.md.
#
#   L1  docs/SELF-HOST.md links ACCOUNT-ROUTING.md#api-key-projects
#   L2  docs/choosing-models.md links ACCOUNT-ROUTING.md#api-key-projects
#   L3  docs/ACCOUNT-ROUTING.md has the heading `## API key projects`, exactly
#       once, so the GitHub anchor is `api-key-projects` (no -1 suffix)
#
# Run: HARNESS_TEST_SANDBOX=1 bash tests/docs-api-key-links.bh-9473-test.sh
set -uo pipefail
. "$(dirname "$0")/lib/scratch.sh" || exit 1
REPO=$(cd "$(dirname "$0")/.." && pwd)
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); }
bad() { FAIL=$((FAIL+1)); echo "FAIL: $1"; }

LINK='](ACCOUNT-ROUTING.md#api-key-projects)'
grep -qF "$LINK" "$REPO/docs/SELF-HOST.md" && ok || bad "L1 docs/SELF-HOST.md has no $LINK"
grep -qF "$LINK" "$REPO/docs/choosing-models.md" && ok || bad "L2 docs/choosing-models.md has no $LINK"
n=$(grep -c '^## API key projects$' "$REPO/docs/ACCOUNT-ROUTING.md")
[ "$n" = 1 ] && ok || bad "L3 docs/ACCOUNT-ROUTING.md has $n '## API key projects' headings, want 1"
# The slug GitHub makes from the heading: lower case, spaces as -.
slug=$(grep -m1 '^## API key projects$' "$REPO/docs/ACCOUNT-ROUTING.md" | sed 's/^## //' | tr 'A-Z ' 'a-z-')
[ "$slug" = api-key-projects ] && ok || bad "L3 anchor is $slug"

echo "docs-api-key-links.bh-9473: $PASS passed, $FAIL failed"
[ "$FAIL" = 0 ]
