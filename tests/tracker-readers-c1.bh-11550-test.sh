#!/bin/bash
# tests/tracker-readers-c1.bh-11550-test.sh — BH-11550, slice C1 of #11526.
# Three lanes read the tracker through the seam (bin/lib/tracker.sh and its
# GitHub adapter bin/lib/tracker/github-issues.sh), not by a direct call:
#   bin/orphan-reconcile.sh   the board prefix (tracker_board_prefix) and the
#                             blocker read (or_blocker_read -> trk_gh_issue_raw)
#   bin/pipeline-health.sh    the starved block's board prefix and ph_sdl_list
#                             (trk_gh_label_open_page merge-queue)
#   bin/readiness-report.sh   the spec-trace list (trk_gh_label_open_page ai-build)
#
#   X1 the BH-7919 direct-call scan finds nothing in the three files
#   O1 orphan-reconcile, prefix "-": the GitHub path runs (the open-list read)
#   O2 prefix BD, or no fleet.conf row: exit 0, no gh call
#   O3 no bin/lib/tracker.sh: exit 0, one log line, no gh call
#   O4 or_blocker_read sends the one issue GET and prints its body; 404 is rc 44
#   O5 or_blocker_read with no adapter: rc 75, GH_REST_STATUS=000, no gh call
#   O6 the blocker loop calls or_blocker_read under cnr_retry
#   P1 the starved block reads the prefix through the seam: ts only
#   P2 an empty prefix for every project: no jobs read
#   P3 no bin/lib/tracker.sh: no jobs read, no page
#   P4 ph_sdl_list with no adapter: non-zero, no gh call
#   P5 ph_sdl_list sends the label-list GET and prints the body (no envelope)
#   R1 readiness-report reads the ai-build list through the adapter
#   R2 a 403 on that read is spec.trace unknown, never pass
#   R3 readiness-report with no adapter beside it: unknown, never an empty list
# gh is the shared fake (tests/lib/gh-rest-stub.bh-10688.sh): 0 network calls.
# hub-load: writes a stub bin/fleet-conf.sh into the scratch closures (O*, P*); the real hub never runs
# Run from anywhere: HARNESS_TEST_SANDBOX=1 bash tests/tracker-readers-c1.bh-11550-test.sh
set -uo pipefail
. "$(dirname "$0")/lib/scratch.sh" || exit 1
. "$(dirname "$0")/lib/gh-rest-stub.bh-10688.sh" || exit 1
SRC=$(cd "$(dirname "$0")/.." && pwd)
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); }
bad() { FAIL=$((FAIL+1)); echo "FAIL: $1"; }
command -v jq >/dev/null && command -v python3 >/dev/null || { echo "FAIL: jq/python3 missing"; exit 1; }
unset GH_TOKEN GH_ISSUES_REPO PROJECT KEY BUILD
mkdir -p "$T/fakebin"

# ---- X1: the direct-call scan (the awk of tests/tracker-direct-calls-ratchet.bh-7919-test.sh)
X1=$(for f in bin/orphan-reconcile.sh bin/pipeline-health.sh bin/readiness-report.sh; do
  awk -v rel="$f" '
    /^[[:space:]]*#/ { next }
    /(^|[^A-Za-z0-9_])board_prefix([^A-Za-z0-9_]|$)/ ||
    (/gh_rest|gh api|gh-rest-shim/ && /\/issues/) ||
    /(^|[^A-Za-z0-9_-])gh issue([^A-Za-z0-9_]|$)/ ||
    (/curl/ && (/\/tickets/ || /\/boards/)) { print rel "\t" $0 }
  ' "$SRC/$f"
done)
[ -z "$X1" ] && ok || bad "X1 a direct tracker call is left: $X1"

# ---- orphan-reconcile: a scratch harness with the script's own closure ----------
OH="$T/oh"; mkdir -p "$OH/bin" "$OH/prompts" "$OH/env" "$OH/logs"
( cd "$SRC" && scratch_install_closure bin/orphan-reconcile.sh "$OH" ) >/dev/null \
  || { echo "FAIL: install the orphan-reconcile closure"; exit 1; }
