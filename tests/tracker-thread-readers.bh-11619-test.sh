#!/bin/bash
# tests/tracker-thread-readers.bh-11619-test.sh — BH-11619 (slice C1 of
# BH-11453, slice C0): five thread readers move onto the tracker contract. The
# GitHub reads of bin/lib/triage-state.sh, prebuild-repro/thread.sh,
# prebuild-repro/stop.sh, plan-blocked.sh and trigger-actor.sh go through the
# GitHub adapter (bin/lib/tracker/github-issues.sh), the repro stop's GitHub
# POST through trk_gh_comment_raw, and each board prefix through
# tracker_board_prefix. Each request keeps its path and argument list, so the
# ETag cache key and the gh-rest ledger path do not change.
#
#   H1-H8  the four new adapter helpers: exact request, GH_REASON, guards, rc
#   S1-S3  _ts_fetch_refs: the issue GET per ref, CLOSED and MISSING, no adapter
#   P1-P4  pr_fetch_thread: the GitHub arm and its second page, in-app, no
#          board, no adapter, no seam
#   Q1-Q4  _prs_posted, pr_stop's GitHub POST, pr_stop in-app, no seam
#   B1-B4  _pb_answers_since and pb_notice's prefix
#   A1-A7  ta_gate, ta_gh_trigger, _ta_rearm_at, _ta_post and their absences
#   R1-R2  the ratchet awk finds nothing in the four moved libs and only the
#          _prs_turn line in stop.sh; the allowlist lost the four
#   R3     the class table lost the four rows; the stop.sh row is owned-by
#          #11619 with a short reason that names the in-app arm; one row per path
#   X1     no real gh, curl or gh-rest-shim call; no token value on a terminal
#
# Zero network: gh_rest and _gh_rest_field are shell doubles; gh, curl and
# gh-rest-shim are PATH doubles that record and fail. Each case has its own dir.
#
# Run: HARNESS_TEST_SANDBOX=1 bash tests/tracker-thread-readers.bh-11619-test.sh
set -uo pipefail
. "$(dirname "$0")/lib/scratch.sh" || exit 1
DIR=$(cd "$(dirname "$0")/.." && pwd)
ALLOW="$DIR/tests/fixtures/tracker-direct-allowlist.txt"
CLASSES="$DIR/tests/fixtures/tracker-direct-allowlist.classes.tsv"
command -v jq >/dev/null || { echo "jq missing — skipping"; exit 0; }

PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); }
bad() { FAIL=$((FAIL+1)); echo "FAIL: $1"; }
eq()  { if [ "$2" = "$3" ]; then ok; else bad "$1: got '$2', wanted '$3'"; fi; }
export HARNESS_TEST_SANDBOX=1
unset GH_TOKEN GH_REASON GH_ISSUES_REPO JOBS_URL HARNESS_SECRET TRK_DRY TRK_LOG TRK_SLUG 2>/dev/null
export HARNESS_SELF_APPS="cromford" PROJECT_2_EVENTS_RETRIES=0
TOK="tok-fixture-11619"
export GH_TOKEN="$TOK"
MOVED="bin/lib/plan-blocked.sh bin/lib/prebuild-repro/thread.sh bin/lib/triage-state.sh bin/lib/trigger-actor.sh"
LIBS="$MOVED bin/lib/prebuild-repro/stop.sh bin/lib/harness-self.sh bin/lib/tracker.sh bin/lib/tracker/github-issues.sh"

# ── the trees: H has every closure, M lacks the adapter, N lacks the seam ──
mkdir -p "$T/fakebin" "$T/tmp"
for b in gh curl gh-rest-shim; do
  printf '#!/bin/bash\nprintf "%%s %%s\\n" "%s" "$*" >> "%s/fake.calls"\nexit 1\n' "$b" "$T" > "$T/fakebin/$b"
  chmod +x "$T/fakebin/$b"
done
: > "$T/fake.calls"
export PATH="$T/fakebin:$PATH" TMPDIR="$T/tmp"

mktree() { # mktree <dir>
  local d="$1" l
  mkdir -p "$d/bin/lib" "$d/state" "$d/logs" "$d/flags" "$d/env"
  : > "$d/env/global.env"
  for l in $LIBS; do
    scratch_install_closure "$l" "$d" > /dev/null || bad "setup: the closure of $l did not install in $d"
  done
  # fleet-conf double: board_prefix from FC_PREFIX (empty = refusal, rc 1).
  cat > "$d/bin/fleet-conf.sh" <<'SH'
#!/bin/bash
case "$2" in
  board_prefix) [ -n "${FC_PREFIX-}" ] || exit 1; printf '%s\n' "$FC_PREFIX" ;;
  repo) echo o/r ;;
  prod) echo - ;;
  *) exit 1 ;;
