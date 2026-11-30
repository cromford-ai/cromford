#!/bin/bash
# tests/gh-page-reads.bh-10467-test.sh — BH-10467: three GitHub reads that the
# gh shim cache could not serve.
#
#   E1..E4  po_enroll (bin/lib/pr-owner/enroll.sh) passes the PR number to
#           mc_ci_state, so the CI word goes through prr_read merge-conductor and
#           a fresh PR record answers with 0 actions/runs reads.
#   B1..B6  bg_read (bin/lib/block-gate.sh) reads page by page, not --paginate.
#   S1..S5  sdq_payload_last (bin/lib/mc-stale-dequeue.sh), the same.
#   K1      the page cap GH_PAGE_READ_MAX_PAGES: a bad value acts as 10.
#   X1      the budget: cold + warm requests never pass main's 2 × --paginate.
#
# WHY. `gh api --paginate` is not eligible for the shim cache
# (bin/lib/gh-cache.sh ghc_eligible), so every bg_read and sdq_payload_last
# was a live read on every tick. One GET per page is eligible, and a repeat
# inside GH_CACHE_TTL_S costs 0 requests.
#
# THE B, S, K AND X CASES RUN THROUGH THE REAL SHIM (bin/gh-ledger/gh, installed
# with its closure) over a recording stand-in for the real gh
# (tests/lib/gh-record-stub.bh-10467.sh). A counted request is a line the
# stand-in records that is not a 304; a cache replay records nothing. The
# stand-in exits 99 on an endpoint it was not given. No token, no network, a
# pinned cache clock. Each case reads its own repo, so no case depends on
# another's cache entry, except B2/S2, which re-read B1/S1 on purpose.
# The E cases source the conductor's own modules with an in-test jobs worker
# (_jobs_req) and gh_rest, as tests/prr-ci-state.bh-9936-test.sh does.
#
# Run from anywhere: HARNESS_TEST_SANDBOX=1 bash tests/gh-page-reads.bh-10467-test.sh
set -uo pipefail
. "$(dirname "$0")/lib/scratch.sh" || exit 1
DIR=$(cd "$(dirname "$0")/.." && pwd)
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); }
bad() { FAIL=$((FAIL+1)); echo "FAIL: $1"; }
command -v jq >/dev/null || { echo "jq missing — skipping"; exit 0; }

INST="$T/inst"
for s in bin/gh-ledger/gh bin/lib/block-gate.sh bin/lib/mc-stale-dequeue.sh bin/lib/pr-owner/enroll.sh \
         bin/lib/mc/queue.sh bin/lib/mc/classify.sh bin/lib/prr-shadow.sh bin/lib/prr-ci-state.sh \
         bin/lib/prr-shadow.d/merge-conductor.sh; do
  scratch_install_closure "$s" "$INST" >/dev/null || { echo "FAIL: closure install $s"; exit 1; }
done
for f in bin/lib/block-gate.sh bin/lib/mc-stale-dequeue.sh bin/lib/pr-owner/enroll.sh bin/lib/mc/classify.sh; do
  [ -r "$INST/$f" ] || { echo "FAIL: $f not installed"; exit 1; }
done

T0=1795000000   # determinism: ok pinned cache clock (2026-11-17T07:46:40Z)
export HARNESS="$T/h"
mkdir -p "$T/h/logs" "$T/h/flags" "$T/h/state/gh-cache" "$T/h/bin/lib/jobs" "$T/tmp" "$T/real" "$T/lane" "$T/fx"
export TMPDIR="$T/tmp" GH_STUB_DIR="$T" HARNESS_SECRET=fixture-secret-bh10467
unset GH_TOKEN GITHUB_TOKEN GH_DEBUG HARNESS_LANE HARNESS_LANE_PROJECT PROJECT GH_LEDGER_OFF GH_LEDGER_DEPTH \
  GH_LEDGER_BY_CALLER GH_CACHE_NOW GH_ETAG GH_PAGE_READ_MAX_PAGES GH_SOURCE GH_SOURCE_LANE SDQ_PAYLOAD_COMMENT_OUT
