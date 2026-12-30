#!/bin/bash
# tests/review-findings.bh-11926-test.sh — BH-11926: a review finding has a
# class, a severity, a file and line, and a proof (bin/lib/review-findings.sh).
#
#   F1-F9   rf_parse: one report line per case, the parsed fields
#   S1-S6   rf_stops: severity, place and proof are all needed
#   C1      catalog/review-finding-severity.tsv: every ALWAYS-BLOCK class of
#           the review rules has a default severity
#   L1-L5   rf_record: the ledger row, and no tracker call
#   D1-D4   T7: from the report text to `.decision` of the merge record
#   E1      a real bin/lead-review.sh tick with a stub agent writes the row
# hub-load: E1 runs the real lead-review tick, the only caller of rf_record
#   P1      both prompts teach the format, and the prompt's own example parses
# Run from anywhere: HARNESS_TEST_SANDBOX=1 bash tests/review-findings.bh-11926-test.sh
set -uo pipefail
. "$(dirname "$0")/lib/scratch.sh" || exit 1
REPO=$(cd "$(dirname "$0")/.." && pwd)
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); }
bad() { FAIL=$((FAIL+1)); echo "FAIL: $1"; }
eq()  { [ "$2" = "$3" ] && ok || bad "$1: want [$3], got [$2]"; }
command -v jq >/dev/null || { echo "FAIL: jq missing"; exit 1; }
export HARNESS="$REPO"
. "$REPO/bin/lib/review-findings.sh" 2>/dev/null || echo "FAIL: setup: bin/lib/review-findings.sh does not load"
HD=$(printf 'c%.0s' {1..40})

# parse <report text> -> "tag|class|severity|loc|stops|proof" per finding
parse() { printf '%s\n' "$1" > "$T/r.md"; rf_parse "$T/r.md" 2>&1 | awk -F'\t' '{printf "%s|%s|%s|%s|%s|%s;", $1,$2,$3,$4,$5,$6}'; }

eq "F1 all the fields" "$(parse '- [BLOCK wrong-data] bin/a.sh:12: the sum is wrong. severity: high; proof: ran bash x, printed 3')" \
  "BLOCK|wrong-data|high|bin/a.sh:12|1|ran bash x, printed 3;"
eq "F2 bold and backticks" "$(parse '- **[BLOCK money]** `src/pay.ts:7`: charged twice. severity: critical; proof: `curl` answered 200 twice')" \
  "BLOCK|money|critical|src/pay.ts:7|1|curl answered 200 twice;"
eq "F3 a missing severity takes the class default" "$(parse '- [BLOCK data-loss] a/b.js:3: rows lost. proof: SELECT count is 0')" \
  "BLOCK|data-loss|critical|a/b.js:3|1|SELECT count is 0;"
eq "F3b a class the catalog does not know" "$(parse '- [BLOCK new-class] a/b.js:3: x. proof: seen')" "BLOCK|new-class|high|a/b.js:3|1|seen;"
eq "F4 no proof" "$(parse '- [BLOCK wrong-data] a/b.js:3: x. severity: high')" "BLOCK|wrong-data|high|a/b.js:3|0|-;"
for w in none n/a N/A 'not verified' tbd TBD '-' 'none.' unknown; do
  eq "F5 an empty proof word: $w" "$(parse "- [BLOCK wrong-data] a/b.js:3: x. severity: high; proof: $w")" "BLOCK|wrong-data|high|a/b.js:3|0|-;"
done
eq "F5b a proof that starts with an empty word" "$(parse '- [BLOCK wrong-data] a/b.js:3: x. severity: high; proof: none of the 3 rows came back')" \
  "BLOCK|wrong-data|high|a/b.js:3|1|none of the 3 rows came back;"
eq "F6 no place" "$(parse '- [BLOCK wrong-data] the page is wrong. severity: high; proof: seen')" "BLOCK|wrong-data|high|-|0|seen;"
eq "F7 medium does not stop" "$(parse '- [BLOCK wrong-data] a/b.js:3: x. severity: medium; proof: seen')" "BLOCK|wrong-data|medium|a/b.js:3|0|seen;"
eq "F7b a note never stops" "$(parse '- [NOTE] a/b.js:3: x. severity: high; proof: seen')" "NOTE|-|high|a/b.js:3|0|seen;"
eq "F7c a note with no fields" "$(parse '- [NOTE] a small thing')" "NOTE|-|low|-|0|-;"
eq "F8 the cause fields after the proof are not proof" "$(parse '- [BLOCK red-build] a/b.js:3: x. severity: high; proof: none main-cause: tsc')" \
  "BLOCK|red-build|high|a/b.js:3|0|-;"
