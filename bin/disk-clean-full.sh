#!/bin/bash
# bin/disk-clean-full.sh [pct] — stage 0 of the daily disk-clean lane
# (bin/disk-clean.sh runs it FIRST, before the stages that write temp files, so
# a 100% disk gets space back before they need it). BH-10264.
#
# The incident (project-3-2, 2026-11-26): the root disk reached 100%, disk-clean
# logged "100%->100%" and freed nothing. An operator freed space by hand from
# these places, so this stage frees the same ones:
#   1. <worktree>/node_modules of each stale lane worktree: every `git worktree
#      list` entry of every repo under $REPOS except the main checkout, when
#      nothing at the worktree top (node_modules aside) changed for
#      WORKTREE_NODE_MODULES_STALE_D days (default 3) and no process cwd or
#      cmdline names the worktree. Only the literal <worktree>/node_modules, and
#      never a symlink. The worktree itself stays (stage 3 judges it).
#   2. old tool downloads: a Claude native version file or dir under
#      $HOME/.local/share/claude/versions older than TOOL_DOWNLOAD_STALE_D days
#      (default 7) that no launcher or link resolves to, that no running process
#      executes, and that is not the newest one.
#   3. bin/cli-update.sh scratch a killed run left under an npm prefix:
#      lib/.cli-update-stage-* and lib/node_modules/**/.<pkg>.prev-* older than
#      CLI_UPDATE_LEFTOVER_STALE_H hours (default 24). A .prev-* dir whose live
#      package dir is missing is KEPT: it is the only copy (cli-update's next
#      run or a person moves it back).
#   4. EMERGENCY, when the disk is at or over DISK_CLEAN_EMERGENCY_PCT (default
#      90): npm's _cacache whole, whatever its size, when no npm process runs;
#      and bin/agent-transcripts-clean.sh once with --live (it still keeps
#      CLAUDE_TRANSCRIPT_KEEP_DAYS days, every memory/ dir and every open file).
# Codex session files already age out in stage 9 (AGENT_SESSION_KEEP_DAYS,
# bin/box-housekeeping.sh).
#
# Each count moves only after `[ ! -e ]` proved the removal; the KB is read
# before it. A knob that is not a whole number skips its part with a log line,
# never a guess. One summary line:
#   [disk-clean-full] pct=<n> nm_removed=<n> nm_freed_kb=<k> versions_removed=<n>
#   versions_freed_kb=<k> stage_leftovers=<n> cacache_freed_kb=<k> emergency=<0|1>
# Always exits 0.
#
# Off: flags/lane-off-disk-clean. Knobs are disk-clean rows
# (catalog/lanes.d/disk-clean.knobs.d/).
# Test seams (every default is the live path): HARNESS_ROOT, DISK_CLEAN_REPOS,
# DISK_CLEAN_NPM_DIR, DISK_CLEAN_NOW, DISK_CLEAN_PROC, BOX_HK_HOME,
# DISK_CLEAN_PCT, CLI_UPDATE_NPM_PREFIXES. With no BOX_HK_HOME, the $HOME parts
# (2 and the transcripts pass) run only on the live harness root /root/harness
# and never under HARNESS_TEST_SANDBOX=1, so a suite on a scratch root never
# reads the real $HOME.
set -u
H="${HARNESS_ROOT:-${HARNESS:-/root/harness}}"
REPOS="${DISK_CLEAN_REPOS:-/root/repos}"
NPM_DIR="${DISK_CLEAN_NPM_DIR:-/root/.npm}"
NOW_S="${DISK_CLEAN_NOW:-$(date +%s)}"
PROC="${DISK_CLEAN_PROC:-/proc}"
HK_HOME="${BOX_HK_HOME:-}"
if [ -z "$HK_HOME" ] && [ "${HARNESS_TEST_SANDBOX:-}" != 1 ] && [ "$H" = /root/harness ]; then HK_HOME="${HOME:-/root}"; fi

# shellcheck disable=SC1091
. "$H/bin/lib/env-path.sh" 2>/dev/null || harness_env_dir() { printf '%s/env\n' "$H"; }
HENV=$(harness_env_dir "$H")
# Same lane gate and knob order as bin/disk-clean.sh: rows, then env/global.env,
# then the rows again so the box's env file cannot shadow a settings row.
# shellcheck disable=SC1091
. "$H/bin/lib/lane-gate.sh" 2>/dev/null || true
command -v lane_gate_or_exit >/dev/null 2>&1 && lane_gate_or_exit disk-clean
command -v lane_env_apply    >/dev/null 2>&1 && lane_env_apply    disk-clean
if [ -f "$HENV/global.env" ]; then
  set -a
  # shellcheck disable=SC1090,SC1091
  . "$HENV/global.env" 2>/dev/null
  set +a
