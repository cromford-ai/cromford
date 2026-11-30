#!/bin/bash
# tests/rules-writers.bh-10696-test.sh — BH-10696 T6: the writers of
# prompts/build-discipline.md and prompts/plan-contract.md write the fragment
# AND the render, so `bin/render-split.sh --check` stays green on their PRs.
#
#   SP   bin/lib/split-pair.sh, the pure half: sp2_listing (stub gh_rest:
#        200 / 404 / 403 / 500 / not a dir), sp2_next_name, sp2_frag_by_slug,
#        sp2_check_pair (match, extra byte, absent, twice).
#   W7   bin/rule-adopt.sh guard (extracted, stub gh_rest): an added
#        build-discipline.d fragment is allowed; a modified fragment, an added
#        plan-contract.d fragment and an added build-discipline.d/evil.sh are not.
#   W1   bin/rule-miner.sh, both append steps (the `pr steps` and `lint pr`
#        blocks, extracted verbatim) on a real git clone that holds the split:
#        a new <n>-mined-<date>.md fragment with `applies: always`, the render
#        = old render + "\n" + draft, `render-split --check` rc 0 in the clone,
#        and the pushed commit holds both. Past 9999: the step fails loud.
#   W2   the same step on a clone with no build-discipline.d: today's append.
#   W3   bin/lesson-propose.sh builder-rule, the listing 200: fragment PUT,
#        render PUT, then the PR; both bodies applied to a scratch tree give
#        `--check` rc 0. The listing 404: one PUT, as today.
#   W4   plan-lesson, the listing 200: the -10- fragment and the render;
#        `--check` rc 0 on the applied tree; the end-of-input insert when the
#        fragment has no `- docs/OPERATING` bullet; a fragment that does not
#        pair with the render fails at fragment-pair with no PUT.
#   W5   the listing 500 / 429 / 403: no PUT, no PR, DELIVER_STEP=fragments;
#        fragment PUT 2xx and render PUT 500: no PR POST; fragment PUT 500: no
#        render PUT.
#   W6   bin/lesson-measure.sh lm_open_removal (extracted): the listing 200:
#        two PUTs, `--check` rc 0; 404: one PUT; 500: no PUT; no bullet in the
#        fragment: fragment-pair, no PUT.
#
# The lesson-propose world is tests/lib/lesson-propose-fixture.bh-9465.sh, read
# only. Its fake GitHub answers 404 for a directory, so this suite puts its own
# `gh` in front of it on PATH: a dir listing (status from $FXT/gh/listing.status)
# and a per-path PUT status ($FXT/gh/put.status.<path with / as _>); every
# other call goes to the fixture's gh. No network, no clock, no $RANDOM.
#
# Run: HARNESS_TEST_SANDBOX=1 bash tests/rules-writers.bh-10696-test.sh
set -uo pipefail
. "$(dirname "$0")/lib/scratch.sh" || exit 1
LP_NAME=rules-writers
. "$(dirname "$0")/lib/lesson-propose-fixture.bh-9465.sh" || exit 1

SP2="$DIR/bin/lib/split-pair.sh"
MINER="$DIR/bin/rule-miner.sh"
ADOPT="$DIR/bin/rule-adopt.sh"
MEASURE="$DIR/bin/lesson-measure.sh"
REG="$DIR/catalog/splits.d/bh-10696-prompts.tsv"
for f in "$SP2" "$MINER" "$ADOPT" "$MEASURE" "$REG" "$DIR/bin/lesson-propose.sh"; do
  [ -f "$f" ] && ok || bad "missing $f"
done
[ -d "$DIR/prompts/build-discipline.d" ] && [ -d "$DIR/prompts/plan-contract.d" ] && ok || bad "the fragment dirs are missing"

