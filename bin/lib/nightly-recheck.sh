#!/bin/bash
# bin/lib/nightly-recheck.sh — BH-11924: a nightly ticket whose suite is green on
# current main is finished. "Does not reproduce" is a result, not a request for a
# person: #11893 ended EXECUTE_EMPTY twice and then NEEDS_HUMAN.
#
# Sourced, never executed. Callers: bin/prebuild-repro.sh (before the plan, so
# no model call is spent) and bin/lib/rb/execute.sh (when the execute session
# changed nothing). Run it with the build's work tree as the cwd.
#
#   nr_recheck <project> <ticket> <key> <build-dir>
#     rc 0  not a nightly ticket, already closed, or switched off
#     rc 10 green on main: commented with the proof and closed
#     rc 11 green on main, but the comment or the close was refused
#     rc 20 red on main
#     rc 21 could not run it (no fetch, no work tree, a stall, a skip)
#   nr_result <build-dir>    the RESULT line for rc 10 and 11
#   nr_on_empty <build-dir>  execute's call: rc 0 and NR_RESULT set on 10 or 11
#
# IS IT A NIGHTLY TICKET? The author is cromford[bot] or
# github-actions[bot], the body has `<!-- harness-nightly-red:<suite> -->`, the
# title is the one bin/nightly-ticket.sh writes for that suite, the path is
# tests/….sh with no `..`, and main has the file. The body is text that anybody
# can write, so it is matched, passed as one argument, and never evaluated.
#
# THE RUN. A detached work tree of the fetched main in a temp dir, `bash
# <suite>` once, through sgp_run (bin/lib/suite-progress.sh): the only limit is
# its stall window. The suite gets a clean environment: no token, no harness
# root. Only the work tree added here is removed.
#
# Switch: NIGHTLY_RECHECK (row lane.prebuild-repro[.<project>].nightly_recheck,
# fallback 1). Tests: tests/nightly-recheck.bh-11924-test.sh.
_NR_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
NR_RESULT=""

_nr_on() {
  local v
  if command -v lane_knob >/dev/null 2>&1; then v=$(lane_knob prebuild-repro NIGHTLY_RECHECK "$1" 2>/dev/null); else v="${NIGHTLY_RECHECK:-1}"; fi
  [ "${v:-1}" != 0 ]
}
_nr_note() { # _nr_note <build> <state> <suite> <sha> <rc> <secs>
  printf 'state=%s\nsuite=%s\nsha=%s\nrc=%s\nsecs=%s\n' "$2" "$3" "$4" "$5" "$6" > "$1/nightly-recheck.txt"
  printf 'nightly-recheck: %s %s on %s (exit %s, %s s)\n' "$2" "$3" "${4:0:12}" "$5" "$6" >> "$1/pipeline.log"
}

# _nr_suite <issue-json> — the suite of a nightly ticket, or rc 1.
_nr_suite() {
  local s
  # The App has the name of the harness's own repo (bin/lib/deployment.sh).
  # shellcheck source=bin/lib/deployment.sh
  . "${HARNESS_DEPLOYMENT_FILE-$(dirname "${BASH_SOURCE[0]}")/deployment.sh}" 2>/dev/null || return 1
  jq -e --arg app "${HARNESS_REPO##*/}[bot]" '.state == "open" and .pull_request == null and (.user.login == $app or .user.login == "github-actions[bot]")' "$1" >/dev/null 2>&1 || return 1
  s=$(jq -r '.body // ""' "$1" | sed -n 's/.*<!-- harness-nightly-red:\([^ ]*\) -->.*/\1/p' | head -n 1)
  [[ "$s" =~ ^tests/[A-Za-z0-9._/-]+\.sh$ ]] || return 1
  case "$s" in *..*) return 1 ;; esac
  [ "$(jq -r '.title // ""' "$1")" = "Nightly: $s red on main" ] || return 1
  printf '%s' "$s"
}

