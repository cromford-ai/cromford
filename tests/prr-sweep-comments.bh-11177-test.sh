#!/bin/bash
# tests/prr-sweep-comments.bh-11177-test.sh — BH-11177 (rest of BH-10199):
# the `comments` step of the PR record sweep (bin/prr-sweep.sh sweep_repo).
# It reads GitHub's open issue list (PRs carry `comments`) and sends the PR
# counts to POST /api/issue-record-counts, which marks a record with a
# different stored count stale.
#
#   S1  2 PRs and 1 issue in the list: 1 POST with the 2 PRs and their counts
#       (the issue is not sent); 1 `PRR_SWEEP_COMMENTS repo= sent=2 stale=1
#       pages=1` line; the read carries state=open
#   S2  the step writes no ledger row, calls no lane-alert and leaves the
#       sweeps.tsv row and the per-repo log line as a sweep with the step off
#   S3  the list read fails (403): no POST, one log line, the sweep still
#       completes (1 sweeps.tsv row)
#   S4  PRR_SWEEP_COMMENT_PAGES=0: no list read, no POST
#   S5  150 PRs over 2 pages: 2 pages read, 2 POSTs of at most 100, sent=150;
#       with PRR_SWEEP_COMMENT_PAGES=1 only the 100 PRs read are sent; 10 PRs
#       and 400 plain issues with pages=3 read exactly 3 pages (the pager must
#       not read past the knob to find more PRs)
#   S6  the POST fails: one log line, no PRR_SWEEP_COMMENTS line, the sweep
#       still completes
#   S7  the knob: registry default 3, min 0, max 10
#
# The production entry point (bin/prr-sweep.sh project <p>) runs in a scratch
# harness. GitHub is a stub `gh` (gh_rest's transport) that logs each call;
# the jobs worker is a stub _jobs_req. No network, a fixture clock.
# Run: HARNESS_TEST_SANDBOX=1 bash tests/prr-sweep-comments.bh-11177-test.sh
set -uo pipefail
. "$(dirname "$0")/lib/scratch.sh" || exit 1
REPO=$(cd "$(dirname "$0")/.." && pwd)
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); }
bad() { FAIL=$((FAIL+1)); echo "FAIL: $1"; }
eq()  { if [ "$2" = "$3" ]; then ok; else bad "$1: want [$3] got [$2]"; fi; }
command -v jq >/dev/null || { echo "jq missing — skipping"; exit 0; }

"$REPO/bin/lanes-build.sh" --root "$REPO" --to "$T/lanes.json" >/dev/null 2>&1 && [ -s "$T/lanes.json" ] \
  || { echo "FAIL: bin/lanes-build.sh could not compose the registry"; echo "prr-sweep-comments.bh-11177: 0 passed, 1 failed"; exit 1; }

S="$T/h"; mkdir -p "$S/bin" "$S/env" "$S/logs" "$S/state" "$T/fakebin" "$T/tmp" "$T/gh"
scratch_install_closure bin/prr-sweep.sh "$S" >/dev/null || { echo "FAIL: closure install"; exit 1; }
# The suite sets its knobs in the environment, the way lane_env_apply exports them.
rm -f "$S/bin/lib/lane-gate.sh" "$S/bin/lib/wake-lanes.sh"
: > "$S/env/global.env"
echo local > "$S/state/box-name"
printf '#!/bin/bash\necho local\n' > "$S/bin/box-name.sh"
cat > "$S/bin/fleet-conf.sh" <<'EOF'
#!/bin/bash
case "$1" in --projects) echo c1; exit 0 ;; esac
case "$2" in repo) echo "o/$1" ;; *) echo - ;; esac
EOF
printf '#!/bin/bash\nprintf "%%s\\n" "$*" >> "%s/alerts.txt"\n' "$T" > "$S/bin/lane-alert.sh"
chmod +x "$S/bin/"*.sh

