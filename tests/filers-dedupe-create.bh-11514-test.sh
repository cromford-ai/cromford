#!/bin/bash
# tests/filers-dedupe-create.bh-11514-test.sh — BH-11514 (slice C4 of #11450,
# "triage and proposal filers"): bin/lib/mrb-act.sh, bin/lib/sentry-triage.sh
# (and bin/lib/discovery-daily.sh, which shares its _st_create) and the
# GitHub arm of bin/post-proposal.sh file through the filer seam
# (bin/lib/trk-file.sh, trk_file_once). Each searches its project's tracker
# FIRST and creates ONCE, and a second run creates nothing. The tracker is the
# stateful Linear stub (tests/lib/linear-stub.bh-7923.sh): acme/harness-lin
# maps to a fleet project whose settings row tracker_adapter.<project> is
# `linear`.
#
#   F-MRB     _mrb_file_ticket (its production body): run 1 searches, then
#             creates one ai-build issue with the marker; the ledger detail
#             issue is the key string; run 2 creates nothing and gives the same
#             url. Near misses that must NOT be reused: a title match with no
#             marker, `Re-land #412` with another marker, a closed issue with
#             the marker. A rate-limited search is rc 75 and creates nothing.
#   F-SENTRY  _st_create with the sentry-issue marker: run 1 creates once with
#             ai-build and hotfix; run 2 answers existing. The base marker and
#             the regressed marker never match each other. A Linear key gives
#             rc 1, no ST_NUM, and an ST_FILE_ERR that names "non-GitHub".
#   F-DD      dd_act (decision ticket) passes the discovery marker: run 1
#             creates once, run 2 creates nothing; a title match without the
#             marker is not reused.
#   F-PROP    bin/post-proposal.sh (the script, from a scratch tree): run 1
#             searches, then creates `[Proposal] Demo` (ai-build) with the
#             proposal marker, ledger posted with ticket_key CRO-1; run 2 (row
#             back at gate_pending) reuses CRO-1. An armed create failure is the
#             unknown outcome (row stays posting); an armed search failure is
#             refused, nothing created (row back to its prior status).
#   X         the Linear world's gh CLI saw 0 calls, nothing left the stubs,
#             and the Linear key is in no output, log or state file
#   HARNESS_TEST_SANDBOX=1 bash tests/filers-dedupe-create.bh-11514-test.sh
set -uo pipefail
. "$(dirname "$0")/lib/scratch.sh" || exit 1
. "$(dirname "$0")/lib/linear-stub.bh-7923.sh" || exit 1
DIR=$(cd "$(dirname "$0")/.." && pwd)
command -v jq >/dev/null 2>&1 || { echo "filers-dedupe-create.bh-11514: jq is required"; exit 1; }
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); }
bad() { FAIL=$((FAIL+1)); echo "FAIL: $1"; }
check() { if eval "$2"; then ok; else bad "$1"; fi; }

LKEY=lin-api-fixture-sentinel-11514
export TRK_LINEAR_API=https://linear.example/graphql LS_KEY_EXPECT="$LKEY" GH_ETAG=0
unset HARNESS_ENV_DIR REGISTRY_SOURCE TRK_DRY GH_TOKEN _TRK_SEARCH_MAX_CACHE _TRK_KIND_CACHE 2>/dev/null || true
# columns: project repo prod board_prefix offset box
printf 'cromford acme/harness-lin - - 0 box-a\n' > "$T/fleet.conf"
export FLEET_CONF="$T/fleet.conf"
mkdir -p "$T/fix" "$T/tmp"
cp "$DIR/tests/fixtures/linear-stub.bh-7923/"*.json "$T/fix/"
jq -c '. + [{id: "lbl-hotfix", name: "hotfix", team: null}]' \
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
# env_for <root> [<project>] — a Linear key and team for <project> under <root>/env.
env_for() { mkdir -p "$1/env" "$1/logs"; printf 'LINEAR_API_KEY=%s\nLINEAR_TEAM=CRO\n' "$LKEY" > "$1/env/${2:-cromford}.env"; }
desc_has() { l7923_issue "$1" | jq -e --arg m "$2" '.description | contains($m)' >/dev/null 2>&1; }

