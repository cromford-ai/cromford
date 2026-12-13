# shellcheck shell=bash
# bin/lib/soak-static.sh — the static-check seam of the new-test soak gate
# (bin/soak-gate.sh, BH-11757). Sourced, never executed.
#
# owner: BH-11757.2
#
# Contract (the caller does not change when the body is filled):
#   soak_static_check <file> <base>
#     <file>  a repo-relative test path the gate selected
#     <base>  the base ref the gate diffs against
#   rc 0  clean
#   rc 1  a finding; one line per finding on stdout:
#         soak-static: <file>:<line>: <reason>
#
# In BH-11759 (the tracer) the body is a placeholder that returns 0.
# BH-11760 fills it.
soak_static_check() {
  return 0
}
