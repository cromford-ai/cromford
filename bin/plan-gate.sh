#!/bin/bash
# bin/plan-gate.sh <plan.md>
# bin/plan-gate.sh --why <plan-gate.txt>   the PLAN_MALFORMED reason (BH-10965)
#
# Does every task in this plan carry its own proof and its own trace?
#
# WHY (SDLC item 5, 2026-09-06). The plan prompt has demanded two lines per task
# since 2026-08-14 — 'VALIDATE: <the exact command that proves this task is
# done>' and 'SATISFIES: <the ticket criterion this task delivers>' — and what
# checked it was `grep -q VALIDATE && grep -q SATISFIES` over the WHOLE FILE.
# One traced task in a ten-task plan passed that check. Then the repair pass
# ran at most once and the build continued into EXECUTE with a logged warning,
# so an untraced plan cost a paid execute session and a paid review before
# anybody read it. TK-143 #517 and the early-engagement incident are both the same family: work
# that reached a reviewer without a written trace back to what the client asked
# for.
#
# WHAT A TASK IS HERE. Plans are markdown written by a model, so the unit is
# recognized rather than declared:
#   - a heading (any level) that is not one of the contract's own sections;
#   - a TOP-LEVEL list item under a heading that is not itself a task (so
#     "## Tasks" + "1. ..." splits into tasks, while "### Task 1" + its own
#     sub-bullets stays ONE task and the bullets are its detail).
# A block is SCORED only if it is labelled a task ("Task 3", "T9", "task:") or
# carries a colon-anchored VALIDATE:/SATISFIES: line. Prose, a file list, an
# edge-case bullet: not scored, because a gate that invents tasks refuses good
# plans, and this one refuses.
#
# AND THE WHOLE-FILE FLOOR LIVES HERE TOO, because there must be exactly one
# definition of what a trace line looks like. The old floor in run-build.sh was
# `grep '^[[:space:]]*VALIDATE:'`, which does not match `- VALIDATE:` — the
# bullet form 27 of the last 150 plans actually use. It fired a repair session
# on every one of them, and as a REFUSAL it would have blocked them all.
#
# DELIBERATELY FORGIVING, in five places, measured against every plan on this
# box (637 of them: zero would be refused since the contract shipped on
# 2026-08-14, and every plan that predates it is refused, correctly):
#   - fenced code blocks are skipped whole (a sample command that says VALIDATE:
#     is not the trace of a task);
#   - the contract's own sections (## System invariants, ## Requirements
#     coverage, ## Acceptance tests, ## QA screens) and a ## Verification
#     checklist are skipped whole — none of them is a task, and all of them
#     name the keywords;
#   - a mere MENTION of the keywords never opens a task block, only a
#     colon-anchored line does: "D6: every VALIDATE command runs unpiped" is a
#     discipline note, and 30 historical plans carry one;
#   - once a block IS a task, the bare capitalised word anywhere in it counts as
#     the trace, so "VALIDATE (unpiped, D6): npm test" scores;
#   - a plan whose trace lines exist but whose tasks this parser cannot see is
#     `unavailable` (rc 3), never `untraced`. A gate that cannot run says so.
#
# NO NETWORK, NO REPO ACCESS, NO MODEL CALL — one markdown file in, a verdict
# out, so an operator can re-run it against an archived record and get the same
# answer bin/run-build.sh got.
#
# PLAN_GATE_MAX_LIST (default 8) bounds the UNTRACED listing, never the counts.
#
# SHARED FILES (prompts/plan-contract.md §11). PLAN_GATE_HOTSPOTS=<file> names
# a hotlist, one repo path per line (bin/lib/hotspot-context.sh writes it). A
# hotspot path the plan names outside fences, `## Sibling claims` and
# `## Shared files` must be listed under `## Shared files` on a line that also
# gives a reason. This is a REPORT: it never changes the exit code. Unset, the
# output is exactly the trace report.
#
# VERIFY BUDGET (BH-9779). The `## Verify` list has a budget
# (bin/lib/plan-verify-budget.sh, the lib lane plan-verify-budget knobs).
#
# OUTCOME REPLAY (prompts/plan-contract.md §16). PLAN_GATE_PERF=1 says the
# ticket is perf/cost; then, or when the plan has a `## Target metric` heading,
# the plan needs a target line and an outcome-replay acceptance item.
#
# prints: PLAN_TASKS / PLAN_UNTRACED / PLAN_TRACE_LINES (the file-wide floor),
#         one "UNTRACED: <label> — <what is missing>" line per offender,
#         with PLAN_GATE_HOTSPOTS: PLAN_SHARED_NAMED, one "SHARED_UNLISTED:
#         <path>" / "SHARED_NOREASON: <path>" line per offender and
#         PLAN_SHARED: ok | unlisted | unread, with PLAN_GATE_TICKET: one
#         "UNTRACED: spec trace — <section>: <why>" line per gap and
#         PLAN_SPEC_TRACE: ok | missing | n/a | unread, with PLAN_GATE_TICKET:
#         one "UNTRACED: coverage — <rows vs items>" line when short and
#         PLAN_COVERAGE: ok (...) | short | unread (no line when the ticket
#         body has no Scope list), with a shared-contracts file: one
#         "UNTRACED: shared contract — <id>: <requires> (triggered by
#         <path>)..." line per unlisted id and PLAN_CONTRACTS: ok (...) |
#         unlisted | unread (no line without the file), PLAN_OUTCOME_REPLAY:
#         ok | missing | n/a with one "UNTRACED: outcome replay — <gap>"
#         line per gap, PLAN_VERIFY_DURATIONS: <file> | unread,
#         PLAN_VERIFY_SUITES: <n> and PLAN_VERIFY_BUDGET: ok | over | off | n/a
#         with one "UNTRACED: verify budget — line <n>: <rule>: <excerpt>"
#         line per hit (bin/lib/plan-verify-budget.sh), a side check's rc 2
#         with no failing status line as "  NOTE: <name> check returned rc 2
#         with no finding; not counted", on rc 2 PLAN_REFUSED_BY: <names>
#         (trace failure-modes spec-trace coverage shared-contracts
#         outcome-replay verify-budget video-points), with PLAN_GATE_VIDEO (BH-10112): one
#         "UNTRACED: video point — <id>: <unmapped|bad mapping>" line per
#         offender and PLAN_VIDEO_POINTS: ok (<n> points) | miss | unread (no
#         line when unset or unreadable), and last
#         PLAN_TRACE: ok | untraced | unavailable
#
# exit 0  every task block carries both lines
# exit 2  the plan is missing one of the lines entirely, or a task block is
#         missing one of them, or a ticket-aware check refused  (the refusal case)
# exit 3  no plan file, or a traced plan whose tasks this parser cannot see
set -uo pipefail
MAXLIST="${PLAN_GATE_MAX_LIST:-8}"
case "$MAXLIST" in ''|*[!0-9]*) MAXLIST=8 ;; esac

