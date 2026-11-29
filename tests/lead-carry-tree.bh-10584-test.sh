#!/bin/bash
# tests/lead-carry-tree.bh-10584-test.sh — BH-9438 item 7 (BH-10584): the lead
# verdict carries across a conductor merge of main that changes no PR line.
#
# The conductor "rebase" is `git merge origin/main`, and mc_regen_generated may
# add one NON-merge `regenerate <paths> after rebase onto <ref>` commit. The
# patch_same main-merge rung refuses any non-merge commit, so the carry was
# refused with `patch changed` and the head paid a re-review. lc_tree_same
# (bin/lib/lead-carry-tree.sh) compares content: G's patch merged onto H's
# newer main base, against H's tree.
#
#   L1   a clean merge of main          -> lc_tree_same prints tree-merge
#   L2   merge + regenerate commit      -> carried, how:tree-merge-regen (mc_lead_ready)
#   L3   rebase onto a newer main whose edit sits in the hunk's context
#                                        -> carried, how:tree-merge
#   L4   fix-round commit               -> refused, patch changed
#   L5   hand-resolved conflict         -> refused
#   L6   evil merge (extra o.txt edit)  -> refused
#   L7   regenerate + bin/x.sh edit     -> refused
#   L8   MC_LEAD_CARRY_REGEN=0 on L2    -> refused
#   L9   MC_LEAD_CARRY_TREE=0 on L2     -> refused
#   L10  the PR declares its own generated path, a later commit edits it
#                                        -> refused (the table is read from main's side)
#   L11  LC_MERGE_ONLY=1 on L2          -> refused, patch changed (gate 07 unchanged)
#   R1   bin/lead-carry-refusals.sh on a fixture log -> the counts line
#   V1   no network: the verdicts worker, the authority and the post are stubs.
#
# Real git (a local origin and a hub clone). The conductor lib is sourced from a
# scratch harness (scratch_install_closure) for mc_regen_table.
# Run: HARNESS_TEST_SANDBOX=1 bash tests/lead-carry-tree.bh-10584-test.sh   (exit 0 = pass)
set -uo pipefail
. "$(dirname "$0")/lib/scratch.sh" || exit 1
DIR=$(cd "$(dirname "$0")/.." && pwd)
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); }
bad() { FAIL=$((FAIL+1)); echo "FAIL: lead-carry-tree: $1"; }
command -v jq >/dev/null || { echo "jq missing — skipping"; exit 0; }
command -v git >/dev/null || { echo "git missing — skipping"; exit 0; }
unset GH_TOKEN GITHUB_TOKEN MC_LEAD_CARRY_TREE MC_LEAD_CARRY_REGEN LC_MERGE_ONLY

export GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@example.invalid GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@example.invalid
export GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=/dev/null

export HARNESS="$T/h"
mkdir -p "$T/h/logs" "$T/h/state" "$T/h/env" "$T/h/tmp"
scratch_install_closure bin/lib/merge-conductor-lib.sh "$T/h" >/dev/null || { echo "closure install failed"; exit 1; }
scratch_install_closure bin/lib/mc-lead-ready.sh "$T/h" >/dev/null || { echo "closure install failed"; exit 1; }
scratch_install_closure bin/lead-carry-refusals.sh "$T/h" >/dev/null || { echo "closure install failed"; exit 1; }
[ -r "$T/h/bin/lib/lead-carry-tree.sh" ] && ok || bad "setup: the closure must carry bin/lib/lead-carry-tree.sh"
# shellcheck source=/dev/null
. "$T/h/bin/lib/merge-conductor-lib.sh"; mc_init
# shellcheck source=/dev/null
. "$T/h/bin/lib/mc-lead-ready.sh" || { echo "FAIL: cannot source mc-lead-ready.sh"; exit 1; }
declare -F mc_regen_table >/dev/null || { echo "mc_regen_table did not load"; exit 1; }
declare -F lead_carry >/dev/null || { echo "lead_carry did not load"; exit 1; }
# lead_carry loads the tree rule on demand; L1 calls it directly.
# shellcheck source=/dev/null
. "$T/h/bin/lib/lead-carry-tree.sh" || { echo "FAIL: cannot source lead-carry-tree.sh"; exit 1; }

