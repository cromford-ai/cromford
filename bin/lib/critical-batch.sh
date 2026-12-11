#!/bin/bash
# alert-writer: by-design — the critical DM's batch: its only ALERTS.log lines say that a DM was NOT delivered (curl failed, no token or chat), and the line they are about was already written by bin/lane-alert.sh
# bin/lib/critical-batch.sh — the critical DM batch while the monitor is off
# (BH-9448). Sourced, never run. Callers: bin/lane-alert.sh --critical and
# bin/alert-critical-flush.sh (the alert-critical-flush cron lane).
#
# With the monitor off, every `lane-alert.sh --critical` used to be its own
# Telegram DM. Now the DM goes to a spool and leaves once the OLDEST line is
# alert.critical_batch_s old: one line is today's text, two or more are ONE
# message that starts "N items need you". docs/ALERTS-STATE-MACHINE.md.
#
#   cb_route <id> <lane> <body>   rc 0 = spooled (and flushed when due);
#                                 rc 1 = send it inline, as before (window 0,
#                                 an immediate class, or the spool failed)
#   cb_flush [--force]            send what is due; rc 0 always
#   cb_resolve_dest               sets CB_TOK and CB_CHAT the way lane-alert.sh
#                                 resolves them; rc 1 when either is missing
#
# Spool: state/critical-spool/
#   pending/<id>.json   {id,lane,body,at}, written tmp+mv; one file per id
#   inflight/<id>.json  moved here by the flush before the send
#   sent/<id>@<at>      empty marker, written after the send; a line with a
#                       marker is never sent again. Pruned after 2 windows.
# Order in the flush: requeue inflight lines with no marker (a killed tick),
# move every pending line to inflight, send, write markers, delete inflight.
# A kill between the send and the markers can repeat one message; nothing is
# ever lost. A failed curl is one ALERTS.log line and the markers ARE written:
# the ALERTS.log line and the beat already exist, and a retry every minute is
# a storm.
#
# Knobs (settings rows, then env, then the fallback named here):
#   alert.critical_batch_s     ALERT_CRITICAL_BATCH_S     300 (0 = inline)
#   alert.critical_immediate   ALERT_CRITICAL_IMMEDIATE   JSON array of globs
#   alert.telegram_max_chars   ALERT_TELEGRAM_MAX_CHARS   3800
#   alert.telegram_timeout_s   ALERT_TELEGRAM_TIMEOUT_S   20
# CB_NOW pins the clock (tests). The root is ${HARNESS:-${H:-}}; with no root
# every function returns 1.

_cb_root() { local r="${HARNESS:-${H:-}}"; [ -n "$r" ] || return 1; printf '%s' "$r"; }
_cb_libdir() { cd "$(dirname "${BASH_SOURCE[0]}")" 2>/dev/null && pwd; }
cb_now() { printf '%s' "${CB_NOW:-$(date -u +%s)}"; }
cb_dir() { local r; r=$(_cb_root) || return 1; printf '%s/state/critical-spool' "$r"; }
_cb_stamp() { date -u '+%F %TZ'; }
_cb_alert() { local r; r=$(_cb_root) || return 0; mkdir -p "$r/logs" 2>/dev/null; echo "$(_cb_stamp) $*" >> "$r/logs/ALERTS.log"; }

# _cb_client — rc 0 when setting_get exists; sources $root/bin/jobs-client.sh
# when it does not, and restores nounset and pipefail, which the client turns
# on (the bin/lib/alert-line-remote.sh _alr_client pattern).
_cb_client() {
  local root pf nu=0
  command -v setting_get >/dev/null 2>&1 && return 0
  root=$(_cb_root) || return 1
  [ -r "$root/bin/jobs-client.sh" ] || return 1
  case $- in *u*) nu=1 ;; esac
  pf=$(set -o 2>/dev/null | awk '$1=="pipefail"{print $2}')
  # shellcheck source=bin/jobs-client.sh
  . "$root/bin/jobs-client.sh" >/dev/null 2>&1 || true
  [ "$pf" = off ] && set +o pipefail
  [ "$nu" = 0 ] && set +u
  command -v setting_get >/dev/null 2>&1
}