# A subshell on purpose: its EXIT trap removes the work tree on every path, a
# SIGTERM included, and the caller's own traps and functions stay as they are.
nr_recheck() (
  p="${1:-}"; ticket="${2:-}"; key="${3:-}"; b="${4:-}"; h="${HARNESS:-${H:-}}"
  [ -n "$h" ] && [ -n "$p" ] && [ -d "$b" ] && _nr_on "$p" || exit 0
  # shellcheck source=bin/lib/tracker.sh
  . "$_NR_DIR/tracker.sh" 2>/dev/null; . "$_NR_DIR/tracker/github-issues.sh" 2>/dev/null
  # shellcheck source=bin/lib/suite-progress.sh
  . "$_NR_DIR/suite-progress.sh" 2>/dev/null; . "$_NR_DIR/suite-skip.sh" 2>/dev/null
  command -v trk_gh_close_completed >/dev/null 2>&1 && command -v sgp_run >/dev/null 2>&1 && command -v suite_skipped >/dev/null 2>&1 || exit 0
  n=$(trk_gh_issue_number "$p" "$key" 2>/dev/null); rc=$?
  [ "$rc" != 3 ] || exit 0                          # not a GitHub-issues board
  [ -n "$n" ] || n="$ticket"
  TRK_SLUG=$("$h/bin/fleet-conf.sh" "$p" repo 2>/dev/null)
  W=$(mktemp -d "${TMPDIR:-/tmp}/nightly-recheck.XXXXXX") || exit 0
  G=(git -c core.hooksPath=/dev/null); ref="refs/nightly-recheck/$$-$BASHPID"
  trap '"${G[@]}" worktree remove --force "$W/tree" >/dev/null 2>&1; git update-ref -d "$ref" >/dev/null 2>&1; rm -rf "$W"' EXIT
  trap 'exit 143' TERM INT
  trk_gh_issue_raw "$n" > "$W/issue" 2>/dev/null || exit 0
  suite=$(_nr_suite "$W/issue") || exit 0

  # A ref of its own: the build's origin/main does not move under its diff base.
  if ! "${G[@]}" fetch -q --refmap= origin "+refs/heads/main:$ref" >/dev/null 2>&1; then
    _nr_note "$b" could-not-run "$suite" - - 0; exit 21
  fi
  sha=$(git rev-parse "$ref")
  git cat-file -e "$sha:$suite" 2>/dev/null || exit 0  # the suite left main
  "${G[@]}" worktree add -q --detach "$W/tree" "$sha" >/dev/null 2>&1 || { _nr_note "$b" could-not-run "$suite" "$sha" - 0; exit 21; }

  : > "$W/out"; rc=0
  PROJECT="$p" sgp_run "$W/out" npm "" env -i PATH="$PATH" HOME="${HOME:-/root}" LANG="${LANG:-C.UTF-8}" TMPDIR="${TMPDIR:-/tmp}" HARNESS_TEST_SANDBOX=1 \
    bash -c 'cd "$1" && exec bash "$2" </dev/null' _ "$W/tree" "$suite" || rc=$?
  tail -c 20000 "$W/out" > "$b/nightly-recheck.out" 2>/dev/null
  if [ "${SGP_OUTCOME:-done}" != "done" ] || { [ "$rc" = 0 ] && suite_skipped "$W/out"; }; then
    _nr_note "$b" could-not-run "$suite" "$sha" "$rc" "$SGP_SECS"; exit 21
  fi
  [ "$rc" = 0 ] || { _nr_note "$b" red "$suite" "$sha" "$rc" "$SGP_SECS"; exit 20; }

  {
    printf 'This fault does not reproduce on current main, so the ticket closes.\n\n'
    printf -- '- Commit: `%s`\n- Command: `bash %s`\n- Exit code: 0\n- Time: %s seconds\n\n' "$sha" "$suite" "$SGP_SECS"
    printf 'If a later night is red for this suite, a nightly ticket opens again.\n<!-- harness-nightly-green:%s -->\n' "$suite"
  } > "$W/comment.md"
  if trk_gh_comment "$n" "$W/comment.md" >/dev/null 2>&1 && trk_gh_close_completed "$n" > "$W/answer" 2>/dev/null \
     && [ "$(jq -r '.state // empty' "$W/answer" 2>/dev/null)" = closed ]; then
    _nr_note "$b" closed "$suite" "$sha" 0 "$SGP_SECS"; exit 10
  fi
  _nr_note "$b" close-failed "$suite" "$sha" 0 "$SGP_SECS"; exit 11
)

nr_result() {
  local f="${1:-}/nightly-recheck.txt" st s sha
  st=$(sed -n 's/^state=//p' "$f" 2>/dev/null); s=$(sed -n 's/^suite=//p' "$f" 2>/dev/null); sha=$(sed -n 's/^sha=//p' "$f" 2>/dev/null)
  if [ "$st" = closed ]; then printf 'BUILD_DEFERRED nightly-green %s on %s: ticket closed' "$s" "${sha:0:12}"
  else printf 'BUILD_DEFERRED nightly-green %s on %s: ticket close failed, retrying next offer' "$s" "${sha:0:12}"
  fi
}

nr_on_empty() {
  local b="${1:-}" rc=0
  nr_recheck "${PROJECT:-}" "${TICKET:-}" "${KEY:-}" "$b" || rc=$?
  case "$rc" in 10) : > "$b/COMMENTED" ;; 11) ;; *) return 1 ;; esac
  # shellcheck disable=SC2034 # bin/lib/rb/execute.sh writes it as the RESULT
  NR_RESULT=$(nr_result "$b")
}