[ -f "$OH/bin/lib/tracker.sh" ] && [ -f "$OH/bin/lib/tracker/github-issues.sh" ] && ok \
  || bad "the orphan-reconcile closure carries bin/lib/tracker.sh and the GitHub adapter"
# fleet-conf stub: the prefix comes from $T/prefix (absent file = no row).
cat > "$OH/bin/fleet-conf.sh" <<'SH'
#!/bin/bash
case "$2" in
  board_prefix) cat "$PREFIX_FILE" 2>/dev/null ;;
  repo) echo o/r ;;
esac
exit 0
SH
chmod +x "$OH/bin/fleet-conf.sh"
echo 'setsid /root/harness/bin/run-build.sh ts <issue-number> TK-<issue-number> > x' > "$OH/prompts/ts.md"
ghfake_install "$T/fakebin/gh" --log "$T/gh.log"
ghfake_api "$T/fakebin/gh" GET 'repos/o/r/issues/7' --status 200 --json '{"number":7,"state":"closed","closed_at":"2026-01-01T00:00:00Z"}'
ghfake_api "$T/fakebin/gh" GET 'repos/o/r/issues/8' --status 404 --json '{"message":"Not Found"}'
ghfake_api "$T/fakebin/gh" GET 'repos/o/r/issues' --status 200 --json '[]'
ghfake_api "$T/fakebin/gh" GET 'repos/o/q/issues' --status 200 --json '[{"number":31,"pull_request":{},"labels":[{"name":"merge-queue"}]}]'
ghfake_route "$T/fakebin/gh" '*' --status 200 --json '[]'
orc() { # orc <prefix|-none-> — one orphan-reconcile run for project ts
  : > "$T/gh.log"; : > "$OH/logs/ts.log"
  if [ "$1" = -none- ]; then rm -f "$T/prefix"; else printf '%s\n' "$1" > "$T/prefix"; fi
  env HARNESS="$OH" PREFIX_FILE="$T/prefix" PATH="$T/fakebin:$PATH" bash "$OH/bin/orphan-reconcile.sh" ts >/dev/null 2>"$T/orc.err"
}
# O1
orc -; rc=$?
[ "$rc" = 0 ] && grep -q 'GET repos/o/r/issues ' "$T/gh.log" && ok \
  || bad "O1 prefix '-' reaches the GitHub open-list read: rc=$rc gh=$(cat "$T/gh.log") log=$(cat "$OH/logs/ts.log")"
grep -q 'tracker.sh is missing' "$OH/logs/ts.log" && bad "O1 the seam is there: no missing-seam line" || ok
# O2
orc BD; rc=$?
[ "$rc" = 0 ] && [ ! -s "$T/gh.log" ] && ok || bad "O2 prefix BD: exit 0 and no gh call: rc=$rc gh=$(cat "$T/gh.log")"
orc -none-; rc=$?
[ "$rc" = 0 ] && [ ! -s "$T/gh.log" ] && ok || bad "O2 no fleet.conf row: exit 0 and no gh call: rc=$rc gh=$(cat "$T/gh.log")"
# O3
mv "$OH/bin/lib/tracker.sh" "$T/tracker.sh.away"
orc -; rc=$?
[ "$rc" = 0 ] && [ ! -s "$T/gh.log" ] && ok || bad "O3 no seam: exit 0 and no gh call: rc=$rc gh=$(cat "$T/gh.log")"
grep -q 'reconcile: bin/lib/tracker.sh is missing — cannot read the board prefix, enqueued nothing' "$OH/logs/ts.log" && ok \
  || bad "O3 no seam: one log line names it: $(cat "$OH/logs/ts.log")"
mv "$T/tracker.sh.away" "$OH/bin/lib/tracker.sh"