export GH_CACHE_TTL_S=60 GH_CACHE_WAKE_GRACE_S=5 GH_CACHE_EVENT_MAX_S=0
# The wake check is armed but never due: every replay below is 1 s old.
printf '100 0\n' > "$T/h/state/gh-cache/.wakes"
cp "$DIR/tests/lib/gh-record-stub.bh-10467.sh" "$T/real/gh" && chmod +x "$T/real/gh" || { echo "FAIL: stub"; exit 1; }
# The jobs worker the shim's wake check would ask: 0 network.
cat > "$T/h/bin/jobs-client.sh" <<'JC'
#!/bin/bash
_jobs_req() { printf '%s %s\n' "$1" "$2" >> "$GH_STUB_DIR/jobs-calls.txt"; printf '{"wakes":[]}'; }
wake_cursor_get() { return 2; }
hub_box_name() { printf 'fixture-hub'; }
JC
: > "$T/h/bin/lib/jobs/req.sh"

# The lanes: a script that sources the INSTALLED lib and calls one function, so
# the shim's parent is a script and the gh it runs is the one on PATH.
cat > "$T/lane/bg.sh" <<SH
#!/bin/bash
. "$INST/bin/lib/block-gate.sh" || exit 98
bg_read "\$@" > "$T/out"; echo \$? > "$T/rc"
SH
cat > "$T/lane/sdq.sh" <<SH
#!/bin/bash
. "$INST/bin/lib/mc-stale-dequeue.sh" || exit 98
sdq_payload_last "\$@" > "$T/out"; echo \$? > "$T/rc"
SH
chmod +x "$T/lane/bg.sh" "$T/lane/sdq.sh"
P0="$INST/bin/gh-ledger:$T/real:/usr/bin:/bin"
NOWV=$T0
lane() { # lane <bg|sdq> <args…> — at cache clock NOWV, shim first on PATH
  local l="$1"; shift
  rm -f "$T/out" "$T/rc"
  env PATH="$P0" GH_CACHE_NOW="$NOWV" "$T/lane/$l.sh" "$@" 2> "$T/err"
  RC=$(cat "$T/rc" 2>/dev/null || echo none)
}
reqs() { local n; n=$(grep -vc '^304 ' "$T/real-calls.txt" 2>/dev/null); echo "${n:-0}"; }
reqs_for() { local n; n=$(grep -v '^304 ' "$T/real-calls.txt" 2>/dev/null | grep -c -- "$1"); echo "${n:-0}"; }

# ── fixtures ───────────────────────────────────────────────────────────────
# items <kind reviews|comments> <n> <id0> → a JSON array of n items on stdout
items() {
  jq -nc --arg k "$1" --argjson n "$2" --argjson i0 "$3" '[range(0; $n) as $i |
    {id: ($i0 + $i), user: {login: "u\($i % 7)"}, html_url: "https://github.com/o/r/pull/1#c\($i0 + $i)",
     body: "comment \($i)"}
    + (if $k == "reviews" then {submitted_at: "2026-11-27T\(10 + ($i / 60 | floor)):\($i % 60 | tostring | if length < 2 then "0" + . else . end):00Z"}
       else {created_at: "2026-11-27T\(10 + ($i / 60 | floor)):\($i % 60 | tostring | if length < 2 then "0" + . else . end):00Z",
             updated_at: "2026-11-27T12:00:00Z"} end)]'
}
# seed <endpoint> <json-array> — split into pages of 100 under fx/<key>/
seed() {
  local key="${1//\//_}" n p=1
  rm -rf "$T/fx/$key"; mkdir -p "$T/fx/$key"
  n=$(jq 'length' <<<"$2")
  while [ $(( (p - 1) * 100 )) -lt "$n" ]; do
    jq -c --argjson p "$p" '.[(($p - 1) * 100):($p * 100)]' <<<"$2" > "$T/fx/$key/p$p.json"
    p=$((p + 1))
  done
}
# seedpage <endpoint> <page> <file-body|status:NNN>
seedpage() {
  local key="${1//\//_}"; mkdir -p "$T/fx/$key"
  case "$3" in status:*) printf '%s' "${3#status:}" > "$T/fx/$key/p$2.status" ;; *) printf '%s' "$3" > "$T/fx/$key/p$2.json" ;; esac
}
# The --paginate answer main gave for bg_read: the same jq over every page, as one list.
BGQ='.[] | select(.TF != null) | [(.id|tostring), .TF, (.user.login // "-"), (if (.html_url // "") == "" then "-" else .html_url end), (.body // "" | @base64)] | @tsv'
want_bg() { # want_bg <json-array> <time-field>
  jq -r "${BGQ//TF/$2}" <<<"$1" | tr '\t' '\037'
}

