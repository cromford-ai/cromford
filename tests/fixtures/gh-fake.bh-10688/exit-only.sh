#!/bin/bash
# tests/fixtures/gh-fake.bh-10688/exit-only.sh — BH-10688 codemod fixture: (5) a fake that is only exit 0, and one that is only a call log and exit 1. CONVERT.
# Not a suite: tests/gh-fake-codemod.bh-10688-test.sh copies it into a scratch
# tests/ dir (lib/ linked to the real tests/lib) and runs it there, before and
# after bin/gh-fake-codemod.py. probe <n> <argv…> writes one call's stdout,
# stderr and rc to $GHFX_OUT/<n>.{out,err,rc}.
set -uo pipefail
. "$(dirname "$0")/lib/scratch.sh" || exit 1
PASS=0; FAIL=0
ok(){ PASS=$((PASS+1)); }
bad(){ FAIL=$((FAIL+1)); echo "FAIL: $1"; }
O="${GHFX_OUT:-$T/probe}"; mkdir -p "$O" "$T/fakebin"
probe() { local n="$1"; shift; "$T/fakebin/gh" "$@" > "$O/$n.out" 2> "$O/$n.err"; echo $? > "$O/$n.rc"; }
want() { [ "$(cat "$O/$1.$2")" = "$3" ] && ok || bad "$1.$2: want '$3', got '$(cat "$O/$1.$2")'"; }
cat > "$T/fakebin/gh" <<'GH'
#!/bin/bash
exit 0
GH
chmod +x "$T/fakebin/gh"
probe 1 pr list
probe 2 api repos/o/r
want 1 rc 0
want 2 out ''
cat > "$T/fakebin/gh" <<EOF2
#!/bin/bash
printf '%s\n' "\$*" >> "$T/calls.txt"
exit 1
EOF2
probe 3 api repos/o/r
want 3 rc 1
cp "$T/calls.txt" "$O/calls.log"
want calls log 'api repos/o/r'
echo "exit-only: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