esac
SH
  # jobs-client double: no ledger row yet (rc 2), every put succeeds.
  cat > "$d/bin/jobs-client.sh" <<'SH'
#!/bin/bash
printf 'jobs %s\n' "$*" >> "${CALLS:-/dev/null}"
case "$1" in ledger-get) exit 2 ;; *) exit 0 ;; esac
SH
  chmod +x "$d/bin/fleet-conf.sh" "$d/bin/jobs-client.sh"
}
H="$T/h"; mktree "$H"
M="$T/m"; mktree "$M"; rm -f "$M/bin/lib/tracker/github-issues.sh"
N="$T/n"; mktree "$N"; rm -f "$N/bin/lib/tracker.sh"
[ -r "$H/bin/lib/tracker/github-issues.sh" ] && [ -r "$H/bin/lib/tracker.sh" ] && ok || bad "setup: H lacks the seam or adapter"
[ ! -e "$M/bin/lib/tracker/github-issues.sh" ] && ok || bad "setup: M still has the adapter"
[ ! -e "$N/bin/lib/tracker.sh" ] && ok || bad "setup: N still has the seam"

# The doubles every case sources before the lib. gh_rest logs
# `<GH_REASON>|<TRK_SLUG>|<args>` and answers from $FX (key TAB rc TAB reason
# TAB body). The key is the argument list after the method for a GET and
# `POST <path>` for a POST; an unknown key is 44.
# The gh-rest double is also each tree's bin/lib/gh-rest.sh, so a lib that
# sources gh-rest.sh itself (the repro stop's send, the PR-list lib) gets the
# double, never the real client.
cat > "$T/ghrest-double.sh" <<'SH'
_fx_line() { awk -F'\t' -v p="$1" '$1 == p {print; exit}' "$FX" 2>/dev/null; }
gh_rest() {
  printf '%s|%s|%s\n' "${GH_REASON-<unset>}" "${TRK_SLUG-<unset>}" "$*" >> "$CALLS"
  local key line rc
  if [ "$1" = GET ]; then key="${*:2}"; else key="$1 $2"; fi
  line=$(_fx_line "$key")
  [ -n "$line" ] || { GH_REST_STATUS=404; GH_REST_REASON=""; return 44; }
  rc=$(cut -f2 <<<"$line")
  GH_REST_REASON=$(cut -f3 <<<"$line")
  if [ "$rc" = 0 ]; then GH_REST_STATUS=200; else GH_REST_STATUS=503; fi
  cut -f4- <<<"$line"
  return "$rc"
}
_gh_rest_field() {
  printf '%s|%s|_gh_rest_field %s\n' "${GH_REASON-<unset>}" "${TRK_SLUG-<unset>}" "$1" >> "$CALLS"
  local line rc
  line=$(_fx_line "$1")
  [ -n "$line" ] || return 44
  rc=$(cut -f2 <<<"$line"); [ "$rc" = 0 ] || return "$rc"
  cut -f4- <<<"$line" | jq -r "$2" 2>/dev/null || return 75
}
SH
# scratch-closure-allow: writes the gh-rest test double over each closure tree's gh-rest.sh, so no lib reaches the real client
for t in "$H" "$M" "$N"; do cp "$T/ghrest-double.sh" "$t/bin/lib/gh-rest.sh"; done
cat > "$T/stubs.sh" <<'SH'
. "$GHD"
gh_rest_comment() { echo "gh_rest_comment $*" >> "$CALLS"; return 1; }
setting_get() { return 2; }
lane_switch() { return 1; }
bd_closed_out() { return 1; }
bd_note() { :; }
prs_posted_probe() { . "$HARNESS/bin/lib/harness-self.sh"; _prs_posted "$@"; }
pr_ledger_key() { echo "proj/BH-9/k11619"; }
ts_probe() { # ts_probe <dir> <numbers-file> — _ts_fetch_refs in a caller scope
  local d="$1" refs="$1/refs.json" max=10 slug=o/r nf=0 fetched=0
  _ts_pr_record_ref() { return 1; }
  echo '{}' > "$refs"
  _ts_fetch_refs "$2"
  printf 'NF=%s FETCHED=%s REFS=%s\n' "$nf" "$fetched" "$(jq -c . "$refs")"
}
ta_trig() { local rc; _ta_deps; ta_gh_trigger "$@"; rc=$?; printf 'NOTE=%s\n' "${PROJECT_2_NOTE:-}"; return "$rc"; }
ta_rearm() { local rc; _ta_deps; _ta_rearm_at "$@"; rc=$?; printf 'NOTE=%s\n' "${PROJECT_2_REARM_NOTE:-}"; return "$rc"; }
ta_gate_probe() { local rc; ta_gate "$@"; rc=$?; printf 'LINE=%s\n' "${PROJECT_2_LINE:-}"; return "$rc"; }
ta_post_probe() { _ta_deps; _ta_post gh "$@"; }
SH