# O4/O5: the blocker read, the block cut out of the script (as the lane runs it).
mkdir -p "$T/blk"
awk '/^# >>> blocker read/{f=1;next} /^# <<< blocker read/{exit} f' "$SRC/bin/orphan-reconcile.sh" > "$T/blk/or-blocker.sh"
grep -q '^or_blocker_read()' "$T/blk/or-blocker.sh" && ok || bad "O4 the blocker read block is in bin/orphan-reconcile.sh"
# blocker <harness> <num> — prints `rc=<rc> st=<GH_REST_STATUS>` then the body.
blocker() {
  : > "$T/gh.log"
  env HARNESS="$1" PATH="$T/fakebin:$PATH" bash -c '
    . "$0"; out=$(mktemp "$HARNESS/o.XXXXXX"); rc=0
    or_blocker_read o/r "$1" > "$out" || rc=$?
    printf "rc=%s st=%s\n" "$rc" "${GH_REST_STATUS:-}"; cat "$out"; rm -f "$out"' "$T/blk/or-blocker.sh" "$2" 2>/dev/null
}
# O4
OUT=$(blocker "$OH" 7)
[ "$(head -1 <<<"$OUT")" = "rc=0 st=200" ] && ok || bad "O4 issue 7: rc 0, status 200: $OUT"
[ "$(sed -n 2p <<<"$OUT" | jq -r '.closed_at' 2>/dev/null)" = "2026-01-01T00:00:00Z" ] && ok || bad "O4 issue 7: the body is printed: $OUT"
[ "$(grep -c . "$T/gh.log")" = 1 ] && grep -q '^api -i -X GET repos/o/r/issues/7$' "$T/gh.log" && ok \
  || bad "O4 exactly one GET of repos/o/r/issues/7: $(cat "$T/gh.log")"
OUT=$(blocker "$OH" 8)
[ "$(head -1 <<<"$OUT")" = "rc=44 st=404" ] && ok || bad "O4 issue 8 (404): rc 44: $OUT"
OUT=$(blocker "$OH" 'x7')
[ "$(head -1 <<<"$OUT")" = "rc=75 st=000" ] && [ ! -s "$T/gh.log" ] && ok || bad "O4 a bad number: rc 75, no call: $OUT gh=$(cat "$T/gh.log")"
# O5: a harness with no adapter (and none beside the block)
NOAD="$T/noad"; mkdir -p "$NOAD/bin/lib"
OUT=$(blocker "$NOAD" 7)
[ "$(head -1 <<<"$OUT")" = "rc=75 st=000" ] && ok || bad "O5 no adapter: rc 75, GH_REST_STATUS=000: $OUT"
[ ! -s "$T/gh.log" ] && ok || bad "O5 no adapter: no gh call: $(cat "$T/gh.log")"
# O6: the production loop calls it (D3: the absent case fails, it never passes)
L_NEW=$(grep -c 'cnr_retry "${CNR_RETRY_BUDGET_S:-}" or_blocker_read "$REPO" "$NUM" > "$TD/extra/blocker-$NUM.json"' "$SRC/bin/orphan-reconcile.sh")
L_OLD=$(grep -c 'gh_rest GET "repos/$REPO/issues/$NUM"' "$SRC/bin/orphan-reconcile.sh")
[ "$L_NEW" = 1 ] && [ "$L_OLD" = 0 ] && ok || bad "O6 the blocker loop calls or_blocker_read under cnr_retry: new=$L_NEW old=$L_OLD"

