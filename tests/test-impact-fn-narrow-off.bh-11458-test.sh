#!/bin/bash
# contract-test
# tests/test-impact-fn-narrow-off.bh-11458-test.sh — BH-11458: THE KILL SWITCH
# TI_FN_NARROW=0 GIVES MAIN'S OUTPUT, BYTE FOR BYTE.
#
# BH-11458 widens fn-reach (bin/*.sh eligibility, no directory keep, the
# added/removed fallback, fn --why rows, the left-out suffix). All of it sits
# behind TI_FN_NARROW. With TI_FN_NARROW=0 the selector must print what main
# printed before the ticket. This suite pins that for 3 fixture diffs:
#   K1  a bin/lib/*.sh function body (wide_beta_fn)
#   K2  one bin/lib/*.sh top-level line
#   K3  a bin/svc.sh function body (svc_alpha_fn)
# For each diff it compares the stdout and the stderr of `select` and of
# `select --why` with the want blocks below.
#
# The want blocks were made once, with FN_OFF_DUMP=1, by this same file run
# from an origin/main checkout at c8ceb548d (bin/test-impact.sh and
# bin/lib/test-impact-fn-reach.sh as on main, before BH-11458). The scratch
# path is written as <T>. To make them again: copy this file into a main
# checkout's tests/, run it there with FN_OFF_DUMP=1, and paste the output.
#
# Self-contained: no network, no secrets, no clock read.
set -uo pipefail
DIR=$(cd "$(dirname "$0")/.." && pwd)
# shellcheck source=lib/scratch.sh
. "$(dirname "$0")/lib/scratch.sh" || exit 1

TI="$DIR/bin/test-impact.sh"
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); }
bad() { FAIL=$((FAIL+1)); echo "FAIL: $1"; }

command -v git >/dev/null || { echo "test-impact-fn-narrow-off-11458: git is required"; exit 2; }
unset TI_FN_REACH TI_NAMED_BASE TI_BATCH_SELECT
export TI_FN_NARROW=0

# ── the scratch repository ──────────────────────────────────────────────────
R="$T/repo"
mkdir -p "$R/bin/lib" "$R/tests"
cat > "$R/bin/lib/wide.sh" <<'SH'
#!/bin/bash
wide_alpha_fn() {
  echo alpha
}
wide_beta_fn() {
  echo beta
}
wide_gamma_fn() {
  wide_alpha_fn
  echo gamma
}
SH
cat > "$R/bin/svc.sh" <<'SH'
#!/bin/bash
svc_alpha_fn() {
  echo svc alpha
}
svc_beta_fn() {
  svc_alpha_fn
}
if [ "${BASH_SOURCE[0]}" = "$0" ]; then
  svc_beta_fn
fi
SH
for i in 1 2 3 4 5 6; do
  case "$i" in
    1|2) call=wide_alpha_fn ;;
    3)   call=wide_beta_fn ;;
    4)   call=wide_gamma_fn ;;
    *)   call="echo src" ;;
  esac
  cat > "$R/tests/src-$i-test.sh" <<SH
#!/bin/bash
DIR=\$(cd "\$(dirname "\$0")/.." && pwd)
. "\$DIR/bin/lib/wide.sh"
$call
SH
done
for i in 1 2 3 4; do
  case "$i" in
    1) call=svc_alpha_fn ;;
    2) call=svc_beta_fn ;;
    *) call="echo svc" ;;
  esac
  cat > "$R/tests/svc-src-$i-test.sh" <<SH
#!/bin/bash
DIR=\$(cd "\$(dirname "\$0")/.." && pwd)
. "\$DIR/bin/svc.sh"
$call
SH
done
cat > "$R/tests/scan-test.sh" <<'SH'
#!/bin/bash
DIR=$(cd "$(dirname "$0")/.." && pwd)
grep -rn x "$DIR/bin/lib" >/dev/null
SH
cat > "$R/tests/svc-run-test.sh" <<'SH'
#!/bin/bash
DIR=$(cd "$(dirname "$0")/.." && pwd)
bash "$DIR/bin/svc.sh" >/dev/null
SH
gitc() { git -C "$R" -c user.email=t@example.com -c user.name=t "$@"; }
export GIT_AUTHOR_DATE='2026-12-05T00:00:00Z' GIT_COMMITTER_DATE='2026-12-05T00:00:00Z'
gitc init -q; gitc add -A; gitc commit -qm base
BASE=$(git -C "$R" rev-parse HEAD)
reset_base() { gitc reset -q --hard "$BASE"; }
commit() { gitc add -A; gitc commit -qm "$1"; }

# run <case> — select and select --why over BASE..HEAD; four files, <T> for $T.
run() {
  local c="$1"
  "$TI" --root "$R" select "$BASE..HEAD" > "$T/$c.out" 2> "$T/$c.err"
  echo "rc=$?" >> "$T/$c.out"
  "$TI" --root "$R" select "$BASE..HEAD" --why > "$T/$c.wout" 2> "$T/$c.werr"
  echo "rc=$?" >> "$T/$c.wout"
  local f
  for f in out err wout werr; do
    sed -i "s|$T|<T>|g" "$T/$c.$f"
  done
}

