#!/bin/bash
# fixture suite (BH-11206): a gh fake under test by bin/gh-fake-port-check.sh.
set -uo pipefail
. "$(dirname "$0")/lib/scratch.sh" || exit 1
mkdir -p "$T/fakebin"
cat > "$T/fakebin/gh" <<'EOF'
#!/bin/bash
echo '[]'
EOF
export PATH="$T/fakebin:$PATH"
chmod +x "$T/fakebin/gh"
printf '#!/bin/bash\nexit 0\n' > "$T/fakebin/tool"
chmod +x "$T/fakebin/tool"
out=$(gh api repos/o/r/pulls)
if [ "$out" = "[]" ]; then echo "PASS: A1 gh answers []"; else echo "FAIL: A1 got '$out'"; fi
tool && echo "PASS: A2 tool runs" || echo "FAIL: A2 tool"
echo "RESULT: done"
