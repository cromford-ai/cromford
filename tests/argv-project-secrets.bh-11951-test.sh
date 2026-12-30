#!/bin/bash
# tests/argv-project-secrets.bh-11951-test.sh — migration tokens, board tokens
# and the Telegram bot URL stay out of curl's arguments (BH-11972, BH-11951.1).
# `ps` shows every process's argv to every user of the machine.
#
# One case per script. It runs the REAL script in a scratch harness, with curl as
# a recording stub:
#   M  check-migration-prs, apply-migrations (tick and --files), migration-autopilot
#   B  triage-gate, board-fetch, split-watchdog
#   T  lane-alert --critical, chat-media (getFile and the download)
# Each case runs twice:
#   1  lib present: every URL the case names got a call that carries the exact
#      secret on the header or config channel, the script did its work, and no
#      argument of any curl call holds a secret. 0 calls is a FAIL, never a skip.
#   2  bin/lib/curl-auth.sh removed: 0 calls with a project secret, no secret in
#      an argument, and the script takes the path it takes on a failed request.
# N: a token with a line break makes no call and takes the failed-request path.
# C: the ceiling on the class, bin/curl-bearer-argv-lint.sh --all, on a fixture tree
#   and on this checkout.
#
# curl, gh and the harness helpers that are not under test are stubs. 0 network calls.
# Run from anywhere: HARNESS_TEST_SANDBOX=1 bash tests/argv-project-secrets.bh-11951-test.sh
# hub-load: stubs bin/jobs-client.sh; the curl calls under test are only reachable through the real scripts, so each script runs whole.
set -uo pipefail
. "$(dirname "$0")/lib/scratch.sh" || exit 1
DIR=$(cd "$(dirname "$0")/.." && pwd)
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); }
bad() { FAIL=$((FAIL+1)); echo "FAIL: $1"; }
eq()  { [ "$2" = "$3" ] && ok || bad "$1: want [$3] got [$2]"; }
has() { grep -qF -- "$3" <<<"$2" && ok || bad "$1: no [$3] in [$(head -c 400 <<<"$2")]"; }
for c in git jq flock; do command -v "$c" >/dev/null || { echo "FAIL: $c is missing on this box"; exit 1; }; done

MIG=fixture-11972-migration; INT=fixture-11972-internal; BOT=fixture-11972-bot
APP=https://app.invalid; TG=https://api.telegram.org
H="$T/h"; FB="$T/fakebin"; ANS="$T/ans"; FILE=0001_x.sql
mkdir -p "$H/bin/lib" "$H/env" "$H/logs" "$H/locks" "$H/state" "$H/flags" "$H/builds" "$H/prompts" "$FB" "$ANS" "$T/media"
export HARNESS="$H" HARNESS_ENV_DIR="$H/env" FLEET_CONF="$H/fleet.conf" LANE_GATE_DISABLE=1 ORCHESTRATOR="$T/orc" \
       JOBS_RETRIES=0 PATH="$FB:$PATH" ANS TMPDIR="$T" LOCKF="$H/locks/migration-autopilot-project-1.lock"
unset MIGRATION_TOKEN INTERNAL_TOKEN TELEGRAM_BOT_TOKEN VERSION_URL
printf 'project-1 Example/m %s /api/board 2 local\n' "$APP" > "$H/fleet.conf"
printf 'HARNESS_SECRET=fixture-11972-harness\nJOBS_URL=https://jobs.invalid\nTELEGRAM_BOT_TOKEN=%s\n' "$BOT" > "$H/env/global.env"
penv() { printf 'PROJECT_1_API_BASE=%s\nproject-1_INTERNAL_API_TOKEN=%s\nMIGRATION_TOKEN=%s\n' "$APP" "$INT" "$1" > "$H/env/project-1.env"; } # fixture-hygiene-allow: the values are the fixture tokens above
penv "$MIG"

