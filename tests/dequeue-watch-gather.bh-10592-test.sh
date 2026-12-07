#!/bin/bash
# tests/dequeue-watch-gather.bh-10592-test.sh — BH-10592 (BH-10211.1): the
# dequeue-watch lane reads the live Mergify comment form. Since 2026-11 a
# dequeue comment says `- 🚫 **Left the queue** 08:39 · `9f73d20`` and
# `· draft [#10600](…)`. The old form was ``at `<40 hex>` `` and `on draft #N`.
#
#   P1-P8   dqw_parse_payload_md field 3 (left sha): the last backtick token of
#           7..40 lower-case hex on the first `Left the queue` line with one;
#           P8d: a hex word outside backticks is not a token
#   P9-P12  field 1 (draft): the first `on draft #N` or `draft [#N`
#   G1      the shipped lane, observe, the live-form fixture on head 9f73d20…:
#           one WOULD_ line, would=1, 0 stale-event lines, one event row
#   G2      the same with DEQUEUE_WATCH_ACT=1: one claimed action, acted=1
#   G3      the same comment, a head with another prefix: stale-event, stale=1
#   G4      the old 40-hex form still gives one WOULD_ line
#   G5      no left sha in the comment: stale-event, as before
#   R1      dqw_payload_record serves a 7-hex left sha, and its norm equals the
#           norm of dqw_payload_github on the fixture comment
#
# Every lane case runs the SHIPPED bin/dequeue-watch.sh from a `cp -rs` scratch
# harness through the fixture seam, as tests/dequeue-watch-ship-dark.bh-3859-test.sh
# does. 0 network calls.
#
# Run: HARNESS_TEST_SANDBOX=1 bash tests/dequeue-watch-gather.bh-10592-test.sh
. "$(dirname "$0")/lib/scratch.sh" || exit 1
set -uo pipefail
DIR=$(cd "$(dirname "$0")/.." && pwd)
FX="$DIR/tests/fixtures/dequeue-watch"
LIVE="$DIR/tests/fixtures/mergify/bh-10592-live-dequeue.md"
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); }
bad() { FAIL=$((FAIL+1)); echo "FAIL: $CASE: $1"; }
eq()  { [ "$2" = "$3" ] && ok || bad "$1: got '$2', wanted '$3'"; }
command -v jq >/dev/null || { echo "jq missing — skipping"; exit 0; }
[ -r "$LIVE" ] || { echo "FAIL: fixture $LIVE missing"; exit 1; }

