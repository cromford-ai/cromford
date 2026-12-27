# shellcheck shell=bash
# bin/merge-conductor.d/bh-11869-ironlaw-dirty-hold.sh — a DIRTY PR that is held
# for an iron-law hit is not rebased (BH-11869).
#
# mc_classify answers NEEDS_REBASE for a DIRTY PR before it reads any hold, and
# the diff scan does not run on a DIRTY head. So #11855, held for an iron-law
# hit, got a rebase every 30 minutes for four days and never reached the
# resolver. The hold the scan published for this exact head (mc_merge_verdict_put,
# ledger kind mc-merge-verdict) is still true: a rebase does not remove a hit.
# Parked with the reason `iron-law (...)`, the row is the resolver's to rule on.
#
# Knob: MC_IRONLAW_DIRTY_HOLD (row lane.merge-conductor.mc_ironlaw_dirty_hold,
# fallback 1; 0 = off). Sourced by the conductor's fragment block; functions
# only, no exit.

# mc_ild_hold — one call in pr_worker, after the classify. Reads KEY HEAD URL
#   STATE; may set STATE and WHY. Always rc 0. Anything but a read, unaccepted
#   iron-law hold on this head leaves NEEDS_REBASE as it is.
mc_ild_hold() {
  local row rc=0 detail rest
  [ "${STATE:-}" = NEEDS_REBASE ] || return 0
  # MC_IRONLAW_DIRTY_HOLD: catalog/lanes.d/merge-conductor.knobs.d/MC_IRONLAW_DIRTY_HOLD.json (fallback 1)
  [ "${MC_IRONLAW_DIRTY_HOLD:-1}" != 0 ] || return 0
  [ -n "${HEAD:-}" ] && command -v job_ledger_row >/dev/null 2>&1 && command -v ila_gate >/dev/null 2>&1 || return 0
  row=$(job_ledger_row mc-merge-verdict "$KEY" 2>/dev/null) || rc=$?
  case "$rc" in
    0) ;;
    2) return 0 ;;
    *) mc_log "$KEY iron-law dirty hold: the ledger did not answer (rc $rc) on ${HEAD:0:8} — rebased as before (BH-11869)"; return 0 ;;
  esac
  [ "$(jq -r '.status // ""' <<<"$row" 2>/dev/null)" = hold ] || return 0
  detail=$(jq -r '.detail // ""' <<<"$row" 2>/dev/null | tr '\t\n' '  ')
  [ "${detail%% *}" = "$HEAD" ] || return 0
  rest="${detail#* }"; rest="${rest% }"
  [[ "$rest" =~ ^iron-law:\ [0-9]+\ hit\(s\) ]] || return 0
  # An accept that cannot be read is not an accept (rc 2): held, asked again next tick.
  ila_gate "$URL" "$HEAD" >/dev/null 2>&1 && return 0
  STATE=BLOCKED_HUMAN
  WHY="iron-law (${rest#iron-law: })"
  return 0
}
