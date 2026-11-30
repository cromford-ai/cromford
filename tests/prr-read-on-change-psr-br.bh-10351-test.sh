#!/bin/bash
# tests/prr-read-on-change-psr-br.bh-10351-test.sh — BH-10351 (slice C1): in
# step record, lanes pr-state-reconcile and blocked-resolver read a PR from
# GitHub only after a change, and write each GitHub answer they had to read
# back into the PR record.
#
# PART R: the real bin/pr-state-reconcile.sh runs WHOLE (`tick`) in a scratch
# harness (the tests/pr-state-reconcile-record.bh-9937-test.sh rig). Stubbed:
#   * curl — the jobs worker, with a small PR-record STORE: PUT
#            /api/pr-records updates the row and the open list's head; POST
#            /api/pr-record-lists replaces the open list and stamps it fresh.
#   * gh   — GitHub. Every call is one line `<argv> reason=<GH_REASON>`.
#   R1-R3   a record list head that lags GitHub: tick 1 reads once and PUTs
#           the GitHub head; tick 2 (no wake) makes 0 reads; a failed read
#           PUTs nothing and marks nothing
#   R4-R6   a jobs-only skip (job_verdict 500) still marks; the next tick makes
#           0 reads; a thread skip does not mark
#   R7      GH_REASON per read: first-seen, backstop, record-miss:due-wake-pr
#   R8      the summary: due=wake:1,head:0,no-state:0,backstop:0,no-feed:0,off:0 quiet=9 step=record
#   R9-R11  a `stale` list miss: 1 whole REST list read and 1 POST; the next
#           tick is a list hit with 0 list reads; a failed list read POSTs
#           nothing; a list at the 1000-row cap POSTs nothing (seam)
#   R12-R13 the closed sweep's `unknown` miss: GitHub says merged -> 1 PUT
#           (state merged) and closed=1; the next tick has no candidate; rc 75
#           -> 0 PUTs
#   R14     a jobs skip together with a thread skip: no mark
#   R15     an empty open list (rc 0): POST
#   R16     step shadow: the GitHub calls of step off, 0 PUTs, 0 list POSTs
#   R17     a pr wake for #3 of 5 quiet PRs: exactly 1 read, pulls/3
#   R18     a list miss writes back the WHOLE list (all authors), and the lane
#           still acts on our authors only
#
# PART B: the real bin/blocked-resolver.sh lifted up to DONE_KEYS= (the
# tests/br-merged-record.bh-10350-test.sh rig), its modules and fragments, a
# stub gh_rest (logs `<m> <path> reason=<GH_REASON>`) and a stub _jobs_req
# with a record STORE (GET and PUT /api/pr-records).
#   B1-B10  brs_pr_record: the serve-rule table of the plan
#   B11     brs_pr_note -> brs_pr_record round trip
#   B12     record, before dispatch, a fresh open row: br_pr_state = open and
#           br_pr_field .head.ref = the ref, 0 GitHub calls
#   B13-B15 BR_READMEMO_LIVE=0, step shadow, _BRPF_GH=1: 1 GitHub call each
#   B16     no row: 1 call with reason record-miss:unknown, 1 PRR_MISS line,
#           1 PUT; the same call again: 0 calls
#   B17     a miss with GitHub rc 75: rc 75, UNVERIFIABLE, 0 PUTs; rc 44: rc
#           44, 0 PUTs
#   B18     a PR event: #7's record head changes, 3 PRs read: #7's new head,
#           0 GitHub calls
#   B19     _brpf_filter_ok: the accepted and refused filters
#   B20     a read under a close path (br_head_gate on the stack) stays live
#   B21     BR_OPT_OFF=bh-10351-pr-field-record: today's read
#
# No vendor is called (BH-7563). Fixture clocks only: PR_RECORD_NOW,
# PR_SNAPSHOT_WAKES_NOW (the wake mirror, BH-11082) and WAKE_BACKSTOP_NOW (the
# marks), all on NOW0; the record's age is the worker's age_s. The suite exports
# HARNESS_TEST_SANDBOX=1 itself, so the seams hold with or without the caller's.
# Run from anywhere: HARNESS_TEST_SANDBOX=1 bash tests/prr-read-on-change-psr-br.bh-10351-test.sh
set -uo pipefail
. "$(dirname "$0")/lib/scratch.sh" || exit 1
DIR=$(cd "$(dirname "$0")/.." && pwd)
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); }
bad() { FAIL=$((FAIL+1)); echo "FAIL: $1"; }
eq()  { if [ "$2" = "$3" ]; then ok; else bad "$1: got '$2', wanted '$3'"; fi; }
command -v jq >/dev/null || { echo "jq missing — skipping"; exit 0; }
unset GH_TOKEN

# The files under test, by rooted path.
FRAG="$DIR/bin/blocked-resolver.d/bh-10351-pr-field-record.sh"
SEAMB="$DIR/bin/lib/prr-shadow.d/blocked-resolver.sh"
SEAMP="$DIR/bin/lib/prr-shadow.d/pr-state-reconcile.sh"
LANE="$DIR/bin/pr-state-reconcile.sh"

# ============================================================================
# PART R — pr-state-reconcile
# ============================================================================
H="$T/h"; mkdir -p "$H/state" "$H/logs" "$T/fakebin" "$T/log" "$T/tmp"
for f in bin/pr-state-reconcile.sh bin/jobs-client.sh bin/lib/prr-shadow.sh bin/lib/prr-seen.sh \
         bin/lib/prr-shadow.d/pr-state-reconcile.sh bin/lib/prr-ci-state.sh bin/lib/wake-backstop.sh \
         bin/lib/pr-snapshot.sh bin/lib/pr-snapshot-wakes.sh bin/lib/gh-rest-list.sh; do
  [ -f "$DIR/$f" ] || { bad "$f does not exist"; continue; }
  scratch_install_closure "$f" "$H" >/dev/null || bad "scratch_install_closure $f"
done

R=example-org/cromford
RL=example-org/cromford
SD="$H/state/pr-snapshot/example-org_cromford"
SEEN="$H/state/prr-seen/pr-state-reconcile/example-org_cromford.tsv"
A=$(printf 'a%.0s' {1..40}); B=$(printf 'b%.0s' {1..40}); C=$(printf 'c%.0s' {1..40})

