#!/bin/bash
# tests/box-failover.bh-10454-test.sh — BH-10454 (BH-9594.4): box failover on
# broken credentials. The lane bin/box-failover-refresh.sh reads every
# project's failover order (GET /api/box-failover, list form), skips a box
# whose box_cred_health counter reached BOX_FAILOVER_N, and writes
# state/box-failover.json. bin/box-for.sh only READS that file: it makes no
# request, reads no knob and writes nothing.
#
# The REAL bin/box-for.sh and bin/box-failover-refresh.sh run in a scratch
# harness. Their jobs worker is the REAL worker
# (tests/lib/ledger-worker-fake.bh-9064.mjs on a node:sqlite file) behind a fake
# curl. Failure rows go in through the real cnr_record. 0 network calls. Each
# case has its own harness dir, its own DB and its own curl log.
#
#   F1  order (bfa, bfb), 3 gh-app failures on bfa -> bfb; a second project
#       with a healthy rank 1 keeps its box
#   F2  2 failures (N-1) -> bfa
#   F3  2 gh-app + 1 gh-pat -> bfa
#   F4  fail, fail, ok, fail -> bfa
#   F5  3 failures on the secondary bfb -> bfa
#   F6  1-row order, 0 rows, curl rc 7, a {"created":true} answer -> the
#       fleet.conf answer, byte-equal to box-for.sh without the lib
#   F7  after F1, one `ok` for bfa and a refresh -> bfa
#   F8  3 refreshes with --alert: exactly 1 gh-app alert line, no IPv4; a later
#       outage alerts again; a refresh without --alert writes 0 lines
#   F9  kill row 0 (and env BOX_FAILOVER=0 with no row) -> fleet.conf, 0 GETs
#   F10 cache window 60 s: two refreshes, 1 GET; past the window, 2
#   F11 (bfa, bfb, bfc), bfa and bfb bad -> bfc; F11b all bad -> bfa, no alert
#   F12 stale order (rank 1 bfz) -> bfa; state/ not writable -> refresh rc 0
#       and box-for.sh prints bfa
#   F13 the hub project (static `local`): hub bad -> bfb; hub good -> local
#   F14 unknown project -> exit 1, nothing printed, 0 GETs
#   F15 a file past its `until` -> the fleet.conf answer
#   F16 a failed alert call is not recorded: the next refresh alerts
#   R1  a fake worker configured, the failure rows seeded, no refresh: 20
#       box-for.sh calls make 0 curl calls and leave state/ empty
#   N1  no IPv4 address in a new file of this ticket; every curl call went to
#       the fake jobs host
#
# Run: HARNESS_TEST_SANDBOX=1 bash tests/box-failover.bh-10454-test.sh
set -uo pipefail
. "$(dirname "$0")/lib/scratch.sh" || exit 1
. "$(dirname "$0")/lib/jobs-schema.sh" || exit 1
DIR=$(cd "$(dirname "$0")/.." && pwd)
jobs_schema_render "$DIR" || exit 1
# The jobs worker imports the git-ignored catalog/lanes.json and llm-sites.json.
. "$DIR/tests/lib/worker-catalogs.sh" || exit 1
worker_catalogs "$DIR" || exit 1
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); }
bad() { FAIL=$((FAIL+1)); echo "FAIL: $1"; }
check() { if [ "$2" = "$3" ]; then ok; else bad "$1: want [$3] got [$2]"; fi; }
command -v jq      >/dev/null || { echo "jq missing — skipping"; exit 0; }
command -v node    >/dev/null || { echo "node missing — skipping"; exit 0; }
node -e "require('node:sqlite')" 2>/dev/null || { echo "node:sqlite missing — skipping"; exit 0; }
LWF_MJS="$DIR/tests/lib/ledger-worker-fake.bh-9064.mjs"
export LWF_SECRET=fixture-secret LWF_MJS
unset REGISTRY_SOURCE BOX_FAILOVER BOX_FAILOVER_N BOX_FAILOVER_CACHE_S BOX_FAILOVER_MAX_AGE_S BOX_NAME HUB_BOX_NAME LANE_RUN_ID JOBS_URL HARNESS_SECRET

