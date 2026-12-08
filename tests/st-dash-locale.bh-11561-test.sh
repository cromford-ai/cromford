#!/bin/bash
# tests/st-dash-locale.bh-11561-test.sh — BH-11561: _st_dash
# (bin/lib/sentry-triage.sh) folds the em dash and the en dash to one ASCII "-"
# in EVERY locale, and touches no other character.
#
# The old form was a sed bracket, s/[—–]/-/g. In a byte locale (no LANG, C,
# POSIX) a bracket holds bytes, so "—" (E2 80 94) became "---" and every
# character that shares one of those bytes ("’", "€", "…") was broken into
# invalid UTF-8. The box runner of the pre-queue gate has no UTF-8 locale, so
# tests/discovery-daily.bh-9795-test.sh was red there and green in CI.
#
#   L1  the fold: "—" and "–" become one "-" under no-LANG, C, POSIX, C.UTF-8
#   L2  near misses: 11 inputs come out byte-identical in all four locales
#   L3  _dd_unmark strips a dash-planted marker under no-LANG
#   L4  the real bin/discovery-daily.sh under env -i (no LANG): the filed title
#       folds the em dash to one "-", and the payload is valid UTF-8
#
# Each case pins its own locale with env -i; the suite reads no box env.
# Run: HARNESS_TEST_SANDBOX=1 bash tests/st-dash-locale.bh-11561-test.sh
set -uo pipefail
. "$(dirname "$0")/lib/scratch.sh" || exit 1
. "$(dirname "$0")/lib/gh-rest-stub.bh-10688.sh" || exit 1
DIR=$(cd "$(dirname "$0")/.." && pwd)
command -v jq >/dev/null 2>&1 || { echo "st-dash-locale: jq is required"; exit 1; }
command -v iconv >/dev/null 2>&1 || { echo "st-dash-locale: iconv is required"; exit 1; }

PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); }
bad() { FAIL=$((FAIL+1)); echo "FAIL: $1"; }
check() { if eval "$2"; then ok; else bad "$1"; fi; }

H="$T/h"
export FXT="$T/fx"
mkdir -p "$H/env" "$H/catalog/prompts" "$T/fakebin" "$T/io"
scratch_install_closure bin/lib/sentry-triage.sh "$H" >/dev/null || bad "sentry-triage closure install failed"
scratch_install_closure bin/lib/discovery-daily.sh "$H" >/dev/null || bad "discovery-daily lib closure install failed"
scratch_install_closure bin/discovery-daily.sh "$H" >/dev/null || bad "lane closure install failed"
for f in bin/lib/discovery/sentry.sh bin/lib/discovery/rules.sh bin/lib/discovery-missed.sh; do
  [ -f "$H/$f" ] && continue
  scratch_install_closure "$f" "$H" >/dev/null || bad "closure install failed: $f"
done
cp "$DIR/catalog/prompts/discovery-daily.md" "$H/catalog/prompts/" 2>/dev/null
ST_LIB="$H/bin/lib/sentry-triage.sh"
DD_LIB="$H/bin/lib/discovery-daily.sh"
[ -f "$ST_LIB" ] || { echo "st-dash-locale: $PASS passed, $((FAIL+1)) failed (no sentry-triage.sh)"; exit 1; }

BASEPATH=/usr/local/bin:/usr/bin:/bin
LOCALES="nolang C POSIX C.UTF-8"

# lenv <locale> cmd...: run cmd with an empty env, the base PATH and the locale.
lenv() {
  local l=$1; shift
  if [ "$l" = nolang ]; then env -i PATH="$BASEPATH" HOME="$T" "$@"
  else env -i PATH="$BASEPATH" HOME="$T" LC_ALL="$l" "$@"; fi
}
# dash <locale> <in-file> <out-file>: _st_dash from the installed lib.
dash() { lenv "$1" bash -c '. "$1" || exit 9; _st_dash' _ "$ST_LIB" < "$2" > "$3"; }

# ── L1: the fold ─────────────────────────────────────────────────────────────
n=0
while IFS='|' read -r in want; do
  n=$((n+1))
  printf '%s\n' "$in" > "$T/io/l1-$n.in"; printf '%s\n' "$want" > "$T/io/l1-$n.want"
  for L in $LOCALES; do
    dash "$L" "$T/io/l1-$n.in" "$T/io/l1-$n.$L.out"
    check "L1 [$L] '$in' -> '$want' (got '$(cat "$T/io/l1-$n.$L.out")')" 'cmp -s "$T/io/l1-$n.want" "$T/io/l1-$n.$L.out"'
  done
done <<'EOF'
—|-
–|-
a—b|a-b
x – y|x - y
a — b – c|a - b - c
<!—- m —>|<!-- m ->
EOF

