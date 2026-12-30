#!/bin/bash
# tests/br-lint-retry.bh-11899-test.sh — BH-11899: a blocked-resolver fix round
# whose ONLY red is a pre-push lint (RULES_PACK_EXIT: 1, FAST_LINTS_EXIT: 1)
# goes back to the round's own agent session with the exact finding lines, up
# to prepush.fix_rounds times, before anything is pushed. Red at the bound:
# prepush.at_bound = push pushes, comments and counts; block refuses.
#
#   D       brlr_only_lint_red, one row per line of the plan's decision table
#   G1-G3   green after the retry (1 round, 2 rounds, fast lints only)
#   P1-P6   red at the bound: push, block, push rejected / count refused, a red
#           tail, an uncommitted edit, and a commit the loop did not lint
#   N1      a typecheck, unit, author, agent or merge red: no retry
#   S1      the session pick
#   K1      the knobs: rounds 0, unreadable rows, per-project row, the time
#           floor, the call timeout, no prepush-rounds.sh
#   X1-X5   no commit / uncommitted fix, unit broken by the fix, could-not-run,
#           the budget ends in the tail, two PRs in one process
#   R1-R2   the at-bound value and the gate text, read by their real readers
#   B1      the round brief carries prompts/fix-round.d/plan-paths.md
#   M1-M3   mutants: call 1, the other-red check, the tail
#
# The end-to-end cases lift the REAL br_fix_round out of bin/blocked-resolver.sh
# and run it with the real verify fragments over a local bare origin. The clock
# is a file (clock in the scratch dir), so no case waits on real time.
# hub-load: stubs bin/agent-call.sh for the retry call
# Run: HARNESS_TEST_SANDBOX=1 bash tests/br-lint-retry.bh-11899-test.sh
#      BRLR_ONLY="P K" (section letters) runs a part of it; no value runs all.
set -uo pipefail
. "$(dirname "$0")/lib/scratch.sh" || exit 1
DIR=$(cd "$(dirname "$0")/.." && pwd)
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); }
bad() { FAIL=$((FAIL+1)); echo "FAIL: $1"; }
command -v jq >/dev/null || { echo "FAIL: jq missing"; exit 1; }

BR="$DIR/bin/blocked-resolver.sh"
FD="$DIR/bin/blocked-resolver.d"
FRAG="$DIR/bin/blocked-resolver.d/bh-11803-lint-retry.sh"
export GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL="$T/gitconfig"
printf '[user]\n\tname = t\n\temail = t@example.com\n[init]\n\tdefaultBranch = main\n' > "$GIT_CONFIG_GLOBAL"
SLUG=o/tproj; URL="https://github.com/$SLUG/pull/7"; PB=ticket/TK-7
SID=00000000-0000-0000-0000-00000000001a
LINE='plan-diff-bind: changed-not-planned bin/x.sh is not in ## Files to touch'
FLINE='FAIL: a row of `a` is "wrong"'

# ── the scratch harness ─────────────────────────────────────────────────────
# K holds one case's switches and records; CLEAN empties it.
H="$T/h"; ST="$T/st"; REPOS="$T/repos"; K="$T/k"
mkdir -p "$H/bin" "$H/logs" "$H/prompts/fix-round.d" "$REPOS" "$T/fakebin" "$K"
for f in bin/lib/prepush-rounds.sh bin/lib/execute-checkpoint-brief.sh bin/lib/ci-local-verify.sh; do
  scratch_install_closure "$f" "$H" >/dev/null || { echo "FAIL: closure of $f"; exit 1; }
done
cp "$DIR/prompts/fix-round.d/plan-paths.md" "$H/prompts/fix-round.d/"
printf '#!/bin/bash\n[ "$2" = repo ] && echo %s\nexit 0\n' "$SLUG" > "$H/bin/fleet-conf.sh"
# The agent: call n runs $K/agent.d/<n> in the round's tree, and records its
# prompt, its resume id and its timeout.
cat > "$H/bin/agent-call.sh" <<SH
#!/bin/bash
n=\$(( \$(cat "$K/agent.n" 2>/dev/null || echo 0) + 1 )); echo "\$n" > "$K/agent.n"
echo agent >> "$K/ev"
printf '%s' "\$6" > "$K/prompt.\$n"; printf '%s' "\${LADDER_RESUME_SID:-}" > "$K/sid.\$n"
printf '%s' "\$4" > "$K/to.\$n"; printf '%s %s %s' "\$1" "\$3" "\${AGENT_CALL_ROLE:-}" > "$K/args.\$n"
echo "report of call \$n" > "\$5"
[ -e "$K/no-session" ] || printf '%s\t/none\n' "$SID" > "\$5.session"
[ -f "$K/agent.d/\$n" ] && . "$K/agent.d/\$n"
exit "\$(cat "$K/agent-rc.\$n" 2>/dev/null || echo 0)"
SH
# npm: red while the tree holds bad-tc.txt / bad-unit.txt; moves the clock by
# $K/bump-<script>.<n-th call>.
cat > "$T/fakebin/npm" <<SH
#!/bin/bash
s=\${2#test:}; echo "\$s" >> "$K/ev"
n=\$(grep -cx "\$s" "$K/ev"); b=\$(cat "$K/bump-\$s.\$n" 2>/dev/null || echo 0)
echo \$(( \$(cat "$K/clock") + b )) > "$K/clock"
case "\$s" in typecheck) [ -e bad-tc.txt ] && exit 2 ;; unit) [ -e bad-unit.txt ] && { echo " FAIL  a.test.ts"; exit 1; } ;; esac
exit 0
SH
chmod +x "$H/bin/"*.sh "$T/fakebin/npm"

