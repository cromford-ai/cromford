#!/bin/bash
# tests/gh-reason-ledger.bh-10352-test.sh — BH-10352: every GitHub read
# carries its reason. bin/lib/gh-rest-ledger.sh gh_ledger_append writes ledger
# column 16 `reason` from GH_REASON, normalized by gh_reason_norm to the closed
# vocabulary event:<kind>:<wake id>, record-miss:<why>, backstop, first-seen,
# write-readback, none (unset or malformed = none).
#
# The REAL bin/lib/gh-rest.sh runs; `gh` is a stub on PATH that answers 200
# with rate-limit headers and logs its argv. The jobs worker is a stub
# _jobs_req over files under $T. No network, no wall-clock assertion: rows are
# found by glob and only column 16 (and the source column) is asserted.
#
#   L1  gh_rest GET with GH_REASON unset -> 16 columns, `none`; =backstop -> `backstop`
#   L2  the gh_reason_norm vocabulary table (kept values and near misses)
#   L3  the shim writer (source gh) under GH_REASON=event:pr:9 -> $12 gh, $16 event:pr:9
#   L4  one gh_rest GET per reason -> each row's column 16 is that reason
#   L5  a read the quota gate refuses writes no row
#   P1  prr_read step record: a miss `stale` -> record-miss:stale; step shadow -> none
#   P2  pr_record_get with no record -> record-miss:unknown; a forced-fresh read
#       keeps the caller's reason
#   P3  pr_record_files: no file list -> first-seen; unreadable record -> record-miss:unreadable
#   P4  prr_ci_state pending past PRR_CI_PENDING_MAX_S -> record-miss:pending-max
#   B1  0 calls to a real host (the stub `gh` is the only transport)
#
# The wake-loop pr-lead class (event:pr:<id>) is pinned by E1/E2 in
# tests/wake-pr-lead-record.bh-9938-test.sh and the prr-sweep backstop by B1 in
# tests/prr-sweep.bh-9939-test.sh, where those lanes' own fixtures run.
#
# Run: HARNESS_TEST_SANDBOX=1 bash tests/gh-reason-ledger.bh-10352-test.sh  (exit 0 = pass)
set -uo pipefail
# shellcheck source=tests/lib/scratch.sh
. "$(dirname "$0")/lib/scratch.sh" || exit 1
DIR=$(cd "$(dirname "$0")/.." && pwd)
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); }
bad() { FAIL=$((FAIL+1)); echo "FAIL: $1"; }
eq()  { if [ "$2" = "$3" ]; then ok; else bad "$1: expected '$3', got '$2'"; fi; }
command -v jq >/dev/null || { echo "jq missing — skipping"; exit 0; }

export HARNESS="$T/h"
mkdir -p "$HARNESS/logs" "$T/tmp" "$T/bin" "$T/rec"
export TMPDIR="$T/tmp" GH_ETAG=0 GH_STUB_DIR="$T"
export PATH="$T/bin:$PATH"
unset GH_REASON GH_SOURCE GH_TOKEN GITHUB_TOKEN JOBS_URL HARNESS_LANE GH_REST_OPTIONAL PRR_CI_PENDING_MAX_S
: > "$T/gh-calls.txt"; : > "$T/real-host.log"

# ── the stub `gh`: 200 + quota headers; a body by path ───────────────────────
cat > "$T/bin/gh" <<'STUB'
#!/bin/bash
printf '%s\n' "$*" >> "$GH_STUB_DIR/gh-calls.txt"
body='{}'
case "$*" in
  *"/files"*) body='[]' ;;
  *"actions/runs"*) body='{"total_count":0,"workflow_runs":[]}' ;;
esac
printf 'HTTP/2.0 200 OK\r\nx-ratelimit-remaining: 4000\r\nX-RateLimit-Limit: 5000\r\nx-ratelimit-reset: 2000000000\r\nx-ratelimit-resource: core\r\n\r\n%s' "$body"
STUB
printf '#!/bin/bash\nprintf "%%s\\n" "curl $*" >> "%s/real-host.log"\nexit 7\n' "$T" > "$T/bin/curl"
chmod +x "$T/bin/gh" "$T/bin/curl"

