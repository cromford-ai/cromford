#!/bin/bash
# tests/disk-clean-full.bh-10264-test.sh — BH-10264: a disk-clean run that
# leaves the disk full raises ONE critical alert, and a new stage 0
# (bin/disk-clean-full.sh) frees the paths an operator had to free by hand.
#
# The incident (project-3-2, 2026-11-26): the 04:47Z disk-clean logged
# "100%->100%", freed nothing, and raised no critical alert.
#
# Against the REAL bin/disk-clean.sh and bin/disk-clean-full.sh, with a stub
# bin/lane-alert.sh that records argv, a scratch HARNESS_ROOT, real git
# worktrees, a stub /proc and a frozen clock:
#   A1  DISK_CLEAN_PCT=100, nothing to free: one critical lane-alert call, id
#       disk-clean-full-<host>, text holds 100%;
#   A2  95 alerts; then 94 resolves the open id; 94 with nothing open: no call;
#   A3  knob unset = 95 (94 is quiet); knob 101 reads as 95 with a log line;
#   A4  no lane-alert.sh: one log line, exit 0, summary line still written;
#   N1  a 5-day-old worktree's node_modules goes, the worktree stays;
#   N2  a 1-day-old worktree, a worktree a /proc cwd names, a symlinked
#       node_modules and the main checkout are kept; nm_freed_kb = N1's KB;
#   N3  claude versions: an old unused one goes; the launcher's target and a
#       2-day-old one stay;
#   N4  at 92% npm's _cacache goes whole; at 80% it stays;
#   N5  a 2-day-old .cli-update-stage-* goes; a .prev-* whose live dir is
#       missing stays;
#   N6  at 92% the transcripts pass runs live (a 20-day file goes) even with
#       TRANSCRIPTS_DRY_RUN=1; at 80% it stays.
# Run from anywhere: tests/disk-clean-full.bh-10264-test.sh   (exit 0 = all pass)
set -uo pipefail
. "$(dirname "$0")/lib/scratch.sh" || exit 1
DIR=$(cd "$(dirname "$0")/.." && pwd)
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); }
bad() { FAIL=$((FAIL+1)); echo "FAIL: $1"; }
command -v git >/dev/null || { echo "git missing — skipping"; exit 0; }
[ -f "$DIR/bin/disk-clean-full.sh" ] || { echo "FAIL: bin/disk-clean-full.sh does not exist"; exit 1; }
HOST=$(hostname -s 2>/dev/null || echo unknown)
NOW=1795000000
DAY=86400
age() { local s=$1; shift; touch -h -d "@$((NOW - s))" "$@"; }

HH="$T/h"
mkdir -p "$HH/logs" "$HH/state" "$T/fakebin"
scratch_install_closure bin/disk-clean.sh "$HH" >/dev/null || { echo "FAIL: cannot install bin/disk-clean.sh"; exit 1; }
scratch_install_closure bin/disk-clean-full.sh "$HH" >/dev/null || { echo "FAIL: cannot install bin/disk-clean-full.sh"; exit 1; }
scratch_install_closure bin/agent-transcripts-clean.sh "$HH" >/dev/null || { echo "FAIL: cannot install bin/agent-transcripts-clean.sh"; exit 1; }
stub_alert() {
  cat > "$HH/bin/lane-alert.sh" <<'SH'
#!/bin/bash
printf '%s\n' "$*" >> "$(dirname "$0")/../alert.calls"
SH
  chmod +x "$HH/bin/lane-alert.sh"
}
stub_alert
printf '#!/bin/bash\nprintf "%%s\\n" "npm $*" >> "%s/npm.calls"\n' "$T" > "$T/fakebin/npm"
printf '#!/bin/bash\nexit 1\n' > "$T/fakebin/pgrep"
printf '#!/bin/bash\nexit 1\n' > "$T/fakebin/crontab"
chmod +x "$T/fakebin/"*
LOG="$HH/logs/disk-clean.log"
calls() { grep -c . "$HH/alert.calls" 2>/dev/null || true; }

