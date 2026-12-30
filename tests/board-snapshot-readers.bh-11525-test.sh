#!/bin/bash
# tests/board-snapshot-readers.bh-11525-test.sh — BH-11525 (slice C1 of
# BH-11451): the four board snapshot readers read the board through the tracker
# seam, not through their own curl.
#
#   bin/tickets-snapshot-push.sh, bin/stale-owed-tickets.sh,
#   bin/board-invariants.sh and bin/reopen-metrics.sh read /boards and
#   /boards/<id>/tickets through bin/lib/tracker/board.sh
#   (trk_board_boards_raw, trk_board_tickets_raw) and fleet.conf column 4
#   through tracker_board_prefix (bin/lib/tracker.sh).
#
# Driven: the REAL lane scripts, in their own scratch harness per case, on a
# fixture fleet.conf whose board prefix is /api/feature-board (so a prefix from
# column 4 shows in the URL). Stubs on PATH: `curl` (writes its argv, one arg
# per line then `--`, to a log OUTSIDE the tree, and answers from fixture
# files) and `gh` (answers empty lists, or fixture PRs / events). Zero network.
# Every case has its own tree and its own project name; no case reads another
# case's files.
#
#   T1a tickets-snapshot-push: -f, --max-time 20 and the column-4 URL for
#       /boards; --max-time 30 and .../boards/b1/tickets; the pushed snapshot
#       holds board_id b1 and the fixture keys and statuses
#   T1b a board id `a/b`: 0 tickets calls, the project is absent, the push runs
#   T1c the board token is in no file under logs/
#   T1d no seam in the tree: 0 board calls, the push runs without the project
#   T2a stale-owed: a 10-day-old todo/ready/team ticket -> count 1, key from
#       the served keyPrefix, --max-time 20 / 30
#   T2b tickets call exits 22 -> "ticket list failed — skipped", entry null
#   T2c /boards exits 22 -> "board list failed", entry null
#   T2d no seam -> "no board prefix or tracker seam — skipped", 0 board calls,
#       entry null
#   T3a board-invariants DRY: done ticket + open PR -> the DRY line; argv
#       --max-time 20 / 30 and the column-4 prefix
#   T3b tickets call exits 22 -> "ticket list failed", nothing printed
#   T3c no seam -> "no board prefix or tracker seam — skipped", 0 board calls
#   T4a reopen-metrics: 2 boards -> today's snapshot has both boards' tickets;
#       done yesterday + todo today -> one reopens.csv row; --max-time 20 / 30
#   T4b a GitHub-Issues project: 0 board calls, gh called with issues/events
#   T4c a board id `a/b`: "snapshot failed — skipped", no snapshot for today,
#       0 tickets calls
#   T4d readable registry, no seam: the seam alert, rc 1, 0 gh, 0 board calls
#   R1  the BH-7919 scan of the 4 files finds only reopen-metrics' `gh issue
#       events` alert text; the 3 ported paths are off the allowlist
#
# Run from anywhere: HARNESS_TEST_SANDBOX=1 bash tests/board-snapshot-readers.bh-11525-test.sh
set -uo pipefail
. "$(dirname "$0")/lib/scratch.sh" || exit 1
# TEST-CHANGE BH-6052: T4 reads the UTC day stamp, as reopen-metrics does; never straddle 00:00Z (the whole run is under 60 s).
. "$(dirname "$0")/lib/day-boundary.sh" || exit 1
clear_boundary 86400 60 || exit 1
DIR=$(cd "$(dirname "$0")/.." && pwd)
command -v jq >/dev/null || { echo "jq missing — skipping"; exit 0; }

PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); }
bad() { FAIL=$((FAIL+1)); printf 'FAIL: %s\n' "$*"; }

HOST="https://snap.example.test"
PFX="/api/feature-board"
UNIQ="$$"
TOK="tok-bh11525-$UNIQ-9f3c"