# ---- pipeline-health: the starved block ---------------------------------------
awk '/^# >>> starved project/{f=1;next} /^# <<< starved project/{exit} f' "$SRC/bin/pipeline-health.sh" > "$T/blk/starved.sh"
[ -s "$T/blk/starved.sh" ] && ok || bad "P1 the starved block is in bin/pipeline-health.sh"
PH="$T/ph"; mkdir -p "$PH/bin"
( cd "$SRC" && scratch_install_closure bin/lib/tracker.sh "$PH" ) >/dev/null || { echo "FAIL: install bin/lib/tracker.sh"; exit 1; }
cat > "$PH/bin/fleet-conf.sh" <<'SH'
#!/bin/bash
case "$1 $2" in
  "ts board_prefix") [ "${FIX_EMPTY:-}" = 1 ] || echo "-" ;;
  "bd board_prefix") [ "${FIX_EMPTY:-}" = 1 ] || echo "BD" ;;
  "ts repo") echo o/r ;; "bd repo") echo o/b ;;
esac
exit 0
SH
chmod +x "$PH/bin/fleet-conf.sh"
starved() { # starved [env...] — the block, with a jobs stub that records each read
  : > "$T/jobs.log"; : > "$T/alerts.txt"
  env HARNESS="$PH" T="$T" PATH="$T/fakebin:$PATH" "$@" bash -c '
    set -uo pipefail
    H="$HARNESS"; NOW=1765000000; PROJECTS="ts bd"
    gh_budget_low() { return 1; }
    alert() { printf "%s|%s|%s\n" "$1" "$2" "$3" >> "$T/alerts.txt"; }
    queue_list() { return 1; }
    _jobs_req() { printf "%s\n" "$2" >> "$T/jobs.log"; return 1; }
    . "$0"' "$T/blk/starved.sh" 2>"$T/starved.err"
}
# P1
starved
[ "$(cat "$T/jobs.log")" = "/api/jobs?project=ts&limit=100" ] && ok \
  || bad "P1 prefix '-' (ts) is read, BD (bd) is not: jobs=$(cat "$T/jobs.log") err=$(cat "$T/starved.err")"
# P2
starved FIX_EMPTY=1
[ ! -s "$T/jobs.log" ] && [ ! -s "$T/alerts.txt" ] && ok || bad "P2 an empty prefix is not issue-driven: jobs=$(cat "$T/jobs.log")"
# P3
mv "$PH/bin/lib/tracker.sh" "$T/tracker.sh.away"
starved
[ ! -s "$T/jobs.log" ] && [ ! -s "$T/alerts.txt" ] && ok \
  || bad "P3 no seam: no project is read and nothing pages: jobs=$(cat "$T/jobs.log") alerts=$(cat "$T/alerts.txt")"
mv "$T/tracker.sh.away" "$PH/bin/lib/tracker.sh"

# ---- pipeline-health: ph_sdl_list ---------------------------------------------
awk '/^ph_sdl_list\(\) \{/{f=1} f{print} f&&/^\}/{exit}' "$SRC/bin/pipeline-health.sh" > "$T/blk/sdl.sh"
grep -q '^ph_sdl_list()' "$T/blk/sdl.sh" && ok || bad "P4 ph_sdl_list is in bin/pipeline-health.sh"
SH_="$T/sh"; mkdir -p "$SH_/bin"
( cd "$SRC" && scratch_install_closure bin/lib/tracker/github-issues.sh "$SH_" ) >/dev/null || { echo "FAIL: install the adapter"; exit 1; }
sdl() { # sdl <harness> — prints `rc=<rc>` then ph_sdl_list's stdout
  : > "$T/gh.log"
  env HARNESS="$1" PATH="$T/fakebin:$PATH" bash -c '
    H="$HARNESS"; . "$0"; rc=0; out=$(ph_sdl_list o/q) || rc=$?
    printf "rc=%s\n%s\n" "$rc" "$out"' "$T/blk/sdl.sh" 2>/dev/null
}
# P4
OUT=$(sdl "$NOAD")
[ "$(head -1 <<<"$OUT")" != "rc=0" ] && [ ! -s "$T/gh.log" ] && ok || bad "P4 no adapter: non-zero and no gh call: $OUT gh=$(cat "$T/gh.log")"
# P5
OUT=$(sdl "$SH_")
[ "$(head -1 <<<"$OUT")" = "rc=0" ] && ok || bad "P5 rc 0: $OUT"
[ "$(sed -n 2p <<<"$OUT" | jq -r '.[0].number' 2>/dev/null)" = 31 ] && ok || bad "P5 the body is printed without the envelope: $OUT"
grep -qF 'GET repos/o/q/issues?labels=merge-queue&state=open&per_page=100' "$T/gh.log" && ok \
  || bad "P5 the label-list GET: $(cat "$T/gh.log")"

