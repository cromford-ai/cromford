#!/bin/bash
# tests/fixtures/gh-fake.bh-10688/open-pr.sh — BH-10688 codemod fixture: (15) a convertible fake in a file an open PR changes (the skip file). KEEP open-pr.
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
echo ok