# dc <pct> [env...] — the production entry point, bin/disk-clean.sh
dc() {
  local p="$1"; shift
  env -u DISK_CLEAN_CRITICAL_PCT -u DISK_CLEAN_EMERGENCY_PCT -u TRANSCRIPTS_DRY_RUN PATH="$T/fakebin:$PATH" \
      HARNESS_ROOT="$HH" HARNESS="$HH" DISK_CLEAN_REPOS="$T/repos" DISK_CLEAN_NPM_DIR="$T/npmdir" \
      DISK_CLEAN_NOW="$NOW" DISK_CLEAN_PROC="$T/proc" BOX_HK_HOME="$T/home" BOX_HK_PROC="$T/proc" \
      BOX_HK_TMP="$T/emptytmp" CLI_UPDATE_NPM_PREFIXES="$T/npmprefix" DISK_CLEAN_PCT="$p" "$@" \
      bash "$HH/bin/disk-clean.sh" > "$T/dc.out" 2>&1; RC=$?
}
# full <pct> [env...] — stage 0 alone
full() {
  local p="$1"; shift
  env -u DISK_CLEAN_EMERGENCY_PCT -u TRANSCRIPTS_DRY_RUN -u WORKTREE_NODE_MODULES_STALE_D -u TOOL_DOWNLOAD_STALE_D \
      PATH="$T/fakebin:$PATH" HARNESS_ROOT="$HH" HARNESS="$HH" DISK_CLEAN_REPOS="$T/repos" \
      DISK_CLEAN_NPM_DIR="$T/npmdir" DISK_CLEAN_NOW="$NOW" DISK_CLEAN_PROC="$T/proc" \
      BOX_HK_HOME="$T/home" BOX_HK_PROC="$T/proc" CLI_UPDATE_NPM_PREFIXES="$T/npmprefix" "$@" \
      bash "$HH/bin/disk-clean-full.sh" "$p" > "$T/full.out" 2>&1; RC=$?
}
reset_world() {
  scratch_rm "$T/repos"; scratch_rm "$T/proc"; scratch_rm "$T/home"; scratch_rm "$T/npmdir"; scratch_rm "$T/npmprefix"
  mkdir -p "$T/repos" "$T/proc" "$T/home" "$T/npmdir" "$T/npmprefix/lib/node_modules" "$T/emptytmp"
  : > "$HH/alert.calls"; : > "$LOG"; rm -f "$HH/state/disk-clean-full/open"
}

# ══ A: the critical alert ════════════════════════════════════════════════════
reset_world
dc 100
[ "$RC" = 0 ] && ok || bad "A1 disk-clean exits 0 (rc=$RC)"
[ "$(calls)" = 1 ] && ok || bad "A1 one lane-alert call at 100% (got $(calls): $(cat "$HH/alert.calls"))"
grep -q -- "--severity critical --id disk-clean-full-$HOST disk-clean " "$HH/alert.calls" && ok || bad "A1 critical, id disk-clean-full-$HOST: $(cat "$HH/alert.calls")"
grep -q 'disk 100% after disk-clean (was 100%)' "$HH/alert.calls" && ok || bad "A1 text holds the measured 100%"
grep -q 'disk-clean: 100%->100%' "$LOG" && ok || bad "A1 the summary line keeps its shape"
reset_world
dc 95
grep -q -- '--severity critical' "$HH/alert.calls" && ok || bad "A2 95% alerts"
: > "$HH/alert.calls"
dc 94
[ "$(calls)" = 1 ] && grep -q -- "--resolve --id disk-clean-full-$HOST disk-clean" "$HH/alert.calls" && ok || bad "A2 94% resolves the open id: $(cat "$HH/alert.calls")"
grep -q -- '--severity critical' "$HH/alert.calls" && bad "A2 94% sends no critical" || ok
: > "$HH/alert.calls"
dc 94
[ "$(calls)" = 0 ] && ok || bad "A2 94% with nothing open makes no call (got $(cat "$HH/alert.calls"))"
reset_world
dc 94 DISK_CLEAN_CRITICAL_PCT=101
[ "$(calls)" = 0 ] && ok || bad "A3 knob 101 reads as 95: 94% is quiet"
grep -q "DISK_CLEAN_CRITICAL_PCT is not a whole number from 50 to 100 (101)" "$LOG" && ok || bad "A3 log line for the bad knob"
dc 95 DISK_CLEAN_CRITICAL_PCT=101
[ "$(calls)" = 1 ] && ok || bad "A3 knob 101 reads as 95: 95% alerts"
reset_world
dc 96 DISK_CLEAN_CRITICAL_PCT=97
[ "$(calls)" = 0 ] && ok || bad "A3 knob 97 moves the line"
reset_world
rm -f "$HH/bin/lane-alert.sh"
dc 100
[ "$RC" = 0 ] && ok || bad "A4 no lane-alert.sh: exit 0 (rc=$RC)"
grep -q 'lane-alert.sh missing' "$LOG" && ok || bad "A4 one log line"
grep -q 'disk-clean: 100%->100%' "$LOG" && ok || bad "A4 summary line still written"
stub_alert