# split_tree <dest>: a scratch tree with the real fragment dirs, the registry
# and bin/render-split.sh (its closure), so `--check` runs there.
split_tree() {
  local a="$1"
  mkdir -p "$a/prompts" "$a/catalog/splits.d" || return 1
  cp "$DIR/prompts/build-discipline.md" "$DIR/prompts/plan-contract.md" "$a/prompts/" || return 1
  cp -r "$DIR/prompts/build-discipline.d" "$DIR/prompts/plan-contract.d" "$a/prompts/" || return 1
  cp "$REG" "$a/catalog/splits.d/" || return 1
  ( cd "$DIR" && scratch_install_closure bin/render-split.sh "$a" ) >/dev/null
}
# rs_check <tree>: rc of `render-split --check` over both rows in that tree.
rs_check() { ( cd "$1" && bash bin/render-split.sh --check prompts/build-discipline.md prompts/plan-contract.md ) > "$T/rs.out" 2>&1; }
TEN=$(cd "$DIR/prompts/plan-contract.d" && for n in [0-9][0-9][0-9][0-9]-10-*.md; do printf '%s\n' "$n"; done)
[ "$(grep -c . <<<"$TEN")" = 1 ] && [ -f "$DIR/prompts/plan-contract.d/$TEN" ] && ok || bad "want one -10- fragment in plan-contract.d, got [$TEN]"
LASTBD=$(cd "$DIR/prompts/build-discipline.d" && for n in [0-9][0-9][0-9][0-9]-*.md; do printf '%s\n' "${n%%-*}"; done | sort -n | tail -1)
NEXTBD=$(printf '%04d' $((10#$LASTBD + 10)))

# ═════ SP: bin/lib/split-pair.sh ═════════════════════════════════════════════
mkdir -p "$T/sp"
printf '[{"name":"0100-head.md","type":"file"},{"name":"1130-client-questions.md","type":"file"},{"name":"1200-10-operating.md","type":"file"},{"name":"README.md","type":"file"}]\n' > "$T/sp/list.json"
sp() { ( . "$SP2" || exit 9; "$@" ); }
eq "SP1 next name after 1200" "$(sp sp2_next_name "$T/sp/list.json" lesson-x)" "1210-lesson-x.md"
eq "SP2 the slug is made a fragment slug" "$(sp sp2_next_name "$T/sp/list.json" lesson-Test_Cat)" "1210-lesson-test-cat.md"
printf '[{"name":"9995-last.md","type":"file"}]\n' > "$T/sp/full.json"
sp sp2_next_name "$T/sp/full.json" lesson-x > "$T/sp/o" 2>&1; eq "SP3 past 9999: rc 1" "$?" 1
eq "SP4 the -10- fragment by slug" "$(sp sp2_frag_by_slug "$T/sp/list.json" '^[0-9]{4}-10-')" "1200-10-operating.md"
sp sp2_frag_by_slug "$T/sp/list.json" '^[0-9]{4}-99-' > "$T/sp/o" 2>&1; eq "SP5 no match: rc 1" "$?" 1
sp sp2_frag_by_slug "$T/sp/list.json" '^1[0-9]{3}-' > "$T/sp/o" 2>&1; eq "SP6 two matches: rc 1" "$?" 1
printf 'head\nOLD a\nOLD b\ntail\n' > "$T/sp/r.old"; printf 'OLD a\nOLD b\n' > "$T/sp/ob"; printf 'NEW a\nOLD b\nNEW c\n' > "$T/sp/nb"
printf 'head\nNEW a\nOLD b\nNEW c\ntail\n' > "$T/sp/r.new"
sp sp2_check_pair "$T/sp/r.old" "$T/sp/ob" "$T/sp/nb" "$T/sp/r.new"; eq "SP7 a true pair: rc 0" "$?" 0
printf 'head\nNEW a\nOLD b\nNEW c\ntail\n\n' > "$T/sp/r.bad"
sp sp2_check_pair "$T/sp/r.old" "$T/sp/ob" "$T/sp/nb" "$T/sp/r.bad"; eq "SP8 one byte more in the render: rc 1" "$?" 1
printf 'OLD z\n' > "$T/sp/oz"
sp sp2_check_pair "$T/sp/r.old" "$T/sp/oz" "$T/sp/nb" "$T/sp/r.new"; eq "SP9 old body absent: rc 1" "$?" 1
printf 'OLD a\nOLD a\n' > "$T/sp/r2.old"; printf 'OLD a\n' > "$T/sp/oa"; printf 'NEW a\n' > "$T/sp/na"; printf 'NEW a\nOLD a\n' > "$T/sp/r2.new"
sp sp2_check_pair "$T/sp/r2.old" "$T/sp/oa" "$T/sp/na" "$T/sp/r2.new"; eq "SP10 old body twice: rc 1" "$?" 1
# sp2_listing against a stub gh_rest: <status> <body> <rc>.
spl() {
  ( . "$SP2" || exit 9
    gh_rest() { printf '%s %s\n' "$1" "$2" > "$T/sp/call"; GH_REST_STATUS="$SPL_ST"; GH_REST_REASON="${SPL_REASON:-}"; printf '%s\n' "$SPL_BODY"; return "$SPL_RC"; }
    REPO=example-org/cromford
    sp2_listing prompts/build-discipline.d main "$T/sp/listing.out"; rc=$?
    printf '%s|%s\n' "$rc" "${SP2_WHY:-}" )
}
eq "SP11 200 array: rc 0" "$(SPL_ST=200 SPL_BODY='[{"name":"0100-a.md","type":"file"}]' SPL_RC=0 spl | cut -d'|' -f1)" 0
eq "SP11 the call" "$(cat "$T/sp/call")" "GET repos/example-org/cromford/contents/prompts/build-discipline.d?ref=main"
eq "SP11 the listing is written" "$(jq -r '.[0].name' "$T/sp/listing.out")" 0100-a.md
eq "SP12 200 not a dir: rc 1" "$(SPL_ST=200 SPL_BODY='{"name":"x"}' SPL_RC=0 spl | cut -d'|' -f1)" 1
eq "SP13 404: rc 3" "$(SPL_ST=404 SPL_BODY='' SPL_RC=44 spl | cut -d'|' -f1)" 3
OUT=$(SPL_ST=403 SPL_REASON=rate-limit SPL_BODY='' SPL_RC=75 spl)
eq "SP14 403 rate limit (rc 75): rc 1" "${OUT%%|*}" 1
check "SP14 the why names the status" 'grep -qF "http 403 rate-limit" <<<"$OUT"'
eq "SP15 500: rc 1" "$(SPL_ST=500 SPL_BODY='' SPL_RC=75 spl | cut -d'|' -f1)" 1
eq "SP16 no repo: rc 1" "$( ( . "$SP2"; unset REPO SP2_REPO; gh_rest() { return 0; }; sp2_listing d main "$T/sp/x"; echo $? ) )" 1

# ═════ W7: bin/rule-adopt.sh guard ═══════════════════════════════════════════
W7="$T/w7"; mkdir -p "$W7/work"
sed -n '/^evidence() {/,/^}/p;/^guard() {/,/^}/p' "$ADOPT" > "$W7/guard.sh"
[ "$(grep -c '^guard() {' "$W7/guard.sh")" = 1 ] && ok || bad "W7 could not extract guard() from bin/rule-adopt.sh"
( . "$DIR/bin/lib/rule-evidence.sh" && printf 'TK-1\nFR-2\n' > "$W7/inc" && printf 'aaaaaaaaaaaa\n' > "$W7/fam" \
  && re_write "$W7/rec.json" D71 lint-backed tests/x-test.sh "mined from findings" 2026-11-29 findings "$W7/inc" "$W7/fam" ) \
  || bad "W7 re_write failed"
jq -nc --arg c "$(base64 -w0 < "$W7/rec.json")" '{encoding:"base64", content:$c}' > "$W7/ev.json"
# w7 <files-json>: WHY after guard over one harness commit with these files.
w7() {
  jq -nc --argjson f "$1" '{total_commits:1, commits:[{parents:[{sha:"p"}], commit:{author:{email:"harness@box"}}}], files:$f}' > "$W7/cmp.json" || { echo "WHY=fixture-cmp-error"; return; }
  ( . "$DIR/bin/lib/rule-evidence.sh" || exit 9
    gh_rest() { case "$2" in */compare/*) cat "$W7/cmp.json" ;; */contents/*) cat "$W7/ev.json" ;; *) return 75 ;; esac; }
    SLUG=example-org/cromford WORK="$W7/work"
    . "$W7/guard.sh"
    guard "$(printf 'a%.0s' {1..40})"
    printf 'WHY=%s\n' "$WHY" )
}
BASEF='{"filename":"prompts/build-discipline.md","status":"modified"},{"filename":"prompts/rule-evidence/D71.json","status":"added"}'
eq "W7a the old shape is still clean" "$(w7 "[$BASEF]")" "WHY="
eq "W7b an added build-discipline.d fragment is allowed" "$(w7 "[$BASEF, {\"filename\":\"prompts/build-discipline.d/1234-mined-x.md\",\"status\":\"added\"}]")" "WHY="
OUT=$(w7 "[$BASEF, {\"filename\":\"prompts/build-discipline.d/1130-client-questions.md\",\"status\":\"modified\"}]")
check "W7c a modified fragment is refused, and the reason names the dir" 'grep -qF "prompts/build-discipline.d/" <<<"$OUT" && ! grep -qx "WHY=" <<<"$OUT"'
OUT=$(w7 "[$BASEF, {\"filename\":\"prompts/plan-contract.d/1250-x.md\",\"status\":\"added\"}]")
check "W7d an added plan-contract.d fragment is refused" '! grep -qx "WHY=" <<<"$OUT" && grep -q "^WHY=it changes a file other than" <<<"$OUT"'
OUT=$(w7 "[$BASEF, {\"filename\":\"prompts/build-discipline.d/evil.sh\",\"status\":\"added\"}]")
check "W7e an added build-discipline.d/evil.sh is refused" '! grep -qx "WHY=" <<<"$OUT" && grep -q "^WHY=it changes a file other than" <<<"$OUT"'

# ═════ W1 / W2: bin/rule-miner.sh, both append steps ═════════════════════════
W1="$T/w1"; mkdir -p "$W1/stub" "$W1/mindir/evidence"
awk '/^# >>> pr steps/{f=1;next} /^# <<< pr steps/{exit} f' "$MINER" > "$W1/steps.sh"
awk '/^# >>> lint pr/{f=1;next} /^# <<< lint pr/{exit} f' "$MINER" > "$W1/lint.sh"
sed -n '/^pr_fail() {/,/^}/p' "$MINER" > "$W1/prfail.sh"
sed -n '/^rm_disc_add() {/,/^}/p' "$MINER" > "$W1/disc.sh"
for f in steps lint prfail disc; do [ -s "$W1/$f.sh" ] && ok || bad "W1 could not extract $f from bin/rule-miner.sh"; done
cat > "$W1/stub/gh" <<'SH'
#!/bin/bash
case "$1 $2" in
  "pr list") exit 0 ;;
  "pr create") printf '%s\n' "$*" >> "$W1_CREATES"; echo "https://github.com/example-org/cromford/pull/901"; exit 0 ;;
esac
exit 0
SH
chmod +x "$W1/stub/gh"
printf '## Mined 2026-11-29 (rule-miner)\n- **D71 Fixture rule.** fixture text for the writer test.\n' > "$W1/draft.md"
: > "$W1/body.md"
# w1_seed <name> <split 0|1>: a bare origin whose main holds the prompts (and,
# with split 1, the fragment dirs, the registry and render-split); a clone of it.
w1_seed() {
  local s="$W1/$1.seed" o="$W1/$1.git" w="$W1/$1.wt"
  mkdir -p "$s/prompts" || return 1
  if [ "$2" = 1 ]; then split_tree "$s" || return 1
  else cp "$DIR/prompts/build-discipline.md" "$s/prompts/" || return 1; fi
  git init -q --bare "$o" && git init -q "$s" \
    && git -C "$s" add -A && git -C "$s" -c user.name=fixture -c user.email=fixture@example.test commit -qm seed \
    && git -C "$s" branch -M main && git -C "$s" push -q "$o" main \
    && git clone -q -b main "$o" "$w"
}
# w1_run <wt> <block> [extra env...]: one extracted block, as the miner runs it.
w1_run() {
  local wt="$1" blk="$2"; shift 2
  : > "$W1/ALERTS.log"; : > "$W1/miner.log"; : > "$W1/pr-step.log"; : > "$W1/creates"
  ( cd "$W1" && env PATH="$W1/stub:$PATH" W1_CREATES="$W1/creates" WT="$wt" HARNESS="$W1/no-harness" \
      HARNESS_REPO=example-org/cromford DATE=20261129 N=3 NRULES=1 OMITTED=0 \
      PRLOG="$W1/pr-step.log" LOG="$W1/miner.log" ALERTS="$W1/ALERTS.log" \
      MINDIR="$W1/mindir" DRAFT="$W1/draft.md" BODY="$W1/body.md" SEEN="$W1/seen.txt" "$@" \
      bash -c '
        set -uo pipefail
        STAMP() { echo "2026-11-29 05:30:00Z"; }
        mark_seen() { :; }
        gh_rest_pr_list() { echo "[]"; }
        . "$1"; . "$2"; . "$3"
        . "$4"
        echo "PR_URL=${PR_URL:-}"
      ' _ "$DIR/bin/lib/rule-evidence.sh" "$W1/prfail.sh" "$W1/disc.sh" "$W1/$blk.sh" ) > "$W1/out" 2>&1
  W1_RC=$?
}
MFRAG="prompts/build-discipline.d/$NEXTBD-mined-20261129.md"
{ cat "$DIR/prompts/build-discipline.md"; printf '\n'; cat "$W1/draft.md"; } > "$W1/want.md"

# W1a: the judgement block (`pr steps`) on a split clone.
if w1_seed j 1; then ok; else bad "W1a seed failed"; fi
w1_run "$W1/j.wt" steps RBRANCH=rules/mined-20261129
eq "W1a rc 0" "$W1_RC" 0; [ "$W1_RC" = 0 ] || sed -n 1,15p "$W1/out"
check "W1a the PR was created" 'grep -q "pr create" "$W1/creates"'
eq "W1a the fragment's line 1" "$(head -n1 "$W1/j.wt/$MFRAG" 2>/dev/null)" "applies: always"
check "W1a the render is the old render + \\n + the draft" 'cmp -s "$W1/want.md" "$W1/j.wt/prompts/build-discipline.md"'
rs_check "$W1/j.wt"; eq "W1a render-split --check in the clone" "$?" 0
NS=$(git -C "$W1/j.wt" show --name-status --format= HEAD)
check "W1a the commit adds the fragment and modifies the render" 'grep -qxF "A	$MFRAG" <<<"$NS" && grep -qxF "M	prompts/build-discipline.md" <<<"$NS"'
eq "W1a the commit is pushed" "$(git -C "$W1/j.git" rev-parse -q --verify refs/heads/rules/mined-20261129)" "$(git -C "$W1/j.wt" rev-parse HEAD)"

# W1b: the lint block on a split clone (one lint rule, no judgement rule).
if w1_seed l 1; then ok; else bad "W1b seed failed"; fi
cp "$W7/rec.json" "$W1/mindir/evidence/D71.json"; printf 'D71\n' > "$W1/mindir/lint-backed-ds.txt"; cp "$W1/draft.md" "$W1/mindir/draft-lint.md"
w1_run "$W1/l.wt" lint NLINT=1 NJUDG=0 NEXT=71
eq "W1b rc 0" "$W1_RC" 0; [ "$W1_RC" = 0 ] || sed -n 1,15p "$W1/out"
eq "W1b the fragment's line 1" "$(head -n1 "$W1/l.wt/$MFRAG" 2>/dev/null)" "applies: always"
check "W1b the render is the old render + \\n + the draft" 'cmp -s "$W1/want.md" "$W1/l.wt/prompts/build-discipline.md"'
rs_check "$W1/l.wt"; eq "W1b render-split --check in the clone" "$?" 0
NS=$(git -C "$W1/l.wt" show --name-status --format= HEAD)
check "W1b the commit holds the fragment, the render and the evidence" 'grep -qxF "A	$MFRAG" <<<"$NS" && grep -qxF "M	prompts/build-discipline.md" <<<"$NS" && grep -qxF "A	prompts/rule-evidence/D71.json" <<<"$NS"'
eq "W1b the lint branch is pushed" "$(git -C "$W1/l.git" rev-parse -q --verify refs/heads/rules/mined-20261129-lint)" "$(git -C "$W1/l.wt" rev-parse HEAD)"

# W1c: no fragment number left (9995 is the last): the step fails loud, no commit.
if w1_seed f 1; then ok; else bad "W1c seed failed"; fi
printf 'applies: always\n- fixture last fragment\n' > "$W1/f.wt/prompts/build-discipline.d/9995-fixture-last.md"
w1_run "$W1/f.wt" steps RBRANCH=rules/mined-20261129
eq "W1c rc 1" "$W1_RC" 1; [ "$W1_RC" = 1 ] || sed -n 1,15p "$W1/out"
check "W1c one ALERTS line names the commit step" 'grep -q "PR STEP FAILED at .git commit." "$W1/ALERTS.log"'
eq "W1c no commit on the branch" "$(git -C "$W1/f.wt" rev-parse HEAD)" "$(git -C "$W1/f.wt" rev-parse main)"
check "W1c no PR" '[ ! -s "$W1/creates" ]'

# W2: a clone with no build-discipline.d: today's append, no fragment.
if w1_seed n 0; then ok; else bad "W2 seed failed"; fi
w1_run "$W1/n.wt" steps RBRANCH=rules/mined-20261129
eq "W2 rc 0" "$W1_RC" 0; [ "$W1_RC" = 0 ] || sed -n 1,15p "$W1/out"
check "W2 the render is the old render + \\n + the draft" 'cmp -s "$W1/want.md" "$W1/n.wt/prompts/build-discipline.md"'
check "W2 no fragment dir" '[ ! -e "$W1/n.wt/prompts/build-discipline.d" ]'
eq "W2 the commit holds only the render" "$(git -C "$W1/n.wt" show --name-status --format= HEAD)" "M	prompts/build-discipline.md"

# ═════ the lesson-propose world (the shared fixture) ═════════════════════════
LANE="$DIR/bin/lesson-propose.sh"
ROUTE="$DIR/worker/jobs/src/routes/lesson-propose.js"
lp_setup

mkdir -p "$T/wbin"
cat > "$T/wbin/gh" <<'SH'
#!/bin/bash
# In front of the fixture's gh: a dir listing, and a per-path PUT status.
G="$FXT/gh"; R=example-org/cromford
if [ "${1:-}" = api ] && [ "${2:-}" = -i ] && [ "${3:-}" = -X ]; then
  m="$4"; p="$5"; path="${p%%\?*}"; f="${path#repos/$R/contents/}"
  if [ "$m" = GET ] && [ "$f" != "$path" ] && [ -d "$G/repo/$f" ]; then
    printf '%s %s\n' "$m" "$p" >> "$FXT/gh.log"
    s=$(cat "$G/listing.status" 2>/dev/null || echo 200)
    [ "$s" = 200 ] || { restpr --raw "$s" '{"message":"fixture listing refused"}'; exit 0; }
    restpr --raw 200 "$(cd "$G/repo/$f" && for n in *; do printf '%s\n' "$n"; done | jq -Rnc --arg d "$f" '[inputs | {name:., path:($d + "/" + .), type:"file", sha:("sha-fixture-" + .)}]')"
    exit 0
  fi
  if [ "$m" = PUT ] && [ "$f" != "$path" ] && [ -f "$G/put.status.${f//\//_}" ]; then
    input=""; a=("${@:6}")
    for ((i = 0; i < ${#a[@]}; i++)); do [ "${a[$i]}" = --input ] && input="${a[$((i+1))]}"; done
    printf '%s %s\n' "$m" "$p" >> "$FXT/gh.log"
    if [ -n "$input" ]; then n_in=$(( $(ls "$G"/in.*.json 2>/dev/null | wc -l) + 1 )); cp "$input" "$G/in.$n_in.json"; printf '%s %s in.%s\n' "$m" "$p" "$n_in" >> "$FXT/gh.in.log"; fi
    restpr --raw "$(cat "$G/put.status.${f//\//_}")" '{"message":"fixture put refused"}'; exit 0
  fi
fi
exec "$FXT/fakebin/gh" "$@"
SH
chmod +x "$T/wbin/gh"
export PATH="$T/wbin:$PATH"

# real_repo: the fake main holds the REAL renders and fragment dirs.
real_repo() {
  cp "$DIR/prompts/build-discipline.md" "$DIR/prompts/plan-contract.md" "$T/gh/repo/prompts/" \
    && cp -r "$DIR/prompts/build-discipline.d" "$DIR/prompts/plan-contract.d" "$T/gh/repo/prompts/" || bad "real_repo copy failed"
}
# apply_puts <tree>: a fresh split tree with every PUT body written to its path.
apply_puts() {
  local a="$1" i p
  scratch_rm "$a" || exit 1
  split_tree "$a" || bad "split_tree $a failed"
  for i in $(seq 1 "$(grep -c '^PUT ' "$T/gh.in.log" 2>/dev/null || echo 0)"); do
    p=$(put_path "$i"); p="${p#repos/$R/contents/}"
    put_content "$i" > "$a/$p"
  done
}
puts()  { local c; c=$(grep -c '^PUT ' "$T/gh.log" 2>/dev/null); printf '%s' "${c:-0}"; }
lineno() { grep -nF -m1 "$1" "$T/gh.log" | cut -d: -f1; }
BDFRAG="prompts/build-discipline.d/$NEXTBD-lesson-test-cannot-fail.md"
PCFRAG="prompts/plan-contract.d/$TEN"

# ═════ W3: builder-rule, listing 200 ═════════════════════════════════════════
reset; real_repo
trig test-cannot-fail 3
printf '%s\n' "$BUILDER" > "$T/answer"
run
eq "W3 one PR" "$(ghn POST "repos/$R/pulls")" 1
eq "W3 two PUTs" "$(puts)" 2
eq "W3 PUT 1 is the new fragment" "$(put_path 1)" "repos/$R/contents/$BDFRAG"
eq "W3 PUT 2 is the render" "$(put_path 2)" "repos/$R/contents/prompts/build-discipline.md"
L1=$(lineno "PUT repos/$R/contents/$BDFRAG"); L2=$(lineno "PUT repos/$R/contents/prompts/build-discipline.md"); L3=$(lineno "POST repos/$R/pulls")
check "W3 order: fragment PUT, render PUT, PR POST" '[ -n "$L1" ] && [ -n "$L2" ] && [ -n "$L3" ] && [ "$L1" -lt "$L2" ] && [ "$L2" -lt "$L3" ]'
eq "W3 the fragment's line 1" "$(put_content 1 | head -n1)" "applies: always"
check "W3 the fragment carries the rule" 'put_content 1 | grep -qF "Break the code each new test pins"'
check "W3 the fragment PUT is on the lesson branch" 'f=$(grep "^PUT " "$T/gh.in.log" | sed -n 1p | awk "{print \$3}"); jq -e ".branch | startswith(\"harness/lesson-test-cannot-fail-\")" "$T/gh/$f.json" >/dev/null'
apply_puts "$T/apply"
rs_check "$T/apply"; eq "W3 render-split --check on the applied tree" "$?" 0
eq "W3 open" "$(led_st test-cannot-fail)" open

# W3b: no build-discipline.d on main (the listing 404): one PUT, as today.
reset
trig test-cannot-fail 3
printf '%s\n' "$BUILDER" > "$T/answer"
run
eq "W3b one PUT" "$(puts)" 1
eq "W3b the PUT is the render" "$(put_path 1)" "repos/$R/contents/prompts/build-discipline.md"
eq "W3b one PR" "$(ghn POST "repos/$R/pulls")" 1

# ═════ W4: plan-lesson, listing 200 ══════════════════════════════════════════
reset; real_repo
trig test-cannot-fail 3
printf '%s\n' "$PLAN" > "$T/answer"
run
eq "W4 one PR" "$(ghn POST "repos/$R/pulls")" 1
eq "W4 two PUTs" "$(puts)" 2
eq "W4 PUT 1 is the -10- fragment" "$(put_path 1)" "repos/$R/contents/$PCFRAG"
eq "W4 PUT 2 is the render" "$(put_path 2)" "repos/$R/contents/prompts/plan-contract.md"
check "W4 the fragment PUT carries the branch blob sha" 'f=$(grep "^PUT " "$T/gh.in.log" | sed -n 1p | awk "{print \$3}"); jq -e ".sha | startswith(\"blob-harness/lesson-\")" "$T/gh/$f.json" >/dev/null'
eq "W4 the fragment keeps its header" "$(put_content 1 | head -n1)" "applies: always"
check "W4 the bullet is in the fragment" 'put_content 1 | grep -qF "(lesson-propose: test-cannot-fail)"'
apply_puts "$T/apply"
rs_check "$T/apply"; eq "W4 render-split --check on the applied tree" "$?" 0

# W4b: no `- docs/OPERATING` bullet in §10: the fragment gets the bullet at its end.
reset; real_repo
sed -i '/^- docs\/OPERATING/d' "$T/gh/repo/$PCFRAG" "$T/gh/repo/prompts/plan-contract.md"
trig test-cannot-fail 3
printf '%s\n' "$PLAN" > "$T/answer"
run
eq "W4b two PUTs" "$(puts)" 2
eq "W4b one PR" "$(ghn POST "repos/$R/pulls")" 1
check "W4b the bullet is the last text line of the fragment" 'put_content 1 | grep -v "^$" | tail -1 | grep -qF "(lesson-propose: test-cannot-fail)"'
apply_puts "$T/apply"
rs_check "$T/apply"; eq "W4b render-split --check on the applied tree" "$?" 0

# W4c: a -10- fragment that does not pair with the render: fragment-pair, no PUT.
reset; real_repo
printf -- '- fixture drift line only in the fragment.\n' >> "$T/gh/repo/$PCFRAG"
trig test-cannot-fail 3
printf '%s\n' "$PLAN" > "$T/answer"
run
eq "W4c no PUT" "$(puts)" 0
eq "W4c no PR" "$(ghn POST "repos/$R/pulls")" 0
check "W4c the log names fragment-pair" 'grep -qF "delivery failed at fragment-pair" "$H/logs/lesson-propose.log"'
eq "W4c undelivered" "$(led_st test-cannot-fail)" undelivered

# ═════ W5: the listing fails, or the second PUT fails ════════════════════════
for st in 500 429 403; do
  reset; real_repo
  echo "$st" > "$T/gh/listing.status"
  trig test-cannot-fail 3
  printf '%s\n' "$BUILDER" > "$T/answer"
  run
  eq "W5 listing $st: no PUT" "$(puts)" 0
  eq "W5 listing $st: no PR" "$(ghn POST "repos/$R/pulls")" 0
  check "W5 listing $st: the log names DELIVER_STEP fragments" 'grep -qF "delivery failed at fragments (http $st" "$H/logs/lesson-propose.log"'
  eq "W5 listing $st: undelivered" "$(led_st test-cannot-fail)" undelivered
done
reset; real_repo
echo 500 > "$T/gh/put.status.prompts_build-discipline.md"
trig test-cannot-fail 3
printf '%s\n' "$BUILDER" > "$T/answer"
run
eq "W5b fragment PUT, then the render PUT" "$(puts)" 2
eq "W5b render PUT 500: no PR POST" "$(ghn POST "repos/$R/pulls")" 0
check "W5b the log names the render PUT" 'grep -qF "delivery failed at contents (http 500" "$H/logs/lesson-propose.log"'
reset; real_repo
echo 500 > "$T/gh/put.status.${BDFRAG//\//_}"
trig test-cannot-fail 3
printf '%s\n' "$BUILDER" > "$T/answer"
run
eq "W5c fragment PUT 500: no render PUT" "$(puts)" 1
eq "W5c no PR POST" "$(ghn POST "repos/$R/pulls")" 0

# ═════ W6: bin/lesson-measure.sh lm_open_removal ═════════════════════════════
W6="$T/w6"; mkdir -p "$W6"
{ sed -n '/^rest() /p;/^why() /p;/^dash() /p' "$MEASURE"; sed -n '/^lm_drop() {/,/^}/p;/^lm_open_removal() {/,/^}/p' "$MEASURE"; } > "$W6/fns.sh"
[ "$(grep -c '^lm_open_removal() {' "$W6/fns.sh")" = 1 ] && ok || bad "W6 could not extract lm_open_removal from bin/lesson-measure.sh"
ROW='{"id":7,"category":"test-cannot-fail","superseded_by_type":"check","superseded_by":9,"superseded_by_url":"https://github.com/example-org/cromford/issues/1","url":"https://github.com/example-org/cromford/pull/2","number":2,"merged_at":"2026-10-01T00:00:00Z"}'
# add_bullet <file>: a lesson bullet above the §10 `- docs/OPERATING` bullet.
add_bullet() {
  awk '/^- docs\/OPERATING/ && !d { print "- A fixture lesson bullet. (lesson-propose: test-cannot-fail)"; d = 1 } { print }' "$1" > "$1.tmp" && mv "$1.tmp" "$1"
}
w6_run() {
  scratch_rm "$W6/tmp" || exit 1; mkdir -p "$W6/tmp"
  cp "$T/gh/repo/prompts/plan-contract.md" "$W6/tmp/orig.md"
  ( env HARNESS_TEST_SANDBOX=1 bash -c '
      set -uo pipefail
      . "$1/bin/lib/gh-rest.sh" || exit 9
      . "$1/bin/lib/split-pair.sh" || exit 9
      . "$2"
      REPO=example-org/cromford BASE=main PLAN_FILE=prompts/plan-contract.md TMPD="$3"
      lm_drop test-cannot-fail "$TMPD/orig.md" "$TMPD/new.md" || { echo "DROP_RC=$?"; exit 0; }
      rc=0; DELIVER_STEP=""; lm_open_removal "$4" || rc=$?
      printf "RC=%s\nSTEP=%s\n" "$rc" "$DELIVER_STEP"
    ' _ "$DIR" "$W6/fns.sh" "$W6/tmp" "$ROW" ) > "$W6/out" 2>&1
}
reset; real_repo
add_bullet "$T/gh/repo/$PCFRAG"; add_bullet "$T/gh/repo/prompts/plan-contract.md"
w6_run
check "W6 rc 0" 'grep -qx "RC=0" "$W6/out"'
eq "W6 two PUTs" "$(puts)" 2
eq "W6 PUT 1 is the -10- fragment" "$(put_path 1)" "repos/$R/contents/$PCFRAG"
eq "W6 PUT 2 is the render" "$(put_path 2)" "repos/$R/contents/prompts/plan-contract.md"
check "W6 the PR POST follows both PUTs" '[ "$(lineno "PUT repos/$R/contents/prompts/plan-contract.md")" -lt "$(lineno "POST repos/$R/pulls")" ]'
check "W6 the bullet left the fragment" '! grep -qF "A fixture lesson bullet" <<<"$(put_content 1)"'
apply_puts "$T/apply"
rs_check "$T/apply"; eq "W6 render-split --check on the applied tree" "$?" 0
check "W6 the applied render is the real one again" 'cmp -s "$T/apply/prompts/plan-contract.md" "$DIR/prompts/plan-contract.md"'

# W6b: no plan-contract.d on main (404): one PUT, as today.
reset; add_bullet "$T/gh/repo/prompts/plan-contract.md"
w6_run
check "W6b rc 0" 'grep -qx "RC=0" "$W6/out"'
eq "W6b one PUT" "$(puts)" 1
eq "W6b the PUT is the render" "$(put_path 1)" "repos/$R/contents/prompts/plan-contract.md"

# W6c: the listing 500: no PUT, DELIVER_STEP fragments.
reset; real_repo
add_bullet "$T/gh/repo/$PCFRAG"; add_bullet "$T/gh/repo/prompts/plan-contract.md"
echo 500 > "$T/gh/listing.status"
w6_run
check "W6c rc 1, DELIVER_STEP fragments" 'grep -qx "RC=1" "$W6/out" && grep -q "^STEP=fragments (http 500" "$W6/out"'
eq "W6c no PUT" "$(puts)" 0

# W6d: the bullet only in the render: fragment-pair, no PUT.
reset; real_repo
add_bullet "$T/gh/repo/prompts/plan-contract.md"
w6_run
check "W6d rc 1, DELIVER_STEP fragment-pair" 'grep -qx "RC=1" "$W6/out" && grep -qx "STEP=fragment-pair" "$W6/out"'
eq "W6d no PUT" "$(puts)" 0

echo "$LP_NAME: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