# ---------- stubs --------------------------------------------------------------
FB="$T/fakebin"; mkdir -p "$FB"
# curl: argv to $CURL_LOG (one arg per line, then `--`); the URL is the http*
# arg. Answers <FX>/boards and <FX>/tickets-<id>; a <file>.rc makes it exit
# with that code. Any other URL (the watchdog push) copies its @file body to
# <FX>/pushed.json and exits 0.
cat > "$FB/curl" <<'STUB'
#!/bin/bash
{ for a in "$@"; do printf '%s\n' "$a"; done; echo --; } >> "$CURL_LOG"
case " $* " in *" -K - "*) cat >> "$CURL_LOG.cfg" ;; esac
url=""; for a in "$@"; do case "$a" in http://*|https://*) url="$a" ;; esac; done
case "$url" in
  */boards) f="$FX/boards" ;;
  */boards/*/tickets) b="${url%/tickets}"; b="${b##*/}"; f="$FX/tickets-$b" ;;
  *) for a in "$@"; do case "$a" in @*) cp "${a#@}" "$FX/pushed.json" 2>/dev/null ;; esac; done; exit 0 ;;
esac
[ -r "$f.rc" ] && exit "$(cat "$f.rc")"
[ -r "$f" ] && { cat "$f"; exit 0; }
exit 22
STUB
# gh: argv to $GH_LOG. `pr list --state open` -> <FX>/open-prs (else []);
# `api ... issues/events` -> <FX>/events on page 1; `api -i` -> 200 + [];
# rate_limit -> plenty.
cat > "$FB/gh" <<'STUB'
#!/bin/bash
printf '%s\n' "$*" >> "$GH_LOG"
A="$*"
case "$A" in
  "api rate_limit"*) echo '{"resources":{"core":{"remaining":5000,"limit":5000,"reset":2000000000}}}'; exit 0 ;;
  "api -i"*) printf 'HTTP/1.1 200 OK\r\n\r\n[]'; exit 0 ;;
  *issues/events*page=1*) [ -r "$FX/events" ] && cat "$FX/events" || echo '[]'; exit 0 ;;
  *issues/events*) echo '[]'; exit 0 ;;
  "pr list"*"--state open"*) [ -r "$FX/open-prs" ] && cat "$FX/open-prs" || echo '[]'; exit 0 ;;
  "pr list"*) echo '[]'; exit 0 ;;
esac
echo '[]'
STUB
chmod +x "$FB/curl" "$FB/gh"
# TEST-CHANGE BH-11972: the adapter resolves the board host before the call.
. "$(dirname "$0")/lib/board-net.bh-11972.sh" || exit 1
board_getent "$FB" || exit 1

iso_ago() { date -u -d "$1" +%Y-%m-%dT%H:%M:%SZ; }

# board_calls <case> -> count of curl calls to the board host
board_calls() { grep -c "^$HOST" "$T/$1.curl.log" 2>/dev/null || true; }
tickets_calls() { grep -c "^$HOST$PFX/boards/.*/tickets$" "$T/$1.curl.log" 2>/dev/null || true; }
# argv_of <case> <url> -> the argv block (one arg per line) of the first call to <url>
argv_of() {
  awk -v u="$2" 'BEGIN{b=""} $0=="--"{ if (hit) { printf "%s", b; exit } b=""; next } { b=b $0 "\n"; if ($0==u) hit=1 }' "$T/$1.curl.log"
}
# has_flag <argv> <flag> <value> -> rc 0 when <flag> is followed by <value>
has_flag() { awk -v f="$2" -v v="$3" 'p && $0==v {found=1} {p=($0==f)} END{exit !found}' <<<"$1"; }
has_arg() { grep -qxF -- "$2" <<<"$1"; }

