#!/bin/bash
# shellcheck shell=bash
# bin/lib/lead-review/libs.d/202612291500-bh-11926-review-findings.sh — one optional lib of bin/lead-review.sh (docs/notes/2026-10-19-BH-7455-lead-review-libs.md). Sourced at top level, never run.
# BH-11926: rf_record writes the findings of a finished review as one ledger
# row, which the merge record (bin/lib/merge-record.sh) reads for this head.
. "$H/bin/lib/review-findings.sh" 2>/dev/null || log "bin/lib/review-findings.sh missing; a review writes no findings row, and its BLOCK reads could-not-run in the merge record"