# cb_knob <row> <env-name> <fallback> — the settings row, else the env value,
# else the fallback. Prints the value; the caller validates it.
cb_knob() {
  local v=""
  if _cb_client; then v=$(setting_get "$1" 2>/dev/null) || v=""; fi
  [ -n "$v" ] || v="${!2:-}"
  [ -n "$v" ] || v="$3"
  printf '%s' "$v"
}
# _cb_int <row> <env> <fallback> <min> — a whole number >= min, else the fallback.
_cb_int() {
  local v; v=$(cb_knob "$1" "$2" "$3" | tr -d '[:space:]')
  case "$v" in ''|*[!0-9]*) v="$3" ;; esac
  [ "$v" -ge "$4" ] 2>/dev/null || v="$3"
  printf '%s' "$v"
}
# Code fallback for the settings row alert.critical_batch_s.
cb_window_s()  { _cb_int alert.critical_batch_s ALERT_CRITICAL_BATCH_S 300 0; }
# Code fallback for the settings row alert.telegram_max_chars (Telegram refuses over 4096).
cb_max_chars() { local v; v=$(_cb_int alert.telegram_max_chars ALERT_TELEGRAM_MAX_CHARS 3800 100); [ "$v" -le 4096 ] || v=3800; printf '%s' "$v"; }
# Code fallback for the settings row alert.telegram_timeout_s.
cb_timeout_s() { _cb_int alert.telegram_timeout_s ALERT_TELEGRAM_TIMEOUT_S 20 1; }
# Code fallback for the settings row alert.critical_immediate.
CB_IMMEDIATE_FALLBACK='["hub-lease/*","pipeline-health/hubsyncstall*","main-red/*","*spend*","*secret*","*leak*"]'

# cb_immediate <lane> <id> — rc 0 when <lane>/<id> matches a glob of
# alert.critical_immediate: that DM never waits for the batch.
cb_immediate() {
  local subj="$1/$2" v globs g
  v=$(cb_knob alert.critical_immediate ALERT_CRITICAL_IMMEDIATE "$CB_IMMEDIATE_FALLBACK")
  globs=$(jq -r 'if type == "array" then .[] | strings else error end' <<<"$v" 2>/dev/null) \
    || globs=$(jq -r '.[]' <<<"$CB_IMMEDIATE_FALLBACK")
  while IFS= read -r g; do
    [ -n "$g" ] || continue
    # shellcheck disable=SC2254 # $g is a glob on purpose
    case "$subj" in $g) return 0 ;; esac
  done <<<"$globs"
  return 1
}

_cb_safe() { printf '%s' "${1//[^A-Za-z0-9._-]/_}"; }

# cb_spool <id> <lane> <body> — one pending file per id. An id that is already
# pending keeps its first line (and its place in the window).
cb_spool() {
  local d id f tmp
  d=$(cb_dir) || return 1
  id=$(_cb_safe "$1"); [ -n "$id" ] || return 1
  mkdir -p "$d/pending" 2>/dev/null || return 1
  f="$d/pending/$id.json"
  [ -e "$f" ] && return 0
  tmp=$(mktemp "$d/pending/.spool.XXXXXX" 2>/dev/null) || return 1
  if jq -nc --arg id "$id" --arg l "$2" --arg b "$3" --argjson at "$(cb_now)" \
       '{id:$id,lane:$l,body:$b,at:$at}' > "$tmp" 2>/dev/null && mv -f "$tmp" "$f"; then
    return 0
  fi
  rm -f "$tmp"; return 1
}