# ══ B. bg_read ══════════════════════════════════════════════════════════════
# B1: 130 reviews over 2 pages; one null submitted_at, one empty html_url, one
# body with a tab. The answer is byte-equal to main's --paginate answer.
R130=$(items reviews 130 9000 | jq -c '.[4].submitted_at = null | .[6].html_url = "" | .[8].body = "a\tBLOCK\tb"')
seed repos/o/b1/pulls/1/reviews "$R130"
want_bg "$R130" submitted_at > "$T/want"; printf '%s' "$(cat "$T/want")" > "$T/want"
lane bg repos/o/b1/pulls/1/reviews submitted_at
[ "$RC" = 0 ] && ok || bad "B1 rc 0, got $RC: $(cat "$T/err")"
cmp -s "$T/out" "$T/want" && ok || bad "B1 output equals the --paginate answer ($(wc -l < "$T/out") vs $(wc -l < "$T/want") lines)"
[ "$(tr '\037' '\n' < "$T/out" | grep -c .)" -gt 0 ] && [ "$(awk 'END{print NR}' "$T/out")" = 129 ] && ok || bad "B1 129 rows (the null one dropped), got $(awk 'END{print NR}' "$T/out")"
[ "$(reqs_for repos/o/b1/)" = 2 ] && ok || bad "B1 cold: 2 requests (130 items), got $(reqs_for repos/o/b1/)"
cp "$T/out" "$T/b1.out"
# B2: the same read at +1 s: 0 requests, the same answer.
before=$(reqs)
NOWV=$((T0 + 1)) lane bg repos/o/b1/pulls/1/reviews submitted_at
[ "$RC" = 0 ] && cmp -s "$T/out" "$T/b1.out" && ok || bad "B2 warm read: same answer, rc $RC"
[ "$(reqs)" = "$before" ] && ok || bad "B2 warm read: 0 requests, got $(( $(reqs) - before ))"

# B3: cold request counts. Main's --paginate: 1,1,1,2,3. Here: 1,1,2,3,3.
declare -A B3WANT=([0]=1 [50]=1 [100]=2 [200]=3 [299]=3)
for n in 0 50 100 200 299; do
  ep="repos/o/b3n$n/issues/1/comments"
  seed "$ep" "$(items comments "$n" 1000)"
  lane bg "$ep" created_at
  [ "$RC" = 0 ] && ok || bad "B3 n=$n rc 0, got $RC"
  [ "$(awk 'END{print NR}' "$T/out")" = "$n" ] && ok || bad "B3 n=$n: $n rows, got $(awk 'END{print NR}' "$T/out")"
  [ "$(reqs_for "repos/o/b3n$n/")" = "${B3WANT[$n]}" ] && ok || bad "B3 n=$n: ${B3WANT[$n]} requests, got $(reqs_for "repos/o/b3n$n/")"
  b=$(reqs_for "repos/o/b3n$n/")
  NOWV=$((T0 + 1)) lane bg "$ep" created_at
  [ "$(reqs_for "repos/o/b3n$n/")" = "$b" ] && ok || bad "B3 n=$n warm: 0 requests"
  # X1: cold + warm ≤ main's two uncached --paginate reads.
  main=$(( n <= 100 ? 1 : (n + 99) / 100 ))
  [ "$(reqs_for "repos/o/b3n$n/")" -le $(( 2 * main )) ] && ok || bad "X1 bg n=$n: $(reqs_for "repos/o/b3n$n/") > 2×$main"