# The knob registry, composed from catalog/lanes.d (catalog/lanes.json is git-ignored).
REG="$T/lanes.json"
HARNESS_TEST_SANDBOX=1 "$DIR/bin/lanes-build.sh" --root "$DIR" > "$REG" 2> "$T/lanes.err" \
  || { echo "setup: could not compose the lanes registry: $(head -3 "$T/lanes.err")"; exit 1; }

# ── the fake world ─────────────────────────────────────────────────────────
FB="$T/fakebin"; mkdir -p "$FB"
cat > "$FB/curl" <<'SH'
#!/bin/bash
url="" data="" method=GET
while [ $# -gt 0 ]; do
  case "$1" in
    -X) method="$2"; shift 2 ;;
    --data-binary|-d|--data) data="$2"; shift 2 ;;
    -m|--connect-timeout|-w|-H|--max-time) shift 2 ;;
    -*) shift ;;
    *) url="$1"; shift ;;
  esac
done
printf '%s %s\n' "$method" "$url" >> "${CURL_LOG:-/dev/null}"
case "$url" in
  */api/box-failover*)
    [ "${BF_JOBS_DOWN:-0}" = 1 ] && exit 7
    [ "${BF_GENERIC:-0}" = 1 ] && { printf '{"created":true}\n200'; exit 0; } ;;
esac
case "$url" in
  */api/box-failover*|*/api/box-read-failures*|*/api/settings*)
    bf=""
    if [ -n "$data" ]; then
      bf=$(mktemp "${TMPDIR:-/tmp}/bf-body.XXXXXX")
      case "$data" in @*) cat "${data#@}" > "$bf" ;; *) printf '%s' "$data" > "$bf" ;; esac
    fi
    node "$LWF_MJS" "$BF_DB" "$method" "$url" ${bf:+"$bf"}; rc=$?
    [ -n "$bf" ] && rm -f "$bf"
    exit "$rc" ;;
  *) printf '{"ok":true}\n200' ;;
esac
SH
chmod +x "$FB/curl"
export PATH="$FB:$PATH"

FLEET="$T/fleet.conf"
cat > "$FLEET" <<'EOF'
# project repo prod board cron box ip
bfp-a  example-org/bfp-a  https://bfp-a.example.test  /api/board  2  bfa  192.0.2.10
bfp-b  example-org/bfp-b  https://bfp-b.example.test  /api/board  2  bfb  192.0.2.11
project-1  example-org/project-1  https://project-1.example.test  /api/board  3
EOF

TPL="$T/tpl"
mkdir -p "$TPL/logs" "$TPL/state" "$TPL/flags" "$TPL/env"
for L in bin/box-for.sh bin/box-failover-refresh.sh bin/fleet-conf.sh bin/lib/box-failover.sh bin/lib/lane-gate.sh bin/jobs-client.sh bin/alert-line.sh bin/lib/could-not-read.sh; do
  [ -e "$DIR/$L" ] || continue
  ( cd "$DIR" && scratch_install_closure "$L" "$TPL" ) >/dev/null || { echo "setup: could not install $L"; exit 1; }
done
# bin/beat.sh is the console transport of alert-line.sh: here a recorder of
# its payload, so a test can read the alert id with no console call.
printf '#!/bin/bash\nprintf "%%s\\n" "$1" >> "$HARNESS/logs/beats.jsonl"\n' > "$TPL/bin/beat.sh"; chmod +x "$TPL/bin/beat.sh"
# The same harness without the failover lib: box-for.sh's guarded source fails,
# so this is today's fleet.conf answer, the reference for "byte-equal".
NOLIB="$T/nolib"; mkdir -p "$NOLIB/state"
for L in bin/box-for.sh bin/fleet-conf.sh; do
  ( cd "$DIR" && scratch_install_closure "$L" "$NOLIB" ) >/dev/null || { echo "setup: could not install $L without the lib"; exit 1; }
done
rm -f "$NOLIB/bin/lib/box-failover.sh"