# ---- readiness-report: the spec-trace list ------------------------------------
REPO="$T/repo"; mkdir -p "$REPO"; cp -R "$SRC/tests/fixtures/readiness/b-ready/." "$REPO/"
mkdir -p "$REPO/spec"; printf '# spec fixture\n' > "$REPO/spec/prd.md"
git -C "$REPO" init -q
git -C "$REPO" remote add origin https://github.com/acme/x.git
mkdir -p "$T/rh" "$T/rgh" "$T/rbin"
ghfake_install "$T/rbin/gh" --log "$T/rgh.log"
ghfake_route "$T/rbin/gh" '*"issues?labels=ai-build&state=open"*' --status-file "${T}/rgh/st" 200 --cat-q "${T}/rgh/body"
ghfake_route "$T/rbin/gh" '*label*' --out ai-build
ghfake_route "$T/rbin/gh" '*"--jq .default_branch"*' --out main
ghfake_route "$T/rbin/gh" '*' --out '[]'
report() { # report <script> <out>
  : > "$T/rgh.log"
  env PATH="$T/rbin:$PATH" HARNESS="$T/rh" bash "$1" "$REPO" --no-run --json > "$T/$2.json" 2>"$T/$2.err"
}
st()  { jq -r '.checks[] | select(.id=="spec.trace") | .status' "$T/$1.json" 2>/dev/null; }
det() { jq -r '.checks[] | select(.id=="spec.trace") | .detail' "$T/$1.json" 2>/dev/null; }
# R1
echo 200 > "$T/rgh/st"; echo '[]' > "$T/rgh/body"
report "$SRC/bin/readiness-report.sh" r1
grep -qF 'GET repos/acme/x/issues?labels=ai-build&state=open&per_page=100' "$T/rgh.log" && ok \
  || bad "R1 the ai-build list goes through the adapter: $(cat "$T/rgh.log")"
[ -n "$(st r1)" ] && [ "$(st r1)" != unknown ] && ok || bad "R1 an array read is graded, not unknown: '$(st r1)': $(det r1)"
# R2
echo 403 > "$T/rgh/st"; echo '{"message":"API rate limit exceeded"}' > "$T/rgh/body"
report "$SRC/bin/readiness-report.sh" r2
[ "$(st r2)" = unknown ] && grep -q 'could not read' <<<"$(det r2)" && ok || bad "R2 a 403 is unknown: '$(st r2)': $(det r2)"
# R3: the script with its closure but no adapter beside it
RB="$T/rb"; mkdir -p "$RB/catalog"
( cd "$SRC" && scratch_install_closure bin/readiness-report.sh "$RB" ) >/dev/null || { echo "FAIL: install the readiness closure"; exit 1; }
cp "$SRC/catalog/readiness-levels.json" "$RB/catalog/"
scratch_rm "$RB/bin/lib/tracker" || { echo "FAIL: remove the adapter dir"; exit 1; }
echo 200 > "$T/rgh/st"; echo '[]' > "$T/rgh/body"
report "$RB/bin/readiness-report.sh" r3
[ "$(st r3)" = unknown ] && ok || bad "R3 no adapter: unknown, never an empty list: '$(st r3)': $(det r3)"
grep -q 'labels=ai-build' "$T/rgh.log" && bad "R3 no adapter: the list is not read: $(cat "$T/rgh.log")" || ok

echo "tracker-readers-c1.bh-11550: $PASS passed, $FAIL failed"
[ "$FAIL" = 0 ]