# A fresh case dir $C with its own call log and fixture file.
newcase() { C="$T/case-$1"; scratch_rm "$C"; mkdir -p "$C"; : > "$C/calls"; : > "$C/fx"; }
fx() { printf '%s\t%s\t%s\t%s\n' "$1" "$2" "${4:-}" "$3" >> "$C/fx"; }   # fx <key> <rc> <body> [reason]
calls() { grep -v '^jobs ' "$C/calls" | cut -d'|' -f3-; }
slugs() { grep -v '^jobs ' "$C/calls" | cut -d'|' -f2 | paste -sd, -; }
# run <tree> <lib-rel> <cmd...> — the stubs, then the lib from <tree>, then the
# command; stdout in $C/out, stderr in $C/err; prints the rc.
run() {
  local tree="$1" lib="$2"; shift 2
  HARNESS="$tree" CALLS="$C/calls" FX="$C/fx" STUBS="$T/stubs.sh" GHD="$T/ghrest-double.sh" \
    bash -c '. "$STUBS" || exit 98; . "$1" || exit 99; shift; "$@"' _ "$tree/$lib" "$@" > "$C/out" 2> "$C/err"
  echo "$?"
}
adapter() { run "$H" bin/lib/tracker/github-issues.sh "$@"; }

# ── H: the four adapter helpers ────────────────────────────────────────────
newcase H1
fx "repos/o/r/issues/12/comments -F per_page=100" 0 '[{"id":1}]'
rc=$(TRK_SLUG=o/r GH_REASON=backstop adapter trk_gh_comments_form 12)
eq "H1 rc" "$rc" 0
eq "H1 request" "$(calls)" "GET repos/o/r/issues/12/comments -F per_page=100"
eq "H1 reason" "$(cut -d'|' -f1 "$C/calls")" backstop
eq "H1 body" "$(cat "$C/out")" '[{"id":1}]'

newcase H2
rc=$(TRK_SLUG=o/r adapter trk_gh_comments_form 12 3)
eq "H2 rc 44 passes" "$rc" 44
eq "H2 request" "$(calls)" "GET repos/o/r/issues/12/comments -F per_page=100 -F page=3"

newcase H3
fx "repos/o/r/issues/12/events?per_page=100&page=2" 0 '[]'
rc=$(TRK_SLUG=o/r GH_REASON=first-seen adapter trk_gh_events_page 12 2)
eq "H3 rc" "$rc" 0
eq "H3 request" "$(calls)" "GET repos/o/r/issues/12/events?per_page=100&page=2"
eq "H3 reason" "$(cut -d'|' -f1 "$C/calls")" first-seen

newcase H4
rc=$(TRK_SLUG=o/r adapter trk_gh_comments_page_since 12 2026-12-01T00:00:00Z 2)
eq "H4 rc" "$rc" 44
eq "H4 request" "$(calls)" "GET repos/o/r/issues/12/comments?per_page=100&since=2026-12-01T00:00:00Z&page=2"
: > "$C/calls"
TRK_SLUG=o/r adapter trk_gh_comments_page_since 12 2026-12-01T00:00:00.123Z 1 > /dev/null
eq "H4 a fraction is kept" "$(calls)" "GET repos/o/r/issues/12/comments?per_page=100&since=2026-12-01T00:00:00.123Z&page=1"

newcase H5
fx "repos/o/r/issues/12/comments?since=2026-12-01T00:00:00Z&per_page=100" 0 '[1,2,3]'
rc=$(TRK_SLUG=o/r GH_REASON=backstop adapter trk_gh_comments_since_field 12 2026-12-01T00:00:00Z 'length')
eq "H5 rc" "$rc" 0
eq "H5 request" "$(calls)" "_gh_rest_field repos/o/r/issues/12/comments?since=2026-12-01T00:00:00Z&per_page=100"
eq "H5 value" "$(cat "$C/out")" 3
eq "H5 reason" "$(cut -d'|' -f1 "$C/calls")" backstop