done

# B4: a 404. Page 1 with no-thread-is-empty: empty, rc 0. Without: rc 1.
# Page 2 with the flag: rc 1 (a thread that went away mid-read is not empty).
seedpage repos/o/b4a/issues/9/comments 1 status:404
lane bg repos/o/b4a/issues/9/comments created_at no-thread-is-empty
[ "$RC" = 0 ] && [ ! -s "$T/out" ] && ok || bad "B4a 404 on page 1, soft: rc 0 and empty, got $RC"
seedpage repos/o/b4b/issues/9/comments 1 status:404
lane bg repos/o/b4b/issues/9/comments created_at
[ "$RC" = 1 ] && ok || bad "B4b 404 on page 1, not soft: rc 1, got $RC"
seed repos/o/b4c/issues/9/comments "$(items comments 100 1)"
seedpage repos/o/b4c/issues/9/comments 2 status:404
lane bg repos/o/b4c/issues/9/comments created_at no-thread-is-empty
[ "$RC" = 1 ] && ok || bad "B4c 404 on page 2, soft: rc 1, got $RC"
[ ! -s "$T/out" ] && ok || bad "B4c a failed read prints no partial list"
[ -z "$(find "$T/tmp" -name 'bg-read.*' 2>/dev/null)" ] && ok || bad "B4 no temp file left: $(find "$T/tmp" -name 'bg-read.*')"

# B5: the cap. GH_PAGE_READ_MAX_PAGES=2 and 3 full pages: rc 1 after 2 requests.
seed repos/o/b5/issues/3/comments "$(items comments 300 1)"
GH_PAGE_READ_MAX_PAGES=2 lane bg repos/o/b5/issues/3/comments created_at
[ "$RC" = 1 ] && ok || bad "B5 cap hit: rc 1, got $RC"
[ "$(reqs_for repos/o/b5/)" = 2 ] && ok || bad "B5 cap 2: exactly 2 requests, got $(reqs_for repos/o/b5/)"
seedpage repos/o/b5b/issues/3/comments 1 '{"message":"Moved"}'
lane bg repos/o/b5b/issues/3/comments created_at
[ "$RC" = 1 ] && ok || bad "B5b a body that is not a list: rc 1, got $RC"
# B6: no --paginate anywhere in what bg_read sent.
[ "$(grep -c -- '--paginate' "$T/real-calls.txt")" = 0 ] && ok || bad "B6 bg_read sent --paginate: $(grep -- '--paginate' "$T/real-calls.txt" | head -2)"
grep -q 'per_page=100' "$T/real-calls.txt" && grep -q 'page=2' "$T/real-calls.txt" && ok || bad "B6 the reads carry per_page=100 and page=N"

# K1: a non-numeric or 0 cap acts as 10: 11 full pages fail after 10 requests.
seed repos/o/k1/issues/3/comments "$(items comments 1100 1)"
for v in abc 0; do
  rm -rf "$T/h/state/gh-cache"/o__k1~* 2>/dev/null
  b=$(reqs_for repos/o/k1/)
  GH_PAGE_READ_MAX_PAGES=$v lane bg repos/o/k1/issues/3/comments created_at
  [ "$RC" = 1 ] && [ $(( $(reqs_for repos/o/k1/) - b )) = 10 ] && ok \
    || bad "K1 cap '$v' acts as 10: rc 1 after 10 requests, got rc $RC and $(( $(reqs_for repos/o/k1/) - b ))"
