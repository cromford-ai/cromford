#!/bin/bash
# bin/lib/suite-skip.sh — BH-11924: did a suite that exited 0 only skip?
#
# Sourced, never executed. A suite that finds no jq, no timeout(1) or the wrong
# box prints one line and exits 0. That is not a pass, so it proves nothing
# about the fault a nightly ticket names.
#
#   suite_skipped <output-file>   rc 0 when the last non-empty line says the
#                                 suite skipped. A count (`1 skipped`, `4 SKIP`)
#                                 is a pass with skipped cases, not a skip.
#
# Callers: bin/test-trace-safety.sh --gate (the `SUITE-SKIP <suite>` line that
# bin/nightly-close.sh reads) and bin/lib/nightly-recheck.sh.
suite_skipped() {
  local l
  l=$(grep -v '^[[:space:]]*$' "${1:-/dev/null}" 2>/dev/null | tail -n 1 | sed -E 's/[0-9]+ (skipped|skips?|SKIP(PED)?)//g')
  grep -qE '(^|[^A-Za-z_])SKIP(PED)?([^A-Za-z_]|$)|[Ss]kipping|^[Ss]kipped' <<<"$l"
}
