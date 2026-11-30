#!/bin/bash
# tests/daily-digest-break-it.bh-10593-test.sh — BH-10593 (BH-10211 scope 3):
# the "Break-it on <day>" line of the daily digest, so a silent break-it lane
# shows the next morning.
#
# The lane cases run the SHIPPED bin/daily-digest.sh from a scratch harness the
# way tests/daily-digest-approve-block.bh-9501-test.sh does: bin/beat.sh,
# bin/lane-alert.sh and bin/archie-tg-send.sh are shims, a fake `curl` first in
# PATH is the jobs worker, and the REAL dd_render renders. The fake worker answers
#   /api/metrics/daily-digest  the fixture day in $T/route.json;
#   /api/metrics/break-it      $T/bi.json (or the raw $T/bi.body) with the
#                              status in $T/bi.code;
#   any other GET              404 (left out).
#
#   D1  a route body: merged verbatim as .break_it and one `Break-it on <day>:`
#       line with each number; the request is GET /api/metrics/break-it?day=<D>
#   D2  tiered_none > 0 shows `(N medium/high)`; lead_rows 0 is the
#       `no lead reviews` line
#   D3  404: no key, no line, one note; 500 / html / ok:false / off-contract /
#       transport: {ok:false} and one n/a line; never an alert
#   D4  an otherwise empty day stays empty; no ALERTS line
#   R1  the render: no key = no line, and a render with the key minus its
#       line is byte-identical to the no-key render
#   M1  mutation: the lane's merge removed makes D1 red
#
# Run: HARNESS_TEST_SANDBOX=1 bash tests/daily-digest-break-it.bh-10593-test.sh
set -uo pipefail
. "$(dirname "$0")/lib/scratch.sh" || exit 1
DIR=$(cd "$(dirname "$0")/.." && pwd)
command -v jq >/dev/null 2>&1 || { echo "daily-digest-break-it: jq is required"; exit 1; }

PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); }
bad() { FAIL=$((FAIL+1)); echo "FAIL: $1"; }
check() { if eval "$2"; then ok; else bad "$1"; fi; }

for f in "$DIR/bin/daily-digest.sh" "$DIR/bin/lib/daily-digest-render.sh" \
         "$DIR/worker/jobs/src/routes/break-it-daily.js" "$DIR/worker/jobs/src/lib/break-it-daily.js" \
         "$DIR/worker/jobs/test/route-table.d/bh-10593-break-it-daily.txt"; do
  [ -f "$f" ] && ok || bad "missing $f"
done

FIX="$DIR/tests/fixtures/daily-digest/fixture-day.json"
EMPTYFIX="$DIR/tests/fixtures/daily-digest/empty-day.json"
RENDER="$DIR/bin/lib/daily-digest-render.sh"

H="$T/h"
mkdir -p "$H/catalog" "$H/env" "$T/fakebin"
cp -rs "$DIR/bin" "$H/bin"
cp -r "$DIR/catalog/lanes.d" "$DIR/catalog/switches.d" "$H/catalog/"
: > "$H/env/global.env"
rm -f "$H/bin/lane-alert.sh" "$H/bin/beat.sh" "$H/bin/archie-tg-send.sh"
cat > "$H/bin/lane-alert.sh" <<'SH'
#!/bin/bash
printf '%s\n' "$*" >> "$FXT/alerts.log"
exit 0
SH
cat > "$H/bin/beat.sh" <<'SH'
#!/bin/bash
printf '%s\n' "$1" >> "$FXT/beats"
exit 0
SH
# BH-4779: Archie's Telegram transport, captured where the beats were.
cat > "$H/bin/archie-tg-send.sh" <<'SH'
#!/bin/bash
jq -nc --arg a "$1" --arg l "$2" '{akey: $a, line: $l}' >> "$FXT/beats"
exit "$(cat "$FXT/beat.rc" 2>/dev/null || echo 0)"
SH
chmod +x "$H/bin/lane-alert.sh" "$H/bin/beat.sh" "$H/bin/archie-tg-send.sh"
LANE="$H/bin/daily-digest.sh"

cat > "$T/fakebin/curl" <<'SH'
#!/bin/bash
m=GET; body=""; prev=""; wfmt=0
for a in "$@"; do
  case "$prev" in
    -X) m="$a" ;;
    --data-binary|-d) body="$a" ;;
    -w) wfmt=1 ;;
  esac
  prev="$a"
