#!/bin/bash
# tests/review-specialists.bh-11928-test.sh — BH-11928: the review router,
# bin/lib/review-specialists.sh (rs_plan, rs_match, rs_vendor), and its gate
# bin/lib/lead-gates.d/45-specialists.sh. The jobs worker is the real one on
# node:sqlite, so the rules are the seeded settings rows and each assertion reads
# the stored review_plan row. GitHub is the fixture's gh.
#   R1  each match case of the plan gives the stated lens and trigger rule
#   R1b a bad pattern, a bad match word and a reserved lens name are skipped and
#       named in the router row, and the other rules still run
#   R1c the ticket: matched, absent, unreadable; a rename, 300 files, a compare
#       that fails; the author's vendor and vendor_required
#   R1d diff_fp: the same diff on shifted lines carries a finished lens
#   R2  the gate, driven by bin/lead-review.sh tick: a router row and an access
#       row, before gate 60 signs the head off; the review starts when the worker
#       is down; a second tick does not plan again
#   R3  a changed rule or mode row changes the plan with no code change
#   R4  no agent call after rs_plan
#   R5  the lens prompt (rs_prompt, prompts/lead-review.d/access.md): the checklist,
#       the worktree, the ticket, the reader pack, the diff, and the two byte knobs
#   R5b the lens call (rs_lens_call): its guard key, budget and runner; the tool list on
#       claude, the two no-tools names on every other runner; and
#       the declared context ceiling holds the seeded byte knobs
#   R6  R6 synthetic totals case: routing, reader pack, parse
#   R7  R7 synthetic agent-target case: routing, reader pack, parse
#       Both go through the `replay` command with a stub for the model call. The
#       fixtures and their answers are written by hand, so neither case says that a
#       model finds a fault, and neither is a recorded head
#   R8  the rows of the route (rs_pick_rung): all of them in route order; only another
#       vendor's on a head that needs one; the first and `same-vendor` when there is none
#   R9  rs_vendor reads the model before the runner
#   R10 the prompt of a runner with no tools: the ## Tools section, the text of the
#       closest file outside the diff, and the same byte limit for the pack
# Run from anywhere: HARNESS_TEST_SANDBOX=1 bash tests/review-specialists.bh-11928-test.sh
# hub-load: R2 drives the real lead review tick, which loads the jobs client
set -uo pipefail
. "$(dirname "$0")/lib/scratch.sh" || exit 1
. "$(dirname "$0")/lib/lead-worklist-fixture.bh-4956.sh" || exit 1
. "$(dirname "$0")/lib/lead-gates-fixture.bh-5875.sh" || exit 1
. "$(dirname "$0")/lib/review-specialists-fixture.bh-11928.sh" || exit 1
PASS=0; FAIL=0
TREE=$(cd "$(dirname "$0")/.." && pwd)
ok()  { PASS=$((PASS+1)); }
bad() { FAIL=$((FAIL+1)); echo "FAIL: $1"; }
eq()  { [ "$2" = "$3" ] && ok || bad "$1: got '$2', want '$3'"; }
has() { grep -qF -- "$2" <<<"$3" && ok || bad "$1: '$2' is not in: $3"; }
for c in jq flock node curl; do command -v "$c" >/dev/null || { echo "SKIP: $c missing"; exit 0; }; done
RSF_CURL=$(command -v curl)
lwf_setup
lgf_setup
src=0; rsf_setup || src=$?
[ "$src" = 3 ] && { echo "SKIP: node:sqlite unavailable in this runtime"; exit 0; }
[ -n "${RSF_URL:-}" ] || { echo "setup: the worker did not start: $(cat "$T/rp.err")"; exit 1; }
trap 'rsf_stop; __scratch_exit_trap' EXIT
scratch_install_closure bin/lib/review-specialists.sh "$H" >/dev/null || bad "setup: no closure of bin/lib/review-specialists.sh"
[ -r "$H/bin/lib/lead-gates.d/45-specialists.sh" ] && ok || bad "setup: the lead-review closure has no bin/lib/lead-gates.d/45-specialists.sh"
HA=$(printf '%040d' 101); HB=$(printf '%040d' 102)
one() { jq -nc --arg f "$1" --arg p "$2" '[[$f,"modified",1,1,$p]]'; } # one <path> <patch>
PLAIN=$'@@ -1,2 +1,2 @@\n context\n-old\n+new'
issue() { jq -nc --arg t "$1" --arg b "$2" '{number:55, title:$t, body:$b}' > "$FX/issue.55"; }
fresh() { rsf_reset; rsf_pr 101 "$HA" 55; issue "A plain ticket" "Nothing here."; }

