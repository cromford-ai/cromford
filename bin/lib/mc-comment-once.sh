#!/bin/bash
# shellcheck shell=bash
# bin/lib/mc-comment-once.sh — ONE CONDUCTOR STATE COMMENT PER (PR, STATE, HEAD)
# (BH-11379 W4, #9557 item 10). Sourced by bin/merge-conductor.sh (tick scope,
# config/merge-conductor.d/0400-*), never executed. Defines functions only.
#
# THE DEFECT. Each conductor writer that tells a PR why it is parked guarded
# itself (an attempt row, a ledger row) or not at all, with no shared key. A
# lost guard row, a wiped state dir or a second box posted the same state
# comment again on every tick (project-6#3827: 37 copies of one comment).
#
#   mc_comment_once <slug> <num> <state> <head> <body-file> [cmd ...]
#     Posts the comment at most once per (PR, state, head). The key is
#     `prcomment <slug lowercased>#<num> <state> <head12>` in the comment-mark
#     store (bin/lib/comment-mark.sh: ledgers kind `commented`, token `-`, the
#     file mark under $MC_STATE_DIR/comment-once/). The read rule is cm_has's:
#     a `cleared` row posts again, a ledger outage falls to the file mark.
#     <cmd ...> is the writer's own POST, run as given (its transport and
#     identity do not change); with no <cmd> the POST is
#     `gh_rest_comment <slug> <num> <body-file>`. Pass `-` as <body-file>
#     when <cmd> carries the body itself.
#     rc 0  posted now, or already on the thread (COMMENT_ONCE skip).
#     rc N  the POST's own non-zero rc. The mark is cleared again, so the
#           writer's own guard decides whether a later tick tries again.
#   THE MARK IS WRITTEN BEFORE THE POST (the `pqred` order). A crash between
#   the mark and the POST costs this head its one comment; it never repeats it.
#   A mark that cannot be written (ledger and file both refused) posts nothing.
#   Two ticks on one key: a per-key flock -n; the loser posts nothing.
#   A new head or a new state is a new key, so it is never suppressed.
#
# Knob MC_COMMENT_ONCE (row lane.merge-conductor.mc_comment_once, catalog/
# lanes.d/merge-conductor.knobs.d/MC_COMMENT_ONCE.json). Default 1. 0 = the
# path before BH-11379: <cmd> runs at once with no mark, so only the writer's
# own guard applies.
# Status lines: `COMMENT_ONCE skip|posted|failed <key>`, each written after the
# step it names.
# Test: tests/mc-comment-once.bh-11379-test.sh.

_mco_root="${MC_H:-${HARNESS:-${H:-}}}"
# comment-mark.sh is this file's sibling: the store it reads is the one beside it.
if ! declare -F cm_has >/dev/null 2>&1 && [ -r "${BASH_SOURCE[0]%/*}/comment-mark.sh" ]; then
  # shellcheck source=bin/lib/comment-mark.sh
  . "${BASH_SOURCE[0]%/*}/comment-mark.sh"
fi

_mco_log() { if command -v mc_log >/dev/null 2>&1; then mc_log "$*"; fi; return 0; }

# _mco_on — rc 0 when the knob is on (anything but 0).
_mco_on() {
  local v=""
  if command -v lane_knob >/dev/null 2>&1; then v=$(lane_knob merge-conductor MC_COMMENT_ONCE "${P:-}" 2>/dev/null); fi
  [ -n "$v" ] || v="${MC_COMMENT_ONCE:-}"
  # fallback 1: settings row lane.merge-conductor[.<project>].mc_comment_once (catalog/lanes.d/merge-conductor.knobs.d/MC_COMMENT_ONCE.json)
  case "$v" in ''|*[!0-9]*) v=1 ;; esac
  [ "$v" != 0 ]
}

# mc_comment_once_key <slug> <num> <state> <head> — the comment-mark key.
mc_comment_once_key() {
  local st="${3// /-}"
  printf 'prcomment %s#%s %s %s' "${1,,}" "$2" "$st" "${4:0:12}"
}

# _mco_post <slug> <num> <body-file> [cmd ...] — the POST, its rc passed back.
_mco_post() {
  local slug="$1" num="$2" f="$3"; shift 3
  if [ "$#" -gt 0 ]; then "$@" >/dev/null; return; fi
  gh_rest_comment "$slug" "$num" "$f"
}

mc_comment_once() {
  local slug="${1:-}" num="${2:-}" state="${3:-}" head="${4:-}" f="${5:-}" key mf lk rc fd
  shift 5 2>/dev/null || shift "$#"
  if ! _mco_on || [ -z "$slug" ] || [ -z "$num" ] || [ -z "$state" ] || [ -z "$head" ] || ! declare -F cm_has >/dev/null 2>&1; then
    _mco_post "$slug" "$num" "$f" "$@"; return
  fi
  key=$(mc_comment_once_key "$slug" "$num" "$state" "$head")
  mf="${MC_STATE_DIR:-${_mco_root:-${TMPDIR:-/tmp}}/state/merge-conductor}/comment-once/${key//[^A-Za-z0-9._-]/_}"
  lk="${_mco_root:-${TMPDIR:-/tmp}}/locks/comment-once-${key//[^A-Za-z0-9._-]/_}.lock"
  mkdir -p "${lk%/*}" 2>/dev/null
  # The lock fd is this shell's (no subshell), so GH_REST_STATUS from the
  # POST reaches the writer's own log line.
  { exec {fd}>>"$lk"; } 2>/dev/null || { _mco_log "COMMENT_ONCE skip $key: the lock cannot be opened, nothing sent this tick"; return 0; }
  if ! flock -n "$fd"; then
    exec {fd}>&-; _mco_log "COMMENT_ONCE skip $key: another tick holds this key"; return 0
  fi
  rc=0
  if cm_has "$key" - "$mf"; then
    _mco_log "COMMENT_ONCE skip $key"
  elif ! cm_put "$key" - "$mf"; then
    _mco_log "COMMENT_ONCE skip $key: the mark could not be written, nothing sent"
  else
    _mco_post "$slug" "$num" "$f" "$@" || rc=$?
    if [ "$rc" = 0 ]; then
      _mco_log "COMMENT_ONCE posted $key"
    else
      cm_clear "$key" "$mf" >/dev/null 2>&1
      _mco_log "COMMENT_ONCE failed $key: POST rc $rc (HTTP ${GH_REST_STATUS:-000}), the mark is cleared"
    fi
  fi
  exec {fd}>&-
  return "$rc"
}
