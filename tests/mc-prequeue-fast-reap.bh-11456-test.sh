#!/bin/bash
# tests/mc-prequeue-fast-reap.bh-11456-test.sh — BH-11456: the prequeue fast
# lint run (pq_fastlint, bin/lib/mc-prequeue.d/fast-lints.sh) must not leave a
# process behind that holds the conductor's per-PR lock.
#
# The conductor's PR worker holds the per-PR lock on fd 9 while pq_gate runs
# the hook. Before this fix the runner and every item inherited fd 9, and an
# item that left a background process (a fixture server) kept the lock held
# for days, with cwd `<w>/repo (deleted)`.
#
# Each case takes the lock on fd 9 (the worker's shape), calls the REAL
# pq_fastlint with a one-item catalog, closes its own fd 9, and checks:
#   F1  the item has no fd on the held lock
#   R1  an rc 0 item leaves `sleep 300 &`: the lock is free, the sleep is gone,
#       the word is green, one PREQUEUE_FAST_LINT_REAP killed=1 line with the
#       item's own session id
#   R2  the same with exit 1 (red): word `red tests/r2-test.sh`, sleep gone
#   R3  a TERM to the run's wrapper while an item sleeps (the call bound's
#       kill): sleep gone, lock free, `none could-not-run`, <w> removed
#   R4  an item killed by the runner's budget leaves a `setsid sleep` (its own
#       session, cwd <w>/repo): gone (the cwd sweep)
#   R5  a process of the run uid with cwd <w>-other (a near miss): still alive
#   R6  a leftover that left <w> (`cd /`) but stays in the run's session: gone
#       (the session match; the cwd sweep cannot see it)
#   X1  _pq_fl_reap with a junk session file: session=none, the cwd match dies
#   X2  a session file that holds 1: ignored (session=none)
#   X3  _pq_fl_reap never kills the shell that runs it ($$ / $BASHPID)
#   H9  no gh, gh_rest, curl or mergify call
#
# Real git, a local origin, no network. As root the items run as nobody
# (setpriv); as any other user the snapshot lib's setpriv steps are replaced by
# a run as this user, the shape of tests/mc-prequeue-fast-lints.bh-8473-test.sh.
# Run from anywhere: HARNESS_TEST_SANDBOX=1 bash tests/mc-prequeue-fast-reap.bh-11456-test.sh
set -uo pipefail
. "$(dirname "$0")/lib/scratch.sh" || exit 1
. "$(dirname "$0")/lib/wait-for.sh" || exit 1
DIR=$(cd "$(dirname "$0")/.." && pwd)
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); }
bad() { FAIL=$((FAIL+1)); echo "FAIL: $1"; }
for c in jq git flock setsid; do command -v "$c" >/dev/null || { echo "$c missing — skipping"; exit 0; }; done
[ -d /proc/self/fd ] || { echo "/proc missing — skipping"; exit 0; }