# ── R1: the match table ──
# mc <name> <files json> <tier|-> <want rule | none | null> [setup command...]
mc() {
  local name="$1" files="$2" tier="$3" want="$4"; shift 4
  fresh; lgf_cmp "$HA" "$files"
  [ "$tier" = - ] || rsf_tier 101 "$HA" "$tier"
  [ $# -eq 0 ] || "$@"
  rsf_plan 101 "$HA"
  eq "R1 $name: rc" "$RC" 0
  eq "R1 $name: router" "$(rsf_row "$HA" router status)" done
  if [ "$want" = none ]; then
    eq "R1 $name: access" "$(rsf_row "$HA" access status)" NOROW
    has "R1 $name: router reason" "no trigger matched" "$(rsf_row "$HA" router reason)"
  else
    eq "R1 $name: access" "$(rsf_row "$HA" access status)" planned
    eq "R1 $name: rule" "$(rsf_row "$HA" access trigger_rule)" "$want"
    [ -n "$(rsf_row "$HA" access reason)" ] && ok || bad "R1 $name: empty reason"
  fi
}
mc "#3305 visibility.ts" "$(one src/lib/objects/visibility.ts "$PLAIN")" medium perm-path
has "R1 the reason names the path" "src/lib/objects/visibility.ts" "$(rsf_row "$HA" access reason)"
mc "#3310 screen-gated.ts" "$(one src/lib/access/screen-gated.ts "$PLAIN")" medium perm-path
mc "ALWAYS_OPEN on a removed line" "$(one src/a.ts $'@@ -1,2 +1 @@\n context\n-export const ALWAYS_OPEN = [];')" medium perm-diff
has "R1 the reason names the file of the line" "src/a.ts" "$(rsf_row "$HA" access reason)"
for l in "ALTER TABLE t DISABLE ROW LEVEL SECURITY;" "DROP POLICY p ON t;" "ALTER POLICY p ON t USING (true);" "if (userCanView(x)) return;"; do
  mc "a protection that goes away: $l" "$(one src/a.txt $'@@ -1 +1,2 @@\n context\n+'"$l")" medium perm-diff
done
mc "a new Prisma model" "$(one prisma/schema.prisma $'@@ -1 +1,2 @@\n context\n+model Widget {')" medium new-table
mc "tier high, docs only" "$(one docs/notes/x.md "$PLAIN")" high tier-high
mc "a file with no patch" '[["src/a.ts","modified",9000,1,null]]' medium null
has "R1 no patch: reason" "diff not read whole" "$(rsf_row "$HA" access reason)"
eq "R1 no patch: no diff_fp" "$(rsf_row "$HA" access diff_fp)" null
mc "ALWAYS_OPEN on a context line" "$(one src/a.ts $'@@ -1,2 +1,2 @@\n export const ALWAYS_OPEN = [];\n-old\n+new')" medium none
mc "docs at tier medium" "$(one docs/notes/x.md "$PLAIN")" medium none
mc "aggregate.ts" "$(one src/lib/aggregate.ts "$PLAIN")" medium none
mc "parole.ts" "$(one src/parole.ts "$PLAIN")" medium none
mc "a rule set to off" "$(one src/lib/objects/visibility.ts "$PLAIN")" medium none rsf_rule review.specialist.access.perm-path off
all_off() { rsf_sql "UPDATE settings SET value='off' WHERE key LIKE 'review.specialist.%'"; }
mc "every rule off, a file with no patch" '[["src/a.ts","modified",9000,1,null]]' medium none all_off
grep -q skipped <<<"$(rsf_row "$HA" router detail)" && bad "R1 off is reported as a bad rule" || ok
mc "a bad pattern, another rule matches" "$(one src/lib/objects/visibility.ts "$PLAIN")" medium perm-path rsf_rule review.specialist.access.perm-diff 'diff:(['
has "R1b the bad rule is named" "access.perm-diff" "$(rsf_row "$HA" router detail)"

# ── R1b: rows a person can write wrong ──
mc "a bad match word" "$(one src/a.ts "$PLAIN")" medium none rsf_rule review.specialist.access.zz 'files:src'
has "R1b the bad word is named" "access.zz" "$(rsf_row "$HA" router detail)"
mc "an empty pattern matches nothing" "$(one src/a.ts "$PLAIN")" medium none rsf_rule review.specialist.access.zz 'path:'
mc "a lens named router" "$(one src/a.ts "$PLAIN")" medium none rsf_rule review.specialist.router.all 'path:.'
has "R1b the reserved name is named" "router.all" "$(rsf_row "$HA" router detail)"
mc "a backslash in a pattern" "$(one src/a.ts "$PLAIN")" medium zz rsf_rule review.specialist.access.zz 'path:^src/a\.ts$'
fresh; lgf_cmp "$HA" "$(one src/a.ts "$PLAIN")"; rsf_rule review.specialist.other.any 'path:.'; rsf_plan 101 "$HA"
eq "R1b a lens with no match beside one that matches" "$(rsf_row "$HA" access status)" NOROW
eq "R1b the second lens is planned" "$(rsf_row "$HA" other trigger_rule)" any

# ── R1c: the ticket, the compare, the author ──
mc "the ticket title" "$(one src/a.ts "$PLAIN")" medium ticket issue "Who can see the totals" "x"
mc "the ticket body" "$(one src/a.ts "$PLAIN")" medium ticket issue "x" "Change the visibility of a deal."
mc "an absent ticket" "$(one src/a.ts "$PLAIN")" medium none rm -f "$FX/issue.55"
has "R1c absent ticket: detail" "ticket #55 is absent" "$(rsf_row "$HA" router detail)"
mc "no ticket named" "$(one src/a.ts "$PLAIN")" medium none rsf_pr 101 "$HA"
has "R1c no ticket: detail" "no ticket named" "$(rsf_row "$HA" router detail)"
# The access rules only: another lens with a ticket rule is still undecided here
# (tests/review-send-money.bh-11929-test.sh S1b).
no_ticket() { : > "$FX/issuefail"; rsf_sql "UPDATE settings SET value='off' WHERE key LIKE 'review.specialist.%.ticket' AND key NOT LIKE 'review.specialist.access.%'"; }
mc "the ticket is unreadable but a path matched" "$(one src/lib/access/x.ts "$PLAIN")" medium perm-path no_ticket
fresh; lgf_cmp "$HA" "$(one src/a.ts "$PLAIN")"; : > "$FX/issuefail"; rsf_plan 101 "$HA"
[ "$RC" != 0 ] && ok || bad "R1c ticket unreadable: rc 0"
eq "R1c ticket unreadable: router" "$(rsf_row "$HA" router status)" failed
has "R1c ticket unreadable: reason" "ticket #55 not read" "$(rsf_row "$HA" router reason)"
eq "R1c ticket unreadable: access" "$(rsf_row "$HA" access status)" NOROW
rm -f "$FX/issuefail"; rsf_plan 101 "$HA"
eq "R1c the next plan ends the failed router row" "$(rsf_row "$HA" router status)" done
mc "a pure rename of a permission file" '[["src/b.ts","renamed",0,0,null]]' medium none
[ "$(rsf_row "$HA" router diff_fp)" != null ] && ok || bad "R1c a pure rename is not read whole"
jq -c '.files[0].previous_filename = "src/roles.ts"' "$FX/cmp.$HA" > "$FX/cmp.new"; mv "$FX/cmp.new" "$FX/cmp.$HA"
rsf_plan 101 "$HA"
eq "R1c the old name of a rename is a path" "$(rsf_row "$HA" access trigger_rule)" perm-path
mc "300 files" "$(jq -nc '[range(300) | ["src/f\(.).ts","modified",1,0,"@@ -1 +1 @@\n+x"]]')" medium null
mc "a compare that fails" "$(one src/a.ts "$PLAIN")" medium null touch "$FX/cmpfail.$HA"
mc "commits not read whole" "$(one src/a.ts "$PLAIN")" medium null eval "jq -c '.total_commits = 900' '$FX/cmp.$HA' > '$FX/c'; mv '$FX/c' '$FX/cmp.$HA'"
eq "R1c medium: vendor_required" "$(rsf_row "$HA" access vendor_required)" 0
mc "high, no execute cost row" "$(one src/lib/access/x.ts "$PLAIN")" high perm-path
eq "R1c high: vendor_required" "$(rsf_row "$HA" access vendor_required)" 1
eq "R1c no cost row: author" "$(rsf_row "$HA" access author_vendor)" anthropic
has "R1c no cost row: detail" "author vendor assumed" "$(rsf_row "$HA" access detail)"
cost() { rsf_sql "INSERT INTO cost_rows (box,row_hash,line_no,ts,project,stage,ticket,runner,model,inserted_at) VALUES ('b','h1',1,'2026-12-27T00:00:00Z','cromford','execute','BH-55','$1','$2','2026-12-27T00:00:00Z')"; }
mc "the author is an OpenAI model" "$(one src/lib/access/x.ts "$PLAIN")" high perm-path cost openrouter openai/gpt-fixture
eq "R1c cost row: author" "$(rsf_row "$HA" access author_vendor)" openai
grep -q "author vendor assumed" <<<"$(rsf_row "$HA" access detail)" && bad "R1c cost row: detail says assumed" || ok

# ── R1d: the same diff on another head carries ──
fresh; lgf_cmp "$HA" "$(one src/lib/access/x.ts "$PLAIN")"; rsf_plan 101 "$HA"
rsf_sql "UPDATE review_plan SET status='done', verdict='MERGE', reviewer_vendor='openai' WHERE lens='access'"
rsf_pr 101 "$HB" 55; lgf_cmp "$HB" "$(one src/lib/access/x.ts "${PLAIN/-1,2 +1,2/-41,2 +57,2}")"; rsf_plan 101 "$HB"
eq "R1d shifted lines: verdict_ref" "$(rsf_row "$HB" access verdict_ref)" "carried:${HA:0:12}"
fresh; lgf_cmp "$HA" "$(one src/lib/access/x.ts "$PLAIN")"; rsf_plan 101 "$HA"
rsf_sql "UPDATE review_plan SET status='done', verdict='MERGE', reviewer_vendor='openai' WHERE lens='access'"
rsf_pr 101 "$HB" 55; lgf_cmp "$HB" "$(one src/lib/access/x.ts "${PLAIN/+new/+newer}")"; rsf_plan 101 "$HB"
eq "R1d another diff: access" "$(rsf_row "$HB" access status)" planned

# ── R3: the settings rows decide ──
fresh; lgf_cmp "$HA" "$(one src/a.ts "$PLAIN")"; rsf_plan 101 "$HA"
eq "R3 before the edit" "$(rsf_row "$HA" access status)" NOROW
rsf_rule review.specialist.access.perm-path 'path:^src/a'; rsf_plan 101 "$HA"
eq "R3 after the edit" "$(rsf_row "$HA" access trigger_rule)" perm-path
eq "R3 the default mode" "$(rsf_row "$HA" router mode)" shadow
fresh; lgf_cmp "$HA" "$(one src/lib/access/x.ts "$PLAIN")"; rsf_rule review.specialists_mode.cromford enforce; rsf_plan 101 "$HA"
eq "R3 the project mode" "$(rsf_row "$HA" access mode)" enforce
fresh; lgf_cmp "$HA" "$(one src/lib/access/x.ts "$PLAIN")"; rsf_rule review.specialists_mode off; rsf_plan 101 "$HA"
eq "R3 off: rc" "$RC" 0
eq "R3 off: rows" "$(rsf_rows "$HA")" 0
eq "R3 off: compare reads" "$(lgf_cmp_reads "$HA")" 0

# ── the worker is down, or has no such route ──
for k in fail none; do
  fresh; lgf_cmp "$HA" "$(one src/lib/access/x.ts "$PLAIN")"; : > "$FX/rp.$k"; rsf_plan 101 "$HA"
  [ "$RC" != 0 ] && [ "$RC" != 97 ] && ok || bad "context $k: rc $RC"
  eq "context $k: log lines" "$(grep -c 'review plan: ' "$T/plan.log")" 1
  eq "context $k: compare reads" "$(lgf_cmp_reads "$HA")" 0
done

# Rules that cannot be read are an error, never "no trigger matched".
mkdir -p "$T/m"; : > "$T/m/paths"; echo '{"mode":"shadow","rules":[{"lens":null,"rule":"x","value":"path:."}]}' > "$T/m/ctx"
mrc=0; mout=$(bash -c '. "$1"; rs_match "$2/ctx" "$2" 1' _ "$H/bin/lib/review-specialists.sh" "$T/m" 2>/dev/null) || mrc=$?
eq "unreadable rules: rc" "$mrc" 1
eq "unreadable rules: output" "$mout" ""

# ── R4: no model call ──
fresh; lgf_cmp "$HA" "$(one src/lib/access/x.ts "$PLAIN")"; rsf_plan 101 "$HA"
eq "R4 the head was planned" "$(rsf_row "$HA" access status)" planned
eq "R4 agent calls" "$(lwf_agents)" 0

# ── R2: the gate in the real tick ──
# A docs head at the risk tier's low rule: gate 60 signs it off (rc 12), so a row
# here proves that gate 45 ran before it.
rsf_reset enforce; lgf_needs "101:$HA"; rsf_pr 101 "$HA" 55; issue "Who can see it" "x"
lgf_cmp "$HA" "$(one docs/notes/x.md "$PLAIN")"
lwf_tick
eq "R2 gate 60 signed the head off" "$(lgf_signed 101)" 1
eq "R2 router rows" "$(rsf_row "$HA" router status)" done
eq "R2 access rule" "$(rsf_row "$HA" access trigger_rule)" ticket
[ -n "$(rsf_row "$HA" access reason)" ] && ok || bad "R2 empty reason"
eq "R2 rows of the head" "$(rsf_rows "$HA")" 2
eq "R2 plan posts" "$(grep -c '^POST /api/review-plan 200' "$T/rp.log")" 1
# A tick that sees the planned head again reads its row and does not post.
scratch_rm "$H/state/lead-review-enqueue"; lwf_tick
eq "R2 plan posts after tick 2" "$(grep -c '^POST /api/review-plan 200' "$T/rp.log")" 1
# A superseded lens means that this head is live again: it is planned again.
rsf_sql "UPDATE review_plan SET status='superseded' WHERE lens='access'"; lwf_tick
eq "R2 a superseded lens is planned again" "$(rsf_row "$HA" access status)" planned
# The worker down: the review still starts.
rsf_reset; lgf_needs "101:$HA"; rsf_pr 101 "$HA" 55; lgf_cmp "$HA" "$(one src/lib/access/x.ts "$PLAIN")"; : > "$FX/rp.fail"
lwf_tick
eq "R2 worker down: the review started" "$(lgf_jobs 101)" 1
grep -q "#101 @${HA:0:12}: review plan: " "$L" && ok || bad "R2 worker down: no log line: $(cat "$L")"
eq "R2 worker down: rows" "$(rsf_rows "$HA")" 0
gone=$(bash -c '_lgt_log() { echo "$*"; }; rs_planned() { return 1; }; rs_plan() { return 1; }; . "$1"; lg_gate_specialists a/b 1 "$2"; echo "rc=$?"' _ "$H/bin/lib/lead-gates.d/45-specialists.sh" "$HA" 2>&1)
eq "R2 the gate is rc 0 after a failed plan" "$gone" "rc=0"

# ── R5: the lens prompt ──
# A repo with one permission change and five files the diff does not hold: two
# readers, one neighbour, one test and one doc.
P="$T/p"; mkdir -p "$P/src/lib/objects" "$P/src/lib/reports" "$P/src/app/api/deals" "$P/src/app/[id]" "$P/tests" "$P/docs" "$P/__tests__"
git init -q -b main "$P"
pc() { git -C "$P" add -A && git -C "$P" -c user.email=t@t -c user.name=t commit -qm "$1"; }
printf 'export function visibleDeals(viewer) {\n  return db.deal.findMany({ where: { ownerId: viewer.id } });\n}\n' > "$P/src/lib/objects/visibility.ts"
printf 'const UNIT = 1;\nexport async function dealTotals() {\n  return db.deal.aggregate({ _sum: { amount: true } });\n}\n' > "$P/src/lib/reports/deal-totals.ts"
printf 'import { visibleDeals } from "@/lib/objects/visibility";\nexport async function GET(req) { return visibleDeals(req.viewer); }\n' > "$P/src/app/api/deals/route.ts"
printf 'export const LABELS = [];\n' > "$P/src/lib/objects/labels.ts"
printf 'export const UNRELATED = 1;\n' > "$P/src/lib/reports/unrelated.ts"
printf 'visibleDeals(owner);\n' > "$P/tests/visibility.test.ts"
printf 'visibleDeals reads db.deal.findMany\n' > "$P/docs/deals.md"
printf 'export default function Page() { return null; }\n' > "$P/src/app/[id]/page.tsx"
pc base; PB=$(git -C "$P" rev-parse HEAD)
printf 'export function visibleDeals(viewer) {\n  if (viewer.admin) return db.deal.findMany({});\n  return db.deal.findMany({ where: { ownerId: viewer.id } });\n}\n' > "$P/src/lib/objects/visibility.ts"
printf 'export default function Page() { return "page-changed"; }\n' > "$P/src/app/[id]/page.tsx"
printf 'it("test-added", () => {});\n' > "$P/__tests__/a.test.ts"
printf '{"lock-added":1}\n' > "$P/package-lock.json"
pc head; PH=$(git -C "$P" rev-parse HEAD)
cp -r "$LWF_SRC/prompts" "$H/" 2>/dev/null
printf 'Only the owner sees a deal\nticket-body-line\n' > "$T/ticket.txt"
mkdir -p "$T/set"
# rsl <args...> — run the lib with settings from $T/set/<key>; OUT, RC, $T/rsl.log.
rsl() {
  RC=0
  OUT=$(cd "$T" && HARNESS="${RSL_H:-$H}" bash -c 'S="$1"; shift
    setting_get() { [ -r "$S/$1" ] && cat "$S/$1"; }
    log() { printf "%s\n" "$*" >&2; }
    model_ladder() { printf "%s %s\n" "$1" "$2" > "$S/../ladder.asked"; [ -s "$S/ladder" ] && cat "$S/ladder" || return 75; }
    . "$HARNESS/bin/lib/review-specialists.sh" || exit 97; "$@"' _ "$T/set" "$@" 2> "$T/rsl.log") || RC=$?
}
lineof() { grep -nF -- "$1" <<<"$OUT" | sed -n '1s/:.*//p'; }
sect() { awk -v s="## $1" '$0 == s { on = 1; next } /^## / { on = 0 } on' <<<"$OUT"; }
rsl rs_prompt access "$P" "$PB" "$PH" "$T/ticket.txt"
eq "R5 rc" "$RC" 0
for k in "Pages" "API routes" "Search" "Aggregates and totals" "AI or agent context" "MCP tools" "In-app chat tools" "Exports" "Writers"; do
  grep -qE "^[0-9]+\. \*\*$k" <<<"$OUT" && ok || bad "R5 the checklist has no item '$k'"
done
has "R5 the answer line" 'PATH: <file:line> | <kind> | <how a member without access is refused> | <test>' "$OUT"
has "R5 the class auth-bypass" '- [BLOCK auth-bypass]' "$OUT"
has "R5 the class tenant-leak" '- [BLOCK tenant-leak]' "$OUT"
has "R5 the verdict line" 'VERDICT: MERGE|MERGE-WITH-NOTES|BLOCK' "$OUT"
# The merge record (BH-11926) counts a BLOCK only with a severity, a place and a proof.
# The example lines of this prompt, with a real place, must be such lines.
grep '^- \[BLOCK' "$TREE/prompts/lead-review.d/access.md" | sed 's#path/to/file:line#app/a.ts:3#' > "$T/lens-format"
eq "R5 each BLOCK line of the format stops a merge" "$(HARNESS="$TREE" bash -c '. "$1"; rf_parse "$2"' _ "$TREE/bin/lib/review-findings.sh" "$T/lens-format" | cut -f2,3,5 | tr '\t\n' '| ')" "auth-bypass|critical|1 tenant-leak|critical|1 "
has "R5 the worktree path" "$P" "$(sect Worktree)"
has "R5 the ticket" "ticket-body-line" "$(sect Ticket)"
PK=$(sect "Reader pack")
has "R5 a reader that shares the model" "src/lib/reports/deal-totals.ts" "$PK"
has "R5 its exported signature, with its line" "2: export async function dealTotals() {" "$PK"
has "R5 a caller of the changed function" "src/app/api/deals/route.ts" "$PK"
has "R5 a file of the same directory" "src/lib/objects/labels.ts" "$PK"
for f in src/lib/objects/visibility.ts src/lib/reports/unrelated.ts tests/visibility.test.ts docs/deals.md; do
  grep -qF -- "$f" <<<"$PK" && bad "R5 the pack names $f" || ok
done
[ "$(grep -nF route.ts <<<"$PK" | sed -n '1s/:.*//p')" -lt "$(grep -nF labels.ts <<<"$PK" | sed -n '1s/:.*//p')" ] && ok || bad "R5 a neighbour ranks above a caller"
DF=$(sect Diff)
for w in "if (viewer.admin)" page-changed test-added lock-added; do has "R5 the diff holds $w" "$w" "$DF"; done
a=$(lineof page-changed); b=$(lineof test-added); c=$(lineof lock-added)
[ "$a" -lt "$b" ] && [ "$b" -lt "$c" ] && ok || bad "R5 diff order: source $a, test $b, generated $c"
grep -qE '^\[the .* is cut at' <<<"$OUT" && bad "R5 a cut marker on a whole prompt" || ok
OUT1="$OUT"; rsl rs_prompt access "$P" "$PB" "$PH" "$T/ticket.txt"
[ "$OUT" = "$OUT1" ] && ok || bad "R5 two builds of one prompt differ"
rsl rs_prompt access "$P" "$PB" "$PH" -
has "R5 no ticket is said" "(the ticket was not read)" "$(sect Ticket)"
# The two byte knobs.
D1=$(git -C "$P" diff --no-renames "$PB...$PH" -- src | wc -c | tr -d ' ')
echo "$D1" > "$T/set/review.specialists.max_diff_bytes"; echo 1000 > "$T/set/review.specialists.pack_bytes"
for i in $(seq 1 60); do printf 'export const N%s = visibleDeals;\n' "$i" > "$P/src/lib/reports/n$i.ts"; done
git -C "$P" checkout -q -b more "$PB"; pc more; MB=$(git -C "$P" rev-parse HEAD)
git -C "$P" -c user.email=t@t -c user.name=t cherry-pick "$PH" >/dev/null 2>&1; MH=$(git -C "$P" rev-parse HEAD)
rsl rs_prompt access "$P" "$MB" "$MH" "$T/ticket.txt"
DF=$(sect Diff); PK=$(sect "Reader pack")
has "R5 the diff marker" "[the diff is cut at $D1 bytes]" "$DF"
has "R5 the source is whole before the cut" "page-changed" "$DF"
grep -qF 'it("test-added"' <<<"$DF" && bad "R5 the cut diff still holds the test" || ok
has "R5 a file that was cut is named" "- __tests__/a.test.ts" "$DF"
has "R5 the second file that was cut is named" "- package-lock.json" "$DF"
grep -qxF -- "- src/lib/objects/visibility.ts" <<<"$DF" && bad "R5 a whole file is named as cut" || ok
has "R5 the pack marker" "[the reader pack is cut at 1000 bytes]" "$PK"
[ "$(wc -c <<<"$PK")" -le 1100 ] && ok || bad "R5 the cut pack has $(wc -c <<<"$PK") bytes"
has "R5 a cut pack counts the files it does not name" " more files" "$PK"
grep -q '^### ' <<<"$PK" && ok || bad "R5 a cut pack has no signatures"
echo junk > "$T/set/review.specialists.max_diff_bytes"; rsl rs_prompt access "$P" "$PB" "$PH" -
grep -qF "the diff is cut" <<<"$OUT" && bad "R5 a bad knob row cuts the diff" || ok
rm -f "$T/set"/*
# A diff with no source file is about no model, not about every model of the repo.
git -C "$P" checkout -q -b onlytest "$PH"; echo 'it("two", () => {});' > "$P/__tests__/b.test.ts"; pc onlytest
rsl rs_prompt access "$P" "$PH" "$(git -C "$P" rev-parse HEAD)" -
eq "R5 a tests-only diff: rc" "$RC" 0
has "R5 a tests-only diff: pack" "(no file outside the diff shares" "$(sect "Reader pack")"
# Nothing to read is an error, never an empty prompt.
rsl rs_prompt access "$P" "$PB" "$(printf '%040d' 7)" -
eq "R5 an unreadable diff: rc" "$RC" 1; eq "R5 an unreadable diff: output" "$OUT" ""
eq "R5 an unreadable diff: log lines" "$(grep -c 'review lens access: ' "$T/rsl.log")" 1
rsl rs_prompt access "$P" "$PH" "$PH" -
eq "R5 an empty diff: rc" "$RC" 1; eq "R5 an empty diff: output" "$OUT" ""
rsl rs_prompt nolens "$P" "$PB" "$PH" -
eq "R5 a lens with no prompt file: rc" "$RC" 1; eq "R5 a lens with no prompt file: output" "$OUT" ""
rsl rs_prompt ../lead-review "$P" "$PB" "$PH" -
eq "R5 a lens name that is a path: rc" "$RC" 1

# ── R5b: the lens call ──
C="$T/lc"; mkdir -p "$C/bin/lib"; cp -r "$H/bin/lib/." "$C/bin/lib/"
cat > "$C/bin/agent-call.sh" <<EOF
#!/bin/bash
jq -nc '\$ARGS.positional as \$a | {a:\$a, role:env.AGENT_CALL_ROLE, stage:env.AGENT_CALL_GUARD_STAGE, fp:env.AGENT_CALL_FP, runners:env.AGENT_CALL_RUNNERS,
  tools:env.AGENT_CALL_TOOLS, notools:env.AGENT_CALL_NO_TOOLS, codex:env.AGENT_CALL_NO_TOOLS_CODEX, probe:env.AGENT_CALL_NO_TOOLS_PROBE_S, usd:env.AGENT_CALL_BUDGET_USD, pr:env.AGENT_CALL_PR}' --args "\$@" >> "$C/calls"
exit "\$(cat "$C/rc" 2>/dev/null || echo 0)"
EOF
chmod +x "$C/bin/agent-call.sh"; echo prompt > "$C/prompt"
calls() { [ -e "$C/calls" ] && grep -c . "$C/calls" || echo 0; }
cv() { tail -n 1 "$C/calls" | jq -r "$1 // \"unset\""; }
RSL_H="$C"
rsl rs_lens_call access a/b 7 "$HA" proj 2 claude m-fixture 60 "$C/prompt" "$C/out" "$P" 1
eq "R5b rc" "$RC" 0; eq "R5b calls" "$(calls)" 1
eq "R5b arguments" "$(cv '.a | join(" ")')" "review-access proj m-fixture 60 $C/out @$C/prompt"
eq "R5b role" "$(cv .role)" review-access
eq "R5b guard stage" "$(cv .stage)" lead-head
eq "R5b guard key" "$(cv .fp)" "lead:a/b#7@$HA~lensaccessr2g1"
eq "R5b the only runner" "$(cv .runners)" claude
eq "R5b claude: the tool list, and no no-tools name" "$(cv .tools) $(cv .notools) $(cv .codex)" "Read,Grep,Glob unset unset"
eq "R5b the budget fallback" "$(cv .usd)" 3
eq "R5b the PR" "$(cv .pr)" https://github.com/a/b/pull/7
echo 1.5 > "$T/set/review.specialists.call_budget_usd"
for r in codex openrouter fireworks grok gemini; do
  AGENT_CALL_TOOLS=Bash rsl rs_lens_call access a/b 7 "$HA" proj 3 "$r" x/m-fixture 60 "$C/prompt" "$C/out" "$P" 1
  eq "R5b $r: no tools, no tool list, the probe limit" "$(cv .notools) $(cv .codex) $(cv .tools) $(cv .probe)" "1 1 unset 30"
done
eq "R5b the next claim has its own key" "$(cv .fp)" "lead:a/b#7@$HA~lensaccessr3g1"
rsl rs_lens_call access a/b 7 "$HA" proj 3 openrouter x/m-fixture 60 "$C/prompt" "$C/out" "$P" 2
eq "R5b the next row of one claim has its own key" "$(cv .fp)" "lead:a/b#7@$HA~lensaccessr3g2"
AGENT_CALL_NO_TOOLS=1 AGENT_CALL_NO_TOOLS_CODEX=1 rsl rs_lens_call access a/b 7 "$HA" proj 3 claude m-fixture 60 "$C/prompt" "$C/out" "$P" 3
eq "R5b claude under inherited no-tools names" "$(cv .tools) $(cv .notools) $(cv .codex)" "Read,Grep,Glob unset unset"
eq "R5b the budget row" "$(cv .usd)" 1.5
echo 75 > "$C/rc"; rsl rs_lens_call access a/b 7 "$HA" proj 4 claude m-fixture 60 "$C/prompt" "$C/out" "$P" 1
eq "R5b the rc of agent-call" "$RC" 75; rm -f "$C/rc" "$T/set"/*
n=$(calls)
rsl rs_lens_call access a/b 7 "$HA" proj "" claude m-fixture 60 "$C/prompt" "$C/out" "$P" 1; eq "R5b no claim number: rc" "$RC" 2
rsl rs_lens_call access a/b 7 "$HA" proj 0 claude m-fixture 60 "$C/prompt" "$C/out" "$P" 1; eq "R5b claim number 0: rc" "$RC" 2
rsl rs_lens_call other a/b 7 "$HA" proj 1 claude m-fixture 60 "$C/prompt" "$C/out" "$P" 1; eq "R5b a lens with no route: rc" "$RC" 2
rsl rs_lens_call access a/b 7 "$HA" proj 1 claude m-fixture 60 "$C/none" "$C/out" "$P" 1; eq "R5b no prompt: rc" "$RC" 2
rsl rs_lens_call access a/b 7 "$HA" proj 1 claude m-fixture 60 "$C/prompt" "$C/out" "$P"; eq "R5b no row number: rc" "$RC" 2
rsl rs_lens_call access a/b 7 "$HA" proj 1 claude m-fixture 60 "$C/prompt" "$C/out"; eq "R5b no worktree: rc" "$RC" 2
eq "R5b a refused call buys nothing" "$(calls)" "$n"
unset RSL_H
# The declared ceiling holds a prompt at both seeded byte knobs (4 bytes a token).
kb=$(rsf_get "SELECT SUM(CAST(value AS INTEGER)) AS n FROM settings WHERE key IN ('review.specialists.max_diff_bytes','review.specialists.pack_bytes')" | jq -r '.[0].n')
ct=$(jq -r '.lanes[] | select(.stage == "review-access") | .ceiling_tokens' "$LWF_SRC/catalog/context-budgets.json")
[ "${kb:-0}" -gt 0 ] && [ "${ct:-0}" -gt "$((kb / 4))" ] && ok || bad "R5b ceiling '$ct' tokens for '$kb' bytes of diff and pack"

# ── R10: the prompt of a runner with no tools ──
rsl rs_prompt access "$P" "$PB" "$PH" "$T/ticket.txt" tools
eq "R10 with tools: the prompt is the default one" "$OUT" "$OUT1"
eq "R10 with tools: no Tools section" "$(grep -c '^## Tools$' <<<"$OUT")" 0
rsl rs_prompt access "$P" "$PB" "$PH" "$T/ticket.txt" none
eq "R10 none: rc" "$RC" 0
has "R10 none: the Tools section" "You have no tools" "$(sect Tools)"
PK=$(sect "Reader pack")
has "R10 none: the list of the files stays" "- src/lib/reports/deal-totals.ts (shares " "$PK"
has "R10 none: the body of the closest file, with its lines" "3:  return db.deal.aggregate({ _sum: { amount: true } });" "$PK"
has "R10 none: a line that no signature shows" "1:const UNIT = 1;" "$PK"
grep -qF "UNRELATED" <<<"$PK" && bad "R10 none: the text of an unrelated file" || ok
has "R10 none: the diff" "if (viewer.admin)" "$(sect Diff)"
echo 1000 > "$T/set/review.specialists.pack_bytes"
rsl rs_prompt access "$P" "$MB" "$MH" - none; PK=$(sect "Reader pack")
[ "$(wc -c <<<"$PK")" -le 1100 ] && ok || bad "R10 none: the pack has $(wc -c <<<"$PK") bytes, the row says 1000"
grep -q '^### ' <<<"$PK" && ok || bad "R10 none: a small pack has no file text"
rm -f "$T/set"/*

# ── R6, R7: the two synthetic cases, through the `replay` command ──
# The real CLI, prompt and parse; only bin/agent-call.sh is a stub, which answers
# $C/answer and keeps the prompt.
scratch_install_closure bin/jobs-client.sh "$C" >/dev/null || bad "setup: no closure of bin/jobs-client.sh"
cp -r "$H/prompts" "$C/"; cp "$H/fleet.conf" "$C/"
cat > "$C/bin/agent-call.sh" <<EOF
#!/bin/bash
echo "\$AGENT_CALL_FP pr=\$AGENT_CALL_PR \$3" >> "$C/calls"
cp "\${6#@}" "$C/prompt.sent"; cat "$C/answer" > "\$5" 2>/dev/null
echo '{"total_cost_usd":0.25}' > "\$5.json"; exit "\$(cat "$C/rc" 2>/dev/null || echo 0)"
EOF
part() { awk -v s="=== $2" '/^=== / { on = ($0 == s); next } on' "$LWF_SRC/tests/fixtures/review-specialists.bh-11928/$1.diff"; }
replay() { RC=0; ( cd "$T" && HARNESS="$C" FLEET_CONF="$C/fleet.conf" bash "$C/bin/lib/review-specialists.sh" replay "$@" ) > "$T/replay.out" 2> "$T/replay.err" || RC=$?; }
# rc6 <case> <fixture> <file outside the diff that has the fault>
rc6() {
  local k="$1" R="$T/$2" b h f files
  case "$(head -n 1 "$LWF_SRC/tests/fixtures/review-specialists.bh-11928/$2.diff")" in "SYNTHETIC fixture"*) ok ;; *) bad "$k: line 1 of $2.diff does not say SYNTHETIC fixture" ;; esac
  git init -q -b main "$R"
  for f in base change; do
    part "$2" "$f" > "$T/part"; git -C "$R" apply --index "$T/part" || { bad "$k: the $f part does not apply"; return; }
    git -C "$R" -c user.email=t@t -c user.name=t commit -qm "$f"
  done
  b=$(git -C "$R" rev-parse HEAD~1); h=$(git -C "$R" rev-parse HEAD)
  git -C "$R" diff --name-only "$b" "$h" > "$T/names"
  grep -qxF -- "$3" "$T/names" && bad "$k: $3 is in the diff, so the reader pack proves nothing" || ok
  files=$(while IFS= read -r f; do git -C "$R" diff "$b" "$h" -- "$f" | sed -n '/^@@/,$p' | jq -Rsc --arg f "$f" '[$f, "modified", 1, 1, rtrimstr("\n")]'; done < "$T/names" | jq -sc .)
  fresh; rsf_pr 101 "$h" 55; lgf_cmp "$h" "$files"; rsf_plan 101 "$h"
  eq "$k the lens is planned" "$(rsf_row "$h" access status) $(rsf_row "$h" access trigger_rule)" "planned perm-path"
  echo "m-fixture claude" > "$FX/ladder.review-access"
  part "$2" answer > "$C/answer"; rm -f "$C/calls" "$C/rc"
  replay "$R" main~1 main cromford
  eq "$k replay: rc" "$RC" 0
  eq "$k replay: one call, no PR in its cost row" "$(sed -E 's/r[0-9]+g1 / /' "$C/calls")" "lead:$BH#0@$h~lensaccess pr= m-fixture"
  OUT=$(cat "$C/prompt.sent"); has "$k the reader pack holds the file" "- $3 (shares " "$(sect "Reader pack")"
  eq "$k replay prints the answer" "$(cat "$T/replay.out")" "$(cat "$C/answer")"
  has "$k replay: the parse" "replay ${h:0:12}: BLOCK auth-bypass by m-fixture, cost 0.25" "$(cat "$T/replay.err")"
  has "$k the BLOCK names the file" "- [BLOCK auth-bypass] $3:" "$(bash -c '. "$1"; _rsp_blocks "$2"' _ "$C/bin/lib/review-specialists.sh" "$T/replay.out")"
  eq "$k replay stores nothing" "$(rsf_rows "$h") $(rsf_row "$h" access status)" "2 planned"
}
rc6 "R6 synthetic totals case: routing, reader pack, parse:" TK-3305 src/lib/departments/hubspot-deals.ts
rc6 "R7 synthetic agent-target case: routing, reader pack, parse:" TK-3310 src/registry/os-actions/create-brain-doc.ts
R="$T/TK-3310"; f1=$(cat "$C/calls"); replay "$R" main~1 main cromford
eq "R7 the same prompt has the same guard key" "$(tail -n 1 "$C/calls")" "$f1"
echo "no verdict here" > "$C/answer"; replay "$R" main~1 main cromford; eq "R7 an answer with no verdict line: rc" "$RC" 1
rm -f "$C/answer"; echo 75 > "$C/rc"; replay "$R" main~1 main cromford; eq "R7 a refused call: rc" "$RC" 75
n=$(calls); replay "$R" nobase main cromford; eq "R7 a base that is no commit: rc, no call" "$RC $(calls)" "1 $n"
replay "$R" main main cromford; eq "R7 an empty diff: rc, no call" "$RC $(calls)" "1 $n"
replay; eq "R7 no arguments: rc" "$RC" 2
# replay walks the route as a claim does: a refused row (78) costs nothing, the next one answers.
printf 'gpt-fixture codex\nm-fixture claude\n' > "$FX/ladder.review-access"; part TK-3310 answer > "$C/answer"; rm -f "$C/calls"
sed -i '2i [ "$AGENT_CALL_RUNNERS" != codex ] || { cp "${6#@}" "'"$C"'/prompt.codex"; echo "AGENT_CALL_REFUSED no-tools: fixture reason" > "$5"; echo refused >> "'"$C"'/calls"; exit 78; }' "$C/bin/agent-call.sh"
replay "$R" main~1 main cromford
eq "R7 replay, row 1 refuses: rc, calls" "$RC $(sed -E 's/.*r[0-9]+(g[0-9]+) .*/\1/' "$C/calls" | xargs)" "0 refused g2"
has "R7 replay, row 1 refuses: said" "codex gpt-fixture: fixture reason" "$(cat "$T/replay.err")"
eq "R7 replay: each row has the prompt of its runner" "$(grep -c '^## Tools$' "$C/prompt.codex") $(grep -c '^## Tools$' "$C/prompt.sent")" "1 0"
echo "gpt-fixture codex" > "$FX/ladder.review-access"; replay "$R" main~1 main cromford
eq "R7 replay, every row refuses: rc" "$RC" 78
echo "m-fixture claude" > "$FX/ladder.review-access"
# A checkout on a box: HARNESS is the deployed tree, and the prompt is the one of the checkout.
own=$(HARNESS="$T/deployed" bash -c '. "$1"; rs_prompt access "$2" main~1 main -' _ "$C/bin/lib/review-specialists.sh" "$R" 2>/dev/null)
has "R7 the prompt comes from the tree of the lib" "# Access review" "$own"

# ── R8: the rung ──
lad() { printf '%s\n' "$@" | awk '{ print NR - 1 "\t" $1 "\t" $2 }' > "$T/set/ladder"; } # lad "<model> <runner>"...
rung() { rsl rs_pick_rung access proj "$1" "$2"; tr '\t\n' ' /' <<<"$OUT"; }
lad "claude-fixture claude" "claude-fixture codex" "openai/gpt-fixture openrouter" "grok-fixture grok" "gpt-fixture codex"
eq "R8 no other vendor needed: every row, in route order" "$(rung anthropic 0)" "claude-fixture claude anthropic -/claude-fixture codex anthropic -/openai/gpt-fixture openrouter openai -/grok-fixture grok xai -/gpt-fixture codex openai -/"
eq "R8 another vendor needed: only those rows; a Claude model is Anthropic on any runner" "$(rung anthropic 1)" "openai/gpt-fixture openrouter openai -/grok-fixture grok xai -/gpt-fixture codex openai -/"
eq "R8 another author" "$(rung openai 1)" "claude-fixture claude anthropic -/claude-fixture codex anthropic -/grok-fixture grok xai -/"
eq "R8 the role and the project" "$(cat "$T/ladder.asked")" "review-access proj"
lad "claude-fixture claude" "anthropic/claude-fixture openrouter"
eq "R8 no other vendor in the route: the first row only" "$(rung anthropic 1)" "claude-fixture claude anthropic same-vendor/"
lad "thing gemini" "claude-fixture claude"
eq "R8 an unknown vendor is no other vendor" "$(rung anthropic 1)" "thing gemini - same-vendor/"
rm -f "$T/set/ladder"; rsl rs_pick_rung access proj anthropic 1
eq "R8 no route: rc" "$RC" 1; eq "R8 no route: output" "$OUT" ""

# ── R9: the vendor ──
v() { bash -c '. "$1"; rs_vendor "$2" "$3"' _ "$H/bin/lib/review-specialists.sh" "$1" "$2" 2>/dev/null; }
eq "R9 claude runner, no model" "$(v claude '')" anthropic
eq "R9 a Claude model on openrouter" "$(v openrouter anthropic/claude-fixture)" anthropic
eq "R9 a Claude model with no owner in its name" "$(v openrouter claude-fixture)" anthropic
eq "R9 a family word alone" "$(v openrouter opus)" anthropic
eq "R9 codex" "$(v codex codex-default)" openai
eq "R9 gpt on openrouter" "$(v openrouter openai/gpt-fixture)" openai
eq "R9 grok" "$(v grok grok-fixture)" xai
eq "R9 one vendor on two runners" "$(v fireworks accounts/fireworks/models/kimi-fixture)" "$(v openrouter moonshotai/kimi-fixture)"
eq "R9 glm on two runners" "$(v fireworks accounts/fireworks/models/glm-fixture)" "$(v openrouter z-ai/glm-fixture)"
eq "R9 an unknown slug is its owner" "$(v openrouter newlab/thing-1)" newlab
eq "R9 nothing known" "$(v openrouter '')" ""

echo "review-specialists.bh-11928: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
