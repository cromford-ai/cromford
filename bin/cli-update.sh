#!/bin/bash
# bin/cli-update.sh [box-id] — EVERY box, daily (called by bin/update-runners.sh
# at 05:17Z; also runs standalone): bring the claude, codex and grok CLIs to
# their latest release, whatever way they happen to be installed on this box,
# and record before/after versions locally AND in the harness-jobs DB.
#
# WHY A SCRIPT AND NOT TWO npm LINES (the operator, 2026-09-06: "make sure codex and
# Claude get updated daily in general"). The inline `npm install -g` that
# update-runners.sh ran was not an update mechanism, it was a wish:
#   - box-project-9-1's PATH claude sat at 2.1.250 for days while the
#     Fable 5.1 bump needed 2.1.251. `claude update` failed, npm -g hit EEXIST,
#     and the fix (a NATIVE install at ~/.local/bin/claude, /usr/local/bin
#     relinked) meant every later npm update landed on a binary nothing runs.
#   - its codex npm step failed silently every morning (the hand-made
#     /usr/bin/codex -> /usr/local/bin/codex link is an EEXIST to npm, whose
#     global prefix is /usr) and only the box's own log knew: 0.150.1 while the
#     hub ran 0.153.4.
#   - cron's PATH (/usr/bin:/bin) and a login PATH (/usr/local/bin first) can
#     resolve two DIFFERENT claude binaries on one box, so "claude --version"
#     answered one thing to a human and another to the lanes.
#
# WHAT IT DOES, per CLI:
#   1. record what `command -v <cli>` resolves to right now, and its version;
#   2. update every install it can find — a native launcher (~/.local/bin/claude
#      -> `claude install latest`) AND/OR an npm global package (in npm's own
#      prefix or the legacy /usr/local prefix -> `npm install -g <pkg>@latest`,
#      retried with --force on EEXIST/ENOTEMPTY, the two ways npm says "a file
#      I did not make is in my way");
#   3. reconcile the links: among every install found, the NEWEST wins, and a
#      SYMLINK in /usr/local/bin or /usr/bin that resolves to an older one is
#      repointed at it (old link backed up beside it as <cli>.bak-<stamp>).
#      Regular files are never overwritten; a CLI that PATH cannot find at all
#      gets one link into the first PATH dir we manage. So both the cron view
#      and the login view end up on the same, newest, binary;
#   4. append at,box,cli,version_before,version_after,method,ok,path,note to
#      logs/cli-versions.csv and push the same row to the DB through
#      bin/jobs-client.sh metric_cli_version (fail-soft: a worker outage costs
#      the mirror, never the update or the CSV row).
#
# EXIT non-zero ONLY when a CLI ended up WORSE than it started or is missing
# afterwards — the two outcomes worth failing the daily tick over. A failed
# update that leaves the old binary running is logged, not fatal: the box keeps
# working and bin/cli-version-check.sh on the hub alerts on the version gap.
#
# GROK IS THE THIRD CLI (BH-1494, 2026-09-22), and it does not look like the
# other two. There is no npm package: xAI ships a native binary, and its
# installer writes $HOME/.grok/downloads/grok-linux-x64 with the launcher
# $HOME/.grok/bin/grok symlinked at it. It links into /usr/local/bin only when
# its own PATH check says it must, and NEVER into /usr/bin — so cron's PATH can
# be blind to a grok that works perfectly. Every lane reaches it by prepending
# $HOME/.grok/bin (bin/agent-call.sh, bin/lane-probe.sh, bin/orchestrate.sh),
# so that launcher is what this script reads before it asks PATH: MISSING here
# has to mean "the lanes cannot run it", not "cron's /usr/bin has no link". The
# update mechanism is re-running the installer, and the previous downloads/ dir
# is kept one cycle as downloads.prev so a pulled release rolls back with one
# mv — rotated only on a run that actually CHANGED the version, because a no-op
# day that snapshotted would overwrite the real previous release with a copy of
# the current one and the rollback would restore the broken build.
#
# Never prints tokens: command output goes to logs/cli-update.log through a
# redaction filter, and stdout carries only version lines.
#
# HUB-SCOPED SETTINGS ROWS (BH-1517). After a CLI update SUCCEEDS on the hub
# (only the hub — every box runs this daily, and a box mid-catch-up writing its
# own stale version would race the hub's), the new version is written to
# settings rows cli.claude_code.version / cli.codex.version. That is the DB
# value bin/fly-image-build.sh pins the Fly builder image's CLI install to,
# closing the gap where an unpinned `npm install -g ...@latest` in fly/Dockerfile
# let Depot's layer cache serve the SAME (weeks-stale) layer on every nightly
# rebuild while the hub kept moving. Hub identity comes from bin/lib/hub-box.sh
# (is_hub_box/local_box_name), never from `hostname`. Fail-open, same as the
# cost-mirror push below: a worker outage costs the DB mirror, never the update.
#
# FLYCTL AND gh (BH-6742, the operator 2026-10-14: "make sure the fly cli ... are
# regularly getting updated"). Two more tools in the same daily pass, same CSV
# row, same DB push, after the three runner CLIs:
#   flyctl  on every box that has it (only the hub calls Fly). Found at
#           $HOME/.fly/bin/flyctl first (the installer's home, not on cron's
#           PATH), else `command -v flyctl`/`fly`. The binary is copied to
#           <bin>.prev before `flyctl version upgrade`; a run that leaves it
#           missing or older puts .prev back. A no-op day keeps the old .prev.
#   gh      from GitHub's own apt repo (cli.github.com), not the Ubuntu archive
#           that lags upstream (hub: 2.45.0 from 2025-07). The repo and its key
#           are added once (sources.list.d/github-cli.list, keyrings/
#           githubcli-archive-keyring.gpg), then `apt-get install gh` from that
#           list only. apt keeps the old package when the install fails; a run
#           that leaves gh missing or older reinstalls the dpkg version it had.
# CLI_UPDATE_SYS_TOOLS (default "flyctl gh"; empty on a scratch box with
# CLI_UPDATE_HOME set) names them; a box without apt-get skips gh, a box
# without flyctl skips flyctl (no row).
#
# THE CLAUDE PIN (BH-9911). When settings row claude_cli.pin.enabled is 1, claude
# is not moved to latest: this box installs exactly its target version,
# bin/lib/claude-cli-pin.sh ccp_target_version (claude_cli.pinned_version; the
# canary box claude_cli.canary_box runs claude_cli.canary_version instead).
# Native: `claude install <V>`; npm: `npm install -g @anthropic-ai/claude-code@<V>`.
# Then every SYMLINK whose version is not <V> is repointed at the install that
# is <V> (newer ones too), and ok=1 means "ended on <V>", so a planned move from
# 2.1.340 to 2.1.330 is not WORSE. A run that ends off <V> is ok=0, rc 1, note
# `off-pin <after> want <V>`. When the knob cannot be read and its last read
# (state/claude-cli-pin/pin-enabled) was on, claude is not touched that day:
# method=none, note pin-unknown. Pin off: everything below is unchanged.
# bin/bootstrap-machine.sh runs this script with CLI_UPDATE_CLIS=claude and
# CLI_UPDATE_SYS_TOOLS= (empty) when the pin is on.
#
# A FULL DISK NEVER BREAKS A WORKING CLI (BH-10264). On project-3-2 (2026-11-26) the
# root disk was at 100% and `npm install -g` half-replaced both runner CLIs in
# place: /usr/bin/claude became a 500-byte stub (rc=126) and codex lost
# @openai/codex-linux-x64. So:
#   - FREE-SPACE GATE. Before any install, the free space of the npm prefix and
#     of $HOME is read (df). Below CLI_UPDATE_MIN_FREE_MB (settings row
#     lane.update-runners.cli_update_min_free_mb, code fallback 3072; 0 = off;
#     not a whole number = 3072, logged) NOTHING is installed: every CLI keeps
#     what it has, and its CSV row and stdout line say method=none, note
#     `refused-low-disk free=<n>MB min=<m>MB`. rc stays 0 unless a CLI is
#     MISSING. An unreadable df is "unknown": the run goes on, logged. The
#     system tools are skipped too. On a scratch box (CLI_UPDATE_HOME set) the
#     gate is off unless the knob is set.
#   - STAGED npm INSTALL. npm installs into a stage prefix on the same
#     filesystem, <npm-prefix>/lib/.cli-update-stage-<cli>-<pid>. Only when the
#     staged bin answers --version is the package dir swapped into
#     lib/node_modules/<pkg> with two renames (the old dir kept aside as
#     .<name>.prev-<pid>) and the bin link repointed. The LIVE bin must then
#     answer --version, else the old dir is moved back (note swap-rolled-back).
#     A staged install that fails or does not answer leaves the live install
#     untouched (note stage-failed / stage-no-version).
#   - An EXIT trap removes the stage and puts back an aside dir that a kill
#     left out. bin/disk-clean-full.sh removes leftovers a SIGKILL left.
#
# Overrides (tests only; production never sets them): HARNESS, CLI_UPDATE_HOME,
# CLI_UPDATE_NPM_PREFIX, CLI_UPDATE_NPM_PREFIXES, CLI_UPDATE_LINK_DIRS,
# CLI_UPDATE_CLIS, CLI_UPDATE_GROK_INSTALLER, CLI_UPDATE_JOBS_CLIENT,
# CLI_UPDATE_TIMEOUT, BOX_NAME (hub identity, per bin/lib/hub-box.sh),
# CLI_UPDATE_SYS_TOOLS, CLI_UPDATE_APT_ETC, CLI_UPDATE_GH_KEY_URL,
# CLI_UPDATE_FREE_KB (free KB instead of df), CLI_UPDATE_TEST_PAUSE_SWAP (a
# file touched, then a pause, between the two swap renames).
set -uo pipefail
H="${HARNESS:-/root/harness}"
. "${HARNESS:-/root/harness}/bin/lib/env-path.sh" 2>/dev/null || . "$(dirname "${BASH_SOURCE[0]}")/lib/env-path.sh" 2>/dev/null || harness_env_dir() { printf '%s\n' "${1:-${HARNESS:-/root/harness}}/env"; }; HENV=$(harness_env_dir "$H")
HERE="$(cd "$(dirname "$0")" && pwd)"
# shellcheck source=bin/lib/cli-version.sh
. "$HERE/lib/cli-version.sh"
# shellcheck source=bin/lib/hub-box.sh
[ -r "$HERE/lib/hub-box.sh" ] && . "$HERE/lib/hub-box.sh" 2>/dev/null

