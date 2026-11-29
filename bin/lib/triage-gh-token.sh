#!/bin/bash
# bin/lib/triage-gh-token.sh — a triage tick arms a GitHub App token that
# outlives the tick. Sourced, never executed; defines three functions and runs
# nothing on source. Its own file so bin/run-triage.sh stays under the driver
# ceiling (tests/rt-split-layout-test.sh A6).
#
# A TICK IS NOT A MINUTE (project-4, 2026-09-24). The token cache hands a token
# out until 5 minutes before it dies, which is right for a shard and wrong for a
# full tick: those run 10-20 minutes, and the session's `git fetch origin` goes
# through `gh auth git-credential`, i.e. the GH_TOKEN the driver exports. The
# ticks that started at 17:58Z and 18:58Z armed a token with ~7 minutes left and
# stopped on "Invalid username or token" mid-run, four times that day. So the
# driver asks the minter for a token that outlives the tick BEFORE it arms: a
# shorter cached one is re-minted, a longer one is reused, and the arming then
# reads that cache row. gh_app_premint (bin/lib/gh-app-auth.sh) honours the
# App kill switches and is a no-op on a box that does not mint.
#
# TRIAGE_TOKEN_MIN_LIFE (catalog/lanes.d/run-triage.json, default 3000) is the
# life asked for, in seconds. An installation token lives 3600s, so the value
# is held to 300..3500: under 300 is what the cache already guarantees, over
# 3500 would re-mint on every tick. Unparseable text falls back to the default.

# triage_gh_premint <owner/repo> — rc 1 when there is no slug or no minter.
triage_gh_premint() {
  local slug="${1:-}" life="${TRIAGE_TOKEN_MIN_LIFE:-3000}"
  case "$life" in ''|*[!0-9]*) life=3000 ;; esac
  life=$((10#$life))
  [ "$life" -lt 300 ] && life=300
  [ "$life" -gt 3500 ] && life=3500
  [ -n "$slug" ] && command -v gh_app_premint >/dev/null 2>&1 || return 1
  gh_app_premint "$slug" "$life"
}

# triage_gh_session_arm <owner/repo> [project] — BH-9354: put bin/gh-session/gh
# first on this tick's PATH, so every gh the tick's shards and agent sessions
# run re-mints the armed token per call and tries the next credential on a 401
# (the wrapper's header says how). Arms only when GH_TOKEN is a ghs_ App token
# (the box minted it) and GH_SESSION_REMINT is 1 (knob row
# lib.gh-session.gh_session_remint, the off switch); otherwise rc 1 and the env is untouched. The knobs are resolved ONCE
# here (lib_env_apply gh-session, when the shell has it) and exported, so the
# wrapper reads env and never a settings row per call. The token value is never
# exported under a new name: GH_SESSION_TOKEN_FP is a sha256 prefix.
triage_gh_session_arm() {
  local slug="${1:-}" project="${2:-${PROJECT:-}}" h exp
  h="${HARNESS:-${H:-}}"
  [ -n "$slug" ] && [ -n "$h" ] || return 1
  case "${GH_TOKEN:-}" in ghs_*) ;; *) return 1 ;; esac
  [ -x "$h/bin/gh-session/gh" ] || return 1
  # shellcheck source=bin/lib/gh-session-token.sh
  . "${BASH_SOURCE[0]%/*}/gh-session-token.sh" 2>/dev/null || . "$h/bin/lib/gh-session-token.sh" 2>/dev/null || return 1
  command -v lib_env_apply >/dev/null 2>&1 && { lib_env_apply gh-session >/dev/null 2>&1 || true; }
  gh_session_knobs
  [ "$_GSS_REMINT" = 1 ] || return 1
  export GH_SESSION_REMINT="$_GSS_REMINT" GH_SESSION_MIN_LIFE_S="$_GSS_MIN_LIFE" \
         GH_SESSION_MINT_TIMEOUT_S="$_GSS_MINT_TO" GH_SESSION_PROBE_TIMEOUT_S="$_GSS_PROBE_TO" \
         GH_SESSION_ALERT_EVERY_S="$_GSS_ALERT_EVERY" GH_SESSION_PAT_FALLBACK="$_GSS_PAT_FB"
  exp=$(gh_session_mint "$slug" expires-at) || exp=""
  export GH_SESSION_SLUG="$slug" GH_SESSION_PROJECT="$project" \
         GH_SESSION_TOKEN_FP="$(gh_session_tok_fp "$GH_TOKEN")" \
         GH_SESSION_ARMED_AT="$(date -u +%s)" GH_SESSION_EXPIRES_AT="$exp"
  case ":${PATH:-}:" in
    *":$h/bin/gh-session:"*) ;;
    *) export PATH="$h/bin/gh-session${PATH:+:$PATH}" ;;
  esac
  return 0
}

