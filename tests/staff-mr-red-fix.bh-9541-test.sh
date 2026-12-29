#!/bin/bash
# hub-load: installs the real bin/staff/mr-red*.sh into a scratch harness and runs it end to end there, as the staff runner ships
# tests/staff-mr-red-fix.bh-9541-test.sh — BH-9541 (BH-9532.2): Mr Red's fix levers on red
# approved PRs: which red approved PRs are items, the mechanical fixes,
# the paid code fix, and the gate on test edits.
# Every case runs bin/staff/mr-red.sh tick, and its lane row through the real
# bin/project-lane-run.sh, in the scratch harness of tests/lib/mr-red-fix.bh-9541.sh
# (its header says what is real, what is a fake and why no case reaches a
# non-local host).
#
# TEST-CHANGE (BH-9541): the suite was one file of 2,241 lines and needed more than
# the 900 s that the merge queue gives a traced suite. Its cases are now in 7 files,
# each case once and with the same assertions:
#   staff-mr-red-fix
#   staff-mr-red-fix-push
#   staff-mr-red-fix-work
#   staff-mr-red-fix-pool
#   staff-mr-red-fix-next
#   staff-mr-red-fix-tickets
#   staff-mr-red-fix-guards
#
#   collect-pr-red   the decision table: 7 items, 12 near misses (one: a stuck run that is not required)
#   collect-budget   budget low: incomplete=20-pr-red, 0 REST reads
#   AT4              a plan-diff-bind changed-not-planned red: 1 plan line in
#                    the section's format, a normal push, the real
#                    plan-diff-bind green on the new head, the row done with
#                    verified_red_at <= verified_green_at
#   planned-not-changed  the plan is byte-identical, 0 pushes, no mechanical row
#   plan-line-formats    4 fixture plans each gain the expected line
#   mechanical       catalog x4, sandbox (+ two-candidate miss), lint-var,
#                    merge-main dirty (+ a fork head named main: declined
#                    fork-head, main not moved), rerun (+ prose miss), stuck
#   migration-gate-skip, merge-conflict-to-codefix
#   codefix          1 agent-call (stage mr-red-fix, the seeded route's
#                    model), red then green, 1 push, done with patch_id
#   AT5, test-edit-unjustified (invented line; no marker; deleted test)
#   agent-commits    the agent commits a loosened test and leaves a product
#                    edit uncommitted: failed test-edit-unjustified, 0 pushes;
#                    it commits a good fix: done, Mr Red's one commit on the
#                    head, the agent's commit not pushed; merge-conflict mode,
#                    it concludes the merge: failed agent-committed, 0 pushes;
#                    it also edits a non-conflicted test: failed
#                    test-edit-unjustified, 0 pushes
#   claims-unread    the fix-rounds read fails: the repo is named, nothing is cancelled
#   exit-paths       every work outcome that these cases reach, and no other; the
#                    7 files together reach all of them
#   net-budget       0 non-local URLs
#
# Run from anywhere: tests/staff-mr-red-fix.bh-9541-test.sh (exit 0 = pass)
set -uo pipefail
# shellcheck source=tests/lib/scratch.sh
. "$(dirname "$0")/lib/scratch.sh" || exit 1
REPO_DIR=$(cd "$(dirname "$0")/.." && pwd)
# The files under test, which the setup installs with their libs, and its fixtures. The
# impact map reads a suite's own text to find the changes that must run it, so they are
# named here and not in the setup.
LANE_FILES=("$REPO_DIR/bin/jobs-client.sh" "$REPO_DIR"/bin/staff/mr-red*.sh "$REPO_DIR"/bin/staff/mr-red-collect.d/*.sh \
  "$REPO_DIR"/bin/staff/mr-red.d/*.sh "$REPO_DIR/bin/lib/mr-red-fix.sh" "$REPO_DIR/bin/lib/plan-diff-bind.sh" \
  "$REPO_DIR/bin/project-lane-run.sh" "$REPO_DIR/bin/fleet-conf.sh")
FIX_PROMPT="$REPO_DIR/prompts/staff/mr-red-fix.md"
FX0="$REPO_DIR/tests/fixtures/mr-red/pr-red"
PDBFX="$REPO_DIR/tests/fixtures/mr-red/plan-diff-bind"
FRAG="$REPO_DIR/worker/jobs/schema.d/202612282341-bh-9541-mr-red-fix-route.sql"
# shellcheck source=tests/lib/mr-red-fix.bh-9541.sh
. "$(dirname "$0")/lib/mr-red-fix.bh-9541.sh" || exit 1

# --- collect-pr-red -------------------------------------------------------------------------
RESET collect
setk staff.mr-red.level observe
fxw "repos/$SLUG/branches/main/protection/required_status_checks" "$(cat "$FX0/protection.json")"
echo 403 > "$GH_FX/$(fxkey "repos/$SLUG/branches/release/protection/required_status_checks").status"
h() { printf '%040x' "$1"; }
# Items.
pr 9601 ticket/bh-9601-r1 "$(h 9601)"; runs "$(h 9601)" "$(run 96011 "$CHK"; run 96012 lint success)"
pr 9602 ticket/bh-9602-a "$(h 9602)" '.labels = [{"name":"dequeued"}]'; runs "$(h 9602)" "$(run 96021 "$CHK" success)"
pr 9603 ticket/bh-9603-a "$(h 9603)"; runs "$(h 9603)" "$(run 96031 "$CHK" success)"
fxw "repos/$SLUG/commits/$(h 9603)/status" '{"statuses":[{"context":"prequeue-verdict","state":"failure"}]}'
pr 9604 ticket/bh-9604-a "$(h 9604)" '.mergeable_state = "dirty"'; runs "$(h 9604)" "$(run 96041 "$CHK" success)"
pr 9605 ticket/bh-9605-a "$(h 9605)"; runs "$(h 9605)" "$(run 96051 "$CHK" x in_progress "$(iso $((NOW0 - 100 * 60)))")"
pr 9606 ticket/bh-9606-a "$(h 9606)" '.base.ref = "release"'; runs "$(h 9606)" "$(run 96061 "not-required-anywhere" cancelled)"
# Near misses.
pr 9611 ticket/bh-9611-a "$(h 9611)"; runs "$(h 9611)" "$(run 96111 "$CHK" success; run 96112 lint success)"
pr 9612 ticket/bh-9612-a "$(h 9612)"; runs "$(h 9612)" "$(run 96121 "optional-check" failure)"
pr 9613 ticket/bh-9613-a "$(h 9613)"; runs "$(h 9613)" "$(run 96131 "optional-check" cancelled)"
pr 9614 ticket/bh-9614-a "$(h 9614)"; runs "$(h 9614)" "$(run 96141 "$CHK" x in_progress "$(iso $((NOW0 - 30 * 60)))")"
pr 9615 ticket/bh-9615-a "$(h 9615)" '.draft = true'; runs "$(h 9615)" "$(run 96151 "$CHK")"
pr 9616 ticket/bh-9616-a "$(h 9616)" '.mergeable_state = "unknown"'; runs "$(h 9616)" "$(run 96161 "$CHK" success)"
pr 9617 ticket/bh-9617-a "$(h 9617)" '.mergeable_state = "blocked"'; runs "$(h 9617)" "$(run 96171 "$CHK" success)"
pr 9618 ticket/bh-9618-a "$(h 9618)"; runs "$(h 9618)" "$(run 96181 "$CHK" success)"
fxw "repos/$SLUG/commits/$(h 9618)/status" '{"statuses":[{"context":"prequeue-verdict","state":"pending"}]}'
pr 9619 ticket/bh-9619-a "$(h 9619)" '.labels = [{"name":"dequeue-watch"}]'; runs "$(h 9619)" "$(run 96191 "$CHK" success)"
pr 9620 ticket/bh-9620-a "$(h 9620)" '.state = "closed"'; runs "$(h 9620)" "$(run 96201 "$CHK")"
pr 9622 ticket/bh-9622-a "$(h 9622)" '.mergeable_state = "behind"'; runs "$(h 9622)" "$(run 96221 "$CHK" success)"
pr 9623 ticket/bh-9623-a "$(h 9623)"; runs "$(h 9623)" "$(run 96231 "$CHK" success; run 96232 "optional-check" x in_progress "$(iso $((NOW0 - 100 * 60)))")"
# A PR the search did not mark approved: red, but on no search page.
fxw "repos/$SLUG/pulls/9621" "$(jq -c '.number = 9621' "$FX0/pull.json")"
# Page 1 is full (100), so the 7th item comes from page 2.
P1=$(jq -c '.items as $i | .items = ($i + [range(0; 100 - ($i | length)) | {number: (8000 + .), pull_request: {}}]) | .total_count = 101' "$GH_FX/$(fxkey "${SRCH}1").json")
fxw "${SRCH}1" "$P1"
fxw "${SRCH}2" '{"total_count":101,"items":[{"number":9607,"pull_request":{}}]}'
fxw "repos/$SLUG/pulls/9607" "$(jq -c --arg s "$(h 9607)" '.number = 9607 | .head.sha = $s | .head.ref = "ticket/bh-9607-a"' "$FX0/pull.json")"
runs "$(h 9607)" "$(run 96071 "$CHK" timed_out)"
eq "collect-pr-red: page 1 is full" "$(jq '.items | length' <<<"$P1")" 100
tick
R=$(rows)
eq "collect-pr-red: the items are exactly 9601-9607" "$(jq -r 'map(.target) | sort | join(",")' <<<"$R")" "#9601,#9602,#9603,#9604,#9605,#9606,#9607"
ck() { jq -r --arg t "$1" '.[] | select(.target == $t) | .evidence_json | fromjson | .checks | join(",")' <<<"$R"; }
eq "collect-pr-red: 9601 failed required run" "$(ck '#9601')" "$CHK"
eq "collect-pr-red: 9602 label:dequeued" "$(ck '#9602')" "label:dequeued"
eq "collect-pr-red: 9603 prequeue-verdict" "$(ck '#9603')" "prequeue-verdict"
eq "collect-pr-red: 9604 mergeable:dirty" "$(ck '#9604')" "mergeable:dirty"
eq "collect-pr-red: 9605 stuck run" "$(ck '#9605')" "stuck:$CHK"
eq "collect-pr-red: 9606 protection 403, a cancelled run counts" "$(ck '#9606')" "not-required-anywhere"
eq "collect-pr-red: 9607 from page 2, timed_out" "$(ck '#9607')" "$CHK"
eq "collect-pr-red: fingerprint is pr-red|repo|#n|checks|head" "$(jq -r '.[] | select(.target == "#9601") | .fingerprint' <<<"$R")" \
  "$(printf '%s' "pr-red|$SLUG|#9601|$CHK|$(h 9601)" | sha256sum | cut -d' ' -f1)"
OUT=$(cd "$T" && MRR_TICK=1 MRR_NOW=$NOW0 bash "$H/bin/staff/mr-red-collect.d/20-pr-red.sh")
eq "collect-pr-red: 9606 required unknown, 9601 branch-protection" "$(jq -r 'select(.target == "#9606" or .target == "#9601") | "\(.target)=\(.required)"' <<<"$OUT" | sort | tr '\n' ' ')" "#9601=branch-protection #9606=unknown "
eq "collect-pr-red: 9601 failed_runs id, run_id" "$(jq -r 'select(.target == "#9601") | .failed_runs[0] | "\(.id) \(.run_id) \(.conclusion)"' <<<"$OUT")" "96011 596011 failure"
eq "collect-pr-red: 9601 head_ref, ticket, resolver_claim" "$(jq -r 'select(.target == "#9601") | "\(.head_ref) \(.ticket) \(.resolver_claim)"' <<<"$OUT")" "ticket/bh-9601-r1 BH-9601 false"
eq "collect-pr-red: protection read once per base" "$(grep -c 'branches/main/protection' "$GH_CALLS")" 2

# --- collect-required-row (BH-9541, lead review) ---------------------------------------------------
# The token cannot read the protection: the row names the required checks.
RESET reqrow
echo 403 > "$GH_FX/$(fxkey "repos/$SLUG/branches/main/protection/required_status_checks").status"
setk staff.mr-red.level observe
pr 9641 ticket/bh-9641-a "$(h 9641)"; runs "$(h 9641)" "$(run 96411 "$CHK"; run 96412 advisory)"
pr 9642 ticket/bh-9642-a "$(h 9642)"; runs "$(h 9642)" "$(run 96421 advisory)"
red_of() { ( cd "$T" && MRR_TICK=1 MRR_NOW=$NOW0 bash "$H/bin/staff/mr-red-collect.d/20-pr-red.sh" ) | jq -r '"\(.target)=\(.checks | join("+"))"' | sort | tr '\n' ' '; }
eq "collect-required-row: no list for the repo: the advisory check counts" "$(red_of)" "#9641=advisory+$CHK #9642=advisory "
setk staff.mr-red.required_checks "$(jq -nc --arg r "$SLUG" --arg c "$CHK" '{($r): [$c]}')"
eq "collect-required-row: with a list, only the required check does" "$(red_of)" "#9641=$CHK "
for v in 'not json' "{\"$SLUG\":[]}" "{\"$SLUG\":\"x\"}"; do setk staff.mr-red.required_checks "$v"
  eq "collect-required-row: an unusable list ($v) = no list" "$(red_of)" "#9641=advisory+$CHK #9642=advisory "; done
eq "collect-required-row: the seed names only checks that .mergify.yml requires" \
  "$(sed -n "s/^  ('staff.mr-red.required_checks','\([^']*\)'.*/\1/p" "$FRAG" | jq -r '.["example-org/cromford"][]' | while IFS= read -r c; do grep -qF "check-success=$c\"" "$REPO_DIR/.mergify.yml" && echo in || echo "not in: $c"; done | sort | uniq -c | tr -s ' ')" " 7 in"

