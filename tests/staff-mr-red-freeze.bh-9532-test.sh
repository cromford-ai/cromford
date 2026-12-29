#!/bin/bash
# hub-load: installs bin/jobs-client.sh into the scratch harness because the Mr Red libs and the tick read and write their rows through it; it stubs bin/lane-alert.sh and bin/merge-conductor.sh; the logic under test is bin/staff/mr-red.d/ and bin/lib/mr-red-unblock.sh
# tests/staff-mr-red-freeze.bh-9532-test.sh — BH-9542 (BH-9532.3): Mr Red
# unblock, the freeze lift (lever 40) and the unstick (lever 50), the
# collectors 40/50/55, the shared rules in bin/lib/mr-red-unblock.sh and the
# settings fragment 202612282126-bh-9532-3-mr-red-unblock.sql.
#
# The world is the contract suite's: the REAL jobs worker on the composed
# schema (tests/lib/mr-red-world.bh-9532.mjs), a fake `gh` on PATH that records
# every call, and a curl wrapper that records every URL.
#
#   lib-merges-*    mru_real_merges: decision table (1) of the plan, row by row
#   lib-green-*     mru_head_green: decision table (3)
#   lib-logtests-*  mru_log_failing_tests: the Harness CI shard line shape
#   lib-repo-*      mru_repo_ok: the unblock_repos row, `-`, the fallback
#   lib-try-*       mru_try: base, :t2 after a failed try, spent past unblock_tries
#   outcome-roundtrip  mru_outcome writes a row; the worker reads it back
#   knobs           every row of the fragment through the real worker
#   collect-*       the collectors 40-main-red, 50-parks, 55-ttl-green (plan T1):
#                   no-repo, main-red, relabel-window, parks-ttl-*, unqueued,
#                   wait-migration, ttl-green-*, unread, cap, flag-off
#   AT3-lift, AT3-real-merge, codefix-not-loaded, rule-b-covered,
#   rule-b-unmapped, lift-not-red, lift-moved, relabel-resumed,
#   relabel-requeue, exit-*  lever 40-freeze through bin/staff/mr-red.sh tick (plan T2)
#   unstick-*, unqueued-enqueue, unqueued-hold-*, direct-merge-*, ttl-green,
#   ttl-green-already-run  lever 50-unstick through the tick (plan T3);
#                   unqueued-hold-* = a conductor hold (main-red freeze, open
#                   dependency, a hold note on the head) stops the enqueue and
#                   the direct merge (refute review of BH-9542)
#   net-budget      0 non-local URLs; 0 gh calls in the lib cases; every gh
#                   call after them is a REST call the fake answered
#
# Run from anywhere: tests/staff-mr-red-freeze.bh-9532-test.sh (exit 0 = pass)
set -uo pipefail
# shellcheck source=tests/lib/scratch.sh
. "$(dirname "$0")/lib/scratch.sh" || exit 1
DIR=$(cd "$(dirname "$0")/.." && pwd)
# The jobs worker imports the git-ignored catalogs (BH-6452, BH-6540).
. "$DIR/tests/lib/worker-catalogs.sh" || exit 1
worker_catalogs "$DIR" || exit 1
SRV="$DIR/tests/lib/mr-red-world.bh-9532.mjs"
FRAG="$DIR/worker/jobs/schema.d/202612282126-bh-9532-3-mr-red-unblock.sql"
FRAG0="$DIR/worker/jobs/schema.d/202611111407-bh-9532-mr-red.sql"
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); echo "  ok   $1"; }
bad() { FAIL=$((FAIL+1)); echo "  FAIL $1"; }
eq()  { [ "$2" = "$3" ] && ok "$1" || bad "$1: got '$2' want '$3'"; }
command -v node >/dev/null 2>&1 && command -v jq >/dev/null 2>&1 && command -v curl >/dev/null 2>&1 \
  && command -v sha256sum >/dev/null 2>&1 \
  || { echo "SKIP: node, jq, curl or sha256sum missing"; exit 0; }
SLUG=example-org/cromford
ULIB="$DIR/bin/lib/mr-red-unblock.sh"
# libf <fn> <args...> — one lib function in a subshell with only the lib loaded.
libf() { ( . "$ULIB" || exit 99; "$@" ); }

# --- lib-merges-* (decision table 1) -----------------------------------------------
# One compare answer per row. Every commit here is source: assumed (the plan's
# table); the live #9516 compare is the AT3 fixture (T8).
# cmt <sha-char> <parents> <subject> <committer-login>
cmt() {
  jq -nc --arg c "$1" --argjson np "$2" --arg s "$3" --arg l "$4" \
    '{sha: ($c * 40), commit: {message: ($s + "\n\nbody line"), committer: {name: $l}},
      committer: (if $l == "" then null else {login: $l} end), parents: [range($np) | {sha: ("p" + ($c * 39))}]}'
}
cmp_of() { # cmp_of <total> <commit-json>...
  local t=$1; shift
  printf '%s\n' "$@" | jq -sc --argjson t "$t" '{status: "ahead", total_commits: $t, commits: .}'
}
mrg() { local o; o=$(libf mru_real_merges "$1"); printf '%s rc=%s' "$(tr '\n' ' ' <<<"$o" | sed 's/ $//')" "$?"; }
mrg_rc() { libf mru_real_merges "$1" >/dev/null 2>&1; echo $?; }
C_REAL2=$(cmt a 2 "Merge pull request #9499 from example-org/x" web-flow)
C_SQUASH=$(cmt b 1 "Fix X (#1234)" web-flow)
C_DRAFT=$(cmt c 2 "Merge of #9508" mergify)
C_RT=$(cmt d 2 "Merge remote-tracking branch 'origin/main' into ticket/bh-9460" operator)
C_PLAIN=$(cmt e 1 "BH-9460: one wrangler helper for the deploy" operator)
C_ONEPARENT=$(cmt f 1 "Merge pull request #12 from x" web-flow)
C_REVERT=$(cmt g 1 'Revert "Fix X (#1234)"' operator)
C_SQUASH_USER=$(cmt h 1 "Fix Y (#77)" operator)
eq "lib-merges-real-2parent: a 2-parent 'Merge pull request #9499 from' is a real merge" "$(mrg "$(cmp_of 1 "$C_REAL2")")" "9499 rc=0"
eq "lib-merges-real-squash: a 1-parent '(#1234)' by web-flow is a real merge" "$(mrg "$(cmp_of 1 "$C_SQUASH")")" "1234 rc=0"
eq "lib-merges-not-draft: Mergify's 'Merge of #9508' is not" "$(mrg "$(cmp_of 1 "$C_DRAFT")")" " rc=0"
eq "lib-merges-not-remote-tracking: 'Merge remote-tracking branch' is not" "$(mrg "$(cmp_of 1 "$C_RT")")" " rc=0"
eq "lib-merges-not-plain: a 1-parent plain commit is not" "$(mrg "$(cmp_of 1 "$C_PLAIN")")" " rc=0"
eq "lib-merges-not-one-parent: the merge subject with no second parent is not" "$(mrg "$(cmp_of 1 "$C_ONEPARENT")")" " rc=0"
eq "lib-merges-not-revert: a user's Revert of a (#N) commit is not" "$(mrg "$(cmp_of 1 "$C_REVERT")")" " rc=0"
eq "lib-merges-not-user-squash: a '(#77)' subject not committed by web-flow is not" "$(mrg "$(cmp_of 1 "$C_SQUASH_USER")")" " rc=0"
eq "lib-merges-9516-shape: the #9516 range (draft, remote-tracking, plain) has none" \
  "$(mrg "$(cmp_of 3 "$C_DRAFT" "$C_RT" "$C_PLAIN")")" " rc=0"
eq "lib-merges-mixed: the near misses plus two real merges print both, sorted" \
  "$(mrg "$(cmp_of 5 "$C_DRAFT" "$C_SQUASH" "$C_RT" "$C_REAL2" "$C_PLAIN")")" "1234 9499 rc=0"
eq "lib-merges-truncated: total_commits 300 with 250 read is undecided (rc 2)" \
  "$(mrg_rc "$(jq -c '.total_commits = 300 | .commits = [range(250) as $i | .commits[0]]' <<<"$(cmp_of 1 "$C_PLAIN")")")" 2
eq "lib-merges-unparsable: not JSON is rc 2" "$(mrg_rc 'not json')" 2
eq "lib-merges-no-commits: a body with no commits list is rc 2" "$(mrg_rc '{"message":"Not Found"}')" 2
printf '%s\n' "$(cmp_of 1 "$C_REAL2")" > "$T/compare.json"
eq "lib-merges-file: a file path is read as the answer" "$(mrg "$T/compare.json")" "9499 rc=0"

# --- lib-green-* (decision table 3) ------------------------------------------------
run() { jq -nc --arg s "$1" --arg c "$2" '{name: "chk", status: $s, conclusion: (if $c == "" then null else $c end), app: {slug: "github-actions"}}'; }
page() { printf '%s\n' "$@" | jq -sc '{total_count: length, check_runs: .}'; }
grn() { libf mru_head_green "$1" >/dev/null 2>&1; echo $?; }
OK=$(run completed success)
eq "lib-green-3-success: rc 0" "$(grn "$(page "$OK" "$OK" "$OK")")" 0
eq "lib-green-neutral-skipped: success + neutral + skipped is rc 0" \
  "$(grn "$(page "$OK" "$(run completed neutral)" "$(run completed skipped)")")" 0
eq "lib-green-failure: one failure is rc 1" "$(grn "$(page "$OK" "$(run completed failure)")")" 1
eq "lib-green-cancelled: one cancelled is rc 1" "$(grn "$(page "$OK" "$(run completed cancelled)")")" 1
eq "lib-green-timed-out: one timed_out is rc 1" "$(grn "$(page "$(run completed timed_out)")")" 1
eq "lib-green-in-progress: one in_progress is rc 2" "$(grn "$(page "$OK" "$(run in_progress "")")")" 2
eq "lib-green-zero: 0 runs is rc 2" "$(grn "$(page)")" 2
P1=$(for _ in $(seq 1 100); do printf '%s\n' "$OK"; done | jq -sc '{total_count: 101, check_runs: .}')
printf '%s\n%s\n' "$P1" "$(page "$(run completed failure)")" > "$T/pages.json"
eq "lib-green-page-2: 100 success on page 1, a failure on page 2 is rc 1" "$(grn "$T/pages.json")" 1
eq "lib-green-array: a bare array of runs is read too" "$(grn "[$OK]")" 0
eq "lib-green-unparsable: not JSON is rc 2" "$(grn 'nope')" 2

# --- lib-logtests-* -----------------------------------------------------------------
# The Harness CI shard line `--- <test> rc=<n> <s>s` (source: assumed, the
# #9516 issue quotes this shape; the culprit suite's 9399 logs carry it live).
cat > "$T/shard1.log" <<'EOF'
# source: assumed — the Harness CI shard line shape quoted in #9516
2026-11-15T08:01:10.1000000Z --- tests/alerts-claims.bh-1071-test.sh rc=0 6s
2026-11-15T08:01:22.2000000Z --- tests/stage-iron-laws.bh-6557-test.sh rc=1 12s
2026-11-15T08:01:30.1000000Z --- tests/lanes-registry-test.sh rc=0 8s
EOF
printf '2026-11-15T08:01:31.1000000Z \033[31m--- tests/coloured.bh-9542-test.sh rc=2 1s\033[0m\n' >> "$T/shard1.log"
cat > "$T/shard2.log" <<'EOF'
# source: assumed — near misses and a second shard
2026-11-15T08:02:00.0000000Z --- tests/stage-iron-laws.bh-6557-test.sh rc=1 12s
2026-11-15T08:02:01.0000000Z --- tests/worker-node-catalog-compose.bh-6452-test.sh rc=137 300s
2026-11-15T08:02:02.0000000Z FAIL: A1 sil_text plan is not the ticket block
2026-11-15T08:02:03.0000000Z     --- tests/nested.bh-9542-test.sh rc=1 2s
2026-11-15T08:02:04.0000000Z echo "--- tests/echoed.bh-9542-test.sh rc=1 1s"
2026-11-15T08:02:05.0000000Z --- tests/../../etc/x.sh rc=1 1s
2026-11-15T08:02:06.0000000Z --- tests/no-rc.bh-9542-test.sh 1s
2026-11-15T08:02:07.0000000Z --- src/not-tests.sh rc=1 1s
EOF
eq "lib-logtests-shards: rc!=0 lines of both shards, sorted unique, the escape-coloured one too" \
  "$(libf mru_log_failing_tests "$T/shard1.log" "$T/shard2.log" | tr '\n' ' ')" \
  "tests/coloured.bh-9542-test.sh tests/stage-iron-laws.bh-6557-test.sh tests/worker-node-catalog-compose.bh-6452-test.sh "
