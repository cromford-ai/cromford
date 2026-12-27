#!/bin/bash
# tests/lib/node-tap-failures.sh — name the failing tests in a node --test (TAP)
# log. Sourced, never executed.
#
# node_tap_failures <file>: prints each `not ok` line, at any indent, with its
# YAML detail block, for at most 20 failures and 40 detail lines each, and says
# how many it left out. A `not ok` inside a YAML block, a comment or a test
# name is text, not a result; a `# TODO` or `# SKIP` result does not fail a
# run. Prints nothing when there is no failure or no file. Always returns 0, so
# it never changes a caller's verdict.
node_tap_failures() {
  [ -f "$1" ] || return 0
  awk '
    function close_block() {
      if (show && lines > 40) printf "%s  (%d more line(s) left out)\n", ind, lines - 40
      show = 0; inyaml = 0
    }
    inyaml {
      if (show && ++lines <= 40) print
      if ($0 == ind "  ...") close_block()
      next
    }
    after && $0 == ind "  ---" { after = 0; inyaml = 1; lines = 1; if (show) print; next }
    { after = 0; show = 0 }
    /^ *(not )?ok [0-9]+( |$)/ {
      match($0, /^ */); ind = substr($0, 1, RLENGTH); after = 1
      if ($0 ~ /^ *not ok/ && $0 !~ / # (TODO|SKIP)/) {
        if (++n <= 20) { show = 1; print }
      }
    }
    END {
      close_block()
      if (n > 20) printf "(%d more failing test(s) left out)\n", n - 20
    }' "$1"
  return 0
}
