#!/bin/bash
# tests/tracker-github-readers.bh-11526-test.sh — BH-11526 (slice C2 of
# BH-11451, slice C0): three gh_rest readers move onto the tracker contract.
# The reads of bin/lib/stuck-work/facts-ticket.sh, bin/lib/utilization/
# section-tickets.sh and bin/lib/dequeue-watch/gather.sh go through the
# GitHub adapter (bin/lib/tracker/github-issues.sh), the board adapter and
# tracker_board_prefix, with the same request paths as before.
#
#   A1-A6  the four new adapter helpers: their paths, their argument guards
#          (no call, rc 1), their rc pass-through and the caller's GH_REASON
#   F1-F4  swf_ticket_facts: the call order, the incremental thread read, the
#          FACTS line of the base lib, and the closure holds the adapter
#   U1-U5  util_section_tickets: the in-app board reads through the board
#          adapter, a bad board id, the GitHub lane's thread read, a failed
#          board_prefix read, and no tracker.sh beside the lib
#   D1-D4  dqw_gh_label_list / dqw_gh_comment on the adapter; nothing at source
#   R1-R2  the three files are off the allowlist and the ratchet scan finds none
#
# Zero network: gh_rest is a shell double, curl is a PATH double, and no case
# calls a real `gh`. Each case runs in its own subshell with its own call log.
#
# Run: HARNESS_TEST_SANDBOX=1 bash tests/tracker-github-readers.bh-11526-test.sh
set -uo pipefail
. "$(dirname "$0")/lib/scratch.sh" || exit 1
DIR=$(cd "$(dirname "$0")/.." && pwd)
ADAPTER="$DIR/bin/lib/tracker/github-issues.sh"
FACTS="$DIR/bin/lib/stuck-work/facts-ticket.sh"
SECTION="$DIR/bin/lib/utilization/section-tickets.sh"
GATHER="$DIR/bin/lib/dequeue-watch/gather.sh"
ALLOW="$DIR/tests/fixtures/tracker-direct-allowlist.txt"
command -v jq >/dev/null || { echo "jq missing — skipping"; exit 0; }

PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); }
bad() { FAIL=$((FAIL+1)); echo "FAIL: $1"; }
eq()  { if [ "$2" = "$3" ]; then ok; else bad "$1: got '$2', wanted '$3'"; fi; }
export HARNESS_TEST_SANDBOX=1

# A fresh case dir: $C, with its own call log $C/gh.calls.
newcase() { C="$T/case-$1"; scratch_rm "$C"; mkdir -p "$C"; : > "$C/gh.calls"; }

# ── A: the adapter helpers ─────────────────────────────────────────────────
# a_run <rc> <cmd...> — the adapter in a subshell with a gh_rest double that
# logs `<reason>|<method> <path>` and answers <rc>. Prints the helper's rc.
a_run() {
  local want_rc="$1"; shift
  (
    gh_rest() { printf '%s|%s %s\n' "${GH_REASON-<unset>}" "${1:-}" "${2:-}" >> "$C/gh.calls"; echo '[]'; return "$FAKE_RC"; }
    FAKE_RC="$want_rc"
    . "$ADAPTER" || exit 99
    "$@" > /dev/null
    echo "$?"
  )
}

newcase A1
rc=$(TRK_SLUG=o/r a_run 0 trk_gh_issue_page_oldest 2)
eq "A1 rc" "$rc" 0
eq "A1 path" "$(cut -d'|' -f2 "$C/gh.calls")" "GET repos/o/r/issues?labels=ai-build&state=open&sort=created&direction=asc&per_page=100&page=2"

newcase A2
rc=$(TRK_SLUG=o/r a_run 0 trk_gh_comments_since_page 7 2026-12-01T00:00:00Z 1)
eq "A2 rc" "$rc" 0
eq "A2 path" "$(cut -d'|' -f2 "$C/gh.calls")" "GET repos/o/r/issues/7/comments?since=2026-12-01T00:00:00Z&per_page=100&page=1"