BOX="${1:-}"
[ -n "$BOX" ] || BOX=$(tr -dc 'A-Za-z0-9._-' < "$H/state/box-id" 2>/dev/null || true)
[ -n "$BOX" ] || BOX=$(hostname -s 2>/dev/null || echo unknown)
LOG="${CLI_UPDATE_LOG:-$H/logs/cli-update.log}"
CSV="$H/logs/cli-versions.csv"
HOMEDIR="${CLI_UPDATE_HOME:-${HOME:-/root}}"
NPM_PREFIX="${CLI_UPDATE_NPM_PREFIX:-$(npm prefix -g 2>/dev/null || echo /usr)}"
# Where a global package may live: npm's own prefix first, then the two the
# fleet has actually used (project-9's codex is under /usr/local, hub's under /usr).
NPM_PREFIXES="${CLI_UPDATE_NPM_PREFIXES:-$NPM_PREFIX /usr/local /usr}"
LINK_DIRS="${CLI_UPDATE_LINK_DIRS:-/usr/local/bin /usr/bin}"
CLIS="${CLI_UPDATE_CLIS:-claude codex grok}"
GROK_LAUNCHER="$HOMEDIR/.grok/bin/grok"
TO="${CLI_UPDATE_TIMEOUT:-600}"
STAMP() { date -u '+%Y-%m-%d %H:%M:%SZ'; }
mkdir -p "$H/logs" "$H/state" 2>/dev/null

