#!/bin/bash
# bin/fly-envbundle.sh <project> <outdir> [--pool] — build the env bundle a Fly builder
# needs for a REAL build, into <outdir>/{global.env,<project>.env}. Runs on the
# HUB. Prints nothing sensitive; the caller (fly-dispatch.sh) pushes the bundle
# to the builder's tmpfs and shreds <outdir> immediately after.
#
# TRANSPORT / SOURCING (task brief, HARD-WON):
#   The hub does NOT keep other projects' watcher secrets on disk. The build
#   secrets live on the project's OWNING watcher box. We pull them over tailnet
#   ssh from that box at dispatch time (hub->box ssh works), assemble the bundle
#   under a caller-supplied mktemp dir, and never persist it longer than the push.
#
# WHITELIST (task brief + plan "fly-envbundle.sh" — the single isolation choke
# point; review this hard). Only these leave the hub for a builder:
#
# THREE CREDENTIALS ARE PER MACHINE, AND NONE IS WRITTEN HERE. The caller adds
# them to its own copy before that copy leaves the hub:
#   HARNESS_SECRET + CONSOLE_URL : a one-project machine token and the beat
#       relay that takes it (bin/lib/builder-token.sh, BH-11972). A builder runs
#       repository code, so the fleet bearer never ships, in any mode.
#   GH_TOKEN + GH_TOKEN_INSTALLATION_ID : a repo-scoped App token (2026-09-14;
#       minted from the builders App since BH-1578). The box's PAT is not read:
#       until BH-11972 this script asked `gh-token.sh --pat` for it.
#   CLAUDE_CODE_OAUTH_TOKEN : the owning box's own line ships here, and the pool
#       replaces it with a leased account (bin/lib/pool-account.sh, 2026-09-14).
#
#   from the box's global.env : CLAUDE_CODE_OAUTH_TOKEN, IS_SANDBOX,
#       VERCEL_PLUGIN_TELEMETRY, TRIAGE_MODEL,
#       LOCKS_URL + LOCKS_TOKEN (the cross-harness ticket lock a build takes in
#       bin/lib/rb/gates.sh, 2026-10-20), all RUNNER_* (runner + failover parity with agent-call.sh), and a
#       JOBS_URL line verbatim when the box has one (empty included).
#   MODEL KEYS (BH-11972, F17): OPENROUTER_* and FIREWORKS_* settings, and one
#       key per vendor. OPENROUTER_API_KEY_<PROJECT> (upper case, "." and "-" as
#       "_"; FIREWORKS_ the same) ships as OPENROUTER_API_KEY. With none, the
#       shared key ships and one warn alert per project per day says so. No other
#       project's key and no OPENROUTER_PROVISIONING_KEY ships.
#   from the box's <project>.env : only the names on the allow-list of
#       bin/lib/envbundle-allow.sh (BH-11972, F112). It runs here on the hub, on
#       a live and on a cached extract. One stderr line names what it dropped.
#   REPO_SLUG / BASE_BRANCH : resolved from fleet.conf on the hub (warm-up clone
#       target + PR base) — no hardcoded owner on the builder.
# NEVER leaves the hub: ORGO_API_KEY, TELEGRAM_*, SLACK_* (the chat transports
#   are the hub's alone), FLY_* tokens, TS_AUTHKEY_*,
#   and any OTHER project's env. Blanket copy is forbidden — explicit keys only.
#   One Fly credential does reach a pool machine, and not through this file:
#   bin/fly-pool.sh pushes a Fly SSH token scoped to the test-host app (no
#   deploy, no secrets, no other app), valid only for the route's hours, to
#   /run/harness-env/testhost.env (BH-8335).
#
# API KEY PROJECTS (BH-9718): when the settings row claude_auth.<project> is
# `api-key` (bin/lib/claude-auth.sh), the project pays with its own Anthropic
# API key. The bundle then has no CLAUDE_CODE_OAUTH_TOKEN line and has the
# marker line CLAUDE_AUTH_MODE=api-key, in all three modes. The key itself is
# never in the bundle and never on the hub: it is the pool app's Fly secret
# ANTHROPIC_API_KEY_<PROJECT>, which fly/entrypoint.sh stages in RAM on the
# machine. A row with any other value dies (rc 1, no bundle file left). With
# no row the bundle is the same as before. See docs/ACCOUNT-ROUTING.md.
#
# SSH OFF (BH-8316): the settings row pool.envbundle_ssh.<project> = off refuses
# the ssh extract (rc 1, 0 ssh calls, one ALERTS line "push path refused: ssh
# off"). See envbundle_ssh_guard below and
# docs/notes/2026-10-25-MKF-1-pull-path-project-6.md.
#
# --hub-global (BH-8317): the GLOBAL whitelist only, extracted from THIS host's
# own env/global.env. No owning-box lookup, no ssh, no ssh-off guard, no
# <project>.env read: <outdir>/<project>.env is written empty and gets no
# REPO_SLUG. The CLAUDE_CODE_OAUTH_TOKEN check still applies. Its only caller is
# `bin/fly-pool-secrets-sync.sh <project> --no-box`, so the whitelist keeps one
# copy. See docs/notes/2026-10-25-BH-8317-secret-store.md.
#
# SHARED POOL APP (BH-9783): --hub-global refuses (rc 1, no bundle file left)
# an api-key project whose pool app another project also names
# (state/fly/<p>.json .app or flags/fly-pool-app-<p>). Its marker would land in
# the app's HBUNDLE_G_* secrets, which every project on the app boots from.
#
# HUB CACHE (BH-9889): with --pool AND env ENVBUNDLE_HUB_CACHE=1 (set only by
# bin/fly-pool.sh's spawn call), a good ssh extract also writes the raw
# extract stream to $HARNESS/state/bundle-cache/<project>.raw (dir 700, file
# 600). NOT the env dir: bin/harden-state.sh sets chattr +i on every file under
# it (the next mv fails, the cache freezes) and bin/audit-tail.sh pages critical
# on every write under /etc/harness. When the owning box does not answer (ssh
# rc 255 exactly), a cache file younger than the settings row
# pool.env_bundle_cache_max_h (default 24 h, 0 = off) serves the bundle and one
# stderr WARN says "env bundle from hub cache (box unreachable)". Any other ssh
# rc, a stale, empty, symlinked or not-600 file, and every other mode
# (fly-dispatch, --hub-global, a local extract, and the --pool callers that do
# not set the flag: fly-pool-secrets-sync, fly-pool-rollout, docker-pool-host)
# behave as before. A cached run
# never rewrites the file. See docs/notes/2026-11-22-BH-9889-env-bundle-cache.md.
set -uo pipefail