done
rm -rf "$T/h/state/gh-cache"/o__k1~* 2>/dev/null
b=$(reqs_for repos/o/k1/)
GH_PAGE_READ_MAX_PAGES=12 lane bg repos/o/k1/issues/3/comments created_at
[ "$RC" = 0 ] && [ "$(awk 'END{print NR}' "$T/out")" = 1100 ] && [ $(( $(reqs_for repos/o/k1/) - b )) = 12 ] && ok \
  || bad "K1 cap 12 reads all 1100 rows in 12 requests, got rc $RC"
[ -f "$DIR/catalog/lanes.d/_lib.gh-ledger.knobs.d/GH_PAGE_READ_MAX_PAGES.json" ] \
  && [ "$(jq -r '"\(.env) \(.default) \(.min)"' "$DIR/catalog/lanes.d/_lib.gh-ledger.knobs.d/GH_PAGE_READ_MAX_PAGES.json")" = "GH_PAGE_READ_MAX_PAGES 10 1" ] \
  && ok || bad "K1 the knob row GH_PAGE_READ_MAX_PAGES (default 10, min 1) exists"

# ══ S. sdq_payload_last ═════════════════════════════════════════════════════
pay() { # pay <id> <state> <created> <updated>
  jq -nc --argjson id "$1" --arg s "$2" --arg c "$3" --arg u "$4" \
    '{id: $id, created_at: $c, updated_at: $u, user: {login: "mergify[bot]"}, html_url: "https://x",
      body: ("hello\n<!---\nDO NOT EDIT\n-*- Mergify Payload -*-\n" + ({state: $s} | tojson) + "\n-*- Mergify Payload End -*-\n-->")}'
}
C102=$(items comments 100 1 | jq -c --argjson a "$(pay 450 queued 2026-11-27T09:00:00Z 2026-11-27T09:00:00Z)" '.[50] = $a')
C102=$(jq -c --argjson b "$(pay 501 dequeued 2026-11-27T13:00:00Z 2026-11-27T13:30:00Z)" --argjson c "$(items comments 1 700)" '. + $c + [$b]' <<<"$C102")
seed repos/o/s1/issues/7/comments "$C102"
WANTS=$(printf 'dequeued\t%s\t501' "$(date -u -d 2026-11-27T13:30:00Z +%s)")
SDQ_PAYLOAD_COMMENT_OUT="$T/s1-comment.json" lane sdq o/s1 7
[ "$RC" = 0 ] && [ "$(cat "$T/out")" = "$WANTS" ] && ok || bad "S1 payload on page 2: rc 0 and '$WANTS', got rc $RC '$(cat "$T/out")' $(cat "$T/err")"
[ "$(jq -r '.id' "$T/s1-comment.json" 2>/dev/null)" = 501 ] && ok || bad "S1 SDQ_PAYLOAD_COMMENT_OUT holds comment 501"
[ "$(reqs_for repos/o/s1/)" = 2 ] && ok || bad "S1 cold: 2 requests (102 comments), got $(reqs_for repos/o/s1/)"
cp "$T/out" "$T/s1.out"
# S1b: the only payload is on page 1 of 2: every page is kept, not only the last.
C150=$(items comments 150 2000 | jq -c --argjson a "$(pay 460 dequeued 2026-11-27T09:00:00Z 2026-11-27T09:10:00Z)" '.[10] = $a')
seed repos/o/s1b/issues/7/comments "$C150"
lane sdq o/s1b 7
[ "$RC" = 0 ] && [ "$(cat "$T/out")" = "$(printf 'dequeued\t%s\t460' "$(date -u -d 2026-11-27T09:10:00Z +%s)")" ] && ok \
  || bad "S1b payload on page 1 of 2: rc 0 and comment 460, got rc $RC '$(cat "$T/out")'"
before=$(reqs)
NOWV=$((T0 + 1)) lane sdq o/s1 7
[ "$RC" = 0 ] && cmp -s "$T/out" "$T/s1.out" && ok || bad "S2 warm read: same answer, rc $RC"
[ "$(reqs)" = "$before" ] && ok || bad "S2 warm read: 0 requests, got $(( $(reqs) - before ))"

