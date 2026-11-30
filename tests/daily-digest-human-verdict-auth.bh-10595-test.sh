#!/bin/bash
# tests/daily-digest-human-verdict-auth.bh-10595-test.sh — BH-10595 (BH-10211
# scope 6): the "Human verdicts on <day>" line of the daily digest, so a human
# verdict row written with only the lead token shows the next morning with its
# writer.
#
# The lane cases run the SHIPPED bin/daily-digest.sh from a scratch harness the
# way tests/daily-digest-break-it.bh-10593-test.sh does: bin/beat.sh,
# bin/lane-alert.sh and bin/archie-tg-send.sh are shims, a fake `curl` first in
# PATH is the jobs worker, and the REAL dd_render renders. The fake worker answers
#   /api/metrics/daily-digest       the fixture day in $T/route.json;
#   /api/metrics/human-verdict-auth $T/hva.json (or the raw $T/hva.body) with
#                                   the status in $T/hva.code;
#   any other GET                   404 (left out).
#
#   D1  a route body: merged verbatim as .human_verdict_auth; one `Human verdicts
#       on <day>:` line with each count and one line per lead-token group; the
#       request is GET /api/metrics/human-verdict-auth?day=<D>
#   D2  human_rows 0 prints no line; lead_token 0 prints no reviewer line
#   D3  404: no key, no line, one note; 500 / html / ok:false / off-contract /
#       transport: {ok:false} and one n/a line; never an alert
#   D4  an otherwise empty day stays empty; no ALERTS line
#   R1  the render: no key = no line, and a render with the key minus its
#       lines is byte-identical to the no-key render
#   M1  mutation: the lane's merge removed makes D1 red
#
# Run: HARNESS_TEST_SANDBOX=1 bash tests/daily-digest-human-verdict-auth.bh-10595-test.sh
set -uo pipefail
. "$(dirname "$0")/lib/scratch.sh" || exit 1
DIR=$(cd "$(dirname "$0")/.." && pwd)
command -v jq >/dev/null 2>&1 || { echo "daily-digest-human-verdict-auth: jq is required"; exit 1; }

PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); }
bad() { FAIL=$((FAIL+1)); echo "FAIL: $1"; }
check() { if eval "$2"; then ok; else bad "$1"; fi; }

for f in "$DIR/bin/daily-digest.sh" "$DIR/bin/lib/daily-digest-render.sh" \
         "$DIR/worker/jobs/src/routes/human-verdict-auth-daily.js" "$DIR/worker/jobs/src/lib/human-verdict-auth-daily.js" \
         "$DIR/worker/jobs/test/route-table.d/bh-10595-human-verdict-auth-daily.txt"; do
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
case "$path" in /api/metrics/human-verdict-auth*) [ -f "$FXT/hva.down" ] && exit 7 ;; esac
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
  "GET /api/metrics/human-verdict-auth"*)
    code=$(cat "$FXT/hva.code" 2>/dev/null || echo 200)
    if [ -f "$FXT/hva.body" ]; then out=$(cat "$FXT/hva.body"); else out=$(cat "$FXT/hva.json"); fi ;;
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

# hva_fixture <human_token> <lead_token> <other> [<groups-json>]: the body the route answers.
hva_fixture() {
  jq -nc --arg d "$D" --argjson h "$1" --argjson l "$2" --argjson o "$3" --argjson g "${4:-[]}" \
    '{ok: true, day: $d, from: ($d + "T00:00:00Z"), to: "next", human_rows: ($h + $l + $o),
      auth: {human_token: $h, lead_token: $l, other: $o}, lead_token_by_reviewer: $g}'
}
G2='[{"reviewer":"mac:fixture-2c","repo":"example-org/demo-os","n":2},{"reviewer":"box-fixture","repo":"example-org/cromford","n":1}]'

reset() {
  local p
  for p in "$T/beats" "$T/alerts.log" "$T/ledger.json" "$T/route.json" "$T/hva.json" "$T/hva.body" "$T/hva.code" \
    "$T/hva.down" "$T/settings.json" "$H/state" "$H/logs" "$H/locks" "$H/flags"; do
    scratch_rm "$p" || exit 1
  done
  : > "$REQLOG"
  echo '{}' > "$T/ledger.json"; echo '[]' > "$T/settings.json"
  jq --arg d "$D" '.day = $d' "$FIX" > "$T/route.json"
  hva_fixture 5 3 1 "$G2" > "$T/hva.json"
}
run() {
  env HARNESS_TEST_SANDBOX=1 DAILY_DIGEST_NOW="$NOW" "$@" bash "$LANE" > "$T/out" 2>&1
  echo $? > "$T/rc"
}
n_beat() { local n; n=$(wc -l 2>/dev/null < "$T/beats"); printf '%s' "${n:-0}" | tr -d ' '; }
line() { sed -n "${1:-1}p" "$T/beats" | jq -r .line; }
summary() { tail -1 "$H/logs/daily-digest.log" 2>/dev/null; }
hvq() { grep '^GET /api/metrics/human-verdict-auth' "$REQLOG"; }
notes() { cat "$H/logs/daily-digest.notes.log" 2>/dev/null; }
has() { grep -qF -- "$2" <<<"$1"; }
NAME="Human verdicts"
HEADLINE="Human verdicts on $D: 5 with the human token, 3 with only the lead token, 1 other. $C/"