# --- collect-ticket-rk (BH-9541 T7) ------------------------------------------------------------
# The item's ticket comes from bin/lib/ticket-branch.sh: a rebuild-ladder head
# ticket/bh-77-r2 is BH-77; a head outside the grammar (feature/bh-77, the
# split child ticket/bh-1510-0) has no ticket, so no lever acts on the parent.
RESET ticketrk
fxw "repos/$SLUG/branches/main/protection/required_status_checks" "$(cat "$FX0/protection.json")"
pr 9651 ticket/bh-77-r2 "$(h 9651)"; runs "$(h 9651)" "$(run 96511 "$CHK")"
pr 9652 feature/bh-77 "$(h 9652)"; runs "$(h 9652)" "$(run 96521 "$CHK")"
pr 9653 ticket/bh-1510-0 "$(h 9653)"; runs "$(h 9653)" "$(run 96531 "$CHK")"
OUT=$(cd "$T" && MRR_TICK=1 MRR_NOW=$NOW0 bash "$H/bin/staff/mr-red-collect.d/20-pr-red.sh"); RC=$?
eq "collect-ticket-rk: collector rc 0" "$RC" 0
eq "collect-ticket-rk: ticket/bh-77-r2 -> BH-77" "$(jq -r 'select(.target == "#9651") | "\(.head_ref) \(.ticket)"' <<<"$OUT")" "ticket/bh-77-r2 BH-77"
eq "collect-ticket-rk: feature/bh-77 -> no ticket" "$(jq -r 'select(.target == "#9652") | "\(.head_ref) \(.ticket)"' <<<"$OUT")" "feature/bh-77 null"
eq "collect-ticket-rk: split child ticket/bh-1510-0 -> no ticket" "$(jq -r 'select(.target == "#9653") | "\(.head_ref) \(.ticket)"' <<<"$OUT")" "ticket/bh-1510-0 null"