# The stub jobs worker: the PR record agrees with GitHub (no PR fix), and the
# count route answers from $T/counts.ans (absent = the request fails).
cat > "$S/bin/jobs-client.sh" <<EOF
_jobs_req() {
  local m="\$1" p="\$2" body="\${3:-}"
  printf '%s %s\n' "\$m" "\$p" >> "$T/jobs-calls.txt"
  case "\$m \$p" in
    "GET /api/pr-records?"*number=*) jq -c --arg n "\${p##*number=}" '{row: ([.[] | select((.number | tostring) == \$n) | {number, state: "open", draft: 0, title, head_ref: .head.ref, head_sha: .head.sha, base_ref: .base.ref, labels: [], checks: {}, statuses: {}}] | first), age_s: 10}' "$T/gh/pulls.json" ;;
    "GET /api/pr-records?"*state=open*) jq -c '{rows: [.[] | {number, state: "open", draft: 0, title, head_ref: .head.ref, head_sha: .head.sha, base_ref: .base.ref, labels: []}], truncated: false, missing: null, unknown: 0, sync: null}' "$T/gh/pulls.json" ;;
    "POST /api/pr-record-lists") echo '{"synced_at":"2026-12-01T08:00:00Z"}' ;;
    "POST /api/issue-record-counts")
      printf '%s\n' "\$body" >> "$T/counts.jsonl"
      [ -f "$T/counts.ans" ] || return 1
      jq -c --argjson b "\$body" '. + {sent: (\$b.items | length)}' "$T/counts.ans" ;;
    *) return 1 ;;
  esac
}
setting_get() { return 2; }
EOF

# The stub gh: `gh api -i -X GET <path> ...` from gh_rest.
cat > "$T/fakebin/gh" <<EOF
#!/bin/bash
printf '%s\n' "\$*" >> "$T/gh-calls.txt"
A="\$*"
case "\$A" in
  "api rate_limit"*) echo '{"resources":{"core":{"remaining":5000,"limit":5000,"reset":2000000000},"graphql":{"remaining":5000,"limit":5000,"reset":2000000000}}}'; exit 0 ;;
  "api -i -X GET "*) ;;
  *) exit 1 ;;
