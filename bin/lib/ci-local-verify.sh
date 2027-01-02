#!/bin/bash
# bin/lib/ci-local-verify.sh — BH-6897. The one seam through which the build's
# pre-PR gate (bin/lib/prepr-gate.sh), bin/blocked-resolver.sh fix rounds and
# bin/lead-review.sh run bin/ci-local.sh. Sourced, never executed.
#
# WHY. On 2026-10-15 four of about fifteen approved PRs went red on a CI lint
# step after approval (#6858 state-paths guard, #6862 fixture-hygiene, #6867
# race-sigpipe-echo, a shellcheck/render red). The build ran the rules pack and
# a few fast lints, never the CI lint job itself. bin/ci-local.sh runs that
# job's steps from the workflow file, so the three lanes see what CI sees.
#
# CONTRACT
#   cl_on                 rc 0 when CI_LOCAL_GATE resolves to 1, rc 1 when 0.
#                         lane_knob (libs scope), then the env, then this lib's
#                         registry fragment default; anything not 0/1 is the
#                         fragment default. No literal here.
#   cl_budget             CI_LOCAL_BUDGET_S, resolved the same way; a value
#                         outside 60..3600 is the fragment default.
#   cl_run <bin> <tree> <base> <out> [args...]
#                         Runs `<bin> --tree <tree> --base <base> --out <out>
#                         --budget <cl_budget> [args...]` under a timeout of the
#                         budget plus 120 s, stdout to <out>.stdout, stderr to
#                         <out>.stderr. CL_BUDGET_CAP (seconds), when set and
#                         lower, replaces the budget. Prints one word:
#                           clean          rc 0  bin rc 0
#                           red            rc 1  bin rc 1 and a non-empty
#                                                <out>/findings.txt
#                           could-not-run  rc 2  any other rc (2, 124, ...), or
#                                                rc 1 with no finding
#                           skipped        rc 3  <bin> is not executable (every
#                                                product repo)
#                           off            rc 4  cl_on says 0
#   cl_run_tree <wt> <base> <out> [args...]
#                         cl_run for a PR's tree that nobody reviewed: main's
#                         bin/ci-local.sh, never the PR's copy. A copy that
#                         isolates each step itself (it loads
#                         bin/lib/unpriv-run.sh, BH-11957) runs as the caller:
#                         only root can drop a step to nobody, and a step must
#                         not share a user with the script that judges it. An
#                         older copy runs as nobody, with an emptied environment,
#                         on a snapshot of <wt> (ptr_judge in
#                         bin/lib/pr-tree-run.sh). The same words and rcs, and
#                         skipped = main ships no executable bin/ci-local.sh,
#                         whatever the PR adds. <out> holds findings.txt,
#                         steps.tsv and the step logs (joined in logs.txt
#                         when an older copy ran).
#   cl_findings <out>     <out>/findings.txt, at most 40 lines.
#   cl_keep_log <out> <dest>
#                         Keeps a run's output past its scratch tree (BH-12121):
#                         the last cl_log_lines lines of <out>.stdout, of
#                         <out>.stderr and of the log of each RED step in
#                         <out>/steps.tsv, each under a `== ... ==` heading.
#                         rc 0 only when <dest> is a file with content; else
#                         rc 1, no <dest>, no temp file, nothing on stderr.
#   cl_keep_log_note <out> <dest>
#                         cl_keep_log, then what the lead report says of it:
#                         <dest>, with a note when LEAD_REVIEW_EPHEMERAL=1 (a
#                         pool machine: the disk goes with it), or `not kept
#                         (the output could not be written)`. rc 0 always.
#   cl_log_lines          CI_LOCAL_LOG_LINES, resolved as cl_budget is; a value
#                         outside 20..5000 is the default.
#   cl_verify_lines <wt> <base> <out> [args...]  (args go to bin/ci-local.sh, e.g. --skip-rules-pack, BH-10018)
#                         The fix-round verify block: `== ci-local ==`, the
#                         findings when red, then `CI_LOCAL_EXIT: 1` (red),
#                         `CI_LOCAL_EXIT: 0` (clean) or `CI_LOCAL_EXIT: <word>`.
#                         Runs main's bin/ci-local.sh on <wt> (cl_run_tree).
#
# Knobs: CI_LOCAL_GATE, CI_LOCAL_BUDGET_S (catalog/lanes.d/_lib.ci-local.json) and
# CI_LOCAL_GIT_READ_S, CI_LOCAL_LOG_LINES (catalog/lanes.d/_lib.ci-local.knobs.d/).

_CL_LIB="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# Seconds over the budget before the kill, so ci-local can report its own timeout.
_CL_GRACE_S=120