sql() { node "$LWF_MJS" "$BF_DB" --sql "$@" >/dev/null 2>&1; }
knob() { sql "UPDATE settings SET value=?, actor='bh-10454-test' WHERE key=?" "$2" "$1"; }
order() { # order <project> <box>... — rank = position
  local p="$1" r=0 b; shift
  for b in "$@"; do r=$((r+1)); sql "INSERT INTO project_box_order (project, rank, box, updated_at) VALUES (?,?,?,?)" "$p" "$r" "$b" 2026-11-28T00:00:00Z; done
}
fail() { # fail <box> <project> <cred_class> <status|ok> [times]
  local i
  for ((i=0; i<${5:-1}; i++)); do
    ( . "$H/bin/lib/could-not-read.sh" 2>/dev/null && cnr_record "$1" "$2" "$3" "$4" auth ) >/dev/null 2>&1
  done
}
fresh() { # fresh <case> — its own harness dir, DB and curl log; cache window 0
  H="$T/$1"; cp -a "$TPL" "$H" || { echo "setup: cannot copy the template"; exit 1; }
  export HARNESS="$H" BF_DB="$T/$1.db" CURL_LOG="$T/$1-curl.log" FLEET_CONF="$FLEET" \
         JOBS_URL=https://jobs.test HARNESS_SECRET=fixture-secret JOBS_RETRIES=0 LANE_REGISTRY="$REG" \
         LANE_GATE_CACHE_S=0 LANE_GATE_DISABLE=1 ALERT_LINE_STAMP="2026-11-28 00:00:00Z" BOX_FAILOVER_NOW=1795000000
  rm -f "$BF_DB"; : > "$CURL_LOG"
  knob lib.box-failover.box_failover_cache_s 0
}
refresh() { RRC=0; bash "$H/bin/box-failover-refresh.sh" "$@" >/dev/null 2>"$H/refresh.err" || RRC=$?; }
bfor() { OUT=$(bash "$H/bin/box-for.sh" "$1" 2>"$H/box-for.err"); RC=$?; ERR=$(cat "$H/box-for.err"); }
static() { bash "$NOLIB/bin/box-for.sh" "$1" 2>/dev/null; }
gets() { grep -c 'GET .*/api/box-failover' "$CURL_LOG" 2>/dev/null; }
# The count of lines in this case's ALERTS.log that hold <text>; 0 when there is no file.
alerts() { grep -c -- "$1" <<<"$(cat "$H/logs/ALERTS.log" 2>/dev/null)"; }
entry() { jq -r --arg p "$1" ".projects[\$p]$2" "$H/state/box-failover.json" 2>/dev/null; }

# ── F1 / F7 / F8 ───────────────────────────────────────────────────────────
fresh f1; order bfp-a bfa bfb; order bfp-b bfb bfa; fail bfa bfp-a gh-app 401 3
check "F1 static answer" "$(static bfp-a)" bfa
refresh --alert; check "F1 refresh rc" "$RRC" 0
bfor bfp-a
check "F1 rc" "$RC" 0
check "F1 switched to the secondary" "$OUT" bfb
check "F1 cache entry switched" "$(entry bfp-a .switched)" true
check "F1 cache entry class" "$(entry bfp-a .cred_class)" gh-app
check "F1 cache alerted" "$(jq -r '.alerted["bfp-a"]' "$H/state/box-failover.json" 2>/dev/null)" gh-app
bfor bfp-b; check "F1 a project with a healthy rank 1 keeps its box" "$OUT" bfb
check "F1 one GET for both projects" "$(gets)" 1
refresh --alert; bfor bfp-a; check "F8 second refresh" "$OUT" bfb
refresh --alert; bfor bfp-a; check "F8 third refresh" "$OUT" bfb
check "F8 one gh-app alert line after 3 refreshes" "$(alerts gh-app)" 1
fail bfa bfp-a gh-app ok
refresh --alert; bfor bfp-a
check "F7 switch back after ok" "$OUT" bfa
check "F7 cache entry switched=false" "$(entry bfp-a .switched)" false
check "F7 alerted cleared" "$(jq -r '.alerted["bfp-a"] // "none"' "$H/state/box-failover.json" 2>/dev/null)" none
check "F8 still one gh-app alert line" "$(alerts gh-app)" 1
AL=$(grep gh-app "$H/logs/ALERTS.log" 2>/dev/null)
for w in "box-failover: bfp-a moved from bfa to bfb" gh-app "consecutive" "BOX_FAILOVER_N=3"; do
  grep -qF -- "$w" <<<"$AL" && ok || bad "F8 alert line lacks '$w': [$AL]"