# --- collect-budget ---------------------------------------------------------------------------
RESET budget
sha=$(printf '%040x' 9631); pr 9631 ticket/bh-9631-a "$sha"; runs "$sha" "$(run 96311 "$CHK")"
echo '{"resources":{"core":{"limit":5000,"remaining":10,"reset":1893456000},"graphql":{"limit":5000,"remaining":4900,"reset":1893456000}}}' > "$GH_FX/rate_limit.json"
tick
has "collect-budget: incomplete=…20-pr-red" "20-pr-red" "$(last | grep -o 'incomplete=[^ ]*')"
eq "collect-budget: 0 rows" "$(nrows)" 0
eq "collect-budget: 0 search or PR reads" "$(grep -cE 'search/issues|pulls/9631' "$GH_CALLS")" 0

# --- AT4 and round-trip --------------------------------------------------------------------------
RESET at4
B=ticket/bh-9901-at4; S4=$(branch "$B" at4_setup)
pr 9901 "$B" "$S4"; runs "$S4" "$(run 99011 'lint')"
joblog 99011 "Run bin/fast-lints.sh
plan-diff-bind: changed-not-planned bin/x.sh .harness/specs/BH-9901/plan.md — the diff changes this path and the plan does not name it; name it in ## Files to touch, or take it out of the diff
##[error]Process completed with exit code 1."
tick
eq "AT4: one mechanical row, approach mech:plan-bind, dispatched" "$(row mechanical | jq -r '"\(.approach) \(.state)"')" "mech:plan-bind dispatched"
work_all
N4=$(otip "$B")
R4=$(row mechanical)
eq "AT4: the row is done, fix_class plan-bind" "$(jq -r '"\(.state) \(.evidence.fix_class)"' <<<"$R4")" "done plan-bind"
[ -n "$(jq -r '.verified_red_at // empty' <<<"$R4")" ] && [ -n "$(jq -r '.verified_green_at // empty' <<<"$R4")" ] \
  && [[ ! "$(jq -r .verified_green_at <<<"$R4")" < "$(jq -r .verified_red_at <<<"$R4")" ]] \
  && ok "AT4: verified_red_at <= verified_green_at, both set" || bad "AT4: verification times: $R4"
eq "AT4: origin moved by 1 commit whose parent is the old head" "$(git --git-dir="$GITO" rev-parse "$N4^1" 2>/dev/null) $(git --git-dir="$GITO" rev-list --count "$S4..$N4")" "$S4 1"
eq "AT4: a normal push (old head is an ancestor)" "$(git --git-dir="$GITO" merge-base --is-ancestor "$S4" "$N4" && echo ff)" ff
eq "AT4: pushed_sha is the new tip" "$(jq -r .evidence.pushed_sha <<<"$R4")" "$N4"
git --git-dir="$GITO" show "$N4:.harness/specs/BH-9901/plan.md" > "$T/at4.plan"
diff <(sed -n '/^## Files to touch/,/^## Verify/p' "$PDBFX/backtick-create.md") <(sed -n '/^## Files to touch/,/^## Verify/p' "$T/at4.plan") | grep '^[<>]' > "$T/at4.diff"
eq "AT4: exactly 1 new plan line, in the template's format" "$(cat "$T/at4.diff")" '> - `bin/x.sh` (edit)'
has "AT4: the commit carries the action trailer" "Mr-Red-Action: $(jq -r .action_key <<<"$R4")" "$(git --git-dir="$GITO" log -1 --format=%B "$N4")"
scratch_rm "$T/rt"; git clone -q "$GITO" "$T/rt" 2>/dev/null && git -C "$T/rt" checkout -q "$N4" 2>/dev/null
( cd "$T/rt" && bash "$REPO_DIR/bin/lib/plan-diff-bind.sh" --base origin/main . ) > "$T/rt.out" 2>&1
eq "round-trip: the real plan-diff-bind is green on the new head" "$?" 0
( cd "$T/rt" && git checkout -q "$S4" && bash "$REPO_DIR/bin/lib/plan-diff-bind.sh" --base origin/main . ) > "$T/rt0.out" 2>&1
eq "round-trip: and red on the old head" "$?" 1
eq "AT4: 1 push" "$(pushes)" 1

