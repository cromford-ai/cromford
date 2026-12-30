#!/bin/bash
# tests/lookback-filers-tracker.bh-11512-test.sh — BH-11512 (slice C2 of #11450,
# "lookback filers"): bin/lib/lookback-file.sh, bin/lib/lookback-board.sh and
# bin/lib/lookback-followup.sh read, comment and file through the tracker
# contract (trk_file_once, tracker_read, tracker_comment), not through direct
# GitHub or board calls.
#
# The harness repo acme/harness-lin maps to cromford, whose settings row
# tracker_adapter.cromford is `linear`: the stateful Linear stub
# (tests/lib/linear-stub.bh-7923.sh) is the tracker. acme-os is a board
# project (/api/board) answered by a curl recorder; nob-os has a board prefix
# but its settings row says `linear`. The ledger is a file-backed recorder.
# Every case seeds its own state (fresh, unique ids); no case reads another's.
#
#   LF1 no row: one TrkSearch before one TrkCreate (ai-build, the marker); the
#       row has issue = issue_id = the tracker id CRO-1; rc 0
#   LF2 no row, an open issue with the marker: no create, one comment that
#       lists only the new id, the row healed; rc 3
#   LF3 a row on an open issue: read then comment, no search; rc 3
#   LF4 a row on a closed issue: a new create, prior_issue kept; rc 0
#   LF5 a rate-limited search: no create, no row; rc 1 (never 75)
#   LF6 an open issue with the same title and another fingerprint: creates
#   LB1 board, no row: one create with Idempotency-Key lookback-<fp>, after
#       the search; the token on no argv line; rc 0
#   LB2 board, a row on an open ticket: one comment through tracker_comment; rc 3
#   LB3 board, a row on a done ticket: create with key lookback-<fp>-<tid>
#   LB4 a project whose tracker kind is not board: rc 4, zero board calls
#   FU1 a due Linear row: the follow-up comments on CRO-* through the contract
#   FU2 an old GitHub row (issue number only): lookback_issue_comment gets it
#   AD1 _trk_board_curl: token on stdin, not argv, with TRK_BOARD_TOKEN_STDIN set or not (AD2)
#   AD2 without it: the argv form and log line are unchanged
#   X   the gh CLI saw 0 calls, nothing left the stubs, no key in any output
#   HARNESS_TEST_SANDBOX=1 bash tests/lookback-filers-tracker.bh-11512-test.sh
set -uo pipefail
. "$(dirname "$0")/lib/scratch.sh" || exit 1
. "$(dirname "$0")/lib/linear-stub.bh-7923.sh" || exit 1
DIR=$(cd "$(dirname "$0")/.." && pwd)
command -v jq >/dev/null 2>&1 || { echo "lookback-filers-tracker.bh-11512: jq is required"; exit 1; }
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); }
bad() { FAIL=$((FAIL+1)); echo "FAIL: $1"; }
check() { if eval "$2"; then ok; else bad "$1"; fi; }

LKEY=lin-api-fixture-sentinel-11512
BTOKEN=board-tok-fixture-11512
export TRK_LINEAR_API=https://linear.example/graphql LS_KEY_EXPECT="$LKEY" GH_ETAG=0
unset HARNESS_ENV_DIR REGISTRY_SOURCE TRK_DRY GH_TOKEN _TRK_SEARCH_MAX_CACHE _TRK_KIND_CACHE \
  TRK_BOARD_TOKEN_STDIN TRK_ADAPTER LOOKBACK_DRY HARNESS_DEPLOYMENT_FILE 2>/dev/null || true
REPO=acme/harness-lin
FP=c2f0aa11bb22cc33
MARK="<!-- lookback-cluster: $FP -->"
TITLE="Rebase lane gives up on generated hunks"

