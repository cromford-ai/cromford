#!/bin/bash
# tests/fixtures/gh-fake.bh-10688/runtime-var.sh — BH-10688 codemod fixture: (10) an unquoted heredoc echoes the escaped runtime \$GH_BODY. KEEP runtime-var.
# Not a suite: tests/gh-fake-codemod.bh-10688-test.sh lists it and asserts the
# codemod keeps it, unchanged, with the reason above.
set -uo pipefail
. "$(dirname "$0")/lib/scratch.sh" || exit 1
mkdir -p "$T/fakebin" "$T/bin"
cat > "$T/fakebin/gh" <<EOF2
#!/bin/bash
case "\$*" in
  *"pr view"*) echo "\$GH_BODY" ;;
esac
EOF2
chmod +x "$T/fakebin/gh"
echo ok