newcase A3
rc=$(TRK_SLUG=o/r a_run 0 trk_gh_label_open_page merge-queue)
eq "A3 label rc" "$rc" 0
rc=$(TRK_SLUG=o/r a_run 0 trk_gh_issue_comment_get 5882237379)
eq "A3 comment rc" "$rc" 0
eq "A3 paths" "$(cut -d'|' -f2 "$C/gh.calls" | paste -sd' ' -)" \
  "GET repos/o/r/issues?labels=merge-queue&state=open&per_page=100 GET repos/o/r/issues/comments/5882237379"

newcase A4
# Each refused input: rc 1 and no call.
a4() { # a4 <label> <slug> <cmd...>
  local label="$1" slug="$2" rc; shift 2
  : > "$C/gh.calls"
  rc=$(TRK_SLUG="$slug" a_run 0 "$@")
  [ "$rc" = 1 ] && [ ! -s "$C/gh.calls" ] && ok || bad "A4 $label: rc $rc, calls '$(cat "$C/gh.calls")', wanted rc 1 and no call"
}
for s in o 'o/r x' 'o/r/x'; do
  a4 "slug '$s' page" "$s" trk_gh_issue_page_oldest 1
  a4 "slug '$s' since" "$s" trk_gh_comments_since_page 7 2026-12-01T00:00:00Z 1
  a4 "slug '$s' label" "$s" trk_gh_label_open_page merge-queue
  a4 "slug '$s' comment" "$s" trk_gh_issue_comment_get 42
done
for p in 0 x 10000 -1 1e3 ''; do
  a4 "page '$p'" o/r trk_gh_issue_page_oldest "$p"
  a4 "since page '$p'" o/r trk_gh_comments_since_page 7 2026-12-01T00:00:00Z "$p"
done
for s in 2026-12-01 2026-12-01T00:00:00+02:00 2026-12-01T00:00:00.5Z ''; do
  a4 "since '$s'" o/r trk_gh_comments_since_page 7 "$s" 1
done
a4 "since issue number 'x'" o/r trk_gh_comments_since_page x 2026-12-01T00:00:00Z 1
for l in 'a&state=all' 'a b' 'a/b' '%26' 'a?b' ''; do
  a4 "label '$l'" o/r trk_gh_label_open_page "$l"
done
a4 "label of 101 chars" o/r trk_gh_label_open_page "$(printf 'a%.0s' $(seq 1 101))"
for i in 12a -1 ''; do
  a4 "comment id '$i'" o/r trk_gh_issue_comment_get "$i"
done
# The edges that pass (one call each).
for p in 1 9999; do
  : > "$C/gh.calls"; rc=$(TRK_SLUG=o/r a_run 0 trk_gh_issue_page_oldest "$p")
  [ "$rc" = 0 ] && [ "$(wc -l < "$C/gh.calls")" = 1 ] && ok || bad "A4 page $p must pass: rc $rc"
done
for l in ai-build dequeued merge-queue 'kind:bug' v1.2_x; do
  : > "$C/gh.calls"; rc=$(TRK_SLUG=o/r a_run 0 trk_gh_label_open_page "$l")
  [ "$rc" = 0 ] && [ "$(wc -l < "$C/gh.calls")" = 1 ] && ok || bad "A4 label $l must pass: rc $rc"
done

newcase A5
for want in 75 44; do
  for cmd in "trk_gh_issue_page_oldest 1" "trk_gh_comments_since_page 7 2026-12-01T00:00:00Z 1" \
             "trk_gh_label_open_page dequeued" "trk_gh_issue_comment_get 42"; do
    # shellcheck disable=SC2086 # the word split is the argument list
    rc=$(TRK_SLUG=o/r a_run "$want" $cmd)
    eq "A5 $cmd under a double that answers $want" "$rc" "$want"
  done
done

newcase A6
( unset GH_REASON; TRK_SLUG=o/r a_run 0 trk_gh_label_open_page dequeued > /dev/null )
( GH_REASON=backstop TRK_SLUG=o/r a_run 0 trk_gh_issue_comment_get 42 > /dev/null )
( unset GH_REASON; TRK_SLUG=o/r a_run 0 trk_gh_issue_page_oldest 1 > /dev/null )
( GH_REASON=backstop TRK_SLUG=o/r a_run 0 trk_gh_comments_since_page 7 2026-12-01T00:00:00Z 1 > /dev/null )
eq "A6 the reasons the double saw" "$(cut -d'|' -f1 "$C/gh.calls" | paste -sd, -)" ",backstop,,backstop"