# ── D1: the body merges verbatim and renders the line plus one line per group ─
reset; run
L=$(line)
check "D1 rc 0 ($(cat "$T/out"))" '[ "$(cat "$T/rc")" = 0 ]'
check "D1 one beat ($(n_beat))" '[ "$(n_beat)" = 1 ]'
check "D1 the request ($(hvq))" '[ "$(hvq)" = "GET /api/metrics/human-verdict-auth?day=$D " ]'
check "D1 the line: $(grep -F "$NAME" <<<"$L")" 'grep -qxF "$HEADLINE" <<<"$L"'
check "D1 the first reviewer line" 'grep -qxF "  mac:fixture-2c example-org/demo-os 2 $C/" <<<"$L"'
check "D1 the second reviewer line" 'grep -qxF "  box-fixture example-org/cromford 1 $C/" <<<"$L"'
check "D1 the reviewer lines follow the line" \
  '[ "$(grep -A2 -xF "$HEADLINE" <<<"$L" | tail -2 | cut -c1-16)" = "$(printf "  mac:fixture-2c\n  box-fixture Fo")" ]'
F='[.ok, .day, .human_rows, .auth.human_token, .auth.lead_token, .auth.other, .lead_token_by_reviewer]'
check "D1 state json .human_verdict_auth carries the answer's fields" \
  '[ "$(jq -c ".human_verdict_auth | $F" "$SD/$D.json")" = "$(jq -c "$F" "$T/hva.json")" ]'
check "D1 summary sent=1 ($(summary))" 'summary | grep -q " sent=1 empty=0 "'
check "D1 no alert" '[ ! -s "$T/alerts.log" ]'

# ── D2: a quiet day stays quiet; no lead-token rows = no reviewer lines ─────
reset; hva_fixture 0 0 0 > "$T/hva.json"; run
check "D2 human_rows 0: no line ($(line | grep -F "$NAME"))" '! line | grep -qF "$NAME"'
check "D2 human_rows 0: the key is still in the state json" '[ "$(jq -r .human_verdict_auth.ok "$SD/$D.json")" = true ]'
reset; hva_fixture 4 0 2 > "$T/hva.json"; run
L=$(line)
check "D2 lead_token 0: the line ($(grep -F "$NAME" <<<"$L"))" \
  'grep -qxF "Human verdicts on $D: 4 with the human token, 0 with only the lead token, 2 other. $C/" <<<"$L"'
check "D2 lead_token 0: no reviewer line" '! grep -A1 -F "$NAME" <<<"$L" | tail -1 | grep -q "^  [^ ]* [^ ]* [0-9]* "'

# ── D3: 404 left out; any other failure is n/a; never an alert ──────────────
reset; echo 404 > "$T/hva.code"; echo '{"error":"unknown endpoint","worker":"harness-jobs"}' > "$T/hva.body"; run
check "D3 404: sent ($(summary))" '[ "$(n_beat)" = 1 ] && summary | grep -q " sent=1 "'
check "D3 404: no key in the state json" '[ "$(jq "has(\"human_verdict_auth\")" "$SD/$D.json")" = false ]'
check "D3 404: no line in the text" '! grep -qF "$NAME" <<<"$(line)"'
check "D3 404: one note ($(notes))" '[ "$(notes | grep -c "human-verdict-auth: GET /api/metrics/human-verdict-auth answered 404")" = 1 ]'
check "D3 404: no alert" '[ ! -s "$T/alerts.log" ]'
for how in 500 html notok offcontract noauth nogroups transport; do
  reset
  case "$how" in
    500) echo 500 > "$T/hva.code"; echo '{"error":"boom"}' > "$T/hva.body" ;;
    html) printf '<html>oops</html>' > "$T/hva.body" ;;
    notok) echo '{"ok":false,"error":"x"}' > "$T/hva.body" ;;
    offcontract) hva_fixture 1 1 0 | jq -c '.auth.lead_token = "1"' > "$T/hva.body" ;;
    noauth) hva_fixture 1 1 0 | jq -c 'del(.auth)' > "$T/hva.body" ;;
    nogroups) hva_fixture 1 1 0 | jq -c 'del(.lead_token_by_reviewer)' > "$T/hva.body" ;;
    transport) touch "$T/hva.down" ;;
  esac
  run
  L=$(line)
  check "D3 $how: one beat ($(n_beat))" '[ "$(n_beat)" = 1 ]'
  check "D3 $how: n/a line ($(grep -F "$NAME" <<<"$L"))" 'has "$L" "Human verdicts: n/a (read failed"'
  check "D3 $how: no count" '! has "$L" "Human verdicts on "'
  check "D3 $how: no alert ($(cat "$T/alerts.log" 2>/dev/null))" '[ ! -s "$T/alerts.log" ]'
  check "D3 $how: state json ok:false" '[ "$(jq -r .human_verdict_auth.ok "$SD/$D.json")" = false ]'