LED="$HARNESS/state/gh-rest-ledger"
ledreset() { rm -rf "$T/h/state/gh-rest-ledger"; }
rows() { cat "$LED"/*.tsv 2>/dev/null; }
nrows() { rows | grep -c . || true; }
# reasons [path regex] — column 16 of each row (path class matched), space separated.
reasons() { rows | awk -F'\t' -v p="${1:-}" 'p == "" || $5 ~ p { print (NF >= 16 ? $16 : "<" NF " cols>") }' | tr '\n' ' '; }

# shellcheck source=bin/lib/gh-rest.sh
. "$DIR/bin/lib/gh-rest.sh" || { echo "FAIL: could not source gh-rest.sh"; exit 1; }

# ── L1 ─────────────────────────────────────────────────────────────────────────
ledreset
gh_rest GET repos/o/r/pulls/1 > "$T/out"
eq "L1 one row" "$(nrows)" 1
eq "L1 16 columns" "$(rows | awk -F'\t' '{print NF}')" 16
eq "L1 unset GH_REASON is none" "$(reasons)" "none "
ledreset
GH_REASON=backstop gh_rest GET repos/o/r/pulls/1 > "$T/out"
eq "L1 GH_REASON=backstop" "$(reasons)" "backstop "
eq "L1 the env prefix does not leak into the shell" "${GH_REASON:-<unset>}" "<unset>"

# ── L2: the vocabulary ─────────────────────────────────────────────────────────
long="record-miss:$(printf 'x%.0s' $(seq 70))"
while IFS='|' read -r in want; do
  in=$(printf '%b' "$in")
  eq "L2 gh_reason_norm '$in'" "$(gh_reason_norm "$in")" "$want"
done <<EOF
event:pr:4711|event:pr:4711
event:issue:1|event:issue:1
record-miss:stale|record-miss:stale
record-miss:field:statuses|record-miss:field:statuses
record-miss:pending-max|record-miss:pending-max
backstop|backstop
first-seen|first-seen
write-readback|write-readback
none|none
|none
Backstop|none
backstop |none
event:pr:|none
event:pr:47a1|none
event::4711|none
record-miss:|none
record-miss:a b|none
backstop\\tx|none
backstop\\nx|none
$long|none
timer|none
EOF
eq "L2 no argument is none" "$(gh_reason_norm)" none

# ── L3: the shim's writer (source gh) ─────────────────────────────────────────
ledreset
GH_REASON=event:pr:9 gh_ledger_append gh GET repos/o/r/pulls/9 200 1
eq "L3 the shim row's source" "$(rows | cut -f12)" gh
eq "L3 the shim row's reason" "$(reasons)" "event:pr:9 "

# ── L4: one read per reason ────────────────────────────────────────────────────
ledreset
for r in event:pr:4711 record-miss:stale backstop first-seen write-readback; do
  GH_REASON="$r" gh_rest GET repos/o/r/pulls/2 > "$T/out"
done
eq "L4 each read writes its reason" "$(reasons)" "event:pr:4711 record-miss:stale backstop first-seen write-readback "

# ── L5: a refused read writes no row ───────────────────────────────────────────
ledreset
gh_rest GET repos/o/r/pulls/5 > "$T/out"   # persists remaining=4000 (reset 2000000000)
# The quota state file lives in the ledger dir: no ledreset here, count rows.
r0=$(nrows); c0=$(grep -c . "$T/gh-calls.txt")
GH_QUOTA_RESERVE=4500 GH_REASON=backstop GH_REST_OPTIONAL=1 gh_rest GET repos/o/r/pulls/5 > "$T/out"; rc=$?
eq "L5 the optional read under the reserve is refused" "$rc" 75
eq "L5 gh was not called" "$(grep -c . "$T/gh-calls.txt")" "$c0"
eq "L5 no ledger row" "$(nrows)" "$r0"

# ── P: the record seams ────────────────────────────────────────────────────────
# _jobs_req — a record store: $T/rec/<n>.json is the row; $T/jobs-down fails every call.
_jobs_req() {
  [ -f "$T/jobs-down" ] && return 1
  local n f
  case "$1 $2" in
    "GET /api/pr-records?repo="*"&number="*)
      n=${2##*number=}; n=${n%%&*}; f="$T/rec/$n.json"
      if [ -f "$f" ]; then jq -c '{row: ., age_s: 5}' "$f"; else echo '{"row":null,"age_s":null}'; fi ;;
    "PUT /api/pr-records") echo '{"row":{},"applied":[],"stale":[]}' ;;
    *) return 1 ;;
  esac
}
# shellcheck source=bin/lib/prr-shadow.sh
. "$DIR/bin/lib/prr-shadow.sh" || { echo "FAIL: could not source prr-shadow.sh"; exit 1; }
# shellcheck source=bin/lib/pr-record.sh
. "$DIR/bin/lib/pr-record.sh" || { echo "FAIL: could not source pr-record.sh"; exit 1; }
# shellcheck source=bin/lib/prr-ci-state.sh
. "$DIR/bin/lib/prr-ci-state.sh" || { echo "FAIL: could not source prr-ci-state.sh"; exit 1; }

# P1 — prr_read: a record-fn that misses with `stale`, a github-fn that reads GitHub.
t_record() { printf 'stale'; return 1; }
t_github() { gh_rest GET "repos/o/r/pulls/$2" > "$1"; }
t_norm() { cat "$1"; }
ledreset
GH_SOURCE=record prr_read p1 o/r#11 "$T/p1.out" t_record t_github t_norm 11; rc=$?
eq "P1 step record miss: rc 0" "$rc" 0
eq "P1 step record miss: record-miss:stale" "$(reasons)" "record-miss:stale "
ledreset
GH_SOURCE=shadow prr_read p1 o/r#12 "$T/p1.out" t_record t_github t_norm 12
eq "P1 step shadow, no caller reason: none" "$(reasons)" "none "

# P2 — pr_record_get
ledreset; rm -f "$T/rec/21.json"
pr_record_get o/r 21 state > "$T/out" 2>/dev/null
eq "P2 no record: record-miss:unknown" "$(reasons 'pulls/N$')" "record-miss:unknown "
echo '{"repo":"o/r","number":21,"state":"open","head_sha":"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"}' > "$T/rec/21.json"
ledreset
PR_RECORD_FRESH=1 pr_record_get o/r 21 state > "$T/out" 2>/dev/null
eq "P2 a forced-fresh read with no caller reason: record-miss:fresh" "$(reasons 'pulls/N$')" "record-miss:fresh "
ledreset
GH_REASON=backstop PR_RECORD_FRESH=1 pr_record_get o/r 21 state > "$T/out" 2>/dev/null
eq "P2 a forced-fresh read keeps the caller's reason" "$(reasons 'pulls/N$')" "backstop "

# P3 — pr_record_files
A=$(printf 'a%.0s' $(seq 40))
echo '{"repo":"o/r","number":31,"state":"open"}' > "$T/rec/31.json"
ledreset
pr_record_files o/r 31 "$A" "$T/files.out" 2>/dev/null
eq "P3 no file list for the head: first-seen" "$(reasons 'files$')" "first-seen "
ledreset; touch "$T/jobs-down"
pr_record_files o/r 31 "$A" "$T/files.out" 2>/dev/null
rm -f "$T/jobs-down"
eq "P3 an unreadable record: record-miss:unreadable" "$(reasons 'files$')" "record-miss:unreadable "

# P4 — prr_ci_state's missed-event guard
NOW=1795000000
HD=abcdef0123456789abcdef0123456789abcdef01
jq -nc --arg h "$HD" --arg at "$(date -u -d "@$((NOW - 960))" '+%Y-%m-%dT%H:%M:%SZ')" \
  '{repo:"o/r", number:41, state:"open", head_sha:$h, checks:{build:{status:"in_progress", conclusion:null, sha:$h, at:$at}}}' > "$T/rec/41.json"
ledreset
PRR_CI_NOW=$NOW prr_ci_state o/r 41 "$HD" > "$T/out" 2>/dev/null
eq "P4 the guard read: record-miss:pending-max" "$(reasons 'actions/runs')" "record-miss:pending-max "

# ── B1 ─────────────────────────────────────────────────────────────────────────
eq "B1 no real host was called" "$(grep -c . "$T/real-host.log")" 0

echo "gh-reason-ledger.bh-10352: $PASS passed, $FAIL failed"
[ "$FAIL" = 0 ]
