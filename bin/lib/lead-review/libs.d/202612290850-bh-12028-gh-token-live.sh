#!/bin/bash
# shellcheck shell=bash
# bin/lib/lead-review/libs.d/202612290850-bh-12028-gh-token-live.sh — one optional lib of bin/lead-review.sh (docs/notes/2026-10-19-BH-7455-lead-review-libs.md). Sourced at top level, never run.
# BH-12028: a review on a pool machine can be longer than the GitHub token it
# started with (an App token lives 60 minutes and can be 40 old at the start).
# bin/fly-pool.sh puts a new one in the machine's gh-token file.
. "$H/bin/lib/gh-token-live.sh" 2>/dev/null || log "bin/lib/gh-token-live.sh missing; a review keeps the GitHub token of its start"

# lr_gh_token — GH_TOKEN from the renewed file, asked before each late GitHub
#   read. No repo argument on purpose: with no file (a watcher box, a
#   participant) nothing changes and nothing is minted. Always rc 0.
lr_gh_token() { ! declare -F gh_token_live >/dev/null 2>&1 || gh_token_live || true; }
