#!/bin/bash
# bin/hosted-board-pr-link.sh <project> <KEY> <pr-number> <opened|merged>
# bin/hosted-board-pr-link.sh --deferred
#
# THE MOVE OF AN INBOUND PR LINK OF THE HOSTED BOARD (BH-8923). The jobs
# worker already wrote the `PR: <url>` comment and the pr_linked event
# (worker/jobs/src/lib/hosted-board-pr-link.js) and one wake row; the hub's
# wake loop (bin/lib/wake-class-hosted-board-pr.sh) launches this script for
# it. This script moves nothing itself. It writes a record dir with a RESULT
# line (`PR_CREATED <url>` or `PR_MERGED <url>`) and an empty `pr-link` file,
# and runs bin/board-closeout.sh on it. The close-out is the ONLY mover: its
# release-model, review-probe and production-red rules decide the status
# (review or in_progress on open, done on merge). In pr-link mode it skips the
# client-court guard and its own comment (the worker wrote the link comment).
#
# The hosted routes take a ticket key where they take an id (findTicket), so
# the close-out gets <KEY> as both.
#
# OUTCOMES. Close-out rc 0: one log line in logs/hosted-board-pr-link.log
# (`moved` with its `POSTED ... -> <status>` line). rc 0 with `status not moved`
# (the move POST timed out or was refused), rc 1, 3 or 4: one bin/alert-line.sh
# line with the stable id hosted-board-pr-<project>-<KEY>-<n>-<action> that names
# the close-out's stderr reason. No retry. The record dir is removed on every path.
#
# PRODUCTION RED. A merged close-out waits while the production deploy is red
# (rc 4, bin/lib/prod-red-defer.sh). That is not a failure: this script writes
# state/hosted-board-pr-deferred/<project>.<KEY>.<n> and one log line, no alert.
# `--deferred` (bin/hosted-board-deliver.sh, every minute on the hub) runs each
# such move again until the deploy is green. Any other outcome removes the file.
#
# OVER THE DRAIN CAP. bin/lib/wake-class-hosted-board-pr.sh writes the same file
# for a merged move over its cap, and <project>.<KEY>.<n>.opened for an open one,
# so the next `--deferred` run makes them. A merge run removes the waiting open
# move of its PR and key: the merge decides the final status.
#
# exit 0 always after the arguments are valid (the outcome is the log or the
# alert); 2 on bad arguments.
set -uo pipefail
HARNESS="${HARNESS:-/root/harness}"
BIN="$HARNESS/bin"
DEFER_DIR="$HARNESS/state/hosted-board-pr-deferred"
if [ "${1:-}" = --deferred ]; then
  for f in "$DEFER_DIR"/*; do
    [ -f "$f" ] || continue
    b="${f##*/}"; act=merged
    case "$b" in *.opened) act=opened; b="${b%.opened}" ;; esac
    pk="${b%.*}"   # split from the right: a project name may hold a dot
    "$BIN/hosted-board-pr-link.sh" "${pk%.*}" "${pk##*.}" "${b##*.}" "$act"
  done
  exit 0
fi
P="${1:-}"; KEY="${2:-}"; N="${3:-}"; ACT="${4:-}"
LOG="$HARNESS/logs/hosted-board-pr-link.log"
# The fleet-standard STAMP/log/say/die (estate-limits helper-def, BH-10657).
# shellcheck source=bin/lib/std/log.sh
. "$BIN/lib/std/log.sh" 2>/dev/null || exit 0
mkdir -p "$(dirname "$LOG")" 2>/dev/null
PFX="[hosted-board-pr-link/$P/$KEY]"

[[ "$P" =~ ^[A-Za-z0-9._-]+$ ]] && [[ "$KEY" =~ ^[A-Za-z0-9]{1,16}-[0-9]{1,9}$ ]] && [[ "$N" =~ ^[0-9]{1,9}$ ]] \
  || { echo "usage: hosted-board-pr-link.sh <project> <KEY> <pr-number> <opened|merged>" >&2; exit 2; }
case "$ACT" in
  opened) LINE=PR_CREATED ;;
  merged) LINE=PR_MERGED ;;
  *) echo "usage: hosted-board-pr-link.sh <project> <KEY> <pr-number> <opened|merged>" >&2; exit 2 ;;
esac
AID="hosted-board-pr-$P-$KEY-$N-$ACT"
DEFER="$DEFER_DIR/$P.$KEY.$N"
if [ "$ACT" = merged ]; then rm -f "$DEFER.opened"; else DEFER="$DEFER.opened"; fi
alert() { "$BIN/alert-line.sh" --id "$AID" --project "$P" "$*" >/dev/null 2>&1 || true; }

REPO=$("$BIN/fleet-conf.sh" "$P" repo 2>/dev/null) || REPO=""
if ! [[ "$REPO" =~ ^[A-Za-z0-9._-]+/[A-Za-z0-9._-]+$ ]]; then
  alert "hosted-board PR link $P $KEY #$N $ACT: no repo for $P in fleet.conf — status not moved"
  say "$PFX no repo for $P in fleet.conf — status not moved"
  rm -f "$DEFER"
  exit 0
fi
URL="https://github.com/$REPO/pull/$N"

D=$(mktemp -d "${TMPDIR:-/tmp}/hosted-board-pr-link.XXXXXX") || { alert "hosted-board PR link $P $KEY #$N $ACT: no temp dir — status not moved"; exit 0; }
trap 'rm -rf "$D"' EXIT
printf '%s %s\n' "$LINE" "$URL" > "$D/RESULT"
: > "$D/pr-link"

OUT=$("$BIN/board-closeout.sh" "$P" "$KEY" "$KEY" "$D" 2>"$D/stderr"); RC=$?
WHY=$(grep -v '^[[:space:]]*$' "$D/stderr" 2>/dev/null | tail -1 | sed -E 's/^[0-9-]+ [0-9:]+Z \[[^]]*\] //' | cut -c1-200)
if [ "$ACT" = merged ] && [ "$RC" = 4 ] && [[ "$WHY" == "production red since "* ]] && mkdir -p "$DEFER_DIR" 2>/dev/null; then
  [ -e "$DEFER" ] && exit 0
  if : > "$DEFER"; then
    say "$PFX $ACT $URL: deferred until the production deploy is green ($WHY)"
    exit 0
  fi
fi
rm -f "$DEFER"
case "$RC" in
  0)
    case "$OUT" in
      *"status not moved"*)
        alert "hosted-board PR link $P $KEY #$N $ACT: ${WHY:-no reason} — status not moved"
        say "$PFX $ACT $URL: status not moved (${WHY:-no reason}), alerted — $OUT" ;;
      *) say "$PFX $ACT $URL: moved — $OUT" ;;
    esac ;;
  *)
    alert "hosted-board PR link $P $KEY #$N $ACT: the close-out answered rc $RC (${WHY:-no reason}) — status not moved"
    say "$PFX $ACT $URL: close-out rc $RC (${WHY:-no reason}) — status not moved, alerted" ;;
esac
exit 0