# --- the recording curl: argv, url and the off-argv channels, one set per call -
cat > "$FB/curl" <<'FAKE'
#!/bin/bash
n=$BASHPID; while ! ( set -C; : > "$REC/$n.lock" ) 2>/dev/null; do n=$((n+1)); done
printf '%s\n' "$@" > "$REC/$n.argv"
: > "$REC/$n.hdr"; w=""; o=""; url=""; d=""
while [ $# -gt 0 ]; do
  case "$1" in
    -H) case "$2" in @*) cat "${2#@}" >> "$REC/$n.hdr" ;; esac; shift ;;
    -K) c=$(cat "$([ "$2" = - ] && echo /dev/stdin || echo "$2")"); shift
        u=$(sed -n 's/^url = "\(.*\)"$/\1/p' <<<"$c"); [ -z "$u" ] || url=$u
        sed -n 's/^header = "\(.*\)"$/\1/p' <<<"$c" >> "$REC/$n.hdr" ;;
    -w) w=$2; shift ;;
    -o) o=$2; shift ;;
    -d|--data-urlencode) d=$2; shift ;;
    -X|--max-time|-m|--data-binary|--connect-timeout|--max-filesize|-D) shift ;;
    http://*|https://*) url=$1 ;;
  esac
  shift
done
printf '%s\n' "$url" > "$REC/$n.url"
# The autopilot holds its lock on fd 9, the fd that curl_auth uses.
[ ! -e "$LOCKF" ] || ! flock -n "$LOCKF" true || echo free >> "$REC/lock-state"
b='{}'
case "$url" in
  */api/internal/version) b="{\"sha\":\"$(cat "$ANS/sha")\"}" ;;
  */api/internal/migrations/status)
    if [ -e "$ANS/applied" ]; then b='{"applied":[{"filename":"0001_x.sql"}],"pending":[]}'
    else b='{"applied":[],"pending":[{"filename":"0001_x.sql","checksum":"c1"}]}'; fi ;;
  */api/internal/migrations/apply) printf '%s\n' "$d" > "$ANS/applied"; b='{"ok":true,"status":"applied"}' ;;
  */api/board/boards) b='[{"id":"b1","name":"Board","keyPrefix":"T"}]' ;;
  */api/board/boards/b1/tickets) b='{"tickets":[{"id":9,"key":"T-9","title":"t","status":"todo","waitingOn":"team","children":[{"id":11,"key":"T-11","status":"todo"}]},{"id":11,"key":"T-11","title":"c","status":"todo","children":[]}]}' ;;
  */api/board/tickets/9) b='{"id":9,"title":"a real ticket","comments":[]}' ;;
  */getFile) b='{"ok":true,"result":{"file_path":"photos/file_7.jpg"}}' ;;
  */file/bot*) b=telegram-bytes ;;
esac
if [ -n "$o" ]; then printf '%s' "$b" > "$o"; else printf '%s' "$b"; fi
w=${w//'\n'/$'\n'}
printf '%s' "${w//'%{http_code}'/200}"
FAKE
# gh: one merged migration PR, in the shape each lane asks for.
cat > "$FB/gh" <<'FAKE'
#!/bin/bash
case "$*" in
  *"--limit 15"*)  printf '5\ta title\t0001_x.sql\n' ;;
  *"--limit 100"*) jq -nc --arg o "$(cat "$ANS/sha")" '[{number:5,author:{login:"operator"},mergeCommit:{oid:$o},files:[{path:"scripts/migrations/0001_x.sql"}]}]' ;;
esac
FAKE