# ── the repo under test: the lints read files of the tree ───────────────────
ORIGIN="$T/origin.git"; SEED="$T/seed"
git init -q --bare "$ORIGIN"; git init -q "$SEED"
mkdir -p "$SEED/bin" "$SEED/catalog/prepush-fast-lints.d"
printf 'tests/a-test.sh\n' > "$SEED/catalog/prepush-fast-lints.d/a.txt"
printf '{"name":"t","scripts":{"typecheck":"tsc","test:unit":"vitest"}}\n' > "$SEED/package.json"
cat > "$SEED/bin/rules-pack.sh" <<SH
#!/bin/bash
while [ \$# -gt 0 ]; do case "\$1" in --out) out="\$2"; shift 2 ;; *) shift ;; esac; done
mkdir -p "\$out"
[ -e cnr-pack.txt ] && { echo pack-cnr >> "$K/ev"; exit 2; }
[ -e bad-pack.txt ] && { echo pack-red >> "$K/ev"; cat bad-pack.txt > "\$out/findings.txt"; exit 1; }
echo pack-clean >> "$K/ev"
SH
cat > "$SEED/bin/fast-lints.sh" <<SH
#!/bin/bash
[ -e bad-fast.txt ] && { echo fast-red >> "$K/ev"; echo "fast-lints: done tests/a-test.sh rc=1 0s"; echo "fast-lints: done tests/b-test.sh rc=0 0s"; cat bad-fast.txt >&2; exit 1; }
echo fast-clean >> "$K/ev"; echo "fast-lints: done tests/a-test.sh rc=0 0s"
SH
cat > "$SEED/bin/ci-local.sh" <<SH
#!/bin/bash
echo "ci-local \$*" >> "$K/ci-args"
while [ \$# -gt 0 ]; do case "\$1" in --out) out="\$2"; shift 2 ;; --tree) tree="\$2"; shift 2 ;; *) shift ;; esac; done
[ -e "\$tree/bad-ci.txt" ] && { echo ci-red >> "$K/ev"; echo "CI-LOCAL x" > "\$out/findings.txt"; exit 1; }
echo ci-clean >> "$K/ev"
SH
cat > "$SEED/bin/selection-gate.sh" <<SH
#!/bin/bash
while [ \$# -gt 0 ]; do case "\$1" in --out) out="\$2"; shift 2 ;; --tree) tree="\$2"; shift 2 ;; *) shift ;; esac; done
[ -e "\$tree/bad-sel.txt" ] && { echo sel-red >> "$K/ev"; echo "red: tests/s-test.sh" > "\$out/gate.txt"; exit 1; }
echo sel-green >> "$K/ev"; echo "rc: 0" > "\$out/gate.txt"
SH
chmod +x "$SEED/bin/"*.sh
git -C "$SEED" add -A; git -C "$SEED" commit -qm base; git -C "$SEED" branch -M main
git -C "$SEED" checkout -q -b "$PB"; echo pr > "$SEED/pr.txt"; git -C "$SEED" add -A; git -C "$SEED" commit -qm pr
git -C "$SEED" remote add origin "$ORIGIN"; git -C "$SEED" push -q origin main "$PB"
BASEHEAD=$(git -C "$SEED" rev-parse HEAD)
git clone -q "$ORIGIN" "$REPOS/tproj" 2>/dev/null
ohead() { git -C "$ORIGIN" rev-parse "refs/heads/$PB"; }

# ── the rig: the real br_fix_round, the real fragments, stubbed seams ───────
lift() { awk -v n="$1" '$0 ~ "^"n"\\(\\) \\{" {f=1} f{print} f&&/^}/{exit}' "$BR"; }
lift br_fix_round > "$T/fixround.sh"
[ -s "$T/fixround.sh" ] && ok || bad "setup: br_fix_round could not be lifted"
cat > "$T/stubs.sh" <<SH
OBSERVE=0; H="$H"; ST="$ST"; LOG="$T/br.log"; REPOS="$REPOS"; GI_EMAIL=t@example.com; FIX_AGENT_TIMEOUT=600; BR_EXECUTE_MODEL_ENV=X
export CLAUDE_PROJECTS_DIR="$T/projects"
ev() { echo "\$1" >> "$K/ev"; }
say() { printf '%s\n' "\$*" >> "$K/say"; }
STAMP() { printf '2026-12-27 00:00:00Z'; }
date() { if [ "\${1:-}" = +%s ]; then cat "$K/clock"; else command date "\$@"; fi; }
setting_get() { cat "$T/rows/\$1" 2>/dev/null; }
_sg_knob() { printf '%s' "\$2"; }
br_file() { printf '%s' "$K/rec.json"; }
br_load() { cat "$K/rec.json" 2>/dev/null || echo '{}'; }
br_json_edit() { local f="\$3" c; shift 3; c=\$(br_load | jq -c "\$@" "\$f") && printf '%s\n' "\$c" > "$K/rec.json"; }
br_push_field() { :; }; br_set_field() { :; }; br_has_field_value() { return 1; }
br_cap_key() { printf ck; }; br_num() { printf 0; }; br_cap_rows() { printf 0; }; br_fix_cap() { printf 2; }
br_fix_terminal_word() { printf terminal; }; br_fix_terminal() { ev terminal; }
br_pr_ref() { printf '%s $PB %s\n' "$SLUG" "\$(git -C "$ORIGIN" rev-parse refs/heads/$PB)"; }
br_slug_of_url() { printf '%s' "$SLUG"; }; mc_num_of_url() { printf 7; }
br_sup_seen() { :; }; br_use_token() { :; }; br_setup_blocked() { ev "setup \$6"; }
br_ladder_class() { :; }; br_conflict_note() { :; }; br_note_conflict_lines() { :; }; mc_conflict_lines() { :; }
br_findings() { echo "1. src/a.ts:3 is wrong"; }; br_pr_field() { return 75; }; br_directive() { :; }
br_model() { printf model-under-test; }; br_round_begin() { :; }; br_yield_take() { return 1; }
br_count() { echo "\$1" >> "$K/counts"; }; br_event() { :; }
br_record() { printf '%s\n' "\$*" >> "$K/record"; }
br_wt_drop() { git -C "$REPOS/tproj" worktree remove --force "\$BR_FIX_WT" >/dev/null 2>&1; }
br_fix_verify_timeout() { ev verify-timeout; }
mc_git_auth() { :; }; mc_git_auth_clear() { :; }; br_fix_push_note() { :; }; br_xpr_wait_line() { :; }
br_pr_comment() { case "\$2" in *"pre-push gate"*) ev red-comment; printf '%s\n' "\$2" > "$K/red-comment" ;; *) ev comment ;; esac; [ ! -e "$K/comment-fails" ]; }
br_hold_issue() { return 1; }
gi_check() { [ ! -e "$K/foreign" ] || { echo "abc evil@example.com"; return 1; }; }
hold_push() { [ -e "$K/push-fails" ] && { ev push-rejected; return 1; }
  git -C "\$3" push -q --force-with-lease="\$6:\$7" "\$4" "\$5:refs/heads/\$6" || return 1; ev push; }
job_open() { [ -e "$K/job-fails" ] && return 1; ev job-open; printf '%s\n' "\$*" > "$K/job-open"; printf job-1; }
job_event() { ev job-event; printf '%s\n' "\$*" >> "$K/job-event"; [ ! -e "$K/event-fails" ]; }
job_update() { printf '%s\n' "\$*" > "$K/job-update"; }
SH
# The repro re-run is red: loaded after the BH-9472 fragment's libs.
printf 'frr_confirm() { echo repro >> "%s/ev"; return 1; }\nfrr_verify_tail_bytes() { echo 100; }\n' "$K" > "$T/repro-red.sh"
# RIG [rounds-in-one-process] — env: FR (the driver function), LR (the retry
# fragment), BUDGET (the verify budget).
RIG() {
  CI_LOCAL_GATE=1 CI_LOCAL_BUDGET_S=600 FIX_VERIFY_TIMEOUT="${BUDGET:-2700}" PATH="$T/fakebin:$PATH" bash -c '
    set -uo pipefail
    . "$1"; . "$2/bin/lib/ci-local-verify.sh"
    for f in bh-9906-verify-budget bh-10018-fixround-pack bh-10756-fixround-fastlints bh-10204-repair-verify \
             bh-11149-verify-prep bh-8062-selection-gate bh-9472-fixround-repro; do . "$3/$f.sh" || exit 9; done
    [ -e "$8/repro-red" ] && . "$9"
    [ -r "$4" ] && . "$4"
    . "$5"
    for ((i = 0; i < $6; i++)); do br_fix_round tproj rk ci-red-x "$7" - TK-7; done' \
    _ "$T/stubs.sh" "$H" "$FD" "${LR:-$FRAG}" "${FR:-$T/fixround.sh}" "${1:-1}" "$URL" "$K" "$T/repro-red.sh" > "$T/rig.out" 2>&1
}
CLEAN() { # a new case: the PR head back, no record, no rows but the seeds
  local r
  git -C "$ORIGIN" update-ref "refs/heads/$PB" "$BASEHEAD"
  git -C "$ORIGIN" for-each-ref --format='%(refname)' refs/harness/ | while read -r r; do git -C "$ORIGIN" update-ref -d "$r"; done
  scratch_rm "$ST"; scratch_rm "$K"; scratch_rm "$T/rows"; scratch_rm "$T/projects"; scratch_rm "$H/tmp"; scratch_rm "$H/logs"
  git -C "$REPOS/tproj" worktree prune
  git -C "$REPOS/tproj" for-each-ref --format='%(refname)' refs/heads/brfix/ refs/harness/ | while read -r r; do git -C "$REPOS/tproj" update-ref -d "$r"; done
  mkdir -p "$ST/tproj" "$K/agent.d" "$T/rows" "$T/projects/p1" "$H/logs"
  # TEST-CHANGE (BH-11949): main's rules-pack.sh and ci-local.sh run as nobody on
  # a snapshot, so the records they append to must be open to that user.
  chmod 777 "$K"; : > "$K/ev"; chmod 666 "$K/ev"; : > "$K/say"; : > "$K/record"; : > "$K/counts"; echo 1000 > "$K/clock"
  printf '{"x":1}\n' > "$T/projects/p1/$SID.jsonl"
  ROW prepush.fix_rounds 1; ROW prepush.at_bound push
}
ROW() { printf '%s' "$2" > "$T/rows/$1"; }
AG() { printf '%s\n' "$2" > "$K/agent.d/$1"; }   # AG <call-n> <script>
C='git add -A; git commit -qm step'
WRITE_PACK="printf '%s\n' '$LINE' > bad-pack.txt; $C"
FIX_PACK="git rm -q bad-pack.txt; $C"
G1() { CLEAN; AG 1 "$WRITE_PACK"; AG 2 "$FIX_PACK"; RIG; }
STUCK="echo try >> try.txt; $C"
N1U() { CLEAN; AG 1 "echo x > bad-unit.txt; $WRITE_PACK"; RIG; }
X2() { CLEAN; AG 1 "$WRITE_PACK"; AG 2 "echo x > bad-unit.txt; $FIX_PACK"; RIG; }
SEQ() { tr '\n' ' ' < "$K/ev" | sed 's/ $//'; }
CNT() { grep -cx -- "$1" "$K/ev"; }
VF="$ST/tproj/ck.fix-verify.txt"
# want <case> <event> <count>
want() { [ "$(CNT "$2")" = "$3" ] && ok || bad "$1: want $3 '$2' event(s), got $(CNT "$2") [$(SEQ)] say: $(tail -4 "$K/say" | tr '\n' '|')"; }
refused() { # nothing pushed, no at-bound comment or count, one failed-round record
  want "$1" push 0; want "$1" red-comment 0; want "$1" job-event 0
  [ "$(ohead)" = "$BASEHEAD" ] && ok || bad "$1: the PR branch moved"
  [ "$(grep -c 'no verified commit' "$K/record")" = 1 ] && ok || bad "$1: want one failed-round record: $(cat "$K/record")"
}

only() { case " ${BRLR_ONLY:-$1} " in *" $1 "*) return 0 ;; esac; return 1; }