# columns: project repo prod board_prefix offset box
cat > "$T/fleet.conf" <<'CONF'
cromford acme/harness-lin -                     -           0 box-a
acme-os       acme/acme-os     https://os.acme.test  /api/board  2 box-a
nob-os        acme/nob-os      https://nob.test      /api/board  3 box-a
CONF
export FLEET_CONF="$T/fleet.conf"
mkdir -p "$T/fix"
cp "$DIR/tests/fixtures/linear-stub.bh-7923/"*.json "$T/fix/"
l7923_setup "$T" "$T/fix" || { echo "stub setup failed"; exit 1; }
l7923_set tracker_adapter.cromford linear
l7923_set tracker_adapter.nob-os linear

# The scratch harness: the three libs and their closures (the tracker adapters
# included), and the scripts the seam runs.
H="$T/h"
mkdir -p "$H/bin/lib/tracker" "$H/env" "$H/logs" "$H/state" "$H/flags"
for s in bin/lib/lookback-file.sh bin/lib/lookback-board.sh bin/lib/lookback-followup.sh bin/lib/trk-file.sh \
         bin/lib/tracker.sh bin/project-of.sh bin/fleet-conf.sh bin/internal-token-for.sh bin/lib/internal-token.sh; do
  ( cd "$DIR" && scratch_install_closure "$s" "$H" ) >/dev/null || bad "setup: the closure of $s"
done
# A jobs client whose setting_get answers the stub's settings rows (rc 2 for none).
cat > "$H/bin/jobs-client.sh" <<'JC'
setting_get() {
  local f="$LS_STATE/setting-$1"
  [ -r "$f" ] || return 2
  sed -n '2,$p' "$f" | jq -r '.setting.value'
}
JC
# The follow-up's collector: an empty, complete bundle.
cat > "$H/bin/lookback-collect.sh" <<'SH'
#!/bin/bash
out=""; while [ $# -gt 0 ]; do [ "$1" = --out ] && out="$2"; shift; done
printf '{"items":[],"sources":{"alerts":{"ok":true,"n":0,"truncated":false}},"incomplete":false}\n' > "$out"
SH
chmod +x "$H/bin/"*.sh
printf 'LINEAR_API_KEY=%s\nLINEAR_TEAM=CRO\n' "$LKEY" > "$H/env/cromford.env"
printf 'ACME_INTERNAL_API_TOKEN=%s\nACME_API_BASE=https://os.acme.test/\n' "$BTOKEN" > "$H/env/acme-os.env"
# nob-os has a working Linear context too: only the board gate keeps it off.
printf 'NOB_INTERNAL_API_TOKEN=%s\nNOB_API_BASE=https://nob.test\nLINEAR_API_KEY=%s\nLINEAR_TEAM=CRO\n' "$BTOKEN" "$LKEY" > "$H/env/nob-os.env"
RUN="$T/run"; mkdir -p "$RUN"
printf '{"items":[]}\n' > "$RUN/bundle.json"

# The board curl recorder: first on PATH for the LB and AD cases only. A board
# URL is answered and recorded (`METHOD URL`, argv, the -K config from stdin);
# anything else goes to the Linear stub's curl.
mkdir -p "$T/bpath"
cat > "$T/bpath/curl" <<SH
#!/bin/bash
url=""; m=GET; data=""; k=0
for a in "\$@"; do case "\$a" in https://os.acme.test/*|https://nob.test/*) url="\$a" ;; esac; done
[ -n "\$url" ] || exec "$T/l7923/curl" "\$@"
printf '%s\n' "\$*" >> "$T/calls.argv"
while [ \$# -gt 0 ]; do
  case "\$1" in
    -X) m="\$2"; shift ;;
    --data-binary) data="\${2#@}"; shift ;;
    -K) k=1; shift ;;
    -H|--max-time) shift ;;
  esac
  shift