# mktree <case> <project> <script> [<prefix>] — a scratch harness with the
# script's closure, a fixture fleet.conf and env, and no lane gate.
mktree() {
  local c="$1" p="$2" s="$3" pfx="${4:-$PFX}" H="$T/$1/h"
  mkdir -p "$H/logs" "$H/flags" "$H/state" "$H/env" "$H/locks" "$T/$c/fx"
  scratch_install_closure "bin/$s" "$H" >/dev/null || bad "$c setup: cannot install bin/$s"
  scratch_install_closure bin/fleet-conf.sh "$H" >/dev/null || bad "$c setup: cannot install bin/fleet-conf.sh"
  rm -f "$H/bin/lib/lane-gate.sh" "$H/bin/lib/wake-lanes.sh" "$H/bin/lib/gh-app-auth.sh"
  printf '#!/bin/sh\necho %s\n' "$TOK" > "$H/bin/internal-token-for.sh"
  printf '#!/bin/sh\necho %s\n' "$p" > "$H/bin/fleet-projects-or-alert.sh"
  printf '#!/bin/bash\necho "$*" >> "%s/alerts.txt"\n' "$T/$c" > "$H/bin/alert-line.sh"
  chmod +x "$H/bin/internal-token-for.sh" "$H/bin/fleet-projects-or-alert.sh" "$H/bin/alert-line.sh"
  printf '# fixture fleet.conf (BH-11525)\n%s example-org/%s %s %s 2 local\n' "$p" "$p" "$HOST" "$pfx" > "$H/fleet.conf"
  : > "$H/env/global.env"; printf 'FX_INTERNAL_API_TOKEN=%s\n' "$TOK" > "$H/env/$p.env"
  echo secret-fixture > "$H/env/.watchdog-secret"
  : > "$T/$c.curl.log"; : > "$T/$c.gh.log"
}
noseam() { rm -rf "$T/$1/h/bin/lib/tracker.sh" "$T/$1/h/bin/lib/tracker"; }
# run <case> <script> [args...] -> RC, stdout in $T/<case>.out
run() {
  local c="$1" s="$2"; shift 2
  ( cd "$T/$c" && env PATH="$FB:$PATH" HARNESS="$T/$c/h" FLEET_CONF="$T/$c/h/fleet.conf" REGISTRY_SOURCE=file \
      LANE_GATE_DISABLE=1 LANE_REGISTRY="$T/no-registry.json" JOBS_URL='' GH_SOURCE=off \
      WATCHDOG_URL=http://watchdog.invalid TMPDIR="$T/$c" \
      FX="$T/$c/fx" CURL_LOG="$T/$c.curl.log" GH_LOG="$T/$c.gh.log" \
      bash "$T/$c/h/bin/$s" "$@" ) >"$T/$c.out" 2>"$T/$c.err"
  RC=$?
}