esac
p="\$5"; sub=\${p#repos/o/c1/}; sub=\${sub%%\?*}
pg=1; case "\$A" in *page=2*) pg=2 ;; *page=3*) pg=3 ;; esac
# out runs at the end of a pipe (a subshell): each pipe into it is followed by exit 0.
out() { printf 'HTTP/1.1 200 OK\r\n\r\n'; cat; exit 0; }
case "\$sub" in
  pulls) jq -c --argjson p "\$pg" '.[((\$p - 1) * 100):(\$p * 100)]' "$T/gh/pulls.json" | out; exit 0 ;;
  issues)
    [ -e "$T/gh/issues.fail" ] && { printf 'HTTP/1.1 403 Forbidden\r\n\r\n{"message":"Resource not accessible by integration"}'; exit 0; }
    jq -c --argjson p "\$pg" '.[((\$p - 1) * 100):(\$p * 100)]' "$T/gh/issues.json" | out; exit 0 ;;
  actions/runs) echo '{"total_count":0,"workflow_runs":[]}' | out; exit 0 ;;
  commits/*/status) echo '{"state":"success","statuses":[]}' | out; exit 0 ;;
esac
printf 'HTTP/1.1 404 Not Found\r\n\r\n{"message":"Not Found"}'
EOF
chmod +x "$T/fakebin/gh"

NOW=$(date -u -d '2026-12-01T08:00:00Z' +%s)
# seed <prs> <issues> — <prs> open PRs (each with n comments) and <issues> plain issues.
seed() {
  jq -nc --argjson c "$1" '[range(1; $c + 1) | {number: ., title: "PR \(.)", draft: false, state: "open", labels: [],
      updated_at: "2026-11-30T00:00:00Z", user: {login: "u"}, head: {ref: "t-\(.)", sha: (tostring | ("0" * (40 - length)) + .), repo: {full_name: "o/c1"}},
      base: {ref: "main", repo: {default_branch: "main", full_name: "o/c1"}}}]' > "$T/gh/pulls.json"
  jq -nc --argjson c "$1" --argjson i "$2" '[range(1; $c + 1) | {number: ., comments: ., updated_at: "2026-11-30T0\(. % 10):00:00Z", pull_request: {url: "u"}}]
      + [range(1; $i + 1) | {number: (5000 + .), comments: 7, updated_at: "2026-11-30T00:00:00Z"}]' > "$T/gh/issues.json"
}
fresh() { scratch_rm "$S/state"; mkdir -p "$S/state"; echo local > "$S/state/box-name"; : > "$S/logs/prr-shadow.log"; : > "$S/logs/prr-sweep.log"
  rm -f "$T/alerts.txt" "$T/counts.jsonl" "$T/gh/issues.fail"; echo '{"stale":[1],"skipped":0}' > "$T/counts.ans"; }
sweep() {
  : > "$T/gh-calls.txt"; : > "$T/jobs-calls.txt"
  ( cd "$T" && env -i PATH="$T/fakebin:$PATH" HOME="$T" HARNESS="$S" TMPDIR="$T/tmp" HARNESS_TEST_SANDBOX=1 \
      LANE_REGISTRY="$T/lanes.json" PRR_SWEEP_NOW="$NOW" "$@" bash "$S/bin/prr-sweep.sh" project c1 ) >/dev/null 2>"$T/err"; RC=$?
}
cnt() { if [ -r "$2" ]; then grep -c -- "$1" "$2" || true; else echo 0; fi; }

# ── S1 ──────────────────────────────────────────────────────────────────────
fresh; seed 2 1
sweep
eq "S1 rc" "$RC" 0
eq "S1 1 POST" "$(cnt . "$T/counts.jsonl")" 1
eq "S1 the POST carries the 2 PRs and their counts" "$(jq -c '[.repo, [.items[] | [.number, .comments, .updated_at]]]' "$T/counts.jsonl" 2>/dev/null)" \
  '["o/c1",[[1,1,"2026-11-30T01:00:00Z"],[2,2,"2026-11-30T02:00:00Z"]]]'
eq "S1 one PRR_SWEEP_COMMENTS line" "$(cnt 'PRR_SWEEP_COMMENTS repo=o/c1 sent=2 stale=1 pages=1$' "$S/logs/prr-sweep.log")" 1
eq "S1 1 issues read" "$(cnt 'repos/o/c1/issues ' "$T/gh-calls.txt")" 1
grep 'repos/o/c1/issues ' "$T/gh-calls.txt" | grep -q 'state=open' && ok || bad "S1 the issues read asks for state=open: $(grep issues "$T/gh-calls.txt")"
grep -q 'gh_calls=' "$S/logs/prr-sweep.log" && ok || bad "S1 the per-repo sweep line is written"
S1_LINE=$(grep -o 'open=.*' "$S/logs/prr-sweep.log" | grep 'gh_calls=')

# ── S2 ──────────────────────────────────────────────────────────────────────
eq "S2 no ledger row" "$(cnt . "$S/state/prr-sweep/fixes.tsv")" 0
eq "S2 no lane-alert call" "$(cnt . "$T/alerts.txt")" 0
eq "S2 1 sweeps.tsv row" "$(cnt . "$S/state/prr-sweep/sweeps.tsv")" 1
fresh; seed 2 1
sweep PRR_SWEEP_COMMENT_PAGES=0
OFF_LINE=$(grep -o 'open=.*' "$S/logs/prr-sweep.log" | grep 'gh_calls=')
eq "S2 the per-repo line: the step adds its 1 page to gh_calls only" "$(sed 's/gh_calls=[0-9]*//' <<<"$S1_LINE")" "$(sed 's/gh_calls=[0-9]*//' <<<"$OFF_LINE")"
eq "S2 gh_calls grows by the 1 page read" "$(( $(grep -o 'gh_calls=[0-9]*' <<<"$S1_LINE" | cut -d= -f2) - $(grep -o 'gh_calls=[0-9]*' <<<"$OFF_LINE" | cut -d= -f2) ))" 1