done
[ "\$k" = 1 ] && cat >> "$T/calls.cfg"
n=\$(( \$(cat "$T/calls.curl" 2>/dev/null | wc -l) + 1 ))
printf '%s %s\n' "\$m" "\$url" >> "$T/calls.curl"
[ -n "\$data" ] && cp "\$data" "$T/bodies/\$n.json"
case "\$m \$url" in
  "GET "*/boards) echo '[{"id":"product-board"}]' ;;
  "GET "*/boards/*/tickets) echo '{"tickets":[{"id":"t-400","key":"TK-400","title":"$TITLE","status":"done"}]}' ;;
  "GET "*/tickets/t-901) echo '{"ticket":{"id":"t-901","key":"TK-901","status":"new"}}' ;;
  "GET "*/tickets/*) cat "\${STUB_TICKET:-/dev/null}" ;;
  "POST "*/boards/*/tickets) echo '{"ticket":{"id":"t-901","key":"TK-901"}}' ;;
  "POST "*/tickets/*/comments) echo '{"ok":true}' ;;
  *) exit 22 ;;
esac
SH
chmod +x "$T/bpath/curl"
# TEST-CHANGE BH-11972: the adapter resolves the board host before the call.
. "$(dirname "$0")/lib/board-net.bh-11972.sh" || exit 1
board_getent "$T/bpath" || exit 1

# File-backed ledger recorders.
job_ledger_row() {
  [ -f "$T/ledger/$2" ] || return 2
  cat "$T/ledger/$2"
}
job_ledger_put() {
  printf 'put %s %s %s\n' "$1" "$2" "$3" >> "$T/calls.ledger"
  jq -nc --arg s "$3" --arg d "$4" '{status:$s,detail:($d|fromjson)}' > "$T/ledger/$2"
}
job_ledger_list() {
  local f; for f in "$T/ledger"/*; do [ -f "$f" ] && printf '%s\t%s\t-\t-\n' "${f##*/}" "$(jq -r .status "$f")"; done
}

fresh() {
  printf '[]' > "$LS_STATE/issues.json"
  rm -f "$LS_STATE/reqs" "$LS_STATE/issue-seq" "$LS_STATE"/arm-*
  rm -rf "$T/ledger" "$T/bodies" "$T"/calls.*
  mkdir -p "$T/ledger" "$T/bodies"
}
seed_row() { # seed_row <detail json> [status]
  jq -nc --argjson d "$1" --arg s "${2:-filed}" '{status:$s,detail:$d}' > "$T/ledger/$FP"
}
cluster() { # cluster <ids json> [project] [target]
  jq -nc --arg fp "$FP" --arg t "$TITLE" --argjson ids "$1" --arg p "${2:-cromford}" --arg tg "${3:-harness}" \
    '{fingerprint:$fp,key_kind:"lane",key_value:"rebase",project:$p,target:$tg,title:$t,
      cause:"The rebase lane stops after 3 rounds.",proposed_fix:"Resolve the generated hunk.",item_ids:$ids}'
}
row() { cat "$T/ledger/$FP" 2>/dev/null; }
searched_then_created() {
  local s c
  s=$(awk '$2 == "TrkSearch" {print $1; exit}' "$LS_STATE/reqs" 2>/dev/null)
  c=$(awk '$2 == "TrkCreate" {print $1; exit}' "$LS_STATE/reqs" 2>/dev/null)
  [ -n "$s" ] && [ -n "$c" ] && [ "$s" -lt "$c" ]
}
OUT=""; RC=0
# lf <cluster json> — lookback_file_harness from the scratch lib, in a subshell.
lf() {
  RC=0
  OUT=$( ( export HARNESS="$H" LOOKBACK_HARNESS_REPO="$REPO" TMPDIR="$T"
           . "$H/bin/lib/lookback-file.sh" || exit 9
           lookback_file_harness "$1" "$RUN" ) 2>>"$T/lf.err") || RC=$?
}
# lb <cluster json> — lookback_file_board, with the board curl first on PATH.
lb() {
  RC=0
  OUT=$( ( export HARNESS="$H" TMPDIR="$T" PATH="$T/bpath:$PATH"
           . "$H/bin/lib/lookback-board.sh" || exit 9
           lookback_file_board "$1" "$RUN" ) 2>>"$T/lb.err") || RC=$?
}