# ── F-MRB: _mrb_file_ticket ─────────────────────────────────────────────────────
MH="$T/mrb"; env_for "$MH"
MKEY="acme/harness-lin@abc123def456"
MMARK="<!-- main-red-reland: $MKEY -->"
MTITLE="Re-land #41 (Add x) — reverted: broke tests/a-test.sh"
printf 'Merge #41 (Add x) broke main.\n' > "$T/mrb-body"
# mrb_run — one _mrb_file_ticket call in a fresh shell. Prints
# `rc=<rc> url=<MRB_TICKET_URL>`; the ledger put lands in $MH/ledger.
mrb_run() {
  ( export HARNESS="$MH" TMPDIR="$T/tmp"
    h="$MH"
    . "$DIR/bin/lib/mrb-act.sh" || exit 9
    job_ledger_row() { return 2; }
    job_ledger_put() { printf '%s %s %s %s\n' "$1" "$2" "$3" "$4" >> "$MH/ledger"; }
    rc=0; _mrb_file_ticket acme/harness-lin main_red_reland "$MKEY" "$MMARK" "$MTITLE" "$T/mrb-body" || rc=$?
    printf 'rc=%s url=%s\n' "$rc" "${MRB_TICKET_URL:-}" ) 2>>"$T/mrb.err"
}
fresh; rm -f "$MH/ledger"
S=$(mrb_run)
check "F-MRB run 1: rc 0 and MRB_TICKET_URL is the Linear url ($S; $(tail -3 "$T/mrb.err" 2>/dev/null))" \
  '[ "$S" = "rc=0 url=https://linear.app/cro/issue/CRO-1" ]'
check "F-MRB run 1: one TrkSearch before one TrkCreate, one issue with the marker and ai-build" \
  '[ "$(l7923_count TrkSearch)" = 1 ] && [ "$(l7923_count TrkCreate)" = 1 ] && searched_then_created && [ "$(l7923_issue_count)" = 1 ] && desc_has CRO-1 "$MMARK" && [ "$(l7923_issue CRO-1 | jq -c .labels)" = "[\"ai-build\"]" ] && [ "$(l7923_issue CRO-1 | jq -r .title)" = "$MTITLE" ]'
check "F-MRB run 1: the body keeps the brief, then the marker" \
  'desc_has CRO-1 "Merge #41 (Add x) broke main."'
check "F-MRB run 1: the ledger row is filed with issue \"CRO-1\" and the url ($(cat "$MH/ledger" 2>/dev/null))" \
  '[ "$(wc -l < "$MH/ledger")" = 1 ] && [ "$(cut -d" " -f1-3 "$MH/ledger")" = "main_red_reland $MKEY filed" ] && [ "$(cut -d" " -f4- "$MH/ledger" | jq -c .)" = "{\"issue\":\"CRO-1\",\"url\":\"https://linear.app/cro/issue/CRO-1\"}" ]'
check "F-MRB run 1: no alert on a clean create" '[ ! -s "$MH/logs/ALERTS.log" ]'
S=$(mrb_run)
check "F-MRB run 2: rc 0 and the same url ($S)" '[ "$S" = "rc=0 url=https://linear.app/cro/issue/CRO-1" ]'
check "F-MRB run 2: a second TrkSearch, no new TrkCreate, still one issue" \
  '[ "$(l7923_count TrkSearch)" = 2 ] && [ "$(l7923_count TrkCreate)" = 1 ] && [ "$(l7923_issue_count)" = 1 ]'
