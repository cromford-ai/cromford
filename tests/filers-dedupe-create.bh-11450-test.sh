#!/bin/bash
# tests/filers-dedupe-create.bh-11450-test.sh — BH-11450 (slice C0 of the
# "other filers" ticket of #7923): bin/up10-lane.sh and bin/staff.sh file
# through the filer seam (bin/lib/trk-file.sh, trk_file_once). Each searches
# its project's tracker FIRST and creates ONCE, and a second run creates
# nothing. The tracker is the stateful Linear stub
# (tests/lib/linear-stub.bh-7923.sh): acme/harness-lin maps to cromford,
# whose settings row tracker_adapter.cromford is `linear`.
#
#   E1-E5   trk_file_once --exact: only an OPEN row whose title EQUALS the
#           trimmed query matches (near misses: a longer title, another case,
#           a prefix, a closed row); without --exact the old "title holds the
#           query" rule is unchanged; --exact and --marker must both hold
#   F-UP10  bin/up10-lane.sh --here (the script, from a scratch tree): run 1
#           searches then creates `up10: demo` (ai-build) once and launches
#           run-build.sh on CRO-1; run 2 creates nothing and launches CRO-1
#   F-STAFF bin/staff.sh file_issue (its production body): run 1 creates once
#           with the staff-fp marker and the staff:<agent> label; run 2 reuses
#           the same url; run 3, a rate-limited search, files nothing, sets
#           LISTED=2, and a second call in that tick sends no request
#   X       the Linear world's gh CLI saw 0 calls, nothing left the stubs, and
#           the Linear key is in no output, log or state file
#   HARNESS_TEST_SANDBOX=1 bash tests/filers-dedupe-create.bh-11450-test.sh
set -uo pipefail
. "$(dirname "$0")/lib/scratch.sh" || exit 1
. "$(dirname "$0")/lib/linear-stub.bh-7923.sh" || exit 1
DIR=$(cd "$(dirname "$0")/.." && pwd)
command -v jq >/dev/null 2>&1 || { echo "filers-dedupe-create.bh-11450: jq is required"; exit 1; }
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); }
bad() { FAIL=$((FAIL+1)); echo "FAIL: $1"; }
check() { if eval "$2"; then ok; else bad "$1"; fi; }

LKEY=lin-api-fixture-sentinel-11450
export TRK_LINEAR_API=https://linear.example/graphql LS_KEY_EXPECT="$LKEY" GH_ETAG=0
unset HARNESS_ENV_DIR REGISTRY_SOURCE TRK_DRY GH_TOKEN _TRK_SEARCH_MAX_CACHE _TRK_KIND_CACHE 2>/dev/null || true
# columns: project repo prod board_prefix offset box
printf 'cromford acme/harness-lin - - 0 box-a\n' > "$T/fleet.conf"
export FLEET_CONF="$T/fleet.conf"
# The stub's fixture team, plus the staff label a staff filing carries.
mkdir -p "$T/fix"
cp "$DIR/tests/fixtures/linear-stub.bh-7923/"*.json "$T/fix/"
jq -c '. + [{id: "lbl-staff-dispatcher", name: "staff:dispatcher", team: null}]' \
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

# ── E1-E5: trk_file_once --exact ────────────────────────────────────────────────
EH="$T/e"; env_for "$EH"
printf 'up10: demo\n' > "$T/e-title"
printf 'The up10 brief.\n<!-- mark:e -->\n' > "$T/e-body"
OUT=""; RC=0
# efile <query> [args…] — the seam, sourced in a subshell; OUT and RC.
efile() {
  local q="$1"; shift
  RC=0
  OUT=$( ( export HARNESS="$EH"
           . "$DIR/bin/lib/trk-file.sh" || exit 9
           trk_file_once acme/harness-lin "$q" "$T/e-title" "$T/e-body" "$@" ) 2>>"$T/e.err") || RC=$?
}
fresh
l7923_seed CRO-90 "up10: demo-other" "b"
l7923_seed CRO-91 "UP10: demo" "b"
l7923_seed CRO-92 "re: up10: demo" "b"
l7923_seed CRO-93 "up10: demo" "b"
efile "up10: demo" --exact
check "E1 --exact answers existing CRO-93, past the near misses (rc $RC: $OUT)" \
  '[ "$RC" = 0 ] && [ "$(jq -r .action <<<"$OUT")" = existing ] && [ "$(jq -r .key <<<"$OUT")" = CRO-93 ]'
