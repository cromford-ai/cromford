#!/bin/bash
# fixture suite (BH-11206): a gh fake under test by bin/gh-fake-port-check.sh.
set -uo pipefail
. "$(dirname "$0")/lib/scratch.sh" || exit 1
. "$(dirname "$0")/lib/gh-rest-stub.bh-10688.sh" || exit 1
mkdir -p "$T/fakebin"
ghfake_install "$T/fakebin/gh"
ghfake_route "$T/fakebin/gh" '*' --out '[]'
export PATH="$T/fakebin:$PATH"
printf '#!/bin/bash\nexit 0\n' > "$T/fakebin/tool"
chmod +x "$T/fakebin/tool"
out=$(gh api repos/o/r/pulls)
if [ "$out" = "[]" ]; then echo "PASS: A1 gh answers []"; else echo "FAIL: A1 got '$out'"; fi
tool && echo "PASS: A2 tool runs" || echo "FAIL: A2 tool"
echo "RESULT: done"
