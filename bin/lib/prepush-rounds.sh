# shellcheck shell=bash
# bin/lib/prepush-rounds.sh — the bounded fix rounds of the pre-push gate
# (BH-11803). Sourced, never run. Defines functions only: no output at source
# time, safe under `set -u`.
#
# A red pre-push gate goes back to the build's own execute session (resumed)
# with the exact lines from the red checks, up to a bound from a settings row.
# At the bound the build pushes or blocks, by a second row. The caller is the
# `# >>> prepush gate` span of bin/lib/rb/pr.sh.
#
# ── KNOBS (settings rows; `.<project>` first, then the global row) ───────────
#   prepush.fix_rounds[.<project>]     0..3 fix rounds on a red gate.
#                                      Fallback 1 (the one round before BH-11803).
#   prepush.at_bound[.<project>]       push | block, still red at the bound.
#                                      Fallback block (fail closed: an unreadable
#                                      row never pushes a red head).
#   prepush.time_budget_s[.<project>]  1..3600, the time the gate runs may add
#                                      to a build before the log says `over`.
#                                      Fallback 300. A NOTE, never a stop.
#   Seed rows: worker/jobs/schema.d/*-bh-11803-prepush-rounds-knobs.sql.
#
# ── FUNCTIONS ────────────────────────────────────────────────────────────────
#   pprd_rounds                 the round bound
#   pprd_at_bound               push | block
#   pprd_budget_s               the time budget in seconds
#   pprd_budget_verdict <secs> <budget>     within | over | unknown
#   pprd_session <build>        the resumable execute session id, or nothing
#   pprd_findings <gate-txt>    the component and finding lines, verbatim
#   pprd_brief <gate-txt> <red-ids> <branch> <base> <round> <rounds>
#                               the fix prompt
#   pprd_section <red-ids> <rounds>         the PR body section at the bound
#   pprd_comment <red-ids> <rounds> <head>  the PR comment at the bound

# _pprd_knob <row> — the value of <row>.$PROJECT, else of <row>, else nothing
# with rc 1. No setting_get: rc 1.
_pprd_knob() {
  local row="$1" v
  command -v setting_get >/dev/null 2>&1 || return 1
  if [ -n "${PROJECT:-}" ] && v=$(setting_get "$row.$PROJECT" 2>/dev/null); then
    printf '%s' "$v"; return 0
  fi
  v=$(setting_get "$row" 2>/dev/null) || return 1
  printf '%s' "$v"
}

# _pprd_int <row> <lo> <hi> <fallback> — an integer row in lo..hi, else the fallback.
_pprd_int() {
  local v
  v=$(_pprd_knob "$1") || v=""
  v=$(printf '%s' "$v" | tr -d '[:space:]')
  case "$v" in ''|*[!0-9]*) echo "$4"; return 0 ;; esac
  v=$((10#$v))
  if [ "$v" -ge "$2" ] && [ "$v" -le "$3" ]; then echo "$v"; else echo "$4"; fi
}

# pprd_rounds — row prepush.fix_rounds[.<project>], 0..3, fallback 1.
pprd_rounds() { _pprd_int prepush.fix_rounds 0 3 1; }

# pprd_budget_s — row prepush.time_budget_s[.<project>], 1..3600, fallback 300.
pprd_budget_s() { _pprd_int prepush.time_budget_s 1 3600 300; }

# pprd_budget_verdict <secs> <budget> — `within` when secs <= budget, `over`
# when secs > budget, `unknown` when either is not a whole number. Pure: the
# caller measures the time, so a test needs no slow gate.
pprd_budget_verdict() {
  case "${1:-}" in ''|*[!0-9]*) echo unknown; return 0 ;; esac
  case "${2:-}" in ''|*[!0-9]*) echo unknown; return 0 ;; esac
  if [ "$((10#$1))" -le "$((10#$2))" ]; then echo within; else echo over; fi
}

# pprd_at_bound — row prepush.at_bound[.<project>]: push, else block (fallback).
pprd_at_bound() {
  local v
  v=$(_pprd_knob prepush.at_bound) || v=""
  case "$(printf '%s' "$v" | tr 'A-Z' 'a-z' | tr -d '[:space:]')" in
    push) echo push ;;
    *) echo block ;;
  esac
}