# cb_resolve_dest — CB_TOK from env/global.env TELEGRAM_BOT_TOKEN, CB_CHAT from
# LANE_ALERT_DM_CHAT through lib_env_apply lane-alert (in a subshell: it can
# exit 75), exactly as bin/lane-alert.sh does. rc 1 when either is empty.
cb_resolve_dest() {
  local root envd lib
  root=$(_cb_root) || return 1
  lib=$(_cb_libdir)
  if [ -z "${CB_TOK:-}" ]; then
    if [ -r "$lib/env-path.sh" ] && . "$lib/env-path.sh" 2>/dev/null && command -v harness_env_dir >/dev/null 2>&1; then
      envd=$(harness_env_dir "$root")
    else envd="$root/env"; fi
    CB_TOK=$(sed -n 's/^\(export \)\{0,1\}TELEGRAM_BOT_TOKEN=//p' "$envd/global.env" 2>/dev/null | tr -d "\"'" | head -n 1)
  fi
  if [ -z "${CB_CHAT:-}" ]; then
    if command -v lib_env_apply >/dev/null 2>&1 || { [ -r "$lib/lane-gate.sh" ] && . "$lib/lane-gate.sh" 2>/dev/null; }; then
      CB_CHAT=$(lib_env_apply lane-alert >/dev/null 2>&1; printf '%s' "${LANE_ALERT_DM_CHAT:-}")
    else
      CB_CHAT="${LANE_ALERT_DM_CHAT:-}"
    fi
  fi
  [ -n "${CB_TOK:-}" ] && [ -n "${CB_CHAT:-}" ]
}

# cb_send <text> — chunked at alert.telegram_max_chars. The token rides curl's
# STDIN config (-K -), never its argv. rc 1 when any chunk failed (and one
# ALERTS.log line per failed chunk says so).
cb_send() {
  local msg="$1" max tmo chunk rc=0
  max=$(cb_max_chars); tmo=$(cb_timeout_s)
  while [ -n "$msg" ]; do
    chunk="${msg:0:$max}"; msg="${msg:$max}"
    printf 'url = "https://api.telegram.org/bot%s/sendMessage"\n' "$CB_TOK" | \
    curl -s --max-time "$tmo" -K - \
      --data-urlencode "chat_id=$CB_CHAT" --data-urlencode "text=$chunk" \
      --data-urlencode "disable_web_page_preview=true" >/dev/null 2>&1 || {
        rc=1
        _cb_alert "[orchestrator/critical-batch] --critical DM FAILED (curl) — the ALERTS lines above are the only copy"
      }
  done
  return "$rc"
}

# _cb_text <file> — the body without its "[orchestrator/<lane>] " prefix.
_cb_text() { jq -r '.body as $b | .lane as $l | ("[orchestrator/" + $l + "] ") as $p | if ($b | startswith($p)) then $b[($p | length):] else $b end' "$1"; }

# cb_digest <file>... — the message for these spool files (sorted by the caller).
#   One file: today's text. Two or more: "N items need you", then each item in
#   at most 2 lines: "[lane] <first 160 chars of its first line>", then its
#   first https link and its answer line (RECOMMEND/Reply/Answer), when any.
cb_digest() {
  local f out lane txt first url ans l2
  if [ "$#" -eq 1 ]; then
    printf 'CRITICAL %s\n(monitor is off; DM sent directly by lane-alert.sh --critical)' "$(jq -r .body "$1")"
    return 0
  fi
  out="$# items need you"
  for f in "$@"; do
    lane=$(jq -r .lane "$f"); txt=$(_cb_text "$f")
    first=$(head -n 1 <<<"$txt"); first="${first:0:160}"
    url=$(grep -oE 'https://[^[:space:])>"]+' <<<"$txt" | head -n 1)
    ans=$(grep -iE '^[[:space:]]*(RECOMMEND|Reply|Answer)' <<<"$txt" | head -n 1 | sed 's/^[[:space:]]*//')
    out="$out"$'\n'"[$lane] $first"
    l2="$url${url:+${ans:+  }}$ans"
    [ -n "$l2" ] && out="$out"$'\n'"$l2"
  done
  printf '%s' "$out"
}