# THE WORKER. The record store: $T/rec-list.json (the open list answer) and
# $T/rec-row/<n>.json (one row answer). PUT and POST change them.
cat > "$T/fakebin/curl" <<EOF
#!/bin/bash
m=GET; body=""; url=""; prev=""
for a in "\$@"; do
  case "\$prev" in
    -X) m="\$a" ;;
    --data-binary|-d|--data) body="\$a" ;;
  esac
  case "\$a" in http*) url="\$a" ;; esac
  prev="\$a"
done
case "\$body" in @*) body=\$(cat "\${body#@}") ;; esac
p="\${url#https://jobs.test}"
printf '%s %s %s\n' "\$m" "\$p" "\$body" >> "$T/log/worker"
touch "$T/events.jsonl"
qp() { printf '%s' "\${p#*\?}" | tr '&' '\n' | sed -n "s/^\$1=//p" | head -1 | sed 's/%2F/\//g'; }
code=200; out='{}'
case "\$m \$p" in
  "POST /api/pr-state-events")
    if jq -e --argjson b "\$body" 'select(.repo == \$b.repo and .number == \$b.number and .since == \$b.since)' "$T/events.jsonl" 2>/dev/null | grep -q .; then
      out='{"recorded":false,"duplicate":true}'
    else
      printf '%s\n' "\$body" >> "$T/events.jsonl"; code=201; out='{"recorded":true,"duplicate":false}'
    fi ;;
  "GET /api/pr-state/gate?"*)
    r=\$(qp repo)
    out=\$(jq -sc --arg r "\$r" '[.[] | select(.repo == \$r)] | group_by(.number)
      | map(. as \$e | reduce ("head","draft","closed","held","hotfix","ci_green_sha","builder_approved_sha","lead_verdict_sha","lead_verdict_word") as \$f
          ({repo: \$r, number: \$e[0].number}; .[\$f] = ([\$e[] | .[\$f] | select(. != null)] | last)))
      | {rows: ., as_of: "now"}' "$T/events.jsonl") ;;
  "PUT /api/pr-records")
    printf '%s\n' "\$body" >> "$T/log/puts"
    n=\$(jq -r '.number' <<<"\$body")
    f="$T/rec-row/\$n.json"; [ -f "\$f" ] || echo '{"row":{"repo":"$RL","number":'"\$n"'},"age_s":0}' > "\$f"
    jq -c --argjson b "\$body" '.row += \$b.fields | .age_s = 0' "\$f" > "\$f.tmp" && mv "\$f.tmp" "\$f"
    if [ -n "\$(jq -r '.fields.head_sha // empty' <<<"\$body")" ]; then
      jq -c --argjson b "\$body" '.rows |= map(if .number == \$b.number then .head_sha = \$b.fields.head_sha else . end)' "$T/rec-list.json" > "$T/rec-list.tmp" \
        && mv "$T/rec-list.tmp" "$T/rec-list.json"
    fi
    out=\$(jq -c '{row: .row, applied: [], stale: []}' "\$f") ;;
  "POST /api/pr-record-lists")
    printf '%s\n' "\$body" >> "$T/log/lists"
    jq -c '{rows: [.rows[] | {number, head_sha: .fields.head_sha, base_ref: .fields.base_ref, draft: (if .fields.draft then 1 else 0 end),
            url: .fields.url, author: .fields.author, updated_at: .fields.pr_updated_at}],
            truncated: false, sync: {age_s: 5, synced_at: .at}, missing: null, unknown: 0}' <<<"\$body" > "$T/rec-list.json"
    out='{"written":1,"absent":0,"synced_at":"2026-11-28T00:00:00Z"}' ;;
  "GET /api/pr-records?"*"&number="*)
    n=\$(qp number)
    if [ -f "$T/rec-row/\$n.json" ]; then out=\$(cat "$T/rec-row/\$n.json"); else out='{"row":null,"age_s":null}'; fi ;;
  "GET /api/pr-records?"*"&state=open"*)
    if [ -f "$T/rec-list.json" ]; then out=\$(cat "$T/rec-list.json"); else code=404; out='{"error":"unknown endpoint"}'; fi ;;
  "GET /api/verdict?pr="*)
    if [ -e "$T/verdict500" ]; then code=500; out='{"error":"boom"}'; else code=404; out='{"error":"no job for this pr"}'; fi ;;
  "GET /api/verdicts?"*) out='{"standing":null,"rows":[],"truncated":false}' ;;
  *) code=404; out='{"error":"unknown endpoint","worker":"harness-jobs"}' ;;
esac
printf '%s\n%s' "\$out" "\$code"
EOF
# GITHUB. $T/prs.json is every open PR (all authors). The harness list
# (pulls?...) and the whole REST list (pulls -F page=<k>) both page it by 100.
cat > "$T/fakebin/gh" <<EOF
#!/bin/bash
printf '%s reason=%s\n' "\$*" "\${GH_REASON:-none}" >> "$T/log/gh"
pg() { local a="\$*" k=1; [[ "\$a" =~ (^|[^_])page=([0-9]+) ]] && k=\${BASH_REMATCH[2]}; jq -c ".[\$(( (k - 1) * 100 )):\$(( k * 100 ))]" "$T/prs.json"; }
case "\$*" in
  *"api rate_limit"*)
    echo '{"resources":{"core":{"remaining":5000,"limit":5000,"reset":2000000000},"graphql":{"remaining":5000,"limit":5000,"reset":2000000000}}}' ;;
  *"-X GET repos/$R/pulls?"*|*"-X GET repos/$R/pulls "*)
    if [ -e "$T/list500" ]; then printf 'HTTP/2 500\r\n\r\n{"message":"boom"}\n'; exit 0; fi
    printf 'HTTP/2 200\r\n\r\n'; pg "\$@" ;;
  *"-X GET repos/$R/pulls/"*)
    a="\$*"; n="\${a##*/pulls/}"; n="\${n%% *}"
    if [ -e "$T/pull500/\$n" ]; then printf 'HTTP/2 500\r\n\r\n{"message":"boom"}\n'
    elif [ -e "$T/merged/\$n" ]; then printf 'HTTP/2 200\r\n\r\n'; jq -nc --argjson n "\$n" --arg s "$C" '{number:\$n, state:"closed", merged_at:"2026-11-27T10:00:00Z", draft:false, head:{sha:\$s, ref:"ticket/x"}, base:{ref:"main"}, user:{login:"operator"}, html_url:("https://github.com/$R/pull/" + (\$n|tostring)), labels:[]}'
    elif [ -f "$T/head/\$n" ]; then printf 'HTTP/2 200\r\n\r\n'; jq -nc --argjson n "\$n" --arg s "\$(cat "$T/head/\$n")" '{number:\$n, state:"open", draft:false, head:{sha:\$s, ref:("ticket/bh-" + (\$n|tostring))}, base:{ref:"main"}, user:{login:"operator"}, html_url:("https://github.com/$R/pull/" + (\$n|tostring)), labels:[]}'
    else printf 'HTTP/2 404\r\n\r\n{"message":"Not Found"}\n'; fi ;;
  *"-X GET repos/$R/issues/"*"/comments"*)
    a="\$*"; n="\${a##*/issues/}"; n="\${n%%/*}"
    if [ -e "$T/comments500/\$n" ]; then printf 'HTTP/2 500\r\n\r\n{"message":"boom"}\n'
    else printf 'HTTP/2 200\r\n\r\n[]\n'; fi ;;
  *"actions/runs"*) echo '{"workflow_runs":[]}' ;;
  *"check-runs"*) echo '{"check_runs":[]}' ;;
  *) exit 1 ;;
