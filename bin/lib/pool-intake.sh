#!/bin/bash
# bin/lib/pool-intake.sh — BH-11924: does the pool take a ticket in now?
#
# Sourced, never executed, after bin/lib/pool-account.sh. No side effect at
# source time. The root is $HARNESS, then $H; with no root every answer is
# "open". No function here makes a network call: the login probes are
# bin/pool-intake-sweep.sh's, and this file reads what it wrote.
#
# THE RULE. A project starts a ticket only while one Claude account that it may
# use can serve. An account cannot serve when its login probe answered DEAD, it
# is cooling, it has an empty mark, or its meter is capped. An unknown (a stale
# or unreadable meter, an INCONCLUSIVE probe, no file) is never a fault.
#
#   pi_verdict <project>             rc 0 open, 1 closed (one answer per process,
#                                    PI_WHY says why, PI_UNKNOWN=1 when it is open
#                                    only because of unknowns, PI_DEFAULT_EMPTY=1
#                                    when `default` cannot serve)
#   pi_account_ok <account> <project>  rc 0 the project may use it and it can
#                                    serve. The ONE filter: intake, lease, reap
#   pi_own_ok <account> <project>    the same for a running machine's account
#   pi_slot_held <key>               rc 0 a ticket or FXR- row that would get the
#                                    `default` token: `default` cannot serve and
#                                    every good account of $P is at its lease cap
#   pi_slot_take                     one free lease is spent in this process
#   pi_default_refused <key> <project> <reason>  rc 0 the lease answered `default`
#                                    for a row that must not start on it
#   pi_row_held <key>                rc 0 a ticket or FXR- row while $P is closed
#   pi_mark_empty <account> <reset-epoch|""> <project>   the reap's record for
#                                    `default` and a pinned label, which
#                                    pool_account_cooldown cannot record
#   pi_allowed <project>             the accounts the project may use, one a line
#   pi_set <project>                 `shared`, or the pinned label
#   pi_exempt <project>              rc 0 the project does not spend a Claude login
#   pi_waiting <project>             the count of held rows
#
# Files, box-local, in state/quota/pool-intake/ (losing one means "unknown"):
#   login-<name>  `<word> TAB <epoch>`   written by the sweep
#   empty-<name>  `<until> TAB <written>` written here
#
# Switch: POOL_INTAKE_CHECK (row lane.fly-pool[.<project>].pool_intake_check,
# fallback 1). Clock seam: POOL_INTAKE_NOW. Tests: tests/pool-intake.bh-11924-test.sh.

_pi_h()   { printf '%s' "${HARNESS:-${H:-}}"; }
_pi_now() { case "${POOL_INTAKE_NOW:-}" in ''|*[!0-9]*) date +%s ;; *) printf '%s' "$POOL_INTAKE_NOW" ;; esac; }
_pi_int() { case "${1:-}" in ''|*[!0-9]*) printf '%s' "$2" ;; *) printf '%s' "$((10#$1))" ;; esac; }
_pi_on()  { [ -n "$(_pi_h)" ] && [ "${POOL_INTAKE_CHECK:-1}" != 0 ] && command -v account_reading_class >/dev/null 2>&1; }
pi_dir()  { local h; h=$(_pi_h); [ -n "$h" ] && printf '%s/state/quota/pool-intake' "$h"; }
# A label can hold `:` and `@`; the file name keeps one name per account.
pi_file() { printf '%s/%s-%s' "$(pi_dir)" "$1" "$(printf '%s' "$2" | tr ':@' '=%')"; }
# Seconds between two probes of one account: row lane.fly-pool.pool_intake_probe_ttl_s, fallback 300.
pi_ttl()  { _pi_int "${POOL_INTAKE_PROBE_TTL_S:-}" 300; }