efile "  up10: demo  " --exact
check "E1 --exact trims the query like tracker_search (rc $RC: $OUT)" \
  '[ "$RC" = 0 ] && [ "$(jq -r .key <<<"$OUT")" = CRO-93 ]'
check "E1 no create" '[ "$(l7923_count TrkCreate)" = 0 ]'

fresh
l7923_seed CRO-90 "up10: demo-other" "b"
l7923_seed CRO-91 "UP10: demo" "b"
l7923_seed CRO-92 "re: up10: demo" "b"
efile "up10: demo" --exact --label ai-build
check "E2 only near misses open: --exact creates once (rc $RC: $OUT)" \
  '[ "$RC" = 0 ] && [ "$(jq -r .action <<<"$OUT")" = created ] && [ "$(jq -r .key <<<"$OUT")" = CRO-1 ] && [ "$(l7923_count TrkCreate)" = 1 ] && searched_then_created'

fresh
l7923_seed CRO-93 "up10: demo" "b" completed
efile "up10: demo" --exact
check "E3 the exact title is closed: --exact creates (rc $RC: $OUT)" \
  '[ "$RC" = 0 ] && [ "$(jq -r .action <<<"$OUT")" = created ] && [ "$(l7923_count TrkCreate)" = 1 ]'

fresh
l7923_seed CRO-90 "up10: demo-other" "b"
efile "up10: demo"
check "E4 without --exact the old rule holds: existing CRO-90 (rc $RC: $OUT)" \
  '[ "$RC" = 0 ] && [ "$(jq -r .action <<<"$OUT")" = existing ] && [ "$(jq -r .key <<<"$OUT")" = CRO-90 ] && [ "$(l7923_count TrkCreate)" = 0 ]'

fresh
l7923_seed CRO-93 "up10: demo" "no marker here"
l7923_seed CRO-94 "up10: demo-other" "x <!-- mark:e -->"
efile "up10: demo" --exact --marker "<!-- mark:e -->"
check "E5 --exact and --marker both must hold: creates (rc $RC: $OUT)" \
  '[ "$RC" = 0 ] && [ "$(jq -r .action <<<"$OUT")" = created ] && [ "$(l7923_count TrkCreate)" = 1 ]'
fresh
l7923_seed CRO-93 "up10: demo" "x <!-- mark:e -->"
efile "up10: demo" --exact --marker "<!-- mark:e -->"
check "E5 exact title with the marker: existing CRO-93 (rc $RC: $OUT)" \
  '[ "$RC" = 0 ] && [ "$(jq -r .key <<<"$OUT")" = CRO-93 ] && [ "$(l7923_count TrkCreate)" = 0 ]'

# ── F-UP10: bin/up10-lane.sh --here ─────────────────────────────────────────────
fresh
UH="$T/up"; env_for "$UH"; mkdir -p "$UH/state" "$T/tmp"
( cd "$DIR" && scratch_install_closure bin/up10-lane.sh "$UH" ) >/dev/null || bad "F-UP10 setup: the closure of bin/up10-lane.sh"
cp "$DIR/bin/project-of.sh" "$DIR/bin/fleet-conf.sh" "$UH/bin/" || bad "F-UP10 setup: project-of and fleet-conf"
# A jobs client whose setting_get answers the stub's settings rows (rc 2 for none).
cat > "$UH/bin/jobs-client.sh" <<'JC'
setting_get() {
  local f="$LS_STATE/setting-$1"
  [ -r "$f" ] || return 2
  sed -n '2,$p' "$f" | jq -r '.setting.value'
}
JC
printf '#!/bin/bash\nprintf "%%s\\n" "$*" >> "$HARNESS/run-build.argv"\n' > "$UH/bin/run-build.sh"
chmod +x "$UH/bin/"*.sh
echo box-a > "$UH/state/box-name"
printf 'Make up10 demo better.\n' > "$T/brief"
up_run() {
  ( export HARNESS="$UH" BOX_NAME=box-a HUB_BOX_NAME=hub-x TMPDIR="$T/tmp"
    bash "$UH/bin/up10-lane.sh" --here demo "$T/brief" ) > "$T/up.out" 2>&1
}
# The launch is detached (setsid … &): wait for the stub to write, bounded.
argv_n() { local n; n=$(cat "$UH/run-build.argv" 2>/dev/null | grep -c .); printf '%s' "${n:-0}"; }
argv_lines() {
  local i
  for i in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16 17 18 19 20; do
    [ "$(argv_n)" -ge "$1" ] && break
    sleep 0.2
  done
  argv_n
}
# An open near miss (another slug that starts the same) is not this slug's ticket.
l7923_seed CRO-80 "up10: demo-other" "another brief" unstarted "" ai-build
up_run; URC=$?
check "F-UP10 run 1: rc 0 and LAUNCHED CRO-1 (rc $URC: $(cat "$T/up.out"))" \
  '[ "$URC" = 0 ] && grep -q "^LAUNCHED CRO-1 (up10: demo)" "$T/up.out"'