done
case "$body" in @*) body=$(cat "${body#@}") ;; esac
url="${!#}"
case "$url" in "$JOBS_URL"*) ;; *) exit 7 ;; esac
path="${url#"$JOBS_URL"}"
case "$path" in /api/metrics/break-it*) [ -f "$FXT/bi.down" ] && exit 7 ;; esac
case "$path" in
  /api/settings*|/api/flags*|/api/lanes*) ;;
  *) printf '%s %s %s\n' "$m" "$path" "$body" >> "$REQLOG" ;;
esac
code=200; out='{"ok":true}'
case "$m $path" in
  "GET /api/settings"*)
    out=$(jq -c '{settings: .}' "$FXT/settings.json" 2>/dev/null || echo '{"settings":[]}') ;;
  *" /api/ledger"*)
    if [ "$m" = GET ]; then
      k=$(printf '%s' "$path" | sed -n 's/.*[?&]kind=\([^&]*\).*/\1/p')
      v=$(printf '%s' "$path" | sed -n 's/.*[?&]key=\([^&]*\).*/\1/p')
      row=$(jq -c --arg i "$k/$v" '.[$i] // empty' "$FXT/ledger.json")
      if [ -n "$row" ]; then out=$(jq -nc --argjson r "$row" '{ledger: $r}'); else code=404; out='{"error":"not found"}'; fi
    else
      jq --argjson b "$body" '.[$b.kind + "/" + $b.key] = {status: $b.status, detail: ($b.detail // "")}' \
        "$FXT/ledger.json" > "$FXT/ledger.tmp" && mv "$FXT/ledger.tmp" "$FXT/ledger.json"
    fi ;;
  "GET /api/metrics/daily-digest"*) out=$(cat "$FXT/route.json") ;;
  "GET /api/metrics/break-it"*)
    code=$(cat "$FXT/bi.code" 2>/dev/null || echo 200)
    if [ -f "$FXT/bi.body" ]; then out=$(cat "$FXT/bi.body"); else out=$(cat "$FXT/bi.json"); fi ;;
  "GET "*) code=404; out='{"error":"not found"}' ;;
esac
printf '%s' "$out"
[ "$wfmt" = 1 ] && printf '\n%s' "$code"
exit 0
SH
chmod +x "$T/fakebin/curl"

REQLOG="$T/reqlog"
export HARNESS="$H" FXT="$T" REQLOG \
  JOBS_URL=https://jobs.invalid JOBS_RETRIES=0 HARNESS_SECRET=test JOBS_BOX=hub \
  CONSOLE_PAGES_URL=https://console.invalid/ PATH="$T/fakebin:$PATH"
unset DAILY_DIGEST_ENABLED DAILY_DIGEST_SEND_HOUR_UTC DAILY_DIGEST_MAX_ITEMS DAILY_DIGEST_TEXT_MAX_CHARS \
  DAILY_DIGEST_REBUILD_LOOP_MIN DAILY_DIGEST_HUMAN_ACTORS DAILY_DIGEST_LLM_SUMMARY DAILY_DIGEST_LLM_MAX_USD \
  DAILY_DIGEST_GAP_MIN_USD DAILY_DIGEST_GAP_DAYS DAILY_DIGEST_GAP_LOOKBACK_DAYS DAILY_DIGEST_GAP_STAGES \
  DAILY_DIGEST_APPROVE_BLOCK_DAYS DAILY_DIGEST_NOW DAILY_DIGEST_FIXTURE NEEDS_HUMAN_TRIP_COUNT \
  LEAD_REVIEW_SPOTCHECK_PCT LANE_GATE_DISABLE BEAT_STRICT DD_TIMED 2>/dev/null || true

D=2026-09-29
NOW=1790751900          # 2026-09-30T07:05:00Z, so D is 2026-09-29
SD="$H/state/daily-digest"
C=https://console.invalid
CT=https://console.test

# bi_fixture <clean> <failed> <cases> <cnr> <none> <tiered_none>: the body the route answers.
bi_fixture() {
  jq -nc --arg d "$D" --argjson c "$1" --argjson f "$2" --argjson fc "$3" --argjson x "$4" --argjson n "$5" --argjson tn "$6" \
    '{ok: true, day: $d, from: ($d + "T00:00:00Z"), to: "next", lead_rows: ($c + $f + $x + $n),
      kinds: {clean: $c, failed: $f, could_not_run: $x, none: $n}, failed_cases: $fc, tiered_none: $tn}'
}