# _pi_load — the pins (PI_PIN[project]=label) and the registry, once per
# process, and _PI_PINNED: every name of every pinned account. The pins come from the settings cache as it is on disk; with no
# cache, from ACCOUNT_OWN_PROJECTS, as in bin/lib/project-account.sh.
declare -gA PI_PIN=() PI_MEMO=() PI_MEMO_WHY=() PI_MEMO_UNK=() PI_MEMO_DEF=()
PI_LOADED=0; _PI_PINNED=""; PI_DEFAULT_EMPTY=0; PI_WHY=""; PI_UNKNOWN=0; PI_FAULT=""; PI_FAULT_KIND=""; PI_KNOWN=0
_pi_load() {
  [ "$PI_LOADED" = 1 ] && return 0
  local lib k v pair d; PI_LOADED=1; PI_PIN=()
  d="$(dirname "${BASH_SOURCE[0]}")"
  lib="$d/project-account.sh"
  command -v account_label_aliases >/dev/null 2>&1 || { [ -r "$lib" ] && . "$lib" >/dev/null 2>&1; }
  if command -v _lg_sc_load >/dev/null 2>&1 && _lg_sc_load && [ -r "${_LG_SC_FILE:-}" ]; then
    while IFS=$'\t' read -r k v; do
      [ -n "$k" ] && [ -n "$v" ] && [ "$v" != shared ] && _pacct_label_ok "$v" && PI_PIN["$k"]="$v"
    done < <(jq -r '(.values // {}) | to_entries[] | select(.key | startswith("account.")) | [(.key | ltrimstr("account.")), (.value | tostring)] | @tsv' "$_LG_SC_FILE" 2>/dev/null)
  else
    local IFS=','
    for pair in ${ACCOUNT_OWN_PROJECTS:-}; do
      pair="${pair// /}"; k="${pair%%=*}"; v="${pair#*=}"
      [ -n "$k" ] && [ "$v" != "$pair" ] && [ "$v" != shared ] && _pacct_label_ok "$v" && PI_PIN["$k"]="$v"
    done
  fi
  accounts_load
  _PI_PINNED=$(for k in "${!PI_PIN[@]}"; do _pi_label_names "${PI_PIN[$k]}"; done)
  return 0
}

# _pi_label_names <label> — every name of that one account: the label, its
# aliases, and a registry account whose name or ACCOUNT_LABEL is one of them.
_pi_label_names() {
  local names a
  names=$(printf '%s\n' "$1"; account_label_aliases "$1" 2>/dev/null)
  printf '%s\n' "$names"
  for a in "${ACCOUNT_NAMES[@]+"${ACCOUNT_NAMES[@]}"}"; do
    grep -qxF -e "$a" -e "${ACCT_LABEL[$a]:-$a}" <<<"$names" && printf '%s\n' "$a"
  done
}
pi_set() { _pi_load; printf '%s' "${PI_PIN[${1:-}]:-shared}"; }

pi_allowed() {
  local a
  _pi_load
  if [ -n "${PI_PIN[${1:-}]:-}" ]; then printf '%s\n' "${PI_PIN[$1]}"; return 0; fi
  if pool_account_armed >/dev/null 2>&1; then
    for a in "${ACCOUNT_NAMES[@]+"${ACCOUNT_NAMES[@]}"}"; do
      [ "${ACCT_VENDOR[$a]:-}" = claude ] && [ "${ACCT_ENABLED[$a]:-1}" = 1 ] && [ -r "$(_pa_token_file "$a")" ] || continue
      grep -qxF -- "$a" <<<"$_PI_PINNED" || printf '%s\n' "$a"
    done
  fi
  printf 'default\n'
}

# pi_login_word <name> — the last probe's word, or nothing when it is older
# than 3 probe intervals: a word nobody refreshes is unknown.
pi_login_word() {
  local w="" t="" f
  f=$(pi_file login "$1"); [ -r "$f" ] || return 0
  IFS=$'\t' read -r w t < "$f" || true
  [ $(( $(_pi_now) - $(_pi_int "$t" 0) )) -le $(( 3 * $(pi_ttl) )) ] && printf '%s' "$w"
  return 0
}

# _pi_marked <name> — an empty mark that still counts: before its end, and no
# metered reading is newer than the mark.
_pi_marked() {
  local f until="" at="" cls polled
  f=$(pi_file empty "$1"); [ -r "$f" ] || return 1
  IFS=$'\t' read -r until at < "$f" || true
  [ "$(_pi_now)" -lt "$(_pi_int "$until" 0)" ] || return 1
  IFS='|' read -r cls _ _ <<<"$(account_reading_class "$1" "")"
  [ "$cls" = metered ] || return 0
  IFS='|' read -r _ polled _ <<<"$(account_quota_read "$1" "")"
  [ "$(_acct_epoch "$polled")" -le "$(_pi_int "$at" 0)" ]
}

