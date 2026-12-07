#!/bin/bash
# file-health-ticket.sh <project> <prod-base> <pr-url>
# Files the out-of-band-work record ticket for the /api/health endpoint on this
# project's product board, then closes it (documentation ticket, no client action).
# The filing goes through the filer seam, trk_file_once (bin/lib/trk-file.sh):
# it searches the project's tracker first for an OPEN ticket with this exact
# title and reuses it (a run that died before the move), else creates once.
# Then tracker_transition <id> done. The board adapter's create sends
# {title, description}: no priority.
set -uo pipefail
PROJECT="$1"; PROD="$2"; PRURL="$3"
. "${HARNESS:-/root/harness}/bin/lib/env-path.sh" 2>/dev/null || . "$(dirname "${BASH_SOURCE[0]}")/lib/env-path.sh" 2>/dev/null || harness_env_dir() { printf '%s\n' "${1:-${HARNESS:-/root/harness}}/env"; }; HENV=$(harness_env_dir /root/harness)
set -a; . $HENV/global.env 2>/dev/null; . "$HENV/$PROJECT.env"; set +a
# Token NAME through bin/lib/board-creds.sh, base+prefix through fc_board_base
# (fleet.conf's board prefix, never a hardcoded board path) — BH-1955. Either
# one unresolved is a FAIL with no board call; the resolver writes the ALERTS line
# (board_base_var runs first so a base with no match or two gets one too).
# The entry point owns the root default (BH-2613.4): bin/lib/file-children.sh reads
# HARNESS, then H, and has no literal of its own.
H="${HARNESS:-/root/harness}"
LIB="$(dirname "${BASH_SOURCE[0]}")/lib"
# shellcheck source=bin/lib/file-children.sh
. "$LIB/file-children.sh" 2>/dev/null || { echo "FAIL: $LIB/file-children.sh is missing or unreadable"; exit 1; }
# shellcheck source=bin/lib/board-creds.sh
. "$LIB/board-creds.sh" 2>/dev/null || { echo "FAIL: $LIB/board-creds.sh is missing or unreadable"; exit 1; }
TOKEN_VAR=$(board_token_var "$PROJECT" "$HENV/$PROJECT.env" file-health-ticket) \
  || { echo "FAIL: could not resolve one *_INTERNAL_API_TOKEN from $HENV/$PROJECT.env (see ALERTS.log)"; exit 1; }
TOKEN="${!TOKEN_VAR:-}"
[ -n "$TOKEN" ] || { echo "FAIL: $TOKEN_VAR is empty in $HENV/$PROJECT.env"; exit 1; }
board_base_var "$PROJECT" "$HENV/$PROJECT.env" file-health-ticket >/dev/null \
  || { echo "FAIL: could not resolve one *_API_BASE / *_APP_BASE from $HENV/$PROJECT.env (see ALERTS.log)"; exit 1; }
BASE=$(fc_board_base "$PROJECT") \
  || { echo "FAIL: no board base for $PROJECT (fleet.conf board prefix / *_API_BASE / *_APP_BASE)"; exit 1; }
# shellcheck source=bin/lib/trk-file.sh
. "$LIB/trk-file.sh" 2>/dev/null || { echo "FAIL: $LIB/trk-file.sh is missing or unreadable"; exit 1; }
FCS="$H/bin/fleet-conf.sh"; [ -x "$FCS" ] || FCS="$(dirname "${BASH_SOURCE[0]}")/fleet-conf.sh"
REPO=$("$FCS" "$PROJECT" repo 2>/dev/null) || REPO=""
[ -n "$REPO" ] || { echo "FAIL: no repo for $PROJECT in fleet.conf"; exit 1; }

TITLE="Automatic health monitoring for the app (/api/health)"
DESC="<p>We added an automatic health monitor to the app: <a href=\"$PROD/api/health\">$PROD/api/health</a>.</p><p>Our monitoring fleet now checks it twice a day. It verifies 2 things: the database answers, and the AI connection actually works (a real test call, not just a key check). If the AI provider key stops working or runs out of credits, we get an alert within 12 hours instead of finding out from a broken feature days later.</p><p>Shipped today in $PRURL. Filed here for the record. Nothing is needed from your side.</p>"
TMPF=$(mktemp -d "${TMPDIR:-/tmp}/file-health.XXXXXX") || { echo "FAIL: mktemp failed"; exit 1; }
trap 'rm -rf "$TMPF"' EXIT
printf '%s\n' "$TITLE" > "$TMPF/title"
printf '%s' "$DESC" > "$TMPF/body"
# In this shell, never in a $( ): the seam's rc is the answer.
RC=0; trk_file_once "$REPO" "$TITLE" "$TMPF/title" "$TMPF/body" --exact > "$TMPF/out" 2> "$TMPF/err" || RC=$?
if [ "$RC" != 0 ]; then
  echo "FAIL: file: $(grep -m1 '^trk-file:' "$TMPF/err" 2>/dev/null || echo "rc $RC")"; exit 1
fi
TID=$(jq -r '.id // empty' "$TMPF/out" 2>/dev/null)
TKEY=$(jq -r '.key // "?"' "$TMPF/out" 2>/dev/null)
[ -n "$TID" ] || { echo "FAIL: file: the filer answered no ticket id"; exit 1; }

if tracker_transition "$TID" done >/dev/null 2>&1; then
  echo "OK $PROJECT ticket $TKEY (id $TID) filed+closed"
else
  echo "OK $PROJECT ticket $TKEY (id $TID) filed; the move to done did not take"
fi