# ── LF1 no row: search, then one create ─────────────────────────────────────────
fresh
lf "$(cluster '["i0","i1"]')"
check "LF1 rc 0 ($RC: $OUT)" '[ "$RC" = 0 ]'
check "LF1 one TrkSearch before one TrkCreate" \
  '[ "$(l7923_count TrkSearch)" = 1 ] && [ "$(l7923_count TrkCreate)" = 1 ] && searched_then_created'
check "LF1 the issue: the title, ai-build, the marker and both ids" \
  '[ "$(l7923_issue CRO-1 | jq -r .title)" = "$TITLE" ] && [ "$(l7923_issue CRO-1 | jq -c .labels)" = "[\"ai-build\"]" ] && l7923_issue CRO-1 | jq -e --arg m "$MARK" ".description | contains(\$m) and contains(\"\`i0\`\") and contains(\"\`i1\`\")" >/dev/null'
check "LF1 the row: issue and issue_id are the tracker key CRO-1, the url is Linear's ($(row))" \
  '[ "$(row | jq -c "[.status,.detail.repo,.detail.issue,.detail.issue_id,.detail.url,.detail.item_ids]")" = "[\"filed\",\"$REPO\",\"CRO-1\",\"CRO-1\",\"https://linear.app/cro/issue/CRO-1\",[\"i0\",\"i1\"]]" ]'
check "LF1 the summary names the key and the url ($OUT)" \
  '[ "${OUT#CRO-1 $TITLE (2 items) https://linear.app/cro/issue/CRO-1}" != "$OUT" ]'
# A second run of the same week: the row answers, nothing is created.
lf "$(cluster '["i0","i1"]')"
check "LF1 a second run creates nothing (rc $RC: $OUT)" '[ "$RC" = 4 ] && [ "$(l7923_count TrkCreate)" = 1 ]'

# ── LF2 the row lost, the issue open with the marker ────────────────────────────
fresh
l7923_seed CRO-7 "$TITLE" "Evidence: - \`i0\` - \`i1\` $MARK"
lf "$(cluster '["i0","i1","i2"]')"
check "LF2 rc 3 ($RC: $OUT)" '[ "$RC" = 3 ]'
check "LF2 no create, one comment" '[ "$(l7923_count TrkCreate)" = 0 ] && [ "$(l7923_count TrkComment)" = 1 ]'
C=$(l7923_issue CRO-7 | jq -r '.comments[0].body // ""')
check "LF2 the comment lists only the new id and the marker" \
  '[[ "$C" == *"\`i2\`"* ]] && [[ "$C" != *"\`i0\`"* ]] && [[ "$C" == *"$MARK"* ]]'
check "LF2 the row is healed on CRO-7 ($(row))" \
  '[ "$(row | jq -c "[.status,.detail.issue,.detail.issue_id,.detail.item_ids]")" = "[\"filed\",\"CRO-7\",\"CRO-7\",[\"i0\",\"i1\",\"i2\"]]" ]'

# ── LF3 a row on an open issue ───────────────────────────────────────────────────
fresh
l7923_seed CRO-8 "$TITLE" "body $MARK"
seed_row "$(jq -nc --arg r "$REPO" '{repo:$r,issue:"CRO-8",issue_id:"CRO-8",item_ids:["i0"],filed_at:"2026-11-01T00:00:00Z"}')"
lf "$(cluster '["i0","i3"]')"
check "LF3 rc 3 ($RC: $OUT)" '[ "$RC" = 3 ]'
check "LF3 read then comment, no search, no create" \
  '[ "$(l7923_count TrkSearch)" = 0 ] && [ "$(l7923_count TrkIssue)" = 1 ] && [ "$(l7923_count TrkComment)" = 1 ] && [ "$(l7923_count TrkCreate)" = 0 ]'
