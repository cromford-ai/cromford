#!/bin/bash
# tests/daily-digest-tokens-per-run.bh-10694-test.sh — BH-10694 T6: the weekly
# "Input tokens per run, 7 days" table of the daily digest.
#
# The lane cases run the SHIPPED bin/daily-digest.sh from a scratch harness the
# way tests/daily-digest-approve-block.bh-9501-test.sh does: bin/beat.sh,
# bin/lane-alert.sh and bin/archie-tg-send.sh are shims, a fake `curl` first in
# PATH is the jobs worker (0 network calls), and the REAL cost_rows_per_run and
# dd_render run. The fake worker answers
#   /api/metrics/daily-digest     the fixture day in $T/route.json;
#   /api/metrics/cost-breakdown   $T/pr-cur.json for the week that ends with D,
#                                 $T/pr-prev.json for the week before, with the
#                                 status in $T/pr.code;
#   /api/settings  $T/settings.json; /api/ledger keeps $T/ledger.json;
#   any other GET  404.
#
#   W1  Monday, knob absent (= 1): 2 per-run reads with the right windows, one
#       rendered line per project and stage with the median and the change
#   W2  Tuesday, knob 1: 0 reads, no key, no section
#   W3  Sunday with knob 7: 2 reads
#   W4  knob 0: 0 reads; knob 8 and x: one warn each and the default 1
#   W5  a failed read (500, off-contract): n/a line, still sent, one note, no alert
#   W6  truncated renders "(partial)"; W7 an empty day stays empty
#   R1  the render cuts at max-items with +N more
#   M1  mutation: the lane's merge removed makes W1 red
#
# Run: HARNESS_TEST_SANDBOX=1 bash tests/daily-digest-tokens-per-run.bh-10694-test.sh
set -uo pipefail
. "$(dirname "$0")/lib/scratch.sh" || exit 1
DIR=$(cd "$(dirname "$0")/.." && pwd)
command -v jq >/dev/null 2>&1 || { echo "daily-digest-tokens-per-run: jq is required"; exit 1; }

PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); }
bad() { FAIL=$((FAIL+1)); echo "FAIL: $1"; }
check() { if eval "$2"; then ok; else bad "$1"; fi; }

for f in "$DIR/bin/daily-digest.sh" "$DIR/bin/lib/daily-digest-render.sh" "$DIR/bin/lib/cost-rows-read.sh" \
         "$DIR/catalog/lanes.d/daily-digest.knobs.d/DAILY_DIGEST_TOKENS_WEEKDAY.json"; do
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
cat > "$H/bin/archie-tg-send.sh" <<'SH'
#!/bin/bash
jq -nc --arg a "$1" --arg l "$2" '{akey: $a, line: $l}' >> "$FXT/beats"
exit 0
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
  "GET /api/metrics/cost-breakdown"*)
    code=$(cat "$FXT/pr.code" 2>/dev/null || echo 200)
    case "$path" in
      *"since=$(cat "$FXT/cur.since")"*) out=$(cat "$FXT/pr-cur.json") ;;
      *) out=$(cat "$FXT/pr-prev.json") ;;
    esac ;;
  "GET "*) code=404; out='{"error":"not found"}' ;;
esac
printf '%s' "$out"
[ "$wfmt" = 1 ] && printf '\n%s' "$code"
exit 0
SH
chmod +x "$T/fakebin/curl"

REQLOG="$T/reqlog"
export HARNESS="$H" FXT="$T" REQLOG \
  JOBS_URL=https://jobs.invalid JOBS_RETRIES=0 HARNESS_SECRET=secret-fixture JOBS_BOX=hub \
  CONSOLE_PAGES_URL=https://console.invalid/ PATH="$T/fakebin:$PATH"