# Command output is a transcript of an installer, and installers echo their
# environment when they fail. Strip anything token-shaped on the way to disk.
redact() { sed -E 's/(sk-ant-[A-Za-z0-9_-]+|ghp_[A-Za-z0-9]+|gho_[A-Za-z0-9]+|xox[baprs]-[A-Za-z0-9-]+|Bearer [A-Za-z0-9._-]+)/[REDACTED]/g'; }
log() { echo "$(STAMP) [$BOX] $*" >> "$LOG"; }
# run_logged <label> <cmd...> -> rc of cmd; output (redacted) into the log and
# into $RUN_OUT for the caller to classify (the EEXIST retry needs the text).
RUN_OUT=""
run_logged() {
  local label="$1"; shift
  local out rc
  out=$(timeout --kill-after=30 "$TO" "$@" </dev/null 2>&1); rc=$?
  RUN_OUT=$(printf '%s' "$out" | redact)
  { echo "$(STAMP) [$BOX] \$ $label (rc=$rc)"; printf '%s\n' "$RUN_OUT" | tail -40 | sed 's/^/    /'; } >> "$LOG"
  return $rc
}

pkg_for() { case "$1" in claude) echo "@anthropic-ai/claude-code" ;; codex) echo "@openai/codex" ;; *) echo "" ;; esac; }

# cli_path_of <cli> -> the binary the LANES resolve, not just PATH's answer.
# Mirrors the readiness expression in bin/agent-call.sh and bin/orchestrate.sh
# ([ -x "$HOME/.grok/bin/grok" ] || command -v grok): they prepend that dir, so
# reading PATH alone would report MISSING on a box whose grok runs fine.
cli_path_of() {
  [ "$1" = grok ] && [ -x "$GROK_LAUNCHER" ] && { printf '%s\n' "$GROK_LAUNCHER"; return 0; }
  command -v "$1" 2>/dev/null || echo ""
}

# grok_update -> rc of the installer. Sets GROK_DL (so the AFTER block can
# rotate the snapshot) and METHOD_NOTE. The snapshot is taken BEFORE the
# installer runs and rotated after, because only then is it known whether the
# version moved.
GROK_DL=""
grok_update() {
  local rc
  GROK_DL="$HOMEDIR/.grok/downloads"
  if [ -d "$GROK_DL" ]; then
    rm -rf "$GROK_DL.prev.tmp"
    cp -a "$GROK_DL" "$GROK_DL.prev.tmp" 2>>"$LOG" \
      || { log "grok: could not copy $GROK_DL — no rollback snapshot this run"; rm -rf "$GROK_DL.prev.tmp"; }
  fi
  run_logged "grok installer" env HOME="$HOMEDIR" bash -c \
    "${CLI_UPDATE_GROK_INSTALLER:-set -o pipefail; curl -fsSL https://x.ai/cli/install.sh | bash}"; rc=$?
  if [ $rc -ne 0 ]; then
    log "grok: installer FAILED (rc=$rc) — keeping what is installed"
    METHOD_NOTE="${METHOD_NOTE}installer-failed;"
  fi
  return $rc
}

# The DB side is optional at every step: a box mid-bootstrap has no client, a
# worker outage answers nothing, and neither may stop the update. Sourced
# before global.env is needed: the client reads HARNESS_SECRET from the env,
# and cron does not source it, so do it here (+u: an unbound reference inside
# the env file must not kill the updater — see extra-usage-track.sh).
set -a +u; . "$HENV/global.env" 2>/dev/null; set +a -u
# BH-10264: this lane's settings rows (CLI_UPDATE_MIN_FREE_MB), after the env
# file so a row wins. Fail-open, and no lane gate here: bin/update-runners.sh
# owns the off-switch, and this script also runs standalone and at bootstrap.
# shellcheck source=bin/lib/lane-gate.sh
. "$H/bin/lib/lane-gate.sh" 2>/dev/null && command -v lane_env_apply >/dev/null 2>&1 && lane_env_apply update-runners
JOBS_CLIENT="${CLI_UPDATE_JOBS_CLIENT:-$H/bin/jobs-client.sh}"
# shellcheck source=/dev/null
[ -f "$JOBS_CLIENT" ] && . "$JOBS_CLIENT" 2>/dev/null
# shellcheck source=bin/lib/claude-cli-pin.sh
[ -r "$HERE/lib/claude-cli-pin.sh" ] && . "$HERE/lib/claude-cli-pin.sh" 2>/dev/null

# BH-9911: the claude pin. PIN_MODE off | on | unknown; PIN_T the target.
PIN_MODE=off; PIN_T=""
case " $CLIS " in
  *" claude "*)
    if declare -F ccp_enabled >/dev/null 2>&1; then
      ccp_enabled 2>>"$LOG"
      case $? in
        0) PIN_T=$(ccp_target_version "$BOX" 2>>"$LOG")
           if [ -n "$PIN_T" ]; then PIN_MODE=on; log "claude: pin on, target $PIN_T"
           else PIN_MODE=unknown; log "claude: pin on but no target version resolved"; fi ;;
        2) PIN_MODE=unknown; log "claude: claude_cli.pin.enabled unreadable and last known on — claude is not updated this run" ;;
      esac
    fi ;;
esac

[ -s "$CSV" ] || echo "at,box,cli,version_before,version_after,method,ok,path,note" > "$CSV"

