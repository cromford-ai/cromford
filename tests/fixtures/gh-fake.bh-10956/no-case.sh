#!/bin/bash
# tests/fixtures/gh-fake.bh-10956/no-case.sh — BH-10956 codemod fixture: no case, a file guard then canned output; the last command's rc is the rc. CONVERT.
# Not a suite: tests/gh-fake-codemod.bh-10956-test.sh copies it into a scratch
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
cat > "$T/fakebin/gh" <<EOF2
#!/bin/bash
[ -f "$T/gh-fail" ] && exit 1
echo '[]'
[ -f "$T/tail" ] && exit 5
EOF2
chmod +x "$T/fakebin/gh"
probe 1 api x
: > "$T/tail"
probe 2 api x
: > "$T/gh-fail"
probe 3 api x
want 1 out '[]'
want 1 rc 1
want 2 rc 5
want 3 rc 1
echo "no-case: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