# --- helpers of the harness that are not under test, written first -------------
# (scratch_install_closure never overwrites a file that is there.)
printf '#!/bin/bash\nprintf "%%s\\n" "$*" >> "$ANS/beats"\n' > "$H/bin/beat.sh"
printf '#!/bin/bash\necho appliable\n' > "$H/bin/check-migration-appliable.sh"
printf '#!/bin/bash\nexit 0\n' > "$H/bin/transcribe.sh"
# The jobs client: reachable, and no row for anything.
cat > "$H/bin/jobs-client.sh" <<'EOF'
#!/bin/bash
job_ledger_get() { return 2; }; job_ledger_put() { printf '%s\n' "$*" >> "$ANS/ledger"; }
job_open() { :; }; job_update() { :; }; job_rows() { :; }; queue_list() { :; }; queue_get() { return 2; }
flag_active() { return 1; }; setting_get() { return 2; }; settings_get() { return 2; }
return 0 2>/dev/null || exit 0
EOF
chmod +x "$FB"/* "$H"/bin/*.sh
# The board adapter (split-watchdog's second read) resolves the host first.
. "$(dirname "$0")/lib/board-net.bh-11972.sh" || exit 1
board_getent "$FB" || exit 1
for s in check-migration-prs apply-migrations migration-autopilot triage-gate board-fetch split-watchdog lane-alert chat-media fleet-conf internal-token-for; do
  scratch_install_closure "bin/$s.sh" "$H" >/dev/null || bad "closure of bin/$s.sh"
done
scratch_install_closure bin/lib/curl-auth.sh "$H" >/dev/null || bad "closure of bin/lib/curl-auth.sh"

R="$T/repo"; git init -q -b main "$R"
git -C "$R" config user.email t@example.invalid; git -C "$R" config user.name t
echo r > "$R/README.md"; git -C "$R" add -A; git -C "$R" commit -qm init
mkdir -p "$R/scripts/migrations"; echo 'ALTER TABLE t ADD COLUMN c text;' > "$R/scripts/migrations/$FILE"
git -C "$R" add -A; git -C "$R" commit -qm add; git -C "$R" rev-parse HEAD > "$ANS/sha"

# --- one function per case ----------------------------------------------------
c_check()     { touch "$ANS/applied"; bash "$H/bin/check-migration-prs.sh"; }
c_apply()     { bash "$H/bin/apply-migrations.sh" project-1 --files "$FILE"; }
c_tick()      { bash "$H/bin/apply-migrations.sh" project-1; }
c_autopilot() { MIGRATION_AUTOPILOT_REPO_DIR="$R" bash "$H/bin/migration-autopilot.sh" project-1; }
# The seed is one fetch; the tick after it is the second. A failed seed leaves no
# state, so an old one is put there: else the tick answers before it fetches.
c_gate()      { bash "$H/bin/triage-gate.sh" project-1 --seed; date +%s > "$H/state/project-1.gate-meta"
                [ -e "$H/state/project-1.gate.json" ] || echo '{}' > "$H/state/project-1.gate.json"; bash "$H/bin/triage-gate.sh" project-1; }
c_fetch()     { INTERNAL_TOKEN="$INT" bash "$H/bin/board-fetch.sh" "$APP/api/board/tickets/9"; }
c_fetch_fallback() { HARNESS_SECRET="$INT" bash "$H/bin/board-fetch.sh" "$APP/api/board/tickets/9"; }
# TRK_BOARD_TOKEN_STDIN: the board list goes through the adapter, whose own argv
# form has its own suite (tests/tracker-board-argv.bh-11951-test.sh).
c_split()     { TRK_BOARD_TOKEN_STDIN=1 SPLIT_WATCHDOG_PROJECTS=project-1 bash "$H/bin/split-watchdog.sh" project-1; cat "$H/logs/split-watchdog.log"; }
c_dm()        { : > "$H/flags/monitor-off"; ALERT_CRITICAL_BATCH_S=0 LANE_ALERT_DM_CHAT=42 bash "$H/bin/lane-alert.sh" --critical fixture-lane "the gate is down"; }
c_media()     { echo '{"text":"look","media":[{"kind":"photo","file_id":"F7"}]}' > "$T/payload.json"
                ORC_MEDIA_DIR="$T/media" bash "$H/bin/chat-media.sh" "$T/payload.json"; }

# run_case <1|2> <fn> — RC, OUT (stdout and stderr), ALERTS, MLOG.
run_case() {
  export REC="$T/rec-$1-$2"; mkdir -p "$REC"
  rm -f "$ANS/applied" "$ANS/beats" "$ANS/ledger" "$H/flags/"* "$T/media/"*
  scratch_rm "$H/logs"; scratch_rm "$H/state"; mkdir -p "$H/logs" "$H/state"
  "$2" > "$REC/out" 2>&1 < /dev/null; RC=$?
  OUT=$(cat "$REC/out"); ALERTS=$(cat "$H/logs/ALERTS.log" 2>/dev/null)
  MLOG=$(cat "$H/logs/migrations.log" "$H/logs/project-1.log" 2>/dev/null)
}
leaks()   { cat "$REC"/*.argv 2>/dev/null | grep -cE -- "$MIG|$INT|$BOT"; }
# carried <url> <token> — calls to that URL with the exact bearer off argv.
carried() {
  local u n=0
  for u in "$REC"/*.url; do
    [ "$(cat "$u" 2>/dev/null)" = "$1" ] || continue
    if [ -z "$2" ] || grep -qixF "Authorization: Bearer $2" "${u%.url}.hdr"; then n=$((n+1)); fi
  done
  echo "$n"
}
# secret_calls — calls that carry a project secret on any channel.
secret_calls() { local n; n=$(cat "$REC"/*.hdr "$REC"/*.url 2>/dev/null | grep -cE "$MIG|$INT|$BOT"); echo "${n:-0}"; }
sent() { [ "$(carried "$2" "$3")" -ge 1 ] && ok || bad "$1: no call to $2 with its secret off argv (urls: $(cat "$REC"/*.url 2>/dev/null | sort | uniq -c | tr '\n' ';') out: $(tail -n 3 "$REC/out"))"; }

MS="$APP/api/internal/migrations/status"; MA="$APP/api/internal/migrations/apply"; BO="$APP/api/board"

# --- 1: the lib is on the box --------------------------------------------------
clean() { eq "$1 secrets in curl's argv" "$(leaks)" 0; }
run_case 1 c_check
eq "M1 rc" "$RC" 0; sent M1 "$MS" "$MIG"; clean M1
has "M1 the app's ledger was read" "$MLOG" "already applied per app ledger ($FILE)"
[ ! -e "$ANS/beats" ] && ok || bad "M1 pinged a human for an applied file: $(cat "$ANS/beats")"

run_case 1 c_apply
eq "M2 rc" "$RC" 0; sent M2 "$MS" "$MIG"; sent M2 "$MA" "$MIG"; clean M2
eq "M2 answer" "$(jq -r .status <<<"$OUT")" applied
eq "M2 the POST body" "$(jq -r .filename "$ANS/applied")" "$FILE"

run_case 1 c_tick
eq "M2t rc" "$RC" 0; sent M2t "$MA" "$MIG"; clean M2t

run_case 1 c_autopilot
eq "M3 rc" "$RC" 0; clean M3
sent M3 "$APP/api/internal/version" "$INT"; sent M3 "$MS" "$MIG"; sent M3 "$MA" "$MIG"
eq "M3 the POST body" "$(jq -r '"\(.filename) \(.actor)"' "$ANS/applied" 2>/dev/null)" "$FILE autopilot"
has "M3 the ledger row" "$(cat "$ANS/ledger" 2>/dev/null)" "project-1 $FILE applied PR#5"
[ ! -e "$REC/lock-state" ] && ok || bad "M3 the lane lost its lock during a call"
[ -e "$LOCKF" ] && ok || bad "M3 the lock file is not where the probe looks"
rm -f "$LOCKF"

run_case 1 c_gate
eq "B1 rc" "$RC" 0; sent B1 "$BO/boards" "$INT"; sent B1 "$BO/boards/b1/tickets" "$INT"; clean B1
has "B1 the seed" "$OUT" "SEEDED 2 tickets"; has "B1 the tick" "$OUT" "SKIP no-change"

for f in c_fetch c_fetch_fallback; do
  run_case 1 "$f"
  eq "B2 $f rc" "$RC" 0; sent "B2 $f" "$BO/tickets/9" "$INT"; clean "B2 $f"
  has "B2 $f the ticket" "$OUT" "a real ticket"
done

run_case 1 c_split
eq "B3 rc" "$RC" 0; sent B3 "$BO/boards/b1/tickets" "$INT"; clean B3
has "B3 the family was found" "$OUT" "families=1 "

run_case 1 c_dm
eq "T1 rc" "$RC" 0; sent T1 "$TG/bot$BOT/sendMessage" ""; clean T1
has "T1 the chat" "$(cat "$REC"/*.argv 2>/dev/null)" "chat_id=42"
has "T1 the text" "$(cat "$REC"/*.argv 2>/dev/null)" "the gate is down"
grep -q 'DM to the operator FAILED' <<<"$ALERTS" && bad "T1 a delivered DM was reported failed" || ok

run_case 1 c_media
eq "T2 rc" "$RC" 0; sent T2 "$TG/bot$BOT/getFile" ""; sent T2 "$TG/file/bot$BOT/photos/file_7.jpg" ""; clean T2
has "T2 the file id" "$(cat "$REC"/*.argv 2>/dev/null)" "file_id=F7"
eq "T2 the saved bytes" "$(cat "$T/media/"* 2>/dev/null)" telegram-bytes
has "T2 the message" "$OUT" "[attachment: $T/media/"

# --- N: a token curl_auth refuses ----------------------------------------------
penv "\$'$MIG\\nx'"
run_case N c_apply
eq "N rc" "$RC" 1; eq "N answer" "$(jq -r .status <<<"$OUT")" "request failed"
eq "N calls" "$(secret_calls)" 0; clean N
penv "$MIG"

# --- 2: the lib is not on the box ----------------------------------------------
rm -f "$H/bin/lib/curl-auth.sh"
none() { eq "$1 rc" "$RC" "$2"; eq "$1 calls with a secret" "$(secret_calls)" 0; clean "$1"; }
run_case 2 c_check;     none M1x 0; has "M1x a human is asked" "$MLOG" "MIGRATION-PR merged: #5"
run_case 2 c_apply;     none M2x 5; eq "M2x answer" "$OUT" '{"status":"no-endpoint"}'
run_case 2 c_tick;      none M2tx 0; eq "M2tx says nothing" "$OUT$ALERTS" ""
run_case 2 c_autopilot; none M3x 0; has "M3x the log" "$MLOG" "version endpoint $APP/api/internal/version not answering"
[ ! -e "$ANS/applied" ] && ok || bad "M3x applied a migration"
rm -f "$LOCKF"
run_case 2 c_gate;      none B1x 0; has "B1x the seed" "$OUT" SEED-FAILED; has "B1x the gate opens" "$OUT" "RUN gate-fetch-failed"
run_case 2 c_fetch;     none B2x 0; has "B2x not a ticket" "$OUT" "BOARD-FETCH FAILED: HTTP 000"
# The adapter's own board list still goes out; the ticket list must not.
run_case 2 c_split;     eq "B3x rc" "$RC" 0; clean B3x
eq "B3x no ticket read" "$(carried "$BO/boards/b1/tickets" "")" 0
has "B3x unknown, not zero" "$OUT" "families=0 acted=0 skipped=0 deferred=1"
run_case 2 c_dm;        none T1x 0; has "T1x says so" "$ALERTS" "DM to the operator FAILED (curl)"
run_case 2 c_media;     none T2x 0; has "T2x says so" "$OUT" "[photo attachment: download failed"

# --- C: the ceiling, bin/curl-bearer-argv-lint.sh --all -------------------------
# C1-C3 the rule, C4 two rows for one path, C5 the scan set, C6 not a git tree,
# C7 an answer it cannot give is rc 2, C8 this checkout.
# The bearer lines are assembled from parts, so this file holds none.
LINT="$DIR/bin/curl-bearer-argv-lint.sh"; Z='$'; AB="authorization: Bearer"
SITE="curl -H \"$AB ${Z}K\" x"
C="$T/c"; ROWS="$C/catalog/curl-bearer-argv.d"
put() { mkdir -p "$(dirname "$C/$1")"; local f="$C/$1"; shift; printf '%s\n' "$@" > "$f"; }
# lint_all <case> <rc> <stdout>: the exact answer of --all on the fixture tree.
lint_all() {
  local out rc; out=$(bash "$LINT" --all "$C" 2>"$T/c.err"); rc=$?
  eq "$1 rc" "$rc" "$2"; eq "$1 answer" "$out" "$3"
}
could_not() { lint_all "$1" 2 ""; has "$1 the reason" "$(cat "$T/c.err")" "$2"; }
# A here-string, a comment and a printf are clean, as in the delta mode.
put bin/a.sh '#!/bin/bash' "$SITE" "# $SITE" "curl -H @/dev/fd/3 x 3<<<\"$AB ${Z}K\"" "$SITE"
put fly/b.sh "$SITE"
put config/c.d/1.sh "printf '$AB %s\\n' \"${Z}K\" > \"${Z}hf\""
put tests/t.sh "$SITE"
put bin/curl-bearer-argv-lint.sh "$SITE"
put catalog/curl-bearer-argv.d/BH-1.tsv '# a comment' '' $'bin/a.sh\t2' $'fly/b.sh\t1' $'bin/gone.sh\t4'
git init -q -b main "$C"; git -C "$C" add -A
lint_all "C1 at the row" 0 "curl-bearer-argv: 3 site(s) in 2 file(s)"
put bin/a.sh "$SITE"
lint_all "C1 below the row" 0 "curl-bearer-argv: 2 site(s) in 2 file(s)"
put bin/a.sh "$SITE" "$SITE" 'echo ok' "$SITE"
lint_all "C2 one more site" 1 "bin/a.sh: curl-bearer-argv: secret: 3 site(s), the row allows 2 (lines 1,2,4)
curl-bearer-argv: 4 site(s) in 2 file(s)"
put bin/a.sh "$SITE"
put config/c.d/1.sh 'echo' "$SITE"
lint_all "C3 no row" 1 "config/c.d/1.sh: curl-bearer-argv: secret: 1 site(s), no row (lines 2)
curl-bearer-argv: 3 site(s) in 3 file(s)"
put config/c.d/1.sh 'echo'
put bin/a.sh "$SITE" "$SITE"
for f in BH-0 BH-2; do
  put "catalog/curl-bearer-argv.d/$f.tsv" $'bin/a.sh\t1'
  lint_all "C4 the lower row binds, from $f" 1 "bin/a.sh: curl-bearer-argv: secret: 2 site(s), the row allows 1 (lines 1,2)
curl-bearer-argv: 3 site(s) in 2 file(s)"
  rm -f "$ROWS/$f.tsv"
done
put bin/untracked.sh "$SITE"
lint_all "C5 an untracked file is not read" 0 "curl-bearer-argv: 3 site(s) in 2 file(s)"
put 'bin/a b=c.sh' "$SITE"; git -C "$C" add 'bin/a b=c.sh'
lint_all "C5 a space and = in a name" 1 "bin/a b=c.sh: curl-bearer-argv: secret: 1 site(s), no row (lines 1)
curl-bearer-argv: 4 site(s) in 3 file(s)"
rm -f "$C/bin/a b=c.sh"   # tracked, and gone from the work tree
lint_all "C5 a removed file" 0 "curl-bearer-argv: 3 site(s) in 2 file(s)"
scratch_rm "$C/.git"
lint_all "C6 no git tree: every file" 1 "bin/untracked.sh: curl-bearer-argv: secret: 1 site(s), no row (lines 1)
curl-bearer-argv: 4 site(s) in 3 file(s)"
echo 'gitdir: /nonexistent-11972' > "$C/.git"
could_not "C6 a git tree that git cannot read" "git cannot read"
rm -f "$C/.git" "$C/bin/untracked.sh"
for row in 'bin/a.sh 2' $'bin/a.sh\t' $'bin/a.sh\tmany' $'bin/a.sh\t-1' $'bin/a.sh\t02' $'bin/a.sh\t2\tx' $'tests/t.sh\t1' $'bin/a.sh\t2\r'; do
  put catalog/curl-bearer-argv.d/BH-2.tsv "$row"
  could_not "C7 the bad row [$(printf '%q' "$row")]" "BH-2.tsv:1: bad row"
done
rm -f "$ROWS"/*.tsv
could_not "C7 no catalog" "no catalog"
put catalog/curl-bearer-argv.d/BH-1.tsv '# no rows'
scratch_rm "$C/bin"; scratch_rm "$C/fly"; scratch_rm "$C/config"
could_not "C7 no files" "no files read"
bash "$LINT" --all --base HEAD "$DIR" >/dev/null 2>"$T/c.err"; eq "C7 --all with --base rc" "$?" 2
has "C7 --all with --base the reason" "$(cat "$T/c.err")" "--all takes no --base"
OUT=$(bash "$LINT" --all "$DIR" 2>&1); RC=$?
eq "C8 this checkout rc ($OUT)" "$RC" 0
grep -qE '^curl-bearer-argv: [1-9][0-9]* site\(s\) in [1-9][0-9]* file\(s\)$' <<<"$OUT" && ok || bad "C8 no count: $OUT"

echo "argv-project-secrets: $PASS passed, $FAIL failed"
[ "$FAIL" = 0 ]