newcase H6
h6() { # h6 <label> <slug> <helper> <args...> — rc 1 and no call
  local label="$1" slug="$2" rc; shift 2
  : > "$C/calls"
  rc=$(TRK_SLUG="$slug" adapter "$@")
  [ "$rc" = 1 ] && [ ! -s "$C/calls" ] && ok || bad "H6 $label: rc $rc, calls '$(calls)', wanted rc 1 and no call"
}
h6 "form slug o" o trk_gh_comments_form 12
h6 "form slug o/r/x" o/r/x trk_gh_comments_form 12
h6 "form number 12a" o/r trk_gh_comments_form 12a
h6 "form page 0" o/r trk_gh_comments_form 12 0
h6 "form page 10000" o/r trk_gh_comments_form 12 10000
h6 "form page x" o/r trk_gh_comments_form 12 'x&a=1'
h6 "events slug o" o trk_gh_events_page 12 1
h6 "events number 12a" o/r trk_gh_events_page 12a 1
h6 "events page 0" o/r trk_gh_events_page 12 0
h6 "events page empty" o/r trk_gh_events_page 12 ''
h6 "page_since since empty" o/r trk_gh_comments_page_since 12 '' 1
h6 "page_since since with a space" o/r trk_gh_comments_page_since 12 '2026-12-01 00:00' 1
h6 "page_since since injected" o/r trk_gh_comments_page_since 12 'x&page=9' 1
h6 "page_since page 10000" o/r trk_gh_comments_page_since 12 2026-12-01T00:00:00Z 10000
h6 "page_since number 12a" o/r trk_gh_comments_page_since 12a 2026-12-01T00:00:00Z 1
h6 "field empty jq" o/r trk_gh_comments_since_field 12 2026-12-01T00:00:00Z ''
h6 "field since injected" o/r trk_gh_comments_since_field 12 'x&page=9' 'length'
h6 "field slug o" o trk_gh_comments_since_field 12 2026-12-01T00:00:00Z 'length'

newcase H7
: > "$C/calls"
rc=$(HARNESS="$H" CALLS="$C/calls" FX="$C/fx" STUBS="$T/stubs.sh" GHD="$T/ghrest-double.sh" TRK_SLUG=o/r \
  bash -c '. "$STUBS"; unset -f _gh_rest_field; . "$1"; trk_gh_comments_since_field 12 2026-12-01T00:00:00Z length' _ "$H/bin/lib/tracker/github-issues.sh" > /dev/null 2>&1; echo $?)
eq "H7 no _gh_rest_field is rc 1" "$rc" 1
eq "H7 no _gh_rest_field sends nothing" "$(calls)" ""

newcase H8
fx "repos/o/r/issues/12/comments -F per_page=100" 75 '' network
fx "repos/o/r/issues/12/events?per_page=100&page=1" 75 '' network
fx "repos/o/r/issues/12/comments?per_page=100&since=2026-12-01T00:00:00Z&page=1" 75 '' network
eq "H8 form rc 75 passes" "$(TRK_SLUG=o/r adapter trk_gh_comments_form 12)" 75
eq "H8 events rc 75 passes" "$(TRK_SLUG=o/r adapter trk_gh_events_page 12 1)" 75
eq "H8 page_since rc 75 passes" "$(TRK_SLUG=o/r adapter trk_gh_comments_page_since 12 2026-12-01T00:00:00Z 1)" 75
eq "H8 unset reason is sent empty" "$(cut -d'|' -f1 "$C/calls" | paste -sd, -)" ",,"

# ── S: _ts_fetch_refs (bin/lib/triage-state.sh) ────────────────────────────
newcase S1
printf '5\n6\n' > "$C/nums"
fx "repos/o/r/issues/5" 0 '{"number":5,"state":"closed"}'
rc=$(run "$H" bin/lib/triage-state.sh ts_probe "$C" "$C/nums")
eq "S1 rc" "$rc" 0
eq "S1 requests" "$(calls | paste -sd' ' -)" "GET repos/o/r/issues/5 GET repos/o/r/issues/6"
eq "S1 through the adapter" "$(slugs)" "o/r,o/r"
eq "S1 refs" "$(cat "$C/out")" 'NF=2 FETCHED=1 REFS={"5":"CLOSED","6":"MISSING"}'

newcase S2
printf '7\n' > "$C/nums"
fx "repos/o/r/issues/7" 75 '' network
run "$H" bin/lib/triage-state.sh ts_probe "$C" "$C/nums" > /dev/null
eq "S2 rc 75 records nothing" "$(cat "$C/out")" 'NF=1 FETCHED=0 REFS={}'

newcase S3
printf '5\n' > "$C/nums"
fx "repos/o/r/issues/5" 0 '{"number":5,"state":"closed"}'
run "$M" bin/lib/triage-state.sh ts_probe "$C" "$C/nums" > /dev/null
eq "S3 no adapter: nothing fetched or recorded" "$(cat "$C/out")" 'NF=0 FETCHED=0 REFS={}'
eq "S3 no adapter: no call" "$(calls)" ""