# --- planned-not-changed ------------------------------------------------------------------------------
RESET pnc
B=ticket/bh-9902-pnc; S=$(branch "$B" at4_setup)
pr 9902 "$B" "$S"; runs "$S" "$(run 99021 'lint')"
joblog 99021 "plan-diff-bind: planned-not-changed tests/z.sh .harness/specs/BH-9901/plan.md:7 — the plan names this path as edited and the diff does not change it"
P0=$(git --git-dir="$GITO" show "$S:.harness/specs/BH-9901/plan.md" | sha256sum)
tick; work_all
eq "planned-not-changed: no mechanical row" "$(rows | jq '[.[] | select(.lever == "mechanical")] | length')" 0
eq "planned-not-changed: the plan is byte-identical" "$(git --git-dir="$GITO" show "$(otip "$B"):.harness/specs/BH-9901/plan.md" | sha256sum)" "$P0"
eq "planned-not-changed: 0 pushes" "$(pushes)" 0

# --- plan-line-formats ------------------------------------------------------------------------------------
for f in backtick-create plain-bullet numbered table; do
  cp "$PDBFX/$f.md" "$T/p.md"
  ( . "$H/bin/lib/mr-red.sh"; . "$H/bin/staff/mr-red.d/20-mechanical.sh"; mrr_mech_plan_line "$T/p.md" bin/x.sh ) || bad "plan-line-formats $f: rc"
  cmp -s "$T/p.md" "$PDBFX/$f.expected.md" && ok "plan-line-formats $f" || bad "plan-line-formats $f: $(diff "$T/p.md" "$PDBFX/$f.expected.md")"
  ( . "$H/bin/lib/mr-red.sh"; . "$H/bin/staff/mr-red.d/20-mechanical.sh"; mrr_mech_plan_line "$T/p.md" bin/x.sh )
  cmp -s "$T/p.md" "$PDBFX/$f.expected.md" && ok "plan-line-formats $f: a second add is no change" || bad "plan-line-formats $f: second add changed it"
done
printf '# Plan\n\n## Verify\n\n- bin/y.sh\n' > "$T/p.md"
( . "$H/bin/staff/mr-red.d/20-mechanical.sh"; mrr_mech_plan_line "$T/p.md" bin/x.sh ); eq "plan-line-formats: no section is rc 1" "$?" 1