check "LF3 the comment is on CRO-8 with the new id" '[[ "$(l7923_issue CRO-8 | jq -r ".comments[0].body")" == *"\`i3\`"* ]]'
check "LF3 filed_at kept, ids unioned" \
  '[ "$(row | jq -c "[.detail.filed_at,.detail.item_ids]")" = "[\"2026-11-01T00:00:00Z\",[\"i0\",\"i3\"]]" ]'

# ── LF4 a row on a closed issue ──────────────────────────────────────────────────
fresh
l7923_seed CRO-9 "$TITLE" "body $MARK" completed
seed_row "$(jq -nc --arg r "$REPO" '{repo:$r,issue:"CRO-9",issue_id:"CRO-9",item_ids:["i0"]}')" followed_up_stopped
lf "$(cluster '["i0","i1"]')"
check "LF4 rc 0, one create ($RC: $OUT)" '[ "$RC" = 0 ] && [ "$(l7923_count TrkCreate)" = 1 ]'
check "LF4 the new row keeps prior_issue CRO-9 ($(row))" \
  '[ "$(row | jq -c "[.status,.detail.issue,.detail.prior_issue]")" = "[\"filed\",\"CRO-1\",\"CRO-9\"]" ]'

# ── LF5 a rate-limited search ────────────────────────────────────────────────────
fresh
l7923_arm ratelimit TrkSearch
lf "$(cluster '["i0","i1"]')"
l7923_disarm
check "LF5 rc 1, not 75 ($RC: $OUT)" '[ "$RC" = 1 ]'
check "LF5 no create, no row" '[ "$(l7923_count TrkCreate)" = 0 ] && [ ! -f "$T/ledger/$FP" ]'
check "LF5 the line names the seam ($OUT)" '[[ "$OUT" == "file failed: trk-file: "*"rate-limited"* ]]'

# ── LF6 the same title, another fingerprint's marker ─────────────────────────────
fresh
l7923_seed CRO-12 "$TITLE" "body <!-- lookback-cluster: ffffffffffffffff --> mentions $FP in prose"
lf "$(cluster '["i0","i1"]')"
check "LF6 a new issue (rc $RC: $OUT)" '[ "$RC" = 0 ] && [ "$(l7923_count TrkCreate)" = 1 ] && [ "$(l7923_issue_count)" = 2 ]'

# ── LB1-LB4 the board filer ──────────────────────────────────────────────────────
BC=$(cluster '["alerts:1","alerts:2"]' acme-os app)
fresh
lb "$BC"
check "LB1 rc 0 ($RC: $OUT)" '[ "$RC" = 0 ]'
# the board list read (the search) is line 2; the one POST comes after it
check "LB1 the search reads come before the one create ($(tr "\n" , < "$T/calls.curl" 2>/dev/null))" \
  '[ "$(grep -c "^POST " "$T/calls.curl")" = 1 ] && [ "$(sed -n 2p "$T/calls.curl")" = "GET https://os.acme.test/api/board/boards/product-board/tickets" ] && [ "$(grep -n "^POST " "$T/calls.curl" | cut -d: -f1)" -gt 2 ] && [ "$(grep "^POST " "$T/calls.curl")" = "POST https://os.acme.test/api/board/boards/product-board/tickets" ]'
check "LB1 Idempotency-Key lookback-<fp>" '[ "$(grep -c "Idempotency-Key: lookback-$FP\$\|Idempotency-Key: lookback-$FP " "$T/calls.argv")" = 1 ]'
check "LB1 the token rides stdin, never argv" \
  '! grep -qF "$BTOKEN" "$T/calls.argv" && grep -qF "Authorization: Bearer $BTOKEN" "$T/calls.cfg"'
check "LB1 the description ends with the fingerprint" \
  '[ "$(jq -r .description "$(ls "$T/bodies"/*.json | tail -n 1)" | tail -n 1)" = "<p>lookback-cluster: $FP</p>" ]'
check "LB1 the row ($(row))" '[ "$(row | jq -c "[.status,.detail.board,.detail.ticket_id,.detail.key]")" = "[\"filed\",\"acme-os\",\"t-901\",\"TK-901\"]" ]'
check "LB1 no Linear request" '[ "$(l7923_count)" = 0 ]'

