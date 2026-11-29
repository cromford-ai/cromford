#!/bin/bash
# tests/fixtures/gh-fake.bh-10688/curl-only.sh — BH-10688 codemod fixture: (out of scope) a curl fake: no gh heredoc, so the codemod lists nothing.
# Not a suite: tests/gh-fake-codemod.bh-10688-test.sh lists it and asserts the
# codemod keeps it, unchanged, with the reason above.
set -uo pipefail
. "$(dirname "$0")/lib/scratch.sh" || exit 1
mkdir -p "$T/fakebin" "$T/bin"
cat > "$T/fakebin/curl" <<'SH'
#!/bin/bash
case "$*" in
  *) echo '{}' ;;
esac
SH
chmod +x "$T/fakebin/curl"
echo ok
