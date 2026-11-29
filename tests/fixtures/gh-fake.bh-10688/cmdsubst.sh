#!/bin/bash
# tests/fixtures/gh-fake.bh-10688/cmdsubst.sh — BH-10688 codemod fixture: (8) a page number cut out of argv with sed in a command substitution. KEEP cmdsubst.
# Not a suite: tests/gh-fake-codemod.bh-10688-test.sh lists it and asserts the
# codemod keeps it, unchanged, with the reason above.
set -uo pipefail
. "$(dirname "$0")/lib/scratch.sh" || exit 1
mkdir -p "$T/fakebin" "$T/bin"
cat > "$T/fakebin/gh" <<'GH'
#!/bin/bash
N=$(printf '%s' "$*" | sed -nE 's/.*page=([0-9]+).*/\1/p')
case "$*" in
  *pulls*) echo "[$N]" ;;
esac
GH
chmod +x "$T/fakebin/gh"
echo ok
