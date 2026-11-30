#!/bin/bash
# bin/lib/std/log.sh — the standard STAMP, log, say and die (#10664 wave 1).
# Sourced, never executed. Plain top-level definitions only: no state, no exit
# or return at source time, so a second source changes nothing. It builds no
# path, so it reads no root (D43).
#
# Each body is the most common existing body in bin/ (docs/notes/
# 2026-11-28-BH-10695-std-library.md). bin/std-codemod.sh reads the definition
# lines below as the standard text, so keep each one on one line.
#
#   STAMP            UTC time, `YYYY-MM-DD HH:MM:SSZ`
#   log <msg...>     appends `<ISO time> <msg>` to $LOG
#   say <msg...>     appends `<STAMP> <msg>` to $LOG
#   die <msg...>     `<script>: <msg>` on stderr, exit 2

STAMP() { date -u '+%Y-%m-%d %H:%M:%SZ'; }
log() { printf '%s %s\n' "$(date -u +%FT%TZ)" "$*" >> "$LOG"; }
say() { echo "$(STAMP) $*" >> "$LOG"; }
die() { echo "${0##*/}: $*" >&2; exit 2; }