fresh
printf '{"ticket":{"id":"t-500","key":"TK-500","status":"in_progress"}}\n' > "$T/t-open.json"
seed_row '{"board":"acme-os","ticket_id":"t-500","item_ids":["alerts:1"],"project":"acme-os"}'
STUB_TICKET="$T/t-open.json" lb "$BC"
check "LB2 rc 3 ($RC: $OUT)" '[ "$RC" = 3 ]'
check "LB2 one read, one comment, no create ($(tr "\n" , < "$T/calls.curl" 2>/dev/null))" \
  '[ "$(cat "$T/calls.curl")" = "GET https://os.acme.test/api/board/tickets/t-500"$'"'"'\n'"'"'"POST https://os.acme.test/api/board/tickets/t-500/comments" ]'
check "LB2 the comment carries the new id only" \
  '[[ "$(jq -r .body "$T/bodies/2.json")" == *"alerts:2"* ]] && [[ "$(jq -r .body "$T/bodies/2.json")" != *"alerts:1"* ]]'
check "LB2 the token rides stdin" '! grep -qF "$BTOKEN" "$T/calls.argv" && grep -qF "$BTOKEN" "$T/calls.cfg"'

fresh
printf '{"ticket":{"id":"t-500","key":"TK-500","status":"done"}}\n' > "$T/t-done.json"
seed_row '{"board":"acme-os","ticket_id":"t-500","item_ids":["alerts:1"],"project":"acme-os"}'
STUB_TICKET="$T/t-done.json" lb "$BC"
check "LB3 rc 0 ($RC: $OUT)" '[ "$RC" = 0 ]'
check "LB3 the re-create has its own key" '[ "$(grep -c "Idempotency-Key: lookback-$FP-t-500" "$T/calls.argv")" = 1 ]'
check "LB3 prior_ticket kept ($(row))" '[ "$(row | jq -c "[.detail.ticket_id,.detail.prior_ticket]")" = "[\"t-901\",\"t-500\"]" ]'

fresh
lb "$(cluster '["alerts:1"]' nob-os app)"
check "LB4 a project whose tracker is linear: rc 4 ($RC: $OUT)" '[ "$RC" = 4 ]'
check "LB4 zero board calls, no Linear create, no row" '[ ! -s "$T/calls.curl" ] && [ "$(l7923_count TrkCreate)" = 0 ] && [ ! -f "$T/ledger/$FP" ]'

# ── FU1-FU2 the 30-day follow-up ─────────────────────────────────────────────────
fresh
l7923_seed CRO-11 "$TITLE" "body $MARK"
seed_row "$(jq -nc --arg r "$REPO" '{repo:$r,issue:"CRO-11",issue_id:"CRO-11",item_ids:["i0"],filed_at:"2026-01-01T00:00:00Z",key_kind:"lane",key_value:"rebase",project:"cromford"}')"
RC=0
OUT=$( ( export HARNESS="$H" LOOKBACK_HARNESS_REPO="$REPO" TMPDIR="$T"
         . "$H/bin/lib/lookback-followup.sh" || exit 9
         lookback_followup_run "$RUN" ) 2>>"$T/fu.err") || RC=$?
check "FU1 rc 0 and stopped ($RC: $OUT)" '[ "$RC" = 0 ] && [[ "$OUT" == *"followed up $FP: stopped, fix unknown"* ]]'
check "FU1 one comment on CRO-11 through the contract" \
  '[ "$(l7923_count TrkComment)" = 1 ] && [[ "$(l7923_issue CRO-11 | jq -r ".comments[0].body")" == "stopped: no new occurrences"*"Fix: not checked."* ]]'
check "FU1 the row is stamped after the comment" '[ "$(row | jq -c "[.status,.detail.fix_merged]")" = "[\"followed_up_stopped\",\"unknown\"]" ]'