done
grep -qE '[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+' <<<"$AL" && bad "F8 alert line holds an IPv4 address: [$AL]" || ok
# The --id: the beat payload the real alert-line.sh hands to bin/beat.sh (a
# recorder in this harness) carries alertid box-failover:bfp-a:gh-app.
check "F8 one beat with the alert id" "$(jq -r 'select(.alertid == "box-failover:bfp-a:gh-app") | .akey' "$H/logs/beats.jsonl" 2>/dev/null)" "alert:box-failover_bfp-a_gh-app"
# A later outage is a new switch: it alerts again.
fail bfa bfp-a gh-app 503 3
refresh --alert; bfor bfp-a; check "F8 a second outage switches again" "$OUT" bfb
check "F8 the second switch alerts again" "$(alerts gh-app)" 2
# A box without --alert switches and writes no line.
fresh f8n; order bfp-a bfa bfb; fail bfa bfp-a gh-app 401 3
refresh; bfor bfp-a; check "F8 no --alert: switched" "$OUT" bfb
check "F8 no --alert: no alert line" "$(alerts box-failover)" 0

# ── F2 near miss (N-1) ─────────────────────────────────────────────────────
fresh f2; order bfp-a bfa bfb; fail bfa bfp-a gh-app 401 2
refresh --alert; bfor bfp-a; check "F2 2 failures stay on bfa" "$OUT" bfa
check "F2 the GET ran" "$(gets)" 1
check "F2 no alert" "$(alerts "box-failover")" 0

# ── F3 3 failures split over two classes ───────────────────────────────────
fresh f3; order bfp-a bfa bfb; fail bfa bfp-a gh-app 401 2; fail bfa bfp-a gh-pat 401 1
refresh --alert; bfor bfp-a; check "F3 split classes stay on bfa" "$OUT" bfa

# ── F4 an ok between the failures ──────────────────────────────────────────
fresh f4; order bfp-a bfa bfb
fail bfa bfp-a gh-app 401 2; fail bfa bfp-a gh-app ok; fail bfa bfp-a gh-app 401 1
refresh --alert; bfor bfp-a; check "F4 fail fail ok fail stays on bfa" "$OUT" bfa

# ── F5 failures on the secondary ───────────────────────────────────────────
fresh f5; order bfp-a bfa bfb; fail bfb bfp-a gh-app 401 3
refresh --alert; bfor bfp-a; check "F5 a bad secondary moves nothing" "$OUT" bfa

# ── F6 no usable order: the fleet.conf answer, byte for byte ───────────────
S=$(static bfp-a)
check "F6 the reference answer" "$S" bfa
fresh f6a; order bfp-a bfa; fail bfa bfp-a gh-app 401 5
refresh --alert; bfor bfp-a; check "F6 1-row order" "$OUT" "$S"
check "F6 1-row order asked the worker" "$(gets)" 1
fresh f6b; fail bfa bfp-a gh-app 401 5
refresh --alert; bfor bfp-a; check "F6 0 rows" "$OUT" "$S"
fresh f6c; order bfp-a bfa bfb; fail bfa bfp-a gh-app 401 5
BF_JOBS_DOWN=1 refresh --alert; check "F6 curl rc 7: refresh rc" "$RRC" 0
bfor bfp-a; check "F6 curl rc 7" "$OUT" "$S"
check "F6 curl rc 7 rc" "$RC" 0
check "F6 curl rc 7: unreadable" "$(jq -r '.unreadable' "$H/state/box-failover.json" 2>/dev/null)" true
fresh f6d; order bfp-a bfa bfb; fail bfa bfp-a gh-app 401 5
BF_GENERIC=1 refresh --alert; bfor bfp-a; check "F6 a {created:true} answer" "$OUT" "$S"
check "F6 a {created:true} answer: unreadable" "$(jq -r '.unreadable' "$H/state/box-failover.json" 2>/dev/null)" true
# An unreadable answer after a switch empties the cache at once: fleet.conf.
fresh f6e; order bfp-a bfa bfb; fail bfa bfp-a gh-app 401 3
refresh --alert; bfor bfp-a; check "F6 switched before the outage" "$OUT" bfb
BF_JOBS_DOWN=1 refresh --alert; bfor bfp-a; check "F6 an unreadable refresh drops the switch" "$OUT" "$S"
check "F6 an unreadable refresh keeps alerted" "$(jq -r '.alerted["bfp-a"]' "$H/state/box-failover.json" 2>/dev/null)" gh-app
refresh --alert; check "F6 back to readable: no second alert" "$(alerts gh-app)" 1
F6AL=$(cat "$T"/f6[abcd]/logs/ALERTS.log 2>/dev/null)
[ "$(grep -c "box-failover: bfp-a moved" <<<"$F6AL")" = 0 ] && ok || bad "F6 no switch alert on any of them: [$F6AL]"