check "F-UP10 run 1: one TrkSearch before one TrkCreate, one new ai-build issue titled up10: demo" \
  '[ "$(l7923_count TrkSearch)" = 1 ] && [ "$(l7923_count TrkCreate)" = 1 ] && searched_then_created && [ "$(l7923_issue_count)" = 2 ] && [ "$(l7923_issue CRO-1 | jq -r .title)" = "up10: demo" ] && [ "$(l7923_issue CRO-1 | jq -c .labels)" = "[\"ai-build\"]" ]'
check "F-UP10 run 1: the issue body is the brief" '[ "$(l7923_issue CRO-1 | jq -r .description)" = "Make up10 demo better." ]'
check "F-UP10 run 1: run-build.sh got cromford CRO-1 CRO-1 ($(cat "$UH/run-build.argv" 2>/dev/null))" \
  '[ "$(argv_lines 1)" = 1 ] && [ "$(sed -n 1p "$UH/run-build.argv")" = "cromford CRO-1 CRO-1" ]'
check "F-UP10 run 1: the log names the same build key" 'grep -q "demo launched CRO-1 on box-a" "$UH/logs/up10.log"'
up_run; URC=$?
check "F-UP10 run 2: rc 0, LAUNCHED CRO-1 again (rc $URC: $(cat "$T/up.out"))" \
  '[ "$URC" = 0 ] && grep -q "^LAUNCHED CRO-1 (up10: demo)" "$T/up.out"'
check "F-UP10 run 2: a second TrkSearch, no new TrkCreate, still two issues" \
  '[ "$(l7923_count TrkSearch)" = 2 ] && [ "$(l7923_count TrkCreate)" = 1 ] && [ "$(l7923_issue_count)" = 2 ]'
check "F-UP10 run 2: run-build.sh named CRO-1 again" \
  '[ "$(argv_lines 2)" = 2 ] && [ "$(sed -n 2p "$UH/run-build.argv")" = "cromford CRO-1 CRO-1" ]'
# A search that is rate-limited dies loudly, files nothing and launches nothing.
l7923_arm ratelimit TrkSearch
up_run; URC=$?
l7923_disarm
check "F-UP10 rate-limited search: rc 2, one ALERTS line, no create, no launch ($(cat "$T/up.out"))" \
  '[ "$URC" = 2 ] && [ "$(grep -c "did not answer (rc 75: rate-limited or unreachable) for up10: demo" "$UH/logs/ALERTS.log")" = 1 ] && [ "$(l7923_count TrkCreate)" = 1 ] && [ "$(argv_lines 3)" = 2 ]'

