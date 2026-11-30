#!/bin/bash
# tests/prr-after-report.bh-11082-test.sh — "$DIR/bin/prr-after-report.sh", the
# hub one-shot that posts the PR reads per hour, before and after #10351, on
# #11082 (BH-11082 T2).
#
# A1   one second before due: 0 gh calls, no state, `not due until 2026-12-01T11:37:17Z`
# A2   due: 1 thread read, 1 POST; the body has the marker and the rows
#      `| merge-conductor | 316 | 2 |` and `| blocked-resolver | 327 | 1 |`;
#      `posted` holds the fake html_url. A2b: due + 40 h posts too.
# A3   `posted` present: 0 calls, `done: posted`
# A4   the marker on page 2: 0 POSTs, `posted` holds that URL. A4b only the
#      ticket-status and size-remeasure markers: 1 POST.
# A5   POST rc 75 twice: 1 ALERTS line, `alerted`; a good POST: `posted`,
#      `alerted` gone; a fourth run: 0 calls
# A6   23 hour files: 0 gh calls, 1 ALERTS line `ledger incomplete (23 of 24
#      hour files)`. A6b the report exits 1: 0 gh calls, `ledger report rc 1`.
# A7   thread read rc 75: 0 POSTs, no `posted`
# A8   near-miss rows are not counted; scheduler and wake-loop in-rows are
# A9   every knob of the registry row has type, default and zero_means
# A10  the state fragment names prr-after-report, and the lane writes only
#      under state/prr-after-report/
# A11  --dry-run at due: the body, 0 gh calls, no state
# L1   flags/all-off: exit 0, 0 gh calls
#
# No network (BH-7563): gh is a stub on PATH that answers from files and logs
# every call. The ledger is a fixture of hour files read by the REAL
# bin/gh-ledger-report.sh. The clock is PRR_AFTER_REPORT_NOW. Every case has
# its own scratch harness.
# Run from anywhere: HARNESS_TEST_SANDBOX=1 bash tests/prr-after-report.bh-11082-test.sh
set -uo pipefail
. "$(dirname "$0")/lib/scratch.sh" || exit 1
DIR=$(cd "$(dirname "$0")/.." && pwd)
SCR="$DIR/bin/prr-after-report.sh"
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); }
bad() { FAIL=$((FAIL+1)); echo "FAIL: $1"; }
eq()  { if [ "$2" = "$3" ]; then ok; else bad "$1: want [$3] got [$2]"; fi; }
has() { if grep -qF -- "$3" <<<"$2"; then ok; else bad "$1: no [$3] in output:"; sed -n '1,40s/^/    /p' <<<"$2"; fi; }
hasnt() { if grep -qF -- "$3" <<<"$2"; then bad "$1: unexpected [$3]"; else ok; fi; }
command -v jq >/dev/null 2>&1 || { echo "jq missing — skipping"; exit 0; }
[ -x "$SCR" ] || { echo "FAIL: $SCR missing or not executable"; echo "prr-after-report: 0 passed, 1 failed"; exit 1; }

MARKER='<!-- harness-status: prr-after-report-bh-11082 -->'
SINCE=$(date -u -d 2026-11-30T11:37:17Z +%s)
DUE=$((SINCE + 24 * 3600))
iso() { date -u -d "@$1" +%Y-%m-%dT%H:%M:%SZ; }  # determinism: ok formats a fixed epoch, reads no clock
unset PRR_AFTER_REPORT_WINDOW_H PRR_AFTER_REPORT_MAX_PAGES PRR_AFTER_REPORT_LEDGER_REPORT \
  GH_LEDGER_REPORT_NOW JOBS_URL HARNESS_SECRET GH_TOKEN LANE_RUN_ID 2>/dev/null
export HARNESS_REPO=example-org/cromford
mkdir -p "$T/env"; export HARNESS_ENV_DIR="$T/env"