eq "lib-logtests-rc0: a shard with only rc=0 lines names no test" \
  "$(grep -v 'rc=[12]' "$T/shard1.log" > "$T/green.log"; libf mru_log_failing_tests "$T/green.log" | grep -c .)" 0
eq "lib-logtests-missing: a missing log file is rc 1 and names no test" \
  "$(libf mru_log_failing_tests "$T/nope.log" 2>/dev/null | grep -c .) $(libf mru_log_failing_tests "$T/nope.log" >/dev/null 2>&1; echo "rc=$?")" "0 rc=1"

# --- the scratch harness and the worker (knobs, lib-repo, lib-try, outcome) --------
H="$T/h"
mkdir -p "$H/logs" "$H/locks" "$H/state" "$H/env" "$H/flags" "$T/bin" "$T/tmp"
for f in "$DIR/bin/jobs-client.sh" "$DIR/bin/lib/staff-contract.sh" "$DIR/bin/lib/mr-red.sh" "$DIR/bin/lib/mr-red-unblock.sh"; do
  rel=${f#"$DIR"/}
  ( cd "$DIR" && scratch_install_closure "$rel" "$H" ) >/dev/null 2>&1 || bad "setup: could not install $rel"
done
printf 'cromford %s https://board.example /api/board 2 hub\n' "$SLUG" > "$H/fleet.conf"
# The fake gh (the culprit suite's shape). GET: $GH_FX/<key>.status (one
# status line) or $GH_FX/<key>.json (200), else 404; $GH_FX/<key>.hook, when
# present, runs before the answer (a neighbour that acts mid-tick). A write:
# $GH_FX/W_<METHOD>_<key>.status, else 201 with W_<METHOD>_<key>.json or {}.
# <key> = the path with every non-alphanumeric byte as `_`. `api rate_limit`
# answers a healthy budget, or $GH_FX/rate_limit.json. Every call goes to
# $GH_CALLS; every write to $GH_WRITES as {m, p, body}.
cat > "$T/bin/gh" <<'GHSTUB'
#!/bin/bash
printf '%s\n' "$*" >> "$GH_CALLS"
case "$1" in auth) echo tok-fixture-gh; exit 0 ;; esac
if [ "$1 ${2:-}" = "api rate_limit" ]; then
  if [ -f "$GH_FX/rate_limit.json" ]; then cat "$GH_FX/rate_limit.json"
  else echo '{"resources":{"core":{"limit":5000,"remaining":4900,"reset":1893456000},"graphql":{"limit":5000,"remaining":4900,"reset":1893456000}}}'; fi
  exit 0