reset() {
  local p
  for p in "$T/beats" "$T/alerts.log" "$T/ledger.json" "$T/route.json" "$T/bi.json" "$T/bi.body" "$T/bi.code" \
    "$T/bi.down" "$T/settings.json" "$H/state" "$H/logs" "$H/locks" "$H/flags"; do
    scratch_rm "$p" || exit 1
  done
  : > "$REQLOG"
  echo '{}' > "$T/ledger.json"; echo '[]' > "$T/settings.json"
  jq --arg d "$D" '.day = $d' "$FIX" > "$T/route.json"
  bi_fixture 3 2 5 4 7 0 > "$T/bi.json"
}
run() {
  env HARNESS_TEST_SANDBOX=1 DAILY_DIGEST_NOW="$NOW" "$@" bash "$LANE" > "$T/out" 2>&1
  echo $? > "$T/rc"
}
n_beat() { local n; n=$(wc -l 2>/dev/null < "$T/beats"); printf '%s' "${n:-0}" | tr -d ' '; }
line() { sed -n "${1:-1}p" "$T/beats" | jq -r .line; }
summary() { tail -1 "$H/logs/daily-digest.log" 2>/dev/null; }
biq() { grep '^GET /api/metrics/break-it' "$REQLOG"; }
notes() { cat "$H/logs/daily-digest.notes.log" 2>/dev/null; }
has() { grep -qF -- "$2" <<<"$1"; }
NAME="Break-it"

# ── D1: the body merges verbatim and renders one line ───────────────────────
reset; run
L=$(line)
check "D1 rc 0 ($(cat "$T/out"))" '[ "$(cat "$T/rc")" = 0 ]'
check "D1 one beat ($(n_beat))" '[ "$(n_beat)" = 1 ]'
check "D1 the request ($(biq))" '[ "$(biq)" = "GET /api/metrics/break-it?day=$D " ]'
check "D1 the line: $(grep -F "$NAME" <<<"$L")" \
  'grep -qxF "Break-it on $D: 3 clean, 2 failed (5 cases), 4 could-not-run; 7 lead reviews with no result (0 medium/high). $C/" <<<"$L"'
F='[.ok, .day, .lead_rows, .kinds.clean, .kinds.failed, .kinds.could_not_run, .kinds.none, .failed_cases, .tiered_none]'
check "D1 state json .break_it carries the answer's fields" '[ "$(jq -c ".break_it | $F" "$SD/$D.json")" = "$(jq -c "$F" "$T/bi.json")" ]'
check "D1 the state json carries every route key verbatim" \
  'jq -e --slurpfile r "$T/route.json" ". as \$s | \$r[0] | to_entries | all(.value == \$s[.key])" "$SD/$D.json" >/dev/null'
check "D1 summary sent=1 ($(summary))" 'summary | grep -q " sent=1 empty=0 "'
check "D1 no alert" '[ ! -s "$T/alerts.log" ]'

# ── D2: the silent-lane number, and a day with no lead review ───────────────
reset; bi_fixture 0 0 0 0 42 40 > "$T/bi.json"; run
check "D2 tiered_none 40 shows ($(line | grep -F "$NAME"))" \
  'line | grep -qxF "Break-it on $D: 0 clean, 0 failed (0 cases), 0 could-not-run; 42 lead reviews with no result (40 medium/high). $C/"'
reset; bi_fixture 0 0 0 0 0 0 > "$T/bi.json"; run
check "D2 lead_rows 0 ($(line | grep -F "$NAME"))" 'line | grep -qxF "Break-it: no lead reviews on $D. $C/"'