# ── P: pr_fetch_thread (bin/lib/prebuild-repro/thread.sh) ──────────────────
newcase P1
fx "repos/o/r/issues/12" 0 '{"number":12,"comments":150,"body":"b","author_association":"OWNER"}'
fx "repos/o/r/issues/12/comments -F per_page=100" 0 '[{"id":1,"body":"one","created_at":"2026-01-01T00:00:00Z","user":{"login":"alice","type":"User"}}]'
fx "repos/o/r/issues/12/comments -F per_page=100 -F page=2" 0 '[{"id":2,"body":"two","created_at":"2026-01-02T00:00:00Z","user":{"login":"bob","type":"User"}}]'
rc=$(FC_PREFIX=- run "$H" bin/lib/prebuild-repro/thread.sh pr_fetch_thread proj 12 BH-12)
eq "P1 rc" "$rc" 0
eq "P1 requests" "$(calls | paste -sd',' -)" "GET repos/o/r/issues/12,GET repos/o/r/issues/12/comments -F per_page=100,GET repos/o/r/issues/12/comments -F per_page=100 -F page=2"
eq "P1 through the adapter" "$(slugs)" "o/r,o/r,o/r"
eq "P1 thread" "$(jq -c '[.source, .truncated, (.comments | map(.id))]' "$C/out")" '["gh",true,["1","2"]]'

newcase P2
for pf in /api/board ' - ' '--'; do
  : > "$C/calls"
  rc=$(FC_PREFIX="$pf" run "$H" bin/lib/prebuild-repro/thread.sh pr_fetch_thread proj 12 BH-12)
  [ "$rc" = 3 ] && [ -z "$(calls)" ] && ok || bad "P2 prefix '$pf': rc $rc calls '$(calls)', wanted the in-app arm (rc 3, no prod) and no call"
done

newcase P3
rc=$(FC_PREFIX='' run "$H" bin/lib/prebuild-repro/thread.sh pr_fetch_thread proj 12 BH-12)
eq "P3 no board rc" "$rc" 3
eq "P3 no board calls" "$(calls)" ""

newcase P4
fx "repos/o/r/issues/12" 0 '{"number":12,"comments":1,"body":"b"}'
fx "repos/o/r/issues/12/comments -F per_page=100" 0 '[]'
eq "P4 no adapter rc" "$(FC_PREFIX=- run "$M" bin/lib/prebuild-repro/thread.sh pr_fetch_thread proj 12 BH-12)" 1
eq "P4 no seam rc" "$(FC_PREFIX=- run "$N" bin/lib/prebuild-repro/thread.sh pr_fetch_thread proj 12 BH-12)" 3
eq "P4 no adapter or seam calls" "$(calls)" ""

# ── Q: the repro stop (bin/lib/prebuild-repro/stop.sh) ─────────────────────
MARK='<!-- harness:repro-stop k11619 -->'
newcase Q1
fx "repos/o/r/issues/9/comments -F per_page=100 -F page=1" 0 '[{"id":1,"body":"hello"}]'
rc=$(run "$H" bin/lib/prebuild-repro/stop.sh _prs_posted proj 9 BH-9 "$MARK" -)
eq "Q1 not there rc" "$rc" 1
eq "Q1 one short page" "$(calls)" "GET repos/o/r/issues/9/comments -F per_page=100 -F page=1"
eq "Q1 through the adapter" "$(slugs)" "o/r"
newcase Q1b
fx "repos/o/r/issues/9/comments -F per_page=100 -F page=1" 0 "$(jq -nc --arg m "$MARK" '[{id:1, body:("x " + $m), user:{login:"cromford[bot]", type:"Bot"}}]')"
eq "Q1 ours there rc" "$(run "$H" bin/lib/prebuild-repro/stop.sh prs_posted_probe proj 9 BH-9 "$MARK" -)" 0
eq "Q1 no adapter: not there, no call" "$(: > "$C/calls"; run "$M" bin/lib/prebuild-repro/stop.sh _prs_posted proj 9 BH-9 "$MARK" -)|$(calls)" "1|"

newcase Q2
mkdir -p "$C/build"
fx "POST repos/o/r/issues/9/comments" 0 '{"id":77,"html_url":"https://github.com/o/r/issues/9#c77"}'
rc=$(FC_PREFIX=- run "$H" bin/lib/prebuild-repro/stop.sh pr_stop proj 9 BH-9 "$C/build" '{}' NOT_REPRODUCED)
eq "Q2 delivered rc" "$rc" 10
eq "Q2 POST shape" "$(calls | sed -E 's/body=@[^ ]+/body=@<file>/')" "POST repos/o/r/issues/9/comments -F body=@<file>"
eq "Q2 through the adapter" "$(slugs)" "o/r"
eq "Q2 ledger done" "$(grep -c '^jobs ledger-put repro_gate proj/BH-9/k11619 not_reproduced$' "$C/calls")" 1
newcase Q2b
mkdir -p "$C/build"
fx "POST repos/o/r/issues/9/comments" 0 '{"message":"no id"}'
eq "Q2 an answer with no id is rc 11" "$(FC_PREFIX=- run "$H" bin/lib/prebuild-repro/stop.sh pr_stop proj 9 BH-9 "$C/build" '{}' NOT_REPRODUCED)" 11
eq "Q2 no done put" "$(grep -c 'not_reproduced$' "$C/calls")" 0