fi
m=GET p="" body=""; prev=""
for a in "$@"; do
  case "$prev" in
    -X) m=$a ;;
    -F|-f) case "$a" in body=*) body=${a#body=} ;; esac ;;
    --input) body=$(cat "$a") ;;
  esac
  case "$a" in repos/*) p="$a" ;; esac
  prev=$a
done
k=$(printf '%s' "$p" | tr -c 'A-Za-z0-9' '_')
if [ "$m" != GET ]; then
  jq -nc --arg m "$m" --arg p "$p" --arg b "$body" '{m: $m, p: $p, body: $b}' >> "$GH_WRITES"
  if [ -f "$GH_FX/W_${m}_$k.status" ]; then printf 'HTTP/1.1 %s Fixture\r\n\r\n{"message":"fixture failure"}' "$(cat "$GH_FX/W_${m}_$k.status")"; exit 1; fi
  printf 'HTTP/1.1 201 Created\r\n\r\n'
  if [ -f "$GH_FX/W_${m}_$k.json" ]; then cat "$GH_FX/W_${m}_$k.json"; else echo '{}'; fi
  exit 0
fi
[ -f "$GH_FX/$k.hook" ] && bash "$GH_FX/$k.hook" >/dev/null 2>&1
if [ -f "$GH_FX/$k.status" ]; then printf 'HTTP/1.1 %s Fixture\r\n\r\n{"message":"fixture failure"}' "$(cat "$GH_FX/$k.status")"; exit 1
elif [ -f "$GH_FX/$k.json" ] && LC_ALL=C grep -q $'\033' "$GH_FX/$k.json" && [[ " $* " != *" --allow-escape-sequences "* ]]; then
  echo "the response contains terminal escape sequences" >&2; exit 1   # gh 2.108: no body without the flag
elif [ -f "$GH_FX/$k.json" ]; then printf 'HTTP/1.1 200 OK\r\n\r\n'; cat "$GH_FX/$k.json"
else printf 'HTTP/1.1 404 Not Found\r\n\r\n{"message":"Not Found"}'; exit 1; fi
exit 0
GHSTUB
REAL_CURL=$(command -v curl)
cat > "$T/bin/curl" <<STUB
#!/bin/bash
for a in "\$@"; do case "\$a" in
  http://127.0.0.1:*) printf '%s\n' "\$a" >> "\$CURL_LOG" ;;
  http://*|https://*) printf '%s\n' "\$a" >> "\$CURL_LOG"; printf '%s\n' "\$a" >> "\$NET_LOG" ;;
esac; done
exec "$REAL_CURL" "\$@"
STUB
chmod +x "$T/bin/gh" "$T/bin/curl"
: > "$T/net.log"; : > "$T/gh-calls.txt"; : > "$T/gh-writes.jsonl"
export HARNESS="$H" FLEET_CONF="$H/fleet.conf" HARNESS_TEST_SANDBOX=1 HARNESS_SECRET=fixture-harness-secret
export JOBS_SETTINGS_CACHE_S=0 JOBS_RETRIES=0 JOBS_OVERLOAD_RETRIES=0 JOBS_ALERT=0 BOX_NAME=hub JOBS_BOX=hub
export TMPDIR="$T/tmp" PATH="$T/bin:$PATH"
export GH_CALLS="$T/gh-calls.txt" GH_WRITES="$T/gh-writes.jsonl" CURL_LOG="$T/curl.log" NET_LOG="$T/net.log" GH_FX="$T/ghfx"
mkdir -p "$T/ghfx"
unset STAFF_ENABLED MRR_TICK MRR_NOW GH_TOKEN HARNESS_REPO

PIDS=()
stop_all() { local p; for p in "${PIDS[@]}"; do kill "$p" 2>/dev/null; done; }
trap 'stop_all; __scratch_exit_trap' EXIT
: > "$T/w.log"; : > "$T/w.port"
node "$SRV" "$T/w.log" > "$T/w.port" 2> "$T/w.err" &
SPID=$!; PIDS+=("$SPID")
for _ in $(seq 1 200); do [ -s "$T/w.port" ] && break; kill -0 "$SPID" 2>/dev/null || break; sleep 0.05; done  # soak-ok: the step of a bounded wait that ends on the event
PORT=$(head -1 "$T/w.port")
if [ -z "$PORT" ]; then
  wait "$SPID"; [ "$?" = 3 ] && { echo "SKIP: node:sqlite unavailable in this runtime"; exit 0; }
  echo "setup: server did not start: $(cat "$T/w.err")"; exit 1
fi
export JOBS_URL="http://127.0.0.1:$PORT"
jsql() { "$REAL_CURL" -sS -X POST "$JOBS_URL/__sql" --data-binary "$1" >/dev/null; }
jget() { "$REAL_CURL" -sS -X POST "$JOBS_URL/__get" --data-binary "$1"; }
setk() { jsql "INSERT OR REPLACE INTO settings (key,value,note,actor,updated_at) VALUES ('$1','$2','t','test','2026-11-11T00:00:00Z')"; }
seed_knobs() {
  jsql "DELETE FROM settings WHERE key LIKE 'staff.mr-red.%'"
  jsql "$(sed -n '/^INSERT OR IGNORE INTO settings/,/;$/p' "$FRAG0")"
  [ -s "$FRAG" ] && jsql "$(grep -v '^--' "$FRAG")"
}
RESET() { jsql "DELETE FROM mr_red_actions"; seed_knobs; : > "$T/w.log"; }
# hlib <code> — code with the libs loaded as a lever loads them.
hlib() {
  ( . "$H/bin/jobs-client.sh"; . "$H/bin/lib/staff-contract.sh"; . "$H/bin/lib/mr-red.sh"
    . "$H/bin/lib/mr-red-unblock.sh" || exit 99
    eval "$1" )
}

# --- knobs ---------------------------------------------------------------------------
# Each row of the fragment read back through the real worker equals its seed,
# and the note names the same value as the reader's code fallback.
RESET
eq "knobs: the fragment exists" "$([ -s "$FRAG" ] && echo yes || echo no)" yes
NUMK=(park_ttl_min relabel_after_min queue_stale_min unblock_tries)
declare -A WANT=([park_ttl_min]=120 [relabel_after_min]=10 [queue_stale_min]=30 [unblock_tries]=3)
for k in "${NUMK[@]}"; do
  eq "knobs: staff.mr-red.$k through the worker" "$(hlib "staff_knob mr-red $k 0")" "${WANT[$k]}"
  eq "knobs: staff.mr-red.$k note names fallback ${WANT[$k]}" \
    "$(grep -o "('staff.mr-red.$k','[^']*','[^']*fallback ${WANT[$k]})" "$FRAG" 2>/dev/null | grep -c .)" 1
done
eq "knobs: staff.mr-red.unblock_repos through the worker" "$(hlib "mrr_setting unblock_repos none")" "$SLUG"
eq "knobs: staff.mr-red.apply_path.cromford through the worker" "$(hlib "mrr_setting apply_path.cromford none")" "-"
eq "knobs: no CREATE TABLE statement in the fragment" "$(grep -v "^--" "$FRAG" | grep -ci "create table")" 0
eq "knobs: no authority row in the fragment" "$(grep -c "staff.mr-red.authority" "$FRAG")" 0
for a in merge prod_apply force_push secrets; do
  eq "knobs: authority.$a reads off" "$(hlib "mrr_setting authority.$a on")" off
done

# --- lib-repo-* ----------------------------------------------------------------------
eq "lib-repo-seed: $SLUG is in unblock_repos" "$(hlib "mru_repo_ok $SLUG; echo \$?")" 0
eq "lib-repo-other: another repo is not" "$(hlib "mru_repo_ok example-org/project-3; echo \$?")" 1
setk staff.mr-red.unblock_repos 'example-org/a, example-org/cromford'
eq "lib-repo-list: a comma and space list" "$(hlib "mru_repo_ok $SLUG; echo \$?")" 0
setk staff.mr-red.unblock_repos -
eq "lib-repo-none: - is no repo" "$(hlib "mru_repo_ok $SLUG; echo \$?")" 1
jsql "DELETE FROM settings WHERE key='staff.mr-red.unblock_repos'"
eq "lib-repo-fallback: no row = HARNESS_REPO" "$(HARNESS_REPO=$SLUG hlib "mru_repo_ok $SLUG; echo \$?")" 0
eq "lib-repo-empty: an empty repo is never ok" "$(hlib "mru_repo_ok ''; echo \$?")" 1

# --- outcome-roundtrip and lib-try-* ---------------------------------------------------
RESET
H40=$(printf '1%.0s' $(seq 1 40))
FP=$(printf 'fp-9542' | sha256sum | cut -d' ' -f1)
ITEM=$(jq -nc --arg fp "$FP" --arg h "$H40" --arg r "$SLUG" \
  '{class: "parked", repo: $r, project: "cromford", target: "#9601", target_kind: "pr", fingerprint: $fp, head: $h, checks: ["prequeue-verdict"]}')
eq "lib-try-first: no rows = the base" "$(hlib "mru_try $FP unstick unstick:${H40:0:12}")" "unstick:${H40:0:12}"
K=$(hlib "mru_outcome '$ITEM' unstick 'unstick:${H40:0:12}:dry' declined 1 '{\"reason\":\"head-not-green\"}'"); rc=$?
eq "outcome-roundtrip: rc 0 and a 64-hex key" "$rc $([[ $K =~ ^[0-9a-f]{64}$ ]] && echo key)" "0 key"
R=$(jget "SELECT lever, target, approach, state, dry_run, repo, project, fingerprint, red_check, evidence_json FROM mr_red_actions WHERE action_key='$K'")
eq "outcome-roundtrip: the row as written" \
  "$(jq -r '.[0] | "\(.lever) \(.target) \(.approach) \(.state) \(.dry_run) \(.repo) \(.project) \(.red_check) \(.evidence_json | fromjson | .reason)"' <<<"$R")" \
  "unstick #9601 unstick:${H40:0:12}:dry declined 1 $SLUG cromford prequeue-verdict head-not-green"
eq "outcome-roundtrip: fingerprint kept" "$(jq -r '.[0].fingerprint' <<<"$R")" "$FP"
K2=$(hlib "mru_outcome '$ITEM' unstick 'unstick:${H40:0:12}:nc' not-configured 0 '{\"reason\":\"no-gh\"}'")
eq "outcome-roundtrip: a not-configured row" \
  "$(jget "SELECT state FROM mr_red_actions WHERE action_key='$K2'" | jq -r '.[0].state')" not-configured
hlib "mru_outcome '$ITEM' unstick 'bad approach!' done 0 '{}'" >/dev/null 2>&1
eq "outcome-roundtrip: a refused POST is rc 1" "$?" 1
eq "lib-try-outcome-rows: outcome rows are not tries" "$(hlib "mru_try $FP unstick unstick:${H40:0:12}")" "unstick:${H40:0:12}"
# a failed tick row of the base = the next try is :t2; two failed = :t3; three = spent (unblock_tries 3)
tickrow() { jsql "INSERT INTO mr_red_actions (action_key, fingerprint, project, repo, target_kind, target, lever, approach, dry_run, evidence_json, state, created_at, updated_at)
  VALUES ('$(printf '%s' "$1" | sha256sum | cut -c1-64)', '$FP', 'cromford', '$SLUG', 'pr', '#9601', 'unstick', '$1', 0, '{}', '$2', '2026-11-11T10:00:00Z', '2026-11-11T10:00:00Z')"; }
tickrow "unstick:${H40:0:12}" failed
eq "lib-try-t2: one failed try = :t2" "$(hlib "mru_try $FP unstick unstick:${H40:0:12}")" "unstick:${H40:0:12}:t2"
tickrow "rerun:${H40:0:12}" failed
eq "lib-try-other-base: another base's failure does not count" "$(hlib "mru_try $FP unstick unstick:${H40:0:12}")" "unstick:${H40:0:12}:t2"
tickrow "unstick:${H40:0:12}:t2" failed
eq "lib-try-t3: two failed tries = :t3" "$(hlib "mru_try $FP unstick unstick:${H40:0:12}")" "unstick:${H40:0:12}:t3"
tickrow "unstick:${H40:0:12}:t3" failed
eq "lib-try-spent: three failed tries = spent" "$(hlib "mru_try $FP unstick unstick:${H40:0:12}")" spent
setk staff.mr-red.unblock_tries 4
eq "lib-try-knob: unblock_tries 4 = :t4" "$(hlib "mru_try $FP unstick unstick:${H40:0:12}")" "unstick:${H40:0:12}:t4"
eq "lib-try-bad-fp: a bad fingerprint is rc 1" "$(hlib "mru_try nothex unstick x >/dev/null; echo \$?")" 1

# --- lib-source: the lib runs nothing on source ------------------------------------------
eq "lib-source: sourcing prints nothing and makes no request" \
  "$(: > "$T/curl.log"; ( . "$ULIB" ) 2>&1 | grep -c .; grep -c . "$T/curl.log")" "0
0"

eq "net-budget: 0 gh calls over the lib cases" "$(grep -c . "$GH_CALLS")" 0

# --- collectors 40-main-red, 50-parks, 55-ttl-green (T1) ------------------------------
# Each source runs as the runner runs it (MRR_TICK=1 bash <file>) from the
# scratch harness, against the real worker and the fake gh. Every case seeds
# its own rows (unique PR numbers and heads) and clears pr_state_events first.
COLD="$H/bin/staff/mr-red-collect.d"
NOW0=$(date -u -d 2026-12-15T12:00:00Z +%s)
ago() { date -u -d "@$((NOW0 - $1 * 60))" +%FT%TZ; }      # ago <minutes> -> ISO
hx() { printf '%s' "$1" | sha1sum | cut -c1-40; }          # a 40-hex head per label
kf() { printf '%s' "$1" | tr -c 'A-Za-z0-9' '_'; }          # the fake gh fixture key
# col <source> [VAR=value...] — one source; stdout, then `rc=<n>` as the last line.
col() { local s=$1; shift; env MRR_TICK=1 MRR_NOW="$NOW0" "$@" bash "$COLD/$s.sh" 2>/dev/null; echo "rc=$?"; }
# cls <class> <output> — the targets (heads for branch items) of one class, sorted, space-joined.
cls() { grep '^{' <<<"$2" | jq -r --arg c "$1" 'select(.class == $c) | if .target == "main" then .head else .target end' | LC_ALL=C sort | tr '\n' ' ' | sed 's/ $//'; }
prow() { # prow <number> <state> <since> <head>
  jsql "INSERT INTO pr_state_events (repo, number, state, since, head, reviewed, reason, url, alerted, at, actor)
    VALUES ('$SLUG', $1, '$2', '$3', '$4', '-', 'fixture', 'https://github.com/$SLUG/pull/$1', '-', '2026-12-15T11:00:00Z', 'test')"; }
runs_key() { kf "repos/$SLUG/commits/$1/check-runs?filter=latest&per_page=100&page=1"; }
st_key() { kf "repos/$SLUG/commits/$1/statuses?per_page=100"; }
runs_fx() { # runs_fx <head> <name:conclusion>... — page 1 of the head's check runs
  local h=$1; shift
  printf '%s\n' "$@" | jq -Rsc 'split("\n") | map(select(. != "") | split(":") | {name: .[0], status: "completed", conclusion: .[1]}) | {total_count: length, check_runs: .}' \
    > "$GH_FX/$(runs_key "$h").json"; }
st_fx() { printf '%s\n' "$2" > "$GH_FX/$(st_key "$1").json"; }   # st_fx <head> <json-array>
fx_fail() { echo 500 > "$GH_FX/$1.status"; }                     # fx_fail <key>: that read answers 500
fx_ok() { rm -f "$GH_FX/$1.status"; }                            # fx_ok <key>: back to the fixture
for f in bin/staff/mr-red-collect.sh bin/staff/mr-red-collect.d/40-main-red.sh bin/staff/mr-red-collect.d/50-parks.sh bin/staff/mr-red-collect.d/55-ttl-green.sh; do
  ( cd "$DIR" && scratch_install_closure "$f" "$H" ) >/dev/null 2>&1 || bad "setup: could not install $f"
done
printf 'cromford %s https://board.example /api/board 2 hub\nproject-3 example-org/project-3 https://board.example /api/board 2 hub\n' "$SLUG" > "$H/fleet.conf"
: > "$H/flags/pr-state-rows"
RESET; jsql "DELETE FROM pr_state_events"

# collect-no-repo: an empty fleet list = 0 requests of any kind, from every source.
: > "$T/w.log"; g0=$(grep -c . "$GH_CALLS")
for s in 40-main-red 50-parks 55-ttl-green; do
  eq "collect-no-repo: $s with FLEET_CONF=/dev/null prints nothing, rc 0" "$(col "$s" FLEET_CONF=/dev/null)" "rc=0"
done
eq "collect-no-repo: 0 worker requests" "$(grep -c . "$T/w.log")" 0
eq "collect-no-repo: 0 gh calls" "$(( $(grep -c . "$GH_CALLS") - g0 ))" 0

# collect-main-red: the live freezes of a listed repo are items; others are not.
RESET; jsql "DELETE FROM pause_flags WHERE name LIKE 'main-red-%'"; jsql "DELETE FROM main_red"
SR=$(hx red-9516)
mr_seed() { # mr_seed <name> <slug> <sha|NULL>
  jsql "INSERT OR REPLACE INTO pause_flags (name, active, actor, reason, updated_at) VALUES ('$1', 1, 'detector', 'red', '2026-12-15T11:00:00Z')"
  jsql "INSERT OR REPLACE INTO main_red (name, slug, project, active, sha, workflow, job, run_url, since, updated_at)
    VALUES ('$1', '$2', 'p', 1, $3, 'Harness CI', 'shard 3', 'https://github.com/$2/actions/runs/9516', '2026-12-15T10:00:00Z', '2026-12-15T11:00:00Z')"; }
mr_seed main-red-example-org-cromford "$SLUG" "'$SR'"
mr_seed main-red-example-org-project-3 example-org/project-3 "'$(hx red-project-3)'"
mr_seed main-red-example-org-nosha "$SLUG" NULL
g0=$(grep -c . "$GH_CALLS")
OUT=$(col 40-main-red)
eq "collect-main-red: rc 0" "$(tail -1 <<<"$OUT")" "rc=0"
eq "collect-main-red: 1 item, the listed repo's red sha (not project-3, not the row with no sha)" "$(cls main-red "$OUT")" "$SR"
IT=$(grep '^{' <<<"$OUT" | jq -c 'select(.class == "main-red")')
eq "collect-main-red: target main, the job as the check, name, since, run_url, project" \
  "$(jq -r '"\(.target) \(.target_kind) \(.item.class) \(.checks | join(",")) \(.name) \(.since) \(.run_url) \(.project)"' <<<"$IT")" \
  "main branch main-red shard 3 main-red-example-org-cromford 2026-12-15T10:00:00Z https://github.com/$SLUG/actions/runs/9516 cromford"
eq "collect-main-red: the fingerprint is mrr_fingerprint over the item" \
  "$(jq -r .fingerprint <<<"$IT")" "$(hlib "mrr_fingerprint main-red $SLUG main 'shard 3' $SR")"
eq "collect-main-red: 0 gh calls (plan A14)" "$(( $(grep -c . "$GH_CALLS") - g0 ))" 0
setk staff.mr-red.unblock_repos -
eq "collect-main-red: unblock_repos - = no item" "$(col 40-main-red)" "rc=0"
seed_knobs

# collect-relabel-window: our done lift rows between relabel_after_min and lookback_h.
FPR=$(printf 'fp-relabel' | sha256sum | cut -d' ' -f1)
lift_row() { # lift_row <label> <minutes-ago> <repo> <approach> <sha>
  local ev
  ev=$(jq -nc --arg s "$5" --arg c "$(ago "$2")" '{rule: "a", sha: $s, name: "main-red-example-org-cromford", cleared_at: $c, verified: true}')
  jsql "INSERT INTO mr_red_actions (action_key, fingerprint, project, repo, target_kind, target, lever, approach, dry_run, evidence_json, state, created_at, updated_at)
    VALUES ('$(printf 'lift-%s' "$1" | sha256sum | cut -c1-64)', '$FPR', 'cromford', '$3', 'branch', 'main', 'freeze', '$4', 0, '$ev', 'done', '2026-12-15T11:00:00Z', '2026-12-15T11:00:00Z')"; }
R1=$(hx lift-15m); R2=$(hx lift-5m); R3=$(hx lift-30h); R4=$(hx relabel-row); R5=$(hx lift-project-3)
lift_row a 15 "$SLUG" "lift:${R1:0:12}" "$R1"
lift_row b 5 "$SLUG" "lift:${R2:0:12}" "$R2"
lift_row c 1800 "$SLUG" "lift:${R3:0:12}" "$R3"
lift_row d 15 "$SLUG" "relabel:${R4:0:12}" "$R4"
lift_row e 15 example-org/project-3 "lift:${R5:0:12}" "$R5"
OUT=$(col 40-main-red)
eq "collect-relabel-window: only the 15-min lift of the listed repo (not 5 min, not 30 h, not a relabel row, not project-3)" \
  "$(cls freeze-relabel "$OUT")" "$R1"
eq "collect-relabel-window: checks = [the freeze name], lift_key carried" \
  "$(grep '^{' <<<"$OUT" | jq -r 'select(.class == "freeze-relabel") | "\(.checks | join(",")) \(.lift_key | length)"')" \
  "main-red-example-org-cromford 64"
setk staff.mr-red.relabel_after_min 3
eq "collect-relabel-window: relabel_after_min 3 takes the 5-min lift too" \
  "$(cls freeze-relabel "$(col 40-main-red)")" "$(printf '%s\n' "$R1" "$R2" | LC_ALL=C sort | tr '\n' ' ' | sed 's/ $//')"
seed_knobs

# collect-unread (40-main-red): a 503 from GET /api/main-red = rc 75; the runner names it.
jsql "ALTER TABLE main_red RENAME TO main_red_x"
eq "collect-unread: 40-main-red on a failed freeze read is rc 75, 0 items" "$(col 40-main-red)" "rc=75"
ROUT=$(MRR_TICK=1 MRR_NOW="$NOW0" bash "$H/bin/staff/mr-red-collect.sh" 2>/dev/null); rrc=$?
eq "collect-unread: the runner exits 3 and names 40-main-red in incomplete=" \
  "$rrc $(grep '^incomplete=' <<<"$ROUT" | tr ',=' '  ' | grep -ow 40-main-red)" "3 40-main-red"
eq "collect-unread: no main-red or freeze-relabel item from it" "$(cls main-red "$ROUT")$(cls freeze-relabel "$ROUT")" ""
jsql "ALTER TABLE main_red_x RENAME TO main_red"
jsql "DELETE FROM pause_flags WHERE name LIKE 'main-red-%'"; jsql "DELETE FROM main_red"; RESET

# collect-parks-ttl-*: decision table (5).
jsql "DELETE FROM pr_state_events"
prow 9701 BLOCKED_HUMAN "$(ago 121)" "$(hx 9701)"
prow 9702 BLOCKED_HUMAN "$(ago 119)" "$(hx 9702)"
prow 9703 RED_TWICE "$(ago 180)" "$(hx 9703)"
prow 9704 WAIT_CI "$(ago 300)" "$(hx 9704)"
prow 9705 BLOCKED_HUMAN "not-a-time" "$(hx 9705)"
prow 9706 BLOCKED_HUMAN "$(ago 11)" "$(hx 9706)"
prow 9707 BLOCKED_HUMAN "$(ago 500)" "not-a-sha"
g0=$(grep -c . "$GH_CALLS")
OUT=$(col 50-parks)
eq "collect-parks-ttl-rc: rc 0" "$(tail -1 <<<"$OUT")" "rc=0"
eq "collect-parks-ttl-default: BLOCKED_HUMAN 121 min and RED_TWICE 180 min (not 119 min, WAIT_CI, a bad since, 11 min, a bad head)" \
  "$(cls parked "$OUT")" "#9701 #9703"
eq "collect-parks-ttl-shape: target_kind pr, checks [state], head, state" \
  "$(grep '^{' <<<"$OUT" | jq -r 'select(.target == "#9701") | "\(.target_kind) \(.checks | join(",")) \(.head) \(.state)"')" \
  "pr BLOCKED_HUMAN $(hx 9701) BLOCKED_HUMAN"
eq "collect-parks-ttl-mc-env: MC_TTL_BLOCKED_HUMAN=600 takes the 11-min park" \
  "$(cls parked "$(col 50-parks MC_TTL_BLOCKED_HUMAN=600)")" "#9701 #9702 #9703 #9706"
setk staff.mr-red.park_ttl_min 100
eq "collect-parks-ttl-knob: park_ttl_min 100 takes the 119-min park" "$(cls parked "$(col 50-parks)")" "#9701 #9702 #9703"
seed_knobs
eq "collect-parks-ttl-nogh: parked items make 0 gh calls" "$(( $(grep -c . "$GH_CALLS") - g0 ))" 0
setk staff.mr-red.unblock_repos -
: > "$T/w.log"
eq "collect-parks-ttl-repo: unblock_repos - = nothing, rc 0" "$(col 50-parks)" "rc=0"
eq "collect-parks-ttl-repo: unblock_repos - = 0 pr-state requests" "$(grep -c '/api/pr-state' "$T/w.log")" 0
seed_knobs

# collect-unqueued: READY past MC_TTL_READY (fallback 1200 s).
jsql "DELETE FROM pr_state_events"
prow 9711 READY "$(ago 25)" "$(hx 9711)"
prow 9712 READY "$(ago 10)" "$(hx 9712)"
OUT=$(col 50-parks)
eq "collect-unqueued: READY 25 min is an item, 10 min is not" "$(cls unqueued "$OUT")" "#9711"
eq "collect-unqueued: MC_TTL_READY=300 takes the 10-min one" "$(cls unqueued "$(col 50-parks MC_TTL_READY=300)")" "#9711 #9712"

# collect-wait-migration: WAIT_MIGRATION = pr-red with the failing check names of the head.
jsql "DELETE FROM pr_state_events"
prow 9721 WAIT_MIGRATION "$(ago 1)" "$(hx 9721)"
prow 9722 WAIT_MIGRATION "$(ago 1)" "$(hx 9722)"
prow 9723 WAIT_MIGRATION "$(ago 1)" "$(hx 9723)"
runs_fx "$(hx 9721)" "migration-gate:failure" "Harness CI:success" "lint:skipped"
runs_fx "$(hx 9722)" "migration-gate:success" "Harness CI:success"
OUT=$(col 50-parks)
eq "collect-wait-migration: rc 0; one item (all green = none; no runs, 404 = none)" "$(tail -1 <<<"$OUT") $(cls pr-red "$OUT")" "rc=0 #9721"
eq "collect-wait-migration: checks = [migration-gate], fingerprint over them" \
  "$(grep '^{' <<<"$OUT" | jq -r 'select(.class == "pr-red") | "\(.checks | join(",")) \(.fingerprint)"')" \
  "migration-gate $(hlib "mrr_fingerprint pr-red $SLUG '#9721' migration-gate $(hx 9721)")"
g0=$(grep -c '^api rate_limit' "$GH_CALLS")
col 50-parks >/dev/null
eq "collect-wait-migration: one rate_limit read for the source (lazy, plan A14)" "$(( $(grep -c '^api rate_limit' "$GH_CALLS") - g0 ))" 1

# collect-unread (50-parks): a 500 on a check-runs read = rc 75; the runner names 50-parks.
prow 9724 BLOCKED_HUMAN "$(ago 600)" "$(hx 9724)"
fx_fail "$(runs_key "$(hx 9723)")"
# A source prints as it reads; the runner drops ALL output of a non-zero source.
eq "collect-unread: 50-parks on a 500 check-runs read is rc 75" "$(col 50-parks | tail -1)" "rc=75"
ROUT=$(MRR_TICK=1 MRR_NOW="$NOW0" bash "$H/bin/staff/mr-red-collect.sh" 2>/dev/null); rrc=$?
eq "collect-unread: the runner exits 3, names 50-parks, and keeps none of its items" \
  "$rrc $(grep '^incomplete=' <<<"$ROUT" | tr ',=' '  ' | grep -ow 50-parks) [$(cls parked "$ROUT")$(cls pr-red "$ROUT")]" "3 50-parks []"
fx_ok "$(runs_key "$(hx 9723)")"

# collect-ttl-green-*: decision table (4).
jsql "DELETE FROM pr_state_events"
TTL_TXT="no red pre-queue verdict on this head: QUEUED past its QUEUED TTL"
stj() { jq -nc --arg c "$1" --arg s "$2" --arg d "$3" --arg t "$4" '{context: $c, state: $s, description: $d, created_at: $t, updated_at: $t}'; }
for n in 9731 9732 9733 9734 9735 9736; do prow "$n" QUEUED "$(ago 70)" "$(hx "$n")"; done
prow 9737 READY "$(ago 5)" "$(hx 9737)"
st_fx "$(hx 9731)" "[$(stj prequeue-verdict success "$TTL_TXT" 2026-12-15T11:00:00Z), $(stj lead-verdict success "MERGE" 2026-12-15T10:00:00Z)]"
st_fx "$(hx 9732)" "[$(stj prequeue-verdict failure "$TTL_TXT" 2026-12-15T11:00:00Z)]"
st_fx "$(hx 9733)" "[$(stj prequeue-verdict success "green on main abc123" 2026-12-15T11:00:00Z)]"
st_fx "$(hx 9734)" "[$(stj lead-verdict success "$TTL_TXT" 2026-12-15T11:00:00Z)]"
st_fx "$(hx 9735)" "[$(stj prequeue-verdict success "$TTL_TXT" 2026-12-15T09:00:00Z), $(stj prequeue-verdict success "green on main abc123" 2026-12-15T11:00:00Z)]"
st_fx "$(hx 9737)" "[$(stj prequeue-verdict success "$TTL_TXT" 2026-12-15T11:00:00Z)]"
OUT=$(col 55-ttl-green)
eq "collect-ttl-green-rc: rc 0" "$(tail -1 <<<"$OUT")" "rc=0"
eq "collect-ttl-green-match: only the newest success TTL text on a QUEUED head (not failure, real green, lead-verdict, an older TTL under a newer green, 404, READY)" \
  "$(cls ttl-green "$OUT")" "#9731"
eq "collect-ttl-green-shape: checks [prequeue-verdict], target_kind pr, fingerprint" \
  "$(grep '^{' <<<"$OUT" | jq -r 'select(.class == "ttl-green") | "\(.checks | join(",")) \(.target_kind) \(.fingerprint)"')" \
  "prequeue-verdict pr $(hlib "mrr_fingerprint ttl-green $SLUG '#9731' prequeue-verdict $(hx 9731)")"
st_fx "$(hx 9735)" "[$(stj prequeue-verdict success "green on main abc123" 2026-12-15T09:00:00Z), $(stj prequeue-verdict success "$TTL_TXT" 2026-12-15T11:00:00Z)]"
eq "collect-ttl-green-newest: a TTL text newer than the green is an item" "$(cls ttl-green "$(col 55-ttl-green)")" "#9731 #9735"
fx_fail "$(st_key "$(hx 9733)")"
eq "collect-unread: 55-ttl-green on a 500 statuses read is rc 75" "$(col 55-ttl-green | tail -1)" "rc=75"
ROUT=$(MRR_TICK=1 MRR_NOW="$NOW0" bash "$H/bin/staff/mr-red-collect.sh" 2>/dev/null); rrc=$?
eq "collect-unread: the runner exits 3, names 55-ttl-green, and keeps none of its items" \
  "$rrc $(grep '^incomplete=' <<<"$ROUT" | tr ',=' '  ' | grep -ow 55-ttl-green) [$(cls ttl-green "$ROUT")]" "3 55-ttl-green []"
fx_ok "$(st_key "$(hx 9733)")"

# collect-cap: MRR_MAX_ITEMS=1 = one item and deferred=<the rest>.
OUT=$(col 55-ttl-green MRR_MAX_ITEMS=1)
# Rows come newest id first: 9736 (404), 9735 (the item), then 9734..9731 unread.
eq "collect-cap: MRR_MAX_ITEMS=1 = 1 item and deferred=4 (the QUEUED heads after it are not read)" \
  "$(grep -c '^{' <<<"$OUT") $(grep '^deferred=' <<<"$OUT")" "1 deferred=4"

# collect-flag-off: the pr-state-rows flag down = 0 pr-state requests, 0 gh calls.
rm -f "$H/flags/pr-state-rows"
: > "$T/w.log"; g0=$(grep -c . "$GH_CALLS")
eq "collect-flag-off: 50-parks prints nothing, rc 0" "$(col 50-parks)" "rc=0"
eq "collect-flag-off: 55-ttl-green prints nothing, rc 0" "$(col 55-ttl-green)" "rc=0"
eq "collect-flag-off: 0 pr-state requests" "$(grep -c '/api/pr-state' "$T/w.log")" 0
eq "collect-flag-off: 0 gh calls" "$(( $(grep -c . "$GH_CALLS") - g0 ))" 0
: > "$H/flags/pr-state-rows"
jsql "DELETE FROM pr_state_events"

# --- lever 40-freeze through the tick (T2) ------------------------------------------------
# Every case runs `bin/staff/mr-red.sh tick` at level act on the scratch
# harness: the real worker, the fake gh, a conductor lib stub that records the
# requeue as a gh comment. The #9516 fixture is tests/fixtures/mr-red/9516/.
FX9516="$DIR/tests/fixtures/mr-red/9516"
for f in "$DIR"/bin/staff/mr-red*.sh "$DIR"/bin/staff/mr-red.d/*.sh "$DIR/bin/lib/verdicts.sh" "$DIR/bin/lib/gh-rest.sh"; do
  rel=${f#"$DIR"/}
  ( cd "$DIR" && scratch_install_closure "$rel" "$H" ) >/dev/null 2>&1 || bad "setup: could not install $rel"
done
chmod +x "$H"/bin/*.sh "$H"/bin/staff/*.sh "$H"/bin/staff/mr-red-collect.d/*.sh 2>/dev/null
printf '#!/bin/bash\nexit 0\n' > "$H/bin/lane-alert.sh"; chmod +x "$H/bin/lane-alert.sh"
cat > "$H/bin/lib/merge-conductor-lib.sh" <<'EOF'
# fixture stub of the merge conductor lib for tests/staff-mr-red-freeze.bh-9532-test.sh
mc_requeue_mergify() { [ -z "${MC_REQ_RC:-}" ] || return "$MC_REQ_RC"; gh api -i -X POST "repos/$1/issues/${2##*/}/comments" -f "body=@mergifyio requeue" >/dev/null 2>&1 || return 1; return 0; }
EOF
cat >> "$H/bin/lib/merge-conductor-lib.sh" <<'STUB'
mc_enqueue() { printf '%s %s\n' "$1" "$2" >> "$MC_ENQ_LOG"; return "${MC_ENQ_RC:-0}"; }
# the ready-why note readers (bin/lib/mc/classify.sh), the same file and format
_stub_rw() { local f="$HARNESS/state/merge-conductor/ready-why/${1//[^A-Za-z0-9._-]/_}" ts h k t
  [ -r "$f" ] && IFS=$'\t' read -r ts h k t < "$f" && [ "$h" = "$2" ] || return 0
  if [ "$3" = kind ]; then printf '%s' "$k"; else printf '%s' "$t"; fi; }
