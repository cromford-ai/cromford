#!/bin/bash
# bin/lib/egress.sh — the egress allowlist per build stage (BH-4492, wave 5 of
# BH-4475). Sourced by bin/agent-call.sh; no side effect at source time beyond
# defining functions and capturing this file's own directory.
#
# A stage call is run inside its own network namespace, and the only way out of
# it is bin/egress-proxy.py, which allows the hosts of one settings row and
# refuses (403, logged) everything else:
#   egress.stage.<stage>.hosts            space/comma list of host, *.suffix,
#                                         host:port
#   egress.stage.<stage>.hosts.<project>  the same, for one project or hub lane;
#                                         read first
# The seeds (worker/jobs/schema.d/) give execute the model APIs plus the npm
# and PyPI registries, review the model APIs only, and plan, fix, triage and qa
# the execute list plus GitHub and the board hosts. Two hub lanes work over ssh
# on every box and have an explicit `off` row: egress.stage.triage.hosts.medic
# and egress.stage.triage.hosts.alert-triage.
#
# The fence is also a mount and a PID namespace (BH-11957, F329): inside it the
# harness bin, catalog and cron, /etc and /usr are read-only, the env dir is
# empty and the box's processes are not visible (bin/egress-enter.sh). `inner`
# drops the capabilities that could undo that, as the last step before the
# stage. Nothing a stage starts outlives it.
#
# A GUARDED STAGE reads untrusted text: EG_GUARDED_STAGES. It is fenced by
# default (BH-11957, F223), wherever its $OUT is: triage writes to logs/ and the
# review lanes to a temp file. Another stage is fenced only in a build dir.
#
# TRIAGE also gets the harness's own three services (the hosts of JOBS_URL,
# CONSOLE_URL and LOCKS_URL in the box env), and its build launches are relayed: a build must
# not run inside the session's fence (bin/lib/egress-launch.sh).
#
# Absent, unarmed, unreadable, unenforceable are four different answers:
#   the value `off`; for a stage that is not guarded also no build dir, no
#   settings cache or no row
#     -> not-armed: the call runs exactly as before (one state line so the
#        evidence row can say so; none for a stage that is not guarded and has no
#        build dir);
#   a guarded stage with no settings cache or no row -> EG_FALLBACK_HOSTS plus
#     EG_GITHUB_HOSTS, source fallback:no-settings-cache or fallback:no-row, and
#     ONE ALERTS line per box/stage/day;
#   a cache that is not a JSON object with .values, or a row with no valid
#     entries / one bad entry -> FAILS CLOSED to EG_FALLBACK_HOSTS (the model
#     hosts only), source fallback:<reason>; the stage still runs;
#   no unshare, unshare refused, the mounts refused, no python3, no proxy or
#     enter script, or the proxy socket not up within 5 s -> not-enforced: the call runs UNFENCED, the
#     state line says so, and ONE ALERTS line goes out per box/stage/day. The
#     fence never refuses the call (the FENCE_ENV doctrine in agent-call.sh).
#   everything in place -> enforced.
#
# Records, both in the build dir. A guarded stage with no build dir has them in
# logs/egress/<stage>/<yyyymmdd>/, kept EGRESS_LOG_KEEP_DAYS days:
#   egress.log         the proxy's DENY / DENY-DIRECT / END lines, tagged
#                      stage= and id=<this call>
#   egress-state.txt   one line per call: state, source, host count, counts
# bin/evidence-summary.sh renders them as the `egress allowlist` row.
#
# Root: ${HARNESS:-${H:-}} and nothing else.
#
#   eg_hosts <stage> [project]     rc 0 + EG_HOSTS + EG_SOURCE (row|fallback:*)
#                                  | rc 1 not armed + EG_REASON. Call it in this
#                                  shell, not in $(...).
#   eg_mechanism                   rc 0 | rc 1 + EG_REASON (memoised)
#   eg_begin <stage> <out> <runner>  sets the EG_WRAP array (empty = unfenced)
#   eg_end [cancelled]             stops the proxy, writes the enforced state
#                                  line (none when cancelled); always rc 0