# Near misses: each is NOT this episode's ticket.
fresh
l7923_seed CRO-80 "$MTITLE" "same title, no marker"
l7923_seed CRO-81 "Re-land #412 (Add y) — reverted: broke tests/b-test.sh" "x <!-- main-red-reland: acme/harness-lin@0ther0ther00 -->"
l7923_seed CRO-82 "$MTITLE" "x $MMARK" completed
S=$(mrb_run)
check "F-MRB near misses (no marker, #412, closed with marker): one create ($S)" \
  '[ "$S" = "rc=0 url=https://linear.app/cro/issue/CRO-1" ] && [ "$(l7923_count TrkCreate)" = 1 ] && [ "$(l7923_issue_count)" = 4 ]'
fresh
l7923_arm ratelimit TrkSearch
rm -f "$MH/ledger"
S=$(mrb_run)
l7923_disarm
check "F-MRB rate-limited search: rc 75, no url, no create, no ledger row ($S)" \
  '[ "$S" = "rc=75 url=" ] && [ "$(l7923_count TrkCreate)" = 0 ] && [ ! -s "$MH/ledger" ]'

# ── F-SENTRY: _st_create ────────────────────────────────────────────────────────
SH="$T/sentry"; env_for "$SH"; mkdir -p "$SH/sttmp"
STITLE="Sentry CROMFORD-HARNESS-117: boom in x"
# st_run <marker> <labels-json> — one _st_create call in a fresh shell. Prints
# `rc=<rc> num=<ST_NUM> url=<ST_URL> action=<ST_FILE_ACTION> err=<ST_FILE_ERR>`.
st_run() {
  printf '#### Cause\nboom\n\n%s\n' "$1" > "$T/st-body"
  ( export HARNESS="$SH" TMPDIR="$T/tmp"
    . "$DIR/bin/lib/sentry-triage.sh" || exit 9
    ST_REPO=acme/harness-lin ST_TMP="$SH/sttmp"
    rc=0; _st_create "$STITLE" "$T/st-body" "$2" "$1" || rc=$?
    printf 'rc=%s num=%s url=%s action=%s err=%s\n' "$rc" "${ST_NUM:-}" "${ST_URL:-}" "${ST_FILE_ACTION:-}" "${ST_FILE_ERR:-}" ) 2>>"$T/st.err"
}
SM="<!-- sentry-issue: 117 -->"
SMR="<!-- sentry-issue: 117:regressed -->"
fresh
S=$(st_run "$SM" '["ai-build","hotfix"]')
check "F-SENTRY run 1: one TrkSearch before one TrkCreate, ai-build and hotfix, the marker ($S; $(tail -3 "$T/st.err" 2>/dev/null))" \
  '[ "$(l7923_count TrkSearch)" = 1 ] && [ "$(l7923_count TrkCreate)" = 1 ] && searched_then_created && [ "$(l7923_issue CRO-1 | jq -c ".labels | sort")" = "[\"ai-build\",\"hotfix\"]" ] && desc_has CRO-1 "$SM" && [ "$(l7923_issue CRO-1 | jq -r .title)" = "$STITLE" ]'
check "F-SENTRY run 1: a Linear key is rc 1, no ST_NUM, action created, the error names non-GitHub ($S)" \
  'case "$S" in "rc=1 num= url=https://linear.app/cro/issue/CRO-1 action=created err="*non-GitHub*) true ;; *) false ;; esac'
S=$(st_run "$SM" '["ai-build"]')
check "F-SENTRY run 2: action existing, no new TrkCreate, still one issue ($S)" \
  'case "$S" in "rc=1 num= url=https://linear.app/cro/issue/CRO-1 action=existing err="*non-GitHub*) true ;; *) false ;; esac && [ "$(l7923_count TrkSearch)" = 2 ] && [ "$(l7923_count TrkCreate)" = 1 ] && [ "$(l7923_issue_count)" = 1 ]'
fresh
l7923_seed CRO-90 "Sentry CROMFORD-HARNESS-117: boom in x" "x $SMR"
S=$(st_run "$SM" '["ai-build"]')
check "F-SENTRY the regressed marker is not the base key's ticket: one create ($S)" \
  '[ "$(l7923_count TrkCreate)" = 1 ] && [ "$(l7923_issue_count)" = 2 ] && desc_has CRO-1 "$SM"'