mc_ready_why_kind() { _stub_rw "$1" "$2" kind; }
mc_ready_why_last() { _stub_rw "$1" "$2" text; }
MC_STATE_DIR="$HARNESS/state/merge-conductor"; MC_ROWS="$MC_STATE_DIR/pr-state.tsv"
# the PR-dependency gate: PDG_HOLD_RC 0 = hold, 2 = could not read, else pass
pdg_hold() { case "${PDG_HOLD_RC:-1}" in 0) printf 'Blocked-by: #9539 (hard)'; return 0 ;; 2) return 2 ;; esac; return 1; }
# the requeue mark, only while MC_MARKS names a file (the relabel-requeue-fails cases)
if [ -n "${MC_MARKS:-}" ]; then
  mc_requeued_mark() { grep -xF -- "$1 $2" "$MC_MARKS"; }
  mc_requeued_record() { printf '%s %s\n' "$1" "$2" >> "$MC_MARKS"; }
fi
STUB
# the conductor's own row reader and key-to-file name, not copies of them
sed -n '/^mc_row_get()/p' "$DIR/bin/lib/mc/settle.sh" >> "$H/bin/lib/merge-conductor-lib.sh"
sed -n '/^mc_handoff_id()/p' "$DIR"/bin/lib/mc/*.sh >> "$H/bin/lib/merge-conductor-lib.sh"
( cd "$DIR" && scratch_install_closure bin/lib/main-red-gate.sh "$H" ) >/dev/null 2>&1 || bad "setup: could not install main-red-gate.sh"
export LANE_GATE_DISABLE=1 GH_ETAG=0
RED9516=$(jq -r .sha "$FX9516/main-red-row.json"); SINCE9516=$(jq -r .since "$FX9516/main-red-row.json")
RUN9516=$(jq -r .run_url "$FX9516/main-red-row.json"); NAME9516=$(jq -r .name "$FX9516/main-red-row.json")
GREEN12=$(jq -r .body "$FX9516/issue.json" | sed -nE 's/.*last green `([0-9a-f]{7,40})`.*/\1/p')
fxput() { printf '%s' "$2" > "$GH_FX/$(kf "$1").json"; }
ISSUES_KEY="repos/$SLUG/issues?labels=hotfix&state=all&since=$SINCE9516&per_page=100&page=1"
CMP_KEY="repos/$SLUG/compare/$GREEN12...$RED9516"
LRESET() { # LRESET <case> — a fresh fixture dir and rows; level act; no pr-state flag.
  export GH_FX="$T/fx/$1"; mkdir -p "$GH_FX"
  jsql "DELETE FROM mr_red_actions; DELETE FROM staff_findings WHERE agent='mr-red'; DELETE FROM staff_finding_seen WHERE agent='mr-red';
        DELETE FROM lane_runs; DELETE FROM dequeue_actions; UPDATE staff_agents SET status='active' WHERE name='mr-red';
        DELETE FROM pause_flags WHERE name LIKE 'main-red-%'; DELETE FROM main_red; DROP TRIGGER IF EXISTS verdicts_no_delete; DELETE FROM verdicts"
  seed_knobs; setk staff.mr-red.level act
  rm -f "$H"/flags/*; cp "$DIR/bin/staff/mr-red.d/30-codefix.sh" "$H/bin/staff/mr-red.d/30-codefix.sh"
  : > "$H/logs/staff-mr-red.log"; : > "$GH_WRITES"; : > "$T/w.log"
}
world9516() { # world9516 <case> <compare-file> — the live freeze, the hotfix issue, the compare, the red run
  LRESET "$1"
  mr_seed "$NAME9516" "$SLUG" "'$RED9516'"
  jsql "UPDATE main_red SET run_url='$RUN9516', since='$SINCE9516', job='shard 3' WHERE name='$NAME9516'"
  fxput "$ISSUES_KEY" "[$(jq -c 'del(._source)' "$FX9516/issue.json")]"
  cp "$FX9516/$2" "$GH_FX/$(kf "$CMP_KEY").json"
  fxput "repos/$SLUG/actions/runs/${RUN9516##*/}/jobs?filter=latest&per_page=100" "$(jq -c 'del(._source)' "$FX9516/run-jobs.json")"
  cp "$FX9516/job-failed.log" "$GH_FX/$(kf "repos/$SLUG/actions/jobs/55010000001/logs").json"
}
tick() { MRR_NOW="$NOW0" "$H/bin/staff/mr-red.sh" tick > "$T/run.out" 2>&1; }
frow() { jget "SELECT approach, state, evidence_json FROM mr_red_actions WHERE lever='freeze' ORDER BY id" | jq -c --arg a "$1" '[.[] | select(.approach | test($a))] | first // {} | {approach, state, ev: (.evidence_json // "{}" | fromjson)}'; }
clears() { grep -c '^POST /api/main-red/clear ' "$T/w.log"; }
live() { hlib "_jobs_req GET /api/main-red" | jq -r '.main_red | length'; }
culprit_row() { # culprit_row <label> <verdict> <minutes-ago> <suite>...
  local l=$1 v=$2 m=$3; shift 3
  jsql "INSERT INTO mr_red_actions (action_key, fingerprint, project, repo, target_kind, target, lever, approach, dry_run, evidence_json, state, created_at, updated_at)
    VALUES ('$(printf 'culprit-%s' "$l" | sha256sum | cut -c1-64)', '$(printf 'fpc-%s' "$l" | sha256sum | cut -c1-64)', 'cromford', '$SLUG', 'pr', '#9600', 'culprit', 'proof:1', 0,
      '$(printf '%s\n' "$@" | jq -Rsc --arg v "$v" '{verdict: $v, failing_suites: (split("\n") | map(select(. != "")))}')', 'done', '$(ago "$m")', '$(ago "$m")')"; }

# AT3-lift: the #9516 inputs (no real merge between the shas) = one audited clear.
world9516 at3-lift compare.json
eq "AT3-lift: the collector sees the freeze" "$(live)" 1
tick
eq "AT3-lift: exactly 1 POST /api/main-red/clear, answered 200" "$(clears) $(grep -c '^POST /api/main-red/clear 200' "$T/w.log")" "1 1"
CR=$(jget "SELECT clear_reason, cleared_by FROM main_red WHERE name='$NAME9516'" | jq -r '.[0] | "\(.cleared_by)|\(.clear_reason)"')
eq "AT3-lift: cleared by mr-red, the reason names rule (a), both shas and 'Suspect merges: none'" \
  "$(grep -c "^mr-red|Mr Red rule (a): .*$GREEN12.*${RED9516:0:12}.*Suspect merges: none" <<<"$CR")" 1
R=$(frow "^lift:${RED9516:0:12}$")
eq "AT3-lift: 1 freeze row done, evidence verified, rule a, the red sha, cleared_at" \
  "$(jq -r '"\(.state) \(.ev.verified) \(.ev.rule) \(.ev.sha) \(.ev.cleared_at | test("^2"))"' <<<"$R")" "done true a $RED9516 true"
eq "AT3-lift: GET /api/main-red (the banner's read) lists 0 freezes" "$(live)" 0
eq "AT3-lift: 0 GitHub writes" "$(grep -c . "$GH_WRITES")" 0
tick
eq "AT3-lift: a second tick makes no second clear" "$(clears)" 1

# AT3-real-merge: one 2-parent PR merge between the shas = no lift, declined real-merge, codefix dispatched.
world9516 at3-real compare-real-merge.json
cat > "$H/bin/staff/mr-red.d/30-codefix.sh" <<'EOF'
# fixture stub of the codefix lever (BH-9532.2): it defines its pool side only
mrr_codefix_match() { return 1; }
mrr_codefix_work() { return 0; }
# TEST-CHANGE (BH-9541): the hand-off asks for this function. The real lever has
# mrr_codefix_work for PR items only and cannot read this payload.
mrr_codefix_main_red() { return 0; }
EOF
tick
eq "AT3-real-merge: 0 clear calls" "$(clears)" 0
D=$(frow ':declined$')
eq "AT3-real-merge: a freeze row declined, reason real-merge, merges [9499]" \
  "$(jq -r '"\(.state) \(.ev.reason) \(.ev.merges | join(","))"' <<<"$D")" "declined real-merge 9499"
eq "AT3-real-merge: the tick row is dispatched" "$(frow "^lift:${RED9516:0:12}$" | jq -r .state)" dispatched
LR=$(jget "SELECT lane, project, args_json FROM lane_runs")
eq "AT3-real-merge: 1 lane-run row of lane mr-red" "$(jq -r 'map("\(.lane) \(.project)") | join(",")' <<<"$LR")" "mr-red cromford"
eq "AT3-real-merge: its payload is lever codefix, kind fix-main-red, the hotfix issue, both shas" \
  "$(jq -r '.[0].args_json | fromjson | .[2] | fromjson | "\(.lever) \(.kind) \(.target) \(.red) \(.green) \(.merges | join(","))"' <<<"$LR")" \
  "codefix fix-main-red #9516 $RED9516 $GREEN12 9499"
eq "AT3-real-merge: the freeze stays live" "$(live)" 1

# codefix-not-loaded: the same inputs with a codefix lever that has no pool side for a red main = declined + not-configured, rc 0.
# TEST-CHANGE (BH-12004): the real lever has that pool side now, so this case takes it out of the scratch copy.
world9516 codefix-nl compare-real-merge.json
printf 'unset -f mrr_codefix_main_red\n' >> "$H/bin/staff/mr-red.d/30-codefix.sh"
tick
eq "codefix-not-loaded: 0 clear calls, 0 lane-run rows" "$(clears) $(jget "SELECT count(*) AS n FROM lane_runs" | jq -r '.[0].n')" "0 0"
eq "codefix-not-loaded: declined real-merge, then not-configured no-codefix-lever" \
  "$(frow ':declined$' | jq -r '"\(.state) \(.ev.reason)"') $(frow ':nc$' | jq -r '"\(.state) \(.ev.reason)"')" \
  "declined real-merge not-configured no-codefix-lever"
eq "codefix-not-loaded: the tick row is done" "$(frow "^lift:${RED9516:0:12}$" | jq -r .state)" done

# rule-b-covered: no hotfix issue (green unknown); both failing tests are in culprit rows (culprit and mixed).
world9516 rule-b-cov compare.json
fxput "$ISSUES_KEY" '[]'
culprit_row b1 culprit 60 tests/wrangler-helper.bh-9460-test.sh
culprit_row b2 mixed 90 tests/state-paths-build.bh-8986-test.sh tests/other.sh
g0=$(grep -c '/compare/' "$GH_CALLS")
tick
eq "rule-b-covered: 1 clear call" "$(clears)" 1
eq "rule-b-covered: the row is done, rule b, verified, green null" \
  "$(frow "^lift:${RED9516:0:12}$" | jq -r '"\(.state) \(.ev.rule) \(.ev.verified) \(.ev.green)"')" "done b true null"
eq "rule-b-covered: the reason names the covered tests" \
  "$(jget "SELECT clear_reason FROM main_red WHERE name='$NAME9516'" | jq -r '.[0].clear_reason' | grep -c 'rule (b).*tests/state-paths-build.bh-8986-test.sh,tests/wrangler-helper.bh-9460-test.sh')" 1
eq "rule-b-covered: no compare read (green unknown)" "$(( $(grep -c '/compare/' "$GH_CALLS") - g0 ))" 0

# rule-b-unmapped: one test is covered only by a main-side row and a row past lookback_h = declined.
world9516 rule-b-un compare.json
fxput "$ISSUES_KEY" '[]'
culprit_row u1 culprit 60 tests/wrangler-helper.bh-9460-test.sh
culprit_row u2 main-side 60 tests/state-paths-build.bh-8986-test.sh
culprit_row u3 culprit 1800 tests/state-paths-build.bh-8986-test.sh
tick
eq "rule-b-unmapped: 0 clear calls" "$(clears)" 0
eq "rule-b-unmapped: declined unmapped-test, the unmapped test named" \
  "$(frow ':declined$' | jq -r '"\(.state) \(.ev.reason) \(.ev.unmapped | join(","))"')" "declined unmapped-test tests/state-paths-build.bh-8986-test.sh"
eq "rule-b-unmapped: the freeze stays live" "$(live)" 1
# A truncated compare with the same rows is rule (b) too: still declined, no clear.
world9516 rule-b-trunc compare.json
jq '.total_commits = 300' "$FX9516/compare.json" > "$GH_FX/$(kf "$CMP_KEY").json"
culprit_row t1 culprit 60 tests/wrangler-helper.bh-9460-test.sh
tick
eq "rule-b-unmapped: a truncated compare with an unmapped test = 0 clears, declined" \
  "$(clears) $(frow ':declined$' | jq -r .ev.reason)" "0 unmapped-test"

# lift-issue-later: Mr Red ticks before the breaker files the hotfix issue. The
# decline of tick 1 does not use up the lift: tick 2 finds the issue, 1 clear.
world9516 issue-later compare.json
fxput "$ISSUES_KEY" '[]'
tick
eq "lift-issue-later: tick 1, no issue = 0 clears, declined unmapped-test" "$(clears) $(frow ':declined$' | jq -r .ev.reason)" "0 unmapped-test"
fxput "$ISSUES_KEY" "[$(jq -c 'del(._source)' "$FX9516/issue.json")]"
tick
eq "lift-issue-later: tick 2, the issue is filed = 1 clear, rule a, the freeze is gone" \
  "$(clears) $(frow "^lift:${RED9516:0:12}:issue$" | jq -r '"\(.state) \(.ev.rule)"') $(live)" "1 done a 0"
tick
eq "lift-issue-later: a third tick makes no second clear" "$(clears)" 1

# lift-not-red: another actor clears the freeze while the lever reads the compare = 409 not red, row done already_clear.
world9516 not-red compare.json
printf '%s\n' "\"$REAL_CURL\" -sS -X POST \"$JOBS_URL/__sql\" --data-binary \"UPDATE pause_flags SET active=0 WHERE name='$NAME9516'\"" > "$GH_FX/$(kf "$CMP_KEY").hook"
tick
eq "lift-not-red: 1 clear call, answered 409" "$(grep -c '^POST /api/main-red/clear 409' "$T/w.log")" 1
eq "lift-not-red: the row is done with already_clear" \
  "$(frow "^lift:${RED9516:0:12}$" | jq -r '"\(.state) \(.ev.already_clear) \(.ev.verified)"')" "done true null"

# lift-moved: the detector moves the freeze to a new sha mid-tick = 409 moved, the row failed, the freeze stays.
world9516 moved compare.json
printf '%s\n' "\"$REAL_CURL\" -sS -X POST \"$JOBS_URL/__sql\" --data-binary \"UPDATE main_red SET sha='$(hx moved-red)' WHERE name='$NAME9516'\"" > "$GH_FX/$(kf "$CMP_KEY").hook"
tick
eq "lift-moved: 1 clear call, answered 409" "$(grep -c '^POST /api/main-red/clear 409' "$T/w.log")" 1
eq "lift-moved: the row failed, evidence clear_refused" \
  "$(frow "^lift:${RED9516:0:12}$" | jq -r '"\(.state) \(.ev.clear_refused)"')" "failed moved to a new sha"
eq "lift-moved: the freeze stays live" "$(live)" 1
eq "lift-moved: the next try is :t2" "$(hlib "mru_try $(jget "SELECT fingerprint FROM mr_red_actions WHERE lever='freeze' LIMIT 1" | jq -r '.[0].fingerprint') freeze lift:${RED9516:0:12}")" "lift:${RED9516:0:12}:t2"

# exit-*: a failed read or write ends the act with rc 1; the row is failed, never done.
world9516 exit-compare compare.json
fx_fail "$(kf "$CMP_KEY")"
tick
eq "exit-compare: a 500 on the compare = 0 clears, the row failed, the freeze stays" \
  "$(clears) $(frow "^lift:${RED9516:0:12}$" | jq -r .state) $(live)" "0 failed 1"
world9516 exit-clear compare.json
jsql "CREATE TRIGGER bh9542_clear BEFORE UPDATE ON main_red BEGIN SELECT RAISE(ABORT, 'fixture failure'); END"
tick
jsql "DROP TRIGGER bh9542_clear"
eq "exit-clear: the clear answers 5xx = 1 call, the row failed, the freeze stays" \
  "$(grep -c '^POST /api/main-red/clear 5' "$T/w.log") $(frow "^lift:${RED9516:0:12}$" | jq -r .state) $(live)" "1 failed 1"
tick
eq "exit-clear: the next tick takes try 2 and lifts" "$(frow "^lift:${RED9516:0:12}:t2$" | jq -r .state) $(live)" "done 0"
world9516 exit-patch compare.json
jsql "CREATE TRIGGER bh9542_patch BEFORE UPDATE ON mr_red_actions WHEN NEW.evidence_json LIKE '%\"verified\"%' BEGIN SELECT RAISE(ABORT, 'fixture failure'); END"
tick
jsql "DROP TRIGGER bh9542_patch"
eq "exit-patch: the evidence PATCH is refused after the clear = 1 clear, the row failed, not done" \
  "$(clears) $(frow "^lift:${RED9516:0:12}$" | jq -r .state) $(live)" "1 failed 0"
tick
eq "exit-patch: the freeze is gone, so a second tick makes no second clear" "$(clears)" 1

# relabel-*: a done lift 15 min old (the collector's freeze-relabel item).
relabel_world() {
  LRESET "$1"
  lift_row "rl-$1" 15 "$SLUG" "lift:${RED9516:0:12}" "$RED9516"
  "$H/bin/jobs-client.sh" ledger-put main_red_breaker "$SLUG" "$2" '{}' >/dev/null 2>&1 || bad "setup: ledger-put $2"
}
relabel_world relabel-res resumed
g0=$(grep -c 'pulls?state=open' "$GH_CALLS")
tick
eq "relabel-resumed: the relabel row is done, resumed_by breaker" \
  "$(frow "^relabel:${RED9516:0:12}$" | jq -r '"\(.state) \(.ev.resumed_by)"')" "done breaker"
eq "relabel-resumed: 0 GitHub writes, no PR list read" "$(grep -c . "$GH_WRITES") $(( $(grep -c 'pulls?state=open' "$GH_CALLS") - g0 ))" "0 0"

relabel_world relabel-rq paused
P1=$(hx rq-9801); P2=$(hx rq-9802); P3=$(hx rq-9803)
prj() { jq -nc --argjson n "$1" --arg h "$2" --arg l "$3" '{number: $n, state: "open", merged_at: null, html_url: "https://github.com/'"$SLUG"'/pull/\($n)", head: {sha: $h}, labels: ($l | split(",") | map(select(. != "") | {name: .}))}'; }
fxput "repos/$SLUG/pulls?state=open&per_page=100&page=1" "[$(prj 9801 "$P1" merge-queue,merge-queue-paused),$(prj 9802 "$P2" merge-queue-paused),$(prj 9803 "$P3" merge-queue)]"
fxput "repos/$SLUG/pulls/9801" "$(prj 9801 "$P1" merge-queue)"
fxput "repos/$SLUG/pulls/9802" "$(prj 9802 "$P2" "")"
jsql "INSERT INTO verdicts (repo, pr, head_sha, verdict, source, reviewer, created_at) VALUES ('$SLUG', 9801, '$P1', 'MERGE', 'box', 'fixture', '2026-12-15T09:00:00Z')"
tick
wc_() { jq -c --arg m "$1" --arg p "$2" 'select(.m == $m and (.p | test($p)))' "$GH_WRITES" | grep -c .; }
eq "relabel-requeue: the pause label deleted on #9801 and #9802 only" \
  "$(wc_ DELETE "issues/9801/labels/merge-queue-paused$") $(wc_ DELETE "issues/9802/labels/merge-queue-paused$") $(wc_ DELETE "issues/9803/")" "1 1 0"
eq "relabel-requeue: 1 requeue, on #9801 (MERGE verdict); #9802 has no verdict" \
  "$(wc_ POST "issues/9801/comments$") $(wc_ POST "issues/9802/comments$")" "1 0"
eq "relabel-requeue: the row is done; evidence per PR" \
  "$(frow "^relabel:${RED9516:0:12}$" | jq -r '"\(.state) \([.ev.relabel[] | "\(.pr):\(.requeue)"] | join(","))"')" "done 9801:requeued,9802:no-verdict"

# relabel-requeue-fails: the requeue of #9801 answers 500 once. The label is
# gone by then, so the next try finds the PR in the failed row.
rq_world() { # rq_world <case> <breaker-status> — one approved PR that carries the pause label
  relabel_world "$1" "$2"
  fxput "repos/$SLUG/pulls?state=open&per_page=100&page=1" "[$(prj 9801 "$P1" merge-queue-paused)]"
  fxput "repos/$SLUG/pulls/9801" "$(prj 9801 "$P1" "")"
  jsql "INSERT INTO verdicts (repo, pr, head_sha, verdict, source, reviewer, created_at) VALUES ('$SLUG', 9801, '$P1', 'MERGE', 'box', 'fixture', '2026-12-15T09:00:00Z')"
}
RQC="W_POST_$(kf "repos/$SLUG/issues/9801/comments")"
# The conductor stub has a requeue mark for these cases only.
export MC_MARKS="$T/mc-marks"; : > "$MC_MARKS"
rq_world rq-fail paused; echo 500 > "$GH_FX/$RQC.status"
tick
eq "relabel-requeue-fails: try 1 is failed, #9801 kept for a retry, no conductor mark" \
  "$(frow "^relabel:${RED9516:0:12}$" | jq -r '"\(.state) \(.ev.relabel[0] | "\(.pr) \(.label) \(.retry)")"') $(grep -c . "$MC_MARKS")" "failed 9801 removed true 0"
rm -f "${GH_FX:?}/${RQC:?}.status"
fxput "repos/$SLUG/pulls?state=open&per_page=100&page=1" "[$(prj 9801 "$P1" "")]"
tick
eq "relabel-requeue-fails: try 2 requeues #9801 (its label is gone), done, 1 label DELETE in all, then the mark" \
  "$(frow "^relabel:${RED9516:0:12}:t2$" | jq -r '"\(.state) \(.ev.relabel[0] | "\(.pr) \(.requeue) \(.retry)")"') $(wc_ POST 'issues/9801/comments$') $(wc_ DELETE 'issues/9801/') $(grep -c . "$MC_MARKS")" \
  "done 9801 requeued false 2 1 1"
tick
eq "relabel-requeue-fails: a third tick makes no second requeue" "$(wc_ POST 'issues/9801/comments$')" 2
: > "$MC_MARKS"; rq_world rq-res paused; echo 500 > "$GH_FX/$RQC.status"
tick; rm -f "${GH_FX:?}/${RQC:?}.status"
"$H/bin/jobs-client.sh" ledger-put main_red_breaker "$SLUG" resumed '{}' >/dev/null 2>&1
tick
eq "relabel-requeue-fails: the breaker resumed between the tries = #9801 is still requeued" \
  "$(frow "^relabel:${RED9516:0:12}:t2$" | jq -r '"\(.state) \(.ev.relabel[0] | "\(.pr) \(.requeue)")"')" "done 9801 requeued"
unset MC_MARKS

# relabel-live-freeze: a new red froze the repo again on another sha.
rq_world rl-live paused; mr_seed "$NAME9516" "$SLUG" "'$(hx second-red)'"
tick
eq "relabel-live-freeze: 0 label DELETEs, 0 requeues, no relabel try used" \
  "$(wc_ DELETE 'issues/9801/') $(wc_ POST 'issues/9801/comments$') $(frow '^relabel:' | jq -r .state)" "0 0 null"
jsql "DELETE FROM pause_flags WHERE name LIKE 'main-red-%'; DELETE FROM main_red"
tick
eq "relabel-live-freeze: the freeze is gone = 1 DELETE, 1 requeue, done" \
  "$(wc_ DELETE 'issues/9801/') $(wc_ POST 'issues/9801/comments$') $(frow "^relabel:${RED9516:0:12}$" | jq -r .state)" "1 1 done"
# The freeze comes back after the match, while the lever lists the open PRs.
rq_world rl-mid paused
printf '%s\n' "\"$REAL_CURL\" -sS -X POST \"$JOBS_URL/__sql\" --data-binary \"INSERT OR REPLACE INTO pause_flags (name, active, actor, reason, updated_at) VALUES ('$NAME9516', 1, 'detector', 'red', '2026-12-15T11:59:00Z'); INSERT OR REPLACE INTO main_red (name, slug, project, active, sha, since, updated_at) VALUES ('$NAME9516', '$SLUG', 'cromford', 1, '$(hx mid-red)', '2026-12-15T11:59:00Z', '2026-12-15T11:59:00Z')\"" \
  > "$GH_FX/$(kf "repos/$SLUG/pulls?state=open&per_page=100&page=1").hook"
tick
eq "relabel-live-freeze: a freeze that comes back mid-act = 0 DELETEs, 0 requeues, the try failed" \
  "$(live) $(wc_ DELETE 'issues/9801/') $(wc_ POST 'issues/9801/comments$') $(frow "^relabel:${RED9516:0:12}$" | jq -r .state)" "1 0 0 failed"
# A conductor hold on one PR: its label goes, it is not requeued.
rq_world rl-hold paused; export PDG_HOLD_RC=0
tick; unset PDG_HOLD_RC
eq "relabel-hold: an open declared dependency = 0 requeues, conductor-hold dep-hold" \
  "$(wc_ POST 'issues/9801/comments$') $(frow "^relabel:${RED9516:0:12}$" | jq -r '"\(.state) \(.ev.relabel[0].requeue)"')" "0 done conductor-hold dep-hold"

# A ready-why note is a hold only while it is newer than the conductor's enqueue
# of the same head: nothing deletes the note, and a paused PR keeps its QUEUED row.
rw_seed() { # rw_seed <kind> <note epoch> [<row state> <since epoch> <row head>]
  local d="$H/state/merge-conductor"; mkdir -p "$d/ready-why"
  printf '%s\t%s\t%s\tfixture note\n' "$2" "$P1" "$1" > "$d/ready-why/${SLUG//\//_}_9801"
  rm -f "$d/pr-state.tsv"
  [ -z "${3:-}" ] || printf '%s#9801\t%s\t%s\t%s\t%s\t-\tfixture\thttps://x\n' "$SLUG" "$3" "$4" "$5" "$5" > "$d/pr-state.tsv"
}
rw_case() { # rw_case <case> <want> <rw_seed args> — one paused, approved PR with that note
  local c="$1" want="$2"; shift 2
  rq_world "$c" paused; rw_seed "$@"; tick
  eq "relabel-note: $c" "$(wc_ POST 'issues/9801/comments$') $(frow "^relabel:${RED9516:0:12}$" | jq -r '"\(.state) \(.ev.relabel[0].requeue)"')" "$want"
}
rw_case rw-old-prequeue "1 done requeued" prequeue-pending 1000 QUEUED 2000 "$P1"
rw_case rw-old-main-red "1 done requeued" main-red 1000 QUEUED 2000 "$P1"
rw_case rw-old-budget "1 done requeued" budget 2000 QUEUED 2000 "$P1"
rw_case rw-new-hold "0 done conductor-hold ticket-hold" ticket-hold 3000 QUEUED 2000 "$P1"
rw_case rw-ready-hold "0 done conductor-hold ticket-hold" ticket-hold 1000 READY 2000 "$P1"
rw_case rw-other-head "0 done conductor-hold prequeue-pending" prequeue-pending 1000 QUEUED 2000 "$P2"
rw_case rw-no-row "0 done conductor-hold prequeue-pending" prequeue-pending 1000
scratch_rm "$H/state/merge-conductor"
# mc_requeue_mergify rc 4 = a human verdict is required and nothing was written: settled, no retry.
rq_world rq-human paused; export MC_REQ_RC=4
tick; unset MC_REQ_RC
eq "relabel-human-verdict: rc 4 = done, no retry" \
  "$(frow "^relabel:${RED9516:0:12}$" | jq -r '"\(.state) \(.ev.relabel[0] | "\(.requeue) \(.retry)")"')" "done needs-human-verdict false"

# --- lever 50-unstick through the tick (T3) -----------------------------------------------
# Items come from the real collectors (50-parks: parked, unqueued; 55-ttl-green)
# over pr_state rows. The conductor wake is the real bin/lib/keyed-wake.sh with
# a stub bin/merge-conductor.sh that records MC_ONLY_PR; mc_enqueue is the
# conductor lib stub (it records <url> <head> and answers MC_ENQ_RC).
( cd "$DIR" && scratch_install_closure bin/lib/keyed-wake.sh "$H" ) >/dev/null 2>&1 || bad "setup: could not install keyed-wake.sh"
rm -f "$H/bin/mc-keyed-pool.sh"
printf '#!/bin/bash\n# fixture stub of the merge conductor: records the keyed wake\nprintf "%%s\\n" "$MC_ONLY_PR" >> "$KW_LOG"\n' > "$H/bin/merge-conductor.sh"
chmod +x "$H/bin/merge-conductor.sh"
export KW_LOG="$T/kw.log" MC_ENQ_LOG="$T/mc-enq.log"
uworld() { # uworld <case> — LRESET, no pr_state rows, no fix-round rows, the pr-state flag up
  LRESET "$1"
  jsql "DELETE FROM pr_state_events; DELETE FROM fix_round_jobs"
  : > "$H/flags/pr-state-rows"; : > "$KW_LOG"; : > "$MC_ENQ_LOG"; scratch_rm "$H/state/merge-conductor"
  unset MC_ENQ_RC PDG_HOLD_RC
}
rw_note() { # rw_note <n> <head> <kind> — the conductor's ready-why note for <head>
  mkdir -p "$H/state/merge-conductor/ready-why"
  printf '%s\t%s\t%s\t%s\n' "$NOW0" "$2" "$3" "fixture note $3" > "$H/state/merge-conductor/ready-why/${SLUG//\//_}_$1"; }
mr_flag_up() { # the main-red freeze flag of the repo (pause_flags row and file); no main_red row
  jsql "INSERT OR REPLACE INTO pause_flags (name, active, actor, reason, updated_at) VALUES ('main-red-${SLUG//\//-}', 1, 'detector', 'red', '2026-12-15T11:00:00Z')"
  : > "$H/flags/main-red-${SLUG//\//-}"; }
uq_world() { # uq_world <case> <n> — READY past its TTL, green, a MERGE verdict, Mergify never answers
  uworld "$1"; UQ=$(hx "uq-$2")
  prow "$2" READY "$(ago 25)" "$UQ"; upr "$2" "$UQ" clean; runs_fx "$UQ" "Harness CI:success"; verdict "$2" "$UQ"
  export MC_ENQ_RC=3; }
upr() { # upr <n> <head> <mergeable_state> [merged] — the GET pulls/<n> answer
  fxput "repos/$SLUG/pulls/$1" "$(jq -nc --argjson n "$1" --arg h "$2" --arg m "$3" --arg mg "${4:-}" '{number: $n,
    state: (if $mg == "" then "open" else "closed" end), merged_at: (if $mg == "" then null else "2026-12-15T12:00:00Z" end),
    html_url: "https://github.com/'"$SLUG"'/pull/\($n)", head: {sha: $h}, mergeable_state: $m}')"; }
verdict() { jsql "INSERT INTO verdicts (repo, pr, head_sha, verdict, source, reviewer, created_at) VALUES ('$SLUG', $1, '$2', '${3:-MERGE}', 'box', 'fixture', '2026-12-15T09:00:00Z')"; }
urow() { jget "SELECT approach, state, dry_run, evidence_json FROM mr_red_actions WHERE lever='unstick' ORDER BY id" | jq -c --arg a "$1" '[.[] | select(.approach | test($a))] | first // {} | {approach, state, dry_run, ev: (.evidence_json // "{}" | fromjson)}'; }
uw() { jq -c --arg m "$1" --arg p "$2" 'select(.m == $m and (.p | test($p)))' "$GH_WRITES" | grep -c .; }   # uw <method> <path-regex>
kwait() { local i; for i in $(seq 1 60); do [ -s "$KW_LOG" ] && break; sleep 0.05; done; LC_ALL=C sort -u "$KW_LOG" | tr '\n' ' ' | sed 's/ $//'; }  # soak-ok: the step of a bounded wait that ends on the event
mergify_fx() { # mergify_fx <head> <status> <conclusion> <started_at> — green CI plus one Mergify run
  jq -nc --arg s "$2" --arg c "$3" --arg t "$4" '{total_count: 2, check_runs: [
    {name: "Harness CI", status: "completed", conclusion: "success", app: {slug: "github-actions"}},
    {name: "Queue: Embarked in merge queue", status: $s, conclusion: (if $c == "" then null else $c end), started_at: $t, app: {slug: "mergify"}}]}' \
    > "$GH_FX/$(runs_key "$1").json"; }
