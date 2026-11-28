#!/bin/bash
# shellcheck shell=bash
# tests/fixtures/dequeue-watch/requeue-solo.bh-9557.sh — the dequeue-watch seam
# of tests/mc/dequeue-requeue.bh-9557-test.sh. It sources fixture.sh from its
# own directory, so every fixture.sh route and switch stays, and it replaces
# the two conductor writes the solo requeue reaches:
#   mc_label_add         logs `FN mc_label_add <args>`; LABEL_FAIL=1 = rc 1
#   mc_requeue_mergify   logs `FN mc_requeue_mergify <args> QR_KEEP_SOLO=<v>`
# Every call still logs one line to $DQW_FIX_DIR/requests.log, in call order.

# shellcheck source=tests/fixtures/dequeue-watch/fixture.sh
. "${BASH_SOURCE[0]%/*}/fixture.sh"

mc_label_add() {
  _fx_log "FN mc_label_add $*"
  [ "${LABEL_FAIL:-0}" = 1 ] && return 1
  return 0
}
mc_requeue_mergify() { _fx_log "FN mc_requeue_mergify $* QR_KEEP_SOLO=${QR_KEEP_SOLO:-}"; return 0; }
