#!/bin/bash
# tests/fixtures/gh-fake.bh-10688/canned-unquoted.sh — BH-10688 codemod fixture: (1) an unquoted heredoc with a "gh $*" call log, a label route, a write-time $SLUG, and an escaped quote and backslash inside double quotes. CONVERT.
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
SLUG=o/r
cat > "$T/fakebin/gh" <<EOF2
#!/bin/bash
echo "gh \$*" >> "$T/gh.log"
case "\$*" in
  *label*) echo "ai-build" ;;
  *"repos/$SLUG/pulls"*) echo "q:\"x\" b:\\\\ $SLUG"; exit 0 ;;
  *) echo main ;;
esac
EOF2
chmod +x "$T/fakebin/gh"
probe 1 pr view 3 --json labels
probe 2 api repos/o/r/pulls/3
probe 3 api repos/x/y/issues
want 1 out ai-build
want 2 out 'q:"x" b:\ o/r'
want 3 out main
cp "$T/gh.log" "$O/gh.log"
want gh log $'gh pr view 3 --json labels\ngh api repos/o/r/pulls/3\ngh api repos/x/y/issues'
echo "canned-unquoted: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