esac
exit 0
EOF
chmod +x "$T/fakebin/curl" "$T/fakebin/gh"

NOW0=1795800000
export PATH="$T/fakebin:$PATH" HARNESS="$H" HARNESS_SECRET=test-secret JOBS_URL=https://jobs.test \
  JOBS_RETRIES=0 TMPDIR="$T/tmp" LANE_GATE_DISABLE=1 GH_ETAG=0 LEAD_REVIEW_AUTO_REPOS=$R \
  PR_STATE_RECONCILE_MAX_PER_SWEEP=30 PR_SNAPSHOT_TTL_S=600 HARNESS_TEST_SANDBOX=1 PR_RECORD_NOW="$NOW0" \
  PR_SNAPSHOT_WAKES_NOW="$NOW0" WAKE_BACKSTOP_NOW="$NOW0"
unset BOX_NAME JOBS_BOX HUB_BOX_NAME PR_SNAPSHOT GH_SOURCE GH_SOURCE_LANE PRR_SEEN_BACKSTOP_S WAKE_BACKSTOP GH_REASON

sha() { printf '%040x' "$1"; }
# pr <n> <head> [author] — an open PR on GitHub at <head>
pr() {
  jq -c --argjson n "$1" --arg h "$2" --arg u "${3:-operator}" '. + [{number:$n, html_url:("https://github.com/'"$R"'/pull/"+($n|tostring)),
    title:"t", draft:false, state:"open", user:{login:$u,type:"User"}, head:{sha:$h,ref:("ticket/bh-"+($n|tostring))}, base:{ref:"main"},
    labels:[], created_at:"2026-10-07T00:00:00Z", updated_at:"2026-10-07T00:00:00Z"}]' "$T/prs.json" > "$T/prs.tmp" && mv "$T/prs.tmp" "$T/prs.json"
  echo "$2" > "$T/head/$1"
}
# rec <n> <head> — the same PR in the record's open list
rec() {
  jq -c --argjson n "$1" --arg h "$2" '.rows += [{number:$n, head_sha:$h, base_ref:"main", draft:0,
    url:("https://github.com/'"$R"'/pull/"+($n|tostring)), updated_at:"2026-10-07T00:00:00Z"}]' "$T/rec-list.json" > "$T/rec.tmp" \
    && mv "$T/rec.tmp" "$T/rec-list.json"
}
rec_age() { jq -c --argjson a "$1" '.sync.age_s = $a' "$T/rec-list.json" > "$T/rec.tmp" && mv "$T/rec.tmp" "$T/rec-list.json"; }
SEEDN=0
seed() { SEEDN=$((SEEDN + 1)); jq -nc --arg r "$R" --argjson n "$1" --argjson f "$2" --arg s "seed-$SEEDN" \
  '{repo:$r, number:$n, state:"gate", since:$s, reason:"seed"} + $f' >> "$T/events.jsonl"; }