# ── P: the parser ────────────────────────────────────────────────────────────
PAY=$'<!---\n-*- Mergify Payload -*-\n{"state": "dequeued"}\n-*- Mergify Payload End -*-\n-->'
parse() {   # parse <field> <body-after-payload>
  bash -c '. "$1/bin/lib/dequeue-watch/attribute.sh" || exit 9; dqw_parse_payload_md "$2"' _ "$DIR" "$PAY"$'\n'"$2" | cut -f"$1"
}
H40=0123456789abcdef0123456789abcdef01234567
CASE=P
eq "P1 live short form"           "$(parse 3 '- 🚫 **Left the queue** 08:39 · `9f73d20`')" 9f73d20
eq "P2 old 40-hex at form"        "$(parse 3 "- 🚫 **Left the queue** — \`2026-10-23 14:06 UTC\` · at \`$H40\`")" "$H40"
eq "P3 old 8-hex at form"         "$(parse 3 '- 🚫 **Left the queue** at `082b2964`')" 082b2964
eq "P4 heading then bullet"       "$(parse 3 $'### ❌ Left the queue · `Tests, traced (shard 14/16)` fails with this pull request\n- 🚫 **Left the queue** 08:39 · `9f73d20`')" 9f73d20
eq "P5 6-hex token is not a sha"  "$(parse 3 '- 🚫 **Left the queue** 08:39 · `abc123`')" -
eq "P6 41-hex token is not a sha" "$(parse 3 "- 🚫 **Left the queue** 08:39 · \`${H40}8\`")" -
eq "P7 upper case is not a sha"   "$(parse 3 '- 🚫 **Left the queue** 08:39 · `9F73D20`')" -
eq "P8a hex off a Left line"      "$(parse 3 $'- rule `deadbeef1`\n- 🚫 **Left the queue** 08:39')" -
eq "P8b the first Left line wins" "$(parse 3 $'- 🚫 **Left the queue** 08:39 · `1111111`\n- 🚫 **Left the queue** 09:39 · `2222222`')" 1111111
eq "P8c no Left line"             "$(parse 3 '- ❌ **Checks failed** · `9f73d20`')" -
eq "P8d hex outside backticks"   "$(parse 3 '- 🚫 **Left the queue** `x`deadbeef12`y`')" -
eq "P9 live draft form"           "$(parse 1 '- ❌ **Checks failed** · draft [#10600](/example-org/cromford/pull/10600)')" 10600
eq "P10 old draft form"           "$(parse 1 '- ❌ **Checks failed** · on draft #111')" 111
eq "P11 [#N] with no draft word"  "$(parse 1 'continues in [#10600](https://x)')" -
eq "P12 draft #N, neither form"   "$(parse 1 'a draft #12 here')" -
eq "P live fixture, all fields"   "$(bash -c '. "$1/bin/lib/dequeue-watch/attribute.sh"; dqw_parse_payload_md "$(cat "$2")"' _ "$DIR" "$LIVE")" \
  "$(printf '10600\t5001\t9f73d20\tPure-logic gate fixtures,Tests, traced (shard 14/16)')"

# ── G: the shipped lane ──────────────────────────────────────────────────────
. "$(dirname "$0")/lib/jobs-schema.sh" && jobs_schema_render || exit 1
NOW=$(date -u +%s)
SLUG=example-org/cromford
LIVEHEAD=9f73d20c1a5b3e7d9f02468ace13579bdf02468a
OLDHEAD=b49a1b832b0d294ee7a46325ac2ace79dc50d235
H="$T/h"; F="$T/fix"; LOG="$H/logs/dequeue-watch.log"; REQ="$F/requests.log"
mkdir -p "$H" "$T/shim"
cp -rs "$DIR/bin" "$H/bin"
cp -rs "$DIR/catalog" "$H/catalog"
for s in lane-alert lead-verdict needs-human-hold box-for agent-call; do
  rm -f "$H/bin/$s.sh"
  printf '#!/bin/bash\nprintf "SCRIPT %%s %%s\\n" "$(basename "$0")" "$*" >> "$DQW_FIX_DIR/requests.log"\n' > "$H/bin/$s.sh"
done
echo 'echo box-2' >> "$H/bin/box-for.sh"
echo 'printf "%s\n" "${AGENT_ANSWER:-semantic-test}" > "$5"' >> "$H/bin/agent-call.sh"
cat > "$T/shim/gh" <<'EOS'
#!/bin/bash
printf 'gh %s\n' "$*" >> "$DQW_FIX_DIR/requests.log"
case "$1 $2" in
  "api --paginate")
    n=$(printf '%s' "$3" | sed -n 's#.*/issues/\([0-9]*\)/comments.*#\1#p')
    [ -r "$DQW_FIX_DIR/comments-$n.json" ] && exec cat "$DQW_FIX_DIR/comments-$n.json" ;;
  "run view") [ -r "$DQW_FIX_DIR/log-$3.txt" ] && exec cat "$DQW_FIX_DIR/log-$3.txt" ;;
esac
exit 1
EOS
chmod +x "$T/shim/gh" "$H/bin/"{lane-alert,lead-verdict,needs-human-hold,box-for,agent-call}.sh
sed -i "2i . '$DIR/tests/lib/sdq-page-stub.bh-10467.sh'" "$T/shim/gh"  # BH-10467: sdq_payload_last reads one page per GET, not --paginate; the bridge answers page 1 from the --paginate arm above

rest() { mkdir -p "$F/rest"; cat > "$F/rest/$(printf '%s' "$1" | tr '/?&=' '____')"; }
# base <case> <num> <comment-file> <head> — one dequeued PR, run 5001 a rule break.
base() {
  CASE="$1"
  local n="$2" body="$3" head="$4" d l at
  for d in "$F" "$H/logs" "$H/state" "$H/locks" "$H/flags" "$H/tmp"; do scratch_rm "$d" || exit 1; done
  mkdir -p "$F/rest" "$H/state/merge-conductor" "$H/logs"
  : > "$REQ"
  printf 'proj %s https://example.invalid - 5 box-2\n' "$SLUG" > "$H/fleet.conf"
  for l in merge-queue dequeued; do
    jq -nc --argjson n "$n" '[{number: $n, pull_request: {url: "x"}, labels: [{name: "merge-queue"}, {name: "dequeued"}]}]' \
      | rest "repos/$SLUG/issues?labels=$l&state=open&per_page=100"
  done
  at=$(date -u -d "@$((NOW - 120))" +%FT%TZ)
  jq -n --rawfile b "$body" --arg at "$at" --argjson n "$n" \
    '[{id: (9000 + $n), user: {login: "mergify[bot]"}, body: $b, created_at: $at, updated_at: $at}]' > "$F/comments-$n.json"
  jq -n --rawfile b "$body" '{body: $b}' | rest "repos/$SLUG/issues/comments/$((9000 + n))"
  jq -nc --arg h "$head" --arg r "ticket/bh-9$n" '{head: {sha: $h, ref: $r}, mergeable_state: "clean"}' | rest "repos/$SLUG/pulls/$n"
  rest "repos/$SLUG/actions/runs?event=push&per_page=100" < "$FX/runs-batch1.json"
  cp "$FX/log-rule-break.txt" "$F/log-5001.txt"
  jq -n --arg c "$(base64 -w0 < "$FX/sources-lib-root.txt")" '{content: $c, encoding: "base64"}' \
    | rest "repos/$SLUG/contents/tests/lib-root-literal-ratchet.bh-2613-test.sh?ref=main"
  rest "repos/$SLUG/pulls/$n/files?per_page=100" < "$FX/pr-files-101.json"
  echo MERGE > "$F/verdict"
  echo '{"statuses":[{"context":"lead-verdict","state":"success"}]}' | rest "repos/$SLUG/commits/$head/status"
}
SUMRE='^[0-9-]+T[0-9:]+Z (tick |off$|disabled$|locked$|gh-budget$|lib-missing )'
lastsum() { grep -E "$SUMRE" "$LOG" 2>/dev/null | tail -1; }
cntlog() { grep -cF -- "$1" "$LOG" 2>/dev/null || true; }
cnt() { grep -cF -- "$1" "$REQ" 2>/dev/null || true; }
LANE_ENV=(PATH="$T/shim:$PATH" HOME="$T" HARNESS="$H" JOBS_URL= HARNESS_SECRET=test-secret
          DEQUEUE_WATCH_FIXTURE="$FX/fixture.sh" DQW_FIX_DIR="$F" GH_SOURCE=off)
run_lane() {
  env -i "${LANE_ENV[@]}" HARNESS_TEST_SANDBOX=1 "$@" bash "$H/bin/dequeue-watch.sh" > "$T/lane.out" 2> "$T/lane.err"
  eq "lane rc" "$?" 0
}
sumhas() { lastsum | grep -qE " $2( |$)" && ok || bad "$1: summary '$(lastsum)' lacks '$2'"; }

# G1: observe, the live form on its own head.
base G1 10601 "$LIVE" "$LIVEHEAD"
run_lane DEQUEUE_WATCH_ACT=0
eq "G1 WOULD_ lines for #10601" "$(grep -F "#10601" "$LOG" | grep -c 'WOULD_')" 1
eq "G1 stale-event lines" "$(cntlog stale-event)" 0
eq "G1 event rows posted" "$(cnt 'JOBS POST /api/dequeue-watch/events ')" 1
eq "G1 the event is keyed on the 40-hex head" "$(grep -F 'JOBS POST /api/dequeue-watch/events ' "$REQ" | grep -cF "\"head\":\"$LIVEHEAD\"")" 1
sumhas "G1" "would=1"; sumhas "G1" "acted=0"; sumhas "G1" "stale=0"
eq "G1 fix-round POSTs" "$(cnt 'JOBS POST /api/fix-rounds')" 0

# G2: act, the prod default.
base G2 10602 "$LIVE" "$LIVEHEAD"
run_lane DEQUEUE_WATCH_ACT=1
eq "G2 claimed actions (non-observe)" "$(grep -F 'actions/claim' "$REQ" | grep -vcF '"action":"observe"')" 1
sumhas "G2" "acted=1"; sumhas "G2" "stale=0"

# G3: the head moved: still stale, the same log text.
OTHERHEAD=abcdef0123456789abcdef0123456789abcdef01
base G3 10603 "$LIVE" "$OTHERHEAD"
run_lane DEQUEUE_WATCH_ACT=0
eq "G3 stale line" "$(cntlog "$SLUG#10603 stale-event: left the queue at 9f73d20, head is now ${OTHERHEAD:0:12}")" 1
eq "G3 WOULD_ lines" "$(cntlog WOULD_)" 0
sumhas "G3" "stale=1"

# G4: the old 40-hex form still works.
base G4 10604 "$FX/payload-dequeued-batch1.md" "$OLDHEAD"
run_lane DEQUEUE_WATCH_ACT=0
eq "G4 WOULD_ lines for #10604" "$(grep -F "#10604" "$LOG" | grep -c 'WOULD_')" 1
eq "G4 stale-event lines" "$(cntlog stale-event)" 0

# G5: no left sha: stale, as before.
sed '/Left the queue\*\*/d' "$LIVE" > "$T/noleft.md"
base G5 10605 "$T/noleft.md" "$LIVEHEAD"
run_lane DEQUEUE_WATCH_ACT=0
eq "G5 stale line" "$(cntlog "$SLUG#10605 stale-event: left the queue at -, head is now ${LIVEHEAD:0:12}")" 1
eq "G5 WOULD_ lines" "$(cntlog WOULD_)" 0

# ── R1: the record serves the short sha, and agrees with the GitHub parse ────
CASE=R1
REC=$(jq -nc '{state: "dequeued", code: "CHECKS_FAILED", draft_pr: 10600,
  failing_checks: ["Pure-logic gate fixtures", "Tests, traced (shard 14/16)"], left_sha: "9f73d20",
  comment_id: 7234365074, at: "2026-11-28T08:39:00Z", run_id: 5001, updated_at: "2026-11-28T08:39:00Z"}')
OUT=$(REC="$REC" HARNESS="$T" LIVE="$LIVE" bash -c '
  pr_record_mergify() { printf "%s\n" "$REC"; }
  vs_context() { echo lead-verdict; }
  sdq_payload_last() { printf "dequeued\t1764319140\t7234365074\n"; }
  dqw_gh_comment() { jq -n --rawfile b "$LIVE" "{body: \$b}"; }
  . "$1/bin/lib/dequeue-watch/attribute.sh" || exit 9
  . "$1/bin/lib/prr-shadow.d/dequeue-watch.sh" || exit 9
  dqw_payload_record "$2/rec.tsv" o/r 5 || exit 8
  dqw_payload_github "$2/gh.tsv" o/r 5 || exit 7
  echo "left=$(cut -f6 "$2/rec.tsv")"
  if [ "$(dqw_payload_norm "$2/rec.tsv")" = "$(dqw_payload_norm "$2/gh.tsv")" ]; then echo norm=same; else
    echo "norm=differ rec=$(dqw_payload_norm "$2/rec.tsv") gh=$(dqw_payload_norm "$2/gh.tsv")"; fi' _ "$DIR" "$T" 2>&1)
eq "R1 record and GitHub" "$OUT" "$(printf 'left=9f73d20\nnorm=same')"

echo "dequeue-watch-gather.bh-10592: $PASS passed, $FAIL failed"
[ "$FAIL" = 0 ]