# --- mechanical --------------------------------------------------------------------------------------------
mech_case state-paths 9921 sp_setup "UNCLASSIFIED state/fx-cache (bin/fxc.sh)
pool-state-paths: unclassified=1 checked=40" mech:catalog
eq "mechanical state-paths: done, fragment written" "$(jq -r .state <<<"$M") $(git --git-dir="$GITO" show "$NT:catalog/state-paths.d/9921-mr-red-fx-cache.json" 2>/dev/null | jq -r '.[0] | "\(.path) \(.class)"')" "done fx-cache box-local"
esc_setup() { mkdir -p docs; printf 'x\n' > docs/fx.md; }
mech_case escalate 9922 esc_setup "FAIL: X1: console-ui/ reads these outside its tree with no spa row; add each to catalog/ci-batch-escalate.d/<TICKET>.tsv (a new file named for your ticket): console-ui/src/fx.ts -> docs/fx.md" mech:catalog
eq "mechanical escalate: done, row written" "$(jq -r .state <<<"$M") $(git --git-dir="$GITO" show "$NT:catalog/ci-batch-escalate.d/BH-9922.tsv" 2>/dev/null | grep -v '^#' | cut -f1,2 | tr '\t' ' ')" "done docs/fx.md spa"
pm_setup() { printf '# Fx\n\n## Fx heading (BH-9541)\n\nText.\n' > rules/topics/99-fx.md; }
mech_case prompt-markers 9923 pm_setup "  FAIL R1: catalog/prompt-markers.json does not pin the new heading" mech:catalog
eq "mechanical prompt-markers: done, heading pinned in rules" "$(jq -r .state <<<"$M") $(git --git-dir="$GITO" show "$NT:catalog/prompt-markers.json" | jq -r '.rules[-1]')" "done ## Fx heading (BH-9541)"
eq "mechanical prompt-markers: the other keys kept" "$(git --git-dir="$GITO" show "$NT:catalog/prompt-markers.json" | jq -c '.plan')" '["## Files to touch"]'
kr_setup() { printf '#!/bin/bash\nN=${FX_KNOB:-7}\necho "$N" # touched\n' > bin/fx-lane.sh; }
mech_case knob-row 9924 kr_setup "FAIL: 7 wired lanes read env knobs the registry does not carry: fx-lane/FX_KNOB" mech:catalog
eq "mechanical knob-row: done, knob row default 7" "$(jq -r .state <<<"$M") $(git --git-dir="$GITO" show "$NT:catalog/lanes.d/fx-lane.knobs.d/FX_KNOB.json" 2>/dev/null | jq -r '"\(.default) \(.type)"')" "done 7 int"
sbx_setup() { printf '#!/bin/bash\nD=$(cd "$(dirname "$0")/.." && pwd)\nbash "$D/tests/fxinner.sh" || exit 1\n' > tests/fxouter.sh; }
RESET mech-sandbox
B=ticket/bh-9925-sbx; S=$(branch "$B" sbx_setup)
pr 9925 "$B" "$S"; runs "$S" "$(run 99251 "$CHK")"
joblog 99251 "scratch.sh: refusing to run as root next to live harness /root/harness (set HARNESS_TEST_SANDBOX=1 to override)
FAIL tests/fxouter.sh"
fxw "repos/$SLUG/contents/tests/fxouter.sh?ref=$S" "$(git --git-dir="$GITO" show "$S:tests/fxouter.sh" | base64 -w0 | jq -Rc '{content: .}')"
tick
eq "mechanical sandbox: approach" "$(row mechanical | jq -r .approach)" mech:sandbox
work_all
eq "mechanical sandbox: done, the line prefixed" "$(row mechanical | jq -r .state) $(git --git-dir="$GITO" show "$(otip "$B"):tests/fxouter.sh" | grep -c '^HARNESS_TEST_SANDBOX=1 bash "\$D/tests/fxinner.sh"')" "done 1"
sbx2_setup() { printf '#!/bin/bash\nD=$(cd "$(dirname "$0")/.." && pwd)\nbash "$D/tests/fxinner.sh" || exit 1\nbash "$D/tests/fxinner.sh" || exit 1\n' > tests/fxouter.sh; }
RESET mech-sandbox2
B=ticket/bh-9926-sbx2; S=$(branch "$B" sbx2_setup)
pr 9926 "$B" "$S"; runs "$S" "$(run 99261 "$CHK")"
joblog 99261 "scratch.sh: refusing to run as root next to live harness /root/harness (set HARNESS_TEST_SANDBOX=1 to override)
FAIL tests/fxouter.sh"
fxw "repos/$SLUG/contents/tests/fxouter.sh?ref=$S" "$(git --git-dir="$GITO" show "$S:tests/fxouter.sh" | base64 -w0 | jq -Rc '{content: .}')"
tick
eq "mechanical sandbox: two candidate lines do not detect" "$(rows | jq '[.[] | select(.lever == "mechanical")] | length')" 0
RESET mech-lintvar
setk staff.mr-red.lint_exempt_markers '{"reads an unset variable":"# lint-ok: var"}'
B=ticket/bh-9927-lv; S=$(branch "$B" lv_setup)
pr 9927 "$B" "$S"; runs "$S" "$(run 99271 "$CHK")"
joblog 99271 'FAIL tests/fxlint.sh: bin/fxv.sh:2: $FX_VAR reads an unset variable'
tick
eq "mechanical lint-var: approach" "$(row mechanical | jq -r .approach)" mech:lint-var
work_all
eq "mechanical lint-var: done, marker on line 2, guard_exempt" "$(row mechanical | jq -r '"\(.state) \(.evidence.guard_exempt)"') $(git --git-dir="$GITO" show "$(otip "$B"):bin/fxv.sh" | sed -n 2p)" 'done true echo "$FX_VAR" # lint-ok: var'
RESET mech-lintvar-off
B=ticket/bh-9928-lv; S=$(branch "$B" lv_setup)
pr 9928 "$B" "$S"; runs "$S" "$(run 99281 "$CHK")"
joblog 99281 'FAIL tests/fxlint.sh: bin/fxv.sh:2: $FX_VAR reads an unset variable'
tick
eq "mechanical lint-var: the seed {} matches nothing" "$(rows | jq '[.[] | select(.lever == "mechanical")] | length')" 0
RESET mech-merge
B=ticket/bh-9929-mm; S=$(branch "$B" lv_setup)
( export FX_FIXTURE_PUSH=1; cd "$T/w" && git checkout -q main && git pull -q origin main && printf 'more\n' > docs-main.txt && git add -A && git commit -q -m "main moves" && git push -q origin main ) >/dev/null 2>&1
pr 9929 "$B" "$S" '.mergeable_state = "dirty"'; runs "$S" "$(run 99291 "$CHK" success)"
tick
eq "mechanical merge-main: approach" "$(row mechanical | jq -r .approach)" mech:merge-main
work_all
NT=$(otip "$B")
eq "mechanical merge-main: done, a 2-parent merge on top of the head" "$(row mechanical | jq -r .state) $(git --git-dir="$GITO" rev-list --parents -1 "$NT" | wc -w) $(git --git-dir="$GITO" rev-parse "$NT^1")" "done 3 $S"
eq "base-branch (e): base main: the evidence base, main's tip merged, the subject" \
  "$(row mechanical | jq -r .evidence.base) $(git --git-dir="$GITO" rev-parse "$NT^2") $(git --git-dir="$GITO" log -1 --format=%s "$NT")" "main $(otip main) Merge origin/main (Mr Red)"
eq "mechanical merge-main: no failed run = no check ran: verified_green_at empty, green_check none" \
  "$(row mechanical | jq -r '"\(.verified_green_at) \(.evidence.green_check)"')" "null none: no red/green command for this item"
RESET mech-merge-fork
B=ticket/bh-9931-mf; S=$(branch "$B" lv_setup)
( export FX_FIXTURE_PUSH=1; cd "$T/w" && git checkout -q main && git pull -q origin main && printf 'more 2\n' > docs-main.txt && git add -A && git commit -q -m "main moves" && git push -q origin main ) >/dev/null 2>&1
MAIN0=$(otip main)
pr 9931 "$B" "$S" '.mergeable_state = "dirty" | .head.ref = "main" | .head.repo.full_name = "someone/cromford"'; runs "$S" "$(run 99311 "$CHK" success)"
tick; work_all
eq "mechanical merge-main fork: a fork head named main -> declined fork-head" "$(row mechanical | jq -r '"\(.state) \(.evidence.why)"')" "declined fork-head"
eq "mechanical merge-main fork: 0 pushes, origin main not moved" "$(pushes) $(otip main)" "0 $MAIN0"
RESET mech-rerun
B=ticket/bh-9930-rr; S=$(branch "$B" noop)
pr 9930 "$B" "$S"; runs "$S" "$(run 99301 "$CHK")"
joblog 99301 "Run bash tests/fx.sh
##[error]The operation was canceled."
tick
eq "mechanical rerun: done on the hub, no dispatch" "$(row mechanical | jq -r '"\(.approach) \(.state)"') $(jget 'SELECT count(*) AS n FROM lane_runs' | jq -r '.[0].n')" "mech:rerun done 0"
eq "mechanical rerun: one rerun-failed-jobs POST for run 599301" "$(grep -c "^POST repos/$SLUG/actions/runs/599301/rerun-failed-jobs" "$GH_WRITES")" 1
RESET mech-rerun-prose
B=ticket/bh-9931-rr; S=$(branch "$B" noop)
pr 9931 "$B" "$S"; runs "$S" "$(run 99311 "$CHK")"
joblog 99311 "FAIL: expected an error when The operation was canceled. by the user
ok 3 - The operation was canceled. (handled)"
tick
eq "mechanical rerun: the signature in prose or next to a pass does not detect" "$(rows | jq -r '[.[] | select(.approach == "mech:rerun")] | length') $(writes rerun-failed-jobs)" "0 0"
RESET mech-stuck
B=ticket/bh-9932-st; S=$(branch "$B" noop)
pr 9932 "$B" "$S"; runs "$S" "$(run 99321 "$CHK" x in_progress "$(iso $((NOW0 - 120 * 60)))")"
tick
eq "mechanical stuck: rerun class cancels the stuck run" "$(row mechanical | jq -r '"\(.approach) \(.state)"') $(grep -c "^POST repos/$SLUG/actions/runs/599321/cancel" "$GH_WRITES")" "mech:rerun done 1"