# ── F9 the kill row ────────────────────────────────────────────────────────
fresh f9; order bfp-a bfa bfb; fail bfa bfp-a gh-app 401 3
knob lib.box-failover.box_failover 0
: > "$CURL_LOG"
refresh --alert; bfor bfp-a; check "F9 kill row 0" "$OUT" bfa
check "F9 kill row 0: no GET" "$(gets)" 0
check "F9 kill row 0: no alert" "$(alerts box-failover)" 0
# The same world with the row back to 1 switches (the kill row is what held it).
knob lib.box-failover.box_failover 1
refresh --alert; bfor bfp-a; check "F9 kill row 1" "$OUT" bfb
fresh f9e; order bfp-a bfa bfb; fail bfa bfp-a gh-app 401 3
sql "DELETE FROM settings WHERE key='lib.box-failover.box_failover'"
: > "$CURL_LOG"
BOX_FAILOVER=0 refresh --alert; bfor bfp-a
check "F9 env BOX_FAILOVER=0" "$OUT" bfa
check "F9 env BOX_FAILOVER=0: no GET" "$(gets)" 0

# ── F10 the cache window ───────────────────────────────────────────────────
fresh f10; order bfp-a bfa bfb; fail bfa bfp-a gh-app 401 3
knob lib.box-failover.box_failover_cache_s 60
refresh; bfor bfp-a; check "F10 first refresh" "$OUT" bfb
refresh; bfor bfp-a; check "F10 second refresh (cache)" "$OUT" bfb
check "F10 one GET in the window" "$(gets)" 1
# Past the window the worker is asked again.
BOX_FAILOVER_NOW=1795000061 refresh; check "F10 a second GET past the window" "$(gets)" 2

# ── F11 three boxes ────────────────────────────────────────────────────────
fresh f11; order bfp-a bfa bfb bfc; fail bfa bfp-a gh-app 401 3; fail bfb bfp-a board-api 500 3
refresh --alert; bfor bfp-a; check "F11 rank 3 when 1 and 2 are bad" "$OUT" bfc
check "F11 switch alert" "$(alerts 'box-failover: bfp-a moved from bfa to bfc: gh-app')" 1
fresh f11b; order bfp-a bfa bfb bfc; fail bfa bfp-a gh-app 401 3; fail bfb bfp-a gh-app 401 3; fail bfc bfp-a jobs 000 4
refresh --alert; bfor bfp-a; check "F11b every box bad: fleet.conf" "$OUT" bfa
check "F11b every box bad: no alert" "$(alerts box-failover)" 0

# ── F12 stale order; state/ not writable ───────────────────────────────────
fresh f12; order bfp-a bfz bfb; fail bfz bfp-a gh-app 401 3
refresh --alert; bfor bfp-a; check "F12 stale order" "$OUT" bfa
check "F12 stale order: rc" "$RC" 0
fresh f12r; order bfp-a bfa bfb; fail bfa bfp-a gh-app 401 3
scratch_rm "$H/state" && echo not-a-dir > "$H/state"
refresh --alert; check "F12 state/ not writable: refresh rc" "$RRC" 0
bfor bfp-a; check "F12 state/ not writable: the answer still prints" "$OUT" bfa
check "F12 state/ not writable: rc" "$RC" 0