fi
command -v lane_env_apply    >/dev/null 2>&1 && lane_env_apply    disk-clean

LOG="$H/logs/disk-clean.log"
NOW=$(date -u -d "@$NOW_S" +%Y-%m-%dT%H:%M:%SZ 2>/dev/null)
mkdir -p "$H/logs" 2>/dev/null
say() { printf '%s [disk-clean-full] %s\n' "$NOW" "$*" >> "$LOG"; }

PCT="${1:-${DISK_CLEAN_PCT:-$(df --output=pcent / 2>/dev/null | tail -1 | tr -dc 0-9)}}"
case "$PCT" in ''|*[!0-9]*) PCT=0 ;; esac

# knob_whole <NAME> <value> <min> [max] -> the number, or nothing + a log line.
knob_whole() {
  local n="$1" v="$2" lo="$3" hi="${4:-}"
  case "$v" in ''|*[!0-9]*) say "$n is not a whole number >= $lo${hi:+ and <= $hi} ($v) - its part is skipped"; return 1 ;; esac
  if [ "${#v}" -gt 6 ] || [ "$((10#$v))" -lt "$lo" ] || { [ -n "$hi" ] && [ "$((10#$v))" -gt "$hi" ]; }; then
    say "$n is not a whole number >= $lo${hi:+ and <= $hi} ($v) - its part is skipped"; return 1
  fi
  echo "$((10#$v))"
}
kb_of() { local k; k=$(du -sk -- "$1" 2>/dev/null | cut -f1); case "$k" in ''|*[!0-9]*) echo 0 ;; *) echo "$k" ;; esac; }

# One /proc pass: every cwd, every exe, every cmdline (NUL -> space).
CWDS=""; EXES=""; CMDS=""
for pd in "$PROC"/[0-9]*; do
  [ -d "$pd" ] || continue
  l=$(readlink "$pd/cwd" 2>/dev/null) && CWDS="$CWDS$l"$'\n'
  l=$(readlink "$pd/exe" 2>/dev/null) && EXES="$EXES$l"$'\n'
  [ -r "$pd/cmdline" ] && CMDS="$CMDS$(tr '\0' ' ' < "$pd/cmdline" 2>/dev/null)"$'\n'
