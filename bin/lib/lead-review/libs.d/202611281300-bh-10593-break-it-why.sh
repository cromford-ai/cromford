#!/bin/bash
# shellcheck shell=bash
# bin/lib/lead-review/libs.d/202611281300-bh-10593-break-it-why.sh — one optional lib of bin/lead-review.sh (docs/notes/2026-10-19-BH-7455-lead-review-libs.md). Sourced at top level, never run.
# BH-10593: lr_bi_why <bires> <bi dir> prints the reason slug of a break-it
# could-not-run (written by bin/lib/break-it.sh _bi_cnr to <bi dir>/break-it.why),
# `unrecorded` when the file is missing, and nothing for any other result.
# Missing lib = today's break-it line with no reason.
lr_bi_why() {
  local w
  [ "$1" = could-not-run ] || return 0
  w=$(head -n 1 "$2/break-it.why" 2>/dev/null | tr -cd 'a-z-' | head -c 32)
  printf '%s\n' "${w:-unrecorded}"
}
