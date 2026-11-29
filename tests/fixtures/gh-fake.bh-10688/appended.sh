#!/bin/bash
# tests/fixtures/gh-fake.bh-10688/appended.sh — BH-10688 codemod fixture: (adversarial) the fake is appended to after the heredoc (cat >>). KEEP path-reused.
# Not a suite: tests/gh-fake-codemod.bh-10688-test.sh lists it and asserts the
# codemod keeps it, unchanged, with the reason above.
set -uo pipefail
. "$(dirname "$0")/lib/scratch.sh" || exit 1
mkdir -p "$T/fakebin" "$T/bin"
cat > "$T/fakebin/gh" <<'GH'
#!/bin/bash
echo '[]'
GH
cat >> "$T/fakebin/gh" <<'GH'
exit 3
GH
chmod +x "$T/fakebin/gh"
echo ok