# _cl_default <ENV> — the knob's default from this lib's registry fragment,
# under the harness root first and beside this lib second.
_cl_default() {
  local f root="${HARNESS:-${H:-}}" v=""
  for f in ${root:+"$root/catalog/lanes.d/_lib.ci-local.json"} \
           "$_CL_LIB/../../catalog/lanes.d/_lib.ci-local.json"; do
    [ -r "$f" ] || continue
    v=$(jq -r --arg e "$1" '.libs[]? | select(.id == "ci-local") | .knobs[]?
               | select(.env == $e) | .default // empty' "$f" 2>/dev/null)
    # A newer knob is its own file beside the fragment (BH-4987).
    [ -n "$v" ] || v=$(jq -r --arg e "$1" 'select(.env == $e) | .default // empty' "${f%.json}.knobs.d/$1.json" 2>/dev/null)
    [ -n "$v" ] && break
  done
  printf '%s' "$v"
}

# _cl_knob <ENV> — lane_knob in libs scope when the caller has it, else the
# harness root's lane-gate.sh in a subshell (the build driver does not keep
# lane_knob in its own shell), else the env. Empty when nothing answers.
_cl_knob() {
  local _LG_KIND=libs v="" root="${HARNESS:-${H:-}}" lg
  if command -v lane_knob >/dev/null 2>&1; then
    v=$(lane_knob ci-local "$1" 2>/dev/null)
  else
    for lg in ${root:+"$root/bin/lib/lane-gate.sh"} "$_CL_LIB/lane-gate.sh"; do
      [ -r "$lg" ] || continue
      v=$( . "$lg" 2>/dev/null && lane_knob ci-local "$1" 2>/dev/null )
      break
    done
  fi
  [ -n "$v" ] || v="${!1:-}"
  printf '%s' "$v"
}

cl_on() {
  local v
  v=$(_cl_knob CI_LOCAL_GATE)
  case "$v" in 0|1) ;; *) v=$(_cl_default CI_LOCAL_GATE) ;; esac
  # An unreadable fragment leaves the gate on: a run that cannot happen is
  # could-not-run, which never refuses anything.
  [ "$v" != 0 ]
}

cl_budget() {
  local v
  v=$(_cl_knob CI_LOCAL_BUDGET_S)
  case "$v" in ''|*[!0-9]*) v="" ;; *) { [ "$v" -lt 60 ] || [ "$v" -gt 3600 ]; } && v="" ;; esac
  [ -n "$v" ] || v=$(_cl_default CI_LOCAL_BUDGET_S)
  printf '%s' "$v"
}

# cl_git_read_s — CI_LOCAL_GIT_READ_S, resolved as cl_budget is.
cl_git_read_s() {
  local v
  v=$(_cl_knob CI_LOCAL_GIT_READ_S)
  case "$v" in ''|*[!0-9]*) v="" ;; *) { [ "$v" -lt 5 ] || [ "$v" -gt 900 ]; } && v="" ;; esac
  [ -n "$v" ] || v=$(_cl_default CI_LOCAL_GIT_READ_S)
  printf '%s' "$v"
}

# _cl_budget_capped — cl_budget, lowered to CL_BUDGET_CAP by a caller with its own
# deadline (the lead review). rc 1 when there is no number.
_cl_budget_capped() {
  local v
  v=$(cl_budget)
  case "$v" in ''|*[!0-9]*) return 1 ;; esac
  case "${CL_BUDGET_CAP:-}" in ''|*[!0-9]*) ;; *) [ "$CL_BUDGET_CAP" -lt "$v" ] && v="$CL_BUDGET_CAP" ;; esac
  printf '%s' "$v"
}

# _cl_word <rc> <out> — the word and rc for a run that ended with <rc>.
_cl_word() {
  if [ "$1" = 0 ]; then echo clean; return 0; fi
  if [ "$1" = 1 ] && [ -s "$2/findings.txt" ]; then echo red; return 1; fi
  echo could-not-run; return 2
}

cl_run() {
  local bin="${1:-}" tree="${2:-}" base="${3:-}" out="${4:-}" budget rc
  shift 4 2>/dev/null || { echo could-not-run; return 2; }
  # An off or skipped run clears <out> too: a resolver's next brief reads
  # <out>/findings.txt, and a stale one from an earlier round must not reach it.
  if ! cl_on; then rm -rf -- "${out:?}"; echo off; return 4; fi
  if [ ! -x "$bin" ]; then rm -rf -- "${out:?}"; echo skipped; return 3; fi
  budget=$(_cl_budget_capped) || { echo could-not-run; return 2; }
  rm -rf -- "${out:?}"; mkdir -p "$out" 2>/dev/null || { echo could-not-run; return 2; }
  timeout $((budget + _CL_GRACE_S)) "$bin" --tree "$tree" --base "$base" --out "$out" --budget "$budget" "$@" \
    > "$out.stdout" 2> "$out.stderr"; rc=$?
  _cl_word "$rc" "$out"
}