# The gh stub (the tests/size-remeasure.bh-9502-test.sh shape): bin/lib/gh-rest.sh
# calls `gh api -i -X <M> <path> ...`. A `<x>.rc` file is a failed call (44 ->
# 404, else 503 = gh_rest rc 75).
mkdir -p "$T/stubbin"
cat > "$T/stubbin/gh" <<'STUB'
#!/bin/bash
printf '%s\n' "$*" >> "$GHS/log"
[ "${1:-}" = api ] && [ "${2:-}" = -i ] && [ "${3:-}" = -X ] || exit 1
m="$4"; path="$5"; shift 5
send() { printf 'HTTP/2.0 %s X\r\n\r\n' "$1"; [ -n "${2:-}" ] && cat "$2"; exit 0; }
fail() { if [ "$(cat "$1")" = 44 ]; then send 404; else send 503; fi; }
if [ "$m" = POST ]; then
  bf=""
  while [ $# -gt 0 ]; do case "$1" in body=@*) bf="${1#body=@}" ;; esac; shift; done
  [ -n "$bf" ] && jq -n --rawfile b "$bf" '{body: $b}' > "$GHS/posted.json"
  [ -f "$GHS/post.rc" ] && fail "$GHS/post.rc"
  echo '{"html_url":"https://github.com/example-org/cromford/issues/11082#issuecomment-900"}' > "$GHS/post-default.json"
  send 201 "$GHS/post-default.json"
fi
[ "$m" = GET ] || exit 1
case "$path" in
  repos/*/issues/*/comments*)
    p=$(sed -n 's/.*[?&]page=\([0-9]*\).*/\1/p' <<<"$path")
    [ -f "$GHS/comments.rc" ] && fail "$GHS/comments.rc"
    if [ -f "$GHS/comments-$p.json" ]; then send 200 "$GHS/comments-$p.json"; fi
    echo '[]' > "$GHS/comments-empty.json"; send 200 "$GHS/comments-empty.json" ;;
  *) exit 1 ;;
esac
STUB
chmod +x "$T/stubbin/gh"
export PATH="$T/stubbin:$PATH"

# row <ts epoch> <lane> <method> <path> [counted] [reason] — one ledger row in
# the gh_ledger_append column order (16 columns), appended to its hour file.
row() {
  local f; f="$LED/$(date -u -d "@$1" +%Y-%m-%dT%H).tsv"  # determinism: ok formats a fixed epoch, reads no clock
  printf '%s\t%s\t-\t%s\t%s\t200\t%s\t4000\t0\tcore\tcore\trest\t1\t5000\t200\t%s\n' \
    "$(iso "$1")" "$2" "$3" "$4" "${5:-1}" "${6:-backstop}" >> "$f"
}
H0=$(( (DUE - 24 * 3600) / 3600 * 3600 ))   # the hour of SINCE (11:00Z)
# ledger <hours> — hour files from H0 on; the in-window rows of A2:
# merge-conductor 2 PR GETs an hour, blocked-resolver 1, plus near misses.
ledger() {
  local i t n="$1"
  mkdir -p "$LED"
  for (( i = 0; i < n; i++ )); do
    t=$((H0 + i * 3600)); : > "$LED/$(date -u -d "@$t" +%Y-%m-%dT%H).tsv"  # determinism: ok formats a fixed epoch, reads no clock
  done
  for (( i = 1; i < n && i <= 24; i++ )); do
    t=$((H0 + i * 3600 + 60))
    row "$t" merge-conductor GET repos/example-org/cromford/pulls/N 1 backstop
    row "$t" merge-conductor GET repos/example-org/cromford/pulls/N 1 event:pr:7
    row "$t" blocked-resolver GET repos/example-org/cromford/pulls/N/reviews 1 record-miss:unknown
    # near misses (A8): not a PR path, not a GET, a partial caller, another
    # lane, a partial path segment, and an uncounted (304) PR GET.
    row "$t" merge-conductor GET repos/example-org/cromford/issues/N 1 backstop
    row "$t" merge-conductor POST repos/example-org/cromford/pulls/N/reviews 1 -
    row "$t" merge-conductor-x GET repos/example-org/cromford/pulls/N 1 backstop
    row "$t" pr-sweep GET repos/example-org/cromford/pulls/N 1 backstop
    row "$t" blocked-resolver GET repos/example-org/cromford/pullsx 1 backstop
    row "$t" blocked-resolver GET repos/example-org/cromford/pulls/N 0 backstop
  done
  # a PR GET before the window (11:00:00Z < 11:37:17Z): the report's ts filter
  row "$H0" merge-conductor GET repos/example-org/cromford/pulls/N 1 backstop
}
newcase() {
  H="$T/case-$1/h"; GHS="$T/case-$1/gh"; LED="$H/state/gh-rest-ledger"
  mkdir -p "$H/logs" "$H/flags" "$GHS"; : > "$GHS/log"
  export HARNESS="$H" GHS
}
posts() { grep -c -- '-X POST' "$GHS/log"; }
reads() { grep -c -- '-X GET' "$GHS/log"; }
calls() { grep -c . "$GHS/log"; }
lanelog() { cat "$H/logs/prr-after-report.log" 2>/dev/null; }
alerts() { grep -c 'prr-after-report: due since' "$H/logs/ALERTS.log" 2>/dev/null; }
run() { PRR_AFTER_REPORT_NOW="$1" "$SCR" "${@:2}"; }