# ── S4 ──────────────────────────────────────────────────────────────────────
eq "S4 pages 0: no issues read" "$(cnt 'repos/o/c1/issues' "$T/gh-calls.txt")" 0
eq "S4 pages 0: no POST" "$(cnt . "$T/counts.jsonl")" 0
eq "S4 pages 0: no PRR_SWEEP_COMMENTS line" "$(cnt PRR_SWEEP_COMMENTS "$S/logs/prr-sweep.log")" 0

# ── S3 ──────────────────────────────────────────────────────────────────────
fresh; seed 2 1; : > "$T/gh/issues.fail"
sweep
eq "S3 rc" "$RC" 0
eq "S3 no POST" "$(cnt . "$T/counts.jsonl")" 0
eq "S3 one unreadable line" "$(cnt 'the open issue list is unreadable' "$S/logs/prr-sweep.log")" 1
eq "S3 no PRR_SWEEP_COMMENTS line" "$(cnt PRR_SWEEP_COMMENTS "$S/logs/prr-sweep.log")" 0
eq "S3 the sweep still completes" "$(cnt . "$S/state/prr-sweep/sweeps.tsv")" 1

# ── S5 ──────────────────────────────────────────────────────────────────────
fresh; seed 150 1
sweep
eq "S5 2 issues pages" "$(cnt 'repos/o/c1/issues ' "$T/gh-calls.txt")" 2
eq "S5 2 POSTs of at most 100" "$(jq -c '.items | length' "$T/counts.jsonl" 2>/dev/null | tr '\n' ' ')" "100 50 "
eq "S5 sent=150" "$(cnt 'PRR_SWEEP_COMMENTS repo=o/c1 sent=150 stale=2 pages=2$' "$S/logs/prr-sweep.log")" 1
fresh; seed 150 1
sweep PRR_SWEEP_COMMENT_PAGES=1
eq "S5 pages 1: 1 issues page" "$(cnt 'repos/o/c1/issues ' "$T/gh-calls.txt")" 1
eq "S5 pages 1: only the 100 PRs read are sent" "$(jq -s '[.[].items[].number] | [length, max]' -c "$T/counts.jsonl" 2>/dev/null)" "[100,100]"
fresh; seed 10 400
sweep
eq "S5 many plain issues: exactly 3 issues pages" "$(cnt 'repos/o/c1/issues ' "$T/gh-calls.txt")" 3
eq "S5 many plain issues: the 10 PRs sent, pages=3" "$(cnt 'PRR_SWEEP_COMMENTS repo=o/c1 sent=10 stale=1 pages=3$' "$S/logs/prr-sweep.log")" 1

# ── S6 ──────────────────────────────────────────────────────────────────────
fresh; seed 2 1; rm -f "$T/counts.ans"
sweep
eq "S6 rc" "$RC" 0
eq "S6 one failed-POST line" "$(cnt 'POST /api/issue-record-counts failed' "$S/logs/prr-sweep.log")" 1
eq "S6 no PRR_SWEEP_COMMENTS line" "$(cnt PRR_SWEEP_COMMENTS "$S/logs/prr-sweep.log")" 0
eq "S6 the sweep still completes" "$(cnt . "$S/state/prr-sweep/sweeps.tsv")" 1

# ── S7 ──────────────────────────────────────────────────────────────────────
eq "S7 the knob in the registry" "$(jq -c '.lanes[] | select(.id == "prr-sweep") | .knobs[] | select(.env == "PRR_SWEEP_COMMENT_PAGES") | [.default, .min, .max]' "$T/lanes.json" 2>/dev/null)" "[3,0,10]"

echo "prr-sweep-comments.bh-11177: $PASS passed, $FAIL failed"
[ "$FAIL" = 0 ]
