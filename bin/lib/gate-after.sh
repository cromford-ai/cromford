#!/bin/bash
# shellcheck shell=bash
# bin/lib/gate-after.sh — the hooks after a pre-push gate run (BH-11938).
# Sourced by the `prepush gate` span of bin/lib/rb/pr.sh, never executed.
#
# ga_fire <run|done> sources each $HARNESS/bin/lib/gate-after.d/<NN>-<name>.sh in
# file name order and calls ga_<name> <phase>.
#   run   at the end of each gate run. _PPG_RED and _PPG_CNR are NOT set for
#         this run yet: a hook reads $_PPG/summary.tsv.
#   done  one time, after the last run, when _PPG_RED and _PPG_CNR are final.
# A hook may read $_PPG, $_PPG_RED, $PROJECT, $KEY, $BRANCH and $BUILD. In phase
# done it may append to _PPG_CNR.
#
# A hook cannot reach the build: it runs in a subshell with stdout on stderr, so
# an `exit`, an unset name or a changed variable ends there. Only _PPG_CNR comes
# back, only in phase done, only from a hook that returned 0, and only when the
# new value starts with the old one. Anything else, a file with no ga_<name> and
# a missing dir write one line to $BUILD/pipeline.log and change nothing.
# ga_fire always returns 0.

_ga_log() {
  { printf '%s [%s/%s] GATE-AFTER %s\n' "$(STAMP)" "${PROJECT:-}" "${KEY:-}" "$*" >> "${BUILD:-}/pipeline.log"; } 2>/dev/null || :
}

ga_fire() {
  local phase="${1:-}" f name new rc
  [ -n "${HARNESS:-}" ] && [ -d "$HARNESS/bin/lib/gate-after.d" ] || { _ga_log "$phase no hook dir: no hook ran"; return 0; }
  for f in "$HARNESS"/bin/lib/gate-after.d/*.sh; do
    [ -f "$f" ] || continue
    name=${f##*/}; name=${name%.sh}; name=${name#[0-9]*-}
    # The last character is a mark: with no mark the hook left before the end.
    new=$(
      exec 3>&1 1>&2 </dev/null
      unset -f "ga_$name"
      . "$f" && command -v "ga_$name" >/dev/null 2>&1 || exit 127
      "ga_$name" "$phase" 3>&- || exit $?
      printf '%s.' "${_PPG_CNR-}" >&3
    ); rc=$?
    if [ "$rc" != 0 ] || [ -z "$new" ]; then _ga_log "$phase hook $name failed rc=$rc: ignored"; continue; fi
    [ "$phase" = done ] || continue
    new=${new%.}
    case "$new" in
      "${_PPG_CNR-}"*) _PPG_CNR=$new ;;
      *) _ga_log "$phase hook $name changed _PPG_CNR and did not append: ignored" ;;
    esac
  done
  return 0
}