fresh
l7923_seed CRO-90 "Sentry CROMFORD-HARNESS-117: boom in x" "x $SM"
S=$(st_run "$SMR" '["ai-build"]')
check "F-SENTRY the base marker is not the regressed key's ticket: one create ($S)" \
  '[ "$(l7923_count TrkCreate)" = 1 ] && [ "$(l7923_issue_count)" = 2 ] && desc_has CRO-1 "$SMR"'
fresh
l7923_arm ratelimit TrkSearch
S=$(st_run "$SM" '["ai-build"]')
l7923_disarm
check "F-SENTRY rate-limited search: rc 1, no create, the error is the seam's line ($S)" \
  'case "$S" in "rc=1 num= url= action= err=trk-file: acme/harness-lin search was rate-limited; nothing filed") true ;; *) false ;; esac && [ "$(l7923_count TrkCreate)" = 0 ]'

# ── F-DD: dd_act (decision ticket) ──────────────────────────────────────────────
# TEST-CHANGE (BH-9796): the item's source is sentry, a source with an adapter.
# dd_act now runs the source scrub on the model text and fails closed for a
# source that has no adapter, so "posthog" (no adapter) files nothing.
DH="$T/dd"; env_for "$DH"; mkdir -p "$DH/sttmp"
DET=$(jq -nc '{source: "sentry", id: "55", url: "https://example.com/e/55", count: 9, count_24h: 3,
  decision: "ticket", diagnosis: {title: "checkout throws", cause: "a null cart", proposed_fix: "guard it", acceptance_tests: ["cart null test"]}}')
DM="<!-- discovery: sentry/55 -->"
dd_run() {
  ( export HARNESS="$DH" TMPDIR="$T/tmp"
    . "$DIR/bin/lib/discovery-daily.sh" || exit 9
    ST_REPO=acme/harness-lin ST_TMP="$DH/sttmp" ST_NOW=1791676800 DD_P=demo DD_TICKET_TITLE_CHARS=120 ST_HOTFIX_24H=50 ST_OUT=""
    _st_day_capped() { return 1; }
    _st_save() { printf '%s %s\n' "$1" "$2" >> "$DH/ledger"; }
    _st_day_filed_add() { printf 'day %s\n' "$1" >> "$DH/ledger"; }
    rc=0; dd_act "demo/sentry/55" "$DET" || rc=$?
    printf 'rc=%s out=%s\n' "$rc" "$ST_OUT" ) 2>>"$T/dd.err"
}
fresh; rm -f "$DH/ledger"
S=$(dd_run)
check "F-DD run 1: one TrkSearch before one TrkCreate, the discovery marker on the issue ($S; $(tail -3 "$T/dd.err" 2>/dev/null))" \
  '[ "$(l7923_count TrkSearch)" = 1 ] && [ "$(l7923_count TrkCreate)" = 1 ] && searched_then_created && desc_has CRO-1 "$DM" && [ "$(l7923_issue CRO-1 | jq -r .title)" = "Sentry 55: checkout throws" ]'
check "F-DD run 1: a Linear key stays diagnosed (skip, no ticketed row), and the log names the seam's error" \
  '[ "$S" = "rc=0 out=skip" ] && [ ! -s "$DH/ledger" ] && grep -q "demo/sentry/55 create failed (filed CRO-1 on a non-GitHub tracker" "$DH/logs/discovery-daily.log"'
S=$(dd_run)
check "F-DD run 2: no new TrkCreate, still one issue ($S)" \
  '[ "$(l7923_count TrkSearch)" = 2 ] && [ "$(l7923_count TrkCreate)" = 1 ] && [ "$(l7923_issue_count)" = 1 ]'
