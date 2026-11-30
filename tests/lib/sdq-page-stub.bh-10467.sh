#!/bin/bash
# tests/lib/sdq-page-stub.bh-10467.sh — BH-10467: the page-read bridge for a
# suite's stub `gh` that answers only the old --paginate reads of a PR's
# comments or reviews. Two readers moved from --paginate to one GET per page
# (`gh api <path> -X GET -F per_page=100 -F page=<p> [-q <prog>]`), so the gh
# shim cache can serve them:
#
#   - sdq_payload_last (bin/lib/mc-stale-dequeue.sh), no -q. The old call was
#     `gh api --paginate repos/<o>/<r>/issues/<n>/comments?per_page=100`.
#   - bg_read (bin/lib/block-gate.sh), with -q. The old call was
#     `gh api <path> --paginate -q <prog>`, <path> being
#     repos/<o>/<r>/issues/<n>/comments or repos/<o>/<r>/pulls/<n>/reviews.
#
# A suite whose stub answers only the --paginate shape sources this file as
# the FIRST line after the shebang of its stub (the path written in literally,
# because some lanes run under `env -i`):
#
#   sed -i "2i . '$DIR/tests/lib/sdq-page-stub.bh-10467.sh'" "$T/shim/gh"
#
# Page 1 re-runs the stub itself ("$0") with the exact --paginate argv main
# sent, so the suite's own arm answers, logs and counts it as before: a count
# of `--paginate` lines stays true, and a failing arm still fails with its own
# exit code and output.
#   - No -q: its pages are joined into one list (a --paginate answer is one
#     array per page). An answer that is not JSON arrays goes back as it was,
#     so a broken answer stays broken. A later page answers `[]`.
#   - With -q: the arm's lines go back as they are (the -q program is passed
#     on unchanged). A later page answers nothing (an empty page).
# A later page is not logged. Every other argv falls through to the stub,
# untouched.
if [ "${1:-}" = api ] && [[ "${2:-}" =~ ^repos/[^/]+/[^/]+/(issues/[0-9]+/comments|pulls/[0-9]+/reviews)$ ]] && [ "${3:-}" = -X ]; then
  _sp_pg="" _sp_q="" _sp_hasq=0 _sp_prev=""
  for _sp_a in "$@"; do
    case "$_sp_a" in page=*) _sp_pg="${_sp_a#page=}" ;; esac
    [ "$_sp_prev" = -q ] && { _sp_q="$_sp_a"; _sp_hasq=1; }
    _sp_prev="$_sp_a"
  done
  if [ "$_sp_hasq" = 1 ]; then
    if [ "$_sp_pg" = 1 ]; then
      "$0" api "$2" --paginate -q "$_sp_q"
      exit $?
    fi
    exit 0
  fi
  if [[ "$2" =~ /issues/[0-9]+/comments$ ]]; then
    if [ "$_sp_pg" = 1 ]; then
      _sp_out=$("$0" api --paginate "$2?per_page=100") || { _sp_rc=$?; printf '%s' "$_sp_out"; exit "$_sp_rc"; }
      printf '%s' "$_sp_out" | jq -sc '[.[] | if type == "array" then .[] else error("not a list") end]' 2>/dev/null \
        || printf '%s' "$_sp_out"
      exit 0
    fi
    printf '[]\n'; exit 0
  fi
fi