feed() {
  local r k y a now i=100
  now=$NOW0
  mkdir -p "$SD"
  printf '%s\t1\t1\t%s\n' "$now" "$((now - 7200))" > "$SD/wakes.state"
  echo 500 > "$SD/wakes.wm"; : > "$SD/changed.tsv"
  for r in "$@"; do
    IFS=: read -r k y a <<<"$r"; i=$((i + 1))
    printf '%s\t%s\t%s\t%s\n' "$k" "$y" "$i" "$((now - a))" >> "$SD/changed.tsv"
  done
}
backdate() {
  local now=$NOW0
  [ -f "$SEEN" ] || return 0
  awk -F'\t' -v OFS='\t' -v e="$((now - $1))" -v n="${2:-}" '(n == "" || $1 == n) { $2 = e } { print }' "$SEEN" > "$SEEN.tmp" && mv "$SEEN.tmp" "$SEEN"
}
reset() {
  rm -f "$T/log"/* "$T/events.jsonl" "$H/logs"/* "$T/rec-list.json" "$T/verdict500" "$T/list500"
  scratch_rm "$H/state"; mkdir -p "$H/state"
  for d in head merged pull500 comments500 rec-row; do scratch_rm "$T/$d"; mkdir -p "$T/$d"; done
  echo box-hub > "$H/state/box-name"
  echo '[]' > "$T/prs.json"; : > "$T/events.jsonl"
  echo '{"rows":[],"truncated":false,"sync":{"age_s":5,"synced_at":"2026-11-25T00:00:00Z"},"missing":null,"unknown":0}' > "$T/rec-list.json"
  feed
}
tick() { ( cd "$T" && bash "$H/bin/pr-state-reconcile.sh" tick ) > "$T/out" 2>&1; RC=$?; }
quietlogs() { rm -f "$T/log/gh" "$T/log/worker" "$T/log/puts" "$T/log/lists"; }
LOGF="$H/logs/pr-state-reconcile.log"
SHADOW="$H/logs/prr-shadow.log"
summ() { grep ' checked=' "$LOGF" 2>/dev/null | tail -1; }
recon_rows() { jq -sc '[.[] | select(.reason == "reconcile") | del(.repo, .state, .actor)]' "$T/events.jsonl"; }
GH_NOT_READS='api rate_limit|^auth token'
ghlines() { grep -vE "$GH_NOT_READS" "$T/log/gh" 2>/dev/null; }
ghreads() { ghlines | grep -c . ; }
pullreads() { ghlines | grep -cE "repos/$R/pulls/[0-9]+ "; }
listreads() { ghlines | grep -cE "repos/$R/pulls(\\?| )"; }
nputs() { [ -s "$T/log/puts" ] && grep -c . "$T/log/puts" || echo 0; }
nlists() { [ -s "$T/log/lists" ] && grep -c . "$T/log/lists" || echo 0; }
marked() { grep -q "^$1	" "$SEEN" 2>/dev/null; }

# ── R1-R2: a lagging record head: one read, one PUT, then quiet ──
reset; pr 1 "$B"; rec 1 "$A"
GH_SOURCE=record tick
eq "R1 rc" "$RC" 0
eq "R1 tick 1 pulls/<n> reads" "$(pullreads)" 1
eq "R1 tick 1 PUTs" "$(nputs)" 1
eq "R1 the PUT carries the GitHub head" "$(jq -r '.fields.head_sha' "$T/log/puts" 2>/dev/null)" "$B"
eq "R1 the PUT is source github at the read start" "$(jq -r '"\(.source) \(.at)"' "$T/log/puts" 2>/dev/null)" "github 2026-11-27T17:20:00Z"
backdate 600; quietlogs; GH_SOURCE=record tick
eq "R2 tick 2 (no wake) GitHub reads" "$(ghreads)" 0
summ | grep -q ' quiet=1 step=record$' && ok || bad "R2 the PR must be quiet: $(summ)"

# ── R3: the GitHub read fails: 0 PUTs, no mark ──
reset; pr 1 "$B"; rec 1 "$A"; touch "$T/pull500/1"
GH_SOURCE=record tick
eq "R3 PUTs after a failed read" "$(nputs)" 0
marked 1 && bad "R3 a failed read wrote a mark: $(cat "$SEEN")" || ok

# ── R4-R5: a jobs-only skip still marks; the next tick is quiet ──
reset; pr 2 "$(sha 2)"; rec 2 "$(sha 2)"; touch "$T/verdict500"
GH_SOURCE=record tick
grep -q 'the builder verdict is unreadable' "$LOGF" && ok || bad "R4 control: job_verdict must be unreadable: $(cat "$LOGF")"
marked 2 && ok || bad "R4 a jobs-only skip must still mark the PR: $(cat "$SEEN" 2>/dev/null) / $(summ)"
backdate 600; quietlogs; GH_SOURCE=record tick
eq "R5 next tick GitHub reads" "$(ghreads)" 0

# ── R6: a thread skip: no mark ──
reset; pr 3 "$(sha 3)"; rec 3 "$(sha 3)"; touch "$T/comments500/3"
GH_SOURCE=record tick
marked 3 && bad "R6 a thread skip wrote a mark: $(cat "$SEEN")" || ok

# ── R14: a jobs skip and a thread skip on one PR: no mark ──
reset; pr 3 "$(sha 3)"; rec 3 "$(sha 3)"; touch "$T/comments500/3" "$T/verdict500"
GH_SOURCE=record tick
marked 3 && bad "R14 a jobs + thread skip wrote a mark: $(cat "$SEEN")" || ok

# ── R7: the reason of each per-PR read ──
reset; pr 4 "$(sha 4)"; rec 4 "$(sha 4)"
GH_SOURCE=record tick
eq "R7 tick 1 reason" "$(ghlines | grep -E "pulls/4 " | sed 's/.* reason=//')" first-seen
backdate 2000; quietlogs; GH_SOURCE=record tick
eq "R7 backstop reason" "$(ghlines | grep -E "pulls/4 " | sed 's/.* reason=//')" backstop
backdate 600; feed "pr:4:300"; quietlogs; GH_SOURCE=record tick
eq "R7 pr wake reason" "$(ghlines | grep -E "pulls/4 " | sed 's/.* reason=//')" record-miss:due-wake-pr

# ── R8 + R17: 10 PRs, one pr wake on #3 ──
reset
for n in 1 2 3 4 5 6 7 8 9 10; do pr "$n" "$(sha "$n")"; rec "$n" "$(sha "$n")"; done
GH_SOURCE=record tick
summ | grep -q ' due=wake:0,head:0,no-state:10,backstop:0,no-feed:0,off:0 quiet=0 step=record$' && ok || bad "R8 tick 1 summary: $(summ)"
backdate 600; feed "pr:3:300"; quietlogs; GH_SOURCE=record tick
summ | grep -q ' due=wake:1,head:0,no-state:0,backstop:0,no-feed:0,off:0 quiet=9 step=record$' && ok || bad "R8 summary: $(summ)"
eq "R17 pulls reads after a pr wake on #3" "$(pullreads)" 1
eq "R17 the read is pulls/3" "$(ghlines | grep -oE "repos/$R/pulls/[0-9]+ " | tr -d ' ')" "repos/$R/pulls/3"

# ── R9-R10: a stale list miss: one whole list read, one POST, then a hit ──
reset
for n in 1 2 3 4 5 6 7; do pr "$n" "$(sha "$n")"; rec "$n" "$(sha "$n")"; done
rec_age 99999
GH_SOURCE=record tick
grep -q "PRR_MISS lane=pr-state-reconcile key=$R#open why=stale fallback=github" "$SHADOW" && ok || bad "R9 no stale miss: $(cat "$SHADOW" 2>/dev/null)"
eq "R9 GitHub list reads" "$(listreads)" 1
eq "R9 list POSTs" "$(nlists)" 1
eq "R9 the POST holds the 7 rows, at the read start" "$(jq -c '[(.rows | length), .at, .state]' "$T/log/lists" 2>/dev/null)" '[7,"2026-11-27T17:20:00Z","open"]'
backdate 600; quietlogs; GH_SOURCE=record tick
eq "R10 next tick list reads" "$(listreads)" 0
eq "R10 next tick GitHub reads" "$(ghreads)" 0

# ── R11: a failed list read: no POST ──
reset; pr 1 "$(sha 1)"; rec 1 "$(sha 1)"; rec_age 99999; touch "$T/list500"
GH_SOURCE=record tick
eq "R11 list POSTs after a failed list read" "$(nlists)" 0
grep -q 'the open PR list is unreadable' "$LOGF" && ok || bad "R11 the lane must skip the repo: $(cat "$LOGF")"

# ── R15: an empty open list: POST ──
reset; rec_age 99999
GH_SOURCE=record tick
eq "R15 an empty whole list POSTs" "$(nlists)" 1
eq "R15 the POST holds 0 rows" "$(jq -c '.rows | length' "$T/log/lists" 2>/dev/null)" 0

# ── R18: a list miss writes back every author; the lane acts on ours ──
reset; pr 1 "$(sha 1)"; pr 2 "$(sha 2)" someone-else; rec_age 99999
GH_SOURCE=record tick
eq "R18 the POST holds both authors" "$(jq -c '[.rows[].number] | sort' "$T/log/lists" 2>/dev/null)" '[1,2]'
summ | grep -q ' checked=1 ' && ok || bad "R18 the lane must check only our PR: $(summ)"

# ── R12: closed sweep, unknown miss, GitHub says merged ──
reset; pr 7 "$(sha 7)"; rec 7 "$(sha 7)"; seed 9 "{\"head\":\"$C\",\"closed\":0}"; touch "$T/merged/9"
GH_SOURCE=record tick
grep -q "PRR_MISS lane=pr-state-reconcile key=$R#9@state why=unknown fallback=github" "$SHADOW" && ok || bad "R12 no unknown miss: $(cat "$SHADOW" 2>/dev/null)"
eq "R12 the merged PR is PUT" "$(jq -sc '[.[] | select(.number == 9) | .fields.state]' "$T/log/puts" 2>/dev/null)" '["merged"]'
eq "R12 closed=1 on #9" "$(recon_rows | jq -c '[.[] | select(.number == 9) | .closed]')" "[1]"
quietlogs; GH_SOURCE=record tick
grep -q '/pulls/9 ' <<<"$(ghlines)" && bad "R12 the next tick read #9 again: $(ghlines)" || ok

# ── R13: closed sweep, unknown miss, GitHub rc 75: no PUT ──
reset; pr 7 "$(sha 7)"; rec 7 "$(sha 7)"; seed 9 "{\"head\":\"$C\",\"closed\":0}"; touch "$T/pull500/9"
GH_SOURCE=record tick
eq "R13 PUTs for #9 after rc 75" "$(cat "$T/log/puts" 2>/dev/null | jq -sc '[.[] | select(.number == 9)] | length')" 0

# ── R16: step shadow: the GitHub calls of step off, 0 PUTs, 0 POSTs ──
reset; pr 1 "$B"; rec 1 "$A"; rec_age 99999; seed 9 "{\"head\":\"$C\",\"closed\":0}"; touch "$T/merged/9"
GH_SOURCE=off tick
cp "$T/log/gh" "$T/gh.off"
reset; pr 1 "$B"; rec 1 "$A"; rec_age 99999; seed 9 "{\"head\":\"$C\",\"closed\":0}"; touch "$T/merged/9"
GH_SOURCE=shadow tick
eq "R16 shadow GitHub calls = off" "$(ghlines | sort | tr '\n' '|')" "$(grep -vE "$GH_NOT_READS" "$T/gh.off" | sort | tr '\n' '|')"
eq "R16 shadow PUTs" "$(nputs)" 0
eq "R16 shadow list POSTs" "$(nlists)" 0
[ -z "$(ghlines | grep -v ' reason=none$')" ] && ok || bad "R16 shadow must leave GH_REASON alone: $(ghlines)"
grep -q 'due=' <<<"$(summ)" && bad "R16 the due= field is step record only: $(summ)" || ok

# ── R11b: psr_list_note at the seam: a list at the 1000-row cap is not whole ──
SEAMP_RUN() {
  OUT=$(cd "$T" && HARNESS="$H" PRR_READ_AT=2026-11-28T00:00:00Z bash -c '
    . "$HARNESS/bin/jobs-client.sh" >/dev/null 2>&1; set +eu
    . "$HARNESS/bin/lib/prr-shadow.sh"; . "$HARNESS/bin/lib/prr-shadow.d/pr-state-reconcile.sh"
    '"$1" 2>"$T/seam.err"); RC=$?
}
quietlogs
jq -nc '[range(1000) | {number: (. + 1), head: {sha: "'"$A"'", ref: "x"}, base: {ref: "main"}, user: {login: "operator"}}]' > "$T/l1000.rest"
: > "$T/l1000"
SEAMP_RUN 'psr_list_note "$PWD/l1000" 0 stale '"$R"'; echo rc=$?'
eq "R11b a 1000-row list POSTs" "$(nlists)" 0
[ ! -e "$T/l1000.rest" ] && ok || bad "R11b the .rest file must be removed"
jq -nc '[range(3) | {number: (. + 1), head: {sha: "'"$A"'", ref: "x"}, base: {ref: "main"}, user: {login: "operator"}}]' > "$T/l3.rest"
quietlogs
SEAMP_RUN 'psr_list_note "$PWD/l3" 75 stale '"$R"'; echo rc=$?'
eq "R11c GitHub rc 75 POSTs" "$(nlists)" 0
jq -nc '[range(3) | {number: (. + 1), head: {sha: "'"$A"'", ref: "x"}, base: {ref: "main"}, user: {login: "operator"}}]' > "$T/l3.rest"
quietlogs
SEAMP_RUN 'psr_list_note "$PWD/l3" 0 stale '"$R"'; echo rc=$?'
eq "R11d a 3-row whole list POSTs once" "$(nlists)" 1

# ============================================================================
# PART B — blocked-resolver
# ============================================================================
BH="$T/bh"
mkdir -p "$BH/logs" "$BH/state" "$BH/flags" "$BH/locks" "$BH/env" "$BH/builds" "$T/btmp" "$T/brow" "$T/bfake"
cp -r "$DIR/bin" "$BH/" || exit 1
: > "$BH/env/global.env"
printf 'p1 o/r - - 2 box-p1 192.0.2.1\n' > "$BH/fleet.conf"
NOW=1795800000
HX7=$(printf '7%.0s' {1..40}); HX8=$(printf '8%.0s' {1..40}); HX9=$(printf '9%.0s' {1..40})

# THE JOBS STUB: $T/brow/<n>.json is the row answer of PR <n> (absent = no
# row); $T/bjobs-down fails every read. PUT /api/pr-records updates the row.
cat > "$BH/bin/jobs-client.sh" <<EOF
queue_put() { return 0; }
queue_done() { return 0; }
queue_list() { return 1; }
setting_get() { return 2; }
_jobs_req() {
  printf '%s %s\n' "\$1" "\$2" >> "$T/bjobs.txt"
  [ -e "$T/bjobs-down" ] && return 1
  case "\$1 \$2" in
    "GET /api/pr-records?repo=o/r&number="*)
      local n="\${2##*number=}"
      if [ -f "$T/brow/\$n.json" ]; then cat "$T/brow/\$n.json"; else echo '{"row":null,"age_s":null}'; fi
      return 0 ;;
    "PUT /api/pr-records")
      printf '%s\n' "\$3" >> "$T/bputs.txt"
      local n; n=\$(jq -r '.number' <<<"\$3")
      [ -f "$T/brow/\$n.json" ] || echo '{"row":{"repo":"o/r","number":'"\$n"'},"age_s":0}' > "$T/brow/\$n.json"
      jq -c --argjson b "\$3" '.row += \$b.fields | .age_s = 0' "$T/brow/\$n.json" > "$T/brow/\$n.tmp" && mv "$T/brow/\$n.tmp" "$T/brow/\$n.json"
      jq -c '{row: .row, applied: [], stale: []}' "$T/brow/\$n.json"
      return 0 ;;
  esac
  return 1
}
EOF
cat > "$T/bfake/gh" <<EOF
#!/bin/bash
printf '%s\n' "\$*" >> "$T/realgh.txt"
exit 1
EOF
chmod +x "$T/bfake/gh"
# gh_rest stub: pulls/<n> answers $T/bgh-<n>.json (absent = 404); $T/bgh-75
# makes every call a 503.
cat > "$T/bstubs.sh" <<EOF
gh_rest() {
  printf '%s %s reason=%s\n' "\$1" "\$2" "\${GH_REASON:-none}" >> "$T/bgh.txt"
  GH_REST_STATUS=200; GH_REST_REASON=
  [ -e "$T/bgh-75" ] && { GH_REST_STATUS=503; return 75; }
  case "\$2" in
    repos/o/r/pulls/*) [ -f "$T/bgh-\${2##*/}.json" ] || { GH_REST_STATUS=404; return 44; }
                       cat "$T/bgh-\${2##*/}.json" ;;
    *) GH_REST_STATUS=500; return 75 ;;
  esac
}
say() { printf '%s\n' "\$*" >> "$T/bsay.log"; }
EOF
awk '/^DONE_KEYS=/{exit} {print}' "$BH/bin/blocked-resolver.sh" > "$T/br-lib.sh"
[ -s "$T/br-lib.sh" ] || { echo "FAIL: could not lift the resolver's functions"; exit 1; }

