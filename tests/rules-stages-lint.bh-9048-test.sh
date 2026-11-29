#!/bin/bash
# tests/rules-stages-lint.bh-9048-test.sh — every REAL rules/topics/*.md declares
# the stages it applies to (hard red).
#
#   L1  each topic's line 1 is a valid `stages: <list>` line and line 2 is empty;
#       a failure names the file
#   L2  the checker goes red on a scratch copy with line 1 of one topic dropped
#   L3  iron guardrails, claim discipline and review levels say `stages: all`
#   L4  the real tree declares exactly the 7 ticket stages
#   L5  bin/render-rules.sh --check is clean on this checkout
#   L6  bin/compact-recheck.sh injects the guardrails without the front matter
#
# A word is [a-z][a-z-]*, separated by spaces, commas or both; `all` stands
# alone. bin/render-rules.sh refuses the same bad shapes (rc 3); a topic with
# NO stages: line renders as `all` there, so this suite is the hard red for it.
#
# Run: HARNESS_TEST_SANDBOX=1 bash tests/rules-stages-lint.bh-9048-test.sh
set -uo pipefail
. "$(dirname "$0")/lib/scratch.sh" || exit 1
DIR=$(cd "$(dirname "$0")/.." && pwd)
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); }
bad() { FAIL=$((FAIL+1)); echo "FAIL: $1"; }
eq()  { [ "$2" = "$3" ] && ok || bad "$1: want [$3] got [$2]"; }

# lint_topics <topics dir> — prints one `BAD <file>: <why>` line per bad topic
lint_topics() {
  local f l1 v w
  for f in "$1"/*.md; do
    [ -f "$f" ] || continue
    l1=$(sed -n 1p "$f")
    case "$l1" in
      'stages: '*) ;;
      *) echo "BAD $f: line 1 is not a 'stages: <list>' line"; continue ;;
    esac
    [ -z "$(sed -n 2p "$f")" ] || { echo "BAD $f: line 2 is not empty"; continue; }
    v=$(printf '%s' "${l1#stages:}" | tr ',' ' ')
    [ -n "$(tr -d ' ' <<<"$v")" ] || { echo "BAD $f: empty stages list"; continue; }
    for w in $v; do
      [[ "$w" =~ ^[a-z][a-z-]*$ ]] || echo "BAD $f: bad stage word '$w'"
    done
    if grep -qw all <<<"$v" && [ "$(wc -w <<<"$v")" -gt 1 ]; then echo "BAD $f: 'all' mixed with names"; fi
  done
}

TOPICS="$DIR/rules/topics"
N=$(ls "$TOPICS"/*.md | wc -l)
[ "$N" -ge 20 ] && ok || bad "L0 only $N topic files found in $TOPICS"

# ── L1 ───────────────────────────────────────────────────────────────────────
OUT=$(lint_topics "$TOPICS")
[ -z "$OUT" ] && ok || bad "L1 topics without a valid stages: front matter:
$OUT"

# ── L2 the checker can fail ──────────────────────────────────────────────────
mkdir -p "$T/l2"; cp "$TOPICS"/*.md "$T/l2/"
VICTIM=$(ls "$T/l2"/*.md | sed -n 6p)
sed -i 1d "$VICTIM"
OUT=$(lint_topics "$T/l2")
grep -qF "BAD $VICTIM:" <<<"$OUT" && ok || bad "L2 the checker did not name $VICTIM: [$OUT]"
eq "L2 exactly one bad file" "$(grep -c '^BAD ' <<<"$OUT")" 1
cp "$TOPICS"/*.md "$T/l2/"; printf 'stages: all,plan\n\n## X\n' > "$T/l2/99-x.md"
grep -qF "BAD $T/l2/99-x.md: 'all' mixed" <<<"$(lint_topics "$T/l2")" && ok || bad "L2 'all,plan' not caught"

# ── L3 ───────────────────────────────────────────────────────────────────────
for t in 01-iron-guardrails 10-claim-discipline 13-review-levels; do
  eq "L3 $t" "$(sed -n 1p "$TOPICS/$t.md")" "stages: all"
done

# ── L4 the stage set ─────────────────────────────────────────────────────────
SET=$(for f in "$TOPICS"/*.md; do sed -n 1p "$f"; done | sed -n 's/^stages: //p' | tr ', ' '\n\n' \
      | grep -v -e '^$' -e '^all$' | LC_ALL=C sort -u | tr '\n' ' ')
eq "L4 declared stages" "$SET" "execute fix lead-review orchestrator plan review triage "

# ── L5 ───────────────────────────────────────────────────────────────────────
"$DIR/bin/render-rules.sh" --root "$DIR" --check > "$T/l5.out" 2>&1; RC=$?
eq "L5 render-rules --check rc ($(head -3 "$T/l5.out"))" "$RC" 0

# ── L6 the compact hook injects the guardrails without their front matter ───
H="$T/l6/h"; mkdir -p "$H/rules/topics" "$H/logs" "$H/state" "$T/l6/home" "$T/l6/r"
scratch_install_closure bin/compact-recheck.sh "$H" >/dev/null || bad "L6 closure of bin/compact-recheck.sh not installed"
cp "$TOPICS/01-iron-guardrails.md" "$TOPICS/04-building-software.md" "$H/rules/topics/"
git -C "$T/l6/r" init -q -b main
printf '{"session_id":"s-l6","source":"compact","cwd":"%s","hook_event_name":"SessionStart"}' "$T/l6/r" \
  | ( cd "$T/l6/r" && env HARNESS="$H" HOME="$T/l6/home" COMPACT_RECHECK_JOB=job-l6 COMPACT_RECHECK_PHASE=execute \
        COMPACT_RECHECK_PROJECT=cromford COMPACT_RECHECK_TIMEOUT_S=20 bash "$H/bin/compact-recheck.sh" ) \
  > "$T/l6/out.json" 2> "$T/l6/err.txt"
CTX=$(jq -r '.hookSpecificOutput.additionalContext // empty' "$T/l6/out.json" 2>/dev/null)
grep -q '^## Iron guardrails' <<<"$CTX" && ok || bad "L6 no guardrails heading in the hook context: $(head -c 300 "$T/l6/out.json")"
grep -q '^stages:' <<<"$CTX" && bad "L6 the stages: front matter reached the hook context" || ok

echo "rules-stages-lint.bh-9048-test: $PASS pass, $FAIL fail"
[ "$FAIL" = 0 ]