done
# held <path> -> rc 0 when a process cwd is it or under it, or a cmdline names it.
held() {
  local p="$1" c
  while IFS= read -r c; do
    [ -n "$c" ] || continue
    case "$c" in "$p"|"$p"/*) return 0 ;; esac
  done <<<"$CWDS"
  grep -qF -- "$p" <<<"$CMDS"
}

# ── 1. node_modules of stale lane worktrees ─────────────────────────────────
nm_removed=0; nm_freed_kb=0
if NM_D=$(knob_whole WORKTREE_NODE_MODULES_STALE_D "${WORKTREE_NODE_MODULES_STALE_D:-3}" 1); then
  NM_CUT=$((NOW_S - NM_D * 86400))
  for repo in "$REPOS"/*/; do
    [ -d "$repo/.git" ] || continue
    while IFS= read -r wt; do
      [ -n "$wt" ] && [ "$wt" != "${repo%/}" ] && [ -d "$wt" ] || continue
      [ -d "$wt/.git" ] && continue                      # a main checkout, never a lane worktree
      nm="$wt/node_modules"
      [ -d "$nm" ] && [ ! -L "$nm" ] || continue
      [ -n "$(find "$wt" -maxdepth 1 ! -name node_modules -newermt "@$NM_CUT" -print -quit 2>/dev/null)" ] && continue
      held "$wt" && continue
      kb=$(kb_of "$nm")
      rm -rf -- "$nm" 2>/dev/null
      if [ ! -e "$nm" ]; then
        nm_removed=$((nm_removed + 1)); nm_freed_kb=$((nm_freed_kb + kb))
      else
        say "kept: $nm could not be removed"
      fi
    done < <(git -C "$repo" worktree list --porcelain 2>/dev/null | awk '/^worktree /{sub(/^worktree /, ""); print}')
  done
fi

# ── 2. old Claude native versions ───────────────────────────────────────────
versions_removed=0; versions_freed_kb=0
VD="${HK_HOME:+$HK_HOME/.local/share/claude/versions}"
if [ -n "$VD" ] && [ -d "$VD" ] && [ ! -L "$VD" ] && TD=$(knob_whole TOOL_DOWNLOAD_STALE_D "${TOOL_DOWNLOAD_STALE_D:-7}" 1); then
  TD_CUT=$((NOW_S - TD * 86400))
  INUSE=""
  for l in "$HK_HOME/.local/bin/claude" /usr/local/bin/claude /usr/bin/claude "$(command -v claude 2>/dev/null)"; do
    [ -n "$l" ] && [ -e "$l" ] && INUSE="$INUSE$(readlink -f -- "$l" 2>/dev/null)"$'\n'
  done
  NEWEST=$(find "$VD" -mindepth 1 -maxdepth 1 ! -type l -printf '%T@ %p\n' 2>/dev/null | sort -n | tail -1 | cut -d' ' -f2-)
  while IFS= read -r rec; do
    mt="${rec%%.*}"; v="${rec#* }"
    case "$mt" in ''|*[!0-9]*) continue ;; esac
    [ "$mt" -lt "$TD_CUT" ] || continue
    [ "$v" = "$NEWEST" ] && continue
    vr=$(readlink -f -- "$v" 2>/dev/null || echo "$v")
    in_use=0
    while IFS= read -r u; do
      [ -n "$u" ] || continue
      case "$u" in "$vr"|"$vr"/*) in_use=1; break ;; esac
    done <<<"$INUSE$EXES"
    [ "$in_use" = 1 ] && continue
    kb=$(kb_of "$v")
    rm -rf -- "$v" 2>/dev/null
    if [ ! -e "$v" ]; then versions_removed=$((versions_removed + 1)); versions_freed_kb=$((versions_freed_kb + kb))
    else say "kept: $v could not be removed"; fi
  done < <(find "$VD" -mindepth 1 -maxdepth 1 ! -type l -printf '%T@ %p\n' 2>/dev/null)
fi

# ── 3. bin/cli-update.sh leftovers ──────────────────────────────────────────
stage_leftovers=0
if LH=$(knob_whole CLI_UPDATE_LEFTOVER_STALE_H "${CLI_UPDATE_LEFTOVER_STALE_H:-24}" 1); then
  LO_CUT=$((NOW_S - LH * 3600))
  PFXS="${CLI_UPDATE_NPM_PREFIXES:-$(npm prefix -g 2>/dev/null) /usr/local /usr}"
  seen=" "
  for pf in $PFXS; do
    [ -d "$pf/lib" ] || continue
    case "$seen" in *" $pf "*) continue ;; esac; seen="$seen$pf "
    while IFS= read -r rec; do
      mt="${rec%%.*}"; d="${rec#* }"
      case "$mt" in ''|*[!0-9]*) continue ;; esac
      [ "$mt" -lt "$LO_CUT" ] || continue
      case "${d##*/}" in
        .*.prev-*)
          b="${d##*/}"; b="${b#.}"; live="${d%/*}/${b%.prev-*}"
          if [ ! -e "$live" ]; then say "kept: $d - its live dir $live is missing, so it is the only copy"; continue; fi ;;
      esac
      rm -rf -- "$d" 2>/dev/null
      if [ ! -e "$d" ]; then stage_leftovers=$((stage_leftovers + 1)); else say "kept: $d could not be removed"; fi
    done < <( find "$pf/lib" -mindepth 1 -maxdepth 1 -type d -name '.cli-update-stage-*' -printf '%T@ %p\n' 2>/dev/null
              find "$pf/lib/node_modules" -mindepth 1 -maxdepth 2 -type d \( -name '.*.prev-*' -o -name '.*.bad-*' \) -printf '%T@ %p\n' 2>/dev/null )
  done
fi

# ── 4. emergency ────────────────────────────────────────────────────────────
cacache_freed_kb=0; emergency=0
if EM=$(knob_whole DISK_CLEAN_EMERGENCY_PCT "${DISK_CLEAN_EMERGENCY_PCT:-90}" 50 100) && [ "$PCT" -ge "$EM" ]; then
  emergency=1
  CC="$NPM_DIR/_cacache"
  if [ -d "$CC" ] && [ ! -L "$CC" ]; then
    if grep -qE '(^|/)npm( |$)|npm-cli\.js' <<<"$CMDS"; then
      say "emergency: $CC kept - an npm process is running"
    else
      kb=$(kb_of "$CC")
      rm -rf -- "$CC" 2>/dev/null
      if [ ! -e "$CC" ]; then cacache_freed_kb=$kb; else say "kept: $CC could not be removed"; fi
    fi
  fi
  if [ -n "$HK_HOME" ] && [ -x "$H/bin/agent-transcripts-clean.sh" ]; then
    HARNESS_ROOT="$H" BOX_HK_HOME="$HK_HOME" "$H/bin/agent-transcripts-clean.sh" --live >/dev/null 2>&1 \
      || say "agent-transcripts --live exited rc=$?"
  fi
fi

say "pct=$PCT nm_removed=$nm_removed nm_freed_kb=$nm_freed_kb versions_removed=$versions_removed versions_freed_kb=$versions_freed_kb stage_leftovers=$stage_leftovers cacache_freed_kb=$cacache_freed_kb emergency=$emergency"
exit 0