newcase Q3
mkdir -p "$C/build"
rc=$(FC_PREFIX=/api/board run "$H" bin/lib/prebuild-repro/stop.sh pr_stop proj 9 BH-9 "$C/build" '{}' NOT_REPRODUCED)
eq "Q3 in-app with no prod is rc 11" "$rc" 11
eq "Q3 in-app sends no gh_rest call" "$(calls)" ""

newcase Q4
fx "POST repos/o/r/issues/9/comments" 0 '{"id":77}'
eq "Q4 no seam: _prs_send_gh rc" "$(run "$N" bin/lib/prebuild-repro/stop.sh _prs_send_gh proj 9 BH-9 body)" 1
eq "Q4 no adapter: _prs_send_gh rc" "$(run "$M" bin/lib/prebuild-repro/stop.sh _prs_send_gh proj 9 BH-9 body)" 1
eq "Q4 no seam or adapter: no call" "$(calls)" ""
eq "Q4 the seam tree sends it" "$(run "$H" bin/lib/prebuild-repro/stop.sh _prs_send_gh proj 9 BH-9 body)" 0

# ── B: plan-blocked (bin/lib/plan-blocked.sh) ──────────────────────────────
EP=$(date -u -d 2026-12-01T00:00:00Z +%s)
newcase B1
fx "repos/o/r/issues/7/comments?since=2026-12-01T00:00:00Z&per_page=100" 0 \
  '[{"user":{"login":"alice","type":"User"},"created_at":"2026-12-02T00:00:00Z"},{"user":{"login":"x[bot]","type":"Bot"},"created_at":"2026-12-02T00:00:00Z"},{"user":{"login":"bob","type":"User"},"created_at":"2026-11-02T00:00:00Z","updated_at":"2026-11-02T00:00:00Z"}]'
rc=$(run "$H" bin/lib/plan-blocked.sh _pb_answers_since o/r 7 "$EP")
eq "B1 rc" "$rc" 0
eq "B1 request" "$(calls)" "_gh_rest_field repos/o/r/issues/7/comments?since=2026-12-01T00:00:00Z&per_page=100"
eq "B1 through the adapter" "$(slugs)" "o/r"
eq "B1 human count" "$(cat "$C/out")" 1

newcase B2
fx "repos/o/r/issues/7/comments?since=2026-12-01T00:00:00Z&per_page=100" 75 '' network
rc=$(run "$H" bin/lib/plan-blocked.sh _pb_answers_since o/r 7 "$EP")
[ "$rc" != 0 ] && ok || bad "B2 an unreadable thread must be non-zero"
eq "B2 no adapter: non-zero, no call" "$(: > "$C/calls"; r=$(run "$M" bin/lib/plan-blocked.sh _pb_answers_since o/r 7 "$EP"); [ "$r" != 0 ] && echo nz)|$(calls)" "nz|"

newcase B3
mkdir -p "$C/b"; echo "PLAN_BLOCKED the plan needs an answer" > "$C/b/RESULT"
for pf in /api/board ''; do
  : > "$C/calls"
  rc=$(FC_PREFIX="$pf" run "$H" bin/lib/plan-blocked.sh pb_notice "$H" proj 7 BH-7 "$C/b")
  [ "$rc" = 4 ] && [ -z "$(calls)" ] && ok || bad "B3 prefix '$pf': rc $rc calls '$(calls)', wanted rc 4 and no call"
done

newcase B4
mkdir -p "$C/b"; echo "PLAN_BLOCKED the plan needs an answer" > "$C/b/RESULT"
rc=$(FC_PREFIX=- run "$N" bin/lib/plan-blocked.sh pb_notice "$N" proj 7 BH-7 "$C/b")
eq "B4 no seam rc" "$rc" 4
eq "B4 no seam calls" "$(calls)" ""

