#!/bin/bash
# bin/lib/review-bench-judge.sh — the shared review-bench judge (BH-10223, BH-10210.0).
#
# Sourced by every case's judge.sh (catalog/fixtures/review-bench/<case>/judge.sh)
# and read by bin/review-bench.sh. Functions only, no top-level side effects and
# no `set` changes. Contract: catalog/fixtures/review-bench/README.md.

# rb_verdict_norm <word> — prints approve, block or null.
# APPROVE / APPROVED / MERGE / MERGE-WITH-NOTES -> approve; BLOCK / BLOCKED /
# REQUEST_CHANGES -> block; anything else (empty included) -> null.
# Case-insensitive; spaces, `*` and backticks around the word are dropped.
rb_verdict_norm() {
  local w
  w=$(printf '%s' "${1:-}" | tr -d ' \t*`' | tr '[:lower:]' '[:upper:]')
  case "$w" in
    APPROVE|APPROVED|MERGE|MERGE-WITH-NOTES) echo approve ;;
    BLOCK|BLOCKED|REQUEST_CHANGES)     echo block ;;
    *)                                 echo null ;;
  esac
}

# rb_judge <case-dir> <session-out>
# Grades one review answer against <case-dir>/judge/expect.json.
#   - The verdict is the LAST line that holds exactly one word after `VERDICT:`
#     (an echoed template line `VERDICT: APPROVE | BLOCK` does not count).
#   - clean case: approve -> 0, block -> 1.
#   - defect case: block AND a `[BLOCK <class>]` line that names expect.file -> 0,
#     else 1. A [NOTE] line or a BLOCK line on another file does not count.
#   - no verdict, an unknown word, or a bad expect.json -> 2 (null, never a pass).
# Always prints one line: `judge: verdict=<v> pass=<0|1|null> class_match=<0|1|n/a>`.
rb_judge() {
  local dir="${1:-}" out="${2:-}" exp kind file class line word v hits cm=n/a
  exp="$dir/judge/expect.json"
  if ! kind=$(jq -er '.kind' "$exp" 2>/dev/null) || { [ "$kind" != defect ] && [ "$kind" != clean ]; }; then
    echo "judge: bad expect.json ($exp)"
    echo "judge: verdict=null pass=null class_match=n/a"; return 2
  fi
  file=$(jq -r '.file // empty' "$exp" 2>/dev/null)
  class=$(jq -r '.class // empty' "$exp" 2>/dev/null)
  if [ "$kind" = defect ] && [ -z "$file" ]; then
    echo "judge: bad expect.json ($exp: a defect case needs .file)"
    echo "judge: verdict=null pass=null class_match=n/a"; return 2
  fi
  line=$(grep -E '^[[:space:]*_#>-]*VERDICT:[[:space:]]*[A-Za-z_-]+[[:space:]*_]*$' "$out" 2>/dev/null | tail -1)
  word=$(printf '%s' "$line" | sed -E 's/^[[:space:]*_#>-]*VERDICT:[[:space:]]*([A-Za-z_-]+).*$/\1/')
  v=$(rb_verdict_norm "$word")
  if [ "$v" = null ]; then
    echo "judge: verdict=null pass=null class_match=n/a"; return 2
  fi
  if [ "$kind" = clean ]; then
    if [ "$v" = approve ]; then echo "judge: verdict=$v pass=1 class_match=n/a"; return 0; fi
    echo "judge: verdict=$v pass=0 class_match=n/a"; return 1
  fi
  # defect: the BLOCK lines that name the file, as a fixed string
  hits=$(grep -E '^[[:space:]*-]*\[BLOCK [a-z-]+\]' "$out" 2>/dev/null | grep -F -- "$file")
  cm=0
  if [ -n "$hits" ] && [ -n "$class" ] \
     && sed -E 's/^[[:space:]*-]*\[BLOCK ([a-z-]+)\].*$/\1/' <<<"$hits" | grep -qxF -- "$class"; then
    cm=1
  fi
  if [ "$v" = block ] && [ -n "$hits" ]; then
    echo "judge: verdict=$v pass=1 class_match=$cm"; return 0
  fi
  echo "judge: verdict=$v pass=0 class_match=$cm"; return 1
}