unset DAILY_DIGEST_ENABLED DAILY_DIGEST_SEND_HOUR_UTC DAILY_DIGEST_MAX_ITEMS DAILY_DIGEST_TEXT_MAX_CHARS \
  DAILY_DIGEST_REBUILD_LOOP_MIN DAILY_DIGEST_HUMAN_ACTORS DAILY_DIGEST_LLM_SUMMARY DAILY_DIGEST_LLM_MAX_USD \
  DAILY_DIGEST_GAP_MIN_USD DAILY_DIGEST_GAP_DAYS DAILY_DIGEST_GAP_LOOKBACK_DAYS DAILY_DIGEST_GAP_STAGES \
  DAILY_DIGEST_APPROVE_BLOCK_DAYS DAILY_DIGEST_TOKENS_WEEKDAY DAILY_DIGEST_NOW DAILY_DIGEST_FIXTURE \
  NEEDS_HUMAN_TRIP_COUNT LEAD_REVIEW_SPOTCHECK_PCT LANE_GATE_DISABLE BEAT_STRICT DD_TIMED \
  COST_ROWS_FROM_DB 2>/dev/null || true

SD="$H/state/daily-digest"
C=https://console.invalid
NAME="Input tokens per run, 7 days"

# day <D>: the digest day, and NOW at 07:05Z the day after it.
day() { D=$1; NOW=$(date -u -d "$(date -u -d "$D +1 day" +%F)T07:05:00Z" +%s); }

# The route answers: alpha/execute is new this week, alpha/plan rose 200 -> 300,
# beta/plan had a median of 0 the week before.
pr_fixture() { # <truncated> <project:stage:p50>...
  local tr=$1; shift
  printf '%s\n' "$@" | jq -Rn --argjson tr "$tr" '
    [inputs | select(. != "") | split(":")
     | {project: .[0], stage: .[1], runs: 5, runs_unkeyed: 0, runs_no_tokens: 0,
        input_toks_p50: (.[2] | tonumber), input_toks_p90: (.[2] | tonumber), calls_p50: 3,
        input_toks: 0, calls: 15}] as $g
    | {since: "x", until: "y", per: "run_id", group: ["project", "stage"], filters: {}, groups: $g,
       total: {runs: 0, runs_unkeyed: 0, runs_no_tokens: 0, calls: 0}, truncated: $tr, archive: "not-needed"}'
}

reset() {
  local p
  for p in "$T/beats" "$T/alerts.log" "$T/ledger.json" "$T/route.json" "$T/pr-cur.json" "$T/pr-prev.json" "$T/pr.code" \
    "$T/settings.json" "$H/state" "$H/logs" "$H/locks" "$H/flags"; do
    scratch_rm "$p" || exit 1
  done
  : > "$REQLOG"
  echo '{}' > "$T/ledger.json"; echo '[]' > "$T/settings.json"
  jq --arg d "$D" '.day = $d' "${1:-$FIX}" > "$T/route.json"
  printf '%s' "$(date -u -d "$D -6 days" +%F)T00%3A00%3A00Z" > "$T/cur.since"
  pr_fixture false alpha:execute:1000 alpha:plan:300 beta:plan:50 > "$T/pr-cur.json"
  pr_fixture false alpha:plan:200 beta:plan:0 gamma:fix:9 > "$T/pr-prev.json"
}
run() {
  env HARNESS_TEST_SANDBOX=1 DAILY_DIGEST_NOW="$NOW" "$@" bash "$LANE" > "$T/out" 2>&1
  echo $? > "$T/rc"
}
n_beat() { local n; n=$(wc -l 2>/dev/null < "$T/beats"); printf '%s' "${n:-0}" | tr -d ' '; }
line() { sed -n "${1:-1}p" "$T/beats" | jq -r .line; }
summary() { tail -1 "$H/logs/daily-digest.log" 2>/dev/null; }
prq() { grep -c '^GET /api/metrics/cost-breakdown' "$REQLOG"; }
notes() { cat "$H/logs/daily-digest.notes.log" 2>/dev/null; }
has() { grep -qF -- "$2" <<<"$1"; }

# ── W1: Monday, knob absent ─────────────────────────────────────────────────
day 2099-11-30; reset; run
L=$(line)
check "W1 rc 0 ($(cat "$T/out"))" '[ "$(cat "$T/rc")" = 0 ]'
check "W1 one beat ($(n_beat))" '[ "$(n_beat)" = 1 ]'
check "W1 two per-run reads ($(prq))" '[ "$(prq)" = 2 ]'
check "W1 this week's window ($(grep cost-breakdown "$REQLOG" | head -1))" \
  'grep -qF "GET /api/metrics/cost-breakdown?per=run_id&since=2099-11-24T00%3A00%3A00Z&until=2099-11-30T23%3A59%3A59.999Z " "$REQLOG"'
