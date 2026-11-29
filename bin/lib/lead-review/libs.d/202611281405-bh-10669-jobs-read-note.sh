#!/bin/bash
# shellcheck shell=bash
# bin/lib/lead-review/libs.d/202611281405-bh-10669-jobs-read-note.sh — one optional lib of bin/lead-review.sh (docs/notes/2026-10-19-BH-7455-lead-review-libs.md). Sourced at top level, never run.
# The jobs-read alert (BH-10669): a failed review_cap read raises one alert an
# hour per box. Optional: without it the read reads as "not capped", as before.
. "$H/bin/lib/jobs/read-note.sh" 2>/dev/null || true