reset_base
sed -i 's/echo beta$/echo beta changed/' "$R/bin/lib/wide.sh"; commit K1; run K1
reset_base
printf 'WIDE_TOP=1\n' >> "$R/bin/lib/wide.sh"; commit K2; run K2
reset_base
sed -i 's/echo svc alpha$/echo svc alpha changed/' "$R/bin/svc.sh"; commit K3; run K3

if [ "${FN_OFF_DUMP:-0}" = 1 ]; then
  for c in K1 K2 K3; do for f in out err wout werr; do
    echo "=== $c.$f"; cat "$T/$c.$f"
  done; done
  exit 0
fi

# want <case.file> — the pinned main output, from the heredoc below.
want() {
  awk -v k="=== $1" '$0 == k { on = 1; next } /^=== / { on = 0 } on' "$T/want"
}
cat > "$T/want" <<'WANT'
=== K1.out
tests/scan-test.sh
tests/src-3-test.sh
rc=0
=== K1.err
fn-reach: bin/lib/wide.sh: kept 2 of 7 sourcer suite(s) (1 function(s): wide_beta_fn; 0 caller path(s); 0 caller name(s))
impact: 2 of 12 suites (selected: 1 changed path(s))
=== K1.wout
tests/scan-test.sh	closure	bin/lib/wide.sh
tests/src-3-test.sh	named	bin/lib/wide.sh#wide_beta_fn
tests/src-3-test.sh	source	bin/lib/wide.sh
rc=0
=== K1.werr
fn-reach: bin/lib/wide.sh: kept 2 of 7 sourcer suite(s) (1 function(s): wide_beta_fn; 0 caller path(s); 0 caller name(s))
impact: 2 of 12 suites (selected: 1 changed path(s))
=== K2.out
tests/scan-test.sh
tests/src-1-test.sh
tests/src-2-test.sh
tests/src-3-test.sh
tests/src-4-test.sh
tests/src-5-test.sh
tests/src-6-test.sh
rc=0
=== K2.err
fn-reach: fallback (top-level change at head:12: bin/lib/wide.sh)
impact: 7 of 12 suites (selected: 1 changed path(s))
=== K2.wout
tests/scan-test.sh	closure	bin/lib/wide.sh
tests/src-1-test.sh	named	bin/lib/wide.sh#wide_alpha_fn
tests/src-1-test.sh	source	bin/lib/wide.sh
tests/src-2-test.sh	named	bin/lib/wide.sh#wide_alpha_fn
tests/src-2-test.sh	source	bin/lib/wide.sh
tests/src-3-test.sh	named	bin/lib/wide.sh#wide_beta_fn
tests/src-3-test.sh	source	bin/lib/wide.sh
tests/src-4-test.sh	named	bin/lib/wide.sh#wide_gamma_fn
tests/src-4-test.sh	source	bin/lib/wide.sh
tests/src-5-test.sh	source	bin/lib/wide.sh
tests/src-6-test.sh	source	bin/lib/wide.sh
rc=0
=== K2.werr
fn-reach: fallback (top-level change at head:12: bin/lib/wide.sh)
impact: 7 of 12 suites (selected: 1 changed path(s))
=== K3.out
tests/svc-run-test.sh
tests/svc-src-1-test.sh
tests/svc-src-2-test.sh
tests/svc-src-3-test.sh
tests/svc-src-4-test.sh
rc=0
=== K3.err
impact: 5 of 12 suites (selected: 1 changed path(s))
=== K3.wout
tests/svc-run-test.sh	source	bin/svc.sh
tests/svc-src-1-test.sh	named	bin/svc.sh#svc_alpha_fn
tests/svc-src-1-test.sh	source	bin/svc.sh
tests/svc-src-2-test.sh	named	bin/svc.sh#svc_beta_fn
tests/svc-src-2-test.sh	source	bin/svc.sh
tests/svc-src-3-test.sh	source	bin/svc.sh
tests/svc-src-4-test.sh	source	bin/svc.sh
rc=0
=== K3.werr
impact: 5 of 12 suites (selected: 1 changed path(s))
WANT

for c in K1 K2 K3; do for f in out err wout werr; do
  want "$c.$f" > "$T/$c.$f.want"
  if cmp -s "$T/$c.$f.want" "$T/$c.$f"; then ok
  else bad "$c.$f: TI_FN_NARROW=0 output differs from main's ($(diff "$T/$c.$f.want" "$T/$c.$f" | head -6 | tr '\n' ' '))"
  fi
done; done
# Not vacuous: every case has a select line and an impact line pinned.
for c in K1 K2 K3; do
  grep -q '^impact: ' "$T/$c.err.want" && grep -q '^tests/' "$T/$c.out.want" && ok \
    || bad "$c: the want block must pin a select and an impact line"
done

echo "test-impact-fn-narrow-off-11458: PASS=$PASS FAIL=$FAIL"
[ "$FAIL" -eq 0 ]