# ── D: the decision table ───────────────────────────────────────────────────
if only D; then
D() { # D <yes|no> <name> <text>
  printf '%b' "$3" > "$T/d.txt"
  local r; bash -c '. "$1" 2>/dev/null; brlr_only_lint_red "$2"' _ "$FRAG" "$T/d.txt" >/dev/null 2>&1; r=$?
  case "$1:$r" in yes:0|no:1) ok ;; *) bad "D $2: want $1, got rc $r" ;; esac
}
R1L='RULES_PACK_EXIT: 1\n'; G='TYPECHECK_EXIT: 0\nUNIT_EXIT: 0\nCLOSURE_LINT_EXIT: 0\nCI_LOCAL_EXIT: 0\n'
D yes pack-red          "${R1L}FAST_LINTS_EXIT: 0\n$G"
D yes pack-red-skipped  "${R1L}FAST_LINTS_EXIT: skipped (x)\nTYPECHECK_EXIT: no-typecheck-script\n"
D yes fast-red          "RULES_PACK_EXIT: 0\nFAST_LINTS_EXIT: 1\n$G"
D yes both-red          "${R1L}FAST_LINTS_EXIT: 1\n$G"
D yes gate-skipped      "${R1L}UNIT_EXIT: no-test-script\nSELECTION_GATE_EXIT: skipped (an earlier verify step is red: RULES_PACK_EXIT: 1)\n"
D yes repro-skipped     "${R1L}REPRO_EXIT: skipped (an earlier verify step is red: RULES_PACK_EXIT: 1)\n"
D no  both-green        "RULES_PACK_EXIT: 0\nFAST_LINTS_EXIT: 0\n$G"
D no  later-line        "RULES_PACK_EXIT: 0\nFAST_LINTS_EXIT: 0\n== unit ==\nRULES_PACK_EXIT: 1\nUNIT_EXIT: 0\n"
D no  typecheck-red     "${R1L}TYPECHECK_EXIT: 2\n"
D no  unit-red          "${R1L}UNIT_EXIT: 1\n"
D no  unit-124          "${R1L}UNIT_EXIT: 124\n"
D no  closure-red       "${R1L}CLOSURE_LINT_EXIT: 1\n"
D no  ci-local-red      "${R1L}CI_LOCAL_EXIT: 1\n"
D no  selection-red     "${R1L}SELECTION_GATE_EXIT: 1\n"
D no  verify-timeout    "${R1L}VERIFY_TIMEOUT: unit\n"
D no  required-cnr      "${R1L}REQUIRED_COULD_NOT_RUN: fast-lints (x)\n"
D no  repro-red         "${R1L}REPRO_EXIT: still-red\n"
D no  repro-cnr         "${R1L}REPRO_EXIT: could-not-run (x)\n"
D no  pack-cnr          "RULES_PACK_EXIT: could-not-run (rc 1, 3s)\n$G"
D no  not-column-0      "  x: RULES_PACK_EXIT: 1\n$G"
D no  empty             ""
bash -c '. "$1" 2>/dev/null; brlr_only_lint_red "$2"' _ "$FRAG" "$T/no-such" >/dev/null 2>&1; [ $? = 1 ] && ok || bad "D no file: want rc 1"
fi   # D