# pprd_session <build> — the execute session id of <build> when it can be
# resumed (ecb_resume_sid: a .session file and its transcript on this box), else
# nothing. Nothing when the execute call was killed for context
# (<build>/execute-run.txt.ctxkill): that session cannot take another turn.
pprd_session() {
  local build="${1:-}"
  [ -n "$build" ] && [ -d "$build" ] || return 0
  [ -e "$build/execute-run.txt.ctxkill" ] && return 0
  if ! command -v ecb_resume_sid >/dev/null 2>&1; then
    [ -n "${HARNESS:-}" ] && [ -r "$HARNESS/bin/lib/execute-checkpoint-brief.sh" ] || return 0
    . "$HARNESS/bin/lib/execute-checkpoint-brief.sh" 2>/dev/null || return 0
    command -v ecb_resume_sid >/dev/null 2>&1 || return 0
  fi
  ecb_resume_sid "$build" 2>/dev/null
  return 0
}

# pprd_findings <gate-txt> — every line of a bin/prepush-gate.sh output except
# the header (`prepush-gate: base ...`), the verdict (`prepush-gate: RED
# green=...`) and the green component rows. The red and could-not-run rows and
# their indented finding lines stay byte for byte. The gate already caps the
# finding lines at 15 per component, so there is no cap here.
pprd_findings() {
  [ -r "${1:-}" ] || return 0
  awk '/^prepush-gate: base [^ ]+ head / { next }
       /^prepush-gate: (GREEN|RED|COULD-NOT-RUN) green=/ { next }
       /^prepush-gate: [^ ]+ green rc=/ { next }
       { print }' "$1"
}

# _pprd_plan_paths — the fix-round rule on plan paths
# ($HARNESS/prompts/fix-round.d/plan-paths.md), or its one-line form.
_pprd_plan_paths() {
  local f="${HARNESS:-}/prompts/fix-round.d/plan-paths.md"
  if [ -n "${HARNESS:-}" ] && [ -s "$f" ]; then
    cat "$f"
  else
    echo "If this round adds or changes a path, add it to the plan's ## Files to touch. If it changes a test of another ticket, also add the ## Tests that must change line and the TEST-CHANGE: lines in the plan and in the PR body."
  fi
}

# pprd_brief <gate-txt> <red-ids> <branch> <base> <round> <rounds> — the fix prompt.
pprd_brief() {
  local txt="$1" ids="$2" br="${3:-HEAD}" base="${4:-origin/main}" r="${5:-1}" n="${6:-1}"
  printf 'The pre-push gate is red on branch %s in: %s (round %s of %s). These are the exact lines from the checks:\n\n' "$br" "$ids" "$r" "$n"
  pprd_findings "$txt"
  printf '\nThe whole gate output is in %s.\n\n' "$txt"
  _pprd_plan_paths
  printf "\nFix every red finding in the repo. Never weaken, skip or delete a test to get green. A stale schema fragment stamp is fixed with 'bin/prepush-gate.sh --restamp --base %s'. Run 'bin/prepush-gate.sh --base %s' to check your work. Commit your work. Do NOT push.\n" "$base" "$base"
}

# _pprd_list <red-ids> — one `- \`<id>\`` line per component. The ids come from
# the span's _ppg_ids: components joined by ", ", the rules pack ids inside
# [..] joined by "," with no space.
_pprd_list() {
  printf '%s\n' "$1" | awk '{ n = split($0, a, /, /); for (i = 1; i <= n; i++) if (a[i] != "") printf "- `%s`\n", a[i] }'
}

# pprd_section <red-ids> <rounds> — the PR body section for a head pushed red.
pprd_section() {
  printf '\n## Pre-push gate: red after %s fix round(s)\n\n' "$2"
  printf 'The pre-push gate on the build box was still red after %s fix round(s). The row prepush.at_bound is push, so the push went on. CI will show the same red. A PR comment names each red check:\n\n' "$2"
  _pprd_list "$1"
}

# pprd_comment <red-ids> <rounds> <head> — the PR comment for a head pushed red.
pprd_comment() {
  printf 'The pre-push gate on the build box was still red after %s fix round(s), so head %s was pushed red (row prepush.at_bound is push). CI will show the same red.\n\nRed checks:\n' "$2" "${3:0:12}"
  _pprd_list "$1"
  printf "\nRun 'bin/prepush-gate.sh --base origin/main' on the branch to see the findings.\n"
}