check "W1 the week before ($(grep cost-breakdown "$REQLOG" | tail -1))" \
  'grep -qF "GET /api/metrics/cost-breakdown?per=run_id&since=2099-11-17T00%3A00%3A00Z&until=2099-11-23T23%3A59%3A59.999Z " "$REQLOG"'
check "W1 head line: $(grep -F "$NAME" <<<"$L" | head -1)" \
  'grep -qxF "$NAME to 2099-11-30: median per project and stage, change vs the week before $C/costs" <<<"$L"'
check "W1 new row" 'grep -qxF "  alpha · execute  median 1000  (new) $C/costs" <<<"$L"'
check "W1 change row" 'grep -qxF "  alpha · plan  median 300  (+50% vs the week before) $C/costs" <<<"$L"'
check "W1 prev 0 row" 'grep -qxF "  beta · plan  median 50  (n/a) $C/costs" <<<"$L"'
check "W1 a project only in the week before is not a row" '! has "$L" "gamma"'
check "W1 state json rows" \
  '[ "$(jq -c "[.tokens_per_run.rows[] | [.project, .stage, .p50, .prev_p50, .change_pct]]" "$SD/$D.json")" = "[[\"alpha\",\"execute\",1000,null,null],[\"alpha\",\"plan\",300,200,50],[\"beta\",\"plan\",50,0,null]]" ]'
check "W1 state json ok, window" \
  '[ "$(jq -c ".tokens_per_run | [.ok, .since, .until, .truncated]" "$SD/$D.json")" = "[true,\"2099-11-24T00:00:00Z\",\"2099-11-30T23:59:59.999Z\",false]" ]'
check "W1 summary sent=1 ($(summary))" 'summary | grep -q " sent=1 empty=0 "'
check "W1 no alert" '[ ! -s "$T/alerts.log" ]'
pr_fixture false a:s:150 > "$T/pr-cur.json"; pr_fixture false a:s:200 > "$T/pr-prev.json"
for p in "$H/state" "$H/logs" "$H/locks" "$T/beats"; do scratch_rm "$p" || exit 1; done
echo '{}' > "$T/ledger.json"; run
check "W1 a drop renders -25%" 'grep -qxF "  a · s  median 150  (-25% vs the week before) $C/costs" <<<"$(line)"'

# ── W2: Tuesday, knob 1 ─────────────────────────────────────────────────────
day 2099-12-01; reset; run
check "W2 sent ($(summary))" 'summary | grep -q " sent=1 "'
check "W2 no per-run read ($(prq))" '[ "$(prq)" = 0 ]'
check "W2 no key" '[ "$(jq "has(\"tokens_per_run\")" "$SD/$D.json")" = false ]'
check "W2 no section" '! grep -qF "$NAME" <<<"$(line)"'

# ── W3: Sunday with knob 7 ──────────────────────────────────────────────────
day 2099-11-29; reset; run DAILY_DIGEST_TOKENS_WEEKDAY=7
check "W3 two reads ($(prq))" '[ "$(prq)" = 2 ]'
check "W3 section" 'line | grep -qF "$NAME to 2099-11-29"'
reset; echo '[{"key":"lane.daily-digest.daily_digest_tokens_weekday","value":"7","actor":"operator"}]' > "$T/settings.json"; run
check "W3 the settings row 7 reads on Sunday ($(prq))" '[ "$(prq)" = 2 ]'

# ── W4: knob 0 = off; out of range = one warn and 1 ─────────────────────────
day 2099-11-30; reset; run DAILY_DIGEST_TOKENS_WEEKDAY=0
check "W4 knob 0: no read ($(prq))" '[ "$(prq)" = 0 ]'
check "W4 knob 0: no warn" '! grep -q "DAILY_DIGEST_TOKENS_WEEKDAY" <<<"$(notes)"'
for v in 8 x; do
  reset; run DAILY_DIGEST_TOKENS_WEEKDAY=$v
  check "W4 knob $v: one warn ($(notes))" '[ "$(notes | grep -c "warn: DAILY_DIGEST_TOKENS_WEEKDAY=$v")" = 1 ]'
  check "W4 knob $v: Monday reads ($(prq))" '[ "$(prq)" = 2 ]'