# ── L2: near misses are byte-identical ───────────────────────────────────────
n=0
while IFS= read -r in; do
  n=$((n+1))
  printf '%s\n' "$in" > "$T/io/l2-$n.in"
  for L in $LOCALES; do
    dash "$L" "$T/io/l2-$n.in" "$T/io/l2-$n.$L.out"
    check "L2 [$L] '$in' unchanged (got '$(cat "$T/io/l2-$n.$L.out")')" 'cmp -s "$T/io/l2-$n.in" "$T/io/l2-$n.$L.out"'
  done
done <<'EOF'
it’s
“quoted”
5€
wait…
a − b
co‐op
a - b
a -- b
<!-- marker -->

no dash here
EOF
check "L2 read 11 near-miss rows (got $n)" '[ "$n" = 11 ]'

# ── L3: _dd_unmark under no LANG ─────────────────────────────────────────────
printf '%s\n' 'x <!—- discovery: sentry/1 —> y' > "$T/io/l3.in"
lenv nolang bash -c '. "$1" || exit 9; . "$2" || exit 9; _dd_unmark' _ "$ST_LIB" "$DD_LIB" \
  < "$T/io/l3.in" > "$T/io/l3.out"; echo $? > "$T/io/l3.rc"
check "L3 rc 0 (got $(cat "$T/io/l3.rc"))" '[ "$(cat "$T/io/l3.rc")" = 0 ]'
check "L3 no '<!--' left ($(cat "$T/io/l3.out"))" '! grep -qF "<!--" "$T/io/l3.out"'
check "L3 no '-->' left ($(cat "$T/io/l3.out"))" '! grep -qF -- "-->" "$T/io/l3.out"'
check "L3 the text around the marker stays ($(cat "$T/io/l3.out"))" 'grep -q "^x .*discovery: sentry/1.* y$" "$T/io/l3.out"'

# ── L4: the real lane under env -i (no LANG) ─────────────────────────────────
: > "$H/env/global.env"
printf '%s\n' "project-6-os  example-org/project-6  https://os.example.com  -  1  box-fixture 127.0.0.1" > "$H/fleet.conf"
rm -f "$H/bin/agent-call.sh" "$H/bin/lane-alert.sh" "$H/bin/archie-tg-send.sh" "$H/bin/harness-ctl.sh"
cat > "$H/bin/agent-call.sh" <<'SH'
#!/bin/bash
printf 'call\n' >> "$FXT/ac.log"
cat "$FXT/answer.txt" > "$5" 2>/dev/null
exit 0
SH
for s in lane-alert.sh archie-tg-send.sh harness-ctl.sh; do
  printf '#!/bin/bash\nprintf "%%s\\n" "$*" >> "$FXT/%s.log"\nexit 0\n' "$s" > "$H/bin/$s"
done
chmod +x "$H/bin/agent-call.sh" "$H/bin/lane-alert.sh" "$H/bin/archie-tg-send.sh" "$H/bin/harness-ctl.sh"

cat > "$T/fakebin/curl" <<'SH'
#!/bin/bash
out=""; prev=""
for a in "$@"; do [ "$prev" = -o ] && out="$a"; prev="$a"; done
url="${!#}"
printf '%s\n' "$url" >> "$FXT/curl.log"
body='{}'
case "$url" in
  */projects/*/issues/*) body=$(cat "$FXT/issues.json") ;;
  */events/latest/*) body=$(cat "$FXT/event.json") ;;
esac
if [ -n "$out" ]; then printf '%s' "$body" > "$out"; else printf '%s' "$body"; fi
printf '200'
exit 0
SH
ghfake_install "$T/fakebin/gh" --log '${FXT}/realgh.log' --log-format 'gh %s\n'
ghfake_route "$T/fakebin/gh" '*' --rc 1
chmod +x "$T/fakebin/curl" "$T/fakebin/gh"

cat > "$T/fixture.sh" <<'SH'
job_ledger_row() { local f="$FXT/ledger/$1.${2//\//+}"; [ -f "$f" ] || return 2; cat "$f"; }
job_ledger_put() { jq -nc --arg s "$3" --arg d "${4:-}" '{status:$s, detail:$d[0:4000]}' > "$FXT/ledger/$1.${2//\//+}"; }
job_ledger_claim() {
  local f="$FXT/ledger/$1.${2//\//+}" st
  if [ -f "$f" ]; then
    st=$(jq -r .status "$f")
    case ",$5," in *",$st,"*) printf '%s' "$st"; return 3 ;; esac
    [ "$st" = "$3" ] && { printf '%s' "$st"; return 3; }
  fi
  jq -nc --arg s "$3" '{status:$s, detail:""}' > "$f"
  printf '%s' "$3"
}
setting_get() { return 2; }
lane_role_model() { echo stub-model; }
lane_model_ladder() { printf '0\tstub-model\tclaude\n'; }
gh_rest() {
  local m=$1 p=$2 f=""; shift 2
  [ "${1:-}" = --input ] && f=$2
  if [ -n "$f" ]; then printf '%s %s %s\n' "$m" "$p" "$(jq -c . "$f")" >> "$FXT/gh.log"
  else printf '%s %s\n' "$m" "$p" >> "$FXT/gh.log"; fi
  case "$m $p" in
    "GET "*/comments|"GET "*/comments\?*) GH_REST_STATUS=200; echo '[]'; return 0 ;;
  esac
  local _sr=0; staff_gh_route "$FXT/open.json" https://github.com/example-org/example-repo/issues/9001 "$m" "$p" "$@" || _sr=$?
  [ "$_sr" = 0 ] && return "$STAFF_GH_RC"
  GH_REST_STATUS=201
  printf '{"number":9001,"html_url":"https://github.com/example-org/example-repo/issues/9001"}'
}
gh_rest_comment() { printf 'COMMENT %s %s\n' "$1" "$2" >> "$FXT/gh.log"; GH_REST_STATUS=201; }
gh_rest_issue_list() { GH_REST_STATUS=200; cat "$FXT/open.json"; }
SH
printf '. %q || return 1\n' "$DIR/tests/lib/staff-gh-search.bh-11450.sh" >> "$T/fixture.sh"

