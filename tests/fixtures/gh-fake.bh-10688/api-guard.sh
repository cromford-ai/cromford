#!/bin/bash
# tests/fixtures/gh-fake.bh-10688/api-guard.sh — BH-10688 codemod fixture: (6) the guard [ "${1:-}" = api ] || exit 1 after a call log, then a case. CONVERT.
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
cat > "$T/fakebin/gh" <<EOF2
#!/bin/bash
echo "\$*" >> "$T/gh.log"
[ "\${1:-}" = api ] || exit 1
case "\$*" in
  *"rate_limit"*) echo '{"resources":{}}' ;;
  *) echo '[]' ;;
esac
EOF2
chmod +x "$T/fakebin/gh"
probe 1 pr list
probe 2 api rate_limit
probe 3 api repos/o/r/pulls
want 1 rc 1
want 1 out ''
want 2 out '{"resources":{}}'
want 3 out '[]'
cp "$T/gh.log" "$O/gh.log"
want gh log $'pr list\napi rate_limit\napi repos/o/r/pulls'
echo "api-guard: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
