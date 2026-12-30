#!/bin/bash
# shellcheck shell=bash
# tests/lib/board-net.bh-11972.sh — the network side of a board fixture. The
# board adapter (bin/lib/tracker/board.sh) resolves the board host once per call
# and refuses a loopback address, so a suite needs one of these. Sourced, never
# run. <dir> must be ahead of the real tools on PATH.
#
#   board_getent <dir>   a `getent` that answers every name with 192.0.2.10, a
#                        documentation address: for a suite whose curl is a stub.
#                        No case does a DNS lookup.
#   board_front <dir>    for a suite with a REAL server on 127.0.0.1: the same
#                        `getent`, and a `curl` that sends
#                        http://board.invalid:<port> to 127.0.0.1:<port> and runs
#                        the real curl.
#
# Neither needs HARNESS_TEST_SANDBOX: CI's suite loop leaves it unset.

board_getent() {
  printf '#!/bin/bash\n[ "$1" = ahosts ] && printf "192.0.2.10 STREAM %%s\\n" "$2"\n' > "$1/getent" && chmod +x "$1/getent"
}

board_front() {
  local real; real=$(command -v curl) || return 1
  board_getent "$1" || return 1
  cat > "$1/curl" <<EOF
#!/bin/bash
to=()
case " \$*" in *" http://board.invalid:"*) to=(--noproxy '*' --connect-to board.invalid::127.0.0.1:) ;; esac
exec "$real" \${to[@]+"\${to[@]}"} "\$@"
EOF
  chmod +x "$1/curl"
}