PROJECT="${1:?usage: fly-envbundle.sh <project> <outdir> [--pool|--hub-global]}"
OUTDIR="${2:?usage: fly-envbundle.sh <project> <outdir> [--pool|--hub-global]}"
HARNESS="${HARNESS:-/root/harness}"

die() { echo "fly-envbundle/$PROJECT FATAL: $*" >&2; exit 1; }
# A typo here must never run dispatch semantics as pool or the reverse.
HUBG=""
case "${3:-}" in
  ''|--pool) POOL="${3:-}" ;;
  --hub-global) POOL=""; HUBG=1 ;;
  *) die "usage: fly-envbundle.sh <project> <outdir> [--pool|--hub-global] (got '${3}')" ;;
esac
command -v jq >/dev/null 2>&1 || die "jq required"

# Owning watcher box tailnet IPs (same map fleet auth checks use). The hub pulls
# THIS project's build secrets from its owning box; nothing else's env is touched.
# THE REGISTRY ANSWERS THIS (2026-09-11). This was one of nine copies of the
# same table across bin/ — a box that moved had to be found in all nine, and
# until fleet.conf grew a `tailnet_ip` column it genuinely could not answer.
# Unknown prints nothing and returns 1: callers fail closed rather than ssh
# to `root@`, which hangs instead of erroring.
owning_box_ip() {
  "$HARNESS/bin/fleet-conf.sh" --tailnet-ip "$1" 2>/dev/null
}
BOX=local; SLUG=""
if [ -z "$HUBG" ]; then
  BOX=$(owning_box_ip "$PROJECT") || die "no owning box mapping for $PROJECT"

  # REPO_SLUG of the bundle: the caller mints the App token for this repo.
  SLUG=$("$HARNESS/bin/fleet-conf.sh" "$PROJECT" repo 2>/dev/null || true)
  case "$SLUG" in */*) ;; *) die "no github repo slug for $PROJECT in fleet.conf — the bundle needs its REPO_SLUG" ;; esac
fi

mkdir -p "$OUTDIR"
chmod 700 "$OUTDIR"

# --- remote extractor: runs on the owning box, prints the whitelisted bundle ---
# We build the two env files' text on the box (where the secrets live) and stream
# it back over ssh; nothing is written to the box disk.
REMOTE_SCRIPT='
. /root/harness/bin/lib/env-path.sh 2>/dev/null || harness_env_dir() { printf "%s\n" /root/harness/env; }; E=$(harness_env_dir)
set -a; . $E/global.env 2>/dev/null; set +a
G=""
for v in CLAUDE_CODE_OAUTH_TOKEN IS_SANDBOX VERCEL_PLUGIN_TELEMETRY TRIAGE_MODEL; do
  eval "val=\${$v:-}"; [ -n "$val" ] && G="$G$v=$val\n"
done
# The cross-harness ticket lock a build takes (bin/lib/rb/gates.sh, 2026-10-20).
# Its own line: it is not an agent credential, so the lane-run parity check
# (tests/lane-run-agent-clis.bh-6260-test.sh C4) must not count it as one.
for v in LOCKS_URL LOCKS_TOKEN; do
  eval "val=\${$v:-}"; [ -n "$val" ] && G="$G$v=$val\n"
done
# JOBS_URL rides verbatim, an EMPTY value included (BH-1957): a box that set
# `JOBS_URL=` (no coordination DB) hands its machines "not configured" rather
# than letting them fall to the legacy default. No line, nothing bundled.
while IFS= read -r line; do
  case "$line" in RUNNER_*=*|JOBS_URL=*) G="$G$line\n";; esac
done < <(grep -E "^(RUNNER_[A-Z_]+|JOBS_URL)=" $E/global.env 2>/dev/null)
# Tier-3/3b survival lanes (2026-08-02/19): OpenRouter + Fireworks creds ride to builders too.
while IFS= read -r line; do
  case "$line" in OPENROUTER_*=*|FIREWORKS_*=*) G="$G$line\n";; esac
done < <(grep -E "^(OPENROUTER|FIREWORKS)_[A-Z0-9_]+=" $E/global.env 2>/dev/null)
printf "===GLOBAL===\n"
printf "$G"
printf "===PROJECT===\n"
cat "$E/__PROJECT__.env" 2>/dev/null
'
REMOTE_SCRIPT="${REMOTE_SCRIPT//__PROJECT__/$PROJECT}"

# SSH OFF GUARD (BH-8316, MKF-1). A project whose pool machines pull their
# bundle (machine_pull) needs no ssh extract. The operator then sets the row
# pool.envbundle_ssh.<project> = off, and an ssh extract that still happens is a
# silent fallback to the push path. With the row off this refuses it: 0 ssh
# calls, one ALERTS line, rc 1 (fly-pool.sh unclaims; the job stays queued).
# Read order: the row, then env POOL_ENVBUNDLE_SSH (knob, fly-pool registry)
# when there is no row, then `on`. Only `off` (trimmed, any case) refuses. A
# failed read fails open with one WARN line: a settings outage must not stop
# every spawn. The client loads in a subshell, so a half-synced bin/lib/jobs/
# (its `exit 1`) reads as a failed read, not as a silent exit here.
# envbundle_ssh_read <key> — setting_get's answer and rc; call it in $( ).
envbundle_ssh_read() {
  . "$HARNESS/bin/jobs-client.sh" >/dev/null 2>&1 || exit 1
  JOBS_ALERT=0 setting_get "$1" 2>/dev/null
}
envbundle_ssh_guard() {
  local key="pool.envbundle_ssh.$PROJECT" v rc
  v=$(envbundle_ssh_read "$key"); rc=$?
  case "$rc" in
    0) ;;
    # Fallback of the row pool.envbundle_ssh.<project> (knob POOL_ENVBUNDLE_SSH).
    2) v="${POOL_ENVBUNDLE_SSH:-on}" ;;
    *) ENVBUNDLE_SETTINGS_DOWN=1
       echo "fly-envbundle/$PROJECT WARN: settings row $key read failed; ssh extract runs as before" >&2; return 0 ;;
  esac
  v="${v#"${v%%[![:space:]]*}"}"; v="${v%"${v##*[![:space:]]}"}"; v="${v,,}"
  [ "$v" = off ] || return 0
  "$HARNESS/bin/alert-line.sh" --id "envbundle-ssh-off-$PROJECT" --project "$PROJECT" \
    "[fly-envbundle/$PROJECT] push path refused: ssh off (settings row $key=off). A spawn for $PROJECT asked for the ssh env extract from $BOX; its machines must pull the bundle (lane.fly-pool.$PROJECT.machine_pull=1). Check bin/fly-pool-probe-pull.sh $PROJECT, or set the row to on for a secrets re-sync." 2>/dev/null || true
  die "push path refused: ssh off (settings row $key)"
}

# --- HUB CACHE (BH-9889) -----------------------------------------------------
# Call every function here in the parent shell, never in $( ): they set
# CACHE_MAXH, RAW and FROM_CACHE. ENVBUNDLE_SETTINGS_DOWN=1 is set by the guard
# when its settings read failed; then the knob is NOT read again (one outage,
# one request, one `read failed` line: tests/fly-envbundle-ssh-off.bh-8316 C).
CACHE_MAXH=""; FROM_CACHE=""; ENVBUNDLE_SETTINGS_DOWN=""
HUBCACHE=""; [ -n "$POOL" ] && [ "${ENVBUNDLE_HUB_CACHE:-}" = 1 ] && HUBCACHE=1
envbundle_cache_file() { printf '%s\n' "$HARNESS/state/bundle-cache/$PROJECT.raw"; }
# envbundle_cache_maxh — sets CACHE_MAXH (hours, 0 = off) once, lazily: only
# on the ssh rc 255 branch and before the write after a good extract.
envbundle_cache_maxh() {
  [ -z "$CACHE_MAXH" ] || return 0
  local key=pool.env_bundle_cache_max_h v rc
  # Fallback of the row pool.env_bundle_cache_max_h (knob POOL_ENV_BUNDLE_CACHE_MAX_H): 24 h.
  if [ "$ENVBUNDLE_SETTINGS_DOWN" = 1 ]; then
    v="${POOL_ENV_BUNDLE_CACHE_MAX_H:-24}"
  else
    v=$(envbundle_ssh_read "$key"); rc=$?
    case "$rc" in
      0) ;;
      2) v="${POOL_ENV_BUNDLE_CACHE_MAX_H:-24}" ;;
      *) echo "fly-envbundle/$PROJECT WARN: settings row $key unreadable; cache max age 24h" >&2
         CACHE_MAXH=24; return 0 ;;
    esac
  fi
  v="${v#"${v%%[![:space:]]*}"}"; v="${v%"${v##*[![:space:]]}"}"
  if [[ "$v" =~ ^[0-9]{1,3}$ ]] && [ "$((10#$v))" -le 168 ]; then
    CACHE_MAXH=$((10#$v))
  else
    echo "fly-envbundle/$PROJECT WARN: settings row $key = '$v' is not 0..168; cache max age 24h" >&2
    CACHE_MAXH=24
  fi
}
# envbundle_cache_read <ssh rc> — sets RAW from a fresh cache and prints the one
# hit line; else rc 1 with one WARN saying why. Never prints the file content.
envbundle_cache_read() {
  local f age m
  [ -n "$HUBCACHE" ] || return 1
  envbundle_cache_maxh
  cmiss() { echo "fly-envbundle/$PROJECT WARN: hub cache not used: $*" >&2; return 1; }
  [ "$CACHE_MAXH" -gt 0 ] || { cmiss "settings row pool.env_bundle_cache_max_h is 0 (off)"; return 1; }
  f=$(envbundle_cache_file)
  [ -e "$f" ] || [ -L "$f" ] || { cmiss "no cache file"; return 1; }
  [ ! -L "$f" ] && [ -f "$f" ] && [ -r "$f" ] || { cmiss "cache file is not a regular readable file"; return 1; }
  m=$(stat -c %a "$f" 2>/dev/null)
  [ "$m" = 600 ] || { cmiss "cache file mode is $m, not 600"; return 1; }
  age=$(( $(date +%s) - $(stat -c %Y "$f" 2>/dev/null || echo 0) ))
  [ "$age" -lt $(( CACHE_MAXH * 3600 )) ] || { cmiss "cache age $((age / 3600))h is not under ${CACHE_MAXH}h"; return 1; }
  RAW=$(cat "$f" 2>/dev/null)
  [ -n "$RAW" ] || { cmiss "cache file is empty"; return 1; }
  FROM_CACHE=1
  echo "fly-envbundle/$PROJECT WARN: env bundle from hub cache (box unreachable): ssh rc $1 from $BOX, cache age $((age / 3600))h of ${CACHE_MAXH}h" >&2
}
# envbundle_cache_write — after every check passed, on a live remote --pool
# extract only. A failed write is one WARN; the bundle still ships (rc 0).
envbundle_cache_write() {
  local f d
  [ -n "$HUBCACHE" ] && [ -z "$HUBG" ] && [ "$BOX" != local ] && [ -z "$FROM_CACHE" ] || return 0
  envbundle_cache_maxh
  [ "$CACHE_MAXH" -gt 0 ] || return 0
  f=$(envbundle_cache_file); d=$(dirname "$f")
  { mkdir -p -m 700 "$d" && chmod 700 "$d" && [ ! -L "$f" ] \
      && ( umask 077; printf '%s\n' "$RAW" > "$f.tmp.$$" ) && chmod 600 "$f.tmp.$$" \
      && mv -f "$f.tmp.$$" "$f"; } 2>/dev/null \
    || { rm -f "$f.tmp.$$" 2>/dev/null
         echo "fly-envbundle/$PROJECT WARN: hub cache write failed; the bundle ships, the next dark-box spawn has no fresh copy" >&2; }
  return 0
}

# The box's harness is /root/harness; only a local extract (the hub owning the
# project) runs against this process's own HARNESS, which on the hub is the same
# path and in a test is the fixture's.
if [ -n "$HUBG" ]; then
  # The same extractor minus its one non-global line, the <project>.env cat.
  HUB_SCRIPT=$(printf '%s\n' "$REMOTE_SCRIPT" | grep -v '^cat "\$E/')
  case "$HUB_SCRIPT" in *gh-token*|*'cat "$E/'*) die "--hub-global could not strip the project lines from the extractor" ;; esac
  RAW=$(bash -c "${HUB_SCRIPT//\/root\/harness/$HARNESS}" 2>/dev/null) || { rc=$?; die "hub global env extract failed (rc $rc)"; }
elif [ "$BOX" = "local" ]; then
  RAW=$(bash -c "${REMOTE_SCRIPT//\/root\/harness/$HARNESS}" 2>/dev/null) || { rc=$?; die "local env extract failed (rc $rc)"; }
else
  envbundle_ssh_guard
  # ssh rc 255 = the box did not answer: a fresh hub cache serves (BH-9889).
  # Any other rc = the box answered and its extract failed; that stays FATAL.
  RAW=$(ssh -n -o BatchMode=yes -o ConnectTimeout=15 "root@$BOX" "$REMOTE_SCRIPT" 2>/dev/null) \
    || { rc=$?; { [ "$rc" = 255 ] && envbundle_cache_read "$rc"; } || die "ssh env extract from $BOX failed (ssh rc $rc)"; }
fi
[ -n "$RAW" ] || die "empty env extract for $PROJECT"

# Split the stream into the two bundle files. The remote already expanded the
# global block's newlines (remote `printf "$G"`), so each var is on its own line
# in RAW between the markers — a straight awk split is correct, no re-expansion.
# Only the first PROJECT marker counts: a marker line inside a project value moves
# nothing into the global half. The per-machine credentials are cut here too: a
# cache file from before BH-11972 still holds them. The model keys: see the header.
umask 077
PRAW="$OUTDIR/.project.raw"
drop_bundle() { rm -f "$OUTDIR/global.env" "$OUTDIR/$PROJECT.env" "$PRAW"; }
: > "$OUTDIR/global.env"; : > "$OUTDIR/$PROJECT.env"; : > "$PRAW"
UPROJ=$(printf '%s' "$PROJECT" | tr '[:lower:].-' '[:upper:]__')
SHAREDK=$(printf '%s\n' "$RAW" | awk '
  p { print > P; next }
  /^===GLOBAL===$/ { g = 1; next }
  /^===PROJECT===$/ { p = 1; next }
  !g || /^[ \t]*(export[ \t]+)?(HARNESS_SECRET|CONSOLE_URL|GH_TOKEN|GH_TOKEN_INSTALLATION_ID|OPENROUTER_PROVISIONING_KEY)=/ { next }
  /^(OPENROUTER|FIREWORKS)_API_KEY(_[A-Z0-9_]*)?=/ {
    i = index($0, "="); v = substr($0, i + 1)
    if (v != "" && v != "\"\"" && v != "\047\047") key[substr($0, 1, i - 1)] = v
    next
  }
  { print > G }
  END {
    n = split("OPENROUTER_API_KEY FIREWORKS_API_KEY", names, " ")
    for (i = 1; i <= n; i++) {
      k = names[i]
      if ((k "_" U) in key) print k "=" key[k "_" U] > G
      else if (k in key) { print k "=" key[k] > G; print k }
    }
  }' G="$OUTDIR/global.env" P="$PRAW" U="$UPROJ") || { drop_bundle; die "the extract could not be split into the bundle files"; }

# The bundle never ships unfiltered: no lib or a failed filter stops here.
# shellcheck source=bin/lib/envbundle-allow.sh
. "$HARNESS/bin/lib/envbundle-allow.sh" 2>/dev/null || { drop_bundle; die "bin/lib/envbundle-allow.sh is missing under $HARNESS; no project name may ship unfiltered"; }
envbundle_allow "$PRAW" "$OUTDIR/$PROJECT.env" || { drop_bundle; die "the project env filter failed; no bundle"; }
rm -f "$PRAW"

if [ -n "$SHAREDK" ]; then
  SHAREDK=$(paste -sd' ' - <<<"$SHAREDK")
  # rc 1 of bt_alert_once = already sent today.
  ( . "$HARNESS/bin/lib/builder-token.sh" 2>/dev/null || exit 9
    bt_alert_once "$PROJECT" shared-model-key "[fly-envbundle/$PROJECT] builders of $PROJECT get the shared model key ($SHAREDK). They run repository code. Make a capped key at the vendor and put it in env/global.env as ${SHAREDK%% *}_$UPROJ." warn
    [ $? -le 1 ] ) || echo "fly-envbundle/$PROJECT WARN: builders get the shared model key ($SHAREDK), and the alert could not be sent" >&2
fi

# --- REPO_SLUG + BASE_BRANCH from fleet.conf on the hub -----------------------
# SLUG was resolved (and required) above, before the extract. --hub-global
# has no project part, so no slug either.
[ -n "$HUBG" ] || echo "REPO_SLUG=$SLUG" >> "$OUTDIR/$PROJECT.env"

# --- the Claude credential mode (BH-9718) -------------------------------------
# Read on the hub, after the extract, so the box's extractor does not change.
# The lib in a subshell: rc 3 = no lib on this hub, which reads `oauth` (the
# rule agent-call.sh uses). Its stderr names the row value, so it is dropped.
# CACHE ONLY: the hub's lanes keep state/settings-cache.json fresh (60 s TTL),
# so the read makes no GET and writes no jobs-client alert. No cache reads
# `oauth`; on the machine agent-call.sh reads the row again and refuses (rc 76)
# a claude call with no key, so a missed row never bills the wrong account.
CAUTH=$( [ -r "$HARNESS/bin/lib/claude-auth.sh" ] || exit 3
         . "$HARNESS/bin/lib/claude-auth.sh" >/dev/null 2>&1 || exit 3
         _lg_settings_refresh() { :; }
         claude_auth_mode "$PROJECT" 2>/dev/null ); CARC=$?
case "$CARC" in
  0) ;;
  3) CAUTH=oauth ;;
  *) drop_bundle
     die "settings row claude_auth.$PROJECT is not oauth or api-key; no Claude credential is bundled" ;;
esac
# --- a shared pool app refuses an api-key mode (BH-9783) --------------------
# --hub-global writes the app's HBUNDLE_G_* secrets, which every project that
# names the app boots from. So an api-key project's marker on a shared app
# reaches the oauth projects too. The app is the one state/fly/<p>.json (what
# the sync writes to) or flags/fly-pool-app-<p> names; a project counts when
# either of its two files names the same app.
envbundle_app_of() { # envbundle_app_of <state-json> <flag> -> app names, one per line
  jq -r '.app // empty' "$1" 2>/dev/null | head -n 1 | tr -d '[:space:]'; echo
  head -n 1 "$2" 2>/dev/null | tr -d '[:space:]'; echo
}
if [ -n "$HUBG" ] && [ "$CAUTH" = api-key ]; then
  SAPP=$(envbundle_app_of "$HARNESS/state/fly/$PROJECT.json" "$HARNESS/flags/fly-pool-app-$PROJECT" | grep -m1 .)
  if [ -n "$SAPP" ]; then
    SHARED=$(
      for sf in "$HARNESS"/state/fly/*.json "$HARNESS"/flags/fly-pool-app-*; do
        [ -f "$sf" ] || continue
        case "$sf" in *-active.json) continue ;; */state/fly/*) q="${sf##*/}"; q="${q%.json}" ;; *) q="${sf##*/fly-pool-app-}" ;; esac
        [[ "$q" =~ ^[A-Za-z0-9._-]+$ ]] || continue
        # Not grep -q: it closes the pipe early, and pipefail reads that as a miss.
        envbundle_app_of "$HARNESS/state/fly/$q.json" "$HARNESS/flags/fly-pool-app-$q" | grep -xF -- "$SAPP" >/dev/null && printf '%s\n' "$q"
      done | sort -u | tr '\n' ' ')
    SHARED="${SHARED% }"
    if [ "$(wc -w <<<"$SHARED")" -gt 1 ]; then
      drop_bundle
      die "--hub-global: pool app $SAPP is named by more than one project ($SHARED); claude_auth.$PROJECT is api-key, and its CLAUDE_AUTH_MODE=api-key in the app's HBUNDLE_G_* secrets would reach every one of them. Give $PROJECT its own pool app."
    fi
  fi
