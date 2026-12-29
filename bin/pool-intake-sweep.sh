#!/bin/bash
# bin/pool-intake-sweep.sh <project>... — BH-11924: the login probes and the
# alerts of the pool intake (bin/lib/pool-intake.sh). bin/fly-pool-tick.sh runs
# it once a tick, before the project ticks, with the pool's projects.
#
#   1. It collects the Claude accounts these projects may use (pi_allowed) and
#      probes each one whose cached word is older than POOL_INTAKE_PROBE_TTL_S:
#      one free GET each, in parallel, bounded by CRED_PROBE_TIMEOUT_S. Each
#      probe runs in a subshell that holds that one token and nothing else.
#   2. It writes state/quota/pool-intake/login-<name>: `<word> TAB <epoch>`. An
#      INCONCLUSIVE answer keeps the last word and its time.
#   3. Alerts, one per fault, whatever the number of projects and tickets:
#        pool-intake-login-<account>   opens on DEAD, resolves on ALIVE or when
#                                      no pool project uses the account
#        pool-intake-capacity-<set>    (`shared` or a pinned label) opens when
#                                      no account of the set can serve, one of
#                                      them is empty and a ticket waits;
#                                      resolves when one can serve
#      An alert is sent on a change only. state/quota/pool-intake/sync-* holds
#      the last state sent; it is written after the send, so a failed send is
#      tried again next tick.
#
# No token reaches a log, an alert, a file or an argument. rc 0 always.
# Tests: tests/pool-intake.bh-11924-test.sh.
set -uo pipefail
H="${HARNESS:-/root/harness}"
export HARNESS="$H"
[ $# -gt 0 ] || exit 0
BIN="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=bin/lib/env-path.sh
. "$BIN/lib/env-path.sh" 2>/dev/null || exit 0
# shellcheck source=bin/lib/lane-gate.sh
. "$BIN/lib/lane-gate.sh" 2>/dev/null || true
# shellcheck source=bin/lib/pool-account.sh
. "$BIN/lib/pool-account.sh" 2>/dev/null || exit 0
# shellcheck source=bin/lib/pool-intake.sh
. "$BIN/lib/pool-intake.sh" 2>/dev/null || exit 0
DIR=$(pi_dir); mkdir -p "$DIR" 2>/dev/null || exit 0
now=$(_pi_now)

# The lane rows of fly-pool are exported to that lane only, so this script asks
# for them itself, per project: `<switch> <ttl>`.
knobs() ( command -v lane_env_apply >/dev/null 2>&1 && lane_env_apply fly-pool "$1" >/dev/null 2>&1
          printf '%s %s' "${POOL_INTAKE_CHECK:-1}" "$(pi_ttl)" )

declare -A USERS=() WAIT=() OWNER=() SETWAIT=() SETP=()
_pi_load
TTL=$(pi_ttl)
for p in "$@"; do
  case "$p" in ''|*[!A-Za-z0-9._-]*) continue ;; esac
  read -r on TTL <<<"$(knobs "$p")"
  [ "$on" != 0 ] || continue
  pi_exempt "$p" && continue
  w=$(pi_waiting "$p"); s=$(pi_set "$p")
  SETWAIT["$s"]=$(( ${SETWAIT[$s]:-0} + w )); SETP["$s"]="$p"
  while IFS= read -r a; do
    [ -n "$a" ] || continue
    USERS["$a"]=1; OWNER["$a"]="$p"; WAIT["$a"]=$(( ${WAIT[$a]:-0} + w ))
  done < <(pi_allowed "$p")
done
export POOL_INTAKE_PROBE_TTL_S="$TTL"