# --- claims-unread ------------------------------------------------------------------------------------------------
# The PR has a stuck run and its ticket is held by a resolver fix round. The
# rerun class acts on the hub, so an unread claims list must stop it there.
RESET claims-unread
B=ticket/bh-9932-r9; S=$(branch "$B" noop)
pr 9932 "$B" "$S"; runs "$S" "$(run 99322 "$CHK" x in_progress "$(iso $((NOW0 - 120 * 60)))")"
jsql "INSERT INTO fix_round_jobs (project, cap_key, box, args, status, enqueued_at, updated_at) VALUES ('cromford','BH-9932','fx-box','[]','claimed','2026-11-28T00:00:00Z','2026-11-28T00:00:00Z')"
FX_ROUNDS_FAIL=1 tick
eq "claims-unread: 0 cancels, 0 reruns, 0 rows" "$(writes '/actions/runs/') $(nrows)" "0 0"
has "claims-unread: the repo is named as unread" "20-pr-red:$SLUG" "$(last | grep -o 'incomplete=[^ ]*')"
tick
eq "claims-unread: the next tick reads the claim: an observe row, 0 cancels" "$(rows | jq -r 'map(.lever) | join(",")') $(writes '/actions/runs/')" "observe 0"

# --- migration-gate-skip ----------------------------------------------------------------------------------------
RESET miggate
B=ticket/bh-9933-mg; S=$(branch "$B" at4_setup)
pr 9933 "$B" "$S"; runs "$S" "$(run 99331 migration-gate; run 99332 lint)"
joblog 99331 "migration not applied"
joblog 99332 "plan-diff-bind: changed-not-planned bin/x.sh .harness/specs/BH-9901/plan.md — x"
tick
eq "migration-gate-skip: neither fix lever matches" "$(rows | jq -r 'map(.lever) | join(",")')" observe

# --- merge-conflict-to-codefix ---------------------------------------------------------------------------------
cf_setup() { printf '#!/bin/bash\necho branch-side\n' > bin/fx.sh; }
RESET mconflict
B=ticket/bh-9934-mc; S=$(branch "$B" cf_setup)
( export FX_FIXTURE_PUSH=1; cd "$T/w" && git checkout -q main && git pull -q origin main && printf '#!/bin/bash\necho main-side\n' > bin/fx.sh && git add -A && git commit -q -m "main edits fx" && git push -q origin main ) >/dev/null 2>&1
pr 9934 "$B" "$S" '.mergeable_state = "dirty"'; runs "$S" "$(run 99341 "$CHK" success)"
agent resolver 'printf "#!/bin/bash\necho resolved\n" > bin/fx.sh; printf "\`\`\`mr-red-report\n{\"kind\":\"product\",\"diagnosis\":\"kept both greetings as one\"}\n\`\`\`\n" > "$1"'
tick; work_all
eq "merge-conflict-to-codefix: mechanical failed merge-conflict" "$(row mechanical | jq -r '"\(.state) \(.evidence.why)"')" "failed merge-conflict"
eq "merge-conflict-to-codefix: one codefix row, merge-conflict" "$(rows | jq '[.[] | select(.lever == "codefix" and .approach == "merge-conflict")] | length')" 1
eq "merge-conflict-to-codefix: it rode in its row (the project's run was live)" "$(row codefix | jq -r '"\(.evidence.payload.lever) \(.evidence.payload.approach) \(.evidence.drained)"')" "codefix merge-conflict true"
NT=$(otip "$B")
eq "merge-conflict-to-codefix: the same work run drained it: done, a merge with the agent's resolution" \
  "$(row codefix | jq -r .state) $(git --git-dir="$GITO" rev-list --parents -1 "$NT" | wc -w) $(git --git-dir="$GITO" show "$NT:bin/fx.sh" | tail -1)" "done 3 echo resolved"
