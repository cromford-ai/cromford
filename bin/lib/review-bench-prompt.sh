# owner: BH-10210.2
# shellcheck shell=bash
# bin/lib/review-bench-prompt.sh — the review-bench prompt seam (BH-10223, BH-10210.0).
#
# PLACEHOLDER THAT WORKS. BH-10210.2 replaces the body with the composition from
# the live review prompt and keeps the signature. Sourced; functions only.

# rb_prompt <lane> <case-dir> <out> — writes the review prompt for one case to
# <out>: a header naming the lane, ticket.md, diff.patch in a fenced block, and
# the answer contract the judge reads. rc 1 if a source file is missing.
rb_prompt() {
  local lane="${1:-}" dir="${2:-}" out="${3:-}"
  [ -n "$out" ] && [ -f "$dir/ticket.md" ] && [ -f "$dir/diff.patch" ] || return 1
  {
    printf '# Code review (review lane: %s)\n\n' "$lane"
    printf 'Review the change below against its ticket. Report every defect a user would be hurt by.\n\n'
    printf '## Ticket\n\n'
    cat "$dir/ticket.md"
    printf '\n## Diff (diff.patch)\n\n```diff\n'
    cat "$dir/diff.patch"
    printf '```\n\n## Answer format\n\n'
    printf 'List each finding on its own line as `- [BLOCK <class>] <file>: <why>` or `- [NOTE] <file>: <why>`.\n'
    printf 'End your answer with exactly one of these two lines, alone on the line:\n'
    printf 'VERDICT: APPROVE\n'
    printf 'VERDICT: BLOCK\n'
  } > "$out" || return 1
  return 0
}
