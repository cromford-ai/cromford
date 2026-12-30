#!/bin/bash
# tests/filers-dedupe-create.bh-11513-test.sh — BH-11513 (slice C3 of #11450,
# "archie and roadmap filers"): four filers file through the filer seam
# (bin/lib/trk-file.sh, trk_file_once). Each searches its project's tracker
# FIRST and creates ONCE, and a second run creates nothing. The tracker is the
# stateful Linear stub (tests/lib/linear-stub.bh-7923.sh): acme/harness-lin maps
# to cromford, whose settings row tracker_adapter.cromford is `linear`.
#
#   F-LEVERS  afw_file_ticket (bin/lib/archie-fm-watch/levers.sh): run 1 searches
#             then creates one issue with the incident marker; run 2 reuses it;
#             a same-title row with another incident's marker and a CLOSED row
#             with this marker are near misses (each creates); a rate-limited
#             search is `failed` and creates nothing
#   F-AFI     afi_file (bin/lib/archie-fm-improve/tickets.sh): run 1 creates once
#             with the fp marker and the labels ai-build + archie-fm-improve;
#             run 2 closes done "already filed"; a same-title row with another
#             fp creates; a failed create closes failed with the seam's rc
#   F-ROADMAP file_wave (bin/roadmap-file.sh): a project whose tracker is not
#             GitHub Issues is refused before any search or create
#   F-HEALTH  bin/file-health-ticket.sh (the script) on a board project: run 1
#             reads the ticket list, then creates once and moves it to done;
#             run 2 with the same open title creates nothing and moves it; a
#             longer title is a near miss (--exact): it creates
#   X         the Linear world's gh CLI saw 0 calls, and the Linear key is in no
#             output, log or state file
#   HARNESS_TEST_SANDBOX=1 bash tests/filers-dedupe-create.bh-11513-test.sh
set -uo pipefail
. "$(dirname "$0")/lib/scratch.sh" || exit 1
# TEST-CHANGE BH-11972: the board adapter resolves the board host before the call.
. "$(dirname "$0")/lib/board-net.bh-11972.sh" || exit 1
. "$(dirname "$0")/lib/linear-stub.bh-7923.sh" || exit 1
DIR=$(cd "$(dirname "$0")/.." && pwd)
command -v jq >/dev/null 2>&1 || { echo "filers-dedupe-create.bh-11513: jq is required"; exit 1; }
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); }
bad() { FAIL=$((FAIL+1)); echo "FAIL: $1"; }
check() { if eval "$2"; then ok; else bad "$1"; fi; }

LKEY=lin-api-fixture-sentinel-11513
export TRK_LINEAR_API=https://linear.example/graphql LS_KEY_EXPECT="$LKEY" GH_ETAG=0
unset HARNESS_ENV_DIR REGISTRY_SOURCE TRK_DRY GH_TOKEN _TRK_SEARCH_MAX_CACHE _TRK_KIND_CACHE 2>/dev/null || true
# columns: project repo prod board_prefix offset box
printf 'cromford acme/harness-lin - - 0 box-a\n' > "$T/fleet.conf"
export FLEET_CONF="$T/fleet.conf"
mkdir -p "$T/fix" "$T/tmp"
cp "$DIR/tests/fixtures/linear-stub.bh-7923/"*.json "$T/fix/"
jq -c '. + [{id: "lbl-afi", name: "archie-fm-improve", team: null}]' \
  "$DIR/tests/fixtures/linear-stub.bh-7923/labels.json" > "$T/fix/labels.json"
l7923_setup "$T" "$T/fix" || { echo "stub setup failed"; exit 1; }
l7923_set tracker_adapter.cromford linear

fresh() {
  printf '[]' > "$LS_STATE/issues.json"
  rm -f "$LS_STATE/reqs" "$LS_STATE/issue-seq" "$LS_STATE"/arm-*
}
# searched_then_created — the first TrkSearch comes before the first TrkCreate.
searched_then_created() {
  local s c
  s=$(awk '$2 == "TrkSearch" {print $1; exit}' "$LS_STATE/reqs" 2>/dev/null)
  c=$(awk '$2 == "TrkCreate" {print $1; exit}' "$LS_STATE/reqs" 2>/dev/null)
  [ -n "$s" ] && [ -n "$c" ] && [ "$s" -lt "$c" ]
}
# env_for <root> — a Linear key and team for cromford under <root>/env.
env_for() { mkdir -p "$1/env" "$1/logs"; printf 'LINEAR_API_KEY=%s\nLINEAR_TEAM=CRO\n' "$LKEY" > "$1/env/cromford.env"; }