# --- BH-10264: the free-space gate ------------------------------------------
# free_mb_of <path> -> free MB of the filesystem that holds <path>; rc 1 when
# df cannot say.
free_mb_of() {
  local kb
  if [ -n "${CLI_UPDATE_FREE_KB:-}" ]; then kb="$CLI_UPDATE_FREE_KB"
  else kb=$(df -Pk -- "$1" 2>/dev/null | awk 'NR==2{print $4}'); fi
  case "$kb" in ''|*[!0-9]*) return 1 ;; esac
  echo $(( 10#$kb / 1024 ))
}
if [ -n "${CLI_UPDATE_HOME:-}" ]; then MIN_FREE="${CLI_UPDATE_MIN_FREE_MB:-0}"; else MIN_FREE="${CLI_UPDATE_MIN_FREE_MB:-3072}"; fi
case "$MIN_FREE" in
  ''|*[!0-9]*) log "CLI_UPDATE_MIN_FREE_MB is not a whole number ($MIN_FREE) — using 3072"; MIN_FREE=3072 ;;
  *) if [ "${#MIN_FREE}" -gt 9 ]; then log "CLI_UPDATE_MIN_FREE_MB is not a whole number ($MIN_FREE) — using 3072"; MIN_FREE=3072; else MIN_FREE=$((10#$MIN_FREE)); fi ;;
esac
REFUSED=0; REFUSE_NOTE=""
if [ "$MIN_FREE" -gt 0 ]; then
  FREE_MB=""
  for _p in "$NPM_PREFIX" "$HOMEDIR"; do
    if _f=$(free_mb_of "$_p"); then
      { [ -z "$FREE_MB" ] || [ "$_f" -lt "$FREE_MB" ]; } && FREE_MB="$_f"
    else
      log "free space of $_p is unknown (df gave nothing) — not counted"
    fi
  done
  if [ -z "$FREE_MB" ]; then
    log "free space unknown on every path — the update runs"
  elif [ "$FREE_MB" -lt "$MIN_FREE" ]; then
    REFUSED=1; REFUSE_NOTE="refused-low-disk free=${FREE_MB}MB min=${MIN_FREE}MB"
    log "REFUSED: ${FREE_MB} MB free, under the ${MIN_FREE} MB minimum — nothing is installed; every CLI keeps what it has"
  fi
fi

# ---------------------------------------------------------------------------
# candidates <cli> <pkg> -> lines "<version> <launcher-path> <resolved-path>"
#   every distinct install of the CLI on this box, deduped on the resolved
#   file. The launcher path is what a link should point at: the native
#   launcher (~/.local/bin/claude) is repointed by `claude install` itself, and
#   npm's bin entry is what npm rewrites on the next install — so a link at
#   either keeps following updates. Sorted newest first.
candidates() {
  local p r v seen=""
  while read -r _kind p; do
    [ -n "$p" ] || continue
    r=$(readlink -f "$p" 2>/dev/null) || continue
    case " $seen " in *" $r "*) continue ;; esac
    seen="$seen $r"
    v=$(cli_version_of "$p")
    echo "$v $p $r"
  done < <(candidates_raw "$1" "$2")
}
candidates_raw() {
  local cli="$1" pkg="$2" p d
  p="$HOMEDIR/.local/bin/$cli"; [ -x "$p" ] && echo "native $p"
  [ "$cli" = grok ] && [ -x "$GROK_LAUNCHER" ] && echo "native $GROK_LAUNCHER"
  for d in $NPM_PREFIXES; do
    [ -n "$pkg" ] && [ -d "$d/lib/node_modules/$pkg" ] && [ -x "$d/bin/$cli" ] && echo "npm $d/bin/$cli"
  done
  for d in $LINK_DIRS; do [ -x "$d/$cli" ] && echo "link $d/$cli"; done
  return 0
}

# best_of <candidate lines on stdin> -> "<version> <launcher> <resolved>" of the
# newest parseable candidate (first one wins a tie: two files of equal version
# are equivalent, and candidates_raw lists the native launcher first).
best_of() {
  local line best="" bv=""
  while read -r line; do
    [ -n "$line" ] || continue
    case "$line" in missing\ *) continue ;; esac
    if [ -z "$best" ] || cli_version_gt "${line%% *}" "$bv"; then best="$line"; bv="${line%% *}"; fi
  done
  [ -n "$best" ] && echo "$best"
}
# best_of_pinned <version> <candidate lines on stdin> -> the first candidate
# whose version is exactly <version> (BH-9911); nothing when none is.
best_of_pinned() {
  local want="$1" line
  while read -r line; do
    [ -n "$line" ] && [ "${line%% *}" = "$want" ] && { echo "$line"; return 0; }
  done
  return 1
}

# npm_update <pkg> [version] -> rc (0 = the live install was replaced by a
# working one); uses $CLI, sets METHOD_NOTE. BH-10264: npm installs into a
# STAGE prefix, never into the live one; npm_stage_swap moves it in only after
# the staged bin answers --version. --force ONLY after an EEXIST / ENOTEMPTY,
# which are npm's words for "something not mine is at the path I link" (the
# hand-made /usr/bin/codex on project-9) — a network or registry failure is
# retried by tomorrow's tick, never forced.
STAGE=""; ASIDE=""; LIVE_PKG=""; SWAP_PENDING=0
npm_update() { # npm_update <pkg> [version, default latest]
  local pkg="$1" ver="${2:-latest}" rc sv
  STAGE="$NPM_PREFIX/lib/.cli-update-stage-$CLI-$$"
  rm -rf "$STAGE"
  if ! mkdir -p "$STAGE" 2>>"$LOG"; then
    log "npm $pkg: cannot create the stage $STAGE — live install NOT touched"
    METHOD_NOTE="${METHOD_NOTE}stage-failed;"; STAGE=""; return 1
  fi
  run_logged "npm install -g --prefix $STAGE $pkg@$ver" npm install -g --prefix "$STAGE" "$pkg@$ver"; rc=$?
  if [ $rc -ne 0 ] && grep -qE 'EEXIST|ENOTEMPTY' <<<"$RUN_OUT"; then
    log "npm $pkg: EEXIST/ENOTEMPTY — retrying with --force"
    run_logged "npm install -g --force --prefix $STAGE $pkg@$ver" npm install -g --force --prefix "$STAGE" "$pkg@$ver"; rc=$?
    [ $rc -eq 0 ] && METHOD_NOTE="${METHOD_NOTE}npm-forced;"
  fi
  if [ $rc -ne 0 ]; then
    log "npm $pkg: staged install FAILED (rc=$rc) — live install NOT touched"
    METHOD_NOTE="${METHOD_NOTE}stage-failed;"
  else
    sv=$(cli_version_of "$STAGE/bin/$CLI")
    if [ "$sv" = missing ]; then
      log "npm $pkg: the staged $CLI does not answer --version (partial install) — live install NOT touched"
      METHOD_NOTE="${METHOD_NOTE}stage-no-version;"; rc=1
    else
      log "npm $pkg: staged $CLI answers $sv — swapping it in"
      npm_stage_swap "$pkg"; rc=$?
    fi
  fi
  rm -rf "$STAGE"; STAGE=""
  return $rc
}