O="$T/origin"; C="$T/repos/proj"
export ROWS="$T/rows.json" POSTS="$T/posts" POSTRC=0
export REPOS_ROOT="$T/repos" FLEET_CONF="$T/fleet.conf" LEAD_VERDICT_TOKEN_FILE="$T/tok" LEAD_VERDICT_BIN="$T/lead-verdict.sh"
export JOBS_BOX=testbox
printf 'proj o/r\n' > "$FLEET_CONF"
printf 'tok-fixture-1\n' > "$LEAD_VERDICT_TOKEN_FILE"

# The bin/lead-verdict.sh stub: records its argv, appends the lead row.
cat > "$LEAD_VERDICT_BIN" <<'EOF'
#!/bin/bash
echo "$*" >> "$POSTS"
[ "$POSTRC" = 0 ] || { echo "post refused (fixture)"; exit "$POSTRC"; }
note=""; prev=""
for a in "$@"; do [ "$prev" = --note ] && note="$a"; prev="$a"; done
jq --arg h "$4" --arg v "$5" --arg n "$note" \
  '.rows += [{id: ((.rows | map(.id) | max // 0) + 1), source: "lead", head_sha: $h, verdict: $v, note: $n}]' \
  "$ROWS" > "$ROWS.tmp" && mv "$ROWS.tmp" "$ROWS"
exit 0
EOF
chmod +x "$LEAD_VERDICT_BIN"