# ── F-STAFF: bin/staff.sh file_issue ────────────────────────────────────────────
fn_of() { awk -v f="$2" '$0 ~ "^"f"\\(\\) \\{" {p=1} p {print} p && /^}/ {exit}' "$1"; }
FI=$(fn_of "$DIR/bin/staff.sh" file_issue)
check "F-STAFF: file_issue() is in bin/staff.sh" '[ -n "$FI" ]'
fresh
SH="$T/staff"; env_for "$SH"; mkdir -p "$SH/tmpd"
FP=fx-staff-fp-queue-depth-q1
ROW=$(jq -cn --arg f "$FP" '{fingerprint: $f, title: "Queue depth over target — 3 days running", body: "Seen at the fixture source — please look.", url: "https://example.com/fx/q1"}')
# st_run <calls> — <calls> file_issue calls in ONE shell (one tick). Prints
# `rc=<rc> url=<ISSUE_URL> listed=<LISTED>` per call.
st_run() {
  ( export HARNESS="$SH" TMPDIR="$T/tmp"
    . "$DIR/bin/lib/trk-file.sh" || exit 9
    REPO=acme/harness-lin AGENT=dispatcher LISTED=0 TMPD="$SH/tmpd"
    log() { printf '%s\n' "$*" >> "$SH/logs/staff.log"; }
    eval "$FI"
    for _ in $(seq 1 "$1"); do
      rc=0; file_issue "$ROW" || rc=$?
      printf 'rc=%s url=%s listed=%s\n' "$rc" "${ISSUE_URL:-}" "$LISTED"
    done ) 2>>"$T/staff.err"
}
S=$(st_run 1)
check "F-STAFF run 1: rc 0 and ISSUE_URL is the Linear url ($S; $(cat "$SH/logs/staff.log" 2>/dev/null))" \
  '[ "$S" = "rc=0 url=https://linear.app/cro/issue/CRO-1 listed=0" ]'
check "F-STAFF run 1: one TrkSearch before one TrkCreate, one issue with the marker and staff:dispatcher" \
  '[ "$(l7923_count TrkSearch)" = 1 ] && [ "$(l7923_count TrkCreate)" = 1 ] && searched_then_created && [ "$(l7923_issue_count)" = 1 ] && l7923_issue CRO-1 | jq -e --arg m "<!-- staff-fp:$FP -->" ".description | contains(\$m)" >/dev/null && [ "$(l7923_issue CRO-1 | jq -c .labels)" = "[\"staff:dispatcher\"]" ]'
check "F-STAFF run 1: title and body carry no em dash" \
  '[ "$(l7923_issue CRO-1 | jq -r .title)" = "Queue depth over target - 3 days running" ] && ! l7923_issue CRO-1 | jq -r .description | grep -q "—"'
S=$(st_run 1)
check "F-STAFF run 2: rc 0 and the same url ($S)" '[ "$S" = "rc=0 url=https://linear.app/cro/issue/CRO-1 listed=0" ]'
check "F-STAFF run 2: a second TrkSearch, no new TrkCreate, still one issue" \
  '[ "$(l7923_count TrkSearch)" = 2 ] && [ "$(l7923_count TrkCreate)" = 1 ] && [ "$(l7923_issue_count)" = 1 ]'
l7923_arm ratelimit TrkSearch
before=$(l7923_count)
S=$(st_run 2)
l7923_disarm
check "F-STAFF run 3: rate-limited search: rc 1, LISTED=2, no url; the second call in the tick also rc 1 ($S)" \
  '[ "$S" = "rc=1 url= listed=2"$'"'"'\n'"'"'"rc=1 url= listed=2" ]'
check "F-STAFF run 3: one request for the whole tick, no create" \
  '[ "$(( $(l7923_count) - before ))" = 1 ] && [ "$(l7923_count TrkCreate)" = 1 ]'
check "F-STAFF run 3: the log says nothing was filed this tick" \
  'grep -q "ticket search rate-limited; nothing filed this tick" "$SH/logs/staff.log"'
# Run 4: an open ticket with the same title but ANOTHER finding's marker is
# not this finding's ticket: one create.
fresh
l7923_seed CRO-70 "Queue depth over target - 3 days running" "x <!-- staff-fp:0ther0ther -->" unstarted "" staff:dispatcher
S=$(st_run 1)
check "F-STAFF run 4: same title, other marker: a new ticket ($S)" \
  '[ "$S" = "rc=0 url=https://linear.app/cro/issue/CRO-1 listed=0" ] && [ "$(l7923_count TrkCreate)" = 1 ] && [ "$(l7923_issue_count)" = 2 ]'

# ── across every filer ───────────────────────────────────────────────────────────
check "X the Linear world's gh CLI was never called, and no request left the stubs" \
  '[ "$(l7923_gh_calls)" = 0 ] && [ ! -s "$LS_STATE/outside.log" ] && [ ! -s "$LS_STATE/authbad" ]'
leak=$(grep -rlF -- "$LKEY" "$T" 2>/dev/null | grep -v '/env/[a-z-]*\.env$')
check "X the Linear key is in no output, log or state file (found: $leak)" '[ -z "$leak" ]'

echo "filers-dedupe-create.bh-11450: $PASS passed, $FAIL failed"
[ "$FAIL" = 0 ]