done

# ── W5: a failed read ───────────────────────────────────────────────────────
for how in 500 offcontract; do
  day 2099-11-30; reset
  case "$how" in
    500) echo 500 > "$T/pr.code"; echo '{"error":"boom"}' > "$T/pr-cur.json" ;;
    offcontract) echo '{"group":["project"],"groups":[]}' > "$T/pr-cur.json" ;;
  esac
  run
  L=$(line)
  check "W5 $how: one beat ($(n_beat))" '[ "$(n_beat)" = 1 ]'
  check "W5 $how: n/a line ($(grep -F "$NAME" <<<"$L"))" 'has "$L" "$NAME: n/a (read failed: per-run read failed"'
  check "W5 $how: no median" '! has "$L" "median"'
  check "W5 $how: one note ($(notes))" '[ "$(notes | grep -c "tokens-per-run:")" = 1 ]'
  check "W5 $how: no alert ($(cat "$T/alerts.log" 2>/dev/null))" '[ ! -s "$T/alerts.log" ]'
  check "W5 $how: state json ok:false" '[ "$(jq -r .tokens_per_run.ok "$SD/$D.json")" = false ]'
  check "W5 $how: summary sent=1 ($(summary))" 'summary | grep -q " sent=1 "'
done

# ── W6: truncated; W7: an empty day stays empty ─────────────────────────────
day 2099-11-30; reset; pr_fixture true a:s:10 > "$T/pr-cur.json"; run
check "W6 (partial) ($(line | grep -F "$NAME"))" 'line | grep -qF "$NAME to 2099-11-30 (partial):"'
reset "$EMPTYFIX"; run
check "W7 summary empty=1 ($(summary))" 'summary | grep -q " sent=1 empty=1 "'
check "W7 the table still renders" 'line | grep -qF "  alpha · plan  median 300"'

# ── R1: the render cuts at max-items ────────────────────────────────────────
render() { bash -c '. "$1" || exit 9; shift; dd_render "$@"' _ "$RENDER" "$1" "https://console.test/" - 0 "${2:-5}" -; }
jq '.tokens_per_run = {ok: true, since: "2099-11-24T00:00:00Z", until: "2099-11-30T23:59:59.999Z", truncated: false,
    rows: [range(7) | {project: "p\(.)", stage: "s", p50: (100 - .), prev_p50: null, change_pct: null}]}' "$FIX" > "$T/r1.json"
R1=$(render "$T/r1.json" 5)
check "R1 five rows" '[ "$(grep -c "^  p[0-9] · s  median" <<<"$R1")" = 5 ]'
check "R1 +2 more ($(grep "more" <<<"$R1"))" 'grep -qxF "  +2 more https://console.test/costs" <<<"$R1"'
jq '.tokens_per_run = {ok: true, since: "x", until: "2099-11-30T23:59:59.999Z", truncated: false, rows: []}' "$FIX" > "$T/r2.json"
check "R1 no rows: one line" 'render "$T/r2.json" | grep -qxF "$NAME to 2099-11-30: no runs https://console.test/costs"'
check "R1 no key: no section" '! grep -qF "$NAME" <<<"$(render "$FIX")"'

# ── M1: the lane's merge removed makes W1 red (D1) ──────────────────────────
mutate() { rm -f "$1"; sed "$2" "$3" > "$1"; }
mutate "$LANE" 's/\.tokens_per_run = \$t\[0\]/./' "$DIR/bin/daily-digest.sh"; chmod +x "$LANE"
check "M1 the mutation changed the lane" '! cmp -s "$LANE" "$DIR/bin/daily-digest.sh"'
day 2099-11-30; reset; run
check "M1 no merge: W1's key goes missing" '[ "$(jq -r .tokens_per_run.ok "$SD/$D.json")" != true ]'
check "M1 no merge: W1's section goes missing" '! grep -qF "$NAME" <<<"$(line)"'
rm -f "$LANE"; ln -s "$DIR/bin/daily-digest.sh" "$LANE"

echo "daily-digest-tokens-per-run: $PASS passed, $FAIL failed"
[ "$FAIL" = 0 ]