# _pi_fault <name>... — rc 0 when the one account behind these names cannot
# serve. Sets PI_FAULT, PI_FAULT_KIND (dead|empty) and PI_KNOWN (1: a meter says
# that it has room).
_pi_fault() {
  local n w cls
  PI_FAULT=""; PI_FAULT_KIND=""; PI_KNOWN=0
  for n in "$@"; do
    w=$(pi_login_word "$n")
    case "$w" in DEAD*) PI_FAULT="login refused ($w)"; PI_FAULT_KIND=dead; return 0 ;; esac
  done
  for n in "$@"; do
    if [ "$n" != default ] && account_cooling claude "$n"; then PI_FAULT="no capacity (cooling)"
    elif _pi_marked "$n"; then PI_FAULT="no capacity (ran out)"
    else
      IFS='|' read -r cls _ _ <<<"$(account_reading_class "$n" "")"
      case "$cls" in capped) PI_FAULT="no capacity (meter capped)" ;; metered) PI_KNOWN=1 ;; esac
    fi
    [ -z "$PI_FAULT" ] || { PI_FAULT_KIND=empty; return 0; }
  done
  return 1
}
pi_account_ok() {
  local a="${1:-}" p="${2:-}"
  local -a names=()
  _pi_on || return 0
  _pi_load
  if [ -n "${PI_PIN[$p]:-}" ]; then
    mapfile -t names < <(_pi_label_names "${PI_PIN[$p]}")
    grep -qxF -- "$a" <<<"$(printf '%s\n' "${names[@]}")" || { PI_FAULT="not an account of $p"; return 1; }
  else
    [ "$a" = default ] || ! grep -qxF -- "$a" <<<"$_PI_PINNED" || { PI_FAULT="pinned to another project"; return 1; }
    names=("$a")
  fi
  ! _pi_fault "${names[@]}"
}

# pi_exempt <project> — an API-key project, or one whose first build.execute
# rung is not claude. Cached answers only; no answer is not exempt.
pi_exempt() {
  local p="${1:-}" d r
  d="$(dirname "${BASH_SOURCE[0]}")"
  r=$( . "$d/claude-auth.sh" >/dev/null 2>&1 || exit 0; _lg_settings_refresh() { :; }; claude_auth_mode "$p" 2>/dev/null )
  [ "$r" = api-key ] && return 0
  r=$( . "$d/model-route.sh" >/dev/null 2>&1 || exit 0; _MR_CACHE_ONLY=1 _MR_QUIET=1 model_runner_for build.execute "$p" 2>/dev/null )
  [ -n "$r" ] && [ "$r" != claude ]
}

pi_verdict() {
  local p="${1:-}" a ok=1 unk=1 why=""
  PI_WHY=""; PI_UNKNOWN=0; PI_DEFAULT_EMPTY=0
  [ -n "$p" ] && _pi_on || return 0
  if [ -z "${PI_MEMO[$p]:-}" ]; then
    PI_MEMO["$p"]=0; PI_MEMO_WHY["$p"]=""; PI_MEMO_UNK["$p"]=0; PI_MEMO_DEF["$p"]=0
    if ! pi_exempt "$p"; then
      while IFS= read -r a; do
        [ -n "$a" ] || continue
        if pi_account_ok "$a" "$p"; then ok=0; [ "$PI_KNOWN" = 1 ] && unk=0
        else why="$why${why:+; }$a: $PI_FAULT"; [ "$a" = default ] && PI_MEMO_DEF["$p"]=1
        fi
      done < <(pi_allowed "$p")
      PI_MEMO["$p"]=$ok; PI_MEMO_WHY["$p"]="$why"
      [ "$ok" = 0 ] && PI_MEMO_UNK["$p"]=$unk
    fi
  fi
  PI_WHY="${PI_MEMO_WHY[$p]}"; PI_UNKNOWN="${PI_MEMO_UNK[$p]}"; PI_DEFAULT_EMPTY="${PI_MEMO_DEF[$p]}"
  return "${PI_MEMO[$p]}"
}