# A1 — one second before due
newcase a1; ledger 25
run $((DUE - 1)) >/dev/null 2>&1; RC=$?
eq "A1 rc" "$RC" 0
eq "A1 0 gh calls" "$(calls)" 0
has "A1 not due" "$(lanelog)" "not due until 2026-12-01T11:37:17Z"
[ ! -e "$H/state/prr-after-report/posted" ] && [ ! -e "$H/state/prr-after-report/alerted" ] && ok || bad "A1 wrote state"

# A2 — exactly due
newcase a2; ledger 25
touch -d '-1 min' "$T/a2.stamp"
run "$DUE" >/dev/null 2>&1; RC=$?
eq "A2 rc" "$RC" 0
eq "A2 1 thread read" "$(reads)" 1
eq "A2 1 POST" "$(posts)" 1
has "A2 POST target" "$(grep -- '-X POST' "$GHS/log")" "repos/example-org/cromford/issues/11082/comments"
BODY=$(jq -r '.body' "$GHS/posted.json" 2>/dev/null)
has "A2 body marker" "$BODY" "$MARKER"
has "A2 merge-conductor row" "$BODY" "| merge-conductor | 316 | 2 |"
has "A2 blocked-resolver row" "$BODY" "| blocked-resolver | 327 | 1 |"
has "A2 a quiet lane row" "$BODY" "| scheduler | 70 | 0 | - |"
has "A2 total row" "$BODY" "| total | 1079 | 3 | |"
has "A2 window" "$BODY" "Window: 2026-11-30T11:37:17Z to 2026-12-01T11:37:17Z"
# reasons: every counted GET of the lane (issues/N too), event:<kind>:<id> folded
has "A2 reasons merge-conductor" "$BODY" "| merge-conductor | 316 | 2 | backstop 48, event:pr 24 |"
has "A2 reasons blocked-resolver" "$BODY" "| blocked-resolver | 327 | 1 | backstop 24, record-miss:unknown 24 |"
has "A2 reasons note" "$BODY" "The reasons column counts all GET reads of the lane in the window, not only PR reads."
has "A2 posted url" "$(cat "$H/state/prr-after-report/posted" 2>/dev/null)" "https://github.com/example-org/cromford/issues/11082#issuecomment-900"
has "A2 log posted" "$(lanelog)" "posted https://github.com/example-org/cromford/issues/11082#issuecomment-900"
# A10 — the lane's own writes under state/ are only state/prr-after-report/
# (state/lane-gate/ is the shared gate's cache; gh-rest-ledger/ is the fixture
# plus the ledger rows of the stubbed calls)
NEW=$(cd "$H/state" && find . -newer "$T/a2.stamp" -type f | grep -vE '^\./(gh-rest-ledger|lane-gate)/' | sort)
eq "A10 writes only under state/prr-after-report" "$NEW" "./prr-after-report/posted"

# A3 — a second run makes 0 calls
: > "$GHS/log"
run $((DUE + 3600)) >/dev/null 2>&1
eq "A3 0 gh calls" "$(calls)" 0
has "A3 done line" "$(lanelog)" "done: posted"

# A2b — due + 40 h, the hour files of the window present
newcase a2b; H0=$(( (DUE + 40 * 3600 - 24 * 3600) / 3600 * 3600 )); ledger 25
run $((DUE + 40 * 3600)) >/dev/null 2>&1
eq "A2b 1 POST" "$(posts)" 1
has "A2b merge-conductor row" "$(jq -r '.body' "$GHS/posted.json" 2>/dev/null)" "| merge-conductor | 316 | 2 |"
H0=$(( (DUE - 24 * 3600) / 3600 * 3600 ))

