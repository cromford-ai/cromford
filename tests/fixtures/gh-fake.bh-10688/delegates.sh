#!/bin/bash
# tests/fixtures/gh-fake.bh-10688/delegates.sh — BH-10688 codemod fixture: (14) an arm that already delegates to gh_rest_stub through a source. KEEP source.
# Not a suite: tests/gh-fake-codemod.bh-10688-test.sh lists it and asserts the
# codemod keeps it, unchanged, with the reason above.
set -uo pipefail
. "$(dirname "$0")/lib/scratch.sh" || exit 1
mkdir -p "$T/fakebin" "$T/bin"
DIR=$(cd "$(dirname "$0")/.." && pwd)
cat > "$T/fakebin/gh" <<EOF2
#!/bin/bash
case "\$*" in
  *"-i -X "*) . "$DIR/tests/lib/gh-rest-stub.sh"; gh_rest_stub "\$@" ;;
esac
exit 0
EOF2
chmod +x "$T/fakebin/gh"
echo ok
