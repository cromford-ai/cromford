#!/bin/bash
# tests/fixtures/gh-fake.bh-10956/near-miss.sh — BH-10956 codemod fixture: one
# heredoc per near miss of the new idioms. Each target dir names the reason the
# codemod must keep it with. KEEP all.
# Not a suite: tests/gh-fake-codemod.bh-10956-test.sh lists it and asserts each
# heredoc's verdict and reason, and that convert --write leaves it unchanged.
set -uo pipefail
. "$(dirname "$0")/lib/scratch.sh" || exit 1
mkdir -p "$T/cond-op" "$T/cond-cmp" "$T/three-part" "$T/cat-pipe" "$T/elif" "$T/nested-if" \
  "$T/if-not" "$T/dbl-bracket" "$T/cat-dir" "$T/no-exit" "$T/group-nested" "$T/if-jq" "$T/cat-or-n"
cat > "$T/cond-op/gh" <<'GH'
#!/bin/bash
[ -n "$GHX_FAIL" ] && exit 1
echo '{}'
GH
cat > "$T/cond-cmp/gh" <<'GH'
#!/bin/bash
case "$*" in
  *issues*) [ "$GHX_PAGE" = 1 ] || exit 1
    echo '[]' ;;
esac
GH
cat > "$T/three-part/gh" <<'GH'
#!/bin/bash
[ -f "$GHX_T/x" ] && exit 1 || true
echo '{}'
GH
cat > "$T/cat-pipe/gh" <<'GH'
#!/bin/bash
cat "$GHX_T/f" | head -1 || echo x
GH
cat > "$T/elif/gh" <<'GH'
#!/bin/bash
if [ -f "$GHX_T/a" ]; then echo a; elif [ -f "$GHX_T/b" ]; then echo b; fi
GH
cat > "$T/nested-if/gh" <<'GH'
#!/bin/bash
if [ -f "$GHX_T/a" ]; then if [ -f "$GHX_T/b" ]; then echo b; fi; fi
GH
cat > "$T/if-not/gh" <<'GH'
#!/bin/bash
if ! [ -f "$GHX_T/a" ]; then echo none; fi
GH
cat > "$T/dbl-bracket/gh" <<'GH'
#!/bin/bash
[[ -f "$GHX_T/a" ]] && exit 1
echo ok
GH
cat > "$T/cat-dir/gh" <<'GH'
#!/bin/bash
cat "$GHX_T/dir/" 2>/dev/null || { echo "not found" >&2; exit 1; }
GH
cat > "$T/no-exit/gh" <<'GH'
#!/bin/bash
[ -f "$GHX_T/a" ] && echo present
echo '{}'
GH
cat > "$T/group-nested/gh" <<'GH'
#!/bin/bash
[ -f "$GHX_T/a" ] && { [ -f "$GHX_T/b" ] && exit 2; exit 1; }
echo ok
GH
cat > "$T/if-jq/gh" <<'GH'
#!/bin/bash
if jq -e . "$GHX_T/a" >/dev/null; then echo a; fi
GH
cat > "$T/cat-or-n/gh" <<'GH'
#!/bin/bash
cat "$GHX_T/s" 2>/dev/null || echo -n OPEN
GH
echo ok