# npm_stage_swap <pkg> -> rc 0 when the live package dir is the staged one AND
# the live bin answers --version. Any failure puts the old dir (and bin link)
# back. Both renames are inside <npm-prefix>/lib, one filesystem.
npm_stage_swap() {
  local pkg="$1" sp lp sreal t rel lb old_t="" bad v chk
  sp="$STAGE/lib/node_modules/$pkg"; lp="$NPM_PREFIX/lib/node_modules/$pkg"; lb="$NPM_PREFIX/bin/$CLI"
  [ -d "$sp" ] || { log "npm $pkg: no package dir in the stage"; METHOD_NOTE="${METHOD_NOTE}stage-no-version;"; return 1; }
  sreal=$(cd "$sp" && pwd -P)
  t=$(readlink -f "$STAGE/bin/$CLI" 2>/dev/null)
  case "$t" in
    "$sreal"/?*) rel="${t#"$sreal"/}" ;;
    *) log "npm $pkg: the staged bin does not point into the staged package (${t:-?}) — not swapped"
       METHOD_NOTE="${METHOD_NOTE}stage-no-version;"; return 1 ;;
  esac
  mkdir -p "${lp%/*}" 2>>"$LOG"
  ASIDE=""; LIVE_PKG="$lp"; SWAP_PENDING=1
  if [ -e "$lp" ]; then
    ASIDE="${lp%/*}/.${lp##*/}.prev-$$"
    rm -rf "$ASIDE"
    if ! mv "$lp" "$ASIDE" 2>>"$LOG"; then
      log "npm $pkg: could not move the live dir aside — not swapped"
      ASIDE=""; SWAP_PENDING=0; METHOD_NOTE="${METHOD_NOTE}swap-failed;"; return 1
    fi
    touch "$ASIDE" 2>/dev/null   # a rename keeps the old mtime: disk-clean-full must see this aside as new
  fi
  if [ -n "${CLI_UPDATE_TEST_PAUSE_SWAP:-}" ]; then : > "$CLI_UPDATE_TEST_PAUSE_SWAP"; sleep 20 & wait $!; fi
  if ! mv "$sp" "$lp" 2>>"$LOG"; then
    log "npm $pkg: could not move the staged dir in — old dir put back"
    if [ -n "$ASIDE" ]; then { [ -n "$pkg" ] && [ -n "$NPM_PREFIX" ] && [ "${lp##*/}" = "${pkg##*/}" ] && rm -rf -- "${lp:?}"; } 2>>"$LOG"; mv "$ASIDE" "$lp" 2>>"$LOG"; fi   # a half-moved $lp must go first, or mv nests the old dir inside it
    ASIDE=""; SWAP_PENDING=0; METHOD_NOTE="${METHOD_NOTE}swap-failed;"; return 1
  fi
  # The bin link, in npm's own relative form. A regular file there is someone's
  # deliberate install: left, and named (the relink rule).
  chk="$lp/$rel"
  if [ -L "$lb" ] || [ ! -e "$lb" ]; then
    old_t=$(readlink "$lb" 2>/dev/null)
    mkdir -p "${lb%/*}" 2>>"$LOG"
    ln -sfn "../lib/node_modules/$pkg/$rel" "$lb" 2>>"$LOG" && chk="$lb"
  else
    log "$CLI: $lb is a regular file — left as it is"; METHOD_NOTE="${METHOD_NOTE}stale-file $lb;"
  fi
  v=$(cli_version_of "$chk")
  if [ "$v" = missing ]; then
    log "npm $pkg: the live $CLI does not answer --version after the swap — rolled back"
    bad="${lp%/*}/.${lp##*/}.bad-$$"
    rm -rf "$bad"; mv "$lp" "$bad" 2>>"$LOG"
    if [ -n "$ASIDE" ]; then { [ -n "$pkg" ] && [ -n "$NPM_PREFIX" ] && [ "${lp##*/}" = "${pkg##*/}" ] && rm -rf -- "${lp:?}"; } 2>>"$LOG"; mv "$ASIDE" "$lp" 2>>"$LOG"; fi   # $lp must not exist, or mv nests the old dir inside it
    rm -rf "$bad"
    if [ -n "$old_t" ]; then ln -sfn "$old_t" "$lb" 2>>"$LOG"; elif [ -L "$lb" ]; then rm -f "$lb"; fi
    ASIDE=""; SWAP_PENDING=0; METHOD_NOTE="${METHOD_NOTE}swap-rolled-back;"; return 1
  fi
  SWAP_PENDING=0
  [ -n "$ASIDE" ] && rm -rf "$ASIDE"
  ASIDE=""
  log "npm $pkg: live $CLI answers $v after the swap"
  return 0
}

# A kill between the renames leaves the live dir aside, or a new dir that was
# never checked. Put the old one back; always drop the stage.
cu_cleanup() {
  if [ "$SWAP_PENDING" = 1 ] && [ -n "$ASIDE" ] && [ -e "$ASIDE" ] && [ -n "$LIVE_PKG" ]; then
    [ -e "$LIVE_PKG" ] && mv "$LIVE_PKG" "${LIVE_PKG%/*}/.${LIVE_PKG##*/}.bad-$$" 2>/dev/null
    mv "$ASIDE" "$LIVE_PKG" 2>/dev/null && log "interrupted mid-swap — put the old $LIVE_PKG back"
    rm -rf "${LIVE_PKG%/*}/.${LIVE_PKG##*/}.bad-$$"
  fi
  [ -n "$STAGE" ] && rm -rf "$STAGE"
}
trap cu_cleanup EXIT
trap 'exit 143' TERM; trap 'exit 130' INT; trap 'exit 129' HUP

