#!/bin/bash
# tests/fixtures/gh-fake.bh-10956/cond-arm.sh — BH-10956 codemod fixture: file guards, if/else on a file and cat-or fallbacks inside case arms. CONVERT.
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
case "\$*" in
  *"and-exit"*) [ -f "$T/fail" ] && exit 1
    echo and-ok ;;
  *"or-exit"*) [ -s "$T/need" ] || exit 2
    echo or-ok ;;
  *"and-group"*) [ -e "$T/fail" ] && { echo "HTTP 502: fixture" >&2; exit 1; }
    echo group-ok ;;
  *"or-group"*) [ -r "$T/need" ] || { printf 'HTTP/1.1 404 Not Found\r\n\r\n{}\n'; exit 0; }
    cat "$T/need" ;;
  *"if-else"*) if [ -f "$T/fail" ]; then printf 'on\n'; else printf 'off\n'; fi ;;
  *"if-only"*) if [ -d "$T/dir" ]; then echo dir; exit 3; fi ;;
  *"cat-or"*) cat "$T/state" 2>/dev/null || echo OPEN ;;
  *"cat-group"*) cat "$T/issue.json" 2>/dev/null || { echo "gh: Not Found (HTTP 404)" >&2; exit 1; } ;;
  *) echo '{}' ;;
esac
EOF2
chmod +x "$T/fakebin/gh"
for a in and-exit or-exit and-group or-group if-else if-only cat-or cat-group other; do probe "0-$a" api "$a"; done
: > "$T/fail"; mkdir "$T/dir"; echo need > "$T/need"; echo MERGED > "$T/state"; echo '{"n":1}' > "$T/issue.json"
for a in and-exit or-exit and-group or-group if-else if-only cat-or cat-group other; do probe "1-$a" api "$a"; done
want 0-and-exit out and-ok
want 1-and-exit rc 1
want 0-or-exit rc 2
want 1-or-exit out or-ok
want 1-and-group err 'HTTP 502: fixture'
want 0-if-else out off
want 1-if-else out on
want 0-if-only rc 0
want 1-if-only rc 3
want 0-cat-or out OPEN
want 1-cat-or out MERGED
want 0-cat-group rc 1
want 1-cat-group out '{"n":1}'
echo "cond-arm: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