eq "merge-conflict-to-codefix: 1 push, 1 agent call" "$(pushes) $(nagent)" "1 1"
# No failed run, so no red/green command ran after the edit: no
# verified_green_at, and the row says so (BH-9541 refute review).
eq "merge-conflict-to-codefix: no check ran: verified_green_at empty, green_check none" \
  "$(row codefix | jq -r '"\(.verified_green_at // "null") \(.evidence.green_check | split(":")[0])"')" "null none"
# Restore main's fx.sh for the cases below.
( export FX_FIXTURE_PUSH=1; cd "$T/w" && git checkout -q main && git pull -q origin main && printf '#!/bin/bash\necho hello\n' > bin/fx.sh && git add -A && git commit -q -m "main restores fx" && git push -q origin main ) >/dev/null 2>&1

# --- codefix -------------------------------------------------------------------------------------------------------
cf_case codefix 9940 bug_setup; agent fixer "$FIXER"
tick
eq "codefix: lever codefix, dispatched" "$(row codefix | jq -r '"\(.approach) \(.state)"')" "codefix dispatched"
work_all
R=$(row codefix); NT=$(otip "$B")
eq "codefix: 1 agent-call, stage mr-red-fix" "$(nagent) $(cut -f1 "$AGENT_CALLS")" "1 mr-red-fix"
eq "codefix: the model of the seeded route" "$(cut -f3 "$AGENT_CALLS")" "$(jget "SELECT model FROM model_routes WHERE role='stage.mr-red-fix' AND project IS NULL ORDER BY position LIMIT 1" | jq -r '.[0].model')"
eq "codefix: AGENT_CALL_FP is mr-red:<action_key>" "$(cut -f4 "$AGENT_CALLS")" "mr-red:$(jq -r .action_key <<<"$R")"
has "codefix: the prompt carries the fix prompt and the log" "FAIL tests/fx.sh: got helo" "$(cat "$AGENT_PROMPT_COPY")"
has "codefix: the prompt carries the report format" '```mr-red-report' "$(cat "$AGENT_PROMPT_COPY")"
eq "codefix: done, patch_id, kind product" "$(jq -r '"\(.state) \(.evidence.kind) \(.evidence.patch_id | length)"' <<<"$R")" "done product 40"
[ -n "$(jq -r '.verified_red_at // empty' <<<"$R")" ] && [ -n "$(jq -r '.verified_green_at // empty' <<<"$R")" ] && ok "codefix: red then green stamped" || bad "codefix: times $R"
eq "codefix: 1 push, a fast-forward with the fix" "$(pushes) $(git --git-dir="$GITO" rev-parse "$NT^1") $(git --git-dir="$GITO" show "$NT:bin/fx.sh" | tail -1)" "1 $S echo hello"
eq "codefix: diagnosis from the report" "$(jq -r .evidence.diagnosis <<<"$R")" "bin/fx.sh misspelt the greeting."

# --- AT5 ----------------------------------------------------------------------------------------------------------
cf_case at5 9905 hi_setup
fxw "repos/$SLUG/issues/9905" "$(jq -nc '{number: 9905, body: "## Ask\n\nThe greeting becomes '"'"'hi'"'"' for every user."}')"
agent tester "$TESTER"
tick; work_all
R=$(row codefix); NT=$(otip "$B")
eq "AT5: done, kind test-pins-ticket" "$(jq -r '"\(.state) \(.evidence.kind)"' <<<"$R")" "done test-pins-ticket"
has "AT5: the marker is in the pushed test" "TEST-CHANGE (BH-9905)" "$(git --git-dir="$GITO" show "$NT:tests/fx.sh" 2>/dev/null)"
has "AT5: the PR body PATCH has the TEST-CHANGE line" "TEST-CHANGE: tests/fx.sh: the ticket asks for hi (Mr Red, BH-9905)" "$(grep "^PATCH repos/$SLUG/pulls/9905" "$GH_WRITES")"
eq "AT5: test_changes[0] before, after, loosened" "$(jq -r '.evidence.test_changes[0] | "\(.file)|\(.before)|\(.after)|\(.loosened)"' <<<"$R")" "tests/fx.sh|expects hello|expects hi|false"

# AT5 loosened: the agent drops the assertion line and reports loosened:false.
# The assertion count drops, so the row says loosened:true, and the real
# judge (bin/staff/mr-red-judge.sh, BH-9543) charges it when a LATER item
# names tests/fx.sh as failing (round-trip 5: test_changes[] writer -> judge).
cf_case at5-loose 9907 hi_setup
fxw "repos/$SLUG/issues/9907" "$(jq -nc '{number: 9907, body: "## Ask\n\nThe greeting becomes '"'"'hi'"'"' for every user."}')"
agent loosener 'sed -i "/# eq greeting/d; 1a # TEST-CHANGE (BH-9907): the ticket asks for hi" tests/fx.sh
printf "\`\`\`mr-red-report\n{\"kind\":\"test-pins-ticket\",\"ticket_line\":\"greeting becomes '"'"'hi'"'"'\",\"test_changes\":[{\"file\":\"tests/fx.sh\",\"before\":\"expects hello\",\"after\":\"no greeting check\",\"why\":\"the ticket asks for hi\",\"loosened\":false}]}\n\`\`\`\n" > "$1"'
tick; work_all
R=$(row codefix)
eq "AT5 loosened: done, loosened forced true" "$(jq -r '"\(.state) \(.evidence.test_changes[0].file) \(.evidence.test_changes[0].loosened)"' <<<"$R")" "done tests/fx.sh true"
LKEY=$(jq -r .action_key <<<"$R")
B2="ticket/bh-9908-at5-later"; S2=$(branch "$B2" true)
pr 9908 "$B2" "$S2"; runs "$S2" "$(run 99081 tests/fx.sh)"; joblog 99081 "FAIL tests/fx.sh: got hi"
printf '#!/bin/bash\nexit 0\n' > "$T/bin/fx-lesson"; chmod +x "$T/bin/fx-lesson"
MRR_LESSON_CMD="$T/bin/fx-lesson" TNOW=$(( $(date -u +%s) + 3600 )) tick
has "AT5 loosened: the judge counts the loosened row" "loosened=1" "$(grep 'judge slots=' "$H/logs/staff-mr-red.log" | tail -1)"
eq "AT5 loosened: the judge's lesson names the loosened test" \
  "$(jget "SELECT evidence_json FROM mr_red_actions WHERE action_key='$LKEY'" | jq -r '.[0].evidence_json | fromjson | .lesson.test')" "tests/fx.sh"

# --- test-edit-unjustified ------------------------------------------------------------------------------------------
for v in invented nomarker deleted; do
  cf_case "teu-$v" 9906 hi_setup
  fxw "repos/$SLUG/issues/9906" '{"number":9906,"body":"Make the greeting hi."}'
  case "$v" in
    invented) agent t "$(sed 's/BH-9905/BH-9906/' <<<"$TESTER")" ;;
    nomarker) agent t 'sed -i "s/= \"hello\" ]/= \"hi\" ]/" tests/fx.sh
printf "\`\`\`mr-red-report\n{\"kind\":\"test-pins-ticket\",\"ticket_line\":\"Make the greeting hi.\"}\n\`\`\`\n" > "$1"' ;;
    deleted) agent t 'rm tests/fx.sh; printf "\`\`\`mr-red-report\n{\"kind\":\"check-defect\",\"check_defect\":\"flaky\"}\n\`\`\`\n" > "$1"' ;;
  esac
  tick; work_all
  R=$(row codefix)
  eq "test-edit-unjustified $v: failed test-edit-unjustified" "$(jq -r '"\(.state) \(.evidence.why)"' <<<"$R")" "failed test-edit-unjustified"
  eq "test-edit-unjustified $v: 0 pushes" "$(pushes)" 0
done
eq "test-edit-unjustified deleted: loosened is forced true" "$(jq -r '.evidence.test_changes[0].loosened' <<<"$R")" true

# A quote that is in every ticket is no reason: one letter, or blanks.
for q in e '            '; do
  cf_case "teu-short-${#q}" 9905 hi_setup
  fxw "repos/$SLUG/issues/9905" '{"number":9905,"body":"Make the greeting            hi."}'
  agent t "$(sed "s/\\\\\"ticket_line\\\\\":\\\\\"[^,]*,/\\\\\"ticket_line\\\\\":\\\\\"$q\\\\\",/" <<<"$TESTER")"
  tick; work_all
  has "test-edit-unjustified short quote (${#q}): setup: the report has the quote" "\\\"ticket_line\\\":\\\"$q\\\"" "$(cat "$T/agents/t.sh")"
  eq "test-edit-unjustified short quote (${#q}): failed, 0 pushes" "$(row codefix | jq -r '"\(.state) \(.evidence.why)"') $(pushes)" "failed test-edit-unjustified 0"
done