# ── G: green after the retry ────────────────────────────────────────────────
if only G; then
G1
[ "$(SEQ)" = "agent pack-red fast-clean typecheck unit ci-clean agent pack-clean fast-clean typecheck unit ci-clean sel-green push comment" ] && ok || bad "G1 the event order: [$(SEQ)] $(tail -3 "$T/rig.out")"
[ "$(cat "$K/sid.2" 2>/dev/null)" = "$SID" ] && [ ! -s "$K/sid.1" ] && ok || bad "G1 the retry resumes the round's session: '$(cat "$K/sid.2" 2>/dev/null)'"
grep -qF -- "$LINE" "$K/prompt.2" 2>/dev/null && ok || bad "G1 the prompt holds the exact finding line: $(cat "$K/prompt.2" 2>/dev/null)"
grep -qF 'red on branch ticket/TK-7 in: rules-pack [plan-diff-bind] (round 1 of 1)' "$K/prompt.2" 2>/dev/null && ok || bad "G1 the prompt names the red id and the round"
[ "$(cat "$K/args.2" 2>/dev/null)" = "execute model-under-test build.execute.fallback" ] && ok || bad "G1 the routed call: '$(cat "$K/args.2" 2>/dev/null)'"
[ "$(cat "$K/to.2" 2>/dev/null)" = 1800 ] && ok || bad "G1 the call timeout is the 1800 fallback of run_build.verify.fix_timeout_s: '$(cat "$K/to.2" 2>/dev/null)'"
[ "$(cat "$ST/tproj/ck.fix-run.txt")" = "report of call 1" ] && ok || bad "G1 the first call's final report stays"
[ "$(grep -cx llm "$K/counts")" = 2 ] && ok || bad "G1 two llm counts"
[ "$(git -C "$ORIGIN" ls-tree --name-only "$PB" | grep -c bad-pack)" = 0 ] && [ "$(ohead)" != "$BASEHEAD" ] && ok || bad "G1 the pushed head carries the fix"
grep -q "LINT-RETRY round 1/1 session=$SID rc=0 red=\[\]" "$K/say" && ok || bad "G1 the log line: $(grep LINT "$K/say")"
[ "$(grep -c -- '--skip-rules-pack' "$K/ci-args")" = 2 ] && ok || bad "G1 ci-local runs with --skip-rules-pack both times"
want G1 red-comment 0; want G1 job-event 0
grep -q '^RULES_PACK_EXIT: 0$' "$VF" && grep -q '^UNIT_EXIT: 0$' "$VF" && ok || bad "G1 the verify file holds the new head's lines"
grep -q '^RULES_PACK_EXIT: 1$' "$ST/tproj/ck.lint-retry/verify-first.txt" 2>/dev/null && ok || bad "G1 the first verify stays as verify-first.txt"

