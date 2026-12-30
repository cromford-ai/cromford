#!/bin/bash
# bin/lib/board-relay.sh — the first line of a comment that a person made on the
# hosted board and the board-intake lane posted in the tracker (BH-8922). The
# tracker shows the harness account as its author, so this line is the only sign
# that a person wrote it. The writer (bin/lib/hosted-board-intake.sh) and the
# two triage gates (bin/lib/gate-self-comments.sh, bin/lib/gate-trk-selfwrite.sh)
# use this one file.
#
# A relayed comment is a person's turn: it starts triage. It is NOT a person's
# command: bin/lib/hold.sh does not read this file, so a HOLD, RESUME or ABANDON
# in it stays the word of our App there. Doc: docs/HOSTED-BOARD.md.
#
# Sourced, never executed: no knob, no network, no output at source time.

# is_relay — jq, on one comment with a `body` (REST or tracker_read): true when
# the body starts with the head. A quote (`> …`) of a head is not one. \r?
# because GitHub serves CRLF.
# shellcheck disable=SC2034  # read by the sourcing libs
BOARD_RELAY_JQ_DEF='def is_relay: ((.body // "") | tostring | test("\\A[^\\s>][^\\r\\n]{0,119} wrote on the board:[ \\t]*\\r?\\n"));'

# board_relay_head <name> — `<name> wrote on the board:` and an empty line. The
# name becomes one line of at most 120 characters that is_relay accepts.
board_relay_head() {
  jq -nj --arg n "${1:-}" '($n | gsub("[\\s\\p{Cc}]+"; " ") | sub("^[ >]+"; "") | .[:120] | sub(" +$"; "")) as $n
    | (if $n == "" then "Someone" else $n end) + " wrote on the board:\n\n"'
}

# board_relay_text — stdin to stdout: the person's text with each `<!--` opened
# as `< !--`. The harness obeys hidden tags in a comment of its own App (nh-fp
# in bin/lib/hold.sh parks a ticket). Typed on the board, a tag is only text.
board_relay_text() { sed 's/<!--/< !--/g'; }