# ── A: trigger-actor (bin/lib/trigger-actor.sh) ────────────────────────────
ev_page() { # ev_page <n> — n events, the last a labeled ai-build by alice
  jq -nc --argjson n "$1" '[range($n - 1) | {id: (100 + .), event: "commented", created_at: "2026-01-01T00:00:00Z"}]
    + [{id: 999, event: "labeled", label: {name: "ai-build"}, actor: {login: "alice", type: "User"}, created_at: "2026-02-01T00:00:00Z"}]'
}
newcase A1
mkdir -p "$C/b"
fx "repos/o/r/issues/12/events?per_page=100&page=1" 0 "$(ev_page 100)"
fx "repos/o/r/issues/12/events?per_page=100&page=2" 0 "$(ev_page 3)"
rc=$(FC_PREFIX=- run "$H" bin/lib/trigger-actor.sh ta_gate_probe proj BH-12 12 "$C/b")
eq "A1 rc" "$rc" 0
eq "A1 requests" "$(calls | paste -sd' ' -)" "GET repos/o/r/issues/12/events?per_page=100&page=1 GET repos/o/r/issues/12/events?per_page=100&page=2"
eq "A1 through the adapter" "$(slugs)" "o/r,o/r"
eq "A1 line" "$(cat "$C/out")" "LINE=allow human-default actor=alice event=999"

newcase A2
rc=$(run "$H" bin/lib/trigger-actor.sh ta_trig o/r 12a "$C/o")
eq "A2 bad number rc" "$rc" 3
eq "A2 note" "$(cat "$C/out")" "NOTE=the GitHub adapter refused o/r#12a"
eq "A2 no call" "$(calls)" ""

newcase A3
fx "repos/o/r/issues/12/events?per_page=100&page=1" 75 '' bad-args
rc=$(run "$H" bin/lib/trigger-actor.sh ta_trig o/r 12 "$C/o")
eq "A3 bad-args rc" "$rc" 3
eq "A3 note" "$(cat "$C/out")" "NOTE=the GitHub adapter refused o/r#12"
newcase A3b
fx "repos/o/r/issues/12/events?per_page=100&page=1" 75 '' network
eq "A3 network is unverifiable" "$(run "$H" bin/lib/trigger-actor.sh ta_trig o/r 12 "$C/o")" 2

newcase A4
fx "repos/o/r/issues/12/comments?per_page=100&since=2026-02-01T00:00:00Z&page=1" 0 \
  '[{"id":5,"user":{"login":"alice","type":"User"},"created_at":"2026-02-02T00:00:00Z","body":"RETRY"}]'
rc=$(run "$H" bin/lib/trigger-actor.sh ta_rearm o/r 12 2026-02-01T00:00:00Z "$C/o")
eq "A4 rc" "$rc" 0
eq "A4 request" "$(calls)" "GET repos/o/r/issues/12/comments?per_page=100&since=2026-02-01T00:00:00Z&page=1"
eq "A4 through the adapter" "$(slugs)" "o/r"
eq "A4 re-arm row" "$(cat "$C/o")" "$(printf '5\talice\tUser\t')"

newcase A5
mkdir -p "$C/b"
rc=$(FC_PREFIX='' run "$H" bin/lib/trigger-actor.sh ta_gate_probe p BH-12 12 "$C/b")
eq "A5 no board rc" "$rc" 0
eq "A5 no board line" "$(cat "$C/out")" "LINE=allow no-board (no board prefix for p)"
eq "A5 no board calls" "$(calls)" ""

newcase A6
mkdir -p "$C/b"
fx "repos/o/r/issues/12/events?per_page=100&page=1" 0 "$(ev_page 3)"
rc=$(FC_PREFIX=- run "$M" bin/lib/trigger-actor.sh ta_gate_probe proj BH-12 12 "$C/b")
eq "A6 no adapter rc" "$rc" 2
eq "A6 no adapter line" "$(cat "$C/out")" "LINE=events read: tracker adapter missing"
eq "A6 no adapter: rearm rc" "$(run "$M" bin/lib/trigger-actor.sh ta_rearm o/r 12 2026-02-01T00:00:00Z "$C/o")" 2
eq "A6 no adapter: rearm note" "$(cat "$C/out")" "NOTE=tracker adapter missing"
eq "A6 no adapter calls" "$(calls)" ""

newcase A7
mkdir -p "$C/b"
fx "repos/o/r/issues/12/events?per_page=100&page=1" 0 "$(ev_page 3)"
rc=$(FC_PREFIX=- run "$N" bin/lib/trigger-actor.sh ta_gate_probe proj BH-12 12 "$C/b")
eq "A7 no seam rc (never allow)" "$rc" 2
eq "A7 no seam line" "$(cat "$C/out")" "LINE=tracker seam missing, the board kind cannot be read"
eq "A7 no seam calls" "$(calls)" ""

newcase A8
fx "repos/o/r/issues/12" 0 '{"number":12,"body":"x <!-- harness-nightly-red -->"}'
mkdir -p "$C/b"
run "$H" bin/lib/trigger-actor.sh ta_post_probe o/r 12 'github-actions[bot]' "$C/b" > /dev/null
eq "A8 nightly body read" "$(calls | head -1)" "GET repos/o/r/issues/12"
eq "A8 through the adapter" "$(slugs | cut -d, -f1)" "o/r"
grep -q 'nightly red lane' "$C/b/trigger-actor-comment.md" 2>/dev/null && ok || bad "A8 the nightly sentence was not added"