# _cl_run_isolating <wt> <base> <out> [args...] — cl_run with main's copy when it
# isolates its own steps. rc 9 and no output: it does not, so nothing ran.
_cl_run_isolating() (
  wt="$1" base="$2" out="$3"; shift 3
  PTR_W=""; PTR_PID=""   # an open snapshot is the caller's
  trap ptr_close EXIT; trap 'exit 143' TERM INT HUP
  ptr_open "$wt" "$base" >/dev/null && ptr_tool "$(ptr_trusted_ref "$wt" "$base")" >/dev/null \
    || { printf '%s\n' "$PTR_WHY" > "$out.stdout"; echo could-not-run; exit 2; }
  [ -r "$PTR_TOOL/bin/lib/unpriv-run.sh" ] && grep -qF '/lib/unpriv-run.sh' "$PTR_TOOL/bin/ci-local.sh" || exit 9
  cl_run "$PTR_TOOL/bin/ci-local.sh" "$wt" "$base" "$out" "$@"
)

cl_run_tree() {
  local wt="${1:-}" base="${2:-}" out="${3:-}" budget rc=0
  shift 3 2>/dev/null || { echo could-not-run; return 2; }
  rm -rf -- "${out:?}"
  if ! cl_on; then echo off; return 4; fi
  # shellcheck source=bin/lib/pr-tree-run.sh
  command -v ptr_judge >/dev/null 2>&1 || . "$_CL_LIB/pr-tree-run.sh" 2>/dev/null \
    || { echo "could not run: bin/lib/pr-tree-run.sh is not on this box" > "$out.stdout"; echo could-not-run; return 2; }
  ptr_ships "$wt" "$base" bin/ci-local.sh || rc=$?
  if [ "$rc" = 1 ]; then echo skipped; return 3; fi
  budget=$(_cl_budget_capped) && [ "$rc" = 0 ] || { echo could-not-run; return 2; }
  _cl_run_isolating "$wt" "$base" "$out" "$@"; rc=$?
  [ "$rc" = 9 ] || return "$rc"
  rc=0
  ptr_judge "$wt" "$base" $((budget + _CL_GRACE_S)) "$out" bin/ci-local.sh -- --budget "$budget" "$@" || rc=$?
  mv -f "$out/stdout" "$out.stdout" 2>/dev/null; mv -f "$out/stderr" "$out.stderr" 2>/dev/null
  _cl_word "$rc" "$out"
}

cl_findings() {
  head -40 "${1:-}/findings.txt" 2>/dev/null
}

cl_log_lines() {
  local v
  v=$(_cl_knob CI_LOCAL_LOG_LINES)
  case "$v" in ''|*[!0-9]*|?????*) v="" ;; *) { [ "$v" -lt 20 ] || [ "$v" -gt 5000 ]; } && v="" ;; esac
  [ -n "$v" ] || v=$(_cl_default CI_LOCAL_LOG_LINES)
  # Fallback of the settings row lib.ci-local.ci_local_log_lines.
  printf '%s' "${v:-200}"
}

# _cl_log_part <file> <lines> <heading> — nothing for an absent or empty file.
_cl_log_part() {
  [ -s "$1" ] || return 0
  printf '== %s (last %s lines) ==\n' "$3" "$2" && tail -n "$2" -- "$1" && echo
}

cl_keep_log() {
  local out="${1:-}" dest="${2:-}" tmp lines n step werr=0
  # mv would put the temp file inside a directory and answer 0.
  [ -n "$out" ] && [ -n "$dest" ] && [ ! -d "$dest" ] || return 1
  tmp="$dest.tmp.$$"; lines=$(cl_log_lines)
  rm -f -- "$dest" 2>/dev/null
  {
    _cl_log_part "$out.stdout" "$lines" "ci-local stdout" || werr=1
    _cl_log_part "$out.stderr" "$lines" "ci-local stderr" || werr=1
    while IFS=$'\t' read -r n step; do
      _cl_log_part "$out/step-$n.log" "$lines" "step $n: $step" || werr=1
    done < <(awk -F'\t' '$4 == "RED" {print $1 "\t" $2 " / " $3}' "$out/steps.tsv")
  } 2>/dev/null > "$tmp" || werr=1
  if [ "$werr" = 0 ] && [ -s "$tmp" ] && mv -f -- "$tmp" "$dest" 2>/dev/null && [ -f "$dest" ]; then return 0; fi
  rm -f -- "$tmp" 2>/dev/null
  return 1
}

cl_keep_log_note() {
  if ! cl_keep_log "$1" "$2"; then echo "not kept (the output could not be written)"
  elif [ "${LEAD_REVIEW_EPHEMERAL:-}" = 1 ]; then echo "$2 (on the pool machine's disk, removed with it)"
  else echo "$2"; fi
}

cl_verify_lines() {
  local wt="${1:-}" base="${2:-}" out="${3:-}" w
  shift 3 2>/dev/null || set --
  echo "== ci-local =="
  w=$(cl_run_tree "$wt" "$base" "$out" "$@")
  case "$w" in
    red)   cl_findings "$out"; echo "CI_LOCAL_EXIT: 1" ;;
    clean) echo "CI_LOCAL_EXIT: 0" ;;
    could-not-run) tail -n 3 "$out.stdout" 2>/dev/null; echo "CI_LOCAL_EXIT: could-not-run" ;;
    *)     echo "CI_LOCAL_EXIT: ${w:-could-not-run}" ;;
  esac
}
