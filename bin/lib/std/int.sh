#!/bin/bash
# bin/lib/std/int.sh — the standard integer check (#10664 wave 1).
# Sourced, never executed. One definition, no state: safe to source 2 times.
# It builds no path, so it reads no root (D43).
#
#   std_is_int <v>   rc 0 when <v> is a non-negative integer (digits only),
#                    rc 1 for empty, unset, a sign, a decimal point or a space

std_is_int() { case "${1:-}" in ''|*[!0-9]*) return 1 ;; esac; return 0; }