# relink <cli> <best-version> <best-launcher> <best-resolved> [pin]
#   Every SYMLINK in LINK_DIRS that resolves to something older than the best
#   install is repointed at the best launcher, old link saved beside it. A
#   regular file is reported, never replaced — that is someone's deliberate
#   install and overwriting it is how the next incident starts. With `pin`
#   (BH-9911) the best install IS the pinned version, and a link whose version
#   is not exactly it — newer included — is repointed.
relink() {
  local cli="$1" bv="$2" bl="$3" br="$4" mode="${5:-}" d p v r
  for d in $LINK_DIRS; do
    p="$d/$cli"
    [ -e "$p" ] || [ -L "$p" ] || continue
    r=$(readlink -f "$p" 2>/dev/null || echo "")
    [ "$r" = "$br" ] && continue
    v=$(cli_version_of "$p")
    if [ "$mode" = pin ]; then [ "$v" = "$bv" ] && continue
    elif cli_version_ge "$v" "$bv"; then continue; fi
    if [ -L "$p" ]; then
      cp -P "$p" "$p.bak-$(date -u +%Y%m%d%H%M)" 2>/dev/null
      if ln -sfn "$bl" "$p" 2>>"$LOG"; then
        log "$cli: relinked $p ($v -> $bv, now -> $bl; old link backed up)"
        METHOD_NOTE="${METHOD_NOTE}relinked $p;"
      else
        log "$cli: could NOT relink $p (still $v; best is $bv at $bl)"
        METHOD_NOTE="${METHOD_NOTE}relink-failed $p;"
      fi
    else
      log "$cli: $p is a regular file at $v, $([ "$mode" = pin ] && echo "not the pin" || echo "older than") $bv at $bl — NOT touched (replace it by hand)"
      METHOD_NOTE="${METHOD_NOTE}stale-file $p=$v;"
    fi
  done
}

