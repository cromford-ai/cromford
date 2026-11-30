#!/bin/bash
# tests/std-log-bin-top.bh-10697-test.sh — BH-10697 (#10664 wave 2): the 12
# top-level bin/ scripts whose STAMP() copy was identical to bin/lib/std/log.sh
# now source the std lib instead of defining STAMP themselves.
#
#   a  no column-0 STAMP() definition in the file
#   b  exactly 1 line sources lib/std/log.sh, above the first STAMP call
#   c  bash -n passes
#   d  the source line alone, run from a scratch closure of the file, defines
#      STAMP, and STAMP at a pinned clock prints 2025-11-28 03:20:00Z
#   e  bin/std-codemod.sh STAMP bin (no --write) reports none of the 12 files
#      as `identical` (a second --write would not change them)
# Run from anywhere: tests/std-log-bin-top.bh-10697-test.sh   (exit 0 = all pass)
set -uo pipefail
. "$(dirname "$0")/lib/scratch.sh" || exit 1
REPO_DIR=$(cd "$(dirname "$0")/.." && pwd)
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); }
bad() { FAIL=$((FAIL+1)); echo "FAIL: $1"; }

FILES="box-ssh-probe cli-update cli-version-check console-preview-deploy
context-gate fetch-artifact fly-trial-kill gh-ledger-push grok-envelope-probe
hub-move pool-tick-summary remote-results-retention"

# A date shim pins the clock (D60): every `date` call reads @NOW.
NOW=1764300000
PIN="2025-11-28 03:20:00Z"
mkdir -p "$T/shim"
cat > "$T/shim/date" <<EOF
#!/bin/bash
exec /usr/bin/date -d @$NOW "\$@"
EOF
chmod +x "$T/shim/date"

for n in $FILES; do
  rel="bin/$n.sh"; f="$REPO_DIR/$rel"
  [ -f "$f" ] || { bad "$rel: missing"; continue; }

  # a
  c=$(grep -c '^STAMP()' "$f")
  [ "$c" -eq 0 ] && ok || bad "a $rel: $c column-0 STAMP() definition(s)"

  # b
  src_lines=$(grep -nE '^[[:space:]]*(\.|source)[[:space:]].*lib/std/log\.sh' "$f")
  nsrc=$(grep -c . <<<"$src_lines")
  if [ "$nsrc" -ne 1 ]; then
    bad "b $rel: $nsrc lines source lib/std/log.sh (want 1)"
  else
    sl=${src_lines%%:*}
    first_call=$(grep -nE '(^|[^A-Za-z0-9_])STAMP([^A-Za-z0-9_(]|$)' "$f" | grep -vE '^[0-9]+:[[:space:]]*#' | head -1)
    fc=${first_call%%:*}
    if [ -z "$fc" ]; then bad "b $rel: no STAMP call found"
    elif [ "$sl" -lt "$fc" ]; then ok
    else bad "b $rel: source line $sl is not above first STAMP call $fc"; fi
  fi

  # c
  if bash -n "$f" 2>"$T/bashn.err"; then ok; else bad "c $rel: bash -n: $(head -1 "$T/bashn.err")"; fi

  # d
  line=$(grep -E '^[[:space:]]*(\.|source)[[:space:]].*lib/std/log\.sh' "$f" | head -1)
  if [ -z "$line" ]; then
    bad "d $rel: no source line to run"
  else
    H="$T/h-$n"
    scratch_install_closure "$rel" "$H" >/dev/null || bad "d $rel: scratch_install_closure rc=$?"
    probe="$H/bin/$n.probe.sh"
    printf '%s\n%s\n' "$line" 'STAMP' > "$probe"
    out=$(cd "$T" && env -u LOG PATH="$T/shim:$PATH" HARNESS="$H" H="$H" HERE="$H/bin" SELF_DIR="$H/bin" \
          bash --noprofile --norc "$probe" 2>"$T/d.err")
    [ "$out" = "$PIN" ] && ok || bad "d $rel: STAMP printed '$out' (want '$PIN'); stderr: $(head -1 "$T/d.err")"
  fi
done

# e — the idempotence proof, scoped to the 12 files so a later PR that adds a
# new identical copy elsewhere in bin/ does not turn this suite red on main.
report=$(cd "$REPO_DIR" && bin/std-codemod.sh STAMP bin)
rc=$?
[ "$rc" -eq 0 ] && ok || bad "e std-codemod.sh STAMP bin rc=$rc"
grep -q '^std-codemod: STAMP bin ' <<<"$report" && ok || bad "e no std-codemod summary line"
for n in $FILES; do
  if grep -qxF "identical bin/$n.sh" <<<"$report"; then bad "e bin/$n.sh still reported identical"; else ok; fi
done

echo "std-log-bin-top: $PASS pass, $FAIL fail"
[ "$FAIL" -eq 0 ]