# ── F13 the hub project ────────────────────────────────────────────────────
fresh f13; export HUB_BOX_NAME=bfhub
order project-1 bfhub bfb; fail bfhub project-1 gh-app 401 3
check "F13 static is local" "$(static project-1)" local
refresh --alert; bfor project-1; check "F13 hub bad" "$OUT" bfb
fail bfhub project-1 gh-app ok
refresh --alert; bfor project-1; check "F13 hub good" "$OUT" local
unset HUB_BOX_NAME

# ── F14 unknown project ────────────────────────────────────────────────────
fresh f14; order bfp-a bfa bfb; fail bfa bfp-a gh-app 401 3; refresh
: > "$CURL_LOG"
bfor no-such-project
check "F14 rc" "$RC" 1
check "F14 output" "$OUT" ""
check "F14 GETs" "$(gets)" 0

# ── F15 an expired file ────────────────────────────────────────────────────
fresh f15; order bfp-a bfa bfb; fail bfa bfp-a gh-app 401 3
refresh; bfor bfp-a; check "F15 inside max age" "$OUT" bfb
BOX_FAILOVER_NOW=1795000179 bfor bfp-a; check "F15 one second before until" "$OUT" bfb
BOX_FAILOVER_NOW=1795000180 bfor bfp-a; check "F15 at until: fleet.conf" "$OUT" bfa
knob lib.box-failover.box_failover_max_age_s 600
refresh; BOX_FAILOVER_NOW=1795000500 bfor bfp-a; check "F15 the max-age row moves until" "$OUT" bfb

# ── F16 a failed alert call is not recorded ────────────────────────────────
fresh f16; order bfp-a bfa bfb; fail bfa bfp-a gh-app 401 3
chmod -x "$H/bin/alert-line.sh"
refresh --alert; bfor bfp-a; check "F16 switched without the alert" "$OUT" bfb
check "F16 not recorded" "$(jq -r '.alerted["bfp-a"] // "none"' "$H/state/box-failover.json" 2>/dev/null)" none
chmod +x "$H/bin/alert-line.sh"
refresh --alert; check "F16 the next refresh alerts" "$(alerts 'box-failover: bfp-a moved')" 1

# ── R1 box-for.sh makes no request and writes nothing ──────────────────────
fresh r1; order bfp-a bfa bfb; fail bfa bfp-a gh-app 401 3
: > "$CURL_LOG"
R1OUT=""
for i in $(seq 1 20); do bfor bfp-a; R1OUT="$R1OUT$OUT$RC "; done
check "R1 20 calls print the fleet.conf answer" "$R1OUT" "$(printf 'bfa0 %.0s' $(seq 1 20))"
check "R1 0 curl calls" "$(wc -l < "$CURL_LOG" | tr -d ' ')" 0
check "R1 state/ stays empty" "$(find "$H/state" -mindepth 1 | wc -l | tr -d ' ')" 0

# ── N1 no host address in a new file; every curl went to the fake host ────
NEW="bin/lib/box-failover.sh bin/box-failover-refresh.sh worker/jobs/src/routes/box-failover.js
     worker/jobs/test/route-table.d/bh-10454-box-failover.txt catalog/lanes.d/_lib.box-failover.json
     catalog/lanes.d/box-failover-refresh.json cron/lanes/787-box-failover-refresh.cron
     catalog/state-paths.d/10454-box-failover.json docs/verification-map/entries/box-failover.md"
for f in $NEW; do
  [ -e "$DIR/$f" ] || { bad "N1 $f missing"; continue; }
  grep -nE '\b[0-9]{1,3}\.[0-9]{1,3}\.[0-9]{1,3}\.[0-9]{1,3}\b' "$DIR/$f" && bad "N1 $f holds an IPv4 address" || ok
done
ALLC=$(cat "$T"/*-curl.log 2>/dev/null)
[ -n "$ALLC" ] && ok || bad "N1 no curl call logged at all"
check "N1 curl calls off the fake host" "$(grep -vc ' https://jobs.test/' <<<"$ALLC")" 0

echo "box-failover: $PASS passed, $FAIL failed"
[ "$FAIL" = 0 ]
