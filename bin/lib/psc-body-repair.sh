#!/bin/bash
# shellcheck shell=bash
# bin/lib/psc-body-repair.sh — repair a PR body the pre-review self-check
# refused, from the build's own record: the plan the PR diff carries (BH-11103).
# Sourced by bin/lib/lead-gates-selfcheck.sh (lgsc_repair), never run. Pure: no
# network, no state.
#
#   pbr_build <repo> <base> <head> <body-file> <refusals> <out-file>
#       <refusals> is the self-check's REFUSE lines with `REFUSE ` cut, one a
#       line (`<rule>: <text>`). The plan is the first .harness/specs/*/plan.md
#       in <base>...<head> (the psc_plan_missing locator), read with
#       `git show <head>:<path>`. Only three rules are repairable:
#         body-why         `## Why` = the plan's `## Why` section, else the first
#                          paragraph under its first `## Scope...` heading
#                          (3+ words, else not repairable).
#         body-acceptance  `## Acceptance tests` = the plan's `## Acceptance
#                          tests` section (3+ words, else not repairable).
#         test-ownership   psc_test_change_section <plan> "" (plan sources
#                          only), when it names every refused path with a
#                          premise.
#       Every other rule (closes-not-met, evidence-head, plan-files,
#       foreign-commits, body-live-probe, plan-validate, ...) is never
#       repaired: a record cannot honestly supply a judgement.
#       The text goes after the body, between `<!-- psc-body-repair head=<head> -->`
#       and `<!-- /psc-body-repair -->`. A body that already holds a block for
#       this head is not repaired again.
#       rc 0 = <out-file> holds the repaired body, and stdout names the
#       repaired rules, one a line. rc 1 = nothing repairable (or the result
#       is over GitHub's 65,536-character body limit). rc 2 = cannot tell (no
#       plan in the diff, a git read failed, no temp file).
#
# Call pbr_build ONLY in a subshell (`$( ... )`). This file has no top-level
# source. pbr_build sources bin/lib/pr-self-check.sh in its own body when
# _psc_section or psc_test_change_section is not defined, and that source
# defines psc_check and the other psc_* functions. In a subshell it never
# replaces a function of the caller (a test's stub psc_check, BH-11103
# comment 7285721523).

# GitHub's PR body limit: a vendor constant, not a knob.
PBR_BODY_MAX=65536

# _pbr_words — rc 0 when stdin has 3 or more words (the body-* rule's count).
_pbr_words() {
  awk '{ n = split($0, w, /[^A-Za-z]+/); for (i = 1; i <= n; i++) if (length(w[i]) >= 2) c++ }
       END { exit !(c >= 3) }'
}

# _pbr_trim — stdin without its leading and trailing blank lines.
_pbr_trim() {
  awk 'NF { started = 1 } started { buf[++n] = $0 } END { while (n > 0 && buf[n] ~ /^[[:space:]]*$/) n--; for (i = 1; i <= n; i++) print buf[i] }'
}

# _pbr_first_para — stdin's first paragraph (up to the first blank line after text).
_pbr_first_para() {
  awk 'NF { on = 1; print; next } on { exit }'
}

pbr_build() {
  local repo="$1" base="$2" head="$3" body="$4" refusals="$5" out="$6"
  local files plan pf rules="" add="" sec r paths p tcs bad
  # shellcheck source=bin/lib/pr-self-check.sh
  { command -v _psc_section >/dev/null 2>&1 && command -v psc_test_change_section >/dev/null 2>&1; } \
    || . "${BASH_SOURCE[0]%/*}/pr-self-check.sh" 2>/dev/null || return 2
  command -v _psc_section >/dev/null 2>&1 && command -v psc_test_change_section >/dev/null 2>&1 || return 2
  [ -r "$body" ] && [ -n "$out" ] || return 2
  files=$(git -C "$repo" diff --no-renames --name-only "$base...$head" 2>/dev/null) || return 2
  plan=$(grep -E '^\.harness/specs/[^/]+/plan\.md$' <<<"$files" | head -1)
  [ -n "$plan" ] || return 2
  grep -qF -- "<!-- psc-body-repair head=$head -->" "$body" && return 1
  # Into a file first, never `git show | grep -q` (the SIGPIPE note of psc_plan_missing).
  pf=$(mktemp "${TMPDIR:-/tmp}/pbr-plan.XXXXXX" 2>/dev/null) || return 2
  if ! git -C "$repo" show "$head:$plan" > "$pf" 2>/dev/null; then rm -f "$pf"; return 2; fi

  if grep -q '^body-why:' <<<"$refusals"; then
    sec=$(_psc_section "$pf" '^#+[[:space:]]+why([^a-z]|$)' | _pbr_trim)
    _pbr_words <<<"$sec" || sec=$(_psc_section "$pf" '^#+[[:space:]]+scope' | _pbr_trim | _pbr_first_para)
    if _pbr_words <<<"$sec"; then
      add="$add"$'\n## Why\n\n'"$sec"$'\n'; rules="$rules"$'body-why\n'
    fi
  fi
  if grep -q '^body-acceptance:' <<<"$refusals"; then
    sec=$(_psc_section "$pf" '^#+[[:space:]]+acceptance tests' | _pbr_trim)
    if _pbr_words <<<"$sec"; then
      add="$add"$'\n## Acceptance tests\n\n'"$sec"$'\n'; rules="$rules"$'body-acceptance\n'
    fi
  fi
  if grep -q '^test-ownership:' <<<"$refusals"; then
    # The refused paths. `and N more` hides paths: not repairable.
    paths=$(sed -n 's/^test-ownership: \(tests\/[^ ]*\) is a test of .*/\1/p' <<<"$refusals")
    sec=$(psc_test_change_section "$pf" "")
    tcs=$(grep -E '^TEST-CHANGE:' <<<"$sec")
    bad=0
    grep -qE '^test-ownership: and [0-9]+ more' <<<"$refusals" && bad=1
    [ -n "$paths" ] || bad=1
    while IFS= read -r p; do
      [ -n "$p" ] || continue
      _psc_test_change_ok "$tcs" "$p" || bad=1
    done <<<"$paths"
    if [ "$bad" = 0 ]; then
      add="$add$sec"$'\n'; rules="$rules"$'test-ownership\n'
    fi
  fi
  rm -f "$pf"
  [ -n "$rules" ] || return 1
  {
    cat "$body"
    printf '\n\n<!-- psc-body-repair head=%s -->\n%s\n<!-- /psc-body-repair -->\n' "$head" "$add"
  } > "$out" 2>/dev/null || return 2
  if [ "$(wc -m < "$out")" -gt "$PBR_BODY_MAX" ]; then rm -f "$out"; return 1; fi
  printf '%s' "$rules"
  return 0
}