# ── R: the ratchet ─────────────────────────────────────────────────────────
tdc_awk() {
  awk '
      /^[[:space:]]*#/ { next }
      /(^|[^A-Za-z0-9_])board_prefix([^A-Za-z0-9_]|$)/ ||
      (/gh_rest|gh api|gh-rest-shim/ && /\/issues/) ||
      /(^|[^A-Za-z0-9_-])gh issue([^A-Za-z0-9_]|$)/ ||
      (/curl/ && (/\/tickets/ || /\/boards/)) { print }
    ' "$1"
}
for f in $MOVED; do
  eq "R1 direct calls left in $f" "$(tdc_awk "$DIR/$f")" ""
  eq "R2 $f off the allowlist" "$(grep -cxF "$f" "$ALLOW")" 0
done
st=$(tdc_awk "$DIR/bin/lib/prebuild-repro/stop.sh")
eq "R1 stop.sh keeps one direct line" "$(printf '%s\n' "$st" | grep -c .)" 1
grep -q '/turn"' <<<"$st" && ok || bad "R1 stop.sh's one line must be the _prs_turn POST: $st"
eq "R2 stop.sh stays listed" "$(grep -cxF bin/lib/prebuild-repro/stop.sh "$ALLOW")" 1
above=$(grep -xF -B1 bin/lib/prebuild-repro/stop.sh "$ALLOW" | head -1)
case "$above" in '# in-app board arm (ticket GET, comment POST, /turn POST) remains'*) ok ;; *) bad "R2 the class comment is not directly above stop.sh: '$above'" ;; esac
# R2, the rest of the list: this ticket's own diff only deletes the four and
# adds the one comment line. Scoped to the PR (D57).
base=$(git -C "$DIR" merge-base HEAD origin/main 2>/dev/null) || base=""
# pr-scoped: ok skipped when the range holds no BH-11619 commit
own=$( [ -n "$base" ] && git -C "$DIR" log --format=%h --grep='BH-11619' "$base..HEAD" 2>/dev/null)
if [ -z "$own" ]; then
  echo "R2: no BH-11619 commit after the merge base, allowlist diff check skipped"
else
  # pr-scoped: ok runs only while the range holds this ticket's commits
  d=$(git -C "$DIR" diff "$base" HEAD -- tests/fixtures/tracker-direct-allowlist.txt | grep -E '^[-+][^-+]')
  eq "R2 the allowlist diff adds only the class comment" "$(grep -c '^+' <<<"$d")" 1
  eq "R2 the allowlist diff deletes only the four" "$(grep '^-' <<<"$d" | sed 's/^-//' | LC_ALL=C sort | paste -sd' ' -)" \
    "$(printf '%s\n' $MOVED | LC_ALL=C sort | paste -sd' ' -)"
fi

# ── R3: the class table (BH-11621: one row per allowlist path) ─────────────
for f in $MOVED; do
  eq "R3 $f has no class row" "$(awk -F'\t' -v p="$f" '$1==p' "$CLASSES" | grep -c .)" 0
done
srow=$(awk -F'\t' '$1=="bin/lib/prebuild-repro/stop.sh"' "$CLASSES")
eq "R3 stop.sh has one class row" "$(printf '%s\n' "$srow" | grep -c .)" 1
eq "R3 stop.sh class" "$(printf '%s\n' "$srow" | cut -f2)" "owned-by #11619"
sreason=$(printf '%s\n' "$srow" | cut -f3)
[ "${#sreason}" -le 120 ] && ok || bad "R3 the stop.sh reason is ${#sreason} characters (max 120)"
case "$sreason" in *in-app*) ok ;; *) bad "R3 the stop.sh reason does not name the in-app arm: '$sreason'" ;; esac
npaths=$(grep -cvE '^[[:space:]]*(#|$)' "$ALLOW")
nrows=$(grep -cvE '^[[:space:]]*(#|$)' "$CLASSES")
eq "R3 allowlist paths equal class rows" "$nrows" "$npaths"

# ── X1: no real vendor call, no token on a terminal ────────────────────────
eq "X1 gh, curl and gh-rest-shim doubles saw no call" "$(cat "$T/fake.calls")" ""
leak=$(grep -rl -- "$TOK" "$T"/case-*/out "$T"/case-*/err 2>/dev/null)
eq "X1 no token value on stdout or stderr" "$leak" ""

echo "tracker-thread-readers.bh-11619: $PASS passed, $FAIL failed"
[ "$FAIL" = 0 ]