fi
if [ "$CAUTH" = api-key ]; then
  # Replace, never append: the builder sources global.env, so a second line wins.
  { grep -v -e '^CLAUDE_CODE_OAUTH_TOKEN=' -e '^ANTHROPIC_API_KEY=' -e '^CLAUDE_AUTH_MODE=' "$OUTDIR/global.env"
    printf 'CLAUDE_AUTH_MODE=api-key\n'; } > "$OUTDIR/global.env.new" 2>/dev/null \
    && mv "$OUTDIR/global.env.new" "$OUTDIR/global.env" 2>/dev/null
  rm -f "$OUTDIR/global.env.new" 2>/dev/null
fi

# Sanity: the two things a real build cannot proceed without.
if [ "$CAUTH" = api-key ]; then
  grep -qx 'CLAUDE_AUTH_MODE=api-key' "$OUTDIR/global.env" 2>/dev/null || die "bundle missing the api-key marker CLAUDE_AUTH_MODE=api-key"
  ! grep -q '^CLAUDE_CODE_OAUTH_TOKEN=' "$OUTDIR/global.env" 2>/dev/null || die "api-key bundle still carries CLAUDE_CODE_OAUTH_TOKEN"
else
grep -q '^CLAUDE_CODE_OAUTH_TOKEN=' "$OUTDIR/global.env" 2>/dev/null || die "bundle missing CLAUDE_CODE_OAUTH_TOKEN"
fi

envbundle_cache_write
chmod 600 "$OUTDIR/global.env" "$OUTDIR/$PROJECT.env" 2>/dev/null || true
# Where this bundle came from, one non-secret line (BH-10141). bin/fly-pool.sh
# names it in its default-token line next to the token's fingerprint. Not one
# of the two env files, so stdout and every caller that reads them are unchanged.
if [ -n "$HUBG" ]; then BSRC="hub env/global.env"
elif [ "$BOX" = local ]; then BSRC="local env/global.env"
else BSRC="env/global.env on root@$BOX"; fi
printf '%s\n' "$BSRC" > "$OUTDIR/bundle-source" 2>/dev/null && chmod 600 "$OUTDIR/bundle-source" 2>/dev/null || true
echo "$OUTDIR/global.env $OUTDIR/$PROJECT.env"
