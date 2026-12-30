#!/bin/bash
# tests/lead-part-review.bh-12040-test.sh — BH-12040: a finished part of a lead
# part review survives its machine. Drives the REAL bin/lead-review.sh tick
# against a scratch harness, with a fixture PR of 2 parts. Stubbed:
#   * curl  — the jobs worker. Artifacts are kept by (job, kind) and the detail
#     is cut at 4000 as worker/jobs/src/routes/job-artifacts.js does; each run
#     gets its own job id (setup's third argument)
#   * gh    — pulls/<n>; can fail the next N reads, and logs the token of each
#   * bin/agent-call.sh — answers $T/answers/<k>, keeps a per-fp paid mark
#   * bin/lane-alert.sh — records each alert line
#
#   R0  the lib alone: a cut ledger row, no local file, the text in the job
#       artifacts: ok BLOCK, no call
#   S1  two parts over 4000 characters: the pieces of each part join to the full
#       text, each stored detail parses, no piece is over 4000 units
#   S1b quotes, a tab, a backslash and an emoji come back byte for byte
#   S1c the first put of a piece fails and the second lands: whole
#   S1d a scrub that fails stores no artifact and logs one line
#   S2  a second run, a new job, no local files: 0 calls, the same verdict, the
#       late finding is in the report
#   S3  the table "use a stored part": yes rows end with the verdict, no rows end
#       lost with no verdict and 0 calls. Two no rows go through the whole lane
#       (failed, detail part-lost...), the table through lpr_run on the same files
#   S3b the artifact read answers 500, or an answer that is not a JSON object:
#       a release, no result
#   H1  the head is unreadable once after the last part: done, and the second
#       read uses the token that the live file holds by then
#   H2  it stays unreadable: release after LEAD_REVIEW_PART_HEAD_READS reads; the
#       next run makes 0 calls and ends with the verdict
#   H3  the head moved on the second read: superseded, no verdict
#   L1  part 1 is a stored BLOCK, part 2 is lost: the detail names part 1 and its
#       finding in the first 300 characters; one alert with the same text
#   L2  part 1 is lost, part 2 is a stored BLOCK: the detail names part 2
#   L2b the lost part itself is a BLOCK in the ledger: its cut text is named
#   L3  the lib alone: a long finding list stays at or under 3900 units and still
#       names every other part; a part with no readable row is `unknown`; a
#       BLOCK with no finding line says so
#   V1  every curl went to jobs.test (no vendor call)
# Run from anywhere: HARNESS_TEST_SANDBOX=1 bash tests/lead-part-review.bh-12040-test.sh
# hub-load: installs the closure of bin/jobs-client.sh into scratch roots; curl is a fake, no hub script runs against a hub
set -uo pipefail
. "$(dirname "$0")/lib/scratch.sh" || exit 1
SRC=$(cd "$(dirname "$0")/.." && pwd)
# The sections share no file, so they run side by side, each in its own scratch tree.
if [ -z "${BH12040_SECTION:-}" ]; then
  frc=0; pids=()
  for s in store head lost; do BH12040_SECTION=$s bash "${BASH_SOURCE[0]}" > "$T/$s.out" 2>&1 & pids+=($!); done
  for p in "${pids[@]}"; do wait "$p" || frc=1; done
  cat "$T"/*.out; exit "$frc"
fi
SECTION="$BH12040_SECTION"
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); }
bad() { FAIL=$((FAIL+1)); echo "FAIL: $1"; }
command -v jq >/dev/null || { echo "jq missing — skipping"; exit 0; }
command -v flock >/dev/null || { echo "FAIL: flock missing"; exit 1; }
export GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@example.invalid GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@example.invalid
export GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=/dev/null
export LEAD_REVIEW_MAX_PER_PR_DAY=200
unset AGENT_CALL_FP AGENT_CALL_GUARD_STAGE LEAD_REVIEW_MAX_PER_TICK LEAD_REVIEW_DIFF_MAX_BYTES PLAN_CONTEXT_HOTSPOT_TOP \
  LEAD_REVIEW_PART_REVIEW_ENABLED LEAD_REVIEW_PART_MAX LEAD_REVIEW_PART_BYTES LEAD_REVIEW_DEADLINE_S LEAD_REVIEW_REVIEWER_MAX_S \
  LEAD_REVIEW_PART_HEAD_READS LEAD_REVIEW_PART_HEAD_BACKOFF_S LEAD_REVIEW_REPORT_PUSH_ATTEMPTS LEAD_REVIEW_REPORT_PUSH_BACKOFF_S
LIB="$SRC/bin/lib/lead-part-review.sh"

if [ "$SECTION" = lost ]; then
# ── R0: the lib alone, the reproduction of the ticket ──
(
  H="$T/r0"; mkdir -p "$H"; S=1111111111111111111111111111111111111111; SECONDS=0; DEADLINE=3600; MODE=one
  . "$LIB"; log() { echo "log: $*"; }
  gh_rest() { printf '{"state":"open","head":{"sha":"%s"}}' "$S"; }
  lead_fp() { echo "fp~$4"; }; lr_guard_spent() { echo 1/1; }
  lr_verdict() { sed -n 's/^VERDICT: //p' "$1" | tail -n 1; }
  job_ledger_row() { jq -nc '{status:"BLOCK",detail:({job:"job-1",truncated:true,body:"cut"}|tojson)}'; }
  _jobs_req() { echo "$*" >> "$H/asked"; jq -nc '{artifacts:[{artifact_kind:"lead_review_part_p1of1",detail:({part:1,of:1,pfp:"abcd1234",seq:1,chunks:1,body:"Findings\n- [BLOCK wrong-data] late\n\nVERDICT: BLOCK\n"}|tojson)}]}'; }
  LPR_N=1; LPR_PFP=abcd1234; LPR_TSV="$H/tsv"; printf '1\t0\t10\ta.sh\n' > "$LPR_TSV"
  lpr_run p o/r 5 "$S" m "$H/c" "$H/wt" job-2 k lr-1
  echo "LPR_RC=$LPR_RC verdict=$LPR_VERDICT asked=$(cat "$H/asked" 2>/dev/null)"
) > "$T/r0.out" 2>&1
grep -qx 'LPR_RC=ok verdict=BLOCK asked=GET /api/jobs/job-1/artifacts' "$T/r0.out" && ok || bad "R0 $(cat "$T/r0.out")"
fi

# ── the scratch harness ──
HB="$T/h"; mkdir -p "$HB/bin" "$HB/prompts" "$HB/catalog/lanes.d" "$HB/state" "$T/repos" "$T/tmp" "$T/fakebin" "$T/log"
scratch_install_closure bin/lead-review.sh "$HB" >/dev/null || bad "closure of bin/lead-review.sh"
scratch_install_closure bin/jobs-client.sh "$HB" >/dev/null || bad "closure of bin/jobs-client.sh"
scratch_install_closure bin/transcript-scrub.sh "$HB" >/dev/null || bad "closure of bin/transcript-scrub.sh"
cp "$SRC/bin/box-for.sh" "$SRC/bin/fleet-conf.sh" "$HB/bin/"
cp "$SRC/catalog/lanes.d/_lib.json" "$SRC/catalog/lanes.d/_lib.lead-delta.json" "$HB/catalog/lanes.d/"
cp "$SRC/prompts/lead-review.md" "$SRC/prompts/lead-review-checklist.md" "$HB/prompts/"
echo box-demo > "$HB/state/box-name"
printf 'cromford example-org/cromford https://bh.test /api/board 1 box-demo\n' > "$HB/fleet.conf"
cat > "$HB/bin/agent-call.sh" <<EOF
#!/bin/bash
fp="\${AGENT_CALL_FP:-}"; led="$T/paid/\$(printf '%s' "\$fp" | tr -c 'A-Za-z0-9' '_')"
[ -n "\$fp" ] && [ -e "\$led" ] && exit 74
k=\$(sed -n 's/^This is part \([0-9]*\) of \([0-9]*\) of .*/\1/p' "\${6#@}" | head -n 1); k="\${k:-0}"
echo "\$k" >> "$T/log/agent-count"
mkdir -p "$T/paid"; : > "\$led"
if [ -f "$T/answers/\$k" ]; then cp "$T/answers/\$k" "\$5"; else printf 'Findings\n- none\n\nVERDICT: MERGE\n' > "\$5"; fi
[ "\$k" = 2 ] && [ -f "$T/fail.after2" ] && cp "$T/fail.after2" "$T/failheads"
exit 0
EOF
cat > "$HB/bin/lane-alert.sh" <<EOF
#!/bin/bash
printf '%s\n' "\$*" >> "$T/log/alerts"
EOF
chmod +x "$HB/bin/agent-call.sh" "$HB/bin/lane-alert.sh"