# ══ N: stage 0 ═══════════════════════════════════════════════════════════════
reset_world
R="$T/repos/r"
git init -q "$R" && git -C "$R" -c user.email=t@t -c user.name=t commit -q --allow-empty -m init
mkdir -p "$R/node_modules/x"; head -c 40960 /dev/zero > "$R/node_modules/x/main.bin"
for w in old young held linked; do git -C "$R" worktree add -q "$T/wt-$w" -b "b-$w" 2>/dev/null; done
for w in old young held; do mkdir -p "$T/wt-$w/node_modules/p"; head -c 81920 /dev/zero > "$T/wt-$w/node_modules/p/f.bin"; done
mkdir -p "$T/elsewhere/p"; ln -s "$T/elsewhere" "$T/wt-linked/node_modules"
for w in old held linked; do find "$T/wt-$w" -maxdepth 1 -exec touch -h -d "@$((NOW - 5 * DAY))" {} +; done
find "$T/wt-young" -maxdepth 1 -exec touch -h -d "@$((NOW - 1 * DAY))" {} +
mkdir -p "$T/proc/4242"; ln -s "$T/wt-held/src" "$T/proc/4242/cwd"; printf 'bash\0' > "$T/proc/4242/cmdline"
OLD_KB=$(du -sk "$T/wt-old/node_modules" | cut -f1)
dc 80
[ ! -e "$T/wt-old/node_modules" ] && [ -d "$T/wt-old" ] && ok || bad "N1 the 5-day worktree's node_modules goes, the worktree stays"
[ -d "$T/wt-young/node_modules" ] && ok || bad "N2 a 1-day worktree is kept"
[ -d "$T/wt-held/node_modules" ] && ok || bad "N2 a worktree a /proc cwd names is kept"
[ -L "$T/wt-linked/node_modules" ] && [ -d "$T/elsewhere/p" ] && ok || bad "N2 a symlinked node_modules is never followed or removed"
[ -d "$R/node_modules/x" ] && ok || bad "N2 the main checkout's node_modules is kept"
grep -q "\[disk-clean-full\] pct=80 nm_removed=1 nm_freed_kb=$OLD_KB " "$LOG" && ok || bad "N2 nm_freed_kb is N1's measured $OLD_KB KB: $(grep disk-clean-full "$LOG")"
grep -q 'emergency=0' "$LOG" && ok || bad "N2 80% is no emergency"
# a cmdline that names the worktree also holds it
reset_world
git init -q "$R" && git -C "$R" -c user.email=t@t -c user.name=t commit -q --allow-empty -m init
git -C "$R" worktree add -q "$T/wt-cmd" -b b-cmd 2>/dev/null; mkdir -p "$T/wt-cmd/node_modules"
find "$T/wt-cmd" -maxdepth 1 -exec touch -h -d "@$((NOW - 5 * DAY))" {} +
mkdir -p "$T/proc/77"; printf 'npm\0test\0--prefix\0%s\0' "$T/wt-cmd" > "$T/proc/77/cmdline"
full 80
[ -d "$T/wt-cmd/node_modules" ] && ok || bad "N2 a worktree a cmdline names is kept"
full 80 WORKTREE_NODE_MODULES_STALE_D=0
grep -q 'WORKTREE_NODE_MODULES_STALE_D is not a whole number >= 1 (0)' "$LOG" && ok || bad "N2 a bad stale-days knob skips the part with a log line"

# N3: claude versions
reset_world
VD="$T/home/.local/share/claude/versions"; mkdir -p "$VD" "$T/home/.local/bin"
for v in 1.0.0 1.0.1 1.0.2; do head -c 20480 /dev/zero > "$VD/$v"; done
ln -s "$VD/1.0.1" "$T/home/.local/bin/claude"
age $((10 * DAY)) "$VD/1.0.0" "$VD/1.0.1"; age $((2 * DAY)) "$VD/1.0.2"
full 80
[ ! -e "$VD/1.0.0" ] && ok || bad "N3 an old unused version goes"
[ -e "$VD/1.0.1" ] && ok || bad "N3 the launcher's target stays"
[ -e "$VD/1.0.2" ] && ok || bad "N3 a 2-day-old version stays"
grep -q 'versions_removed=1 versions_freed_kb=20 ' "$LOG" && ok || bad "N3 counts: $(grep disk-clean-full "$LOG")"
# a running process's exe holds a version
reset_world; mkdir -p "$VD" "$T/home/.local/bin"
head -c 10 /dev/zero > "$VD/0.9.0"; age $((10 * DAY)) "$VD/0.9.0"
mkdir -p "$T/proc/99"; ln -s "$VD/0.9.0" "$T/proc/99/exe"
full 80
[ -e "$VD/0.9.0" ] && ok || bad "N3 a version a running process executes stays"
# HARNESS_TEST_SANDBOX with no BOX_HK_HOME skips $HOME parts
reset_world; mkdir -p "$VD"; head -c 10 /dev/zero > "$VD/0.1.0"; age $((10 * DAY)) "$VD/0.1.0"
env -u BOX_HK_HOME -u DISK_CLEAN_EMERGENCY_PCT PATH="$T/fakebin:$PATH" HOME="$T/home" HARNESS_TEST_SANDBOX=1 \
    HARNESS_ROOT="$HH" HARNESS="$HH" DISK_CLEAN_REPOS="$T/repos" DISK_CLEAN_NPM_DIR="$T/npmdir" DISK_CLEAN_NOW="$NOW" \
    DISK_CLEAN_PROC="$T/proc" CLI_UPDATE_NPM_PREFIXES="$T/npmprefix" bash "$HH/bin/disk-clean-full.sh" 80 >/dev/null 2>&1