chmod 711 "$T"
PD="$T/pids"; mkdir -p "$PD"; chmod 1777 "$PD"
# Every pid a case writes is killed at exit, whatever the outcome.
_reap_test_cleanup() {
  local f p
  for f in "$PD"/*; do [ -f "$f" ] || continue; read -r p < "$f" 2>/dev/null; [[ "$p" =~ ^[0-9]+$ ]] && kill -9 "$p" 2>/dev/null; done
  __scratch_exit_trap
}
trap _reap_test_cleanup EXIT

if [ "$(id -u)" = 0 ]; then RUNAS=(setpriv --reuid nobody --regid nogroup --clear-groups); RUID=$(id -u nobody)
else RUNAS=(); RUID=$(id -u); fi

SLUG=o/r; NUM=31; GHURL="https://github.com/$SLUG.git"
O="$T/origin.git"; W="$T/work"; CL="$T/clone"
export GIT_CONFIG_GLOBAL="$T/gitconfig" GIT_CONFIG_NOSYSTEM=1
git config --global user.email t@example.invalid
git config --global user.name t
git config --global init.defaultBranch main
git config --global commit.gpgsign false
git config --global protocol.file.allow always
git config --global "url.$O.insteadOf" "$GHURL"
export MC_STATE_DIR="$T/state" MC_H="$T/h"
LOG="$T/log"; CALLS="$T/vendor-calls"; : > "$CALLS"; chmod 666 "$CALLS"
mkdir -p "$T/locks"; LK="$T/locks/merge-conductor-o_r-fastreap11456.lock"; : > "$LK"

mkdir -p "$T/fakebin"; chmod 755 "$T/fakebin"
# The items and RUNAS holders run as nobody, which cannot read a /root checkout
# (mode 700): exec a copy of wf-hold in $T, the same fix as c62ed1a9 (BH-10689).
WFH="$T/fakebin/wf-hold"
cp "$WF_HOLD" "$WFH" && chmod 755 "$WFH" || { echo "FAIL: cannot copy wf-hold to $WFH"; exit 1; }
for v in gh curl mergify; do
  printf '#!/bin/bash\necho "%s $*" >> "%s"\nexit 97\n' "$v" "$CALLS" > "$T/fakebin/$v"; chmod 755 "$T/fakebin/$v"
done
export PATH="$T/fakebin:$PATH"

mkdir -p "$MC_H/catalog" "$MC_H/tmp"; chmod 711 "$MC_H" "$MC_H/tmp"
scratch_install_closure bin/prequeue-fast-lints.sh "$MC_H" >/dev/null || bad "setup: cannot install bin/prequeue-fast-lints.sh"
# One catalog row per case; FL_SET picks one. Items write their pids to $PD.
{
  printf '%s\t%s\t%s\t%s\n' f1 "for x in /proc/\$\$/fd/*; do readlink \"\$x\"; done > $PD/fds; exit 0" tests/f1-test.sh 'fixture: list the fds'
  printf '%s\t%s\t%s\t%s\n' r1 "\"$WFH\" 300 & echo \$! > $PD/r1; exit 0" tests/r1-test.sh 'fixture: green, leaves a sleep'
  printf '%s\t%s\t%s\t%s\n' r2 "\"$WFH\" 300 & echo \$! > $PD/r2; exit 1" tests/r2-test.sh 'fixture: red, leaves a sleep'
  printf '%s\t%s\t%s\t%s\n' r3 "\"$WFH\" 300 & echo \$! > $PD/r3; \"$WFH\" 60" tests/r3-test.sh 'fixture: still running at the TERM'
  printf '%s\t%s\t%s\t%s\n' r4 "setsid \"$WFH\" 300 & echo \$! > $PD/r4; \"$WFH\" 60" tests/r4-test.sh 'fixture: killed by the budget, a setsid child'
  printf '%s\t%s\t%s\t%s\n' r6 "(cd / && exec \"$WFH\" 300) & echo \$! > $PD/r6; exit 0" tests/r6-test.sh 'fixture: a leftover outside <w>'
  printf '%s\t%s\t%s\t%s\n' sess "read -r st < /proc/\$\$/stat; set -- \${st##*) }; echo \$4 > $PD/sess; exit 0" tests/sess-test.sh 'fixture: the item session id'
} > "$MC_H/catalog/prequeue-fast-lints.tsv"

. "$DIR/bin/lib/mc-prequeue.sh" || { echo "FAIL: cannot source bin/lib/mc-prequeue.sh"; exit 1; }

if [ "$(id -u)" != 0 ]; then
  . "$DIR/bin/lib/rules-pack-snapshot.sh" || exit 1
  rp_snapshot_probe() { return 0; }
  rp_snapshot_reachable() { [ -d "$1" ]; }
  chown() { return 0; }
  rp_snapshot_run() {
    local dir="$1" w; shift; w=$(dirname "$dir")
    ( cd "$dir" 2>/dev/null || exit 125
      env -i PATH="$PATH" HOME="$w/home" TMPDIR="$w/tmp" LANG=C.UTF-8 LC_ALL=C.UTF-8 HARNESS_TEST_SANDBOX=1 \
        RATCHET_BASE="${RATCHET_BASE:-origin/main}" TI_BASE="${TI_BASE:-origin/main}" "$@" )
  }
fi

mc_rest_var() { printf -v "$1" '{"sha":"%s"}' "$MAINSHA"; }
gh_rest() { echo "gh_rest $*" >> "$CALLS"; return 97; }
mc_log() { echo "$*" >> "$LOG"; }
mc_attempt_has() { return 1; }
mc_attempt_put() { :; }
mc_alert() { echo "alert $*" >> "$LOG"; }
mc_git_locked() { shift; "$@"; }
mc_funnel_repo() { MC_REMOTE="$O"; MC_FUNNEL_WT="$CL"; return 0; }
mc_git_auth_clear() { return 0; }
mc_merge_tree_fetch() {
  git -C "$1" -c credential.helper= fetch -q --no-tags "$2" '+refs/heads/main:refs/remotes/origin/main' '+refs/heads/*:refs/remotes/origin/*' >/dev/null 2>&1 \
    || { printf 'origin/main could not be fetched'; return 1; }
  git -C "$1" cat-file -e "$3^{commit}" 2>/dev/null || { printf 'the head is not in the clone'; return 1; }
}
# No knob row is set for the reap grace: the code fallback applies (R1).
lane_knob() {
  case "$2" in
    MC_PREQUEUE_FAST_LINTS_SET) printf '%s' "${FL_SET:-}" ;;
    MC_PREQUEUE_FAST_LINTS_BUDGET_S) printf '%s' "${FL_BUDGET:-}" ;;
  esac; return 0
}

git init -q --bare "$O"; mkdir -p "$W"; git -C "$W" init -q
echo one > "$W/a.txt"; git -C "$W" add -A; git -C "$W" commit -qm M0
git -C "$W" checkout -qb head; echo h > "$W/h.txt"; git -C "$W" add -A; git -C "$W" commit -qm head; HEADSHA=$(git -C "$W" rev-parse HEAD)
git -C "$W" checkout -q main; echo m > "$W/m.txt"; git -C "$W" add -A; git -C "$W" commit -qm M1; MAINSHA=$(git -C "$W" rev-parse HEAD)
git -C "$W" push -q "$O" main head || bad "setup: push failed"
git clone -q "$GHURL" "$CL" || bad "setup: clone failed"
export ACTIONS=1 P=proj KEY="$SLUG#$NUM"
# R2's red needs main green: the base run is read from the baseline cache.
mkdir -p "$MC_STATE_DIR/prequeue/fastlint-main"; echo 0 > "$MC_STATE_DIR/prequeue/fastlint-main/$MAINSHA.r2"

# The work dir pq_fastlint makes when it runs in THIS shell (BASHPID = $$).
WD="$MC_H/tmp/prequeue-fast/o_r_$NUM.$$"
alive() { local s; [ -r "/proc/$1/stat" ] || return 1; read -r s < "/proc/$1/stat" 2>/dev/null || return 1; s=${s##*) }; [ "${s%% *}" != Z ]; }
pidof_case() { local p=""; for _ in $(seq 1 100); do [ -s "$PD/$1" ] && { read -r p < "$PD/$1"; break; }; sleep 0.1; done; printf '%s' "$p"; }
lock_free() { flock -n "$LK" true; }
# run_case <set> — the worker's shape: fd 9 holds the lock while the hook runs.
run_case() {
  FL_SET="$1"; : > "$LOG"
  exec 9>"$LK"; flock -n 9 || bad "$1 setup: the test cannot take the lock"
  pq_fastlint "$SLUG" "$NUM" "https://github.com/$SLUG/pull/$NUM" "$HEADSHA" "$MAINSHA" > "$T/word" 2>/dev/null
  exec 9>&-
  WORD=$(tail -n1 "$T/word")
}

# ── F1: no lock fd in the item ──
run_case f1
[ -s "$PD/fds" ] && ok || bad "F1 the item listed no fd (word '$WORD', log: $(cat "$LOG"))"
grep -qxF "$LK" "$PD/fds" && bad "F1 the item holds an fd on the PR lock $LK: $(tr '\n' ' ' < "$PD/fds")" || ok
[ "$WORD" = green ] && ok || bad "F1 word must be green, got '$WORD'"

# ── R1 + R5: an rc 0 item leaves a sleep; a near-miss process survives ──
mkdir -p "$WD-other"; chmod 755 "$WD-other"
"${RUNAS[@]}" bash -c 'cd "$1" && exec "$2" 300' _ "$WD-other" "$WFH" < /dev/null > /dev/null 2>&1 &
echo $! > "$PD/r5"
run_case r1
P1=$(pidof_case r1)
[ -n "$P1" ] && ok || bad "R1 the item wrote no sleep pid"
[ "$WORD" = green ] && ok || bad "R1 word must be green, got '$WORD' (log: $(cat "$LOG"))"
lock_free && ok || bad "R1 the PR lock is still held after the run returned (holder fds: $(ls -l /proc/"$P1"/fd 2>/dev/null | grep -c "$LK"))"
[ -n "$P1" ] && alive "$P1" && bad "R1 the item's sleep ($P1) is alive after the run" || ok
grep -qE "^$SLUG#$NUM PREQUEUE_FAST_LINT_REAP killed=1 pids=$P1 session=[0-9]+$" "$LOG" \
  && ok || bad "R1 one 'PREQUEUE_FAST_LINT_REAP killed=1 pids=$P1 session=<n>' line (log: $(cat "$LOG"))"
[ -d "$WD" ] && bad "R1 the work dir $WD was not removed" || ok
P5=$(cat "$PD/r5"); alive "$P5" && ok || bad "R5 a run-uid process with cwd $WD-other (not under <w>/) was killed"
grep -q "pids=.*\b$P5\b" "$LOG" && bad "R5 the REAP line counts the near-miss pid $P5" || ok

# The reap line's session is the item's own session (writer/reader round trip).
run_case sess
SID=$(cat "$PD/sess" 2>/dev/null)
[[ "$SID" =~ ^[0-9]+$ ]] && [ "$SID" != "$(ps -o sid= -p $$ | tr -d ' ')" ] && ok \
  || bad "R1 the item must run in its own session, got '$SID' (test session $(ps -o sid= -p $$ | tr -d ' '))"

# ── R6: a leftover outside <w>, in the run's session ──
run_case r6
P6=$(pidof_case r6)
[ -n "$P6" ] && ok || bad "R6 the item wrote no sleep pid"
[ -n "$P6" ] && alive "$P6" && bad "R6 the sleep ($P6, cwd /) in the run's session is alive after the run" || ok
lock_free && ok || bad "R6 the PR lock is still held after the run"

# ── R2: an rc 1 item leaves a sleep ──
run_case r2
P2=$(pidof_case r2)
[ "$WORD" = "red tests/r2-test.sh" ] && ok || bad "R2 word must be 'red tests/r2-test.sh', got '$WORD' (log: $(cat "$LOG"))"
lock_free && ok || bad "R2 the PR lock is still held after a red run"
[ -n "$P2" ] && alive "$P2" && bad "R2 the item's sleep ($P2) is alive after a red run" || ok

# ── R3: a TERM to the run's wrapper (the call bound's kill) ──
FL_SET=r3; : > "$LOG"
exec 9>"$LK"; flock -n 9 || bad "R3 setup: the test cannot take the lock"
( pq_fastlint "$SLUG" "$NUM" "https://github.com/$SLUG/pull/$NUM" "$HEADSHA" "$MAINSHA" > "$T/word3" 2>/dev/null ) &
HK=$!
exec 9>&-
P3=$(pidof_case r3)
[ -n "$P3" ] && ok || bad "R3 the item wrote no sleep pid"
# The call bound TERMs the direct children of the shell that runs the call.
for k in $(ps -o pid= --ppid "$HK" 2>/dev/null); do kill -TERM "$k" 2>/dev/null; done
wait "$HK"
WORD=$(tail -n1 "$T/word3")
case "$WORD" in "none could-not-run"*) ok ;; *) bad "R3 a TERM'd run must answer 'none could-not-run', got '$WORD'" ;; esac
[ -n "$P3" ] && alive "$P3" && bad "R3 the item's sleep ($P3) is alive after the TERM" || ok
lock_free && ok || bad "R3 the PR lock is still held after the TERM"
WD3="$MC_H/tmp/prequeue-fast/o_r_$NUM.$HK"
[ -d "$WD3" ] && bad "R3 the work dir $WD3 was not removed" || ok

# ── R4: the runner's budget kills the item; its setsid child escapes the session ──
FL_BUDGET=2; run_case r4; unset FL_BUDGET
P4=$(pidof_case r4)
[ -n "$P4" ] && ok || bad "R4 the item wrote no sleep pid"
[ -n "$P4" ] && alive "$P4" && bad "R4 the setsid sleep ($P4, cwd under <w>) is alive after the run" || ok
lock_free && ok || bad "R4 the PR lock is still held after a budget kill"

# ── X1-X3: _pq_fl_reap alone ──
if declare -F _pq_fl_reap >/dev/null; then
  XW="$T/xw"; mkdir -p "$XW/repo" "$XW/home"; chmod -R 755 "$XW"
  "${RUNAS[@]}" bash -c 'cd "$1" && exec "$2" 300' _ "$XW/repo" "$WFH" < /dev/null > /dev/null 2>&1 & echo $! > "$PD/x1"
  X1P=$!
  echo junk > "$XW/home/.pq-session"; : > "$LOG"
  _pq_fl_reap "$XW" "$XW/home/.pq-session"
  alive "$X1P" && bad "X1 the cwd match ($X1P) survived a junk session file" || ok
  grep -qE "PREQUEUE_FAST_LINT_REAP killed=1 pids=$X1P session=none$" "$LOG" && ok || bad "X1 the junk session must read as none (log: $(cat "$LOG"))"
  "${RUNAS[@]}" bash -c 'cd "$1" && exec "$2" 300' _ "$XW/repo" "$WFH" < /dev/null > /dev/null 2>&1 & echo $! > "$PD/x2"
  X2P=$!
  echo 1 > "$XW/home/.pq-session"; : > "$LOG"
  _pq_fl_reap "$XW" "$XW/home/.pq-session"
  grep -qE "session=none$" "$LOG" && ok || bad "X2 a session file holding 1 must be ignored (log: $(cat "$LOG"))"
  alive "$X2P" && bad "X2 the cwd match ($X2P) survived" || ok
  # X3: the shell that runs the reap is under <w> and of the run uid.
  _pq_fl_run_uid() { id -u; }
  ( cd "$XW/repo" && _pq_fl_reap "$XW" "$XW/home/.pq-session"; echo survived > "$T/x3" )
  [ "$(cat "$T/x3" 2>/dev/null)" = survived ] && ok || bad "X3 _pq_fl_reap killed the shell that ran it"
  unset -f _pq_fl_run_uid
else
  bad "X1 _pq_fl_reap is not defined (bin/lib/mc-prequeue.d/fast-lints.sh)"
fi

# ── H9: no vendor call ──
[ ! -s "$CALLS" ] && ok || bad "H9 a vendor call happened: $(cat "$CALLS")"

echo "mc-prequeue-fast-reap: $PASS passed, $FAIL failed"
[ "$FAIL" = 0 ]