# ========== T1 tickets-snapshot-push =========================================
T1P="snapa$UNIQ"; T1P=${T1P//-/}
snapfx() { # snapfx <case> <board id>
  echo "[{\"id\":\"$2\",\"keyPrefix\":\"FX\"}]" > "$T/$1/fx/boards"
  echo '[{"key":"FX-1","status":"todo","title":"one"},{"key":"FX-2","status":"done","title":"two"}]' > "$T/$1/fx/tickets-b1"
}

mktree T1a "$T1P" tickets-snapshot-push.sh; snapfx T1a b1
run T1a tickets-snapshot-push.sh
[ "$RC" = 0 ] && ok || bad "T1a rc 0 (got $RC: $(head -3 "$T/T1a.err"))"
A=$(argv_of T1a "$HOST$PFX/boards")
[ -n "$A" ] && ok || bad "T1a a /boards call to $HOST$PFX/boards (curl log: $(grep '^http' "$T/T1a.curl.log" | tr '\n' ' '))"
has_arg "$A" -f && ok || bad "T1a /boards argv has -f"
has_flag "$A" --max-time 20 && ok || bad "T1a /boards argv has --max-time 20: $(tr '\n' ' ' <<<"$A")"
A=$(argv_of T1a "$HOST$PFX/boards/b1/tickets")
has_flag "$A" --max-time 30 && ok || bad "T1a tickets argv has --max-time 30: $(tr '\n' ' ' <<<"$A")"
[ "$(jq -r --arg p "$T1P" '.projects[$p].board_id' "$T/T1a/fx/pushed.json" 2>/dev/null)" = b1 ] && ok \
  || bad "T1a the pushed snapshot has board_id b1 (pushed: $(head -c 300 "$T/T1a/fx/pushed.json" 2>/dev/null))"
[ "$(jq -c --arg p "$T1P" '[.projects[$p].tickets[] | [.key, .status]]' "$T/T1a/fx/pushed.json" 2>/dev/null)" = '[["FX-1","todo"],["FX-2","done"]]' ] && ok \
  || bad "T1a the pushed tickets carry the fixture keys and statuses"

# T1c on the T1a tree: the token reached curl, and never a log file.
# TEST-CHANGE BH-11972: it reaches curl on stdin, never as an argument.
grep -qxF "header = \"Authorization: Bearer $TOK\"" "$T/T1a.curl.log.cfg" && ok || bad "T1c the board token reaches curl on stdin"
grep -qF "$TOK" "$T/T1a.curl.log" && bad "T1c the board token is an argument of curl" || ok
grep -rlF -- "$TOK" "$T/T1a/h/logs" >/dev/null 2>&1 && bad "T1c the board token is in a log file: $(grep -rlF -- "$TOK" "$T/T1a/h/logs")" || ok

mktree T1b "$T1P" tickets-snapshot-push.sh; snapfx T1b 'a/b'
run T1b tickets-snapshot-push.sh
[ "$(tickets_calls T1b)" = 0 ] && ok || bad "T1b a board id a/b makes 0 tickets calls (got $(tickets_calls T1b))"
[ -s "$T/T1b/fx/pushed.json" ] && ok || bad "T1b the push still runs"
[ "$(jq -r --arg p "$T1P" '.projects | has($p)' "$T/T1b/fx/pushed.json" 2>/dev/null)" = false ] && ok \
  || bad "T1b the project is absent from the pushed snapshot"

mktree T1d "$T1P" tickets-snapshot-push.sh; snapfx T1d b1; noseam T1d
run T1d tickets-snapshot-push.sh
[ "$(board_calls T1d)" = 0 ] && ok || bad "T1d no seam makes 0 board calls (got $(board_calls T1d))"
[ "$(jq -r --arg p "$T1P" '.projects | has($p)' "$T/T1d/fx/pushed.json" 2>/dev/null)" = false ] && ok \
  || bad "T1d the push runs without the project (pushed: $(head -c 200 "$T/T1d/fx/pushed.json" 2>/dev/null))"
rm -f "/tmp/snap-$T1P.json" "/tmp/snap-$T1P.enriched"

# ========== T2 stale-owed-tickets ============================================
T2P="stale-$UNIQ"
stalefx() {
  echo '[{"id":"b1","keyPrefix":"FX"}]' > "$T/$1/fx/boards"
  jq -nc --arg t "$(iso_ago '-10 days')" \
    '[{number:5, title:"stale fixture", status:"todo", triageVerdict:"ready", waitingOn:"team", updatedAt:$t}]' > "$T/$1/fx/tickets-b1"
}
entry() { jq -c '.entry' "$T/$1/h/state/stale-owed-tickets/$T2P/entry.json" 2>/dev/null; }
slog() { cat "$T/$1/h/logs/stale-owed.log" 2>/dev/null; }

mktree T2a "$T2P" stale-owed-tickets.sh; stalefx T2a
run T2a stale-owed-tickets.sh "$T2P"
[ "$(entry T2a | jq -r '.count' 2>/dev/null)" = 1 ] && ok || bad "T2a count 1 (entry: $(entry T2a); log: $(slog T2a | tail -2))"
[ "$(entry T2a | jq -r '.tickets[0].key' 2>/dev/null)" = FX-5 ] && ok || bad "T2a the key comes from the served keyPrefix (entry: $(entry T2a))"
has_flag "$(argv_of T2a "$HOST$PFX/boards")" --max-time 20 && ok || bad "T2a /boards argv has --max-time 20"
has_flag "$(argv_of T2a "$HOST$PFX/boards/b1/tickets")" --max-time 30 && ok || bad "T2a tickets argv has --max-time 30"

mktree T2b "$T2P" stale-owed-tickets.sh; stalefx T2b; echo 22 > "$T/T2b/fx/tickets-b1.rc"
run T2b stale-owed-tickets.sh "$T2P"
slog T2b | grep -qF "$T2P: ticket list failed — skipped" && ok || bad "T2b the log says ticket list failed — skipped (log: $(slog T2b | tail -2))"
[ "$(entry T2b)" = null ] && ok || bad "T2b entry is null, not a count of 0 (entry: $(entry T2b))"

mktree T2c "$T2P" stale-owed-tickets.sh; stalefx T2c; echo 22 > "$T/T2c/fx/boards.rc"
run T2c stale-owed-tickets.sh "$T2P"
slog T2c | grep -qF "$T2P: board list failed" && ok || bad "T2c the log says board list failed (log: $(slog T2c | tail -2))"
[ "$(entry T2c)" = null ] && ok || bad "T2c entry is null (entry: $(entry T2c))"

mktree T2d "$T2P" stale-owed-tickets.sh; stalefx T2d; noseam T2d
run T2d stale-owed-tickets.sh "$T2P"
slog T2d | grep -qF "$T2P: no board prefix or tracker seam — skipped" && ok || bad "T2d the log names the missing seam (log: $(slog T2d | tail -2))"
[ "$(board_calls T2d)" = 0 ] && ok || bad "T2d 0 board calls (got $(board_calls T2d))"
[ "$(entry T2d)" = null ] && ok || bad "T2d entry is null (entry: $(entry T2d))"

# ========== T3 board-invariants ==============================================
T3P="inv-$UNIQ"
invfx() {
  echo '[{"id":"b1","keyPrefix":"FX"}]' > "$T/$1/fx/boards"
  jq -nc --arg t "$(iso_ago '-1 hour')" '[{key:"FX-7", status:"done", title:"shipped?", updatedAt:$t}]' > "$T/$1/fx/tickets-b1"
  echo '[{"number":42,"url":"https://github.com/example-org/x/pull/42","headRefName":"ticket/fx-7"}]' > "$T/$1/fx/open-prs"
}
ilog() { cat "$T/$1/h/logs/board-invariants.log" 2>/dev/null; }

mktree T3a "$T3P" board-invariants.sh; invfx T3a
DRY=1 run T3a board-invariants.sh "$T3P"
grep -q "^DRY: $T3P FX-7 is DONE .*#42" "$T/T3a.out" && ok || bad "T3a the DRY line for FX-7 / #42 (out: $(head -3 "$T/T3a.out"); log: $(ilog T3a | tail -2))"
has_flag "$(argv_of T3a "$HOST$PFX/boards")" --max-time 20 && ok || bad "T3a /boards argv has --max-time 20 and the column-4 prefix"
has_flag "$(argv_of T3a "$HOST$PFX/boards/b1/tickets")" --max-time 30 && ok || bad "T3a tickets argv has --max-time 30"

mktree T3b "$T3P" board-invariants.sh; invfx T3b; echo 22 > "$T/T3b/fx/tickets-b1.rc"
DRY=1 run T3b board-invariants.sh "$T3P"
ilog T3b | grep -qF "$T3P: ticket list failed" && ok || bad "T3b the log says ticket list failed (log: $(ilog T3b | tail -2))"
[ ! -s "$T/T3b.out" ] && ok || bad "T3b nothing is printed (out: $(head -2 "$T/T3b.out"))"

mktree T3c "$T3P" board-invariants.sh; invfx T3c; noseam T3c
DRY=1 run T3c board-invariants.sh "$T3P"
ilog T3c | grep -qF "$T3P: no board prefix or tracker seam — skipped" && ok || bad "T3c the log names the missing seam (log: $(ilog T3c | tail -2))"
[ "$(board_calls T3c)" = 0 ] && ok || bad "T3c 0 board calls (got $(board_calls T3c))"

# ========== T4 reopen-metrics ================================================
# The closure tree without the reopen-reason and revert-reason libs (their knob
# reads go to the worker) and with alert-line.sh stubbed, so the run makes no
# worker call and only the board and gh stubs answer.
T4P="reo-$UNIQ"
TODAY=$(date -u +%Y%m%d); YDAY=$(date -u -d '1 day ago' +%Y%m%d)
mkreo() { # mkreo <case> <prefix>
  mktree "$1" "$T4P" reopen-metrics.sh "$2"
  rm -f "$T/$1/h/bin/lib/reopen-reason.sh" "$T/$1/h/bin/lib/revert-reason.sh"
}
ralerts() { cat "$T/$1/alerts.txt" 2>/dev/null; }

mkreo T4a "$PFX"
echo '{"boards":[{"id":"b1"},{"id":"b2"}]}' > "$T/T4a/fx/boards"
echo '[{"key":"FX-1","id":"t1","status":"todo"}]' > "$T/T4a/fx/tickets-b1"
echo '{"tickets":[{"key":"FX-2","id":"t2","status":"review"}]}' > "$T/T4a/fx/tickets-b2"
mkdir -p "$T/T4a/h/state/board-snapshots/$T4P"
echo '[{"key":"FX-1","id":"t1","status":"done"},{"key":"FX-2","id":"t2","status":"review"}]' > "$T/T4a/h/state/board-snapshots/$T4P/$YDAY.json"
run T4a reopen-metrics.sh
SN="$T/T4a/h/state/board-snapshots/$T4P/$TODAY.json"
[ "$(jq -c '[.[].key] | sort' "$SN" 2>/dev/null)" = '["FX-1","FX-2"]' ] && ok || bad "T4a today's snapshot holds both boards' tickets (got: $(cat "$SN" 2>/dev/null); alerts: $(ralerts T4a | tail -2))"
[ "$(grep -c "^$TODAY,$T4P,FX-1,done,todo$" "$T/T4a/h/logs/reopens.csv" 2>/dev/null)" = 1 ] && ok \
  || bad "T4a one reopens.csv row for FX-1 done->todo (csv: $(tr '\n' ' ' < "$T/T4a/h/logs/reopens.csv" 2>/dev/null))"
has_flag "$(argv_of T4a "$HOST$PFX/boards")" --max-time 20 && ok || bad "T4a /boards argv has --max-time 20"
has_flag "$(argv_of T4a "$HOST$PFX/boards/b2/tickets")" --max-time 30 && ok || bad "T4a tickets argv has --max-time 30"

mkreo T4b -
echo '[{"id":"b1"}]' > "$T/T4b/fx/boards"
run T4b reopen-metrics.sh
[ "$(board_calls T4b)" = 0 ] && ok || bad "T4b a GitHub-Issues project makes 0 board calls (got $(board_calls T4b))"
grep -q "repos/example-org/$T4P/issues/events" "$T/T4b.gh.log" && ok || bad "T4b gh is called with issues/events (gh log: $(tr '\n' ' ' < "$T/T4b.gh.log"))"

mkreo T4c "$PFX"
echo '[{"id":"a/b"}]' > "$T/T4c/fx/boards"
echo '[{"key":"FX-1","status":"todo"}]' > "$T/T4c/fx/tickets-b"
run T4c reopen-metrics.sh
ralerts T4c | grep -qF "[reopen-metrics] $T4P snapshot failed — skipped" && ok || bad "T4c the snapshot-failed alert (alerts: $(ralerts T4c | tail -3))"
[ ! -e "$T/T4c/h/state/board-snapshots/$T4P/$TODAY.json" ] && ok || bad "T4c no snapshot file for today"
[ "$(tickets_calls T4c)" = 0 ] && ok || bad "T4c a board id a/b makes 0 tickets calls (got $(tickets_calls T4c))"

mkreo T4d "$PFX"; noseam T4d
echo '[{"id":"b1"}]' > "$T/T4d/fx/boards"
run T4d reopen-metrics.sh
[ "$RC" = 1 ] && ok || bad "T4d rc 1 (got $RC)"
ralerts T4d | grep -qF "[reopen-metrics] tracker seam (bin/lib/tracker.sh) missing" && ok || bad "T4d the seam alert (alerts: $(ralerts T4d | tail -3))"
[ ! -s "$T/T4d.gh.log" ] && ok || bad "T4d 0 gh calls (gh log: $(tr '\n' ' ' < "$T/T4d.gh.log"))"
[ "$(board_calls T4d)" = 0 ] && ok || bad "T4d 0 board calls (got $(board_calls T4d))"

# ========== R1 the BH-7919 scan over the 4 files =============================
R1=$(cd "$DIR" && for f in bin/tickets-snapshot-push.sh bin/stale-owed-tickets.sh bin/board-invariants.sh bin/reopen-metrics.sh; do
  awk -v rel="$f" '
    /^[[:space:]]*#/ { next }
    /(^|[^A-Za-z0-9_])board_prefix([^A-Za-z0-9_]|$)/ ||
    (/gh_rest|gh api|gh-rest-shim/ && /\/issues/) ||
    /(^|[^A-Za-z0-9_-])gh issue([^A-Za-z0-9_]|$)/ ||
    (/curl/ && (/\/tickets/ || /\/boards/)) { print rel "\t" $0 }' "$f"; done)
[ -z "$(grep -v $'^bin/reopen-metrics.sh\t.*gh issue events' <<<"$R1" | grep .)" ] && ok \
  || bad "R1 the scan finds only reopen-metrics' gh issue events alert: $(grep -v $'^bin/reopen-metrics.sh\t.*gh issue events' <<<"$R1")"
for f in bin/tickets-snapshot-push.sh bin/stale-owed-tickets.sh bin/board-invariants.sh; do
  [ "$(grep -cxF "$f" "$DIR/tests/fixtures/tracker-direct-allowlist.txt")" = 0 ] && ok || bad "R1 $f is off the allowlist"
done

echo "board-snapshot-readers.bh-11525: $PASS passed, $FAIL failed"
[ "$FAIL" = 0 ]
