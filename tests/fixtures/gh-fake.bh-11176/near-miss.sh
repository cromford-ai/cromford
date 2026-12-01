#!/bin/bash
# tests/fixtures/gh-fake.bh-11176/near-miss.sh — BH-11176 codemod fixture: one
# heredoc per near miss of the restpr and cat-or-printf idioms. Each target dir
# names the case; the test holds the reason the codemod must keep it with.
# KEEP all.
# Not a suite: tests/gh-fake-codemod.bh-11176-test.sh lists it and asserts each
# heredoc's verdict and reason, and that convert --write leaves it unchanged.
set -uo pipefail
. "$(dirname "$0")/lib/scratch.sh" || exit 1
mkdir -p "$T/restpr-runtime"
cat > "$T/restpr-runtime/gh" <<'GH'
#!/bin/bash
restpr OPEN "$N"
GH
mkdir -p "$T/restpr-cmdsub"
cat > "$T/restpr-cmdsub/gh" <<'GH'
#!/bin/bash
restpr OPEN $(cat "$GHX_T/sha")
GH
mkdir -p "$T/restpr-redirect"
cat > "$T/restpr-redirect/gh" <<'GH'
#!/bin/bash
restpr --raw 200 > "$GHX_T/out"
GH
mkdir -p "$T/restprx"
cat > "$T/restprx/gh" <<'GH'
#!/bin/bash
restprx OPEN deadbeef
GH
mkdir -p "$T/restpr-loop"
cat > "$T/restpr-loop/gh" <<'GH'
#!/bin/bash
for a in 1; do restpr OPEN; done
GH
mkdir -p "$T/restpr-glob"
cat > "$T/restpr-glob/gh" <<'GH'
#!/bin/bash
restpr OPEN *
GH
mkdir -p "$T/cat-no-fallback"
cat > "$T/cat-no-fallback/gh" <<'GH'
#!/bin/bash
printf '%s\n' "$(cat "$GHX_T/f")"
GH
mkdir -p "$T/cat-runtime-default"
cat > "$T/cat-runtime-default/gh" <<'GH'
#!/bin/bash
printf '%s\n' "$(cat "$GHX_T/f" 2>/dev/null || echo "$X")"
GH
mkdir -p "$T/cat-prefix"
cat > "$T/cat-prefix/gh" <<'GH'
#!/bin/bash
printf '%s\n' "x$(cat "$GHX_T/f" 2>/dev/null || echo 1)"
GH
mkdir -p "$T/cat-unquoted"
cat > "$T/cat-unquoted/gh" <<'GH'
#!/bin/bash
printf '%s\n' $(cat "$GHX_T/f" 2>/dev/null || echo 1)
GH
mkdir -p "$T/cat-no-quiet"
cat > "$T/cat-no-quiet/gh" <<'GH'
#!/bin/bash
printf '%s\n' "$(cat "$GHX_T/f" || echo 1)"
GH
mkdir -p "$T/cat-jq"
cat > "$T/cat-jq/gh" <<'GH'
#!/bin/bash
printf '%s\n' "$(jq . "$GHX_T/f")"
GH
mkdir -p "$T/cat-or-log"
cat > "$T/cat-or-log/gh" <<'GH'
#!/bin/bash
printf '%s\n' "$(cat "$GHX_T/f" 2>/dev/null || echo 1)" >> "$GHX_T/log"
GH
mkdir -p "$T/cat-or-fmt"
cat > "$T/cat-or-fmt/gh" <<'GH'
#!/bin/bash
printf "$(cat "$GHX_T/f" 2>/dev/null || echo x)"
GH
mkdir -p "$T/echo-cat-or"
cat > "$T/echo-cat-or/gh" <<'GH'
#!/bin/bash
echo "$(cat "$GHX_T/f" 2>/dev/null || echo 1)"
GH
mkdir -p "$T/cat-or-echo-n"
cat > "$T/cat-or-echo-n/gh" <<'GH'
#!/bin/bash
printf '%s\n' "$(cat "$GHX_T/f" 2>/dev/null || echo -n 1)"
GH
mkdir -p "$T/cat-or-echo-qopt"
cat > "$T/cat-or-echo-qopt/gh" <<'GH'
#!/bin/bash
printf '%s\n' "$(cat "$GHX_T/f" 2>/dev/null || echo '-e')"
GH
DEF='a  b'
mkdir -p "$T/cat-or-wt-default"
cat > "$T/cat-or-wt-default/gh" <<GH
#!/bin/bash
printf '%s\n' "\$(cat "$T/f" 2>/dev/null || echo $DEF)"
GH
echo ok