fresh
seed_row '{"repo":"acme/harness-gh","issue":41,"item_ids":["i0"],"filed_at":"2026-01-01T00:00:00Z","key_kind":"lane","key_value":"rebase"}'
RC=0
OUT=$( ( export HARNESS="$H" LOOKBACK_HARNESS_REPO="$REPO" TMPDIR="$T"
         . "$H/bin/lib/lookback-followup.sh" || exit 9
         lookback_issue_comment() { printf '%s %s\n' "$1" "$2" >> "$T/calls.lic"; cp "$3" "$T/calls.lic-text"; return 0; }
         lookback_followup_run "$RUN" ) 2>>"$T/fu.err") || RC=$?
check "FU2 rc 0 ($RC: $OUT)" '[ "$RC" = 0 ]'
check "FU2 lookback_issue_comment got the repo and the number ($(cat "$T/calls.lic" 2>/dev/null))" \
  '[ "$(cat "$T/calls.lic" 2>/dev/null)" = "acme/harness-gh 41" ] && grep -q "^stopped: no new occurrences" "$T/calls.lic-text"'

# ── AD1-AD2 the board adapter's token form ───────────────────────────────────────
ad() { # ad [TRK_BOARD_TOKEN_STDIN value]
  rm -f "$T/calls.argv" "$T/calls.cfg" "$T/calls.curl" "$T/ad.log"
  ( export PATH="$T/bpath:$PATH"
    . "$H/bin/lib/tracker.sh" || exit 9
    tracker_load board || exit 9
    TRK_BOARD_BASE=https://os.acme.test/api/board TRK_BOARD_TOKEN=ad-tok-fixture-11512 TRK_BOARD_TOKEN_VAR=ACME_INTERNAL_API_TOKEN TRK_LOG="$T/ad.log"
    [ -n "${1:-}" ] && TRK_BOARD_TOKEN_STDIN="$1"
    _trk_board_curl GET "$TRK_BOARD_BASE/boards" >/dev/null ) </dev/null
}
ad 1
check "AD1 the token is not on argv" '! grep -qF ad-tok-fixture-11512 "$T/calls.argv"'
check "AD1 the token is on stdin as a curl config header" '[ "$(cat "$T/calls.cfg" 2>/dev/null)" = "header = \"Authorization: Bearer ad-tok-fixture-11512\"" ]'
L1=$(cat "$T/ad.log" 2>/dev/null)
ad
# TEST-CHANGE BH-11972: the stdin form is the only form, with or without the old opt-in.
check "AD2 without the opt-in: the same call, the token on stdin only" 'grep -qF -- "-K - https://os.acme.test/api/board/boards" "$T/calls.argv" && ! grep -qF ad-tok-fixture-11512 "$T/calls.argv" && [ "$(cat "$T/calls.cfg" 2>/dev/null)" = "header = \"Authorization: Bearer ad-tok-fixture-11512\"" ]'
check "AD2 the log line is the same in both modes and names the variable ($L1)" \
  '[ -n "$L1" ] && [ "$L1" = "$(cat "$T/ad.log")" ] && [[ "$L1" == *"\$ACME_INTERNAL_API_TOKEN"* ]] && [[ "$L1" != *ad-tok-fixture-11512* ]]'

# ── X across every case ──────────────────────────────────────────────────────────
check "X the gh CLI was never called, and no request left the stubs" \
  '[ "$(l7923_gh_calls)" = 0 ] && [ ! -s "$LS_STATE/outside.log" ] && [ ! -s "$LS_STATE/authbad" ]'
leak=$(grep -rlF -e "$LKEY" -e "$BTOKEN" "$T" 2>/dev/null | grep -v -e '/env/[a-z-]*\.env$' -e '/calls\.cfg$' -e '/bpath/curl$')
check "X no Linear key or board token in any output, log or state file (found: $leak)" '[ -z "$leak" ]'

echo "lookback-filers-tracker.bh-11512: $PASS passed, $FAIL failed"
[ "$FAIL" = 0 ]
