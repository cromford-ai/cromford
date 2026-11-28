# shellcheck shell=bash
# bin/lib/human-gate-release.d/tackler.sh — the Tackler's human-gate release
# (BH-9581). hg_release tackler <project> <KEY> <answer> calls hgr_tackler.
# The gate comes from _ub_ask (bin/lib/unblock/act.sh): a plan_blocked card.
#
# hgr_tackler <project> <KEY> <answer>
#   The guard first (hg_release_allowed): the default "hold: keep it parked",
#   `hold` or `2` is a no-op, rc 0; a refusal is rc 4. `1` or an answer that
#   starts "plan again" runs bin/unblock-reply.sh gate-answer <project> <KEY>
#   1 <HG_ANSWERER>: the same decision record as a `Tackler <id> 1` reply.
#   HG_ANSWERER is the email of the person who answered (the decision ledger
#   takes a person's email only): the console owner's email, or
#   <login>@users.noreply.github.com for a ticket reply. No HG_ANSWERER: rc 1.
#   Any other answer is rc 2 (the card has two options only).
hgr_tackler() {
  local p="${1:-}" key="${2:-}" ans="${3:-}" a rc root="${HARNESS:-${H:-}}"
  a=$(_hg_one "$ans" | tr '[:upper:]' '[:lower:]')
  [ "$a" = 2 ] && return 0
  hg_release_allowed tackler "hold: keep it parked" "$ans"; rc=$?
  [ "$rc" = 1 ] && return 0
  [ "$rc" = 0 ] || return "$rc"
  case "$a" in 1|"plan again"*) ;; hold*) return 0 ;;
    *) echo "hgr_tackler: answer '$a' is not 1 / plan again / hold" >&2; return 2 ;; esac
  [ -n "$root" ] && [ -x "$root/bin/unblock-reply.sh" ] || { echo "hgr_tackler: no bin/unblock-reply.sh (no HARNESS root)" >&2; return 1; }
  [ -n "${HG_ANSWERER:-}" ] || { echo "hgr_tackler: no HG_ANSWERER (the email of the person who answered)" >&2; return 1; }
  "$root/bin/unblock-reply.sh" gate-answer "$p" "$key" 1 "$HG_ANSWERER"
}
