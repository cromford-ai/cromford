# shellcheck shell=bash
# bin/lib/human-gate-release.d/conductor.sh — the merge conductor's human-gate
# release (BH-9581). hg_release conductor <owner/repo> <PR-n> <answer> calls
# hgr_conductor. The gates come from mc_human_gate_ask (bin/lib/mc/settle.sh):
# BLOCKED_HUMAN provenance | tightened | migration-gated |
# verdict-contradiction | hotfix-migration-hold, and NEEDS_HUMAN_VERDICT (nhv).
#
# NO ANSWER FORCES A CONDUCTOR PARK OPEN (BH-9581 review). The conductor
# re-derives each of these parks every tick from its cause (the migration is
# not applied, two verdicts disagree, the head has foreign commits, a rule got
# stricter, no human verdict). The conductor-release label is NOT the release
# of these parks: mc_handoff_human_release reads it only on a hand-off park
# (mc_handoff_owns), and a label left on the PR would release a later,
# unrelated hand-off park on that PR. So this seam writes no label, no verdict
# and no state, and makes no GitHub call.
# THE CONDUCTOR'S OWN RE-CHECK IS THE RELEASE PATH. A person's answer starts
# ONE keyed conductor run for that PR now (kw_conductor, bin/lib/keyed-wake.sh:
# MC_ONLY_PR=<owner/repo>#<n> bin/merge-conductor.sh, every gate on). If the
# cause is gone (the person applied the migration, a verdict stands, a new
# head), that run moves the PR out of the park and mc_human_gate_ask closes the
# gate. If the cause stands, the PR stays parked and the answer stays a note.
#
# hgr_conductor <owner/repo> <PR-n> <answer>
#   The guard first (hg_release_allowed): the default "keep the PR parked" or
#   `hold` is a no-op, rc 0; a refusal is rc 4. rc 2 on a bad repo/key. Only a
#   person's answer (HG_ANSWERED_BY console or reply) starts a re-check: any
#   other source is rc 4, so an irreversible reason never moves on a default.
#   rc 0: the keyed run launched. rc 6 + one stderr line: it did not launch
#   (MC_KEYED_WAKE=0, deduped inside MC_KEYED_WAKE_MIN_S, no conductor on this
#   box); the next cron tick re-checks. One line goes to
#   logs/merge-conductor.log either way (released=recheck | released=no).
hgr_conductor() {
  local slug="${1:-}" key="${2:-}" ans="${3:-}" n rc root="${HARNESS:-${H:-}}" res=no
  hg_release_allowed conductor "keep the PR parked" "$ans"; rc=$?
  [ "$rc" = 1 ] && return 0
  [ "$rc" = 0 ] || return "$rc"
  n="${key#PR-}"
  [[ "$slug" =~ ^[A-Za-z0-9._-]+/[A-Za-z0-9._-]+$ ]] && [[ "$key" = PR-* ]] && [[ "$n" =~ ^[0-9]+$ ]] \
    || { echo "hgr_conductor: refused repo '$slug' key '$key' (want owner/repo PR-<n>)" >&2; return 2; }
  case "${HG_ANSWERED_BY:-}" in
    console|reply) ;;
    *) echo "hgr_conductor: $slug#$n: refused: only a person's answer starts a re-check (HG_ANSWERED_BY='${HG_ANSWERED_BY:-}')" >&2; return 4 ;;
  esac
  if ! command -v kw_conductor >/dev/null 2>&1 && [ -n "$root" ]; then
    # shellcheck source=bin/lib/keyed-wake.sh
    . "$root/bin/lib/keyed-wake.sh" 2>/dev/null
  fi
  command -v kw_conductor >/dev/null 2>&1 \
    && MC_H="${MC_H:-$root}" kw_conductor "$slug" "$n" "human-gate answer g-${HG_GATE_ID:-0} (${HG_REASON:-conductor})" && res=recheck
  [ -n "$root" ] && [ -d "$root/logs" ] && printf '%s human-gate answer %s#%s reason=%s by=%s released=%s answer=%s\n' \
    "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$slug" "$n" "${HG_REASON:-}" "${HG_ANSWERED_BY:-}" "$res" "$(_hg_one "$ans" | cut -c1-200)" \
    >> "$root/logs/merge-conductor.log"
  [ "$res" = recheck ] && return 0
  echo "hgr_conductor: $slug#$n: no re-check launched now (keyed wake off, deduped, or no conductor here); the next conductor tick re-checks the ${HG_REASON:-conductor} park, and the answer stays on the gate" >&2
  return 6
}