# token <account> <project> — on stdout, for the probe's own subshell only.
token() {
  if [ "$1" = default ]; then
    sed -n 's/^[[:space:]]*\(export[[:space:]]\{1,\}\)\{0,1\}CLAUDE_CODE_OAUTH_TOKEN=//p' "$(harness_env_dir "$H")/global.env" 2>/dev/null | tail -1 | tr -d "\"'\r"
  elif [ "$(pi_set "$2")" = "$1" ]; then
    ( _lg_settings_refresh() { :; }; e=$(project_account_exports "$2" 2>/dev/null); e="${e#*=\'}"; printf '%s' "${e%\'}" )
  else _pa_token_read "$1"
  fi
}
probe() { # probe <account> <project> — one login probe, its word file
  local f t out old
  f=$(pi_file login "$1")
  t=$(token "$1" "$2"); [ -n "$t" ] || return 0   # no token on this box: unknown
  out=$( set +x; export CLAUDE_CODE_OAUTH_TOKEN="$t"; unset ANTHROPIC_API_KEY
         . "${CRED_PROBE_LIB:-$H/bin/lib/cred-probe.sh}" >/dev/null 2>&1 && cred_probe claude 2>/dev/null | head -1 )
  t=""
  case "$out" in
    ALIVE*|DEAD*) printf '%s\t%s\n' "$(printf '%s' "$out" | tr -cd 'A-Za-z0-9 ._-' | cut -c1-40)" "$(_pi_now)" > "$f.$$.$BASHPID" ;;
    *) old=$(head -1 "$f" 2>/dev/null); printf '%s\n' "${old:-UNKNOWN$'\t'$now}" > "$f.$$.$BASHPID" ;;
  esac
  mv -f "$f.$$.$BASHPID" "$f"
}
for a in "${!USERS[@]}"; do
  f=$(pi_file login "$a")
  age=$(( $(date +%s) - $(stat -c %Y "$f" 2>/dev/null || echo 0) ))
  [ "$age" -ge "$TTL" ] && { probe "$a" "${OWNER[$a]}" & }
done
wait

# sync <id> <open|closed> <text> — send on a change. No record of the id counts
# as open for a resolve (lane-alert.sh is silent on an id it never opened).
sync() {
  local m st=""; m=$(pi_file sync "$1")
  [ -r "$m" ] && IFS=$'\t' read -r st _ < "$m"
  [ "$st" = "$2" ] && return 0
  if [ "$2" = open ]; then "$H/bin/lane-alert.sh" --severity warn --id "$1" pool-intake "$3" >/dev/null 2>&1 || return 0
  else "$H/bin/lane-alert.sh" --resolve --id "$1" pool-intake "$3" >/dev/null 2>&1 || return 0
  fi
  printf '%s\t%s\n' "$2" "$1" > "$m.$$" && mv -f "$m.$$" "$m"
}

for a in "${!USERS[@]}"; do
  IFS=$'\t' read -r w _ < <(cat "$(pi_file login "$a")" 2>/dev/null) || w=""
  case "$w" in
    DEAD*)  sync "pool-intake-login-$a" open "Claude account $a: the login is refused ($w). ${WAIT[$a]} waiting ticket(s) may use it. Renew its token; this alert closes when the login works." ;;
    ALIVE*) sync "pool-intake-login-$a" closed "Claude account $a: the login works again." ;;
  esac
done
for s in "${!SETP[@]}"; do
  p="${SETP[$s]}"; ok=0; empty=0; why=""
  while IFS= read -r a; do
    [ -n "$a" ] || continue
    if pi_account_ok "$a" "$p"; then ok=1; break; fi
    [ "$PI_FAULT_KIND" = empty ] && empty=1
    why="$why${why:+; }$a: $PI_FAULT"
  done < <(pi_allowed "$p")
  if [ "$ok" = 1 ]; then sync "pool-intake-capacity-$s" closed "Claude capacity ($s): an account can serve again; the queued tickets start."
  elif [ "$empty" = 1 ] && [ "${SETWAIT[$s]}" -gt 0 ]; then
    sync "pool-intake-capacity-$s" open "No Claude account can serve ($s). $why. ${SETWAIT[$s]} waiting ticket(s) stay queued and start by themselves when an account has capacity."
  fi
done

# An open alert whose account or set no pool project uses now has no owner left.
# An accounts dir that cannot be read proves nothing.
if [ -r "$(harness_env_dir "$H")/accounts.d" ]; then
  for m in "$DIR"/sync-*; do
    [ -f "$m" ] || continue
    IFS=$'\t' read -r st id < "$m" || continue
    [ "$st" = open ] || continue
    case "$id" in
      pool-intake-login-*)    [ -n "${USERS[${id#pool-intake-login-}]:-}" ] || sync "$id" closed "Claude account ${id#pool-intake-login-}: no pool project uses it now." ;;
      pool-intake-capacity-*) [ -n "${SETP[${id#pool-intake-capacity-}]:-}" ] || sync "$id" closed "Claude capacity (${id#pool-intake-capacity-}): no pool project uses this set now." ;;
    esac
  done
fi
for m in "$DIR"/empty-*; do
  [ -f "$m" ] || continue
  IFS=$'\t' read -r u _ < "$m" || true
  [ "$(_pi_int "${u:-}" 0)" -gt "$now" ] || rm -f "$m"
done
exit 0