done

# ── D4: the line never makes a day not empty ────────────────────────────────
reset; jq --arg d "$D" '.day = $d' "$EMPTYFIX" > "$T/route.json"; run
check "D4 summary empty=1 ($(summary))" 'summary | grep -q " sent=1 empty=1 "'
check "D4 state json .empty is still true" '[ "$(jq -r .empty "$SD/$D.json")" = true ]'
check "D4 the line still renders" 'line | grep -qxF "$HEADLINE"'
check "D4 no ALERTS line" '[ ! -s "$T/alerts.log" ] && ! grep -rqs "human-verdict-auth" "$H/logs/ALERTS.log"'

# ── R1: the render ──────────────────────────────────────────────────────────
render() { bash -c '. "$1" || exit 9; shift; dd_render "$@"' _ "$RENDER" "$1" "https://console.test/" - 0 5 -; }
jq --slurpfile b <(hva_fixture 1 2 0 '[{"reviewer":"mac:fixture-2c","repo":"o/r","n":2}]') '.human_verdict_auth = $b[0]' "$FIX" > "$T/r1.json"
R1=$(render "$T/r1.json"); NOKEY=$(render "$FIX")
check "R1 the line (day from .human_verdict_auth.day)" \
  'grep -qxF "Human verdicts on $D: 1 with the human token, 2 with only the lead token, 0 other. $CT/" <<<"$R1"'
check "R1 the reviewer line" 'grep -qxF "  mac:fixture-2c o/r 2 $CT/" <<<"$R1"'
check "R1 no key: no line" '! grep -qF "$NAME" <<<"$NOKEY"'
check "R1 with the key minus its lines = the no-key render" \
  '[ "$(grep -vF -e "$NAME" -e "  mac:fixture-2c o/r 2" <<<"$R1")" = "$NOKEY" ]'
jq '.human_verdict_auth = {ok:false, error:"read failed (http=500)"}' "$FIX" > "$T/r3.json"
check "R1 ok:false is n/a" 'render "$T/r3.json" | grep -qxF "Human verdicts: n/a (read failed: read failed (http=500)) $CT/"'
# Groups past the item cap (5) are cut with a +N more line.
GRPS=$(jq -nc '[range(7) | {reviewer: "box-\(.)", repo: "o/r", n: 1}]')
jq --slurpfile b <(hva_fixture 0 7 0 "$GRPS") '.human_verdict_auth = $b[0]' "$FIX" > "$T/r4.json"
R4=$(render "$T/r4.json")
check "R1 at most 5 reviewer lines, then +2 more" \
  '[ "$(grep -c "^  box-[0-9] o/r 1 " <<<"$R4")" = 5 ] && grep -qxF "  +2 more $CT/" <<<"$R4"'

# ── M1: the lane's merge removed makes D1 red (D1 of build-discipline) ──────
mutate() { rm -f "$1"; sed "$2" "$3" > "$1"; }
mutate "$LANE" 's/\.human_verdict_auth = \$b\[0\]/./' "$DIR/bin/daily-digest.sh"; chmod +x "$LANE"
check "M1 the mutation changed the lane" '! cmp -s "$LANE" "$DIR/bin/daily-digest.sh"'
reset; run
check "M1 no merge: .human_verdict_auth goes missing" '[ "$(jq -r .human_verdict_auth.ok "$SD/$D.json")" != true ]'
check "M1 no merge: the line goes missing" '! grep -qF "Human verdicts on" <<<"$(line)"'
rm -f "$LANE"; ln -s "$DIR/bin/daily-digest.sh" "$LANE"

echo "daily-digest-human-verdict-auth: $PASS passed, $FAIL failed"
[ "$FAIL" = 0 ]