# ---- --why <plan-gate.txt>: the PLAN_MALFORMED reason (BH-10965) ---------------
# Reads ONE gate output (no plan, no network) and prints one line: a clause per
# check in `PLAN_REFUSED_BY:`, joined by "; ", after "after one repair pass, ".
# An output written before that line existed: the names come from the failing
# status lines and PLAN_UNTRACED > 0. Nothing named: says so. The trace clause
# is written only when `trace` refused, so it never reads "0 of N untraced".
# Unreadable file: nothing, rc 0. Lists are bounded by PLAN_GATE_MAX_LIST.
_pg_items() { # _pg_items <file> <UNTRACED prefix> <sed after the prefix> <sep>
  sed -n "s/^  UNTRACED: $2 — //p" "$1" | sed "$3" | head -n "$MAXLIST" | awk -v sep="$4" '{ s = s (NR > 1 ? sep : "") $0 } END { printf "%s", s }'
}
pg_why() {
  local g="$1" names n c out="" t u lib
  [ -n "$g" ] && [ -r "$g" ] && [ -f "$g" ] || return 0
  if grep -q '^PLAN_REFUSED_BY:' "$g"; then
    names=$(sed -n 's/^PLAN_REFUSED_BY:[[:space:]]*//p' "$g" | tail -n 1)
  else
    u=$(sed -n 's/^PLAN_UNTRACED:[[:space:]]*//p' "$g" | tail -n 1)
    names=""
    { case "$u" in ''|*[!0-9]*|0) false ;; esac || grep -q '^  UNTRACED: the whole plan — ' "$g"; } && names=trace
    grep -qx 'PLAN_FAILURE_MODES: missing' "$g" && names="$names failure-modes"
    grep -qx 'PLAN_SPEC_TRACE: missing' "$g" && names="$names spec-trace"
    grep -qx 'PLAN_COVERAGE: short' "$g" && names="$names coverage"
    grep -qx 'PLAN_CONTRACTS: unlisted' "$g" && names="$names shared-contracts"
    grep -qx 'PLAN_OUTCOME_REPLAY: missing' "$g" && names="$names outcome-replay"
    grep -qx 'PLAN_VERIFY_BUDGET: over' "$g" && names="$names verify-budget"
    grep -qx 'PLAN_VIDEO_POINTS: miss' "$g" && names="$names video-points"
  fi
  for n in $names; do
    case "$n" in
      trace)
        t=$(sed -n 's/^PLAN_TASKS:[[:space:]]*//p' "$g" | tail -n 1)
        u=$(sed -n 's/^PLAN_UNTRACED:[[:space:]]*//p' "$g" | tail -n 1)
        if [ "${t:-0}" = 0 ]; then c="the plan carries no VALIDATE/SATISFIES lines at all"
        else
          # A task label may hold " — " itself; the reason after the LAST one is
          # what the parser appended. Side-check lines carry their own prefix.
          c="$u of $t task(s) still untraced ($(sed -n 's/^  UNTRACED: //p' "$g" \
            | grep -Ev '^(the whole plan|failure modes|spec trace|coverage|shared contract|outcome replay|verify budget|video point) — ' \
            | sed 's/^\(.*\) — .*$/\1/' | head -n "$MAXLIST" | awk '{ s = s (NR > 1 ? ", " : "") $0 } END { printf "%s", s }'))"
        fi ;;
      failure-modes) c="the failure modes are still incomplete ($(_pg_items "$g" 'failure modes' 's/:.*//' ', '))" ;;
      spec-trace) c="the spec trace is still missing ($(grep -c '^  UNTRACED: spec trace — ' "$g") gap(s))" ;;
      coverage)
        c=""; lib="$(cd "$(dirname "$0")" && pwd)/lib/coverage-rows.sh"
        [ -r "$lib" ] && c=$( . "$lib" >/dev/null 2>&1 && cr_why_note "$g")
        [ -n "$c" ] || c="the coverage table is still short" ;;
      shared-contracts) c="shared contracts still unlisted ($(_pg_items "$g" 'shared contract' 's/:.*//' ', '))" ;;
      outcome-replay) c="the outcome replay is still missing ($(_pg_items "$g" 'outcome replay' 's/^//' '; '))" ;;
      video-points) c="video points still unmapped ($(_pg_items "$g" 'video point' 's/:.*//' ', '))" ;;
      verify-budget) c="the Verify list is still over budget ($(grep -c '^  UNTRACED: verify budget — ' "$g") hit(s))" ;;
      *) c="the $n check refused" ;;
    esac
    out="${out:+$out; }$c"
  done
  [ -n "$out" ] || out="the plan gate refused the plan (rc 2) and named no check; see plan-gate.txt"
  printf 'after one repair pass, %s\n' "$out"
}
if [ "${1:-}" = --why ]; then pg_why "${2:-}"; exit 0; fi