RC=0
for CLI in $CLIS; do
  PKG=$(pkg_for "$CLI")
  METHOD=""; METHOD_NOTE=""; GROK_DL=""
  AT=$(date -u '+%Y-%m-%dT%H:%M:%SZ')
  hash -r 2>/dev/null
  BEFORE_PATH=$(cli_path_of "$CLI")
  BEFORE=$(cli_version_of "${BEFORE_PATH:-/nonexistent}")
  log "$CLI: before $BEFORE at ${BEFORE_PATH:-<not on PATH>} -> $(readlink -f "${BEFORE_PATH:-/nonexistent}" 2>/dev/null || echo -)"

  # --- what installs exist -------------------------------------------------
  HAS_NATIVE=0; HAS_NPM=0
  NATIVE="$HOMEDIR/.local/bin/$CLI"
  [ "$CLI" = claude ] && [ -x "$NATIVE" ] && HAS_NATIVE=1
  [ "$CLI" = grok ] && [ -x "$GROK_LAUNCHER" ] && HAS_NATIVE=1
  for d in $NPM_PREFIXES; do [ -n "$PKG" ] && [ -d "$d/lib/node_modules/$PKG" ] && HAS_NPM=1; done
  # A PATH binary that lives under the native versions dir is a native install
  # even if the launcher is not where we expect it.
  case "$(readlink -f "${BEFORE_PATH:-/nonexistent}" 2>/dev/null)" in
    "$HOMEDIR"/.local/share/claude/*) HAS_NATIVE=1 ;;
    "$HOMEDIR"/.grok/downloads/*)     HAS_NATIVE=1 ;;
  esac

  # --- update each install ---------------------------------------------------
  # BH-9911: CTARGET is what claude installs: latest, or the pinned version.
  CTARGET=latest; [ "$CLI" = claude ] && [ "$PIN_MODE" = on ] && CTARGET="$PIN_T"
  if [ "$REFUSED" = 1 ]; then
    METHOD_NOTE="${METHOD_NOTE}${REFUSE_NOTE};"
  elif [ "$CLI" = claude ] && [ "$PIN_MODE" = unknown ]; then
    METHOD_NOTE="${METHOD_NOTE}pin-unknown;"
  elif [ "$CLI" = grok ]; then
    # One mechanism whether or not anything is installed: re-running the
    # installer IS the update, and on a box with no grok at all it is the
    # bootstrap (small, 2026-09-22). PKG is empty for grok, so the npm branch
    # below never fires for it.
    METHOD="${METHOD}native+"
    grok_update || true
  elif [ "$HAS_NATIVE" = 1 ]; then
    METHOD="${METHOD}native+"
    if [ -x "$NATIVE" ]; then NB="$NATIVE"; else NB="$BEFORE_PATH"; fi
    if run_logged "$NB install $CTARGET" "$NB" install "$CTARGET"; then :; else
      log "$CLI: native install $CTARGET FAILED (rc=$?) — see above"; METHOD_NOTE="${METHOD_NOTE}native-failed;"
    fi
  fi
  if [ "$REFUSED" = 1 ] || { [ "$CLI" = claude ] && [ "$PIN_MODE" = unknown ]; }; then
    :
  elif [ "$HAS_NPM" = 1 ] || { [ "$HAS_NATIVE" = 0 ] && [ -n "$PKG" ]; }; then
    # No install of any kind found: npm is the bootstrap path, so try it.
    [ "$HAS_NPM" = 1 ] || log "$CLI: no install found — bootstrapping through npm"
    METHOD="${METHOD}npm+"
    if [ -n "$PKG" ] && command -v npm >/dev/null 2>&1; then
      npm_update "$PKG" "$CTARGET" || { log "$CLI: npm update FAILED — keeping what is installed"; METHOD_NOTE="${METHOD_NOTE}npm-failed;"; }
    else
      log "$CLI: npm not available — cannot update the npm install"; METHOD_NOTE="${METHOD_NOTE}no-npm;"
    fi
  fi
  METHOD="${METHOD%+}"; [ -n "$METHOD" ] || METHOD=none

  # --- reconcile the links so every PATH sees the newest -------------------
  hash -r 2>/dev/null
  CANDS=$(candidates "$CLI" "$PKG")
  BEST=""; RLMODE=""
  if [ "$REFUSED" = 1 ]; then
    RLMODE=none
  elif [ "$CLI" = claude ] && [ "$PIN_MODE" = on ]; then
    # BH-9911: the links follow the install that IS the pin. No install at the
    # pin: no relink (the run ends off-pin below), only the no-PATH link.
    BEST=$(best_of_pinned "$CTARGET" <<<"$CANDS"); RLMODE=pin
    [ -n "$BEST" ] || { log "$CLI: no install is at the pin $CTARGET — links left as they are"; BEST=$(best_of <<<"$CANDS"); RLMODE=none; }
  elif [ "$CLI" = claude ] && [ "$PIN_MODE" = unknown ]; then
    RLMODE=none
  else
    BEST=$(best_of <<<"$CANDS")
  fi
  if [ -n "$BEST" ]; then
    read -r BV BL BR <<<"$BEST"
    log "$CLI: installs:$(printf '\n%s' "$CANDS" | sed 's/^/ /' | tr '\n' ' ')"
    [ "$RLMODE" = none ] || relink "$CLI" "$BV" "$BL" "$BR" "$RLMODE"
    # Nothing on PATH at all, but an install exists: give PATH one link, in the
    # first managed dir PATH actually contains, so the lanes can find it.
    hash -r 2>/dev/null
    if ! command -v "$CLI" >/dev/null 2>&1; then
      for d in $LINK_DIRS; do
        case ":$PATH:" in *":$d:"*) ;; *) continue ;; esac
        if ln -sfn "$BL" "$d/$CLI" 2>>"$LOG"; then
          log "$CLI: was not on PATH — linked $d/$CLI -> $BL"; METHOD_NOTE="${METHOD_NOTE}linked $d/$CLI;"
        fi
        break
      done
    fi
  fi

  # --- after -----------------------------------------------------------------
  hash -r 2>/dev/null
  AFTER_PATH=$(cli_path_of "$CLI")
  AFTER=$(cli_version_of "${AFTER_PATH:-/nonexistent}")
  # Retention, now that it is known whether anything moved. A run that changed
  # nothing must leave the real previous release alone.
  if [ "$CLI" = grok ] && [ -n "$GROK_DL" ]; then
    if [ "$AFTER" != "$BEFORE" ] && [ -d "$GROK_DL.prev.tmp" ]; then
      rm -rf "$GROK_DL.prev"
      if mv "$GROK_DL.prev.tmp" "$GROK_DL.prev" 2>>"$LOG"; then
        log "grok: previous release kept at $GROK_DL.prev — rollback: mv $GROK_DL.prev/grok-linux-x64 $GROK_DL/grok-linux-x64"
        METHOD_NOTE="${METHOD_NOTE}prev-kept;"
      fi
    fi
    rm -rf "$GROK_DL.prev.tmp"
  fi
  OK=1
  if [ "$AFTER" = missing ]; then OK=0; RC=1; log "$CLI: MISSING after update"
  elif [ "$CLI" = claude ] && [ "$PIN_MODE" = on ]; then
    # BH-9911: success is "ended on the pin", whichever way it moved.
    if [ "$AFTER" != "$CTARGET" ]; then
      OK=0; RC=1; METHOD_NOTE="${METHOD_NOTE}off-pin $AFTER want $CTARGET;"; log "$CLI: OFF the pin after update ($AFTER, want $CTARGET)"
    fi
  elif ! cli_version_ge "$AFTER" "$BEFORE"; then OK=0; RC=1; log "$CLI: WORSE after update ($BEFORE -> $AFTER)"
  fi
  # A newer install that PATH still does not resolve is worth a word even when
  # nothing got worse: it is exactly the split the check script alerts on.
  if [ "$RLMODE" != pin ] && [ "$RLMODE" != none ] && [ -n "${BV:-}" ] && [ "$AFTER" != missing ] && cli_version_gt "$BV" "$AFTER"; then
    METHOD_NOTE="${METHOD_NOTE}path-behind-best $BV@$BL;"
  fi
  NOTE=$(printf '%s' "$METHOD_NOTE" | tr -d ',\n' | sed 's/;$//')
  [ "$BEFORE" != "$AFTER" ] && log "$CLI: $BEFORE -> $AFTER ($METHOD)"
  echo "$AT,$BOX,$CLI,$BEFORE,$AFTER,$METHOD,$OK,${AFTER_PATH:-},$NOTE" >> "$CSV"
  echo "$CLI $BEFORE -> $AFTER method=$METHOD ok=$OK path=${AFTER_PATH:--} ${NOTE:+note=$NOTE}"
  if declare -F metric_cli_version >/dev/null 2>&1; then
    metric_cli_version "$BOX" "$CLI" "$BEFORE" "$AFTER" "$METHOD" "$OK" "$AT" "${AFTER_PATH:-}" "$NOTE" update \
      || log "$CLI: DB push skipped/failed (http=${JOBS_HTTP:-none}) — CSV row is the record"
  fi
  # BH-1517: hub-scoped — only the hub's view of "current" is the fleet's floor
  # for bin/fly-image-build.sh to pin against. Written only on a genuine success
  # (OK=1, AFTER present); a failed or WORSE update leaves the last good row.
  if [ "$OK" = 1 ] && [ "$AFTER" != missing ] && declare -F setting_set >/dev/null 2>&1 \
     && declare -F is_hub_box >/dev/null 2>&1 && is_hub_box "$(local_box_name)"; then
    SKEY=""
    case "$CLI" in claude) SKEY=cli.claude_code.version ;; codex) SKEY=cli.codex.version ;; esac
    if [ -n "$SKEY" ]; then
      setting_set "$SKEY" "$AFTER" "hub's current $CLI version (bin/cli-update.sh, BH-1517)" \
        || log "$CLI: setting $SKEY not written (worker unreachable or refused) — CSV is the record"
    fi
  fi
  unset BV BL BR SKEY RLMODE
done

# --- system tools: flyctl and gh (BH-6742) -----------------------------------
# A scratch box (CLI_UPDATE_HOME set, tests only) never reaches the real apt or
# a real flyctl unless it names CLI_UPDATE_SYS_TOOLS itself.
if [ -n "${CLI_UPDATE_HOME:-}" ]; then SYS_TOOLS="${CLI_UPDATE_SYS_TOOLS-}"; else SYS_TOOLS="${CLI_UPDATE_SYS_TOOLS-flyctl gh}"; fi
APT_ETC="${CLI_UPDATE_APT_ETC:-/etc/apt}"
GH_KEY_URL="${CLI_UPDATE_GH_KEY_URL:-https://cli.github.com/packages/githubcli-archive-keyring.gpg}"
GH_LIST="$APT_ETC/sources.list.d/github-cli.list"
GH_KEYRING="$APT_ETC/keyrings/githubcli-archive-keyring.gpg"

# sys_record <tool> <before> <after> <method> <path> <note> — the same CSV row,
# stdout line and DB push as a runner CLI. Sets RC=1 when it ended worse.
sys_record() {
  local tool="$1" before="$2" after="$3" method="$4" path="$5" note="$6" ok=1 at
  at=$(date -u '+%Y-%m-%dT%H:%M:%SZ')
  if [ "$after" = missing ]; then ok=0; RC=1; log "$tool: MISSING after update"
  elif ! cli_version_ge "$after" "$before"; then ok=0; RC=1; log "$tool: WORSE after update ($before -> $after)"
  fi
  note=$(printf '%s' "$note" | tr -d ',\n' | sed 's/;$//')
  [ "$before" != "$after" ] && log "$tool: $before -> $after ($method)"
  echo "$at,$BOX,$tool,$before,$after,$method,$ok,$path,$note" >> "$CSV"
  echo "$tool $before -> $after method=$method ok=$ok path=${path:--} ${note:+note=$note}"
  if declare -F metric_cli_version >/dev/null 2>&1; then
    metric_cli_version "$BOX" "$tool" "$before" "$after" "$method" "$ok" "$at" "$path" "$note" update \
      || log "$tool: DB push skipped/failed (http=${JOBS_HTTP:-none}) — CSV row is the record"
  fi
}

# flyctl_update — on a box that has flyctl. Keeps the previous binary.
flyctl_update() {
  local bin real before after note=""
  bin="$HOMEDIR/.fly/bin/flyctl"
  [ -x "$bin" ] || bin=$(command -v flyctl 2>/dev/null || command -v fly 2>/dev/null || true)
  [ -n "$bin" ] && [ -x "$bin" ] || { log "flyctl: not installed on this box — skipped"; return 0; }
  real=$(readlink -f "$bin" 2>/dev/null || echo "$bin")
  before=$(cli_version_of "$bin")
  rm -f "$real.prev.tmp"
  cp -p "$real" "$real.prev.tmp" 2>>"$LOG" || { log "flyctl: could not copy $real — no rollback copy, update skipped"; sys_record flyctl "$before" "$before" upgrade "$bin" "no-prev-copy;skipped"; return 0; }
  if ! run_logged "flyctl version upgrade" "$bin" version upgrade; then
    note="${note}upgrade-failed;"; log "flyctl: version upgrade FAILED — keeping what is installed"
  fi
  after=$(cli_version_of "$bin")
  if [ "$after" = missing ] || ! cli_version_ge "$after" "$before"; then
    if cp -p "$real.prev.tmp" "$real" 2>>"$LOG"; then
      log "flyctl: $after after the upgrade — restored the previous binary ($before)"
      note="${note}restored-prev;"; after=$(cli_version_of "$bin")
    fi
    rm -f "$real.prev.tmp"
  elif [ "$after" != "$before" ]; then
    mv -f "$real.prev.tmp" "$real.prev" 2>>"$LOG" && note="${note}prev-kept;" \
      && log "flyctl: previous $before kept at $real.prev — rollback: cp -p $real.prev $real"
  else
    rm -f "$real.prev.tmp"
  fi
  sys_record flyctl "$before" "$after" upgrade "$bin" "$note"
}

# gh_update — gh from GitHub's own apt repo. Needs apt-get and root.
gh_update() {
  local before after pkgv note="" bin
  command -v apt-get >/dev/null 2>&1 || { log "gh: no apt-get on this box — skipped"; return 0; }
  bin=$(command -v gh 2>/dev/null || true)
  before=$(cli_version_of "${bin:-/nonexistent}")
  pkgv=$(dpkg-query -W -f='${Version}' gh 2>/dev/null || true)
  if [ ! -s "$GH_LIST" ] || [ ! -s "$GH_KEYRING" ]; then
    mkdir -p "$APT_ETC/keyrings" "$APT_ETC/sources.list.d" 2>>"$LOG"
    if run_logged "curl $GH_KEY_URL" curl -fsSL -o "$GH_KEYRING.tmp" "$GH_KEY_URL" && [ -s "$GH_KEYRING.tmp" ]; then
      mv -f "$GH_KEYRING.tmp" "$GH_KEYRING" && chmod 644 "$GH_KEYRING"
      printf 'deb [arch=%s signed-by=%s] https://cli.github.com/packages stable main\n' \
        "$(dpkg --print-architecture 2>/dev/null || echo amd64)" "$GH_KEYRING" > "$GH_LIST"
      log "gh: added GitHub's apt repo ($GH_LIST)"; note="${note}repo-added;"
    else
      rm -f "$GH_KEYRING.tmp"
      log "gh: could not fetch GitHub's apt key — keeping what is installed"
      sys_record gh "$before" "$before" apt "${bin:-}" "key-fetch-failed"; return 0
    fi
  fi
  if run_logged "apt-get update (github-cli.list)" apt-get update -o "Dir::Etc::sourcelist=$GH_LIST" \
       -o Dir::Etc::sourceparts=- -o APT::Get::List-Cleanup=0; then
    run_logged "apt-get install gh" env DEBIAN_FRONTEND=noninteractive apt-get install -y -o Dpkg::Options::=--force-confold gh \
      || { note="${note}install-failed;"; log "gh: apt-get install FAILED — apt keeps the old package"; }
  else
    note="${note}apt-update-failed;"; log "gh: apt-get update of the GitHub list FAILED — keeping what is installed"
  fi
  hash -r 2>/dev/null; bin=$(command -v gh 2>/dev/null || true)
  after=$(cli_version_of "${bin:-/nonexistent}")
  if { [ "$after" = missing ] || ! cli_version_ge "$after" "$before"; } && [ -n "$pkgv" ]; then
    if run_logged "apt-get install gh=$pkgv" env DEBIAN_FRONTEND=noninteractive apt-get install -y --allow-downgrades "gh=$pkgv"; then
      note="${note}restored-prev;"; hash -r 2>/dev/null; bin=$(command -v gh 2>/dev/null || true)
      after=$(cli_version_of "${bin:-/nonexistent}")
    fi
  fi
  sys_record gh "$before" "$after" apt "${bin:-}" "$note"
}

if [ "$REFUSED" = 1 ] && [ -n "$SYS_TOOLS" ]; then
  log "system tools ($SYS_TOOLS) skipped: $REFUSE_NOTE"; SYS_TOOLS=""
fi
for TOOL in $SYS_TOOLS; do
  case "$TOOL" in
    flyctl) flyctl_update ;;
    gh)     gh_update ;;
    *)      log "unknown system tool '$TOOL' in CLI_UPDATE_SYS_TOOLS — skipped" ;;
  esac
done
exit "$RC"
