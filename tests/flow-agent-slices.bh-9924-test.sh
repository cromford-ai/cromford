#!/bin/bash
# tests/flow-agent-slices.bh-9924-test.sh — BH-9924.7 (#9957): the slices
# collector, the parent_slices_not_filed rule and its arm, through the real
# flow_collect/flow_cause, the REAL slice_remainder_parse and the SHIPPED
# bin/flow-agent.sh, against the fake world (REAL jobs worker, fake gh with
# timeline fixtures, a recording slice_remainder_settle, 0 network, 0 model calls).
# The child is queued behind its parent (a hard edge); the parent's slice PR merged.
#
#   O3   a merged C0 record, C1-C4 in the plan, no open child: match
#   OC   an open `Part of #1` child: no
#   NS   a plan with no SLICE line: no
#   EX   the remaining items sit under an exclusion heading (BH-8329): no
#   NM   RESULT is not PR_MERGED: no
#   NU   the children read fails: open_children null, the rule answers unread (rc 2)
#   A6   act mode: settle called ONCE with <repo> <n> <pr-url> <record>,
#        outcome done after=filed:<list>
#   A6U  settle answers remainder-unknown: outcome failed
#
# Run from anywhere: HARNESS_TEST_SANDBOX=1 bash tests/flow-agent-slices.bh-9924-test.sh
set -uo pipefail
. "$(dirname "$0")/lib/scratch.sh" || exit 1
. "$(dirname "$0")/lib/fake-flow-world.bh-9924.sh" || exit 1
. "$(dirname "$0")/lib/flow-agent-suite.bh-9924.sh" || exit 1
fas_setup
for p in p-o3 p-oc p-ns p-ex p-nm p-nu p-a6 p-a6u; do proj "$p"; done
HS=$(clone hs); ffw_fake_settle "$HS"

cat > "$T/plan-slice.md" <<'P'
# FX-1 plan

SLICE: C0 of #1

### Later slices
- C1: Add the export route.
- C2: Wire the console button (after C1).
- C3: The digest line.
- C4: The docs.
P
cat > "$T/plan-noslice.md" <<'P'
# FX-1 plan

### Later slices
- C1: Add the export route.
P
cat > "$T/plan-excluded.md" <<'P'
# FX-1 plan

SLICE: C0 of #1

## Out of scope
- C1: Add the export route.
- C2: Wire the console button.
P
# world <p> <plan> [result-word] — parent FX-1 (open, its slice PR merged), a
# queued ready child FX-2 with a hard edge to it, and the parent's build record.
world() {
  issues "$1" 1 2
  ffw_seed_ticket "$1" FX-2 ready "$(iso_ago 30)" queued
  ffw_edge "$1" 2 1 hard
  ffw_pr "fixture-org/$1" 70 ticket/fx-1 "sha-$1" merged
  ffw_slice_record "${4:-$H0}" "$1" FX-1 "$2" "https://github.example/fixture-org/$1/pull/70" "${3:-PR_MERGED}" >/dev/null
}
timeline() { printf '%s\n' "$2" > "$T/tl-$1.json"; ffw_gh_path "repos/fixture-org/$1/issues/1/timeline*" "${3:-200}" "$T/tl-$1.json"; }

echo "R: the rule, through the real collector"
world p-o3 "$T/plan-slice.md"; timeline p-o3 '[]'
world p-oc "$T/plan-slice.md"
timeline p-oc '[{"event":"cross-referenced","source":{"issue":{"number":5,"state":"open","body":"Part of #1\nthe rest","pull_request":null}}}]'
world p-ns "$T/plan-noslice.md"; timeline p-ns '[]'
world p-ex "$T/plan-excluded.md"; timeline p-ex '[]'
world p-nm "$T/plan-slice.md" BUILD_FAILED; timeline p-nm '[]'
world p-nu "$T/plan-slice.md"; timeline p-nu '{"message":"boom"}' 500
for p in p-o3 p-oc p-ns p-ex p-nm p-nu; do C=$(causes "$H0" "$p"); eval "C_${p//-/_}=\$(code_of FX-2 \"\$C\")"; done
eq "O3 C1-C4 remain, no open child: parent_slices_not_filed" "$C_p_o3" parent_slices_not_filed
eq "O3 the record's slice_parent" "$(jq -c 'select(.key == "FX-2") | .slice_parent | [.key, .n, .remaining, .open_children, .pr_url]' "$H0/causes.p-o3.jsonl")" \
  '["FX-1","1",4,[],"https://github.example/fixture-org/p-o3/pull/70"]'