PLAN="${1:-}"

[ -n "$PLAN" ] && [ -s "$PLAN" ] || {
  echo "PLAN_GATE_UNAVAILABLE no readable plan at ${PLAN:-<none>}"
  echo "PLAN_TRACE: unavailable"; exit 3; }

REPORT=$(awk -v maxlist="$MAXLIST" '
  function strip(s) {
    gsub(/^[ \t]+/, "", s); sub(/^#+[ \t]*/, "", s)
    sub(/^([-*+]|[0-9]+[.)])[ \t]+/, "", s)
    sub(/^\*\*/, "", s); sub(/\*\*[ \t]*$/, "", s)
    gsub(/[ \t]+$/, "", s); return s
  }
  # A task DESIGNATOR: "Task 4", "Task:", "T9". Never "Tasks", which is a
  # section heading whose list items are the tasks, and never "Task creation
  # pattern ..." — project-3 TK-77 opens a codegraph-findings bullet exactly that
  # way, and reading it as a task block demoted a plan for a sentence.
  # The designator has to END the label or be followed by punctuation: project-1
  # TK-232 opens a dependency bullet with "Task 0 below gates the build on the
  # helper ...", which is prose ABOUT a task. "Task 4 — ", "Task 2:", "T9 —"
  # and a bare "Task 3" are labels; "Task 0 below" is a sentence.
  function istask(s,   t) {
    t = tolower(strip(s))
    return (t ~ /^task[ \t]*[:.)-]/ \
         || t ~ /^task[ \t]*[0-9]+[ \t]*([^0-9a-z ]|$)/ \
         || t ~ /^t[0-9]+[ \t]*([^0-9a-z ]|$)/)
  }
  # TWO STRENGTHS, ON PURPOSE, and mixing them up costs a good plan either way.
  #
  # STRICT (a colon-anchored VALIDATE:/SATISFIES:) is the only evidence that
  # makes an unlabelled block a TASK. Every plan carries prose bullets that
  # merely NAME the keywords — "Build-discipline rules that bite: D6, every
  # VALIDATE command runs unpiped" — and 30 historical project-4/project-3/project-2
  # plans turn into untraced tasks the moment a mention is enough to open one.
  #
  # LOOSE (the bare capitalised word anywhere in the block) is what SCORES a
  # block that is already a task. project-4 TK-1040 wrote "VALIDATE (each run
  # unpiped, true exit codes — D6): `npm run ...`", which is a real trace with
  # a parenthetical before its colon.
  function mark(l) {
    if (l ~ /VALIDATE[ \t]*:/)  { strictv = 1; nv++ }
    if (l ~ /SATISFIES[ \t]*:/) { stricts = 1; ns++ }
    if (l ~ /(^|[^A-Za-z])VALIDATE([^A-Za-z]|$)/)  hasv = 1
    if (l ~ /(^|[^A-Za-z])SATISFIES([^A-Za-z]|$)/) hass = 1
  }
  # The file-wide floor counts the trace lines of a skipped section too: the question
  # it answers is "does this plan carry the two contract lines AT ALL", and a plan
  # that put them under ## Acceptance tests carries them.
  function countonly(l) {
    if (l ~ /VALIDATE[ \t]*:/)  nv++
    if (l ~ /SATISFIES[ \t]*:/) ns++
  }
  function flush(   why) {
    if (!open) return
    if (task || strictv || stricts) {
      tasks++
      if (!(hasv && hass)) {
        untraced++
        why = (!hasv && !hass) ? "no VALIDATE and no SATISFIES" : (!hasv ? "no VALIDATE" : "no SATISFIES")
        if (nlist < maxlist) { nlist++; lines = lines sprintf("  UNTRACED: %s — %s\n", label, why) }
      }
    }
    # headtask/tasklvl reset TOGETHER: they are one piece of state ("a task
    # block is open at level N"), and leaving headtask armed after the block
    # closed makes the NEXT same-level heading fold into a closed block instead
    # of opening its own — which both swallows a real "## Task 2" and lets a
    # trace bullet under a skipped section open a phantom block.
    open = 0; task = 0; hasv = 0; hass = 0; strictv = 0; stricts = 0; label = ""; tasklvl = 0; headtask = 0
  }
  function start(l, t) { flush(); open = 1; label = substr(strip(l), 1, 60); task = t }
  {
    line = $0
    if (line ~ /^[ \t]*(```|~~~)/) { fence = 1 - fence; next }
    if (fence) next
    ishead = (line ~ /^#+[ \t]/)
    if (ishead) { match(line, /^#+/); lvl = RLENGTH }
    # A skipped contract section runs to the next heading at its own level or
    # above, so its sub-headings go with it.
    if (skiplvl > 0) { if (ishead && lvl <= skiplvl) skiplvl = 0; else { countonly(line); next } }
    if (ishead) {
      # A DEEPER heading inside a task block is part of that task, not the next
      # one: "### Task 1" / "#### Steps" / "- VALIDATE:" must score Task 1, or
      # the sub-heading steals the trace lines and Task 1 is refused untraced.
      if (headtask && lvl > tasklvl) { mark(line); next }
      # ...plus "## Verification checklist", which the plan prompt asks for by
      # name and which is a list of commands, not of tasks: every line in it
      # carries a check and none of them delivers a client criterion.
      if (tolower(strip(line)) ~ /^(system invariants|requirements coverage|acceptance tests|qa screens|verification|shared files|shared contracts|spec changes from comments|spec trace)/) {
        flush(); skiplvl = lvl; next
      }
      start(line, istask(line)); headtask = task; if (task) tasklvl = lvl
      mark(line); next
    }
    # A VALIDATE/SATISFIES bullet belongs to the task above it; it never opens
    # one. Without this every trace line would become its own untraced task.
    if (line ~ /^[ \t]*(([-*+]|[0-9]+[.)])[ \t]+)?(\*\*)?(VALIDATE|SATISFIES)[ \t]*:/) {
      if (!open) start("(before the first heading)", 0)
      mark(line); next
    }
    # `-`, `*` and `1.` only: a wrapped prose line that happens to begin with
    # `+ ` is not a task (project-3 TK-72 wrapped a shell command that way, and the
    # phantom bullet stole the SATISFIES line of the real task).
    if (!headtask && line ~ /^[ ]?([-*]|[0-9]+[.)])[ \t]+/) { start(line, istask(line)); mark(line); next }
    mark(line)
  }
  END {
    flush()
    printf "PLAN_TASKS: %d\n", tasks + 0
    printf "PLAN_UNTRACED: %d\n", untraced + 0
    printf "PLAN_TRACE_LINES: validate=%d satisfies=%d\n", nv + 0, ns + 0
    if (nv + 0 == 0 || ns + 0 == 0)
      printf "  UNTRACED: the whole plan — %s\n",
        (nv + 0 == 0 && ns + 0 == 0 ? "no VALIDATE and no SATISFIES lines anywhere" \
         : (nv + 0 == 0 ? "no VALIDATE line anywhere" : "no SATISFIES line anywhere"))
    if (untraced + 0 > 0) {
      printf "%s", lines
      if (untraced > nlist) printf "  ... and %d more\n", untraced - nlist
    }
    printf "%s\t%s\n", "PLAN_RC_HINT",
      ((nv + 0 == 0 || ns + 0 == 0) ? 2 : (untraced + 0 > 0 ? 2 : (tasks + 0 == 0 ? 3 : 0)))
  }
' "$PLAN" 2>/dev/null)

[ -n "$REPORT" ] || { echo "PLAN_GATE_UNAVAILABLE the parser produced no report"
  echo "PLAN_TRACE: unavailable"; exit 3; }
RC=$(printf '%s\n' "$REPORT" | sed -n 's/^PLAN_RC_HINT\t//p' | tail -1)
printf '%s\n' "$REPORT" | grep -v '^PLAN_RC_HINT'

# ---- which check refused (BH-10965) ---------------------------------------------
# PG_REFUSED names every check that set rc 2, in run order; `PLAN_REFUSED_BY:`
# prints it just before `PLAN_TRACE: untraced`, and `--why` reads it back. A
# side check refuses only when it returned 2 AND printed its own failing status
# line (anchored, so "short (not enforced, ...)" is not one): `pfm_check` ends in
# awk, and an awk that dies also exits 2. Without the line it is a tool error,
# named in a NOTE and not counted. The trace refused when the awk hint said 2.
PG_REFUSED=""
[ "$RC" = 2 ] && PG_REFUSED=trace
pg_side() { # pg_side <name> <failing status line> <cmd...>
  local name="$1" fail="$2" out rc
  shift 2
  out=$("$@"); rc=$?
  [ -n "$out" ] && printf '%s\n' "$out"
  [ "$rc" = 2 ] || return 0
  if grep -qxF -- "$fail" <<<"$out"; then
    PG_REFUSED="${PG_REFUSED:+$PG_REFUSED }$name"
    [ "$RC" = 0 ] && RC=2
  else
    echo "  NOTE: $name check returned rc 2 with no finding; not counted"
  fi
  return 0
}

# ---- the failure-mode checklist (BH-5800, prompts/plan-contract.md §13) -------
# A plan that changes bin/ or worker/ answers the six questions in
# catalog/plan-failure-modes.tsv; bin/lib/plan-failure-modes.sh decides. A gap
# refuses the plan the way an untraced task does (rc 2, the same repair pass).
# No lib on this box, or no readable catalog: no check, and the trace decides.
PFM_LIB="$(cd "$(dirname "$0")" && pwd)/lib/plan-failure-modes.sh"
if [ -r "$PFM_LIB" ] && . "$PFM_LIB"; then
  pg_side failure-modes "PLAN_FAILURE_MODES: missing" pfm_check "$PLAN" "${PLAN_FAILURE_MODES_CATALOG:-$(cd "$(dirname "$0")/.." && pwd)/catalog/plan-failure-modes.tsv}"
fi

# ---- the spec trace (BH-6485, prompts/plan-contract.md §17) -------------------
# PLAN_GATE_TICKET=<ticket-meta.json> (bin/lib/rb/plan.sh PG_RUN sets it): a
# ticket whose body names `Spec:` sections or `Reference:` screens needs one
# `## Spec trace` line per section and each Reference under `## QA screens`.
# A gap refuses the plan (rc 2, the same repair pass). Unset: no check, and the
# output is what it was. No lib on this box: no check.
ST_LIB="$(cd "$(dirname "$0")" && pwd)/lib/spec-trace.sh"
if [ -n "${PLAN_GATE_TICKET:-}" ] && [ -r "$ST_LIB" ] && . "$ST_LIB"; then
  pg_side spec-trace "PLAN_SPEC_TRACE: missing" st_plan_check "$PLAN" "$PLAN_GATE_TICKET"
fi

# ---- the coverage rows (BH-9441, prompts/plan-contract.md §4) -----------------
# PLAN_GATE_TICKET set and a ticket body with a `## Scope` list: the plan's
# `## Requirements coverage` table needs at least one row per Scope item. A
# short table refuses the plan (rc 2, the same repair pass). No Scope section,
# unset, or no lib on this box: no refusal, and the trace decides.
CR_LIB="$(cd "$(dirname "$0")" && pwd)/lib/coverage-rows.sh"
if [ -n "${PLAN_GATE_TICKET:-}" ] && [ -r "$CR_LIB" ] && . "$CR_LIB"; then
  pg_side coverage "PLAN_COVERAGE: short" cr_plan_check "$PLAN" "$PLAN_GATE_TICKET"
fi

# ---- the shared contracts (BH-9498, prompts/plan-contract.md §18) -------------
# PLAN_GATE_CONTRACTS=<file>, else shared-contracts.tsv beside the plan when it
# exists (bin/verification-map.sh render --contracts-out writes it from the
# build's worktree). A contract the plan's paths trigger must be named under
# `## Shared contracts`; an unlisted one refuses the plan (rc 2, the same repair
# pass). No file, or no lib on this box: no line, and the trace decides.
SC_FILE="${PLAN_GATE_CONTRACTS:-}"
[ -z "$SC_FILE" ] && [ -f "$(dirname "$PLAN")/shared-contracts.tsv" ] && SC_FILE="$(dirname "$PLAN")/shared-contracts.tsv"
SC_LIB_PATH="$(cd "$(dirname "$0")" && pwd)/lib/shared-contracts.sh"
if [ -n "$SC_FILE" ] && [ -r "$SC_LIB_PATH" ] && . "$SC_LIB_PATH"; then
  pg_side shared-contracts "PLAN_CONTRACTS: unlisted" sc_plan_check "$PLAN" "$SC_FILE"
fi

# ---- the outcome replay (prompts/plan-contract.md §16) ------------------------
# A perf/cost plan (PLAN_GATE_PERF=1 from the plan stage, or a `## Target
# metric` heading in the plan) states its target and an outcome-replay
# acceptance item; bin/lib/perf-plan-rule.sh decides. A gap refuses the plan
# (rc 2, the same repair pass). No lib on this box: no check.
PPR_LIB="$(cd "$(dirname "$0")" && pwd)/lib/perf-plan-rule.sh"
if [ -r "$PPR_LIB" ] && . "$PPR_LIB" && command -v pt_plan_check >/dev/null 2>&1; then
  pg_side outcome-replay "PLAN_OUTCOME_REPLAY: missing" pt_plan_check "$PLAN"
fi

# ---- the Verify budget (BH-9779) -----------------------------------------------
# The plan's `## Verify` list names only the suites this change can break, one
# command per suite: no loop or glob over tests/, a run on main for at most a
# few suites, no "run with no timeout", no suite over the slow limit.
# bin/lib/plan-verify-budget.sh decides. A list over its budget refuses the plan
# (rc 2, the same repair pass). No lib on this box: no check.
PVB_LIB="$(cd "$(dirname "$0")" && pwd)/lib/plan-verify-budget.sh"
if [ -r "$PVB_LIB" ] && . "$PVB_LIB"; then
  pg_side verify-budget "PLAN_VERIFY_BUDGET: over" pvb_plan_check "$PLAN"
fi

# ---- the video points (BH-10112, docs/VIDEO-CONTEXT.md) -----------------------
# PLAN_GATE_VIDEO=<video-context.json> (bin/lib/rb/plan.sh PG_RUN sets it when
# the build has one): every point of the client's video maps to a task, or says
# `not in this ticket: <where>` or `overridden by the written spec: <quote>`,
# under `## Video points`. A miss refuses the plan (rc 2, the same repair pass).
# Unset or unreadable: no line, and the output is what it was.
if [ -n "${PLAN_GATE_VIDEO:-}" ] && [ -r "$PLAN_GATE_VIDEO" ] && [ -f "$PLAN_GATE_VIDEO" ]; then
  VP_OUT=$(python3 -I "$(cd "$(dirname "$0")" && pwd)/lib/plan-validate.py" --video-points "$PLAN_GATE_VIDEO" --plan-file "$PLAN" 2>/dev/null); VP_RC=$?
  case "$VP_RC" in
    0) echo "PLAN_VIDEO_POINTS: ok ($(sed -n 's/^VPOK //p' <<<"$VP_OUT" | tail -1) points)" ;;
    1) sed -n -e 's/^VPMISS \([^ ]*\).*/  UNTRACED: video point — \1: unmapped/p' \
              -e 's/^VPBAD \([^ ]*\).*/  UNTRACED: video point — \1: bad mapping/p' <<<"$VP_OUT"
       echo "PLAN_VIDEO_POINTS: miss"
       PG_REFUSED="${PG_REFUSED:+$PG_REFUSED }video-points"
       [ "$RC" = 0 ] && RC=2 ;;
    *) echo "PLAN_VIDEO_POINTS: unread" ;;
  esac