for n in 0 50 100 200 299; do
  seed "repos/o/s3n$n/issues/2/comments" "$(items comments "$n" 1000)"
  lane sdq "o/s3n$n" 2
  [ "$RC" = 1 ] && ok || bad "S3 n=$n: no payload is rc 1, got $RC $(cat "$T/err")"
  [ "$(reqs_for "repos/o/s3n$n/")" = "${B3WANT[$n]}" ] && ok || bad "S3 n=$n: ${B3WANT[$n]} requests, got $(reqs_for "repos/o/s3n$n/")"
  NOWV=$((T0 + 1)) lane sdq "o/s3n$n" 2
  main=$(( n <= 100 ? 1 : (n + 99) / 100 ))
  [ "$(reqs_for "repos/o/s3n$n/")" = "${B3WANT[$n]}" ] && ok || bad "S3 n=$n warm: 0 requests"
  [ "$(reqs_for "repos/o/s3n$n/")" -le $(( 2 * main )) ] && ok || bad "X1 sdq n=$n: $(reqs_for "repos/o/s3n$n/") > 2×$main"
done

seed repos/o/s4/issues/3/comments "$(items comments 300 1)"
GH_PAGE_READ_MAX_PAGES=2 lane sdq o/s4 3
[ "$RC" = 2 ] && [ "$(reqs_for repos/o/s4/)" = 2 ] && ok || bad "S4 cap 2 over 3 full pages: rc 2 after 2 requests, got rc $RC, $(reqs_for repos/o/s4/)"
seedpage repos/o/s4b/issues/3/comments 1 '{"message":"Moved"}'
lane sdq o/s4b 3
[ "$RC" = 2 ] && ok || bad "S4b a body that is not a list: rc 2, got $RC"
seedpage repos/o/s4c/issues/3/comments 1 status:404
lane sdq o/s4c 3
[ "$RC" = 2 ] && ok || bad "S4c a 404: rc 2, got $RC"
[ "$(grep 'repos/o/s' "$T/real-calls.txt" | grep -c -- '--paginate')" = 0 ] && ok || bad "S5 sdq_payload_last sent --paginate"
[ "$(grep -c '^99 ' "$T/real-calls.txt")" = 0 ] && ok || bad "an unseeded endpoint was read: $(grep '^99 ' "$T/real-calls.txt" | head -2)"