# ── F-LEVERS: afw_file_ticket ───────────────────────────────────────────────────
LH="$T/lev"; env_for "$LH"
LMARK="<!-- archie-fm-watch:pool-idle:$(printf '%s' inc-1 | sha1sum | cut -c1-12) -->"
LMARK2="<!-- archie-fm-watch:pool-idle:$(printf '%s' inc-2 | sha1sum | cut -c1-12) -->"
LTITLE="Archie: pool machines idle but billed on hub-1"
# lev_run — afw_file_ticket for incident inc-1 in a fresh shell; prints
# out=<AFW_OUT> on line 1, why=<AFW_WHY> on line 2, ev=<AFW_EV> on line 3.
lev_run() {
  ( export HARNESS="$LH" TMPDIR="$T/tmp"
    AFW_REPO_DEFAULT=acme/harness-lin AFW_OUT="" AFW_WHY="" AFW_EV=""
    . "$DIR/bin/lib/archie-fm-watch/levers.sh" || exit 9
    afw_log() { printf '%s\n' "$*" >> "$LH/logs/afw.log"; }
    afw_root() { printf '%s' "$LH"; }
    afw_file_ticket pool-idle inc-1 hub-1 '{}'
    printf 'out=%s\nwhy=%s\nev=%s\n' "$AFW_OUT" "$AFW_WHY" "$AFW_EV" ) 2>>"$T/lev.err"
}
line() { sed -n "${1}p" <<<"$2"; }
fresh
L=$(lev_run)
check "F-LEVERS run 1: done, filed the Linear url ($L)" \
  '[ "$(line 1 "$L")" = out=done ] && [ "$(line 2 "$L")" = "why=filed https://linear.app/cro/issue/CRO-1" ]'
check "F-LEVERS run 1: one TrkSearch before one TrkCreate, one issue with the title and the marker" \
  '[ "$(l7923_count TrkSearch)" = 1 ] && [ "$(l7923_count TrkCreate)" = 1 ] && searched_then_created && [ "$(l7923_issue_count)" = 1 ] && [ "$(l7923_issue CRO-1 | jq -r .title)" = "$LTITLE" ] && l7923_issue CRO-1 | jq -e --arg m "$LMARK" ".description | contains(\$m)" >/dev/null'
check "F-LEVERS run 1: no label on the issue, the evidence names the issue and the title" \
  '[ "$(l7923_issue CRO-1 | jq -c .labels)" = "[]" ] && [ "$(line 3 "$L" | sed "s/^ev=//" | jq -r ".issue + \"|\" + .title")" = "https://linear.app/cro/issue/CRO-1|$LTITLE" ]'
L=$(lev_run)
check "F-LEVERS run 2: done, already filed, no new create ($L)" \
  '[ "$(line 1 "$L")" = out=done ] && [ "$(line 2 "$L")" = "why=already filed: https://linear.app/cro/issue/CRO-1" ] && [ "$(line 3 "$L" | sed "s/^ev=//" | jq -r .existing)" = true ] && [ "$(l7923_count TrkSearch)" = 2 ] && [ "$(l7923_count TrkCreate)" = 1 ] && [ "$(l7923_issue_count)" = 1 ]'
fresh
l7923_seed CRO-50 "$LTITLE" "x $LMARK2"
l7923_seed CRO-51 "$LTITLE" "x $LMARK" completed
L=$(lev_run)
check "F-LEVERS near misses (other incident's marker, a closed row): one create ($L)" \
  '[ "$(line 1 "$L")" = out=done ] && [ "$(line 2 "$L")" = "why=filed https://linear.app/cro/issue/CRO-1" ] && [ "$(l7923_count TrkCreate)" = 1 ] && [ "$(l7923_issue_count)" = 3 ]'
fresh
l7923_arm ratelimit TrkSearch
L=$(lev_run)
l7923_disarm
check "F-LEVERS a rate-limited search: failed, rc 75 named, no create ($L)" \
  '[ "$(line 1 "$L")" = out=failed ] && grep -q "rate-limited (rc 75)" <<<"$(line 2 "$L")" && [ "$(l7923_count TrkCreate)" = 0 ] && [ "$(l7923_issue_count)" = 0 ]'

# ── F-AFI: afi_file ─────────────────────────────────────────────────────────────
AH="$T/afi"; env_for "$AH"
ACAUSE='watch|disk|hub|run_cleanup'
AFP=$(printf '%s' "$ACAUSE" | sha1sum | cut -c1-12)
AOCC=$(jq -nc --arg c "$ACAUSE" '[range(1;4) | {c: $c, pb: "watch", k: "fx-occ-\(.)",
  row: {created_at: "2026-12-01T00:00:00Z", playbook: "watch", action: "run_cleanup", outcome: "done", why: "fixture", repo: "acme/fixt", pr: 0, evidence: {}}}]')
