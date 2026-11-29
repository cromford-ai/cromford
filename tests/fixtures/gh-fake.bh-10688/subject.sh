#!/bin/bash
# tests/fixtures/gh-fake.bh-10688/subject.sh — BH-10688 codemod fixture: (7) the case subject is "$1 $2". KEEP subject.
# Not a suite: tests/gh-fake-codemod.bh-10688-test.sh lists it and asserts the
# codemod keeps it, unchanged, with the reason above.
set -uo pipefail
. "$(dirname "$0")/lib/scratch.sh" || exit 1
mkdir -p "$T/fakebin" "$T/bin"
cat > "$T/fakebin/gh" <<'GH'
#!/bin/bash
case "$1 $2" in
  "pr list") echo '[]' ;;
esac
GH
chmod +x "$T/fakebin/gh"
echo ok