CLEAN; ROW prepush.fix_rounds 3; AG 1 "$WRITE_PACK"; AG 2 "echo half > half.txt; $C"; AG 3 "$FIX_PACK"; RIG
want G2 agent 3; want G2 push 1; want G2 pack-red 2; want G2 red-comment 0
grep -qF '(round 2 of 3)' "$K/prompt.3" 2>/dev/null && ok || bad "G2 the second brief names round 2 of 3"

CLEAN; AG 1 "printf '%s\n' '$FLINE' > bad-fast.txt; $C"; AG 2 "git rm -q bad-fast.txt; $C"; RIG
want G3 agent 2; want G3 push 1; want G3 red-comment 0
grep -qF -- "$FLINE" "$K/prompt.2" 2>/dev/null && grep -qF 'fast-lints: done tests/a-test.sh rc=1' "$K/prompt.2" && ok || bad "G3 the brief holds the red suite's lines"
grep -qF 'in: fast-lints [tests/a-test.sh] (round' "$K/prompt.2" 2>/dev/null && ok || bad "G3 only the red suite is named"
fi   # G

# ── P: red at the bound ─────────────────────────────────────────────────────
if only P; then
CLEAN; AG 1 "$WRITE_PACK"; AG 2 "$STUCK"; RIG
[ "$(SEQ)" = "agent pack-red fast-clean typecheck unit ci-clean agent pack-red fast-clean typecheck unit ci-clean sel-green push red-comment job-open job-event comment" ] && ok || bad "P1 the event order: [$(SEQ)] say: $(tail -3 "$K/say")"
NH=$(ohead)
[ "$NH" != "$BASEHEAD" ] && ok || bad "P1 the head is pushed"
grep -qF 'plan-diff-bind' "$K/red-comment" 2>/dev/null && grep -qF "after 1 fix round(s), so head ${NH:0:12} was pushed red" "$K/red-comment" && ok || bad "P1 the comment names the check and the head: $(cat "$K/red-comment" 2>/dev/null)"
[ "$(cat "$K/job-open" 2>/dev/null)" = "tproj prepush-red/blocked-resolver/$SLUG#7@$NH prepush-red prepush-red" ] && ok || bad "P1 the job row: $(cat "$K/job-open" 2>/dev/null)"
[ "$(cat "$K/job-event" 2>/dev/null)" = "job-1 prepush-red PREPUSH_RED_PUSHED head=${NH:0:12} rounds=1 red=rules-pack [plan-diff-bind]" ] && ok || bad "P1 the event: $(cat "$K/job-event" 2>/dev/null)"
[ "$(cat "$K/job-update" 2>/dev/null)" = "job-1 status=done stage=done" ] && ok || bad "P1 the job is closed"
grep -qF "PREPUSH-RED-PUSHED project=tproj key=ck head=${NH:0:12} ids=rules-pack [plan-diff-bind] rounds=1" "$H/logs/prepush-gate.log" 2>/dev/null && ok || bad "P1 the PREPUSH-RED-PUSHED line"
[ "$(grep -c '^RULES_PACK_EXIT: at-bound-push (was 1)$' "$VF")" = 1 ] && ok || bad "P1 the at-bound value: $(grep _EXIT "$VF")"
grep -q 'count posted' "$K/say" && ok || bad "P1 the count is said"

CLEAN; ROW prepush.at_bound block; AG 1 "$WRITE_PACK"; AG 2 "$STUCK"; RIG
want P2 agent 2; refused P2
grep -q '^RULES_PACK_EXIT: 1$' "$VF" && ok || bad "P2 the red exit line stays"
grep -qF -- "$LINE" "$ST/tproj/ck.rules-pack/findings.txt" 2>/dev/null && ok || bad "P2 the findings stay for the next brief"

CLEAN; touch "$K/push-fails"; AG 1 "$WRITE_PACK"; AG 2 "$STUCK"; RIG
want P3a push-rejected 1; want P3a red-comment 0; want P3a job-event 0
[ ! -e "$H/logs/prepush-gate.log" ] && ok || bad "P3a no PREPUSH-RED-PUSHED line without a push"
CLEAN; touch "$K/job-fails"; AG 1 "$WRITE_PACK"; AG 2 "$STUCK"; RIG
want P3b push 1; want P3b red-comment 1; want P3b job-event 0
[ "$(grep -c 'count was not posted' "$K/say")" = 1 ] && ok || bad "P3b one line says the count was not posted: $(tail -3 "$K/say")"
CLEAN; touch "$K/event-fails"; AG 1 "$WRITE_PACK"; AG 2 "$STUCK"; RIG
[ "$(grep -c 'count was not posted' "$K/say")" = 1 ] && [ "$(grep -c 'count posted' "$K/say")" = 0 ] && ok || bad "P3b a refused event is not a posted count: $(tail -3 "$K/say")"
[ -s "$K/job-update" ] && ok || bad "P3b the opened job is closed when its event is refused"
CLEAN; touch "$K/comment-fails"; AG 1 "$WRITE_PACK"; AG 2 "$STUCK"; RIG
want P3c push 1; want P3c job-event 1
[ "$(grep -c 'comment was not posted' "$K/say")" = 1 ] && ok || bad "P3c one line says the comment was not posted"