fresh; rm -f "$DH/ledger"
l7923_seed CRO-60 "Sentry 55: checkout throws" "same title, no discovery marker"
S=$(dd_run)
check "F-DD a title match without the marker is not this item's ticket: one create ($S)" \
  '[ "$(l7923_count TrkCreate)" = 1 ] && [ "$(l7923_issue_count)" = 2 ] && desc_has CRO-1 "$DM"'

# ── F-PROP: bin/post-proposal.sh ────────────────────────────────────────────────
PH="$T/prop"; env_for "$PH" demo-gh; mkdir -p "$PH/state" "$T/pp" "$T/pdb"
cp -rs "$DIR/bin" "$PH/bin"
rm -f "$PH/bin/beat.sh"
printf '#!/bin/bash\nprintf "%%s\\n" "$1" >> "%s/beats.jsonl"\nexit 0\n' "$T" > "$PH/bin/beat.sh"; chmod +x "$PH/bin/beat.sh"
printf 'demo-gh acme/harness-lin - - 0 box-a\n' > "$PH/fleet.conf"
# The proposal rows route of the jobs worker (a file per row); every other
# request goes to the Linear stub's curl.
cat > "$T/pp/curl" <<'CURL'
#!/bin/bash
M=GET; D=""; W=0; F=0; URL=""; a=("$@")
while [ $# -gt 0 ]; do
  case "$1" in
    -X) M=$2; shift ;;
    -d|--data-binary) D=$2; shift ;;
    -w) W=1; shift ;;
    -H|-m|--max-time|--connect-timeout|-o) shift ;;
    -sf|-fs|-f) F=1 ;;
    -*) ;;
    *) URL=$1 ;;
  esac
  shift