ATITLE="Archie: $ACAUSE recurred 3 times in 7 days"
# afi_run — afi_file in a fresh shell; the closed row's `<outcome>|<why>` goes
# to $AH/close, the counters to stdout as `filed=<n> skipped=<n>`.
afi_run() {
  : > "$AH/close"
  ( export HARNESS="$AH" TMPDIR="$T/tmp"
    . "$DIR/bin/lib/archie-fm-improve/tickets.sh" || exit 9
    AFI_MODE=on AFI_REPO=acme/harness-lin AFI_LABEL=archie-fm-improve AFI_WINDOW_D=7 AFI_VERIFY_D=14 DAY=2026-12-06
    AFI_N_FILED=0 AFI_N_SKIPPED=0 AFI_N_FAILED=0 AFI_N_CAPPED=0 AFI_W_USED=0 AFI_T_USED=0
    afi_claim() { return 0; }
    afi_cap_ok() { return 0; }
    afi_open_hit() { :; }
    afi_log() { printf '%s\n' "$*" >> "$AH/logs/afi.log"; }
    afi_close() { printf '%s|%s\n' "$1" "$2" > "$AH/close"; }
    afi_file "$AFP" "$AOCC"
    printf 'filed=%s skipped=%s\n' "$AFI_N_FILED" "$AFI_N_SKIPPED" ) 2>>"$T/afi.err"
}
fresh
A=$(afi_run)
check "F-AFI run 1: closed done, filed the Linear url, counted once ($A; $(cat "$AH/close"))" \
  '[ "$(cat "$AH/close")" = "done|filed https://linear.app/cro/issue/CRO-1" ] && [ "$A" = "filed=1 skipped=0" ]'
check "F-AFI run 1: one TrkSearch before one TrkCreate; the fp marker and both labels on the issue" \
  '[ "$(l7923_count TrkSearch)" = 1 ] && [ "$(l7923_count TrkCreate)" = 1 ] && searched_then_created && [ "$(l7923_issue CRO-1 | jq -r .title)" = "$ATITLE" ] && l7923_issue CRO-1 | jq -e --arg m "<!-- archie-fm-improve:fp=$AFP -->" ".description | contains(\$m)" >/dev/null && [ "$(l7923_issue CRO-1 | jq -c ".labels | sort")" = "[\"ai-build\",\"archie-fm-improve\"]" ]'
A=$(afi_run)
check "F-AFI run 2: closed done already filed, no new create ($A; $(cat "$AH/close"))" \
  '[ "$(cat "$AH/close")" = "done|already filed: https://linear.app/cro/issue/CRO-1" ] && [ "$A" = "filed=0 skipped=1" ] && [ "$(l7923_count TrkSearch)" = 2 ] && [ "$(l7923_count TrkCreate)" = 1 ]'
fresh
l7923_seed CRO-60 "Archie: $ACAUSE recurred 9 times in 7 days" "x <!-- archie-fm-improve:fp=0123456789ab -->" unstarted "" "ai-build,archie-fm-improve"
A=$(afi_run)
check "F-AFI near miss (same title, another fp): one create ($A; $(cat "$AH/close"))" \
  '[ "$(cat "$AH/close")" = "done|filed https://linear.app/cro/issue/CRO-1" ] && [ "$(l7923_count TrkCreate)" = 1 ] && [ "$(l7923_issue_count)" = 2 ]'
fresh
l7923_arm fail TrkCreate
A=$(afi_run)
l7923_disarm
check "F-AFI a failed create: closed failed with the seam's rc, nothing counted ($A; $(cat "$AH/close"))" \
  'grep -q "^failed|filing the issue on acme/harness-lin failed (rc 1)" "$AH/close" && [ "$A" = "filed=0 skipped=0" ] && [ "$(l7923_issue_count)" = 0 ]'

# ── F-ROADMAP: file_wave refuses a tracker that is not GitHub Issues ─────────────
fn_of() { awk -v f="$2" '$0 ~ "^"f"\\(\\) \\{" {p=1} p {print} p && /^}/ {exit}' "$1"; }
RF=""
for f in file_wave issue_json fail_wave done_approved; do RF+="$(fn_of "$DIR/bin/roadmap-file.sh" "$f")"$'\n'; done
check "F-ROADMAP: file_wave, issue_json, fail_wave and done_approved are in bin/roadmap-file.sh" \
  '[ "$(grep -cE "^(file_wave|issue_json|fail_wave|done_approved)\(\) \{" <<<"$RF")" = 4 ]'