for r in unit sel ci; do
  CLEAN; AG 1 "$WRITE_PACK"; AG 2 "echo x > bad-$r.txt; $C"; RIG
  want "P4 $r" agent 2; refused "P4 $r"
done
CLEAN; AG 1 "$WRITE_PACK"; AG 2 "printf 'file a.test.ts\n' > '$ST/tproj/ck.repro.txt'; $STUCK"; touch "$K/repro-red"; RIG
want "P4 repro" repro 1; refused "P4 repro"
grep -q '^REPRO_EXIT: still-red' "$VF" && ok || bad "P4 the repro ran in the tail: $(grep REPRO "$VF")"

# P5: the last round leaves an uncommitted edit. The rest of the verify judges
# the commit that is pushed, not that edit: the edit is saved and dropped.
CLEAN; AG 1 "$WRITE_PACK"; AG 2 "echo half >> pr.txt"; RIG
want P5 pack-red 1; want P5 push 1; want P5 red-comment 1; want P5 sel-green 1; want P5 unit 1
grep -qF '+half' "$ST/tproj/ck.lint-retry/uncommitted.patch" 2>/dev/null && ok || bad "P5 the uncommitted edit is saved"
[ "$(git -C "$ORIGIN" show "$PB:pr.txt")" = pr ] && ok || bad "P5 the pushed head has no half edit"
# P6: the last call commits AND leaves an edit. The commit was not linted in the
# loop, so it is linted before anything says it is red.
CLEAN; AG 1 "$WRITE_PACK"; AG 2 "$STUCK; echo half >> pr.txt"; RIG
want "P6 still red" pack-red 2; want "P6 still red" unit 2; want "P6 still red" push 1; want "P6 still red" red-comment 1
CLEAN; AG 1 "$WRITE_PACK"; AG 2 "$FIX_PACK; echo half >> pr.txt"; RIG
want "P6 green" pack-clean 1; want "P6 green" unit 2; want "P6 green" push 1; want "P6 green" red-comment 0; want "P6 green" job-event 0
CLEAN; AG 1 "$WRITE_PACK"; AG 2 "echo x > cnr-pack.txt; $FIX_PACK; echo half >> pr.txt"; RIG
want "P6 could-not-run" pack-cnr 1; refused "P6 could-not-run"
fi   # P

# ── N1: no lint retry ───────────────────────────────────────────────────────
if only N; then
CLEAN; AG 1 "echo x > bad-tc.txt; $WRITE_PACK"; RIG
want "N1 typecheck" agent 1; refused "N1 typecheck"
N1U; want "N1 unit" agent 1; refused "N1 unit"
CLEAN; touch "$K/foreign"; AG 1 "$WRITE_PACK"; RIG
want "N1 author" agent 1; refused "N1 author"
CLEAN; echo 1 > "$K/agent-rc.1"; AG 1 "$WRITE_PACK"; RIG
want "N1 agent rc 1" agent 1; refused "N1 agent rc 1"
CLEAN; AG 1 "$WRITE_PACK
git checkout -q -b side; echo a > c.txt; $C; git checkout -q brfix/ck; echo b > c.txt; $C; git merge side >/dev/null 2>&1"; RIG
want "N1 unmerged" agent 1; refused "N1 unmerged"
grep -q '^UNRESOLVED_PATHS: c.txt' "$VF" && ok || bad "N1 unmerged: the fixture has no unmerged path"
CLEAN; AG 1 "printf '%s\n' '$LINE' > bad-pack.txt"; RIG
want "N1 no own commit" agent 1; refused "N1 no own commit"
fi   # N

# ── S1: the session pick ────────────────────────────────────────────────────
if only S; then
s1() { [ "$(cat "$K/agent.n")" = 2 ] && [ ! -s "$K/sid.2" ] && grep -q 'LINT-RETRY round 1/1 session=fresh' "$K/say" && ok || bad "S1 $1: want a fresh call, got '$(cat "$K/sid.2" 2>/dev/null)' ($(grep LINT "$K/say"))"; want "S1 $1" push 1; }
CLEAN; touch "$K/no-session"; AG 1 "$WRITE_PACK"; AG 2 "$FIX_PACK"; RIG; s1 no-file
CLEAN; touch "$K/no-session"; printf '%s\t/none\n' "$SID" > "$ST/tproj/ck.fix-run.txt.session"; touch -d 2020-01-01 "$ST/tproj/ck.fix-run.txt.session"
AG 1 "$WRITE_PACK"; AG 2 "$FIX_PACK"; RIG; s1 older-than-the-worktree
CLEAN; AG 1 "$WRITE_PACK; : > \"\$5.ctxkill\""; AG 2 "$FIX_PACK"; RIG; s1 ctxkill
CLEAN; scratch_rm "$T/projects/p1"; AG 1 "$WRITE_PACK"; AG 2 "$FIX_PACK"; RIG; s1 no-transcript
# A session that the retry call itself filled to its context stop is not resumed again.
CLEAN; ROW prepush.fix_rounds 2; AG 1 "$WRITE_PACK"; AG 2 "$STUCK; : > \"\$5.ctxkill\""; AG 3 "$FIX_PACK"; RIG
[ "$(cat "$K/sid.2" 2>/dev/null)" = "$SID" ] && [ -e "$K/sid.3" ] && [ ! -s "$K/sid.3" ] && ok || bad "S1 a context-stopped retry: round 2 must be fresh"
fi   # S

