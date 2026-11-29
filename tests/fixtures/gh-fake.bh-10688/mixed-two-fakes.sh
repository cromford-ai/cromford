#!/bin/bash
# tests/fixtures/gh-fake.bh-10688/mixed-two-fakes.sh — BH-10688 codemod fixture: (13) one convertible gh heredoc and one that is not: the suite is not touched.
# Not a suite: tests/gh-fake-codemod.bh-10688-test.sh lists it and asserts the
# codemod keeps it, unchanged, with the reason above.
set -uo pipefail
. "$(dirname "$0")/lib/scratch.sh" || exit 1
mkdir -p "$T/fakebin" "$T/bin"
cat > "$T/fakebin/gh" <<'GH'
#!/bin/bash
case "$*" in
  *"pr list"*) echo '[]' ;;
esac
exit 0
GH
chmod +x "$T/fakebin/gh"
cat > "$T/bin/gh" <<'GH'
#!/bin/bash
case "$*" in
  *"pr list"*) jq -nc '[]' ;;
esac
GH
chmod +x "$T/bin/gh"
echo ok