_EG_LIB=$(cd "$(dirname "${BASH_SOURCE[0]}")" 2>/dev/null && pwd)
# THE DOCUMENTED FALLBACK, not the configuration: what a stage may reach when
# its row (or the whole settings cache) cannot be read. The model hosts of the
# runners build stages use, and no package registry — an unreadable row must
# never read as a wider list. Gemini's host is in the seeded rows but not here:
# no build stage runs on gemini, and that name is an inference endpoint
# tests/llm-call-ratchet-test.sh keeps out of code outside agent-call. The
# rows themselves are the knob.
EG_FALLBACK_HOSTS="api.anthropic.com platform.claude.com api.x.ai api.openai.com chatgpt.com auth.openai.com openrouter.ai api.fireworks.ai"
# A guarded stage with no row also reads its ticket and its PR on GitHub.
EG_GITHUB_HOSTS="github.com api.github.com codeload.github.com *.githubusercontent.com"
EG_GUARDED_STAGES="plan execute fix review qa triage"
EG_ENTRY_RE='^(\*\.)?[a-z0-9]([a-z0-9.-]{0,251})(:[0-9]{1,5})?$'
EG_HOSTS=""; EG_SOURCE=""; EG_REASON=""; EG_MECH=""; EG_MECH_REASON=""
EG_WRAP=(); _EG_NS=()

_eg_guarded() { case " $EG_GUARDED_STAGES " in *" $1 "*) return 0 ;; esac; return 1; }
# _eg_no_row <stage> <reason> — the answer when nothing is configured.
_eg_no_row() {
  if _eg_guarded "$1"; then EG_HOSTS="$EG_FALLBACK_HOSTS $EG_GITHUB_HOSTS"; EG_SOURCE="fallback:$2"; return 0; fi
  EG_REASON="$2"; return 1
}
_eg_root() { printf '%s' "${HARNESS:-${H:-}}"; }
_eg_stamp() { date -u '+%Y-%m-%dT%H:%M:%SZ'; }

eg_hosts() {
  local stage="${1:-}" key f v e list="" n=0
  EG_HOSTS=""; EG_SOURCE=""; EG_REASON=""
  key="egress.stage.$stage.hosts"
  if ! command -v _lg_settings_file >/dev/null 2>&1 && [ -r "$_EG_LIB/lane-gate.sh" ]; then
    # shellcheck source=bin/lib/lane-gate.sh
    . "$_EG_LIB/lane-gate.sh" 2>/dev/null || true
  fi
  command -v _lg_settings_refresh >/dev/null 2>&1 && { _lg_settings_refresh >/dev/null 2>&1 || true; }
  if command -v _lg_settings_file >/dev/null 2>&1; then f=$(_lg_settings_file)
  elif [ -n "$(_eg_root)" ]; then f="$(_eg_root)/state/settings-cache.json"
  else f=""; fi
  [ -n "$f" ] && [ -e "$f" ] || { _eg_no_row "$stage" no-settings-cache; return; }
  if ! jq -e '.values|type=="object"' "$f" >/dev/null 2>&1; then
    EG_HOSTS="$EG_FALLBACK_HOSTS"; EG_SOURCE="fallback:settings-unreadable"; return 0
  fi
  if [ -n "${2:-}" ] && jq -e --arg k "$key.$2" '.values|has($k)' "$f" >/dev/null 2>&1; then key="$key.$2"; fi
  jq -e --arg k "$key" '.values|has($k)' "$f" >/dev/null 2>&1 || { _eg_no_row "$stage" no-row; return; }
  if ! v=$(jq -r --arg k "$key" '.values[$k]|if type=="string" then . else tojson end' "$f" 2>/dev/null); then
    EG_HOSTS="$EG_FALLBACK_HOSTS"; EG_SOURCE="fallback:settings-unreadable"; return 0
  fi
  v=$(printf '%s' "$v" | tr 'A-Z,\t\r\n' 'a-z    ')
  if [ "$(printf '%s' "$v" | tr -d ' ')" = off ]; then EG_REASON=off; return 1; fi
  # Word-split, never glob: a `*.suffix` entry must not expand against the CWD.
  local -; set -f
  for e in $v; do
    e="${e%.}"
    case "$e" in *.:*) e="${e%%.:*}:${e##*:}" ;; esac
    if ! grep -Eq "$EG_ENTRY_RE" <<<"$e"; then n=0; list=""; break; fi
    list="${list:+$list }$e"; n=$((n + 1))
  done
  # One bad entry voids the row: a silently shorter list would read as configured.
  if [ "$n" -eq 0 ]; then
    EG_HOSTS="$EG_FALLBACK_HOSTS"; EG_SOURCE="fallback:row-unreadable:$key"; return 0
  fi
  EG_HOSTS="$list"; EG_SOURCE=row
  return 0
}