# ── K1: the knobs ───────────────────────────────────────────────────────────
if only K; then
CLEAN; ROW prepush.fix_rounds 0; AG 1 "$WRITE_PACK"; RIG
[ "$(SEQ)" = "agent pack-red fast-clean typecheck unit ci-clean sel-green push red-comment job-open job-event comment" ] && ok || bad "K1 rounds 0, push: [$(SEQ)]"
CLEAN; scratch_rm "$T/rows"; AG 1 "$WRITE_PACK"; AG 2 "$STUCK"; RIG
want "K1 unreadable rows" agent 2; refused "K1 unreadable rows"
CLEAN; ROW prepush.fix_rounds.tproj 2; ROW prepush.at_bound.tproj block; AG 1 "$WRITE_PACK"; AG 2 "$STUCK"; AG 3 "$STUCK"; RIG
want "K1 project rows" agent 3; refused "K1 project rows"
CLEAN; AG 1 "$WRITE_PACK"; AG 2 "$FIX_PACK"; BUDGET=119 RIG
want "K1 no time" agent 1; refused "K1 no time"
grep -q 'BR_LINT_RETRY_MIN_S' "$K/say" && ok || bad "K1 one line says there is no time: $(tail -3 "$K/say")"
CLEAN; AG 1 "$WRITE_PACK"; AG 2 "$FIX_PACK"; BR_LINT_RETRY_MIN_S=60 BUDGET=119 RIG
want "K1 lower floor" agent 2; want "K1 lower floor" push 1
CLEAN; AG 1 "$WRITE_PACK"; AG 2 "$FIX_PACK"; BR_LINT_RETRY_MIN_S=soon BUDGET=119 RIG
want "K1 a bad floor is the 120 fallback" agent 1
CLEAN; echo 100 > "$K/bump-typecheck.1"; AG 1 "$WRITE_PACK"; AG 2 "$FIX_PACK"; BUDGET=1000 RIG
[ "$(cat "$K/to.2" 2>/dev/null)" = 800 ] && ok || bad "K1 the call leaves the re-verify its time (1000 - 100 used - 100 kept): '$(cat "$K/to.2" 2>/dev/null)'"
CLEAN; ROW run_build.verify.fix_timeout_s 300; AG 1 "$WRITE_PACK"; AG 2 "$FIX_PACK"; RIG
[ "$(cat "$K/to.2" 2>/dev/null)" = 300 ] && ok || bad "K1 the fix_timeout_s row bounds the call: '$(cat "$K/to.2" 2>/dev/null)'"
CLEAN; mv "$H/bin/lib/prepush-rounds.sh" "$T/pr.keep"; AG 1 "$WRITE_PACK"; AG 2 "$FIX_PACK"; RIG
want "K1 no lib" agent 1; refused "K1 no lib"; mv "$T/pr.keep" "$H/bin/lib/prepush-rounds.sh"
fi   # K

# ── X: the retry goes wrong ─────────────────────────────────────────────────
if only X; then
CLEAN; ROW prepush.at_bound block; AG 1 "$WRITE_PACK"; RIG
want "X1 no commit" agent 2; want "X1 no commit" pack-red 1; refused "X1 no commit"
CLEAN; ROW prepush.at_bound block; AG 1 "$WRITE_PACK"; AG 2 "echo x > o.txt; $C; git rm -q bad-pack.txt"; RIG
want "X1 uncommitted fix" agent 2; want "X1 uncommitted fix" pack-clean 0; refused "X1 uncommitted fix"
CLEAN; ROW prepush.fix_rounds 2; AG 1 "$WRITE_PACK"; AG 2 "git rm -q bad-pack.txt"; AG 3 "git commit -qm late"; RIG
want "X1 committed one round later" pack-clean 1; want "X1 committed one round later" push 1; want "X1 committed one round later" red-comment 0
X2; want X2 agent 2; want X2 unit 2; refused X2
CLEAN; AG 1 "$WRITE_PACK"; AG 2 "echo x > cnr-pack.txt; $FIX_PACK"; RIG
want X3 pack-cnr 1; refused X3
grep -q '^REQUIRED_COULD_NOT_RUN: rules-pack' "$VF" && ok || bad "X3 the refusal is in the verify file"
# X3b: a lint that prints no exit line on the re-run is not green.
mkdir -p "$T/x3b"; printf 'RULES_PACK_EXIT: 1\nFAST_LINTS_EXIT: 0\n' > "$T/x3b/verify-first.txt"
bash -c '. "$1"; ST="$2"; brvb_left() { echo 9; }; frpk_verify_lines() { :; }; frfl_verify_lines() { echo "FAST_LINTS_EXIT: 0"; }; _brlr_lints tproj ck . "$2"' _ "$FRAG" "$T/x3b" 2>/dev/null
[ "$(grep -c '^REQUIRED_COULD_NOT_RUN: RULES_PACK ' "$T/x3b/lints.txt" 2>/dev/null)" = 1 ] && [ "$(grep -c '^REQUIRED_COULD_NOT_RUN: ' "$T/x3b/lints.txt")" = 1 ] && ok || bad "X3b: $(cat "$T/x3b/lints.txt" 2>/dev/null)"
CLEAN; echo 9000 > "$K/bump-typecheck.2"; AG 1 "$WRITE_PACK"; AG 2 "$FIX_PACK; git rev-parse HEAD > '$K/lint-commit'"; RIG
want X4 verify-timeout 1; want X4 push 0; want X4 unit 1
grep -q 'fixrounds' "$K/record" && bad "X4 a verify timeout spends no fix round: $(cat "$K/record")" || ok
[ -s "$K/lint-commit" ] && [ "$(jq -r .agent_done.commit "$K/rec.json")" = "$(cat "$K/lint-commit")" ] && ok || bad "X4 .agent_done.commit is the lint commit: $(jq -c .agent_done "$K/rec.json")"
CLEAN; AG 1 "$WRITE_PACK"; AG 2 "$STUCK"; AG 3 "$FIX_PACK"; RIG 2
want X5 push 2; want X5 red-comment 1; want X5 job-event 1
fi   # X