fill() { mkdir -p "$(dirname "$1")"; awk -v n="$2" 'BEGIN { l = 0; while (l < n) { s = sprintf("row %07d filler\n", l); printf "%s", s; l += length(s) } }' > "$1"; }
O="$T/origin.git"; W="$T/work"
git init -q --bare -b main "$O"; git init -q -b main "$W"
printf '# cromford fixture\n' > "$W/CLAUDE.md"
git -C "$W" add -A; git -C "$W" commit -qm base; git -C "$W" push -q "$O" main
git -C "$W" checkout -q -B pr51 main; fill "$W/bin/u1.sh" 38000; fill "$W/bin/u2.sh" 38000
git -C "$W" add -A; git -C "$W" commit -qm "pr 51"; git -C "$W" push -q -f "$O" HEAD:refs/pull/51/head
SHA=$(git -C "$W" rev-parse HEAD)
git clone -q "$O" "$T/repos/cromford"

cat > "$T/fakebin/curl" <<EOF
#!/bin/bash
m=GET; body=""; url=""; prev=""
for a in "\$@"; do
  case "\$prev" in -X) m="\$a" ;; --data-binary|-d|--data) body="\$a" ;; esac
  case "\$a" in http*) url="\$a" ;; esac
  prev="\$a"
done
case "\$body" in @*) body=\$(cat "\${body#@}") ;; esac
case "\$url" in https://jobs.test/*) ;; *) echo "\$url" >> "$T/log/vendor"; printf '{}\n599'; exit 0 ;; esac
p="\${url#https://jobs.test}"
dec() { local s="\${1//+/ }"; printf '%b' "\${s//%/\\\\x}"; }
( flock 9; printf '%s %s %s\n' "\$m" "\$p" "\$body" >> "$T/log/worker" ) 9>"$T/worker.lock"
code=200; out='{}'
case "\$m \$p" in
  "GET /api/conflict-hotspots"*) out='{"hotspots":[],"run":null,"total":0,"limit":10,"truncated":false}' ;;
  "GET /api/lead-reviews"*) out=\$(cat "$T/requests.json") ;;
  "POST /api/jobs") out="{\"job\":{\"id\":\"\$(cat "$T/jobid")\"}}" ;;
  "GET /api/model-routes/"*) out='{"ladder":[{"position":0,"model":"stub-model","runner":"claude"}],"source":"hub"}' ;;
  "GET /api/call-guard?"*)
    f=\$(dec "\$(printf '%s' "\$p" | sed -n 's/.*[?&]fp=\([^&]*\).*/\1/p')")
    if [ -e "$T/paid/\$(printf '%s' "\$f" | tr -c 'A-Za-z0-9' '_')" ]; then
      out=\$(jq -nc --arg f "\$f" '{rows:[{project:"cromford",stage:"lead-head",fp:\$f,paid:1,refused:0}],hours:24}')
    else out='{"rows":[],"hours":24}'; fi ;;
  "GET /api/ledger?"*)
    k=\$(dec "\$(printf '%s' "\$p" | sed -n 's/.*[?&]key=\([^&]*\).*/\1/p')")
    kind=\$(dec "\$(printf '%s' "\$p" | sed -n 's/.*[?&]kind=\([^&]*\).*/\1/p')")
    lf="$T/ledger/\$kind.\$(printf '%s' "\$k" | tr -c 'A-Za-z0-9' '_')"
    if [ -f "\$lf" ]; then out=\$(jq -c '{ledger:.}' "\$lf"); else code=404; out='{"error":"not found"}'; fi ;;
  "PUT /api/ledger")
    mkdir -p "$T/ledger"
    kind=\$(jq -r .kind <<<"\$body"); k=\$(jq -r .key <<<"\$body")
    jq -c '{status, detail}' <<<"\$body" > "$T/ledger/\$kind.\$(printf '%s' "\$k" | tr -c 'A-Za-z0-9' '_')" ;;
  "PUT /api/jobs/"*"/artifacts")
    j="\${p#/api/jobs/}"; j="\${j%/artifacts}"; kind=\$(jq -r .artifact_kind <<<"\$body")
    if [ "\$kind" = "\$(cat "$T/putfail" 2>/dev/null)" ]; then rm -f "$T/putfail"; code=500; out='{"error":"boom"}'
    else mkdir -p "$T/arts/\$j"
      jq -c '{artifact_kind, artifact_ref, detail: (if .detail == null then null else .detail[0:4000] end)}' <<<"\$body" > "$T/arts/\$j/\$kind"
    fi ;;
  "GET /api/jobs/"*"/artifacts")
    j="\${p#/api/jobs/}"; j="\${j%/artifacts}"
    if [ -f "$T/arts.answer" ]; then code=\$(head -n 1 "$T/arts.answer"); out=\$(tail -n +2 "$T/arts.answer")
    elif ls "$T/arts/\$j/"* >/dev/null 2>&1; then out=\$(cat "$T/arts/\$j/"* | jq -sc '{artifacts:.}')
    else out='{"artifacts":[]}'; fi ;;