# triage_gh_box_login_probe <project> <log> — BH-9020. Says so, once per box,
# when the box `gh` login dies while this tick's App installation token works.
# Always rc 0; never prints or logs gh output (an error string can carry a token
# source path); never changes the caller's env.
#
# bh-hub-2, 2026-11-03: the keyring login answered HTTP 401 for 16 hours while
# every tick still minted an App token, and nothing said so. "No login" is NOT
# that case: bin/ensure-box-gh-app-default.sh logs the keyring out on purpose on
# App-default boxes. So the probe reads
# `gh auth status --hostname github.com --active --json hosts`, which exits 0
# and names the state of the active account:
#   no github.com entry            → absent (the designed App-default state)
#   state=success                  → ok
#   state=error + "HTTP 401"       → dead, IF `gh api rate_limit` on the tick's
#                                    GH_TOKEN answers in the same probe
#   anything else, rc≠0, not JSON  → inconclusive (one INFO line, no change)
# GH_TOKEN/GITHUB_TOKEN are unset for that read: with GH_TOKEN set, gh reports
# on GH_TOKEN and not on the stored login. Both calls run gh through env and
# timeout (no shell gh() function, e.g. bin/lib/gh-limit-logger.sh's) with
# $HARNESS/bin/gh-session taken off PATH (no BH-9354 re-mint wrapper).
# dead opens the outage: noclobber marker state/gh-box-login.down, and only the
# writer that wins it sends ONE `alert-line.sh --severity warn --id
# gh-box-login-<host>`. While the marker exists, every tick writes one WARN line
# to <log>. ok/absent claims the marker with `mv` and sends one --severity
# resolved line with the same id.
# The probe runs only on a tick that holds an App token (GH_TOKEN=ghs_*) and at
# most once per TRIAGE_GH_HEALTH_INTERVAL_S per box (stamp state/gh-box-login.checked,
# touched BEFORE the gh call so a hung probe also waits a full interval).
triage_gh_box_login_probe() {
  local project="${1:-}" log="${2:-}" root="${HARNESS:-${H:-}}"
  # settings row lane.run-triage.triage_gh_health_timeout_s (catalog/lanes.d/run-triage.knobs.d/TRIAGE_GH_HEALTH_TIMEOUT_S.json); 10 is the fallback, 0 = probe off, held to 60
  local t="${TRIAGE_GH_HEALTH_TIMEOUT_S:-10}"
  # settings row lane.run-triage.triage_gh_health_interval_s (catalog/lanes.d/run-triage.knobs.d/TRIAGE_GH_HEALTH_INTERVAL_S.json); 600 is the fallback, held to 60..86400
  local iv="${TRIAGE_GH_HEALTH_INTERVAL_S:-600}"
  case "$t" in ''|*[!0-9]*) t=10 ;; esac
  t=$((10#$t)); [ "$t" -eq 0 ] && return 0; [ "$t" -gt 60 ] && t=60
  case "$iv" in ''|*[!0-9]*) iv=600 ;; esac
  iv=$((10#$iv)); [ "$iv" -lt 60 ] && iv=60; [ "$iv" -gt 86400 ] && iv=86400
  case "${GH_TOKEN:-}" in ghs_*) ;; *) return 0 ;; esac
  [ -n "$log" ] && [ -n "$root" ] && [ -d "$root/state" ] || return 0
  # PATH for the gh calls: the caller's PATH minus the session wrapper dir
  local p="" e; local -a pe=()
  IFS=: read -ra pe <<< "${PATH:-}"
  for e in "${pe[@]}"; do [ "$e" = "$root/bin/gh-session" ] || p="${p:+$p:}$e"; done
  PATH="$p" command -v gh >/dev/null 2>&1 || return 0
  command -v jq >/dev/null 2>&1 || return 0
  local m="$root/state/gh-box-login.down" c="$root/state/gh-box-login.checked"
  local host; host=$(hostname 2>/dev/null); host="${host%%.*}"; [ -n "$host" ] || host=unknown
  local now mt warn="WARN triage github auth: box gh login rejected (HTTP 401) while the App token works; shards run on GH_TOKEN"
  now=$(date +%s)
  if [ -e "$c" ]; then
    mt=$(stat -c %Y "$c" 2>/dev/null || stat -f %m "$c" 2>/dev/null || echo 0)
    if [ $((now - mt)) -lt "$iv" ]; then
      [ -e "$m" ] && echo "$(date -u '+%Y-%m-%d %H:%M:%SZ') [$project] $warn" >> "$log"
      return 0
    fi
  fi
  touch "$c" 2>/dev/null || return 0

  local j rc cls
  j=$(env -u GH_TOKEN -u GITHUB_TOKEN PATH="$p" timeout "$t" gh auth status --hostname github.com --active --json hosts 2>/dev/null); rc=$?
  cls=inconclusive
  if [ "$rc" -eq 0 ]; then
    cls=$(printf '%s' "$j" | jq -r '
      if (type != "object") or ((.hosts | type) != "object") then "inconclusive"
      else ((.hosts["github.com"] // []) | map(select(.active == true)) | .[0]) as $a
        | if $a == null then "absent"
          elif $a.state == "success" then "ok"
          elif $a.state == "error" and (($a.error // "") | tostring | test("HTTP 401")) then "dead"
          else "inconclusive" end
      end' 2>/dev/null) || cls=inconclusive
    case "$cls" in absent|ok|dead) ;; *) cls=inconclusive ;; esac
  fi
  if [ "$cls" = dead ] && ! env PATH="$p" timeout "$t" gh api rate_limit --jq .resources.core.limit >/dev/null 2>&1; then
    cls=inconclusive
  fi

  local ts; ts=$(date -u '+%Y-%m-%d %H:%M:%SZ')
  case "$cls" in
    dead)
      echo "$ts [$project] $warn" >> "$log"
      if ( set -C; : > "$m" ) 2>/dev/null && [ -x "$root/bin/alert-line.sh" ]; then
        "$root/bin/alert-line.sh" --severity warn --id "gh-box-login-$host" "GH BOX LOGIN DEAD on $host: gh auth status says HTTP 401 for the box login; the App token works and shards use it. Run gh auth login on this box, or bin/ensure-box-gh-app-default.sh to log it out." >/dev/null 2>&1 || true
      fi ;;
    ok|absent)
      local s=ok; [ "$cls" = absent ] && s="no login"
      if [ -e "$m" ] && mv "$m" "$m.$$" 2>/dev/null; then
        echo "$ts [$project] INFO triage github auth: box gh login recovered ($s)" >> "$log"
        [ -x "$root/bin/alert-line.sh" ] && { "$root/bin/alert-line.sh" --severity resolved --id "gh-box-login-$host" "GH BOX LOGIN recovered on $host ($s)" >/dev/null 2>&1 || true; }
        rm -f "$m.$$"
      fi ;;
    *)
      [ -e "$m" ] && echo "$ts [$project] $warn" >> "$log"
      echo "$ts [$project] INFO triage github auth: box login probe inconclusive" >> "$log" ;;
  esac
  return 0
}
