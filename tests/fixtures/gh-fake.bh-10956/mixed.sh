#!/bin/bash
# tests/fixtures/gh-fake.bh-10956/mixed.sh — BH-10956 codemod fixture: one gh
# heredoc the new grammar converts and one with other logic. A suite converts
# only when every gh heredoc converts, so convert --write must leave this file
# byte for byte. KEEP.
set -uo pipefail
. "$(dirname "$0")/lib/scratch.sh" || exit 1
mkdir -p "$T/a" "$T/b"
cat > "$T/a/gh" <<EOF2
#!/bin/bash
[ -f "$T/fail" ] && exit 1
echo '{}'
EOF2
cat > "$T/b/gh" <<EOF2
#!/bin/bash
[ -f "$T/fail" ] && exit 1
n=\$(cat "$T/n" 2>/dev/null || echo 0)
echo "\$n"
EOF2
chmod +x "$T/a/gh" "$T/b/gh"
echo ok