eq "F9 text that only names the tag is no finding" "$(parse 'A [BLOCK wrong-data] tag needs a class.')" ""
eq "F9b two findings and prose" "$(parse '## Findings
- [BLOCK money] a.sh:1: x. severity: high; proof: p
Text.
- [NOTE] b.sh:2: y. severity: low
VERDICT: BLOCK')" "BLOCK|money|high|a.sh:1|1|p;NOTE|-|low|b.sh:2|0|-;"

s() { local rc=0; rf_stops "$@" || rc=$?; echo "$rc"; }
eq "S1 critical, place, proof" "$(s critical a.sh:1 seen)" 0
eq "S2 high, place, proof" "$(s high a.sh:1 seen)" 0
eq "S3 medium" "$(s medium a.sh:1 seen)" 1
eq "S4 no place" "$(s high - seen)" 1
eq "S5 no proof" "$(s high a.sh:1 -) $(s high a.sh:1 '')" "1 1"
eq "S6 a severity that is no word" "$(s urgent a.sh:1 seen)" 1

CAT="$REPO/catalog/review-finding-severity.tsv"
[ -s "$CAT" ] && ok || bad "C0 no $CAT"
CLS=$(sed -n 's/^ALWAYS BLOCK.*Classes: //p' "$REPO/rules/topics/"*review-levels*.md | head -1 | grep -oE '`[a-z-]+` \(' | tr -d '`( ')
[ "$(wc -w <<<"$CLS")" -ge 15 ] && ok || bad "C1 setup: the class list was not read: $CLS"
for c in $CLS '*'; do
  awk -F'\t' -v c="$c" '$1==c && ($2=="critical" || $2=="high" || $2=="medium" || $2=="low") {f=1} END{exit !f}' "$CAT" 2>/dev/null && ok || bad "C1 $c has no default severity"
done

# ── rf_record ──
R=example-org/cromford
job_ledger_put() { printf '%s\t%s\t%s\t%s\n' "$1" "$2" "$3" "$4" >> "$T/puts"; [ ! -e "$T/putfail" ]; }
gh() { echo "gh $*" >> "$T/tracker"; }; gh_rest() { echo "gh_rest $*" >> "$T/tracker"; }; curl() { echo "curl $*" >> "$T/tracker"; }
: > "$T/puts"; : > "$T/tracker"
printf '%s\n' '- [BLOCK money] a.sh:1: x. severity: high; proof: p' '- [BLOCK money] b.sh:1: y. severity: high' '- [NOTE] c.sh:1: z' > "$T/r.md"
rf_record "$R" "$HD" BLOCK "$T/r.md"; eq "L1 rc" "$?" 0
eq "L1 kind, key and status" "$(cut -f1-3 "$T/puts")" "$(printf 'merge_gate\t%s@%s:findings\tfail' "$R" "$HD")"
eq "L1 the counts and the list" "$(cut -f4 "$T/puts" | jq -rc '[.v,.verdict,.count,.stopping,(.first|length),.first[0].loc,.first[0].stops]' 2>/dev/null)" '[1,"BLOCK",2,1,2,"a.sh:1",true]'
: > "$T/puts"; printf '%s\n' '- [BLOCK money] a.sh:1: x' > "$T/r.md"
rf_record "$R" "$HD" BLOCK "$T/r.md"
eq "L2 no finding stops" "$(cut -f3 "$T/puts") $(cut -f4 "$T/puts" | jq -r .stopping 2>/dev/null)" "pass 0"
: > "$T/puts"; echo 'The merge check failed.' > "$T/r.md"
rf_record "$R" "$HD" BLOCK "$T/r.md"; eq "L3 a BLOCK with no finding line writes no row" "$(cat "$T/puts")" ""
rf_record "$R" "$HD" MERGE "$T/r.md"; eq "L3b a MERGE with no finding is a row with 0" "$(cut -f4 "$T/puts" | jq -r '"\(.count) \(.stopping)"' 2>/dev/null)" "0 0"
: > "$T/puts"; rf_record "$R" cccccccc MERGE "$T/r.md"; eq "L4 a short head writes nothing" "$(cat "$T/puts")" ""
touch "$T/putfail"; rf_record "$R" "$HD" MERGE "$T/r.md"; eq "L4b a failed write is not an error of the review" "$?" 0; rm -f "$T/putfail"
: > "$T/puts"; { for i in $(seq 1 60); do printf -- '- [BLOCK money] a%s.sh:1: %s. severity: high; proof: %s\n' "$i" "$(printf 'w%.0s' {1..400})" "$(printf 'p%.0s' {1..400})"; done; } > "$T/r.md"
rf_record "$R" "$HD" BLOCK "$T/r.md"
DL=$(cut -f4 "$T/puts" | wc -c); [ "$DL" -gt 10 ] && [ "$DL" -lt 3900 ] && ok || bad "L5 the detail is $DL bytes, the ledger cuts at 4000"
eq "L5b the count is of all of them" "$(cut -f4 "$T/puts" | jq -r '"\(.count) \(.stopping) \(.first|length)"' 2>/dev/null)" "60 60 3"
eq "L6 no tracker call" "$(cat "$T/tracker")" ""