fresh
RH="$T/rm"; env_for "$RH"; mkdir -p "$RH/tmpd"
RCLAIM='{"wave":{"id":"w9","draft":{"slices":[{"title":"Slice one"}]}},"repo":"acme/harness-lin","board_api_prefix":null}'
R=$( ( export HARNESS="$RH" TMPDIR="$T/tmp"
       . "$DIR/bin/lib/trk-file.sh" || exit 9
       H="$RH" SELF="$DIR/bin" DRY=0 TMPD="$RH/tmpd" WAVES=0 FAILED=0 CREATED=0 REUSED=0
       declare -A MAP=()
       _jobs_req() { printf '%s %s %s\n' "$1" "$2" "${3:-}" >> "$RH/jobs.log"; JOBS_HTTP=200; printf '{"ok":true}'; }
       alert() { printf '%s\n' "$*" >> "$RH/alerts"; }
       log() { printf '%s\n' "$*" >> "$RH/logs/roadmap-file.log"; }
       eval "$RF"
       rc=0; file_wave "$RCLAIM" || rc=$?
       printf 'rc=%s failed=%s created=%s\n' "$rc" "$FAILED" "$CREATED" ) 2>>"$T/rm.err")
check "F-ROADMAP a Linear project: the wave fails, rc 0, nothing created ($R)" \
  '[ "$R" = "rc=0 failed=1 created=0" ]'
check "F-ROADMAP the wave went back approved with the tracker named ($(cat "$RH/jobs.log" 2>/dev/null))" \
  'grep -q "^POST /api/roadmap/waves/file-done .*\"error\":\"tracker linear is not GitHub Issues\"" "$RH/jobs.log" && ! grep -q "/api/roadmap/waves/filed " "$RH/jobs.log"'
check "F-ROADMAP no TrkSearch and no TrkCreate reached the tracker" \
  '[ "$(l7923_count TrkSearch)" = 0 ] && [ "$(l7923_count TrkCreate)" = 0 ] && [ "$(l7923_issue_count)" = 0 ]'
check "F-ROADMAP one warn alert for the wave" '[ "$(grep -c "^w9 wave w9 was not filed: tracker linear is not GitHub Issues" "$RH/alerts" 2>/dev/null)" = 1 ]'

# ── F-HEALTH: bin/file-health-ticket.sh on a board project ──────────────────────
FH="$T/fh"; mkdir -p "$FH/env" "$FH/logs" "$FH/fb"
printf 'hp org/hp https://x.invalid /api/board 1 box-1\n' > "$FH/fleet.conf"
: > "$FH/env/global.env"
printf 'HP_APP_BASE=https://x.invalid\nHP_INTERNAL_API_TOKEN=tok-fixture-hp\n' > "$FH/env/hp.env"
HTITLE="Automatic health monitoring for the app (/api/health)"
# A stateful board: the list, the create, the read and the move. Any other URL
# (the jobs worker's settings route) goes to the Linear world's curl.
cat > "$FH/fb/curl" <<'SH'
#!/bin/bash
m=GET; data=""; url=""; a=("$@")
while [ $# -gt 0 ]; do
  case "$1" in
    -X) m="$2"; shift ;;
    --data-binary|-d) data="${2#@}"; shift ;;
    -H|-o|-w|-m|--max-time|--connect-timeout) shift ;;
    http*) url="$1" ;;
  esac
  shift
done
case "$url" in
  https://x.invalid/api/board/*) ;;
  *) exec "$FHL7/curl" "${a[@]}" ;;
esac
p="${url#https://x.invalid/api/board}"
printf '%s %s\n' "$m" "$p" >> "$FHS/curl.log"
S="$FHS/tickets.json"
case "$m $p" in
  "GET /boards") printf '{"boards":[{"id":"b1"}]}\n' ;;
  "GET /boards/b1/tickets") jq -c '{tickets: .}' "$S" ;;
  "POST /boards/b1/tickets")
    n=$(( $(jq length "$S") + 1 ))
    jq -c --slurpfile d "$data" --arg n "$n" '. + [{id: ("t" + $n), key: ("HP-" + $n), title: $d[0].title, description: $d[0].description, status: "todo"}]' "$S" > "$S.tmp" && mv "$S.tmp" "$S"
    jq -c --arg i "t$n" '{ticket: (.[] | select(.id == $i))}' "$S" ;;
  GET\ /tickets/*)
    jq -ce --arg i "${p#/tickets/}" '{ticket: (.[] | select(.id == $i))}' "$S" || exit 22 ;;
  POST\ /tickets/*/move)
    i="${p#/tickets/}"; i="${i%/move}"; to=$(jq -r .toStatus "$data")
    jq -c --arg i "$i" --arg to "$to" 'map(if .id == $i then .status = $to else . end)' "$S" > "$S.tmp" && mv "$S.tmp" "$S"
    jq -c --arg i "$i" '{ticket: (.[] | select(.id == $i))}' "$S" ;;
  *) exit 22 ;;