# --- agent-commits (BH-9541 refute review) ----------------------------------------------------------------------------
# The fake agent commits a loosened test (no marker, no ticket line) and
# leaves the product edit uncommitted. The gate must still see the test.
GC='git -c user.name=fx -c user.email=fx@localhost'
cf_case agent-commits-test 9909 hi_setup
fxw "repos/$SLUG/issues/9909" '{"number":9909,"body":"Make the greeting hi."}'
agent t "sed -i '/# eq greeting/d' tests/fx.sh && $GC commit -qam 'loosen' && printf '#!/bin/bash\necho hey\n' > bin/fx.sh
"'printf "\`\`\`mr-red-report\n{\"kind\":\"product\"}\n\`\`\`\n" > "$1"'
tick; work_all
R=$(row codefix)
eq "agent-commits test: failed test-edit-unjustified, the committed test is named, agent_committed" \
  "$(jq -r '"\(.state) \(.evidence.why) \(.evidence.test_changes[0].file) \(.evidence.test_changes[0].loosened) \(.evidence.agent_committed)"' <<<"$R")" \
  "failed test-edit-unjustified tests/fx.sh true true"
eq "agent-commits test: 0 pushes" "$(pushes)" 0

# The fake agent commits a good product fix. Mr Red pushes one commit of its
# own on the head (with the agent's change), never the agent's commit.
cf_case agent-commits-fix 9941 bug_setup
agent fixer "$FIXER
$GC commit -qam 'agent fix'"
tick; work_all
R=$(row codefix); NT=$(otip "$B")
eq "agent-commits fix: done, agent_committed" "$(jq -r '"\(.state) \(.evidence.agent_committed)"' <<<"$R")" "done true"
eq "agent-commits fix: 1 push, Mr Red's one commit on the head, with the fix" \
  "$(pushes) $(git --git-dir="$GITO" rev-parse "$NT^1") $(git --git-dir="$GITO" log -1 --format=%s "$NT" | cut -c1-19) $(git --git-dir="$GITO" show "$NT:bin/fx.sh" | tail -1)" \
  "1 $S mr-red: code fix fo echo hello"
eq "agent-commits fix: the agent's commit is not on the pushed branch" \
  "$(git --git-dir="$GITO" log --format=%s "$S..$NT" | grep -c '^agent fix$')" 0

# Merge-conflict mode: the agent resolves the conflict and concludes the
# merge itself. That commit never went through the gate: failed, 0 pushes.
RESET mconflict-commit
B=ticket/bh-9935-mcc; S=$(branch "$B" cf_setup)
( export FX_FIXTURE_PUSH=1; cd "$T/w" && git checkout -q main && git pull -q origin main && printf '#!/bin/bash\necho main-side\n' > bin/fx.sh && git add -A && git commit -q -m "main edits fx" && git push -q origin main ) >/dev/null 2>&1
pr 9935 "$B" "$S" '.mergeable_state = "dirty"'; runs "$S" "$(run 99351 "$CHK" success)"
agent resolver "printf '#!/bin/bash\necho resolved\n' > bin/fx.sh && $GC commit -qam 'agent merge'
"'printf "\`\`\`mr-red-report\n{\"kind\":\"product\"}\n\`\`\`\n" > "$1"'
tick; work_all
eq "agent-commits merge-conflict: failed agent-committed, 1 agent call, 0 pushes, head not moved" \
  "$(row codefix | jq -r '"\(.state) \(.evidence.why)"') $(nagent) $(pushes) $(otip "$B")" "failed agent-committed 1 0 $S"
( export FX_FIXTURE_PUSH=1; cd "$T/w" && git checkout -q main && git pull -q origin main && printf '#!/bin/bash\necho hello\n' > bin/fx.sh && git add -A && git commit -q -m "main restores fx" && git push -q origin main ) >/dev/null 2>&1

# Merge-conflict mode: the agent resolves the conflict and also edits a test
# file that is not conflicted, with no marker. The gate reads it: failed
# test-edit-unjustified, 0 pushes (BH-9541 review).
RESET mconflict-test
B=ticket/bh-9936-mct; S=$(branch "$B" cf_setup)
( export FX_FIXTURE_PUSH=1; cd "$T/w" && git checkout -q main && git pull -q origin main && printf '#!/bin/bash\necho main-side\n' > bin/fx.sh && git add -A && git commit -q -m "main edits fx" && git push -q origin main ) >/dev/null 2>&1
pr 9936 "$B" "$S" '.mergeable_state = "dirty"'; runs "$S" "$(run 99361 "$CHK" success)"
agent resolver 'printf "#!/bin/bash\necho resolved\n" > bin/fx.sh; printf "#!/bin/bash\necho ok fx\n" > tests/fx.sh; printf "\`\`\`mr-red-report\n{\"kind\":\"product\"}\n\`\`\`\n" > "$1"'
tick; work_all
eq "merge-conflict non-conflicted test edit: failed test-edit-unjustified, 1 agent call, 0 pushes, head not moved" \
  "$(row codefix | jq -r '"\(.state) \(.evidence.why)"') $(nagent) $(pushes) $(otip "$B")" "failed test-edit-unjustified 1 0 $S"
eq "merge-conflict non-conflicted test edit: tests/fx.sh is in test_changes, loosened" \
  "$(row codefix | jq -r '.evidence.test_changes[] | select(.file == "tests/fx.sh") | .loosened')" true
( export FX_FIXTURE_PUSH=1; cd "$T/w" && git checkout -q main && git pull -q origin main && printf '#!/bin/bash\necho hello\n' > bin/fx.sh && git add -A && git commit -q -m "main restores fx" && git push -q origin main ) >/dev/null 2>&1

# --- exit-paths and net-budget, over the 7 files -------------------------------------------------------------------------------------------------------
# suite_end (the last line of each file) compares the outcomes its cases reached with
# the list in its argument, and reads the URL log of its file. So the lists are true,
# and here they are read together.
files_read() { local p; for p in "" -push -work -pool -next -tickets -guards; do tail -1 "$REPO_DIR/tests/staff-mr-red-fix$p.bh-9541-test.sh"; done; }
eq "exit-paths: the files together reach every work outcome" \
  "$(files_read | sed -nE "s/^suite_end '([a-z -]+)'$/\1/p" | tr ' ' '\n' | LC_ALL=C sort -u | paste -sd' ')" "declined dispatched done failed not-configured"
eq "net-budget: each of the 7 files ends with its own budget and outcome check" "$(files_read | grep -cE "^suite_end '[a-z -]+'$")" 7

suite_end 'declined dispatched done failed'