# ── T7: from the report to the decision ──
. "$REPO/tests/lib/merge-record-evidence.sh" || bad "D setup: the evidence helper does not load"
. "$REPO/bin/lib/merge-record.sh" 2>/dev/null || bad "D setup: bin/lib/merge-record.sh does not load"
decide() { # <report line> -> decision and blockers, through the real writer
  mre_green "$T/ev" "$R" 41 "$HD"
  jq -c '.verdict="BLOCK"' "$T/ev/verdict.json" > "$T/ev/v" && mv "$T/ev/v" "$T/ev/verdict.json"
  printf '%s\n' "$1" > "$T/r.md"; : > "$T/puts"
  rf_record "$R" "$HD" BLOCK "$T/r.md"
  if [ -s "$T/puts" ]; then mre_ledger "$(cut -f2 "$T/puts")" "$(cut -f3 "$T/puts")" "$(cut -f4 "$T/puts")" > "$T/ev/findings.json"
  else rm -f "$T/ev/findings.json"; fi
  mr_build "$T/ev" 2>&1 | jq -r '.decision + " " + (.blockers | join(","))' 2>/dev/null
}
eq "D1 a medium finding" "$(decide '- [BLOCK wrong-data] a.sh:1: x. severity: medium; proof: seen')" "merge "
eq "D2 a high finding with no proof" "$(decide '- [BLOCK wrong-data] a.sh:1: x. severity: high; proof: none')" "merge "
eq "D3 a high finding with a proof" "$(decide '- [BLOCK wrong-data] a.sh:1: x. severity: high; proof: seen')" "no-merge verdict"
eq "D4 a BLOCK with no finding line" "$(decide 'Blocked.')" "no-merge verdict"

# ── the lead lane and the prompts ──
. "$REPO/tests/lib/lead-worklist-fixture.bh-4956.sh" || exit 1
( unset -f gh gh_rest curl job_ledger_put
  lwf_setup; cp "$REPO/catalog/review-finding-severity.tsv" "$H/catalog/"
  sed -i "s|^printf 'Findings.*|cat \"$FX/answer\" > \"\$5\"|" "$H/bin/agent-call.sh"
  export LEAD_REVIEW_AUTO_REPOS=example-org/demo-os LEAD_REVIEW_CONCURRENCY=2
  lwf_reset; lwf_needs example-org/demo-os 101
  printf 'Findings\n- [BLOCK wrong-data] a.txt:2: the word is wrong. severity: high; proof: cat a.txt printed two\n\nVERDICT: BLOCK\n' > "$FX/answer"; lwf_tick
  grep '^PUT /api/ledger ' "$T/log/worker" | sed 's/^PUT [^ ]* //' | jq -c 'select(.kind=="merge_gate")' > "$T/e1.json"
  echo "$SHA" > "$T/e1.sha"; tail -5 "$L" > "$T/e1.log" ) > "$T/e1.out" 2>&1
eq "E1 a real review writes its findings row for the head it read" \
  "$(jq -r '.key+" "+.status+" "+(.detail|fromjson|"\(.verdict) \(.stopping) \(.first[0].loc)")' "$T/e1.json")" "example-org/demo-os@$(cat "$T/e1.sha"):findings fail BLOCK 1 a.txt:2"
[ -s "$T/e1.json" ] || cat "$T/e1.out" "$T/e1.log"
for p in prompts/lead-review.md prompts/stages/review.md; do
  EX=$(grep -oE -- '- \[BLOCK [a-z-]+\] [^ ]+:[0-9]+: .*severity: (critical|high); proof: .*' "$REPO/$p" | head -1)
  [ -n "$EX" ] || { bad "P1 $p has no example line with severity and proof"; continue; }
  [ "$(parse "$EX" | cut -d'|' -f5)" = 1 ] && ok || bad "P1 the example of $p does not parse as a stopping finding: $(parse "$EX")"
done

echo "review-findings.bh-11926: PASS=$PASS FAIL=$FAIL"
[ "$FAIL" = 0 ]