CALLS="$T/calls"; ATT="$T/att"; LOG="$T/log"
_vd_get() { echo "get $2" >> "$CALLS"; cat "$ROWS"; }
vd_standing() {
  local line
  line=$(jq -r --arg h "$3" '[.rows[] | select(.head_sha == $h and (.source | IN("lead", "human")))]
    | max_by(.id) // empty | [.verdict, .source, (.id | tostring), "x", "-", "lead"] | @tsv' "$ROWS")
  [ -n "$line" ] || return 1
  printf '%s\n' "$line"
}
la_scope()  { return 0; }
la_decide() { echo "la $*" >> "$CALLS"; return 0; }
mc_attempt_has() { grep -qxF "$1" "$ATT" 2>/dev/null; }
mc_attempt_put() { echo "$1" >> "$ATT"; }
mc_log() { echo "$*" >> "$LOG"; }
# Any network path is a failure of this suite.
gh_rest() { echo "gh_rest $*" >> "$T/unexpected"; return 75; }

# ---- git fixture: f.txt has 30 numbered lines; the PR changes line 10 at A.
# Main declares gen/out.txt (made by bin/gen.sh) in its generated-files table.
og() { git -C "$O" "$@"; }
edit() { sed -i.bak "${1}s/.*/$2/" "$O/f.txt" && rm -f "$O/f.txt.bak"; }
commit() { og add -A; og commit -qm "$1"; og rev-parse HEAD; }
table() { # table <path>... — AGENT_ARCHITECTURE.md declaring <path>s
  { printf '# Arch\n\n## Generated files\n\n| Path | Command |\n|---|---|\n'
    for p in "$@"; do printf '| `%s` | `bin/gen.sh` |\n' "$p"; done
    printf '\n## Other\n'; } > "$O/AGENT_ARCHITECTURE.md"
}
seed() {
  scratch_rm "$O" 2>/dev/null; scratch_rm "$C" 2>/dev/null
  mkdir -p "$O/gen" "$O/bin"; og init -q -b main
  seq 1 30 | sed 's/^/line /' > "$O/f.txt"; printf 'other\n' > "$O/o.txt"
  printf 'gen 1\n' > "$O/gen/out.txt"; printf '#!/bin/sh\n' > "$O/bin/x.sh"
  table gen/out.txt
  commit base >/dev/null
  og checkout -qb pr
  edit 10 'line 10 CHANGED BY PR'; A=$(commit pr-change)
  og checkout -q main
}
main_edit() { og checkout -q main; edit "$1" "$2"; commit "main-$1" >/dev/null; }
merge_main() { og checkout -q pr; og merge -q --no-edit main >/dev/null 2>&1; og rev-parse HEAD; }
regen() { # regen [extra file] — the conductor's regenerate commit on pr
  og checkout -q pr; printf 'gen 2\n' > "$O/gen/out.txt"
  [ -z "${1:-}" ] || printf 'echo extra\n' >> "$O/$1"
  og add -A; og commit -qm "regenerate gen/out.txt after rebase onto origin/main"; og rev-parse HEAD
}
clone() { mkdir -p "$REPOS_ROOT"; og checkout -q main; git clone -q "$O" "$C" 2>/dev/null; }
snap() { mkdir -p "$T/snap"; cp -a "$C" "$T/snap/$1"; }   # snap <project> — keep this clone for R1

rows() { printf '{"rows":[%s],"truncated":false}\n' "$1" > "$ROWS"; }
leadrow() { printf '{"id":%s,"source":"lead","head_sha":"%s","verdict":"%s","note":"%s"}' "$1" "$2" "$3" "${4:-}"; }
reset() { : > "$CALLS"; : > "$ATT"; : > "$LOG"; : > "$POSTS"; POSTRC=0
          export ACTIONS=1; unset MC_LEAD_CARRY MC_LEAD_CARRY_TREE MC_LEAD_CARRY_REGEN LC_MERGE_ONLY
          rows "$(leadrow 7 "$A" MERGE)"; }
carry() { lead_carry K o/r 31 "$1"; }
nposts() { grep -c . "$POSTS"; }
refused_pc() { grep -c "^K LEAD_CARRY refused from=${A:0:12} to=${1:0:12} .*reason=patch changed" "$LOG"; }

# ============================================================================
# L1 a clean merge of main: the tree rule says tree-merge
# ============================================================================
seed; main_edit 25 'line 25 MAIN'; B=$(merge_main); clone
[ "$(lc_tree_same "$C" origin/main "$A" "$B")" = tree-merge ] && ok \
  || bad "L1: lc_tree_same must print tree-merge on a clean merge (got '$(lc_tree_same "$C" origin/main "$A" "$B")')"
reset; carry "$B"; rc=$?
[ "$rc" = 0 ] && [ "$(nposts)" = 1 ] && ok || bad "L1: a clean merge still carries (rc $rc, log $(cat "$LOG"))"

# ============================================================================
# L2 merge of main + the conductor's regenerate commit: carried (production entry)
# ============================================================================
seed; main_edit 25 'line 25 MAIN'; merge_main >/dev/null; B=$(regen); clone; snap p-regen
L2B="$B"; L2A="$A"
reset; unset -f lc_tree_same   # lead_carry must load the rule itself
mc_lead_ready K o/r 31 "$B" - - -; rc=$?
[ "$rc" = 0 ] && ok || bad "L2: mc_lead_ready must answer rc 0 on the carried head, got $rc (log: $(cat "$LOG"))"
want="post o/r 31 $B MERGE --source lead --reviewer box:testbox --note lead-replay:${A:0:12} how:tree-merge-regen ref:#7 by:merge-conductor"
[ "$(cat "$POSTS")" = "$want" ] && ok || bad "L2: post argv: want '$want', got '$(cat "$POSTS")'"
[ "$(grep -c "^K LEAD_CARRY carried from=${A:0:12} to=${B:0:12} word=MERGE ref=#7 how=tree-merge-regen " "$LOG")" = 1 ] && ok \
  || bad "L2: want one LEAD_CARRY carried line how=tree-merge-regen, got: $(cat "$LOG")"
grep -qxF "leadcarry K $B" "$ATT" && ok || bad "L2: the terminal mark must be written"
# L8 the regen knob at 0: refused.
reset; MC_LEAD_CARRY_REGEN=0 carry "$B"; rc=$?
[ "$rc" = 1 ] && [ "$(nposts)" = 0 ] && [ "$(refused_pc "$B")" = 1 ] && ok || bad "L8: MC_LEAD_CARRY_REGEN=0 must refuse (rc $rc, log $(cat "$LOG"))"
# L9 the tree knob at 0: refused.
reset; MC_LEAD_CARRY_TREE=0 carry "$B"; rc=$?
[ "$rc" = 1 ] && [ "$(nposts)" = 0 ] && [ "$(refused_pc "$B")" = 1 ] && ok || bad "L9: MC_LEAD_CARRY_TREE=0 must refuse (rc $rc, log $(cat "$LOG"))"
# L11 merge-only mode (gate 07): unchanged, refused.
reset; LC_MERGE_ONLY=1 carry "$B"; rc=$?
[ "$rc" = 1 ] && [ "$(nposts)" = 0 ] && [ "$(refused_pc "$B")" = 1 ] && ok || bad "L11: merge-only mode must refuse with patch changed (rc $rc, log $(cat "$LOG"))"

# ============================================================================
# L3 a rebase onto a newer main that edits the hunk's context (patch-id moves)
# ============================================================================
seed; main_edit 13 'line 13 MAIN'
og checkout -q -b rb "$A"; og rebase -q main >/dev/null 2>&1; B=$(og rev-parse HEAD); clone; snap p-rebase
L3B="$B"; L3A="$A"
reset; carry "$B"; rc=$?
[ "$rc" = 0 ] && [ "$(grep -c "^K LEAD_CARRY carried from=${A:0:12} to=${B:0:12} .* how=tree-merge " "$LOG")" = 1 ] && ok \
  || bad "L3: a clean rebase onto a newer main must carry how:tree-merge (rc $rc, log $(cat "$LOG"))"

# ============================================================================
# L4-L7, L10 refusals
# ============================================================================
# L4 a fix-round commit after the merge.
seed; main_edit 25 'line 25 MAIN'; merge_main >/dev/null; og checkout -q pr; edit 5 'line 5 FIX ROUND'; B=$(commit fix); clone; snap p-fix
L4B="$B"; L4A="$A"
reset; carry "$B"; rc=$?
[ "$rc" = 1 ] && [ "$(nposts)" = 0 ] && [ "$(refused_pc "$B")" = 1 ] && ok || bad "L4: a fix round must be refused (rc $rc, log $(cat "$LOG"))"
# L5 a hand-resolved conflict.
seed; main_edit 10 'line 10 MAIN SIDE'
og checkout -q pr; og merge -q --no-edit main >/dev/null 2>&1
edit 10 'line 10 RESOLVED BY HAND'; og add -A; og commit -qm resolved --no-edit; B=$(og rev-parse HEAD); clone
reset; carry "$B"; rc=$?
[ "$rc" = 1 ] && [ "$(nposts)" = 0 ] && [ "$(refused_pc "$B")" = 1 ] && ok || bad "L5: a hand-resolved conflict must be refused (rc $rc, log $(cat "$LOG"))"
lc_tree_same "$C" origin/main "$A" "$B" >/dev/null && bad "L5: lc_tree_same must refuse a merge-tree conflict" || ok
# L5b the conflict is inside a declared generated path: the path rule alone
# would pass it, so only the merge-tree exit code refuses it.
seed
og checkout -q pr; printf 'gen PR\n' > "$O/gen/out.txt"; A=$(commit pr-gen)
og checkout -q main; printf 'gen MAIN\n' > "$O/gen/out.txt"; commit main-gen >/dev/null
og checkout -q pr; og merge -q --no-edit main >/dev/null 2>&1
printf 'gen 2\n' > "$O/gen/out.txt"; og add -A; og commit -qm resolved --no-edit; B=$(og rev-parse HEAD); clone
reset; carry "$B"; rc=$?
[ "$rc" = 1 ] && [ "$(nposts)" = 0 ] && [ "$(refused_pc "$B")" = 1 ] && ok \
  || bad "L5b: a conflict in a generated path must be refused (rc $rc, log $(cat "$LOG"))"
# L6 an evil merge: clean parents, an extra edit of o.txt in the merge commit.
seed; main_edit 25 'line 25 MAIN'
og checkout -q pr; og merge -q --no-commit --no-ff main >/dev/null 2>&1; printf 'evil\n' >> "$O/o.txt"
og add -A; og commit -qm "evil merge" --no-edit; B=$(og rev-parse HEAD); clone
reset; carry "$B"; rc=$?
[ "$rc" = 1 ] && [ "$(nposts)" = 0 ] && [ "$(refused_pc "$B")" = 1 ] && ok || bad "L6: an evil merge must be refused (rc $rc, log $(cat "$LOG"))"
# L7 the regenerate commit also edits bin/x.sh.
seed; main_edit 25 'line 25 MAIN'; merge_main >/dev/null; B=$(regen bin/x.sh); clone
reset; carry "$B"; rc=$?
[ "$rc" = 1 ] && [ "$(nposts)" = 0 ] && [ "$(refused_pc "$B")" = 1 ] && ok || bad "L7: a regenerate that edits bin/x.sh must be refused (rc $rc, log $(cat "$LOG"))"
# L10 the PR's own commit declares pr/own.txt; a later commit edits it.
seed
og checkout -q pr; mkdir -p "$O/pr"; printf 'own 1\n' > "$O/pr/own.txt"; table gen/out.txt pr/own.txt; A=$(commit pr-declares)
main_edit 25 'line 25 MAIN'; merge_main >/dev/null
printf 'own 2\n' > "$O/pr/own.txt"; B=$(commit "regenerate pr/own.txt"); clone
reset; carry "$B"; rc=$?
[ "$rc" = 1 ] && [ "$(nposts)" = 0 ] && [ "$(refused_pc "$B")" = 1 ] && ok \
  || bad "L10: a path only the PR declares must not count as generated (rc $rc, log $(cat "$LOG"))"

# ============================================================================
# R1 the count script on a fixture log
# ============================================================================
# Three projects, each its clone from a case above; one sha no clone holds.
mkdir -p "$T/r1/repos"
for p in p-regen p-rebase p-fix; do cp -a "$T/snap/$p" "$T/r1/repos/$p"; done
printf 'p-regen o/regen\np-rebase o/rebase\np-fix o/fix\n' > "$T/r1/fleet.conf"
LINE() { printf '2026-11-20T10:00:0%sZ %s LEAD_CARRY %s from=%s to=%s word=MERGE ref=#7 how=- patch_old=- patch_new=- reason=%s\n' "$@"; }
{ LINE 1 o/regen#31 refused "${L2A:0:12}" "${L2B:0:12}" "patch changed (a new commit or a resolved conflict)"
  LINE 2 o/rebase#32 refused "${L3A:0:12}" "${L3B:0:12}" "patch changed (a new commit or a resolved conflict)"
  LINE 3 o/fix#33 refused "${L4A:0:12}" "${L4B:0:12}" "patch changed (a new commit or a resolved conflict)"
  LINE 4 o/fix#34 refused 0123456789ab ba9876543210 "patch changed (a new commit or a resolved conflict)"
  LINE 5 o/regen#31 carried "${L2A:0:12}" "${L2B:0:12}" "lead MERGE recorded on the new head (post rc 0)"
  LINE 6 o/regen#31 refused "${L2A:0:12}" "${L2B:0:12}" "newest lead verdict is a BLOCK"
} > "$T/r1/mc.log"
OUT=$(env -u FLEET_CONF HARNESS="$T/r1" REPOS_ROOT="$T/r1/repos" "$T/h/bin/lead-carry-refusals.sh" --log "$T/r1/mc.log"); RC=$?
[ "$RC" = 0 ] && ok || bad "R1: the script must exit 0 (got $RC)"
[ "$OUT" = "refused=4 unresolved=1 patch_same=0 tree_merge=1 tree_merge_regen=1 other=1" ] && ok \
  || bad "R1: want 'refused=4 unresolved=1 patch_same=0 tree_merge=1 tree_merge_regen=1 other=1', got '$OUT'"
OUT=$(HARNESS="$T/r1" "$T/h/bin/lead-carry-refusals.sh" --log "$T/r1/none.log" 2>/dev/null); RC=$?
[ "$RC" = 2 ] && ok || bad "R1: an unreadable log must exit 2 (got $RC)"

# ============================================================================
# V1 no network
# ============================================================================
[ ! -e "$T/unexpected" ] && ok || bad "V1: a network call left the stubs: $(cat "$T/unexpected")"

echo "lead-carry-tree.bh-10584: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
