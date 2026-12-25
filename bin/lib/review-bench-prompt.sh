# owner: BH-10210.2
# shellcheck shell=bash
# bin/lib/review-bench-prompt.sh — the review-bench prompt seam (BH-10224, BH-10210.2).
#
# Composes the LIVE prompt of the lane under test, so the bench measures the
# prompt a real review sends. Sourced; functions only, no `set` changes.
#
#   review.trivial  the PROMPT= assignment of bin/review-prs.sh, read between the
#                   markers `# >>> review-prs prompt (BH-10210)` and
#                   `# <<< review-prs prompt (BH-10210)` and expanded with the
#                   case values (the bench uses no tools: no checkout, no scratch,
#                   no live CI, no review-level note, no review thread).
#   review-intent   prompts/lead-review.md + prompts/lead-review.d/intent.md, then
#                   the sections of bin/lead-review.sh intent mode, in its order.
#
# The files are read from the tree this lib is in, so a prompt change in that
# tree is a new prompt (and a new cell fingerprint).

_rb_root() { (cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd); }

# _rb_prs_block <review-prs.sh> — prints the lines strictly between the markers.
# rc 2 when a marker or the `PROMPT="` first line is missing, or when the block
# holds `$(` or a backtick (a block that would run a command when sourced).
_rb_prs_block() {
  local f="$1" blk
  [ -r "$f" ] || { echo "review-bench: cannot read $f" >&2; return 2; }
  grep -qE '^[[:space:]]*# >>> review-prs prompt \(BH-10210\)' "$f" \
    || { echo "review-bench: no start marker '# >>> review-prs prompt (BH-10210)' in $f" >&2; return 2; }
  grep -qE '^[[:space:]]*# <<< review-prs prompt \(BH-10210\)' "$f" \
    || { echo "review-bench: no end marker '# <<< review-prs prompt (BH-10210)' in $f" >&2; return 2; }
  blk=$(awk '/^[[:space:]]*# <<< review-prs prompt \(BH-10210\)/{exit}
             on{print}
             /^[[:space:]]*# >>> review-prs prompt \(BH-10210\)/{on=1}' "$f")
  if ! grep -qE '^[[:space:]]*PROMPT="' <<<"${blk%%$'\n'*}"; then
    echo "review-bench: the review-prs prompt block does not start with PROMPT=\"" >&2; return 2
  fi
  if grep -qF '$(' <<<"$blk" || grep -qF '`' <<<"$blk"; then
    echo "review-bench: the review-prs prompt block holds a command substitution; refused" >&2; return 2
  fi
  printf '%s\n' "$blk"
}

# rb_prompt <lane> <case-dir> <out> — writes the lane's live prompt for one case
# to <out>. rc 1: a case file is missing. rc 2: an unknown lane, a missing
# marker or prompt file, or a refused block. No partial <out> on any failure.
rb_prompt() {
  local lane="${1:-}" dir="${2:-}" out="${3:-}" root title body diff slug project blk rc
  [ -n "$out" ] && [ -f "$dir/ticket.md" ] && [ -f "$dir/diff.patch" ] || return 1
  root=$(_rb_root) || return 2
  title=$(grep -m1 '^# ' "$dir/ticket.md" | sed 's/^# //')
  if [ -n "$title" ]; then
    body=$(awk -v t="# $title" '!done && $0 == t {done=1; next} {print}' "$dir/ticket.md")
  else
    title=$(grep -m1 -v '^[[:space:]]*$' "$dir/ticket.md")
    body=$(awk -v t="$title" '!done && $0 == t {done=1; next} {print}' "$dir/ticket.md")
  fi
  diff=$(cat "$dir/diff.patch") || return 1
  project=$(jq -r '.project // empty' "$dir/meta.json" 2>/dev/null)
  slug="${project:-project}/repo"
  rm -f "$out.tmp"
  case "$lane" in
    review.trivial)
      blk=$(_rb_prs_block "$root/bin/review-prs.sh") || return 2
      (
        SLUG="$slug" NUM=0 AUTHOR=author TITLE="$title" BODY="$body" DIFF="$diff" SHA=""
        REPO_DIR="(no checkout: static benchmark)" RP_SCRATCH="" RP_LIVE_CI="" RP_LEVEL_NOTE=""
        THREAD="(no review thread: static benchmark)" PROMPT=""
        eval "$blk" || exit 2
        [ -n "$PROMPT" ] || exit 2
        printf '%s\n' "$PROMPT"
      ) > "$out.tmp"
      rc=$?
      ;;
    review-intent)
      local lr="$root/prompts/lead-review.md" in="$root/prompts/lead-review.d/intent.md" s
      if [ ! -r "$lr" ] || [ ! -r "$in" ]; then
        echo "review-bench: a lead-review prompt file is missing ($lr, $in)" >&2; return 2
      fi
      {
        cat "$lr"; printf '\n'; cat "$in"
        printf '\n## PR\n%s\n\n%s\n\n## Ticket thread\n(none: static benchmark)\n' "$title" "$body"
        for s in 'Scope notes' 'Prior verdict' 'Rules pack' 'Host suite' 'CI local' \
                 'Live probes' 'Main E2E' 'Conflict hotspots'; do
          printf '\n## %s\n(not run: static benchmark)\n' "$s"
        done
        printf '\n## Diff\n%s\n' "$diff"
      } > "$out.tmp"
      rc=$?
      ;;
    *)
      echo "review-bench: no prompt for lane $lane" >&2; return 2 ;;
  esac
  if [ "$rc" != 0 ]; then rm -f "$out.tmp"; return 2; fi
  mv -f "$out.tmp" "$out" || { rm -f "$out.tmp"; return 1; }
  return 0
}