fi

# ---- the tables looked at (BH-9925, prompts/iron-laws.d/20261124-schema-shape.md)
# A plan that adds a table or a model (`create table`, `model X {`, "a new D1
# table") carries a `## Tables looked at` list; a plan without one is refused
# (rc 2, the same repair pass). Knob PLAN_TABLES_LOOKED_AT_ENFORCE=0: a NOTE
# line only. No lib on this box: no line, no check.
TL_LIB="$(cd "$(dirname "$0")" && pwd)/lib/plan-tables-looked.sh"
if [ -r "$TL_LIB" ] && . "$TL_LIB"; then
  tl_conf; tl_plan_check "$PLAN"
  [ $? = 2 ] && [ "$RC" = 0 ] && RC=2
fi

# ---- the Shared-files report (prompts/plan-contract.md §11) -------------------
# A whole-path mention: the byte before and after the path is not a path byte
# ([A-Za-z0-9_./@-]), except one sentence-ending "." with no path byte after it.
if [ -n "${PLAN_GATE_HOTSPOTS:-}" ]; then
  if [ -r "$PLAN_GATE_HOTSPOTS" ] && [ -f "$PLAN_GATE_HOTSPOTS" ]; then
    awk '
      function strip(s) {
        gsub(/^[ \t]+/, "", s); sub(/^#+[ \t]*/, "", s); gsub(/[*`]/, "", s)
        gsub(/[ \t]+$/, "", s); return s
      }
      function pb(c) { return c ~ /[A-Za-z0-9_.\/@-]/ }
      # mentions(l, p) — how many whole-path mentions of p are in l; sets rest
      # to l with each of them cut out.
      function mentions(l, p,   n, i, b, a, a2, off, out) {
        n = 0; out = ""; off = 0
        while ((i = index(substr(l, off + 1), p)) > 0) {
          i += off
          b = (i > 1) ? substr(l, i - 1, 1) : ""
          a = substr(l, i + length(p), 1); a2 = substr(l, i + length(p) + 1, 1)
          if (!pb(b) && (!pb(a) || (a == "." && !pb(a2)))) {
            n++; out = out substr(l, off + 1, i - 1 - off); off = i + length(p) - 1
          } else {
            out = out substr(l, off + 1, i - off); off = i
          }
        }
        rest = out substr(l, off + 1)
        return n
      }
      # FILENAME, not FNR == NR: an EMPTY hotlist (measured, zero rows) would
      # make the plan itself read as the list.
      FILENAME == ARGV[1] { sub(/\r$/, ""); if ($0 != "" && !($0 in hot)) { hot[$0] = 1; order[++nh] = $0 }; next }
      {
        line = $0
        if (line ~ /^[ \t]*(```|~~~)/) { fence = 1 - fence; next }
        if (fence) next
        if (line ~ /^#+[ \t]/) {
          match(line, /^#+/); lvl = RLENGTH
          if (mode != "" && lvl <= modelvl) mode = ""
          t = tolower(strip(line))
          if (t ~ /^shared files/)   { mode = "shared"; modelvl = lvl; next }
          if (t ~ /^sibling claims/) { mode = "skip";   modelvl = lvl; next }
        }
        if (mode == "skip") next
        for (k = 1; k <= nh; k++) {
          p = order[k]
          if (!mentions(line, p)) continue
          if (mode == "shared") {
            r = rest
            for (j = 1; j <= nh; j++) if (mentions(r, order[j])) r = rest
            if (r ~ /[A-Za-z]/) listed[p] = 1; else noreason[p] = 1
          } else named[p] = 1
        }
      }
      END {
        nn = 0; for (k = 1; k <= nh; k++) if (order[k] in named) nn++
        printf "PLAN_SHARED_NAMED: %d\n", nn
        bad = 0
        for (k = 1; k <= nh; k++) {
          p = order[k]
          if ((p in named) && !(p in listed) && !(p in noreason)) { printf "  SHARED_UNLISTED: %s\n", p; bad++ }
        }
        for (k = 1; k <= nh; k++) {
          p = order[k]
          if ((p in noreason) && !(p in listed)) { printf "  SHARED_NOREASON: %s\n", p; bad++ }
        }
        print "PLAN_SHARED: " (bad ? "unlisted" : "ok")
      }
    ' "$PLAN_GATE_HOTSPOTS" "$PLAN" 2>/dev/null || echo "PLAN_SHARED: unread"
  else
    echo "PLAN_SHARED: unread"
  fi
fi
case "$RC" in
  0) echo "PLAN_TRACE: ok" ;;
  2) echo "PLAN_REFUSED_BY: ${PG_REFUSED:-none}"
     echo "PLAN_TRACE: untraced" ;;
  3) echo "PLAN_GATE_UNAVAILABLE nothing in this plan reads as a task block"
     echo "PLAN_TRACE: unavailable" ;;
  *) echo "PLAN_GATE_UNAVAILABLE the parser reached no verdict"
     echo "PLAN_TRACE: unavailable"; RC=3 ;;
esac
exit "$RC"