esac
SH
chmod +x "$FH/fb/curl"
board_getent "$FH/fb" || exit 1
fh_run() {
  : > "$FH/curl.log"
  ( export HARNESS="$FH" HARNESS_ENV_DIR="$FH/env" FLEET_CONF="$FH/fleet.conf" TMPDIR="$T/tmp" \
           FHS="$FH" FHL7="$T/l7923" PATH="$FH/fb:$PATH"
    bash "$DIR/bin/file-health-ticket.sh" hp https://prod.invalid https://github.com/org/hp/pull/1 ) > "$FH/out" 2>&1
  echo $? > "$FH/rc"
}
creates_fh() { grep -c '^POST /boards/b1/tickets$' "$FH/curl.log"; }
printf '[]' > "$FH/tickets.json"
fh_run
check "F-HEALTH run 1: rc 0, filed+closed HP-1 ($(cat "$FH/rc"): $(cat "$FH/out"))" \
  '[ "$(cat "$FH/rc")" = 0 ] && grep -qx "OK hp ticket HP-1 (id t1) filed+closed" "$FH/out"'
check "F-HEALTH run 1: the ticket list read comes before the one create, then one move ($(paste -sd, "$FH/curl.log"))" \
  'l=$(grep -n "^GET /boards/b1/tickets$" "$FH/curl.log" | head -1 | cut -d: -f1); c=$(grep -n "^POST /boards/b1/tickets$" "$FH/curl.log" | head -1 | cut -d: -f1); [ -n "$l" ] && [ -n "$c" ] && [ "$l" -lt "$c" ] && [ "$(creates_fh)" = 1 ] && [ "$(grep -c "^POST /tickets/t1/move$" "$FH/curl.log")" = 1 ]'
check "F-HEALTH run 1: the stored ticket has the title, the PR link, and is done" \
  '[ "$(jq -r ".[0].title + \"|\" + .[0].status" "$FH/tickets.json")" = "$HTITLE|done" ] && jq -e ".[0].description | contains(\"https://github.com/org/hp/pull/1\")" "$FH/tickets.json" >/dev/null'
jq -nc --arg t "$HTITLE" '[{id: "t1", key: "HP-1", title: $t, description: "d", status: "todo"}]' > "$FH/tickets.json"
fh_run
check "F-HEALTH run 2: an open ticket with the same title is reused and moved, no create ($(cat "$FH/out"))" \
  '[ "$(cat "$FH/rc")" = 0 ] && grep -qx "OK hp ticket HP-1 (id t1) filed+closed" "$FH/out" && [ "$(creates_fh)" = 0 ] && [ "$(grep -c "^POST /tickets/t1/move$" "$FH/curl.log")" = 1 ] && [ "$(jq length "$FH/tickets.json")" = 1 ]'
jq -nc --arg t "$HTITLE v2" '[{id: "t1", key: "HP-1", title: $t, description: "d", status: "todo"}]' > "$FH/tickets.json"
fh_run
check "F-HEALTH near miss (a longer title): one create, HP-2 moved ($(cat "$FH/out"))" \
  '[ "$(cat "$FH/rc")" = 0 ] && grep -qx "OK hp ticket HP-2 (id t2) filed+closed" "$FH/out" && [ "$(creates_fh)" = 1 ] && [ "$(grep -c "^POST /tickets/t1/move$" "$FH/curl.log")" = 0 ]'

# ── across every filer ───────────────────────────────────────────────────────────
check "X the Linear world's gh CLI was never called, and no request left the stubs" \
  '[ "$(l7923_gh_calls)" = 0 ] && [ ! -s "$LS_STATE/outside.log" ] && [ ! -s "$LS_STATE/authbad" ]'
leak=$(grep -rlF -- "$LKEY" "$T" 2>/dev/null | grep -v '/env/[a-z-]*\.env$')
check "X the Linear key is in no output, log or state file (found: $leak)" '[ -z "$leak" ]'

echo "filers-dedupe-create.bh-11513: $PASS passed, $FAIL failed"
[ "$FAIL" = 0 ]