esac
printf '%s\n%s' "\$out" "\$code"
EOF
cat > "$T/fakebin/gh" <<EOF
#!/bin/bash
case "\$*" in
  *"-X GET repos/"*"/pulls/"*)
    n=\$(cat "$T/failheads" 2>/dev/null || echo 0)
    [ -f "$T/log/agent-count" ] && echo "\${GH_TOKEN:-none}" >> "$T/log/gh-tokens"
    if [ "\$n" -gt 0 ]; then
      echo \$((n - 1)) > "$T/failheads"
      [ -f "$T/token.next" ] && cp "$T/token.next" "$T/gh-token"
      [ -f "$T/head.next" ] && cp "$T/head.next" "$T/livehead"
      printf 'HTTP/2 401\r\n\r\n{"message":"Bad credentials"}'; exit 1
    fi
    printf 'HTTP/2 200\r\n\r\n'
    jq -nc --arg s "\$(cat "$T/livehead")" '{state:"open",head:{sha:\$s},base:{ref:"main"},title:"t",body:"b"}' ;;
esac
exit 0
EOF
chmod +x "$T/fakebin/curl" "$T/fakebin/gh"

LLOG="$HB/logs/lead-review.log"
# setup <job-id> [keep] — a new machine: no local files, its own job id. keep =
# the ledger, the artifacts and the paid marks of the runs before stay.
setup() {
  rm -f "$T/log"/* "$LLOG" "$T"/putfail "$T"/arts.answer "$T"/failheads "$T"/fail.after2 "$T"/token.next "$T"/head.next "$T/gh-token"
  [ "${2:-}" = keep ] || rm -rf "$T/ledger" "$T/paid" "$T/arts" "$T/answers"
  mkdir -p "$T/answers"; scratch_rm "$HB/state/lead-reviews"
  echo "$1" > "$T/jobid"; echo "$SHA" > "$T/livehead"
  jq -nc --arg s "$SHA" '{requests:[{id:"lr-1",repo:"example-org/cromford",pr:51,head_sha:$s,
    scope_notes:"n",prior_verdict_ref:"v",status:"requested"}],truncated:false}' > "$T/requests.json"
}
tick() {
  ( cd "$T" && PATH="$T/fakebin:$PATH" HARNESS="$HB" HARNESS_SECRET=fixture-secret JOBS_URL=https://jobs.test \
      JOBS_RETRIES=0 JOBS_BEAT_SECS=1 TMPDIR="$T/tmp" REPOS_ROOT="$T/repos" FLEET_CONF="$HB/fleet.conf" \
      LANE_GATE_DISABLE=1 GH_ETAG=0 LEAD_REVIEW_DIFF_MAX_BYTES=76000 LEAD_REVIEW_REPORT_PUSH_BACKOFF_S=0 \
      LEAD_REVIEW_PART_HEAD_BACKOFF_S=0 env "$@" bash "$HB/bin/lead-review.sh" tick ) > "$T/out" 2>&1
}
agents() { [ -f "$T/log/agent-count" ] && wc -l < "$T/log/agent-count" | tr -d ' ' || echo 0; }
result() { grep '^POST /api/lead-reviews/lr-1/result ' "$T/log/worker" 2>/dev/null | tail -n 1 | cut -d' ' -f3-; }
released() { [ -z "$(result)" ] && grep -q '^POST /api/lead-reviews/lr-1/release ' "$T/log/worker"; }
REP="$HB/state/lead-reviews/lr-51-${SHA:0:12}.md"
# joined <job> <k> — the stored pieces of part k, joined in seq order
joined() { cat "$T/arts/$1/lead_review_part_p$2of2"* 2>/dev/null | jq -sj 'map(.detail | fromjson) | sort_by(.seq) | map(.body) | join("")'; }
# u16 <file of json rows> — the largest detail in UTF-16 units
u16max() { cat "$T/arts/$1/lead_review_part_p"* | jq -s 'map(.detail | explode | map(if . > 65535 then 2 else 1 end) | add) | max'; }
# long <k> <n> <verdict> — an answer of n notes with one late finding on a BLOCK
long() {
  { printf 'Findings\n'; for ((i = 1; i <= $2; i++)); do printf -- '- [NOTE] part %s note %s, long enough to push the answer past the ledger cap.\n' "$1" "$i"; done
    [ "$3" = BLOCK ] && printf -- '- [BLOCK wrong-data] the late finding of part %s\n' "$1"; printf '\nVERDICT: %s\n' "$3"; } > "$T/answers/$1"
}

if [ "$SECTION" = store ]; then
# ── S1 / S1b: both full texts are in the store ──
setup job-1; long 1 60 MERGE-WITH-NOTES; long 2 130 BLOCK
printf -- '- [NOTE] "quoted" back\\slash\ttab and \xf0\x9f\x9a\x80 \xc3\xa9\n%s' "$(cat "$T/answers/2")" > "$T/a2" && printf '\n' >> "$T/a2"
{ printf 'Findings\n'; cat "$T/a2"; } | awk '!(/^Findings$/ && seen++)' > "$T/answers/2"
cp "$T/answers/1" "$T/full1"; cp "$T/answers/2" "$T/full2"; tick
[ "$(agents)" = 2 ] && jq -e '.outcome == "done" and .verdict == "BLOCK"' <<<"$(result)" >/dev/null 2>&1 && ok || bad "S1 calls $(agents), result $(result): $(tail -4 "$LLOG")"
[ "$(wc -c < "$T/full1")" -gt 4000 ] && [ "$(wc -c < "$T/full2")" -gt 8000 ] && ok || bad "S1 the fixture answers are too short"
joined job-1 1 > "$T/j1"; joined job-1 2 > "$T/j2"
cmp -s "$T/j1" "$T/full1" && ok || bad "S1 part 1 is not whole in the store ($(wc -c < "$T/j1") of $(wc -c < "$T/full1") bytes): $(ls "$T/arts/job-1" 2>/dev/null | paste -sd' ')"
cmp -s "$T/j2" "$T/full2" && ok || bad "S1b part 2 is not byte for byte ($(wc -c < "$T/j2") of $(wc -c < "$T/full2") bytes)"
[ "$(u16max job-1 2>/dev/null || echo 9999)" -le 4000 ] && ok || bad "S1 a piece is over 4000 units"
[ -e "$T/arts/job-1/lead_review_part_p2of2_c3" ] && [ ! -e "$T/arts/job-1/lead_review_part" ] && ok || bad "S1 kinds: $(ls "$T/arts/job-1" | paste -sd' ')"
cat "$T/ledger"/lead_part.*p2of2* | jq -e '.detail | fromjson | .truncated == true and .job == "job-1" and (.pfp | test("^[0-9a-f]{8}$"))' >/dev/null 2>&1 && ok || bad "S1 the ledger row names no job or pfp"
rm -rf "$T/keep"; mkdir -p "$T/keep"; cp -r "$T/ledger" "$T/paid" "$T/arts" "$T/keep/"
restore() { rm -rf "$T/ledger" "$T/paid" "$T/arts"; cp -r "$T/keep/." "$T/"; }

# ── S2: a new machine, a new job: both parts come from the store ──
setup job-2 keep; tick
[ "$(agents)" = 0 ] && ok || bad "S2 a stored part was bought again: $(agents) calls"
jq -e '.outcome == "done" and .verdict == "BLOCK"' <<<"$(result)" >/dev/null 2>&1 && ok || bad "S2 result: $(result)"
grep -qxF -- '- [BLOCK wrong-data] the late finding of part 2' "$REP" 2>/dev/null && ok || bad "S2 the late finding is not in the report"
[ "$(grep -c 'stored in the job artifacts; no agent call' "$LLOG")" = 2 ] && ok || bad "S2 log: $(grep 'part [12] of' "$LLOG")"

# ── S3: the table. Each row changes the stored part 2 of the kept runs ──
A2="$T/arts/job-1/lead_review_part_p2of2"
ed() { jq -c "$2" "$1" > "$T/ed" && mv "$T/ed" "$1"; }   # ed <file> <filter on the row>
det() { ed "$1" ".detail |= (fromjson | $2 | tojson)"; } # det <file> <filter on the detail>
s3() { # s3 <name> <yes|no> — through the real lane
  tick
  [ "$(agents)" = 0 ] && ok || bad "S3 $1: $(agents) calls"
  if [ "$2" = yes ]; then jq -e '.outcome == "done" and .verdict == "BLOCK"' <<<"$(result)" >/dev/null 2>&1 && ok || bad "S3 $1: want the verdict: $(result)"
  else jq -e '.outcome == "failed" and (.detail | startswith("part-lost: part 2 of 2 ")) and (has("verdict") | not)' <<<"$(result)" >/dev/null 2>&1 && ok || bad "S3 $1: want part-lost: $(result)"; fi
}
# s3l <name> <yes|no> — the same stored files through lpr_run alone (no tick)
s3l() {
  local got
  got=$(
    H="$T/s3l"; scratch_rm "$H" >/dev/null 2>&1; mkdir -p "$H"; SECONDS=0; DEADLINE=3600; MODE=one
    . "$LIB"; log() { :; }
    _lpr_live() { :; }; lead_fp() { echo "fp~$4"; }; lr_guard_spent() { echo 1/1; }
    lr_verdict() { sed -n 's/^VERDICT: //p' "$1" | tail -n 1; }
    job_ledger_row() { cat "$T"/ledger/lead_part.*"$(sed -E 's#.*/(p[0-9]of[0-9])/.*#\1#' <<<"$2")"*; }
    _jobs_req() { cat "$T/arts/job-1"/* | jq -sc '{artifacts:.}'; }
    _lpr_call() { echo CALL >&2; }
    LPR_N=2; LPR_PFP=$(cat "$T"/ledger/lead_part.*p1of2* | jq -r '.detail | fromjson | .pfp'); LPR_TSV="$H/tsv"
    printf '1\t0\t10\ta.sh\n2\t0\t10\tb.sh\n' > "$LPR_TSV"
    lpr_run p o/r 5 "$SHA" m "$H/c" "$H/wt" job-3 k lr-1 2>&1
    echo "$LPR_RC/$LPR_VERDICT"
  )
  if [ "$2" = yes ]; then [ "$got" = ok/BLOCK ] && ok || bad "S3 $1: want ok/BLOCK, got $got"
  else [ "$got" = lost/ ] && ok || bad "S3 $1: want lost, got $got"; fi
}
last() { ls "$A2"_c* | tail -n 1; }
restore; setup job-3 keep; det "$(last)" '.body |= sub("VERDICT: BLOCK"; "VERDICT: MERGE")'; s3 "another verdict than the ledger row" no
restore; rm "$A2"*; setup job-3 keep; s3 "no store has the part" no
restore; s3l "three pieces, not changed" yes
restore; mv "${A2}" "$T/x"; mv "${A2}_c3" "${A2}"; mv "$T/x" "${A2}_c3"; s3l "pieces out of order" yes
restore; det "$(last)" '.body |= sub("VERDICT: BLOCK"; "VERDICT: MERGE")'; s3l "another verdict than the ledger row" no
restore; rm "${A2}_c2"; s3l "piece 2 is missing" no
restore; cp "${A2}_c2" "${A2}_c9"; ed "${A2}_c9" '.artifact_kind = "lead_review_part_p2of2_c9"'; s3l "piece 2 is there twice" no
restore; for f in "$A2"*; do det "$f" '.pfp = "00000000"'; done; s3l "another partition" no
restore; for f in "$A2"*; do ed "$f" '.artifact_kind |= sub("p2of2"; "p2of12")'; det "$f" '.of = 12'; done; s3l "part 2 of 12" no
restore; ed "${A2}_c2" '.detail = "not json"'; s3l "a detail that is not JSON" no
restore; for f in "$T"/ledger/lead_part.*p2of2*; do det "$f" 'del(.job)'; done; s3l "an old ledger row with no job" no
restore; det "$A2" '.chunks = 1'; s3l "the pieces disagree on their count" no

# ── S3b: an artifact read that fails is an outage, never part-lost ──
restore; setup job-4 keep; printf '500\n{"error":"boom"}' > "$T/arts.answer"; tick
[ "$(agents)" = 0 ] && released && ok || bad "S3b 500: calls $(agents), result $(result): $(tail -2 "$LLOG")"
restore; setup job-4 keep; printf '200\n["x"]' > "$T/arts.answer"; tick
[ "$(agents)" = 0 ] && released && ok || bad "S3b not an object: calls $(agents), result $(result)"

fi
if [ "$SECTION" = head ]; then
# ── S1c: a put that fails once is repeated ──
setup job-1; long 1 60 MERGE; cp "$T/answers/1" "$T/full1"; echo lead_review_part_p1of2_c2 > "$T/putfail"; tick
joined job-1 1 | cmp -s - "$T/full1" && [ ! -e "$T/putfail" ] && ok || bad "S1c the piece was not put again: $(ls "$T/arts/job-1" | paste -sd' ')"
setup job-1; long 1 60 MERGE; echo lead_review_part_p1of2_c2 > "$T/putfail"; tick LEAD_REVIEW_REPORT_PUSH_ATTEMPTS=1
[ ! -e "$T/arts/job-1/lead_review_part_p1of2_c2" ] && [ "$(grep -c 'lead_review_part_p1of2_c2 not stored' "$LLOG")" = 1 ] \
  && jq -e '.outcome == "done"' <<<"$(result)" >/dev/null 2>&1 && ok || bad "S1c a final failure is one log line and the run goes on: $(result) $(grep 'not stored' "$LLOG")"
# ── S1d: no scrub, no artifact ──
setup job-1; mv "$HB/bin/transcript-scrub.sh" "$T/scrub.keep"; printf '#!/bin/bash\nexit 1\n' > "$HB/bin/transcript-scrub.sh"; tick
! ls "$T/arts/job-1"/lead_review_part* >/dev/null 2>&1 && [ "$(grep -c 'part 1 of 2 not stored in the job artifacts: the scrub failed' "$LLOG")" = 1 ] && ok || bad "S1d $(ls "$T/arts/job-1" 2>/dev/null | paste -sd' '): $(grep scrub "$LLOG")"
mv "$T/scrub.keep" "$HB/bin/transcript-scrub.sh"

# ── H1: one unreadable head read after the last part ──
setup job-1; echo 1 > "$T/fail.after2"; echo tok-fixture-one > "$T/gh-token"; echo tok-fixture-two > "$T/token.next"
tick GH_TOKEN=tok-fixture-start GH_TOKEN_LIVE_FILE="$T/gh-token"
[ "$(agents)" = 2 ] && jq -e '.outcome == "done" and .verdict == "MERGE"' <<<"$(result)" >/dev/null 2>&1 && ok || bad "H1 calls $(agents), result $(result): $(grep 'live head' "$LLOG")"
[ "$(tail -n 2 "$T/log/gh-tokens" | paste -sd' ')" = "tok-fixture-one tok-fixture-two" ] && ok || bad "H1 tokens of the reads: $(paste -sd' ' "$T/log/gh-tokens")"
# ── H2: it stays unreadable: 3 reads (the default), a release, and the parts stay ──
setup job-1; echo 99 > "$T/fail.after2"; long 2 60 BLOCK; tick
[ "$(agents)" = 2 ] && released && ok || bad "H2 calls $(agents), result $(result)"
[ "$(cat "$T/failheads")" = 96 ] && grep -q 'live head unreadable after part 2' "$LLOG" && ok || bad "H2 want 3 reads, left $(cat "$T/failheads"): $(grep 'live head' "$LLOG")"
setup job-2 keep; tick
[ "$(agents)" = 0 ] && jq -e '.outcome == "done" and .verdict == "BLOCK"' <<<"$(result)" >/dev/null 2>&1 && ok || bad "H2 the next run: calls $(agents), result $(result)"
setup job-1; echo 99 > "$T/fail.after2"; tick LEAD_REVIEW_PART_HEAD_READS=5
[ "$(cat "$T/failheads")" = 94 ] && ok || bad "H2 the knob LEAD_REVIEW_PART_HEAD_READS=5: left $(cat "$T/failheads")"
# ── H3: the second read shows another head ──
setup job-1; echo 1 > "$T/fail.after2"; echo 9999999999999999999999999999999999999999 > "$T/head.next"; tick
jq -e '.outcome == "superseded" and (has("verdict") | not)' <<<"$(result)" >/dev/null 2>&1 && ok || bad "H3 result: $(result)"

fi
if [ "$SECTION" = lost ]; then
# ── L1: part 1 is a stored BLOCK, part 2 is lost ──
setup job-1; printf 'Findings\n- [BLOCK wrong-data] the total is wrong\n\nVERDICT: BLOCK\n' > "$T/answers/1"; long 2 60 MERGE; tick
rm -f "$T"/arts/job-1/lead_review_part_p2*; setup job-2 keep; tick
D=$(jq -r '.detail // ""' <<<"$(result)")
[[ "${D:0:300}" == "part-lost: part 2 of 2 "*"part 1 BLOCK: - [BLOCK wrong-data] the total is wrong"* ]] && jq -e '.outcome == "failed" and (has("verdict") | not)' <<<"$(result)" >/dev/null 2>&1 \
  && [ "$(agents)" = 0 ] && ok || bad "L1 result: $(result)"
[ "$(grep -c . "$T/log/alerts" 2>/dev/null)" = 1 ] && grep -qF -- "$D" "$T/log/alerts" && grep -qF 'call-guard-reset cromford lead-head' "$T/log/alerts" && ok || bad "L1 alert: $(cat "$T/log/alerts" 2>/dev/null)"
# ── L2: part 1 is lost, part 2 is a BLOCK that only the artifacts hold whole ──
setup job-1; long 1 60 MERGE; long 2 60 BLOCK; tick
rm -f "$T"/arts/job-1/lead_review_part_p1*; setup job-2 keep; tick
D=$(jq -r '.detail // ""' <<<"$(result)")
[[ "${D:0:300}" == "part-lost: part 1 of 2 "*"part 2 BLOCK: - [BLOCK wrong-data] the late finding of part 2"* ]] && ok || bad "L2 detail: $D"
# ── L2b: the lost part is itself a BLOCK: the cut ledger text names it ──
setup job-1; long 2 60 BLOCK; { printf 'Findings\n- [BLOCK money] charged twice\n'; tail -n +2 "$T/answers/2"; } > "$T/x"; mv "$T/x" "$T/answers/2"; tick
rm -rf "$T/arts"; setup job-2 keep; tick
D=$(jq -r '.detail // ""' <<<"$(result)")
[[ "$D" == "part-lost: part 2 of 2 "*"part 2 BLOCK: - [BLOCK money] charged twice"*"readable: 1 MERGE"* ]] && ok || bad "L2b detail: $D"

# ── L3: the lib alone: the size, `unknown`, a BLOCK with no finding line ──
(
  H="$T/l3"; mkdir -p "$H"; . "$LIB"; log() { :; }
  LPR_N=5; LPR_PFP=abcd1234; LPR_WT="$H/wt"; V=()
  lr_verdict() { sed -n 's/^VERDICT: //p' "$1" | tail -n 1; }
  { echo Findings; for i in $(seq 1 300); do printf -- '- [BLOCK wrong-data] finding %s \xf0\x9f\x9a\x80\xf0\x9f\x9a\x80\xf0\x9f\x9a\x80\n' "$i"; done; echo 'VERDICT: BLOCK'; } > "$H/wt.lpr.p1"
  printf 'Findings\nVERDICT: MERGE\n' > "$H/wt.lpr.p2"; V[1]=BLOCK; V[2]=MERGE
  job_ledger_row() { case "$2" in
      */p3of5/*) return 2 ;;
      */p4of5/*) jq -nc '{status:"BLOCK",detail:({body:"no finding line\nVERDICT: BLOCK\n"}|tojson)}' ;;
      *) return 1 ;; esac; }
  _lpr_lost_detail 3 o/r 5 abc
  printf '%s' "$LPR_LOST_DETAIL" > "$H/d"
)
L3="$T/l3/d"
[ "$(jq -Rs 'explode | map(if . > 65535 then 2 else 1 end) | add' "$L3")" -le 3900 ] && [ "$(wc -l < "$L3")" = 0 ] && [ "$(jq -Rs length "$L3")" -gt 3000 ] && ok || bad "L3 size $(jq -Rs 'length' "$L3" 2>&1)"
grep -qF 'part-lost: part 3 of 5 has no full stored answer; part 1 BLOCK: - [BLOCK wrong-data] finding 1 ' "$L3" && grep -qF 'part 4 BLOCK: (finding text not readable)' "$L3" \
  && grep -qF '; readable: 2 MERGE' "$L3" && grep -qF '5 unknown' "$L3" && ok || bad "L3 detail: $(head -c 200 "$L3") ... $(tail -c 200 "$L3")"

fi
[ ! -s "$T/log/vendor" ] && ok || bad "V1 a vendor call: $(cat "$T/log/vendor")"
echo "lead-part-review.bh-12040 $SECTION: PASS=$PASS FAIL=$FAIL"
[ "$FAIL" -eq 0 ]