# ══ E. po_enroll → mc_ci_state with the PR number ══════════════════════════
SLUG=example-org/demo10467
HD=abcdef0123456789abcdef0123456789abcdef01
E_NOW=1795000000
iso() { date -u -d "@$1" '+%Y-%m-%dT%H:%M:%SZ'; }
mkdir -p "$T/rec" "$T/state-before"
_jobs_req() { # the fake jobs worker: GET /api/pr-records?repo=&number= → {row, age_s}
  printf '%s %s\n' "$1" "$2" >> "$T/jobs.log"
  local f n
  case "$1" in
    GET) n=$(sed -n 's/.*number=\([0-9]*\).*/\1/p' <<<"$2"); f="$T/rec/$n.json"
         if [ -f "$f" ]; then jq -c '{row: ., age_s: 5}' "$f"; else echo '{"row":null,"age_s":null}'; fi ;;
    *) echo '{"row":null}' ;;
  esac
}
erun() { # erun <num> <GH_SOURCE> — po_enroll once in a subshell; W = the word it would write
  : > "$T/egh.log"; : > "$T/eargv.log"
  (
    set +u
    export PRR_CI_NOW=$E_NOW MC_CI_ADVISORY_RED=0 GH_SOURCE="$2"
    # shellcheck source=bin/lib/mc/queue.sh
    . "$INST/bin/lib/mc/queue.sh" >/dev/null 2>&1
    # shellcheck source=bin/lib/mc/classify.sh
    . "$INST/bin/lib/mc/classify.sh" >/dev/null 2>&1
    # shellcheck source=bin/lib/pr-owner/enroll.sh
    . "$INST/bin/lib/pr-owner/enroll.sh"
    gh_rest() {
      printf '%s %s\n' "$1" "$2" >> "$T/egh.log"
      GH_REST_STATUS=200
      case "$2" in
        *actions/runs*) jq -nc --arg h "$HD" '{total_count:1, workflow_runs:[{id:7001, name:"CI", head_sha:$h, status:"completed",
                          conclusion:"success", run_started_at:"2026-11-17T07:00:00Z", run_attempt:1}]}' ;;
        */pulls/*) jq -nc --arg h "$HD" '{state:"open", head:{sha:$h}, mergeable_state:"clean", draft:false, html_url:"https://x"}' ;;
        *) GH_REST_STATUS=404; return 1 ;;
      esac
    }
    _po_mc_ready() { return 0; }
    ph_review_covered() { return 0; }
    eval "$(declare -f mc_ci_state | sed '1s/mc_ci_state/_e_real_mc_ci_state/')"
    mc_ci_state() { printf '%s\n' "$#:$*" >> "$T/eargv.log"; _e_real_mc_ci_state "$@"; }
    PO_SLUG=$SLUG PO_NUM=$1 PO_HEAD=$HD PO_CLASS=ORPHAN PO_OWNED=0 PO_ENROLL_LIVE=1 PO_ENROLL_N=0 \
      PO_MAX_ACTIONS=5 PO_DRY=1 PO_MC_STATE=- PO_MC_REASON=- PO_MC_HEAD=- PH_NOW=$E_NOW
    po_enroll
  ) > "$T/e.out" 2> "$T/e.err"
  W=$(sed -n "s|.*DRY-RUN would: enroll $SLUG#$1 \([A-Z_]*\).*|\1|p" "$T/e.err")
}
eruns() { local n; n=$(grep -c 'actions/runs' "$T/egh.log" 2>/dev/null); echo "${n:-0}"; }
recgreen() { # recgreen <num> — a fresh pr_records row for the head, CI green
  jq -nc --argjson n "$1" --arg h "$HD" --arg at "$(iso $((E_NOW - 60)))" \
    '{repo:"example-org/demo10467", number:$n, state:"open", head_sha:$h,
      checks:{"CI / build":{status:"completed", conclusion:"success", sha:$h, at:$at}}}' > "$T/rec/$1.json"
}
( cd "$HARNESS/state" && find . -type f | sort ) > "$T/state-before.txt"
recgreen 1101
erun 1101 record
[ "$W" = READY ] && ok || bad "E1 record row green: READY, got '$W' ($(tail -3 "$T/e.err"))"
[ "$(eruns)" = 0 ] && ok || bad "E1 fresh record: 0 actions/runs reads, got $(eruns)"
erun 1102 record
[ "$W" = READY ] && ok || bad "E2 no record row: READY from GitHub, got '$W'"
[ "$(eruns)" = 1 ] && ok || bad "E2 no record row: exactly 1 actions/runs read, got $(eruns)"
recgreen 1103
erun 1103 shadow
[ "$W" = READY ] && [ "$(eruns)" = 1 ] && ok || bad "E3 shadow: 1 actions/runs read (as today), got '$W' $(eruns)"
[ "$(cat "$T/eargv.log")" = "3:$SLUG $HD 1103" ] && ok || bad "E3 mc_ci_state gets 3 args, the 3rd the PR number: '$(cat "$T/eargv.log")'"
( cd "$HARNESS/state" && find . -type f | sort ) > "$T/state-after.txt"
NEWF=$(comm -13 "$T/state-before.txt" "$T/state-after.txt" | grep -vE '^\./gh-(cache|etag)/' || true)
[ -z "$NEWF" ] && ok || bad "E4 po_enroll wrote no new state file: $NEWF"

echo "gh-page-reads.bh-10467: $PASS passed, $FAIL failed"
[ "$FAIL" = 0 ]