# A4 — the marker on page 2
newcase a4; ledger 25
jq -nc '[range(100) | {id: ., html_url: ("https://github.com/x/y/issues/11082#issuecomment-" + tostring), body: "noise"}]' > "$GHS/comments-1.json"
printf '[{"id":2,"html_url":"https://github.com/example-org/cromford/issues/11082#issuecomment-222","body":"%s\\nold"}]\n' "$MARKER" > "$GHS/comments-2.json"
run "$DUE" >/dev/null 2>&1
eq "A4 0 POST" "$(posts)" 0
eq "A4 2 page reads" "$(reads)" 2
has "A4 posted holds that URL" "$(cat "$H/state/prr-after-report/posted" 2>/dev/null)" "issuecomment-222"
# A4b — only other markers on the thread
newcase a4b; ledger 25
printf '%s\n' '[{"id":1,"html_url":"u1","body":"<!-- harness-status: ticket-status -->\nstatus"},
 {"id":2,"html_url":"u2","body":"<!-- harness-status: size-remeasure-bh-9502 -->\nsize"}]' > "$GHS/comments-1.json"
run "$DUE" >/dev/null 2>&1
eq "A4b 1 POST" "$(posts)" 1

# A5 — a failed POST alerts once, a later good POST clears it
newcase a5; ledger 25; echo 75 > "$GHS/post.rc"
run "$DUE" >/dev/null 2>&1
[ ! -e "$H/state/prr-after-report/posted" ] && ok || bad "A5 wrote posted on a failed POST"
[ -e "$H/state/prr-after-report/alerted" ] && ok || bad "A5 no alerted"
eq "A5 1 alert" "$(alerts)" 1
has "A5 alert why" "$(cat "$H/logs/ALERTS.log" 2>/dev/null)" "not posted: POST to #11082 answered rc 75"
run $((DUE + 1800)) >/dev/null 2>&1
eq "A5 still 1 alert" "$(alerts)" 1
eq "A5 2 POSTs tried" "$(posts)" 2
rm -f "$GHS/post.rc"
run $((DUE + 3600)) >/dev/null 2>&1
[ -s "$H/state/prr-after-report/posted" ] && ok || bad "A5 good POST wrote no posted"
[ ! -e "$H/state/prr-after-report/alerted" ] && ok || bad "A5 alerted not cleared by the post"
: > "$GHS/log"
run $((DUE + 7200)) >/dev/null 2>&1
eq "A5 fourth run 0 calls" "$(calls)" 0

# A6 — 23 hour files: incomplete, no call
newcase a6; ledger 23
run "$DUE" >/dev/null 2>&1; RC=$?
eq "A6 rc" "$RC" 0
eq "A6 0 gh calls" "$(calls)" 0
eq "A6 1 alert" "$(alerts)" 1
has "A6 alert why" "$(cat "$H/logs/ALERTS.log" 2>/dev/null)" "ledger incomplete (23 of 24 hour files)"
[ ! -e "$H/state/prr-after-report/posted" ] && ok || bad "A6 wrote posted"
# A6b — the report exits 1
newcase a6b; ledger 25
printf '#!/bin/bash\necho "gh-ledger-report: broken" >&2\nexit 1\n' > "$T/report-rc1.sh"; chmod +x "$T/report-rc1.sh"
PRR_AFTER_REPORT_LEDGER_REPORT="$T/report-rc1.sh" run "$DUE" >/dev/null 2>&1
eq "A6b 0 gh calls" "$(calls)" 0
has "A6b alert why" "$(cat "$H/logs/ALERTS.log" 2>/dev/null)" "ledger report rc 1"
# A6c — no ledger dir at all (the report exits 2)
newcase a6c
run "$DUE" >/dev/null 2>&1
eq "A6c 0 gh calls" "$(calls)" 0
has "A6c alert why" "$(cat "$H/logs/ALERTS.log" 2>/dev/null)" "ledger report rc 2"