# ── R: the readers ──────────────────────────────────────────────────────────
if only R; then
printf 'RULES_PACK_EXIT: at-bound-push (was 1)\nFAST_LINTS_EXIT: at-bound-push (was 1)\nTYPECHECK_EXIT: 0\nUNIT_EXIT: 0\n' > "$T/r1.txt"
sed 's/at-bound-push (was 1)/1/' "$T/r1.txt" > "$T/r1c.txt"
grep -E '^  grep -qE .*RULES_PACK_EXIT.*"\$out" && vrc=1$' "$BR" > "$T/redline.sh"
[ "$(grep -c . "$T/redline.sh")" = 1 ] && ok || bad "R1 the driver's red grep could not be extracted"
redline() { out="$1" bash -c 'vrc=0; . "$1"; echo $vrc' _ "$T/redline.sh"; }
[ "$(redline "$T/r1.txt")" = 0 ] && ok || bad "R1 the driver reads the at-bound value as red"
[ "$(redline "$T/r1c.txt")" = 1 ] && ok || bad "R1 control: a plain 1 is red"
r1() { bash -c 'say() { :; }; . "$1"; . "$2"; BRVB_BUDGET=9000; BRVB_T0=$(date +%s); shift 2; "$@"' _ "$FD/bh-9906-verify-budget.sh" "$FD/bh-10756-fixround-fastlints.sh" "$@" >/dev/null 2>&1; echo $?; }
[ "$(r1 brvb_tail_skip selection-gate "$T/r1.txt")" = 1 ] && [ "$(r1 brvb_tail_skip selection-gate "$T/r1c.txt")" = 0 ] && ok || bad "R1 brvb_tail_skip"
[ "$(r1 frfl_required_refuse "$T/r1.txt")" = 1 ] && ok || bad "R1 frfl_required_refuse"

CLEAN; ROW prepush.at_bound block
AG 1 "printf '%s\n' '$LINE' 'hub-load: tests/q-test.sh   two  spaces' 'prepush-gate: x green rc=0' > bad-pack.txt; printf '%s\n' '$FLINE' > bad-fast.txt; $C"; AG 2 "$STUCK"; RIG
HARNESS="$H" bash -c '. "$1"; pprd_findings "$2"' _ "$H/bin/lib/prepush-rounds.sh" "$ST/tproj/ck.lint-retry/gate-1.txt" > "$T/r2.txt" 2>/dev/null
miss=0; seen=0; while IFS= read -r l; do seen=$((seen+1)); grep -qxF -- "  $l" "$T/r2.txt" || miss=$((miss+1)); done < <(cat "$ST/tproj/ck.rules-pack/findings.txt" "$ST/tproj/ck.fast-lints/findings.txt")
[ "$seen" = 5 ] && [ "$miss" = 0 ] && ok || bad "R2 pprd_findings lost $miss of $seen finding line(s)"
[ "$(grep -c '^prepush-gate: .* red rc=1$' "$T/r2.txt")" = 2 ] && ok || bad "R2 both component rows: $(cat "$T/r2.txt")"
IDS=$(bash -c '. "$1"; ST="$2"; brlr_ids tproj ck "$3"' _ "$FRAG" "$ST" "rules-pack fast-lints" 2>/dev/null)
[ "$IDS" = "rules-pack [hub-load,plan-diff-bind,prepush-gate], fast-lints [tests/a-test.sh]" ] && ok || bad "R2 the ids: '$IDS'"
[ "$(bash -c '. "$1"; pprd_comment "$2" 1 abc' _ "$H/bin/lib/prepush-rounds.sh" "$IDS" | grep -c '^- `')" = 2 ] && ok || bad "R2 pprd_comment lists each id"
fi   # R

# ── B1: the round brief ─────────────────────────────────────────────────────
if only B; then
CLEAN; RIG
grep -qF -- "$(tail -1 "$DIR/prompts/fix-round.d/plan-paths.md")" "$K/prompt.1" 2>/dev/null && ok || bad "B1 the first brief carries plan-paths.md"
mv "$H/prompts/fix-round.d/plan-paths.md" "$T/pp.keep"
CLEAN; RIG
grep -qF 'If this round adds or changes a path, add it to the plan' "$K/prompt.1" 2>/dev/null && ok || bad "B1 without the file: the one-line form"
mv "$T/pp.keep" "$H/prompts/fix-round.d/plan-paths.md"
fi   # B

# ── M: mutants ──────────────────────────────────────────────────────────────
if only M; then
grep -v 'brlr_retry "' "$T/fixround.sh" > "$T/fr-m1.sh"
cmp -s "$T/fixround.sh" "$T/fr-m1.sh" && bad "M1 the mutation changed nothing"
FR="$T/fr-m1.sh" G1; [ "$(CNT agent)" = 1 ] && [ "$(CNT push)" = 0 ] && ok || bad "M1 with call 1 cut, G1 must go red: [$(SEQ)]"
[ -r "$FRAG" ] && cp "$FRAG" "$T/frag.sh" || : > "$T/frag.sh"
sed '/# other-red$/d' "$T/frag.sh" > "$T/lr-m2.sh"
cmp -s "$T/frag.sh" "$T/lr-m2.sh" && bad "M2 the mutation changed nothing"
LR="$T/lr-m2.sh" N1U; [ "$(CNT agent)" = 2 ] && ok || bad "M2 with the other-red check cut, N1 must go red: [$(SEQ)]"
sed 's/^\( *\)brlr_tail .*# full-tail$/\1:/' "$T/frag.sh" > "$T/lr-m3.sh"
cmp -s "$T/frag.sh" "$T/lr-m3.sh" && bad "M3 the mutation changed nothing"
LR="$T/lr-m3.sh" X2; [ "$(CNT push)" = 1 ] && ok || bad "M3 with the tail cut, X2 must go red: [$(SEQ)]"
fi   # M

bash -n "$FRAG" 2>/dev/null && ok || bad "the fragment does not parse"
if command -v shellcheck >/dev/null 2>&1; then shellcheck -S error "$FRAG" >/dev/null && ok || bad "shellcheck -S error"; fi

echo "br-lint-retry.bh-11899-test: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