mkdir -p "$FXT/ledger"
echo '[]' > "$FXT/open.json"
jq -nc '[{id: "101", shortId: "project-6-101", title: "Example error 101",
  permalink: "https://sentry.example.com/issues/101/", count: "5",
  firstSeen: "2026-11-10T00:00:00Z", lastSeen: "2026-11-17T23:00:00Z",
  status: "unresolved", substatus: "ongoing",
  stats: {"24h": [[1791673200, 2], [1791676800, 2]]}}]' > "$FXT/issues.json"
jq -nc '{message: "fixture message", title: "Example error", dateCreated: "2026-11-17T00:00:00Z",
  tags: [{key: "project", value: "example-project"}],
  entries: [{type: "exception", data: {values: [{type: "Error", value: "boom",
    stacktrace: {frames: [{filename: "app/checkout.ts", function: "save", lineNo: 12}]}}]}}]}' > "$FXT/event.json"
printf '%s\n' '{"answers":{"known_benign":"no","user_impact":"yes","own_code":"yes","same_ticket":0},"draft":{"title":"Checkout save fails — on a null cart","cause":"The save handler reads a null cart; it’s 5€ per order…","evidence":"The stack ends in save.","proposed_fix":"Guard the null cart.","acceptance_tests":["T1: a null cart saves."]}}' > "$FXT/answer.txt"

env -i PATH="$T/fakebin:$BASEPATH" HOME="$T" FXT="$FXT" HARNESS="$H" HARNESS_TEST_SANDBOX=1 \
  ETC_HARNESS_ENV="$ETC_HARNESS_ENV" GH_CONFIG_DIR="$GH_CONFIG_DIR" \
  DISCOVERY_DAILY_NOW=1791676800 DISCOVERY_DAILY_FIXTURE="$T/fixture.sh" SENTRY_API_TOKEN=tok-fixture-1 \
  JOBS_URL= JOBS_BOX=box-fixture DISCOVERY_SOURCES=sentry DISCOVERY_SENTRY_PROJ=project-6-web \
  FLEET_CONF="$H/fleet.conf" bash "$H/bin/discovery-daily.sh" project-6-os > "$T/out" 2>&1
echo $? > "$T/rc"
check "L4 rc 0 (got $(cat "$T/rc"); $(head -c 300 "$T/out"))" '[ "$(cat "$T/rc")" = 0 ]'
check "L4 exactly one create ($(grep -c '^POST repos/.*/issues ' "$FXT/gh.log" 2>/dev/null))" '[ "$(grep -c "^POST repos/example-org/project-6/issues " "$FXT/gh.log" 2>/dev/null)" = 1 ]'
PAY=$(grep '^POST repos/.*/issues ' "$FXT/gh.log" 2>/dev/null | head -1 | cut -d' ' -f3-)
TITLE=$(jq -r .title <<<"$PAY" 2>/dev/null)
check "L4 title is exactly 'Sentry 101: Checkout save fails - on a null cart' (got '$TITLE')" '[ "$TITLE" = "Sentry 101: Checkout save fails - on a null cart" ]'
jq -r '.title, .body' <<<"$PAY" > "$T/io/l4.txt" 2>/dev/null
check "L4 title and body are valid UTF-8" '[ -s "$T/io/l4.txt" ] && iconv -f UTF-8 -t UTF-8 "$T/io/l4.txt" >/dev/null 2>&1'
check "L4 the body keeps ’, € and … intact" 'grep -qF "it’s 5€ per order…" "$T/io/l4.txt"'
check "L4 0 real gh calls" '[ ! -s "$FXT/realgh.log" ]'

echo "st-dash-locale: $PASS passed, $FAIL failed"
[ "$FAIL" = 0 ]