pi_own_ok() {
  local a="${1:-default}" p="${2:-${P:-}}"
  case "$a" in apikey:*) return 0 ;; esac
  _pi_on || return 0
  pi_exempt "$p" && return 0
  # A pinned project's machine is recorded as `default`: its token is the pin's.
  _pi_load; [ "$a" = default ] && a="${PI_PIN[$p]:-default}"
  pi_account_ok "$a" "$p"
}

# Rebase, re-review, lead review, console preview and onboard gate rows keep
# their own routes; only a build waits for a Claude account.
_pi_lane_row() { case "${1:-}" in RB-*|RR-*|LR-*|CP-*|OG-*) return 0 ;; esac; return 1; }
pi_row_held() { ! _pi_lane_row "${1:-}" && ! pi_verdict "${P:-}"; }

# _pi_slots — PI_SLOTS: the free leases of the good accounts of $P, read once per
# process, or -1 for no limit (`default` can serve, or there is no lease cap).
# One lease-count request, only when `default` cannot serve. The spawns of one
# tick run in the background, so the loop counts its own launches (pi_slot_take).
PI_SLOTS=""
_pi_slots() {
  local cap a n
  [ -z "$PI_SLOTS" ] || return 0
  PI_SLOTS=-1
  pi_verdict "${P:-}" || return 0
  [ "$PI_DEFAULT_EMPTY" = 1 ] || return 0
  cap=$(pool_account_max_leases); [ "$cap" -gt 0 ] || return 0
  _pa_db_counts_load || true
  PI_SLOTS=0
  while IFS= read -r a; do
    [ "$a" != default ] && pi_account_ok "$a" "$P" || continue
    n=$(pool_account_leases "$a")
    [ "$n" -ge "$cap" ] || PI_SLOTS=$((PI_SLOTS + cap - n))
  done < <(pi_allowed "$P")
}
pi_slot_held() { ! _pi_lane_row "${1:-}" && _pi_slots && [ "$PI_SLOTS" = 0 ]; }
pi_slot_take() { _pi_slots; [ "$PI_SLOTS" -le 0 ] || PI_SLOTS=$((PI_SLOTS - 1)); }

# The last check before a machine: another project or box can take the slot that
# the loop counted. The four reasons below ship no `default` token.
pi_default_refused() {
  case "${3:-}" in own_account|own_account_unavailable|claude_auth_invalid|apikey_swap_failed) return 1 ;; esac
  ! _pi_lane_row "${1:-}" && ! pi_own_ok default "${2:-}"
}

pi_waiting() {
  local f k n=0
  for f in "$(_pi_h)/state/build-queue/${1:-}"/*.json; do
    [ -f "$f" ] || continue
    k="${f##*/}"; case "$k" in *.failed.json) continue ;; esac
    _pi_lane_row "$k" || n=$((n + 1))
  done
  printf '%s' "$n"
}

pi_mark_empty() {
  local a="${1:-default}" reset="${2:-}" p="${3:-${P:-}}" now win max f old=""
  _pi_on || return 0
  _pi_load
  case "$a" in
    apikey:*) return 0 ;;
    default)  a="${PI_PIN[$p]:-default}" ;;
    *:*)      _pacct_label_ok "$a" || return 0 ;;
    *)        return 0 ;;   # a registry account: pool_account_cooldown records it
  esac
  now=$(_pi_now)
  win=$(_pi_int "${ACCOUNT_COOLDOWN_SECS:-}" 21600)   # bin/account-pick.sh's own window
  max=$(_pi_int "${ACCOUNT_RESET_MAX_S:-}" 691200)    # and pool_account_cooldown's bound
  reset=$(_pi_int "$reset" 0)
  { [ "$reset" -gt "$now" ] && [ $((reset - now)) -le "$max" ]; } || reset=$((now + win))
  f=$(pi_file empty "$a")
  [ -r "$f" ] && IFS=$'\t' read -r old _ < "$f"
  old=$(_pi_int "$old" 0); [ "$old" -gt "$reset" ] && reset=$old
  mkdir -p "$(pi_dir)" 2>/dev/null && printf '%s\t%s\n' "$reset" "$now" > "$f.$$" 2>/dev/null && mv -f "$f.$$" "$f" 2>/dev/null \
    || { rm -f "$f.$$" 2>/dev/null; return 1; }
  PI_MEMO=()   # the verdict of this process is older than the mark
  return 0
}