done
case "$URL" in https://jobs.example/api/product-proposals*) ;; *) exec "$STUB_L7923/curl" "${a[@]}" ;; esac
case "$D" in @*) D=$(cat "${D#@}") ;; esac
ans() {
  if [ "$F" = 1 ] && [ "$W" = 0 ] && [ "$1" -ge 400 ] 2>/dev/null; then exit 22; fi
  printf '%s' "$2"; [ "$W" = 1 ] && printf '\n%s' "$1"; exit 0
}
q=${URL#*\?}; [ "$q" = "$URL" ] && q=""
echo "jobs $M $(jq -r '.status // empty' <<<"${D:-{\}}" 2>/dev/null)" >> "$STUB_PDB/seq"
if [ "$M" = PUT ]; then
  p=$(jq -r .project <<<"$D"); s=$(jq -r .proposal_id <<<"$D"); f="$STUB_PDB/$p--$s.json"
  if [ "$(jq -r '.if_absent // false' <<<"$D")" = true ] && [ -f "$f" ]; then
    ans 200 "$(jq -c '{proposal: ., inserted: false}' "$f")"
  fi
  jq -c '{project, proposal_id, status, record, updated_at: "2026-12-06T00:00:00Z"}' <<<"$D" > "$f"
  ans 200 "$(jq -c '{proposal: .}' "$f")"
fi
qp() { printf '%s' "$q" | tr '&' '\n' | sed -n "s/^$1=//p" | head -1; }
p=$(qp project); s=$(qp proposal_id)
if [ -n "$s" ]; then
  [ -f "$STUB_PDB/$p--$s.json" ] || ans 404 '{"error":"proposal not found"}'
  ans 200 "$(jq -c '{proposal: .}' "$STUB_PDB/$p--$s.json")"
fi
ans 200 "$(cat /dev/null "$STUB_PDB"/"$p"--*.json 2>/dev/null | jq -sc '{proposals: ., truncated: false, as_of: "t"}')"
CURL
chmod +x "$T/pp/curl"
l7923_set tracker_adapter.demo-gh linear
l7923_set lane.archie-research.approve_files_issue_repos acme/harness-lin
PSLUG=demo-slug
PMARK="<!-- proposal: prop:demo-gh:$PSLUG -->"
mkdir -p "$T/idea"
printf '<p>idea</p>{{MOCKUP_BLOCK}}' > "$T/idea/ticket.html"; printf '<div>mock</div>' > "$T/idea/mockup.html"
# preset <status> — the ledger entry and the row at <status>.
preset() {
  jq -nc --arg d "$T/idea" --arg s "$1" --arg slug "$PSLUG" '[{slug:$slug,title:"Demo",status:$s,dir:$d,updated_at:"2026-12-06T00:00:00Z"}]' \
    > "$PH/state/product-demo-gh.ledger.json"
  rm -f "$T/pdb/"*.json
  if [ "$1" != none ]; then
    jq -nc --arg s "$1" --arg slug "$PSLUG" '{project:"demo-gh",proposal_id:$slug,status:$s,record:{},updated_at:"t"}' > "$T/pdb/demo-gh--$PSLUG.json"
  fi
}
prow() { jq -r .status "$T/pdb/demo-gh--$PSLUG.json" 2>/dev/null; }
pled() { jq -r --arg s "$PSLUG" '[.[] | select(.slug == $s)] | last | .'"$1"' // empty' "$PH/state/product-demo-gh.ledger.json" 2>/dev/null; }
pp_run() {
  ( export HARNESS="$PH" FLEET_CONF="$PH/fleet.conf" PATH="$T/pp:$PATH" STUB_L7923="$T/l7923" STUB_PDB="$T/pdb" TMPDIR="$T/tmp" GH_APP_TOKENS=0
    unset _TRK_SEARCH_MAX_CACHE
    bash "$PH/bin/post-proposal.sh" demo-gh "$PSLUG" ) > "$T/pp.out" 2>&1
}
fresh; preset none
pp_run; PRC=$?
check "F-PROP run 1: exit 0 and the posted line names CRO-1 (rc $PRC: $(cat "$T/pp.out"); $(cat "$PH/logs/ALERTS.log" 2>/dev/null))" \
  '[ "$PRC" = 0 ] && grep -q "posted proposal $PSLUG as acme/harness-linCRO-1" "$T/pp.out"'
check "F-PROP run 1: one TrkSearch before one TrkCreate, [Proposal] Demo with ai-build and the proposal marker" \
  '[ "$(l7923_count TrkSearch)" = 1 ] && [ "$(l7923_count TrkCreate)" = 1 ] && searched_then_created && [ "$(l7923_issue CRO-1 | jq -r .title)" = "[Proposal] Demo" ] && [ "$(l7923_issue CRO-1 | jq -c .labels)" = "[\"ai-build\"]" ] && desc_has CRO-1 "$PMARK" && desc_has CRO-1 "<div>mock</div>"'
check "F-PROP run 1: ledger posted, ticket_key CRO-1, ticket_url the Linear url, row posted" \
  '[ "$(pled status)" = posted ] && [ "$(pled ticket_key)" = CRO-1 ] && [ "$(pled ticket_url)" = https://linear.app/cro/issue/CRO-1 ] && [ "$(prow)" = posted ]'
check "F-PROP run 1: the beat carries ticket_key CRO-1" \
  '[ "$(tail -1 "$T/beats.jsonl" | jq -r .ticket_key)" = CRO-1 ]'
preset gate_pending
pp_run; PRC=$?
check "F-PROP run 2: exit 0, no new TrkCreate, ticket_key CRO-1 reused (rc $PRC: $(cat "$T/pp.out"))" \
  '[ "$PRC" = 0 ] && [ "$(l7923_count TrkSearch)" = 2 ] && [ "$(l7923_count TrkCreate)" = 1 ] && [ "$(l7923_issue_count)" = 1 ] && [ "$(pled ticket_key)" = CRO-1 ] && [ "$(prow)" = posted ] && grep -q "existing issue, marker" "$T/pp.out"'
# Same title, another slug's marker: a new issue (never another slug's ticket).
fresh; l7923_seed CRO-50 "[Proposal] Demo" "x <!-- proposal: prop:demo-gh:other-slug -->" unstarted "" ai-build
preset gate_pending
pp_run; PRC=$?
check "F-PROP same title, other slug: one create (rc $PRC: $(cat "$T/pp.out"))" \
  '[ "$PRC" = 0 ] && [ "$(l7923_count TrkCreate)" = 1 ] && [ "$(pled ticket_key)" = CRO-1 ]'
# A create that fails: the outcome is unknown, the row stays posting.
fresh; preset gate_pending; : > "$PH/logs/ALERTS.log"; scratch_rm "$PH/state/alert-line-sent" || exit 1; mkdir -p "$PH/state"
l7923_arm fail TrkCreate
pp_run; PRC=$?
l7923_disarm
check "F-PROP failed create: exit 1, row stays posting, one 'unknown outcome' alert (rc $PRC: $(cat "$PH/logs/ALERTS.log" 2>/dev/null))" \
  '[ "$PRC" = 1 ] && [ "$(prow)" = posting ] && [ "$(grep -c "unknown outcome" "$PH/logs/ALERTS.log" 2>/dev/null)" = 1 ] && [ "$(pled status)" != posted ]'
# A search that fails: refused, nothing created, the row goes back.
fresh; preset gate_pending; : > "$PH/logs/ALERTS.log"; scratch_rm "$PH/state/alert-line-sent" || exit 1; mkdir -p "$PH/state"
l7923_arm fail TrkSearch
pp_run; PRC=$?
l7923_disarm
check "F-PROP failed search: exit 1, no create, row back to gate_pending, one 'refused, nothing created' alert (rc $PRC: $(cat "$PH/logs/ALERTS.log" 2>/dev/null))" \
  '[ "$PRC" = 1 ] && [ "$(l7923_count TrkCreate)" = 0 ] && [ "$(prow)" = gate_pending ] && [ "$(grep -c "refused, nothing created" "$PH/logs/ALERTS.log" 2>/dev/null)" = 1 ] && grep -q "search failed" "$PH/logs/ALERTS.log"'
# The classifier, one case per seam line (plan, Failure modes).
CLS=$(awk '/^pp_seam_class\(\) \{/ {p=1} p {print} p && /^}/ {exit}' "$DIR/bin/post-proposal.sh")
check "F-PROP the seam-line classifier is in bin/post-proposal.sh" '[ -n "$CLS" ]'
eval "$CLS"
while IFS='|' read -r line want; do
  [ -n "$line" ] || continue
  got=$(pp_seam_class "$line")
  check "F-PROP classify '$line' -> $want (got $got)" '[ "$got" = "$want" ]'
done <<'EOF'
trk-file: acme/x search failed (rc 1); nothing filed|refused
trk-file: acme/x search was rate-limited; nothing filed|refused
trk-file: search full at 100 rows; a duplicate is not ruled out|refused
trk-file: acme/x read of 7 failed (rc 1); nothing filed|refused
trk-file: acme/x: no tracker context (LINEAR_API_KEY)|refused
trk-file: acme/x create was rate-limited; nothing filed|refused
trk-file: acme/x create failed (rc 1); nothing filed|unknown
trk-file: acme/x create answered rc 0 with no id|unknown
EOF

# ── across every filer ───────────────────────────────────────────────────────────
check "X the Linear world's gh CLI was never called, and no request left the stubs ($(cat "$LS_STATE/outside.log" 2>/dev/null))" \
  '[ "$(l7923_gh_calls)" = 0 ] && [ ! -s "$LS_STATE/outside.log" ] && [ ! -s "$LS_STATE/authbad" ]'
leak=$(grep -rlF -- "$LKEY" "$T" 2>/dev/null | grep -v '/env/[a-z-]*\.env$')
check "X the Linear key is in no output, log or state file (found: $leak)" '[ -z "$leak" ]'

echo "filers-dedupe-create.bh-11514: $PASS passed, $FAIL failed"
[ "$FAIL" = 0 ]
