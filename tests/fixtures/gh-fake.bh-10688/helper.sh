#!/bin/bash
# tests/fixtures/gh-fake.bh-10688/helper.sh — BH-10688 codemod fixture: (9) an arm calls a helper function (fx_emit). KEEP helper:fx_emit.
# Not a suite: tests/gh-fake-codemod.bh-10688-test.sh lists it and asserts the
# codemod keeps it, unchanged, with the reason above.
set -uo pipefail
. "$(dirname "$0")/lib/scratch.sh" || exit 1
mkdir -p "$T/fakebin" "$T/bin"
cat > "$T/fakebin/gh" <<'GH'
#!/bin/bash
case "$*" in
  *"-i -X GET repos/o/r/pulls/9"*) fx_emit OPEN deadbeef ticket/x main ;;
  *) echo '' ;;
esac
GH
chmod +x "$T/fakebin/gh"
echo ok
