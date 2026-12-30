#!/bin/bash
# shellcheck shell=bash
# bin/lib/lead-review/libs.d/202612280015-bh-11928-review-specialists.sh — one optional lib of bin/lead-review.sh (docs/notes/2026-10-19-BH-7455-lead-review-libs.md). Sourced at top level, never run.
# BH-11928: the specialist lenses of a head (rs_plan, rs_only, rs_settle). No lens runs without it.
. "$H/bin/lib/review-specialists.sh" 2>/dev/null || log "bin/lib/review-specialists.sh missing; no specialist lens this tick"