# ── F: swf_ticket_facts ────────────────────────────────────────────────────
f_gh_rest() {
  gh_rest() {
    local p="${2:-}" f
    printf '%s %s\n' "${1:-}" "$p" >> "$C/gh.calls"
    case "$p" in
      repos/o/r/issues\?*)          f="$C/gh/list.${p##*page=}" ;;
      repos/o/r/issues/*/comments*) f=${p#repos/o/r/issues/}; f="$C/gh/comments.${f%%/*}.${p##*page=}" ;;
      repos/o/r/issues/*)           f="$C/gh/issue.${p#repos/o/r/issues/}" ;;
      *) GH_REST_STATUS=404; return 75 ;;
    esac
    [ -f "$f" ] || { GH_REST_STATUS=000; return 75; }
    GH_REST_STATUS=200; cat "$f"
  }
}
f_setup() {
  newcase "$1"
  mkdir -p "$C/gh" "$C/h"
  : > "$C/ledger"; : > "$C/items"
  jq -cn '[{number:7, state:"open", title:"ticket 7", body:"Some text.\nBlocked-by: #9\n",
            created_at:"2026-09-01T00:00:00Z", html_url:"https://github.com/o/r/issues/7",
            labels:[{name:"ai-build"},{name:"size:M"}], user:{login:"operator",type:"User"}}]' > "$C/gh/list.1"
  echo '{"number":9,"state":"closed"}' > "$C/gh/issue.9"
  jq -cn '[{id:11, body:"looks fine", created_at:"2026-11-02T00:00:00Z", updated_at:"2026-11-02T00:00:00Z", user:{login:"operator",type:"User"}}]' > "$C/gh/comments.7.1"
}
f_run() {
  (
    f_gh_rest
    job_rows() { return 0; }
    job_ledger_row() {
      local l; l=$(awk -F'\t' -v k="$1" -v key="$2" '$1==k && $2==key {print $3; exit}' "$C/ledger" 2>/dev/null)
      [ -n "$l" ] || return 2
      printf '{"status":"seen","detail":%s}\n' "$(printf '%s' "$l" | jq -Rs .)"
    }
    job_ledger_put() { printf '%s\t%s\t%s\n' "$1" "$2" "$4" >> "$C/ledger"; }
    export HARNESS="$C/h" STUCK_WORK_NOW=1700000500 SWF_COUNT_FILE="$C/count"
    . "$FACTS" || exit 99
    swf_ticket_facts o/r "$C/items"
  ) > "$C/out" 2> "$C/err"
  RC=$?
}

f_setup F1
f_run
eq "F1 rc" "$RC" 0
eq "F1 the reads, in order" "$(paste -sd'|' - < "$C/gh.calls")" \
  "GET repos/o/r/issues?labels=ai-build&state=open&sort=created&direction=asc&per_page=100&page=1|GET repos/o/r/issues/9|GET repos/o/r/issues/7/comments?per_page=100&page=1"
grep -qx 'THREAD-FULL 7' "$C/count" 2>/dev/null && ok || bad "F1 count '$(cat "$C/count" 2>/dev/null)', wanted THREAD-FULL 7"

# F3 — the FACTS line the base lib (main 116e25528) prints for these doubles.
F3_WANT=$(printf 'ticket\to/r#7\thttps://github.com/o/r/issues/7\t-\tai-build,size:M\t-\t-\t-\t-\t-\t-\t-\t-\t-\t-\t-\t-\t-\t0\t0\t0\t1700000500')
eq "F3 the FACTS line" "$(cat "$C/out")" "$F3_WANT"

f_setup F2
# A fresh cache: full read 10 s ago, newest comment at 2026-11-02T00:00:00Z.
mkdir -p "$C/h/state/stuck-work/thread"
cp "$C/gh/comments.7.1" "$C/h/state/stuck-work/thread/o_r-7.json"
printf '2026-11-02T00:00:00Z\t1700000490\t1700000490\n' > "$C/h/state/stuck-work/thread/o_r-7.meta"
f_run
eq "F2 rc" "$RC" 0
eq "F2 the thread read" "$(grep '/comments' "$C/gh.calls")" \
  "GET repos/o/r/issues/7/comments?since=2026-11-02T00:00:00Z&per_page=100&page=1"
grep -qx 'THREAD-SINCE 7' "$C/count" 2>/dev/null && ok || bad "F2 count '$(cat "$C/count" 2>/dev/null)', wanted THREAD-SINCE 7"
eq "F2 the FACTS line" "$(cat "$C/out")" "$F3_WANT"

newcase F4
scratch_closure_list bin/lib/stuck-work/facts-ticket.sh > "$C/closure" 2> "$C/closure.err"
eq "F4 scratch_closure_list rc" "$?" 0
grep -qxF bin/lib/tracker/github-issues.sh "$C/closure" && ok || bad "F4 the closure of facts-ticket.sh does not hold the GitHub adapter"
scratch_closure_list bin/lib/dequeue-watch/gather.sh > "$C/closure" 2> "$C/closure.err"
grep -qxF bin/lib/tracker/github-issues.sh "$C/closure" && ok || bad "F4 the closure of gather.sh does not hold the GitHub adapter"

# ── U: util_section_tickets ────────────────────────────────────────────────
# u_setup <case> — a scratch root with fleet-conf.sh and internal-token-for.sh
# stubs and a curl double on PATH that logs its argv, one line per call.
. "$(dirname "$0")/lib/board-net.bh-11972.sh" || exit 1
u_setup() {
  newcase "$1"
  mkdir -p "$C/h/bin" "$C/path"
  cat > "$C/h/bin/fleet-conf.sh" <<'SH'
#!/bin/bash
[ -n "${FAKE_FC_FAIL:-}" ] && [ "${2:-}" = board_prefix ] && exit 1
case "${1:-} ${2:-}" in
  "ghp board_prefix") echo - ;;
  "ghp repo") echo acme/ghp ;;
  "ghp prod") echo - ;;
  "app board_prefix") echo /api/board ;;
  "app repo") echo acme/app ;;
  "app prod") echo https://app.test ;;
  *) exit 1 ;;
esac
SH
  cat > "$C/h/bin/internal-token-for.sh" <<'SH'
#!/bin/bash
[ "${1:-}" = app ] && echo tok
SH
  cat > "$C/path/curl" <<'SH'
#!/bin/bash
printf '%s\n' "$*" >> "$CURL_CALLS"
case " $* " in *" -K - "*) cat >> "$CURL_CALLS.cfg" ;; esac
U=""
for a in "$@"; do U="$a"; done
case "$U" in
  https://app.test/api/board/boards) cat "$BOARDS_FIX"; exit 0 ;;
  https://app.test/api/board/boards/b1/tickets) cat "$TICKETS_FIX"; exit 0 ;;
esac
exit 22
SH
  chmod +x "$C/h/bin/fleet-conf.sh" "$C/h/bin/internal-token-for.sh" "$C/path/curl"
  board_getent "$C/path" || exit 1  # TEST-CHANGE BH-11972: the adapter resolves the board host before the call
  : > "$C/curl.calls"
  echo '[{"id":"b1"}]' > "$C/boards.json"
  jq -cn '[{id:"t1",key:"APP-1",status:"open"},
           {id:"t2",key:"APP-2",status:"open",blocked:true},
           {id:"t3",key:"APP-3",status:"open",waitingOn:"client"},
           {id:"t4",key:"APP-4",status:"done"},
           {id:"t5",key:"APP-5",status:"in_progress",triageVerdict:"ready"}]' > "$C/tickets.json"
  jq -cn '[{number:5, title:"t", body:"plain", state:"open", labels:[{name:"ai-build"}]}]' > "$C/issues.json"
}
# u_run <lib> <project> — the section in a subshell; stdout in $C/out, rc in RC.
u_run() {
  local lib="$1" p="$2"
  (
    export PATH="$C/path:$PATH" CURL_CALLS="$C/curl.calls" BOARDS_FIX="$C/boards.json" TICKETS_FIX="$C/tickets.json"
    export HARNESS="$C/h"
    gh_rest() {
      printf '%s %s\n' "${1:-}" "${2:-}" >> "$C/gh.calls"
      case "${2:-}" in
        *"/issues?labels=ai-build"*) cat "$C/issues.json" ;;
        *"/comments?"*) echo '[]' ;;
        *) echo '[]' ;;
      esac
    }
    _gh_rest_args_ok() { [[ "${1:-}" =~ ^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$ ]]; }
    _jobs_req() { echo '{"jobs":[]}'; }
    prr_read() { printf '[]\n' > "$3"; }
    util_heads_record() { :; }
    . "$lib" || exit 99
    util_section_tickets "$p"
  ) > "$C/out" 2> "$C/err"
  RC=$?
}

u_setup U1
u_run "$SECTION" app
eq "U1 rc" "$RC" 0
eq "U1 the board calls" "$(grep -c . "$C/curl.calls")" 2
eq "U1 call 1 URL" "$(sed -n 1p "$C/curl.calls" | awk '{print $NF}')" "https://app.test/api/board/boards"
eq "U1 call 2 URL" "$(sed -n 2p "$C/curl.calls" | awk '{print $NF}')" "https://app.test/api/board/boards/b1/tickets"
for n in 1 2; do
  l=$(sed -n "${n}p" "$C/curl.calls")
  case "$l" in *"-H User-Agent: curl/8"*) ok ;; *) bad "U1 call $n has no User-Agent: curl/8: $l" ;; esac
  # TEST-CHANGE BH-11972: the bearer is on stdin, never an argument.
  eq "U1 call $n bearer on stdin" "$(sed -n "${n}p" "$C/curl.calls.cfg")" 'header = "Authorization: Bearer tok"'
  case "$l" in *Bearer*) bad "U1 call $n has the bearer as an argument: $l" ;; *) ok ;; esac
  case "$l" in *"--max-time 30"*) ok ;; *) bad "U1 call $n has no 30 s limit through the board adapter: $l" ;; esac
done
# The base lib's answer for the same fixture (ready 2: t1 and t5; blocked 1; parked 1).
eq "U1 the section" "$(cat "$C/out")" \
  '{"tickets":{"ready":2,"blocked":1,"held":null,"parked":1,"held_complete":null},"basis":{"held":"unmeasured"}}'
eq "U1 no GitHub issue read on the in-app lane" "$(grep -c '/issues' "$C/gh.calls")" 0

u_setup U2
echo '[{"id":"b/1"}]' > "$C/boards.json"
u_run "$SECTION" app
eq "U2 rc" "$RC" 0
eq "U2 the board calls (no tickets call for b/1)" "$(awk '{print $NF}' "$C/curl.calls" | paste -sd' ' -)" "https://app.test/api/board/boards"
eq "U2 the section" "$(jq -c .tickets "$C/out")" \
  '{"ready":null,"blocked":null,"held":null,"parked":null,"held_complete":null}'

u_setup U3
u_run "$SECTION" ghp
eq "U3 rc" "$RC" 0
eq "U3 no board call" "$(grep -c . "$C/curl.calls")" 0
eq "U3 the thread read" "$(grep '/comments' "$C/gh.calls")" "GET repos/acme/ghp/issues/5/comments?per_page=100&page=1"
eq "U3 the section" "$(jq -c .tickets "$C/out")" \
  '{"ready":1,"blocked":0,"held":0,"parked":null,"held_complete":true}'

u_setup U4
FAKE_FC_FAIL=1 u_run "$SECTION" app
eq "U4 rc" "$RC" 0
eq "U4 the section" "$(jq -c .tickets "$C/out")" \
  '{"ready":null,"blocked":null,"held":null,"parked":null,"held_complete":null}'
eq "U4 gh_rest calls" "$(grep -c . "$C/gh.calls")" 0
eq "U4 curl calls" "$(grep -c . "$C/curl.calls")" 0

u_setup U5
mkdir -p "$C/tree"
scratch_install_closure bin/lib/utilization/section-tickets.sh "$C/tree" > "$C/install.out" 2>&1 \
  || bad "U5 scratch_install_closure failed: $(cat "$C/install.out")"
[ -f "$C/tree/bin/lib/tracker.sh" ] && ok || bad "U5 the closure of section-tickets.sh does not hold bin/lib/tracker.sh"
rm -f "$C/tree/bin/lib/tracker.sh"
u_run "$C/tree/bin/lib/utilization/section-tickets.sh" app
eq "U5 rc" "$RC" 0
eq "U5 the section" "$(jq -c .tickets "$C/out")" \
  '{"ready":null,"blocked":null,"held":null,"parked":null,"held_complete":null}'
eq "U5 curl calls" "$(grep -c . "$C/curl.calls")" 0

# ── D: dequeue-watch gather.sh ─────────────────────────────────────────────
d_run() { # d_run <rc> <cmd...> — stdout in $C/out; prints the rc
  local want_rc="$1"; shift
  (
    gh_rest() { printf '%s %s\n' "${1:-}" "${2:-}" >> "$C/gh.calls"; echo '[{"number":3}]'; return "$FAKE_RC"; }
    FAKE_RC="$want_rc"
    . "$GATHER" || exit 99
    "$@" > "$C/out"
    echo "$?"
  )
}

newcase D1
rc=$(d_run 0 dqw_gh_label_list o/r dequeued)
eq "D1 rc" "$rc" 0
eq "D1 path" "$(cat "$C/gh.calls")" "GET repos/o/r/issues?labels=dequeued&state=open&per_page=100"
eq "D1 body" "$(cat "$C/out")" '[{"number":3}]'
: > "$C/gh.calls"
rc=$(d_run 75 dqw_gh_label_list o/r merge-queue)
eq "D1 rc 75 passes through" "$rc" 75

newcase D2
rc=$(d_run 0 dqw_gh_comment o/r 42)
eq "D2 rc" "$rc" 0
eq "D2 path" "$(cat "$C/gh.calls")" "GET repos/o/r/issues/comments/42"

newcase D3
rc=$(d_run 0 dqw_gh_comment o/r "")
[ "$rc" != 0 ] && ok || bad "D3 an empty comment id answered rc 0"
eq "D3 calls" "$(grep -c . "$C/gh.calls")" 0
rc=$(d_run 0 dqw_gh_label_list o/r 'x&state=all')
[ "$rc" != 0 ] && ok || bad "D3 a label with & answered rc 0"
eq "D3 calls after a bad label" "$(grep -c . "$C/gh.calls")" 0

newcase D4
out=$(
  gh_rest() { printf 'CALL %s\n' "$*" >> "$C/gh.calls"; }
  before=$(declare -F | awk '{print $3}' | LC_ALL=C sort)
  . "$GATHER" || exit 99
  after=$(declare -F | awk '{print $3}' | LC_ALL=C sort)
  comm -13 <(printf '%s\n' "$before") <(printf '%s\n' "$after") | grep '^trk_'
)
eq "D4 trk_ functions defined at source time" "$out" ""
eq "D4 calls at source time" "$(grep -c . "$C/gh.calls")" 0

# ── R: the ratchet ─────────────────────────────────────────────────────────
for f in bin/lib/dequeue-watch/gather.sh bin/lib/stuck-work/facts-ticket.sh bin/lib/utilization/section-tickets.sh; do
  eq "R1 $f on the allowlist" "$(grep -cxF "$f" "$ALLOW")" 0
  # The direct-call awk of tdc_scan (tests/tracker-direct-calls-ratchet.bh-7919-test.sh).
  hits=$(awk '
      /^[[:space:]]*#/ { next }
      /(^|[^A-Za-z0-9_])board_prefix([^A-Za-z0-9_]|$)/ ||
      (/gh_rest|gh api|gh-rest-shim/ && /\/issues/) ||
      /(^|[^A-Za-z0-9_-])gh issue([^A-Za-z0-9_]|$)/ ||
      (/curl/ && (/\/tickets/ || /\/boards/)) { print }
    ' "$DIR/$f")
  eq "R2 direct calls left in $f" "$hits" ""
done

echo "tracker-github-readers: $PASS passed, $FAIL failed"
[ "$FAIL" = 0 ]