# brow <n> <state> <head|null> [jq-edit] — one record row, fresh (age_s 60)
brow() {
  jq -nc --argjson n "$1" --arg s "$2" --arg h "$3" '{row: {repo: "o/r", number: $n, state: $s,
      head_sha: (if $h == "null" then null else $h end), head_ref: ("ticket/bh-" + ($n|tostring)), base_ref: "main",
      author: "operator", labels: ["hotfix"], draft: 0, merged_at: (if $s == "merged" then "2026-11-27T10:00:00Z" else null end),
      url: ("https://github.com/o/r/pull/" + ($n|tostring))}, age_s: 60}' | jq -c "${4:-.}" > "$T/brow/$1.json"
}
# bgh <n> <head> [state] — GitHub's pulls/<n>
bgh() {
  jq -nc --argjson n "$1" --arg h "$2" --arg s "${3:-open}" '{number: $n, state: $s, draft: false,
      merged_at: null, head: {sha: $h, ref: ("ticket/bh-" + ($n|tostring))}, base: {ref: "main"},
      user: {login: "operator"}, labels: [{name: "hotfix"}], html_url: ("https://github.com/o/r/pull/" + ($n|tostring))}' > "$T/bgh-$1.json"
}
breset() { rm -f "$T"/brow/* "$T"/bgh-*.json "$T/bgh-75" "$T/bjobs-down" "$T/bputs.txt"; }

# BSEAM <snippet> — the seam alone, with pr-record.sh and the jobs stub.
BSEAM() {
  : > "$T/bjobs.txt"
  OUT=$(cd "$T" && env -u GH_SOURCE -u GH_SOURCE_LANE HARNESS="$BH" TMPDIR="$T/btmp" T="$T" PR_RECORD_FIELD_MAX_AGE_S=3900 PR_RECORD_NOW="$NOW" bash -c '
      . "$HARNESS/bin/jobs-client.sh"
      . "$HARNESS/bin/lib/prr-shadow.sh" || exit 3
      prr_seam_load blocked-resolver || { echo noseam; exit 4; }
      '"$1" 2>"$T/bseam.err"); RC=$?
}
# BR <snippet> [VAR=val...] — the lifted resolver, then the stubs.
BR() {
  local code="$1"; shift
  : > "$T/bgh.txt"; : > "$T/bjobs.txt"; : > "$T/bsay.log"; rm -f "$BH/logs/prr-shadow.log" "$T/bputs.txt"
  OUT=$(cd "$T" && env -u GH_SOURCE -u GH_SOURCE_LANE -u BR_OPT_OFF -u BR_READMEMO_LIVE PATH="$T/bfake:$PATH" HARNESS="$BH" FLEET_CONF="$BH/fleet.conf" \
      TMPDIR="$T/btmp" T="$T" BRLIB="$T/br-lib.sh" GH_TOKEN="" PR_RECORD_FIELD_MAX_AGE_S=3900 PR_RECORD_NOW="$NOW" "$@" bash -c '
      set --; . "$BRLIB" >/dev/null 2>&1; . "$T/bstubs.sh"
      # The fragment wraps gh_rest when sourced (the driver sources it after
      # bin/lib/gh-rest.sh and the readmemo module): wrap the stub the same way.
      [ "${BRT_READMEMO:-0}" = 1 ] && . "$HARNESS/bin/lib/br/opt/readmemo.sh"
      case ",${BR_OPT_OFF:-}," in *,bh-10351-pr-field-record,*) ;; *) . "$HARNESS/bin/blocked-resolver.d/bh-10351-pr-field-record.sh" ;; esac
      '"$code" 2>"$T/br.err"); RC=$?
}
NGH()   { [ -s "$T/bgh.txt" ] && grep -c . "$T/bgh.txt" || echo 0; }
NBPUT() { [ -s "$T/bputs.txt" ] && grep -c . "$T/bputs.txt" || echo 0; }
NJGET() { grep -c '^GET /api/pr-records' "$T/bjobs.txt" 2>/dev/null; }

[ -f "$FRAG" ] && ok || bad "B0: $FRAG must exist"

# ── B1-B10: the serve rule ──
REC='brs_pr_record "$PWD/pr.json" o/r 7; echo "rc=$?"; cat "$PWD/pr.json" 2>/dev/null'
breset; brow 7 open "$HX7"; BSEAM "$REC"
grep -qx 'rc=0' <<<"$OUT" && ok || bad "B1 a fresh open row must be served: $OUT $(cat "$T/bseam.err")"
eq "B1 served fields" "$(tail -1 <<<"$OUT" | jq -c '[.number, .state, .merged_at, .head.sha == "'"$HX7"'", .head.ref, .base.ref, .user.login, .labels, .draft]' 2>/dev/null)" \
  '[7,"open",null,true,"ticket/bh-7","main","operator",[{"name":"hotfix"}],false]'
breset; brow 7 merged "$HX7" '.age_s = 999999'; BSEAM "$REC"
eq "B2 an old merged row is served as REST closed + merged_at" "$(tail -1 <<<"$OUT" | jq -c '[.state, .merged_at]' 2>/dev/null)" '["closed","2026-11-27T10:00:00Z"]'
miss() { # miss <id> <want-word> <state> <head> [jq-edit]
  breset; brow 7 "$3" "$4" "${5:-.}"; BSEAM "$REC"
  { grep -qx 'rc=1' <<<"$OUT" && [ "$(head -1 <<<"$OUT")" = "$2" ]; } && ok || bad "$1 want miss $2, got: $OUT"
}
miss B3  state:closed     closed "$HX7"
miss B4  stale            open   "$HX7" '.age_s = 99999'
miss B5  field:head_sha   open   null
miss B5b field:head_sha   open   abc123
miss B6  field:head_ref   open   "$HX7" '.row.head_ref = null'
miss B6b field:base_ref   open   "$HX7" '.row.base_ref = null'
miss B7  field:author     open   "$HX7" '.row.author = null'
miss B8  field:labels     open   "$HX7" '.row.labels = null'
miss B9  field:state      MERGED "$HX7"
miss B10 field:merged_at  merged "$HX7" '.row.merged_at = null'
breset; brow 7 open "$HX7" '.row.labels = []'; BSEAM "$REC"
eq "B8b an empty label list is served" "$(tail -1 <<<"$OUT" | jq -c '.labels' 2>/dev/null)" '[]'
breset; BSEAM "$REC"
eq "B10b no row" "$(head -1 <<<"$OUT")" unknown
breset; touch "$T/bjobs-down"; BSEAM "$REC"
eq "B10c a failed jobs read" "$(head -1 <<<"$OUT")" unreadable

# ── B11: the round trip ──
breset; bgh 7 "$HX8"; jq -c '.labels = [{name:"a"},{name:"b"}] | .user.login = "cromford[bot]"' "$T/bgh-7.json" > "$T/gh7.json"
BSEAM 'PRR_READ_AT=2026-11-28T00:00:00Z brs_pr_note "$PWD/gh7.json" 0 unknown o/r 7; brs_pr_record "$PWD/pr.json" o/r 7; echo "rc=$?"; brs_pr_norm "$PWD/pr.json"; brs_pr_norm "$PWD/gh7.json"; cat "$PWD/pr.json"'
eq "B11 round trip rc" "$(sed -n 1p <<<"$OUT")" rc=0
eq "B11 the norms match" "$(sed -n 2p <<<"$OUT")" "$(sed -n 3p <<<"$OUT")"
eq "B11 fields back" "$(sed -n 4p <<<"$OUT" | jq -c '[.head.sha == "'"$HX8"'", .head.ref, .base.ref, .user.login, [.labels[].name]]')" '[true,"ticket/bh-7","main","cromford[bot]",["a","b"]]'
eq "B11 the PUT is source github at the read start" "$(jq -c '[.source, .at]' "$T/bputs.txt")" '["github","2026-11-28T00:00:00Z"]'
breset; bgh 7 "$HX8"
BSEAM 'brs_pr_note "$PWD/bgh-7.json" 75 unknown o/r 7; brs_pr_note "$PWD/bgh-7.json" 44 unknown o/r 7; brs_pr_note "$PWD/bgh-7.json" 0 unknown o/r 8; echo done'
eq "B11b rc 75, rc 44 and a body of another PR PUT nothing" "$(NBPUT)" 0

# ── B12: record, before dispatch, a fresh open row: 0 GitHub calls ──
U7=https://github.com/o/r/pull/7
breset; brow 7 open "$HX7"; bgh 7 "$HX7"
BR "br_pr_state $U7; echo \" rc=\$?\"; br_pr_field $U7 .head.ref 'head branch'; echo \" rc=\$?\"" GH_SOURCE=record
eq "B12 answers" "$(tr '\n' '|' <<<"$OUT")" "open rc=0|ticket/bh-7 rc=0|"
eq "B12 GitHub calls" "$(NGH)" 0
eq "B12 no real gh" "$(cat "$T/realgh.txt" 2>/dev/null)" ""
# the hand-off and pr-hold filters, from the record
BR "br_pr_field $U7 '\"\\(if .state==\"closed\" and .merged_at!=null then \"merged\" else .state end) \\(.head.sha // \"\")\"' x; echo; br_pr_field $U7 '\"\\(.state // \"\") \\(any(.labels[]?; .name == \"hotfix\"))\"' y" GH_SOURCE=record
eq "B12b two-field filters" "$(tr '\n' '|' <<<"$OUT")" "open $HX7|open true|"
eq "B12b GitHub calls" "$(NGH)" 0

# ── B13-B15: the raw path ──
BR "br_pr_state $U7" GH_SOURCE=record BR_READMEMO_LIVE=0
{ [ "$OUT" = open ] && [ "$(NGH)" = 1 ]; } && ok || bad "B13 BR_READMEMO_LIVE=0 must read GitHub once: out=$OUT calls=$(NGH)"
BR "br_pr_state $U7" GH_SOURCE=shadow
{ [ "$OUT" = open ] && [ "$(NGH)" = 1 ] && [ "$(NJGET)" = 0 ]; } && ok || bad "B14 shadow must read GitHub once and the record 0 times: out=$OUT calls=$(NGH) jobs=$(NJGET)"
BR "_BRPF_GH=1 br_pr_state $U7" GH_SOURCE=record
{ [ "$OUT" = open ] && [ "$(NGH)" = 1 ]; } && ok || bad "B15 _BRPF_GH=1 must read GitHub once: out=$OUT calls=$(NGH)"
BR "br_pr_field $U7 .mergeable_state x" GH_SOURCE=record
eq "B15b a filter the record lacks reads GitHub" "$(NGH)" 1

# ── B16: a miss reads GitHub once, writes back, then hits ──
breset; bgh 7 "$HX8"
BR "br_pr_field $U7 .head.sha x" GH_SOURCE=record
eq "B16 answer" "$OUT" "$HX8"
eq "B16 GitHub calls" "$(NGH)" 1
eq "B16 the reason" "$(sed 's/.* reason=//' "$T/bgh.txt")" record-miss:unknown
grep -q "PRR_MISS lane=blocked-resolver key=o/r#7@pr why=unknown fallback=github" "$BH/logs/prr-shadow.log" && ok || bad "B16 no PRR_MISS line: $(cat "$BH/logs/prr-shadow.log" 2>/dev/null)"
eq "B16 PUTs" "$(NBPUT)" 1
BR "br_pr_field $U7 .head.sha x" GH_SOURCE=record
{ [ "$OUT" = "$HX8" ] && [ "$(NGH)" = 0 ]; } && ok || bad "B16 the call after the write-back must be a hit: out=$OUT calls=$(NGH)"

# ── B17: a miss with GitHub rc 75 / rc 44 ──
breset; touch "$T/bgh-75"
BR "br_pr_state $U7" GH_SOURCE=record
eq "B17 rc 75" "$RC" 75
grep -q "$U7: pr state UNVERIFIABLE (HTTP 503)" "$T/bsay.log" && ok || bad "B17 the say line: $(cat "$T/bsay.log")"
eq "B17 PUTs on rc 75" "$(NBPUT)" 0
breset
BR "br_pr_state $U7" GH_SOURCE=record
eq "B17b rc 44" "$RC" 44
eq "B17b PUTs on rc 44" "$(NBPUT)" 0

# ── B18: a PR event changes only that PR's answer ──
breset; brow 5 open "$HX7"; brow 6 open "$HX7"; brow 7 open "$HX7"
brow 7 open "$HX9"
BR 'for n in 5 6 7; do br_pr_field https://github.com/o/r/pull/$n .head.sha x; echo; done' GH_SOURCE=record
eq "B18 answers" "$(tr '\n' '|' <<<"$OUT")" "$HX7|$HX7|$HX9|"
eq "B18 GitHub calls" "$(NGH)" 0

# ── B19: the filter allow-list ──
BR 'for f in .head.ref .head.sha .base.ref .user.login '"'"'if .state=="closed" and .merged_at!=null then "merged" else .state end'"'"' '"'"'"\(.state // "") \(.head.sha // "")"'"'"' '"'"'"\(.state // "") \(any(.labels[]?; .name == "resolver-hold"))"'"'"' \
      .mergeable_state .title .body .head.repo.full_name "" '"'"'"\(.state // "") \(any(.labels[]?; .name == "a\"b"))"'"'"' ".head.sha | @sh"; do
      _brpf_filter_ok "$f" && echo y || echo n; done'
eq "B19 accepted/refused" "$(tr -d '\n' <<<"$OUT")" "yyyyyyynnnnnnn"

# ── B20: a read under a close path stays live ──
breset; brow 7 open "$HX7"; bgh 7 "$HX7"
BR "br_head_gate() { br_pr_field $U7 .head.sha x; }; br_head_gate" GH_SOURCE=record
eq "B20 a read under br_head_gate reads GitHub" "$(NGH)" 1

# ── B21: BR_OPT_OFF names the fragment: today's read ──
BR "br_pr_state $U7" GH_SOURCE=record BR_OPT_OFF=bh-10351-pr-field-record
{ [ "$OUT" = open ] && [ "$(NGH)" = 1 ]; } && ok || bad "B21 BR_OPT_OFF must restore the GitHub read: out=$OUT calls=$(NGH)"

# ── B22: the run's read memo — N reads of one PR before dispatch: 1 record GET ──
# Before the record path, the 2nd..Nth pulls/<n> read was a readmemo hit (0
# calls). The record path must keep that: one record GET a PR a run, and a
# dispatch-line drop (br_opt_readmemo_drop) makes the next read ask again.
MEMO='declare -F _br_memo_pr_dir >/dev/null || echo NOMEMO'
breset; brow 7 open "$HX7"
BR "$MEMO; br_pr_state $U7; echo; br_pr_field $U7 .head.ref x; echo; br_pr_field $U7 .user.login x; echo; br_pr_field $U7 .head.sha x; echo" GH_SOURCE=record BRT_READMEMO=1
eq "B22 answers" "$(tr '\n' '|' <<<"$OUT")" "open|ticket/bh-7|operator|$HX7|"
eq "B22 four reads of one PR: record GETs" "$(NJGET)" 1
eq "B22 GitHub calls" "$(NGH)" 0
BR "$MEMO; br_pr_field $U7 .head.sha x; echo; br_opt_readmemo_drop $U7; br_pr_field $U7 .head.sha x; echo" GH_SOURCE=record BRT_READMEMO=1
eq "B22b the dispatch-line drop: the next read asks the record again" "$(NJGET)" 2
breset; bgh 7 "$HX8"
BR "$MEMO; br_pr_field $U7 .head.sha x; echo; br_pr_field $U7 .head.ref x; echo" GH_SOURCE=record BRT_READMEMO=1
eq "B22c a miss: answers" "$(tr '\n' '|' <<<"$OUT")" "$HX8|ticket/bh-7|"
eq "B22c a miss: 1 GitHub read, then the memo" "$(NGH)/$(NJGET)" "1/1"
breset; brow 7 open "$HX7"
BR "$MEMO; br_pr_field $U7 .head.sha x; echo; br_pr_field $U7 .head.sha x; echo" GH_SOURCE=record BRT_READMEMO=1 BR_READMEMO_MAX_AGE_S=0
eq "B22d BR_READMEMO_MAX_AGE_S=0: no memo, a record GET a read" "$(NJGET)" 2

[ ! -s "$T/realgh.txt" ] && ok || bad "Z1 a real gh ran: $(cat "$T/realgh.txt")"

echo "prr-read-on-change-psr-br.bh-10351: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