enq_row() { # enq_row <fp> <h12> <minutes-ago> <enqueue_rc> — an earlier done enqueue of this item
  jsql "INSERT INTO mr_red_actions (action_key, fingerprint, project, repo, target_kind, target, lever, approach, dry_run, red_check, evidence_json, state, created_at, updated_at)
    VALUES ('$(printf 'enq-%s' "$1" | sha256sum | cut -c1-64)', '$1', 'cromford', '$SLUG', 'pr', '#$5', 'unstick', 'enqueue:$2', 0, 'READY',
      '{\"enqueue_rc\":$4,\"act_rc\":0}', 'done', '$(ago "$3")', '$(ago "$3")')"; }

# unstick-behind: a park past its TTL, green head, behind main = 1 update-branch with expected_head_sha.
uworld un-behind; U1=$(hx un-9901)
prow 9901 BLOCKED_HUMAN "$(ago 200)" "$U1"; upr 9901 "$U1" behind; runs_fx "$U1" "Harness CI:success" "lint:skipped"
tick
eq "unstick-behind: 1 PUT update-branch on #9901, with expected_head_sha = the head" \
  "$(uw PUT "pulls/9901/update-branch$") $(jq -r 'select(.p | test("update-branch")) | .body | fromjson | .expected_head_sha' "$GH_WRITES")" "1 $U1"
eq "unstick-behind: the tick row unstick:<head12> is done, evidence update-branch" \
  "$(urow "^unstick:${U1:0:12}$" | jq -r '"\(.state) \(.ev.unstick)"')" "done update-branch"
eq "unstick-behind: 0 conductor wakes" "$(grep -c . "$KW_LOG")" 0

# unstick-wake: the same park, not behind = 1 keyed conductor wake, 0 GitHub writes.
uworld un-wake; U2=$(hx un-9902)
prow 9902 RED_TWICE "$(ago 200)" "$U2"; upr 9902 "$U2" blocked; runs_fx "$U2" "Harness CI:success"
tick
eq "unstick-wake: 1 keyed wake of the conductor for $SLUG#9902" "$(kwait)" "$SLUG#9902"
eq "unstick-wake: 0 GitHub writes; the row is done, evidence conductor-wake" \
  "$(grep -c . "$GH_WRITES") $(urow "^unstick:${U2:0:12}$" | jq -r '"\(.state) \(.ev.unstick)"')" "0 done conductor-wake"

# unstick-fixround-held: the resolver holds a fix-round claim on the PR = no push.
uworld un-fr; U3=$(hx un-9903)
prow 9903 BLOCKED_HUMAN "$(ago 200)" "$U3"; upr 9903 "$U3" behind; runs_fx "$U3" "Harness CI:success"
jsql "INSERT INTO fix_round_jobs (project, cap_key, box, args, status, enqueued_at, updated_at) VALUES ('cromford', '${SLUG//\//-}-9903', 'hub', '[]', 'claimed', '2026-12-15T11:00:00Z', '2026-12-15T11:00:00Z')"
eq "unstick-fixround-held: the claimed fix-round row is seeded" "$(jget "SELECT count(*) AS n FROM fix_round_jobs WHERE status='claimed'" | jq -r '.[0].n')" 1
tick
eq "unstick-fixround-held: 0 update-branch calls, 0 wakes" "$(uw PUT update-branch) $(grep -c . "$KW_LOG")" "0 0"
eq "unstick-fixround-held: an outcome row declined fix-round-claim" \
  "$(urow ':declined$' | jq -r '"\(.state) \(.ev.reason)"')" "declined fix-round-claim"

jsql "DELETE FROM fix_round_jobs"
tick
eq "unstick-fixround-held: the claim ends = 1 update-branch on the next tick" \
  "$(uw PUT update-branch) $(urow "^unstick:${U3:0:12}$" | jq -r .state)" "1 done"

# unstick-not-green: a failed check run on the head = no push.
uworld un-red; U4=$(hx un-9904)
prow 9904 BLOCKED_HUMAN "$(ago 200)" "$U4"; upr 9904 "$U4" behind; runs_fx "$U4" "Harness CI:failure" "lint:success"
tick
eq "unstick-not-green: 0 GitHub writes, declined head-not-green" \
  "$(grep -c . "$GH_WRITES") $(urow ':declined$' | jq -r '"\(.state) \(.ev.reason)"')" "0 declined head-not-green"
# A pending run is not green either.
uworld un-pend; U4b=$(hx un-9914)
prow 9914 BLOCKED_HUMAN "$(ago 200)" "$U4b"; upr 9914 "$U4b" behind
jq -nc '{total_count: 1, check_runs: [{name: "Harness CI", status: "in_progress", conclusion: null, app: {slug: "github-actions"}}]}' > "$GH_FX/$(runs_key "$U4b").json"
tick
eq "unstick-not-green: an in_progress run = 0 writes, declined head-not-green" \
  "$(grep -c . "$GH_WRITES") $(urow ':declined$' | jq -r .ev.reason)" "0 head-not-green"

tick
eq "unstick-not-green: still pending = 1 declined row, no try used" \
  "$(jget "SELECT count(*) AS n FROM mr_red_actions WHERE lever='unstick'" | jq -r '.[0].n')" 1
runs_fx "$U4b" "Harness CI:success"
tick
eq "unstick-not-green: the check goes green on the same head = 1 update-branch, done" \
  "$(uw PUT update-branch) $(urow "^unstick:${U4b:0:12}$" | jq -r .state)" "1 done"
tick
eq "unstick-not-green: one more tick makes no second update-branch" "$(uw PUT update-branch)" 1

# unstick-head-moved: the live head is not the item's head = no push.
uworld un-moved; U5=$(hx un-9905)
prow 9905 BLOCKED_HUMAN "$(ago 200)" "$U5"; upr 9905 "$(hx un-9905-new)" behind; runs_fx "$U5" "Harness CI:success"
tick
eq "unstick-head-moved: 0 GitHub writes, declined head-moved" \
  "$(grep -c . "$GH_WRITES") $(urow ':declined$' | jq -r '"\(.state) \(.ev.reason)"')" "0 declined head-moved"

# unqueued-enqueue: approved, green, READY past its TTL = 1 mc_enqueue with the head.
uworld unq; U6=$(hx un-9906)
prow 9906 READY "$(ago 25)" "$U6"; upr 9906 "$U6" clean; runs_fx "$U6" "Harness CI:success"; verdict 9906 "$U6"
export MC_ENQ_RC=3
tick
eq "unqueued-enqueue: 1 mc_enqueue with the PR url and the head" "$(cat "$MC_ENQ_LOG")" "https://github.com/$SLUG/pull/9906 $U6"
eq "unqueued-enqueue: the row enqueue:<head12> is done, evidence enqueue_rc 3; 0 merge calls" \
  "$(urow "^enqueue:${U6:0:12}$" | jq -r '"\(.state) \(.ev.enqueue_rc)"') $(uw PUT '/merge$')" "done 3 0"
uworld unq-nv; U6b=$(hx un-9916)
prow 9916 READY "$(ago 25)" "$U6b"; upr 9916 "$U6b" clean; runs_fx "$U6b" "Harness CI:success"
tick
eq "unqueued-enqueue: no MERGE verdict on the head = 0 enqueues, declined no-verdict" \
  "$(grep -c . "$MC_ENQ_LOG") $(urow ':declined$' | jq -r .ev.reason)" "0 no-verdict"

verdict 9916 "$U6b"
tick
eq "unqueued-enqueue: the MERGE verdict comes = 1 enqueue on the next tick" "$(grep -c . "$MC_ENQ_LOG")" 1

# rc 4 = a human verdict is required and nothing was written: settled, not a failed try.
uq_world unq-human 9917; export MC_ENQ_RC=4
tick
eq "unqueued-enqueue: rc 4 (a human verdict is required) = the row is done" \
  "$(urow "^enqueue:${UQ:0:12}$" | jq -r '"\(.state) \(.ev.enqueue_rc)"')" "done 4"

# unqueued-hold-*: the conductor holds the READY row on purpose = no enqueue.
uq_world uqh-dep 9921; export PDG_HOLD_RC=0
tick
eq "unqueued-hold-dep: an open declared dependency = 0 enqueues, declined conductor-hold dep-hold" \
  "$(grep -c . "$MC_ENQ_LOG") $(urow ':declined$' | jq -r '"\(.ev.reason) \(.ev.hold) \(.ev.why | test("#9539"))"')" "0 conductor-hold dep-hold true"
uq_world uqh-mr 9922; mr_flag_up
tick
eq "unqueued-hold-main-red: the main-red freeze is up = 0 enqueues, declined conductor-hold main-red" \
  "$(grep -c . "$MC_ENQ_LOG") $(urow ':declined$' | jq -r '"\(.ev.reason) \(.ev.hold)"')" "0 conductor-hold main-red"
jsql "DELETE FROM pause_flags WHERE name LIKE 'main-red-%'"; rm -f "${H:?}/flags/main-red-${SLUG//\//-}"
tick
eq "unqueued-hold-main-red: the freeze lifts = 1 enqueue on the next tick" "$(grep -c . "$MC_ENQ_LOG")" 1
uq_world uqh-note 9923; rw_note 9923 "$UQ" prod-red
tick
eq "unqueued-hold-note: a prod-red note on the head = 0 enqueues, declined conductor-hold prod-red" \
  "$(grep -c . "$MC_ENQ_LOG") $(urow ':declined$' | jq -r '"\(.ev.reason) \(.ev.hold)"')" "0 conductor-hold prod-red"
uq_world uqh-old 9924; rw_note 9924 "$(hx uq-9924-old)" dep-hold
tick
eq "unqueued-hold-note: a hold note on an OLDER head is not a hold = 1 enqueue" "$(grep -c . "$MC_ENQ_LOG")" 1
uq_world uqh-pass 9925; rw_note 9925 "$UQ" queue-held
tick
eq "unqueued-hold-note: a queue-held note (the queue did not answer) is not a hold = 1 enqueue" "$(grep -c . "$MC_ENQ_LOG")" 1
uq_world uqh-unread 9926; export PDG_HOLD_RC=2
tick
eq "unqueued-hold-unread: the dependency gate could not read = 0 enqueues, no declined row, the try failed" \
  "$(grep -c . "$MC_ENQ_LOG") $(urow ':declined$' | jq -r .state) $(urow "^enqueue:${UQ:0:12}$" | jq -r .state)" "0 null failed"

# direct-merge-*: an enqueue that Mergify never acknowledged (rc 3, 45 min old), no Mergify check run.
dm_world() { # dm_world <case> <n> — the item, its earlier enqueue row, a MERGE verdict
  uworld "$1"; DH=$(hx "dm-$2")
  prow "$2" READY "$(ago 25)" "$DH"; upr "$2" "$DH" clean; runs_fx "$DH" "Harness CI:success"; verdict "$2" "$DH"
  DFP=$(hlib "mrr_fingerprint unqueued $SLUG '#$2' READY $DH")
  enq_row "$DFP" "${DH:0:12}" 45 3 "$2"
}
dm_world dm-off 9907
tick
eq "direct-merge-off: 0 PUT merge calls, 0 enqueues" "$(uw PUT '/merge$') $(grep -c . "$MC_ENQ_LOG")" "0 0"
DR=$(urow ':dry$')
eq "direct-merge-off: 1 dry_run=1 row whose command names pulls/9907/merge and the head" \
  "$(jq -r '"\(.state) \(.dry_run) \(.ev.command | test("pulls/9907/merge")) \(.ev.command | contains("'"$DH"'"))"' <<<"$DR")" "done 1 true true"
eq "direct-merge-off: the tick row is merge:<head12>, done" "$(urow "^merge:${DH:0:12}$" | jq -r .state)" done

dm_world dm-on 9908
setk staff.mr-red.authority.merge on
# The re-read after the merge sees it merged (the hook flips the fixture once the PUT is recorded).
upr 9908 "$DH" clean merged; cp "$GH_FX/$(kf "repos/$SLUG/pulls/9908").json" "$T/merged-9908.json"; upr 9908 "$DH" clean
printf 'grep -q "pulls/9908/merge" "%s" && cp "%s" "%s"\n' "$GH_WRITES" "$T/merged-9908.json" "$GH_FX/$(kf "repos/$SLUG/pulls/9908").json" > "$GH_FX/$(kf "repos/$SLUG/pulls/9908").hook"
tick
eq "direct-merge-on: 1 PUT pulls/9908/merge with sha = the head" \
  "$(uw PUT 'pulls/9908/merge$') $(jq -r 'select(.p | test("/merge$")) | .body | fromjson | .sha' "$GH_WRITES")" "1 $DH"
eq "direct-merge-on: the row merge:<head12> is done, evidence merged true; no dry row" \
  "$(urow "^merge:${DH:0:12}$" | jq -r '"\(.state) \(.ev.merged)"') $(urow ':dry$' | jq -r .state)" "done true null"

dm_world dm-mr 9927
setk staff.mr-red.authority.merge on
mr_flag_up
tick
eq "direct-merge-main-red: the main-red freeze is up at authority.merge on = 0 PUT merge calls, declined conductor-hold main-red" \
  "$(uw PUT '/merge$') $(urow ':declined$' | jq -r '"\(.ev.reason) \(.ev.hold)"')" "0 conductor-hold main-red"
dm_world dm-dep 9928
setk staff.mr-red.authority.merge on
export PDG_HOLD_RC=0
tick
eq "direct-merge-dep: an open declared dependency at authority.merge on = 0 PUT merge calls, declined dep-hold" \
  "$(uw PUT '/merge$') $(urow ':declined$' | jq -r .ev.hold)" "0 dep-hold"

dm_world dm-qok 9909
setk staff.mr-red.authority.merge on
mergify_fx "$DH" completed success "$(ago 40)"
tick
eq "direct-merge-queue-ok: a Mergify check run on the head = 0 merge calls, no merge row" \
  "$(uw PUT '/merge$') $(urow '^merge:' | jq -r .state)" "0 null"
dm_world dm-fresh 9910
setk staff.mr-red.authority.merge on
mergify_fx "$DH" queued "" "$(ago 5)"
tick
eq "direct-merge-queue-ok: a fresh pending Mergify run = 0 merge calls" "$(uw PUT '/merge$')" 0
dm_world dm-young 9911
setk staff.mr-red.authority.merge on
jsql "UPDATE mr_red_actions SET created_at='$(ago 10)' WHERE approach LIKE 'enqueue:%'"
tick
eq "direct-merge-queue-ok: an enqueue 10 min old (under queue_stale_min) = 0 merge calls" "$(uw PUT '/merge$')" 0

# ttl-green: a QUEUED head whose verdict is the TTL republish = 1 gate dispatch.
TTLS="[$(jq -nc '{context: "prequeue-verdict", state: "success", description: "no red pre-queue verdict on this head: QUEUED past its QUEUED TTL", created_at: "2026-12-15T11:00:00Z"}')]"
MAIN_SHA=$(hx main-now)
tg_world() {
  uworld "$1"; TH=$(hx "tg-$2")
  prow "$2" QUEUED "$(ago 70)" "$TH"; upr "$2" "$TH" clean; runs_fx "$TH" "Harness CI:success"; st_fx "$TH" "$TTLS"
  fxput "repos/$SLUG/commits/main" "$(jq -nc --arg s "$MAIN_SHA" '{sha: $s}')"
}
GRUNS="repos/$SLUG/actions/workflows/prequeue-gate.yml/runs?event=workflow_dispatch&per_page=30"
tg_world tg 9921
fxput "$GRUNS" '{"total_count":1,"workflow_runs":[{"id":1,"display_title":"prequeue pr=1 head=x main=y"}]}'
tick
eq "ttl-green: 1 POST prequeue-gate.yml dispatches, inputs pr, head, main" \
  "$(uw POST 'prequeue-gate.yml/dispatches$') $(jq -r 'select(.p | test("dispatches$")) | .body | fromjson | "\(.ref) \(.inputs.pr) \(.inputs.head) \(.inputs.main)"' "$GH_WRITES")" \
  "1 main 9921 $TH $MAIN_SHA"
eq "ttl-green: the row rerun:<head12> is done" "$(urow "^rerun:${TH:0:12}$" | jq -r .state)" done
tg_world tg-ran 9922
fxput "$GRUNS" "$(jq -nc --arg t "prequeue pr=9922 head=$TH main=$MAIN_SHA" '{total_count: 1, workflow_runs: [{id: 77, display_title: $t}]}')"
tick
eq "ttl-green-already-run: a run with the title = 0 dispatches, evidence already_run" \
  "$(uw POST 'dispatches$') $(urow "^rerun:${TH:0:12}$" | jq -r '"\(.state) \(.ev.already_run)"')" "0 done 77"

# cap: 60 parks past their TTL, max_items_tick 50 = 50 rows, the other 10 deferred.
uworld cap
setk staff.mr-red.level observe
jsql "WITH RECURSIVE c(i) AS (SELECT 1 UNION ALL SELECT i + 1 FROM c WHERE i < 60)
  INSERT INTO pr_state_events (repo, number, state, since, head, reviewed, reason, url, alerted, at, actor)
  SELECT '$SLUG', 20000 + i, 'BLOCKED_HUMAN', '$(ago 200)', printf('%040x', i), '-', 'fixture', 'https://github.com/$SLUG/pull/' || (20000 + i), '-', '2026-12-15T11:00:00Z', 'test' FROM c"
tick
eq "cap: 60 parked items = 50 rows, deferred=10 in the summary" \
  "$(jget "SELECT count(*) AS n FROM mr_red_actions" | jq -r '.[0].n') $(grep -o ' deferred=[0-9]*' "$H/logs/staff-mr-red.log" | tail -1)" "50  deferred=10"

# --- net-budget -------------------------------------------------------------------------------
eq "net-budget: 0 non-local URLs over the suite" "$(grep -c . "$NET_LOG")" 0
eq "net-budget: every gh call was a REST call or the budget's token read, answered by the fake" \
  "$(grep -vEc '^(api |auth token$)' "$GH_CALLS")" 0

echo "staff-mr-red-freeze.bh-9532: $PASS passed, $FAIL failed"
[ "$FAIL" = 0 ]