eq "OC an open Part of child: no match (the staging report instead)" "$C_p_oc" dependency_not_done_but_on_staging
eq "OC the open child is named" "$(jq -c 'select(.key == "FX-2") | .slice_parent.open_children' "$H0/causes.p-oc.jsonl")" '["#5"]'
eq "NS no SLICE line: no slice_parent, no match" "$C_p_ns|$(jq -c 'select(.key == "FX-2") | has("slice_parent")' "$H0/causes.p-ns.jsonl")" 'dependency_not_done_but_on_staging|false'
eq "EX the remainder sits under Out of scope: remaining 0, no match" "$C_p_ex|$(jq -c 'select(.key == "FX-2") | .slice_parent.remaining' "$H0/causes.p-ex.jsonl")" 'dependency_not_done_but_on_staging|0'
eq "NM RESULT is not PR_MERGED: no match" "$C_p_nm" dependency_not_done_but_on_staging
# cause.sh: the first MATCH wins, so the staging rule (later in the order)
# still names this record; the slices rule itself answers unread (rc 2).
eq "NU the children read fails: open_children null" "$(jq -c 'select(.key == "FX-2") | .slice_parent.open_children' "$H0/causes.p-nu.jsonl")" null
jq -c 'select(.key == "FX-2")' "$H0/causes.p-nu.jsonl" > "$T/nu.json"
eq "NU the rule answers rc 2 (inputs unread), never a match" "$(lib "$H0" '. "$HARNESS/bin/lib/flow-agent/rules/parent_slices_not_filed.sh"; flow_rule_parent_slices_not_filed "$1"; echo $?' "$T/nu.json")" 2
[ "$C_p_nu" != parent_slices_not_filed ] && ok "NU the cause is not parent_slices_not_filed ($C_p_nu)" || bad "NU matched"

echo "A6: act mode, one settle"
world p-a6 "$T/plan-slice.md" PR_MERGED "$HS"; timeline p-a6 '[]'
setrow flow_agent.project.p-a6.mode act
run_lane "$HS" run --project p-a6
REC=$(ls -d "$HS/builds/p-a6-FX-1-"*)
eq "A6 settle called once with <repo> <n> <pr-url> <record>" "$(cat "$T/ffw-settle.log")" "fixture-org/p-a6 1 https://github.example/fixture-org/p-a6/pull/70 $REC"
has "A6 the act line: done after=filed:#a" 'act p-a6 FX-2 code=parent_slices_not_filed action=parent_slices_not_filed outcome=done .*after=filed:#a$' "$(actline "$HS" p-a6 FX-2)"
run_lane "$HS" run --project p-a6
eq "A6 a second pass: no second settle" "$(grep -c . "$T/ffw-settle.log")" 1
echo "A6U: settle answers remainder-unknown"
world p-a6u "$T/plan-slice.md" PR_MERGED "$HS"; timeline p-a6u '[]'
setrow flow_agent.project.p-a6u.mode act
echo "remainder-unknown:filer-down" > "$T/ffw-settle.out"
run_lane "$HS" run --project p-a6u
rm -f "$T/ffw-settle.out"
eq "A6U remainder-unknown is outcome failed" "$(actions_of p-a6u | jq -c '[.[] | select(.ticket_key == "FX-2") | [.outcome, .detail]]')" '[["failed","remainder-unknown:filer-down"]]'
fas_end flow-agent-slices