[ -e "$VD/0.1.0" ] && ok || bad "N3 a sandboxed run with no BOX_HK_HOME never touches \$HOME"

# N4: emergency npm _cacache
reset_world
mkdir -p "$T/npmdir/_cacache/content"; head -c 30720 /dev/zero > "$T/npmdir/_cacache/content/a"
full 80
[ -d "$T/npmdir/_cacache" ] && ok || bad "N4 at 80% _cacache stays"
CC_KB=$(du -sk "$T/npmdir/_cacache" | cut -f1)
full 92
[ ! -e "$T/npmdir/_cacache" ] && ok || bad "N4 at 92% _cacache goes whole"
grep -q "cacache_freed_kb=$CC_KB emergency=1" "$LOG" && ok || bad "N4 counts ($CC_KB KB measured): $(grep disk-clean-full "$LOG" | tail -1)"
# an npm process running keeps it
mkdir -p "$T/npmdir/_cacache/content"; head -c 100 /dev/zero > "$T/npmdir/_cacache/content/a"
mkdir -p "$T/proc/55"; printf '/usr/bin/node\0/usr/lib/node_modules/npm/bin/npm-cli.js\0install\0' > "$T/proc/55/cmdline"
full 92
[ -d "$T/npmdir/_cacache" ] && ok || bad "N4 an npm process running keeps _cacache"
rm -rf "$T/proc/55"
full 92 DISK_CLEAN_EMERGENCY_PCT=95
[ -d "$T/npmdir/_cacache" ] && ok || bad "N4 DISK_CLEAN_EMERGENCY_PCT=95 moves the line"

# N5: cli-update leftovers
reset_world
L="$T/npmprefix/lib"; mkdir -p "$L/.cli-update-stage-claude-111/lib" "$L/.cli-update-stage-codex-222" "$L/node_modules/@openai/.codex.prev-333" \
  "$L/node_modules/@anthropic-ai/.claude-code.prev-444" "$L/node_modules/@anthropic-ai/claude-code"
age $((2 * DAY)) "$L/.cli-update-stage-claude-111" "$L/node_modules/@openai/.codex.prev-333" "$L/node_modules/@anthropic-ai/.claude-code.prev-444"
age 3600 "$L/.cli-update-stage-codex-222"
full 80
[ ! -e "$L/.cli-update-stage-claude-111" ] && ok || bad "N5 a 2-day stage dir goes"
[ -d "$L/.cli-update-stage-codex-222" ] && ok || bad "N5 a 1-hour stage dir stays (a run may own it)"
[ -d "$L/node_modules/@openai/.codex.prev-333" ] && ok || bad "N5 a .prev-* whose live dir is missing stays"
[ ! -e "$L/node_modules/@anthropic-ai/.claude-code.prev-444" ] && ok || bad "N5 a 2-day .prev-* with its live dir present goes"
grep -q 'stage_leftovers=2 ' "$LOG" && ok || bad "N5 counts: $(grep disk-clean-full "$LOG")"

# N6: the emergency transcripts pass
reset_world
P="$T/home/.claude/projects/p"; mkdir -p "$P"; echo x > "$P/old.jsonl"; age $((20 * DAY)) "$P/old.jsonl"
full 80 TRANSCRIPTS_DRY_RUN=1
[ -f "$P/old.jsonl" ] && ok || bad "N6 at 80% no live transcripts pass"
full 92 TRANSCRIPTS_DRY_RUN=1
[ ! -e "$P/old.jsonl" ] && ok || bad "N6 at 92% the transcripts pass runs live"
grep -q '\[agent-transcripts\] agent-transcripts: removed_files=1' "$LOG" && ok || bad "N6 the transcripts stage logged its live line"

echo "disk-clean-full.bh-10264: $PASS passed, $FAIL failed"
[ "$FAIL" = 0 ]