# cb_flush [--force] — send the spool when its oldest line is a window old.
cb_flush() {
  local d force="" win now fd f id at oldest="" requeued="" files=() msg full max rc
  [ "${1:-}" = --force ] && force=1
  d=$(cb_dir) || return 0
  [ -d "$d" ] || return 0
  mkdir -p "$d/pending" "$d/inflight" "$d/sent" 2>/dev/null || return 0
  exec {fd}>>"$d/.lock" || return 0
  if ! flock -n "$fd"; then exec {fd}>&-; return 0; fi
  win=$(cb_window_s); now=$(cb_now)
  # 1. A killed tick: an inflight line with a marker was sent; without one it
  #    goes back to pending and is sent now.
  for f in "$d/inflight/"*.json; do
    [ -e "$f" ] || continue
    id=$(jq -r '.id // empty' "$f" 2>/dev/null); at=$(jq -r '.at // empty' "$f" 2>/dev/null)
    if [ -n "$id" ] && [ -e "$d/sent/$id@$at" ]; then rm -f "$f"; continue; fi
    if [ -e "$d/pending/$(basename "$f")" ]; then rm -f "$f"; else mv -f "$f" "$d/pending/"; fi
    requeued=1
  done
  # 2. Due? The oldest pending line decides.
  for f in "$d/pending/"*.json; do
    [ -e "$f" ] || continue
    id=$(jq -r '.id // empty' "$f" 2>/dev/null); at=$(jq -r '.at // empty' "$f" 2>/dev/null)
    case "$at" in ''|*[!0-9]*) at=0 ;; esac
    if [ -n "$id" ] && [ -e "$d/sent/$id@$at" ]; then rm -f "$f"; continue; fi
    if [ -z "$oldest" ] || [ "$at" -lt "$oldest" ]; then oldest="$at"; fi
  done
  if [ -z "$oldest" ]; then _cb_prune "$d" "$win"; exec {fd}>&-; return 0; fi
  if [ -z "$force" ] && [ -z "$requeued" ] && [ $(( now - oldest )) -lt "$win" ]; then
    exec {fd}>&-; return 0
  fi
  # 3. Move, send, mark, delete.
  for f in "$d/pending/"*.json; do [ -e "$f" ] && mv -f "$f" "$d/inflight/"; done
  while IFS= read -r f; do [ -n "$f" ] && files+=("$f"); done < <(
    for f in "$d/inflight/"*.json; do [ -e "$f" ] && printf '%s\t%s\n' "$(jq -r '.at // 0' "$f" 2>/dev/null)" "$f"; done \
      | sort -t$'\t' -k1,1n -k2,2 | cut -f2-)
  if [ "${#files[@]}" -gt 0 ]; then
    if cb_resolve_dest; then
      msg=$(cb_digest "${files[@]}")
      max=$(cb_max_chars)
      if [ "${#files[@]}" -eq 1 ]; then
        cb_send "$msg"
      else
        # Two or more lines are ONE message. If the full texts fit the limit,
        # they ride in it under the item lines. If not, the digest (item lines
        # only) is the one message. Only a digest that is itself over the limit
        # is followed by each full text as its own message.
        full="$msg"
        for f in "${files[@]}"; do full="$full"$'\n\n'"CRITICAL $(jq -r .body "$f")"; done
        if [ "${#full}" -le "$max" ]; then cb_send "$full"
        elif [ "${#msg}" -le "$max" ]; then cb_send "$msg"
        else
          cb_send "$msg"
          for f in "${files[@]}"; do cb_send "CRITICAL $(jq -r .body "$f")"; done
        fi
      fi
    else
      _cb_alert "[orchestrator/critical-batch] ${#files[@]} --critical DM(s) not sent: TELEGRAM_BOT_TOKEN or LANE_ALERT_DM_CHAT did not resolve — the ALERTS lines above are the only copy"
    fi
    for f in "${files[@]}"; do
      id=$(jq -r '.id // empty' "$f" 2>/dev/null); at=$(jq -r '.at // empty' "$f" 2>/dev/null)
      [ -n "$id" ] && : > "$d/sent/$id@$at"
      rm -f "$f"
    done
  fi
  rc=0
  _cb_prune "$d" "$win"
  exec {fd}>&-
  return "$rc"
}

# _cb_prune <dir> <window-s> — sent markers older than 2 windows go.
_cb_prune() {
  local m=$(( ($2 * 2) / 60 + 1 ))
  find "$1/sent" -maxdepth 1 -type f -mmin +"$m" -delete 2>/dev/null
  return 0
}

# cb_route <id> <lane> <body> — see the header.
cb_route() {
  local win
  win=$(cb_window_s)
  [ "$win" -gt 0 ] 2>/dev/null || return 1
  cb_immediate "$2" "$1" && return 1
  cb_spool "$1" "$2" "$3" || return 1
  cb_flush
  return 0
}