# ── D3: 404 left out; any other failure is n/a; never an alert ──────────────
reset; echo 404 > "$T/bi.code"; echo '{"error":"unknown endpoint","worker":"harness-jobs"}' > "$T/bi.body"; run
check "D3 404: sent ($(summary))" '[ "$(n_beat)" = 1 ] && summary | grep -q " sent=1 "'
check "D3 404: no key in the state json" '[ "$(jq "has(\"break_it\")" "$SD/$D.json")" = false ]'
check "D3 404: no line in the text" '! grep -qF "$NAME" <<<"$(line)"'
check "D3 404: one note ($(notes))" '[ "$(notes | grep -c "break-it: GET /api/metrics/break-it answered 404")" = 1 ]'
check "D3 404: no alert" '[ ! -s "$T/alerts.log" ]'
for how in 500 html notok offcontract nokinds transport; do
  reset
  case "$how" in
    500) echo 500 > "$T/bi.code"; echo '{"error":"boom"}' > "$T/bi.body" ;;
    html) printf '<html>oops</html>' > "$T/bi.body" ;;
    notok) echo '{"ok":false,"error":"x"}' > "$T/bi.body" ;;
    offcontract) bi_fixture 1 0 0 0 0 0 | jq -c '.kinds.clean = "1"' > "$T/bi.body" ;;
    nokinds) bi_fixture 1 0 0 0 0 0 | jq -c 'del(.kinds)' > "$T/bi.body" ;;
    transport) touch "$T/bi.down" ;;
  esac
  run
  L=$(line)
  check "D3 $how: one beat ($(n_beat))" '[ "$(n_beat)" = 1 ]'
  check "D3 $how: n/a line ($(grep -F "$NAME" <<<"$L"))" 'has "$L" "Break-it: n/a (read failed"'
  check "D3 $how: no count" '! has "$L" "Break-it on "'
  check "D3 $how: no alert ($(cat "$T/alerts.log" 2>/dev/null))" '[ ! -s "$T/alerts.log" ]'
  check "D3 $how: state json ok:false" '[ "$(jq -r .break_it.ok "$SD/$D.json")" = false ]'
done

# ── D4: the line never makes a day not empty ────────────────────────────────
reset; jq --arg d "$D" '.day = $d' "$EMPTYFIX" > "$T/route.json"; run
check "D4 summary empty=1 ($(summary))" 'summary | grep -q " sent=1 empty=1 "'
check "D4 state json .empty is still true" '[ "$(jq -r .empty "$SD/$D.json")" = true ]'
check "D4 the line still renders" 'line | grep -qF "Break-it on $D: 3 clean"'
check "D4 no ALERTS line" '[ ! -s "$T/alerts.log" ] && ! grep -rqs "break-it" "$H/logs/ALERTS.log"'

# ── R1: the render ──────────────────────────────────────────────────────────
render() { bash -c '. "$1" || exit 9; shift; dd_render "$@"' _ "$RENDER" "$1" "https://console.test/" - 0 5 -; }
FD=$(jq -r .day "$FIX")
jq --slurpfile b <(bi_fixture 1 1 2 1 1 1) '.break_it = $b[0]' "$FIX" > "$T/r1.json"
R1=$(render "$T/r1.json"); NOKEY=$(render "$FIX")
check "R1 the line (day from .break_it.day)" 'grep -qxF "Break-it on $D: 1 clean, 1 failed (2 cases), 1 could-not-run; 1 lead reviews with no result (1 medium/high). $CT/" <<<"$R1"'
check "R1 no key: no line" '! grep -qF "Break-it" <<<"$NOKEY"'
check "R1 with the key minus its line = the no-key render" '[ "$(grep -vF "Break-it" <<<"$R1")" = "$NOKEY" ]'
jq '.break_it = {ok:false, error:"read failed (http=500)"}' "$FIX" > "$T/r3.json"
check "R1 ok:false is n/a" 'render "$T/r3.json" | grep -qxF "Break-it: n/a (read failed: read failed (http=500)) $CT/"'

# ── M1: the lane's merge removed makes D1 red (D1 of build-discipline) ──────
mutate() { rm -f "$1"; sed "$2" "$3" > "$1"; }
mutate "$LANE" 's/\.break_it = \$b\[0\]/./' "$DIR/bin/daily-digest.sh"; chmod +x "$LANE"
check "M1 the mutation changed the lane" '! cmp -s "$LANE" "$DIR/bin/daily-digest.sh"'
reset; run
check "M1 no merge: .break_it goes missing" '[ "$(jq -r .break_it.ok "$SD/$D.json")" != true ]'
check "M1 no merge: the line goes missing" '! grep -qF "Break-it on" <<<"$(line)"'
rm -f "$LANE"; ln -s "$DIR/bin/daily-digest.sh" "$LANE"

echo "daily-digest-break-it: $PASS passed, $FAIL failed"
[ "$FAIL" = 0 ]