eg_mechanism() {
  EG_REASON=""
  if [ -n "$EG_MECH" ]; then
    [ "$EG_MECH" = ok ] && return 0
    EG_REASON="$EG_MECH_REASON"; return 1
  fi
  EG_MECH=no
  if ! command -v unshare >/dev/null 2>&1; then EG_MECH_REASON=no-unshare
  elif ! command -v python3 >/dev/null 2>&1; then EG_MECH_REASON=no-python3
  elif [ ! -r "$(_eg_proxy)" ]; then EG_MECH_REASON=no-proxy-script
  elif [ ! -r "$(_eg_enter)" ]; then EG_MECH_REASON=no-enter-script
  else
    # The whole set the stage gets, with `true` in its place: a mount that fails
    # is found here, and never by a stage that then does not start.
    _eg_ns
    if ! "${_EG_NS[@]}" true </dev/null >/dev/null 2>&1; then EG_MECH_REASON=unshare-refused
    elif ! "${_EG_NS[@]}" bash "$(_eg_enter)" "$(_eg_root)" -- true </dev/null >/dev/null 2>&1; then EG_MECH_REASON=mounts-refused
    else EG_MECH=ok; EG_MECH_REASON=""; fi
  fi
  [ "$EG_MECH" = ok ] && return 0
  EG_REASON="$EG_MECH_REASON"; return 1
}

_eg_bin() {
  if [ -r "${_EG_LIB%/lib}/$1" ]; then printf '%s' "${_EG_LIB%/lib}/$1"
  elif [ -n "$(_eg_root)" ]; then printf '%s' "$(_eg_root)/bin/$1"; fi
}
_eg_proxy() { _eg_bin egress-proxy.py; }
_eg_enter() { _eg_bin egress-enter.sh; }

# _eg_ns [runner] — sets _EG_NS, the unshare prefix. Runner `suite` is the wrap of
# bin/lib/unpriv-run.sh, which is already the first process of its own PID
# namespace: a second one would put an unshare there that ignores TERM.
_eg_ns() {
  _EG_NS=(unshare)
  [ "$(id -u)" = 0 ] || _EG_NS+=(-r)
  _EG_NS+=(-n --mount)
  [ "${1:-}" = suite ] || _EG_NS+=(--pid --fork --kill-child --mount-proc)
  _EG_NS+=(--)
}