# A7 — the thread read fails
newcase a7; ledger 25; echo 75 > "$GHS/comments.rc"
run "$DUE" >/dev/null 2>&1
eq "A7 0 POST" "$(posts)" 0
[ ! -e "$H/state/prr-after-report/posted" ] && ok || bad "A7 wrote posted"
has "A7 alert why" "$(cat "$H/logs/ALERTS.log" 2>/dev/null)" "thread #11082 page 1 read failed (rc 75)"

# A8 — in-rows of other lanes count; the near misses of ledger() do not
newcase a8; ledger 25
for (( i = 1; i <= 24; i++ )); do
  t=$((H0 + i * 3600 + 120))
  row "$t" scheduler GET repos/example-org/cromford/pulls 1 backstop
  row "$t" wake-loop GET repos/example-org/cromford/pulls/N/files 1 event:pr:9
  row "$t" wake-loop GET repos/example-org/cromford/pulls/N/files 1 event:pr:9
  row "$t" wake-loop GET 'repos/example-org/cromford/pulls?state=open' 1 event:pr:9
done
run "$DUE" >/dev/null 2>&1
BODY=$(jq -r '.body' "$GHS/posted.json" 2>/dev/null)
has "A8 scheduler list read" "$BODY" "| scheduler | 70 | 1 |"
has "A8 wake-loop files and query reads" "$BODY" "| wake-loop | 94 | 3 |"
has "A8 merge-conductor near misses out" "$BODY" "| merge-conductor | 316 | 2 |"
has "A8 blocked-resolver near misses out" "$BODY" "| blocked-resolver | 327 | 1 |"
has "A8 total" "$BODY" "| total | 1079 | 7 | |"
hasnt "A8 no other lane row" "$BODY" "pr-sweep"

# A9 — the knobs
REG="$DIR/catalog/lanes.d/prr-after-report.json"
if [ -r "$REG" ]; then
  eq "A9 knob count > 0" "$(jq '(.knobs // []) | length > 0' "$REG")" true
  eq "A9 every knob has type, default, zero_means" \
    "$(jq '[.knobs[] | has("type") and has("default") and has("zero_means")
            and (.zero_means == null or .zero_means == "off" or .zero_means == "unlimited")] | all' "$REG")" true
  eq "A9 window default 24" "$(jq '.knobs[] | select(.env == "PRR_AFTER_REPORT_WINDOW_H") | .default' "$REG")" 24
  eq "A9 clock seam default 0, not settable" \
    "$(jq -c '.knobs[] | select(.env == "PRR_AFTER_REPORT_NOW") | [.default, .settable]' "$REG")" "[0,false]"
  eq "A9 id and switch" "$(jq -r '[.id, .switch.name, .scope] | join(" ")' "$REG")" "prr-after-report lane-off-prr-after-report hub"
else bad "A9 $REG missing"; fi

# A10 — the state fragment
FR="$DIR/catalog/state-paths.d/11082-prr-after-report.json"
if [ -r "$FR" ]; then
  eq "A10 fragment path" "$(jq -r '.[0].path' "$FR")" "prr-after-report"
  eq "A10 fragment class" "$(jq -r '.[0].class' "$FR")" "box-local"
else bad "A10 $FR missing"; fi

# A11 — --dry-run at due
newcase a11; ledger 25
OUT=$(run "$DUE" --dry-run 2>/dev/null); RC=$?
eq "A11 rc" "$RC" 0
has "A11 body marker" "$OUT" "$MARKER"
has "A11 body row" "$OUT" "| merge-conductor | 316 | 2 |"
eq "A11 0 gh calls" "$(calls)" 0
[ ! -e "$H/state/prr-after-report" ] && ok || bad "A11 wrote state/prr-after-report"
[ ! -e "$H/logs/prr-after-report.log" ] && ok || bad "A11 wrote the lane log"

# L1 — the lane gate
newcase l1; ledger 25; touch "$H/flags/all-off"
run "$DUE" >/dev/null 2>&1; RC=$?
eq "L1 rc" "$RC" 0
eq "L1 0 gh calls" "$(calls)" 0
[ ! -e "$H/state/prr-after-report/posted" ] && ok || bad "L1 wrote posted"

echo "prr-after-report: $PASS passed, $FAIL failed"
[ "$FAIL" = 0 ]
