#!/bin/bash
# tests/fixtures/gh-fake.bh-10688/after-esac.sh — BH-10688 codemod fixture: (12) code after esac that is not exit <n>. KEEP after-esac.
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
echo done
exit 0
GH
chmod +x "$T/fakebin/gh"
echo ok