# _eg_build <out> — the build dir an $OUT lives in, or rc 1 when it is in none.
_eg_build() {
  local out="${1:-}" pre rest id
  case "$out" in */builds/*/*) ;; *) return 1 ;; esac
  pre="${out%/builds/*}"; rest="${out#"$pre"/builds/}"; id="${rest%%/*}"
  [ -n "$id" ] || return 1
  printf '%s/builds/%s' "$pre" "$id"
}

# _eg_logdir <stage> — the record dir of a guarded call with no build dir, or rc 1.
_eg_logdir() {
  local root d; root=$(_eg_root)
  [ -n "$root" ] || return 1
  d="$root/logs/egress/$1/$(date -u +%Y%m%d)"
  mkdir -p "$d" 2>/dev/null && [ ! -L "$root/logs/egress" ] && [ ! -L "$root/logs/egress/$1" ] && [ ! -L "$d" ] || return 1
  printf '%s' "$d"
}

# _eg_own_hosts — add the harness's own services to EG_HOSTS (triage only: its
# scripts write alerts, queue rows and ticket state there, and its prompts take
# the cross-harness ticket lock).
_eg_own_hosts() {
  local u h
  for u in "${JOBS_URL:-}" "${CONSOLE_URL:-}" "${LOCKS_URL:-}"; do
    case "$u" in http://*|https://*) ;; *) continue ;; esac
    h="${u#*://}"; h="${h%%/*}"; h=$(printf '%s' "$h" | tr 'A-Z' 'a-z')
    grep -Eq "$EG_ENTRY_RE" <<<"$h" || continue
    case " $EG_HOSTS " in *" $h "*) ;; *) EG_HOSTS="$EG_HOSTS $h" ;; esac
  done
}

_eg_state() { # _eg_state <state> <rest...> — one line into egress-state.txt
  [ -n "${_EG_B:-}" ] && [ ! -L "$_EG_B/egress-state.txt" ] || return 0
  printf '%s stage=%s runner=%s state=%s %s\n' "$(_eg_stamp)" "$_EG_STAGE" "$_EG_RUNNER" "$1" "$2" \
    >> "$_EG_B/egress-state.txt" 2>/dev/null
  return 0
}

# _eg_prune — delete the day dirs of logs/egress/ past their keep time.
# Knob: row lib.egress.egress_log_keep_days (catalog/lanes.d/_lib.egress.json);
# 14 is the fallback.
_eg_prune() {
  local root days="${EGRESS_LOG_KEEP_DAYS:-14}"; root=$(_eg_root)
  case "$days" in ''|*[!0-9]*|0) days=14 ;; esac
  [ -n "$root" ] && [ -d "$root/logs/egress" ] || return 0
  find -P "$root/logs/egress" -mindepth 2 -maxdepth 2 -type d -name '2[0-9][0-9][0-9][0-9][0-9][0-9][0-9]' -mtime "+$days" -exec rm -rf -- {} + 2>/dev/null
  return 0
}

# _eg_alert <flag word> <id> <text> — once per box/stage/day. The noclobber create
# is the claim, so concurrent calls still send one line.
_eg_alert() {
  local root; root=$(_eg_root); [ -n "$root" ] || return 0
  mkdir -p "$root/flags" 2>/dev/null
  if ( set -C; : > "$root/flags/alerted-$1-$_EG_STAGE-$(date -u +%Y%m%d)" ) 2>/dev/null; then
    HARNESS="$root" "$root/bin/alert-line.sh" --severity warn --id "$2-$_EG_STAGE" "$3" >/dev/null 2>&1 || true
  fi
  return 0
}

_eg_unenforced() { # _eg_unenforced <reason>
  local why="$1" nh
  nh=$(printf '%s' "$EG_HOSTS" | wc -w | tr -d ' ')
  _eg_state not-enforced "source=$EG_SOURCE hosts=$nh direct_log=- caps=- deny=0 direct=0 reason=$why"
  _eg_alert egress-unenforceable egress-unenforced \
    "[agent-call] EGRESS ALLOWLIST NOT ENFORCED: $_EG_STAGE/${PROJECT:-?} has the host list egress.stage.$_EG_STAGE.hosts ($EG_SOURCE) but this box cannot fence it ($why) — the stage runs with UNRESTRICTED outbound network. Fix the box (unshare/mount/python3/bin/egress-proxy.py/bin/egress-enter.sh) or set the row to off."
}

eg_begin() {
  local stage="${1:-}" out="${2:-}" runner="${3:-}" py i log
  EG_WRAP=(); _EG_B=""; _EG_DIR=""; _EG_PID=""; _EG_ID=""; _EG_WATCH=""
  _EG_STAGE="$stage"; _EG_RUNNER="$runner"
  # The output path never decides whether a guarded stage is fenced. With no dir
  # to write to, the call is fenced and only its records are lost.
  if ! _EG_B=$(_eg_build "$out"); then
    _EG_B=""; _eg_guarded "$stage" || return 0
    _EG_B=$(_eg_logdir "$stage") || _EG_B=""
  fi
  log="${_EG_B:+$_EG_B/egress.log}"; log="${log:-/dev/null}"
  if ! eg_hosts "$stage" "${PROJECT:-}"; then
    _eg_state not-armed "source=- hosts=0 direct_log=- caps=- deny=0 direct=0 reason=$EG_REASON"
    return 0
  fi
  case "$EG_SOURCE" in
    fallback:no-row|fallback:no-settings-cache)
      _eg_alert egress-fallback egress-fallback \
        "[agent-call] EGRESS FALLBACK LIST: $stage/${PROJECT:-?} has no readable row egress.stage.$stage.hosts (${EG_SOURCE#fallback:}) — the stage runs with the built-in list: the model hosts and GitHub, no package registry. Seed the row (worker/jobs/schema.d/) or refresh the settings cache." ;;
  esac
  [ "$stage" != triage ] || _eg_own_hosts
  if ! eg_mechanism; then _eg_unenforced "$EG_REASON"; return 0; fi
  _EG_DIR=$(mktemp -d /tmp/bhe.XXXXXX 2>/dev/null) || { _EG_DIR=""; _eg_unenforced mktemp-failed; return 0; }
  _EG_ID="${_EG_DIR##*.}"
  py=$(command -v python3)
  # A subshell that execs: $! is the proxy itself, its parent is still this
  # shell (it exits when we do), and the export stays out of the stage's env.
  # The proxy caps (BH-10531.4): lib_env_apply exports the rows
  # lib.egress-proxy.* here, so they reach the proxy process only. No row:
  # the proxy uses its own documented fallback.
  (
    command -v lib_env_apply >/dev/null 2>&1 && { lib_env_apply egress-proxy; lib_env_apply egress; } || true
    _eg_prune
    export PYTHONDONTWRITEBYTECODE=1
    exec python3 -B "$(_eg_proxy)" serve --sock "$_EG_DIR/s" --stage "$stage" --log "$log" \
      --hosts "$EG_HOSTS" --id "$_EG_ID"
  ) </dev/null >/dev/null 2>"$_EG_DIR/err" &
  _EG_PID=$!
  for i in $(seq 1 50); do [ -S "$_EG_DIR/s" ] && break; kill -0 "$_EG_PID" 2>/dev/null || break; sleep 0.1; done
  if [ ! -S "$_EG_DIR/s" ]; then
    kill "$_EG_PID" 2>/dev/null; wait "$_EG_PID" 2>/dev/null
    rm -rf "$_EG_DIR"; _EG_DIR=""; _EG_PID=""
    _eg_unenforced proxy-not-up; return 0
  fi
  _eg_ns "$runner"
  EG_WRAP=("${_EG_NS[@]}" bash "$(_eg_enter)" "$(_eg_root)" --)
  EG_WRAP+=("$py" -B "$(_eg_proxy)" inner --sock "$_EG_DIR/s" --stage "$stage" --log "$log" --id "$_EG_ID" --)
  [ "$stage" != triage ] || _eg_relay
  return 0
}

# _eg_relay — the launch relay of a triage call (bin/lib/egress-launch.sh).
_eg_relay() {
  local d="$_EG_DIR/launch" cwd="$PWD"
  [ -r "$_EG_LIB/egress-launch.sh" ] && mkdir -m 700 "$d" 2>/dev/null || return 0
  # shellcheck source=bin/lib/egress-launch.sh
  . "$_EG_LIB/egress-launch.sh" || return 0
  # Into the dir before the fork, and so before the session exists.
  cd "$d" 2>/dev/null || return 0
  ( HARNESS=$(_eg_root); export HARNESS; ! command -v lib_env_apply >/dev/null 2>&1 || lib_env_apply egress; egl_watch "$$" "$cwd" ) </dev/null >/dev/null 2>&1 &
  _EG_WATCH=$!
  cd "$cwd" 2>/dev/null || true
  EG_WRAP+=(env HARNESS_LAUNCH_REQ="$d")
}

eg_end() {
  local mode="${1:-}" i log deny direct dl caps nh
  [ -n "${_EG_PID:-}" ] || { EG_WRAP=(); return 0; }
  # The relay first: it takes the last requests, and the dir goes away below.
  if [ -n "${_EG_WATCH:-}" ]; then kill -TERM "$_EG_WATCH" 2>/dev/null; wait "$_EG_WATCH" 2>/dev/null; _EG_WATCH=""; fi
  kill -TERM "$_EG_PID" 2>/dev/null
  for i in $(seq 1 30); do kill -0 "$_EG_PID" 2>/dev/null || break; sleep 0.1; done
  kill -KILL "$_EG_PID" 2>/dev/null
  wait "$_EG_PID" 2>/dev/null
  [ -n "${_EG_DIR:-}" ] && rm -rf "$_EG_DIR"
  if [ "$mode" != cancelled ]; then
    log="$_EG_B/egress.log"
    # The proxy's own END count is exact past the 500-line log cap; a proxy
    # that had to be KILLed wrote none, and then the lines are the count.
    deny=$(awk -v id="id=$_EG_ID" '$NF==id && $3=="END" {for(i=4;i<NF;i++) if($i~/^deny=/){sub(/^deny=/,"",$i); print $i}}' "$log" 2>/dev/null | tail -1)
    [ -n "$deny" ] || deny=$(awk -v id="id=$_EG_ID" '$NF==id && $3=="DENY"' "$log" 2>/dev/null | wc -l | tr -d ' ')
    direct=$(awk -v id="id=$_EG_ID" '$NF==id && $3=="END-INNER" {sub(/^direct=/,"",$4); print $4}' "$log" 2>/dev/null | tail -1)
    [ -n "$direct" ] || direct=$(awk -v id="id=$_EG_ID" '$NF==id && $3=="DENY-DIRECT"' "$log" 2>/dev/null | wc -l | tr -d ' ')
    dl=$(awk -v id="id=$_EG_ID" '$NF==id && $3=="INNER" {sub(/^direct_log=/,"",$4); print $4}' "$log" 2>/dev/null | tail -1)
    caps=$(awk -v id="id=$_EG_ID" '$NF==id && $3=="INNER" {sub(/^caps=/,"",$5); print $5}' "$log" 2>/dev/null | tail -1)
    nh=$(printf '%s' "$EG_HOSTS" | wc -w | tr -d ' ')
    _eg_state enforced "source=$EG_SOURCE hosts=$nh direct_log=${dl:--} caps=${caps:--} deny=${deny:-0} direct=${direct:-0}"
  fi
  EG_WRAP=(); _EG_PID=""; _EG_DIR=""
  return 0
}
