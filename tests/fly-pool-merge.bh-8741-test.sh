#!/bin/bash
# tests/fly-pool-merge.bh-8741-test.sh — BH-8741 (BH-7454.2 + lead findings of
# PR #8785): two branches that each add a config/fly-pool.d/ fragment merge
# with no hand work, and a hand edit of the render bin/fly-pool.sh is never
# dropped, by the merge conductor or by archie-fm.
#
# WHAT THIS PINS. Real git, real merges, the REAL fragments of this repo.
# Every case builds its own repo under $T (scratch_install_closure of
# bin/fly-pool-build.sh, so the generator and both seams), with pinned git
# dates, so no case shares a repo with another and order does not matter.
#   R1  mc_regen_cmd_for_path bin/fly-pool.sh = `bin/fly-pool-build.sh --write`,
#       from the conf and from the compiled default; 5 near misses map to nothing
#   G1  merge of two fragment siblings: only bin/fly-pool.sh conflicts;
#       mc_resolve_generated rc 0; --check rc 0; alpha before beta
#   G2  the same by rebase (REBASE_HEAD); G3 by cherry-pick (CHERRY_PICK_HEAD)
#   G4  both sides add the functions by hand: mc_resolve_generated rc 1
#   G5  theirs hand-edited; G6 ours hand-edited; G6b ours differs only by the
#       final newline; G6c ours hand-edited a line that theirs put in the
#       fragment; G7 theirs predates the split; G8 no MERGE_HEAD resolves;
#       G8b modify/delete: each rc 1, markers back, the hand line kept,
#       stages still in the index, the guard reason in the mc log
#   G9  not unmerged: clean tree, another path unmerged, no repo, a tree
#       inside an outer repo with that path unmerged: --write rc 0
#   M1  a guard that always returns 0: G5 and G6 lose the hand line
#   M2  no row in the conf and none in the default: G1 is rc 1
#   A1  archie-fm, PR hand-edited bin/fly-pool.sh, main added a fragment:
#       afm_rr_resolve_path rc 1, the PR's hand line survives (lead finding 2)
#   A1b the PR side predates the split; A1c the guard lib cannot load: rc 1
#   A2  archie-fm, two fragment siblings: rc 0 regenerate, and the queued
#       command renders BOTH sides' fragments
#   M3  afm_rr_regen_guard() { return 0; }: A1 loses the PR's hand line
#
# Run from anywhere: tests/fly-pool-merge.bh-8741-test.sh (exit 0 = pass)
set -uo pipefail
# shellcheck source=tests/lib/scratch.sh
. "$(dirname "$0")/lib/scratch.sh" || exit 1
DIR=$(cd "$(dirname "$0")/.." && pwd)
FRAG="$DIR/config/fly-pool.d"
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); echo "  ok   $1"; }
bad() { FAIL=$((FAIL+1)); echo "  FAIL $1"; }

export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1
export GIT_AUTHOR_NAME=fixture GIT_AUTHOR_EMAIL=fixture@example.com
export GIT_COMMITTER_NAME=fixture GIT_COMMITTER_EMAIL=fixture@example.com
export GIT_AUTHOR_DATE='2026-11-28T18:00:00Z' GIT_COMMITTER_DATE='2026-11-28T18:00:00Z'

# The conductor library, sourced against a SCRATCH harness.
export HARNESS="$T/h"
mkdir -p "$T/h/bin/lib" "$T/h/logs" "$T/h/state" "$T/h/flags" "$T/h/locks" "$T/h/builds" "$T/h/config" "$T/tmp"
cp "$DIR/config/generated-paths.conf" "$DIR/config/regenerated-paths.conf" "$T/h/config/" || exit 1
export TMPDIR="$T/tmp"
# shellcheck source=/dev/null
. "$DIR/bin/lib/merge-conductor-lib.sh" || exit 1
mc_init
MCLOG="$T/h/logs/merge-conductor.log"
touch "$MCLOG"
# shellcheck source=/dev/null
. "$DIR/bin/lib/archie-fm-repair.sh" || exit 1
# afm_rr_run sets the union allowlist before it resolves a path; so does this.
AFM_RR_GLOBS=$AFM_RR_GLOBS_DEFAULT

NHEAD=$(cd "$FRAG" && LC_ALL=C cat [01][0-9][0-9][0-9]-*.sh | wc -l)
R=""; WHY=""; RC=""
g() { git -C "$R" "$@" >/dev/null 2>&1; }
commit() { g add -A && git -C "$R" -c commit.gpgsign=false commit -q -m "$1" >/dev/null 2>&1; }

# mkrepo <name> — a repo at $T/<name>: commit `pre` holds the generator and the
# render with no fragment dir (before the split); main adds the real fragments.
# MUT_GUARD=1 installs a guard that always returns 0 (M1).
mkrepo() {
  R="$T/$1"
  mkdir -p "$R/bin" "$R/config/fly-pool.d" || return 1
  git init -q -b main "$R" || return 1
  scratch_install_closure bin/fly-pool-build.sh "$R" >/dev/null || return 1
  [ "${MUT_GUARD:-0}" = 1 ] && printf 'fpb_merge_guard() { return 0; }\n' > "$R/bin/lib/fly-pool-build-guard.sh"
  (cd "$FRAG" && LC_ALL=C cat [0-9][0-9][0-9][0-9]-*.sh) > "$R/bin/fly-pool.sh" && chmod 755 "$R/bin/fly-pool.sh" || return 1
  commit pre && g tag pre || return 1
  cp -p "$FRAG"/[0-9][0-9][0-9][0-9]-*.sh "$FRAG/README.md" "$R/config/fly-pool.d/" || return 1
  # BH-11949: the generator that runs is origin/main's, as every lane's clone has.
  commit split && g update-ref refs/remotes/origin/main HEAD
}
# frag_add <name> <function name> — add a fragment, --write, commit.
frag_add() {
  printf '%s() { echo %s; }\n' "$2" "$2" > "$R/config/fly-pool.d/$1" || return 1
  (cd "$R" && bin/fly-pool-build.sh --write) || return 1
  commit "frag $1"
}
# hand_add <line> — put <line> in bin/fly-pool.sh where a 1950 fragment renders.
hand_add() { sed -i "${NHEAD}a\\$1" "$R/bin/fly-pool.sh" && commit "hand $1"; }
unmerged() { git -C "$R" diff --name-only --diff-filter=U | tr '\n' ' ' | sed 's/ $//'; }
has_stage() { git -C "$R" ls-files -u -- bin/fly-pool.sh | awk -v s="$1" '$3 == s { f = 1 } END { exit !f }'; }
log_mark() { LOG0=$(wc -l < "$MCLOG"); }
log_new() { tail -n +$((LOG0 + 1)) "$MCLOG"; }
# resolve — the conductor's resolver on bin/fly-pool.sh; sets RC.
resolve() { log_mark; mc_resolve_generated "$R" bin/fly-pool.sh "" >/dev/null 2>&1; RC=$?; }
# kept <hand line> <reason text> — the refusal kept the conflict and the edit.
kept() {
  [ "$RC" = 1 ] || { WHY="rc=$RC, want 1"; return 1; }
  grep -q '^<<<<<<< ' "$R/bin/fly-pool.sh" || { WHY="no conflict markers in the worktree file"; return 1; }
  grep -qF -- "$1" "$R/bin/fly-pool.sh" || { WHY="the line '$1' is gone"; return 1; }
  has_stage 2 && has_stage 3 || { WHY="stages 2/3 left the index"; return 1; }
  log_new | grep -q "merge guard: .*$2" || { WHY="no 'merge guard: ...$2' line in the mc log: $(log_new | tail -2)"; return 1; }
  return 0
}
# both_rendered — --check rc 0 and alpha renders before beta.
both_rendered() {
  local a b
  (cd "$R" && bin/fly-pool-build.sh --check) >/dev/null 2>&1 || { WHY="--check rc != 0 after the resolve"; return 1; }
  a=$(grep -n '^fpb_alpha_9001()' "$R/bin/fly-pool.sh" | cut -d: -f1)
  b=$(grep -n '^fpb_beta_9002()' "$R/bin/fly-pool.sh" | cut -d: -f1)
  [ -n "$a" ] && [ -n "$b" ] && [ "$a" -lt "$b" ] || { WHY="alpha at '$a', beta at '$b'"; return 1; }
}
# siblings <name> — branch a adds alpha, branch b adds beta; a is checked out.
siblings() {
  mkrepo "$1" || return 1
  g checkout -q -b b main && frag_add 1950-bh-9002-beta.sh fpb_beta_9002 || return 1
  g checkout -q -b a main && frag_add 1950-bh-9001-alpha.sh fpb_alpha_9001
}

# --- R1 ----------------------------------------------------------------------
CMD=$(mc_regen_cmd_for_path bin/fly-pool.sh 2>/dev/null); RC=$?
[ "$RC" = 0 ] && [ "$CMD" = 'bin/fly-pool-build.sh --write' ] && ok "R1 conf: bin/fly-pool.sh -> bin/fly-pool-build.sh --write" \
  || bad "R1 conf: rc=$RC cmd='$CMD'"
CMD=$(MC_REGENERATED_PATHS_CONF="$T/no-such.conf" mc_regen_cmd_for_path bin/fly-pool.sh 2>/dev/null); RC=$?
[ "$RC" = 0 ] && [ "$CMD" = 'bin/fly-pool-build.sh --write' ] && ok "R1 compiled default: the same row" \
  || bad "R1 compiled default: rc=$RC cmd='$CMD'"
for p in bin/fly-pool-build.sh config/fly-pool.d/0100-head.sh fly-pool.sh bin/fly-pool.sh.orig x/bin/fly-pool.sh; do
  mc_regen_cmd_for_path "$p" >/dev/null 2>&1 && bad "R1 near miss '$p' maps to a command" || ok "R1 near miss '$p': no row"
done

# --- G1 G2 G3: fragment siblings settle by a regenerate ----------------------
case_g1() {
  siblings "g1$1" || { WHY="setup"; return 1; }
  g merge -q --no-edit b
  [ "$(unmerged)" = bin/fly-pool.sh ] || { WHY="unmerged: '$(unmerged)'"; return 1; }
  [ -n "$(git -C "$R" ls-files -u -- config/fly-pool.d)" ] && { WHY="a fragment is unmerged"; return 1; }
  resolve
  [ "$RC" = 0 ] || { WHY="mc_resolve_generated rc=$RC: $(log_new | tail -1)"; return 1; }
  commit merge || { WHY="commit"; return 1; }
  both_rendered
}
case_g1 "" && ok "G1 merge of two fragment siblings: only the render conflicts, rc 0, --check rc 0, alpha before beta" || bad "G1 $WHY"

case_g2() {
  siblings g2 || { WHY="setup"; return 1; }
  g rebase b
  git -C "$R" rev-parse -q --verify REBASE_HEAD >/dev/null || { WHY="no REBASE_HEAD: the rebase did not stop"; return 1; }
  [ "$(unmerged)" = bin/fly-pool.sh ] || { WHY="unmerged: '$(unmerged)'"; return 1; }
  resolve
  [ "$RC" = 0 ] || { WHY="rc=$RC: $(log_new | tail -1)"; return 1; }
  GIT_EDITOR=true git -C "$R" -c commit.gpgsign=false rebase --continue >/dev/null 2>&1 || { WHY="rebase --continue"; return 1; }
  both_rendered
}
case_g2 && ok "G2 rebase (REBASE_HEAD): rc 0, both functions" || bad "G2 $WHY"

case_g3() {
  siblings g3 || { WHY="setup"; return 1; }
  g cherry-pick b
  git -C "$R" rev-parse -q --verify CHERRY_PICK_HEAD >/dev/null || { WHY="no CHERRY_PICK_HEAD"; return 1; }
  resolve
  [ "$RC" = 0 ] || { WHY="rc=$RC: $(log_new | tail -1)"; return 1; }
  commit pick || { WHY="commit"; return 1; }
  both_rendered
}
case_g3 && ok "G3 cherry-pick (CHERRY_PICK_HEAD): rc 0, both functions" || bad "G3 $WHY"

# --- G4: the same two functions added by hand, no fragment -------------------
case_g4() {
  mkrepo g4 || { WHY="setup"; return 1; }
  g checkout -q -b b main && hand_add 'fpb_beta_9002() { echo fpb_beta_9002; }' || { WHY="setup b"; return 1; }
  g checkout -q -b a main && hand_add 'fpb_alpha_9001() { echo fpb_alpha_9001; }' || { WHY="setup a"; return 1; }
  g merge -q --no-edit b
  [ "$(unmerged)" = bin/fly-pool.sh ] || { WHY="unmerged: '$(unmerged)'"; return 1; }
  resolve
  kept 'fpb_alpha_9001() {' 'hand-edited' && grep -qF 'fpb_beta_9002() {' "$R/bin/fly-pool.sh" || { WHY="${WHY:-beta line gone}"; return 1; }
}
case_g4 && ok "G4 both functions added by hand: rc 1, markers and both lines kept" || bad "G4 $WHY"

# --- G5 G6: one side hand-edited the render -----------------------------------
case_g5() { # theirs (b) hand-edited, ours (a) added a fragment
  mkrepo "g5$1" || { WHY="setup"; return 1; }
  g checkout -q -b b main && hand_add '  : fpb_hand_b' || { WHY="setup b"; return 1; }
  g checkout -q -b a main && frag_add 1950-bh-9001-alpha.sh fpb_alpha_9001 || { WHY="setup a"; return 1; }
  g merge -q --no-edit b
  resolve
  kept ': fpb_hand_b' 'theirs .* hand-edited'
}
case_g6() { # ours (a) hand-edited, theirs (b) added a fragment
  mkrepo "g6$1" || { WHY="setup"; return 1; }
  g checkout -q -b b main && frag_add 1950-bh-9002-beta.sh fpb_beta_9002 || { WHY="setup b"; return 1; }
  g checkout -q -b a main && hand_add '  : fpb_hand_a' || { WHY="setup a"; return 1; }
  g merge -q --no-edit b
  resolve
  kept ': fpb_hand_a' 'ours .* hand-edited'
}
case_g5 "" && ok "G5 theirs hand-edited: rc 1, markers back, hand line kept, stages kept, reason logged" || bad "G5 $WHY"
case_g6 "" && ok "G6 ours hand-edited: rc 1, markers back, hand line kept, stages kept, reason logged" || bad "G6 $WHY"

case_g6b() { # ours renders its fragments but dropped the final newline
  siblings g6b || { WHY="setup"; return 1; }
  truncate -s -1 "$R/bin/fly-pool.sh" && commit nonl || { WHY="setup nonl"; return 1; }
  g merge -q --no-edit b
  resolve
  [ "$RC" = 1 ] && has_stage 2 && log_new | grep -q 'merge guard: ours' || { WHY="rc=$RC $(log_new | tail -1)"; return 1; }
}
case_g6b && ok "G6b ours differs from its render only by the final newline: rc 1" || bad "G6b $WHY"

case_g6c() { # ours hand-put line X in the render; theirs put X in the fragment
  local f=2600-reroute-relay.sh n
  siblings g6c || { WHY="setup"; return 1; }
  # n = the lines rendered before 2600-...; on branch a alpha adds one more.
  n=$(cd "$FRAG" && printf '%s\n' [0-9][0-9][0-9][0-9]-*.sh | LC_ALL=C sort | awk '$0 < "2600"' | xargs cat | wc -l)
  sed -i "$((n + 2))a\\  : fpb_hand_x" "$R/bin/fly-pool.sh" && commit handx || { WHY="setup ours"; return 1; }
  g checkout -q b && sed -i "1a\\  : fpb_hand_x" "$R/config/fly-pool.d/$f" && (cd "$R" && bin/fly-pool-build.sh --write) && commit fragx \
    || { WHY="setup theirs"; return 1; }
  g checkout -q a && g merge -q --no-edit b
  resolve
  kept ': fpb_hand_x' 'ours .* hand-edited'
}
case_g6c && ok "G6c ours hand-edited a line theirs put in a fragment: rc 1 (judged per side)" || bad "G6c $WHY"

# --- G7: theirs predates the split -------------------------------------------
case_g7() {
  mkrepo g7 || { WHY="setup"; return 1; }
  g checkout -q -b b pre && hand_add '  : fpb_hand_b' || { WHY="setup b"; return 1; }
  g checkout -q -b a main && frag_add 1950-bh-9001-alpha.sh fpb_alpha_9001 || { WHY="setup a"; return 1; }
  g merge -q --no-edit b
  [ "$(unmerged)" = bin/fly-pool.sh ] || { WHY="unmerged: '$(unmerged)'"; return 1; }
  resolve
  kept ': fpb_hand_b' 'predates the split'
}
case_g7 && ok "G7 theirs predates the split: rc 1, hand line kept" || bad "G7 $WHY"

# --- G8: no theirs commit resolves; G8b modify/delete ------------------------
case_g8() {
  siblings g8 || { WHY="setup"; return 1; }
  g merge -q --no-edit b
  # git >= 2.45 refuses `update-ref -d MERGE_HEAD` (a pseudoref), so remove
  # the file, and prove it no longer resolves before the guard runs.
  rm -f "$(git -C "$R" rev-parse --absolute-git-dir)/MERGE_HEAD"
  git -C "$R" rev-parse -q --verify MERGE_HEAD >/dev/null 2>&1 && { WHY="setup: MERGE_HEAD still resolves"; return 1; }
  [ "$(unmerged)" = bin/fly-pool.sh ] || { WHY="setup: unmerged '$(unmerged)'"; return 1; }
  resolve
  kept 'fpb_alpha_9001() {' 'no MERGE_HEAD' && grep -qF 'fpb_beta_9002() {' "$R/bin/fly-pool.sh" || { WHY="${WHY:-beta gone}"; return 1; }
}
case_g8 && ok "G8 no MERGE_HEAD/CHERRY_PICK_HEAD/REBASE_HEAD: rc 1, markers and both sides kept" || bad "G8 $WHY"

case_g8b() {
  mkrepo g8b || { WHY="setup"; return 1; }
  g checkout -q -b b main && frag_add 1950-bh-9002-beta.sh fpb_beta_9002 || { WHY="setup b"; return 1; }
  g checkout -q -b a main && g rm -q bin/fly-pool.sh && commit del || { WHY="setup a"; return 1; }
  g merge -q --no-edit b
  resolve
  [ "$RC" = 1 ] && has_stage 3 && ! has_stage 2 && log_new | grep -q 'merge guard: .*stage 2' || { WHY="rc=$RC $(log_new | tail -1)"; return 1; }
}
case_g8b && ok "G8b modify/delete (no stage 2): rc 1, stage 3 kept" || bad "G8b $WHY"

# --- G9: path not unmerged -> plain write ------------------------------------
case_g9() {
  local out
  mkrepo g9a || { WHY="setup a"; return 1; }
  printf 'fpb_alpha_9001() { echo a; }\n' > "$R/config/fly-pool.d/1950-bh-9001-alpha.sh"
  out=$(cd "$R" && bin/fly-pool-build.sh --write 2>&1) && grep -q '^fpb_alpha_9001()' "$R/bin/fly-pool.sh" || { WHY="clean tree: $out"; return 1; }
  mkrepo g9b || { WHY="setup b"; return 1; }
  g checkout -q -b b main && echo b > "$R/notes.txt" && commit nb && g checkout -q -b a main && echo a > "$R/notes.txt" && commit na || { WHY="setup b2"; return 1; }
  g merge -q --no-edit b
  [ "$(unmerged)" = notes.txt ] || { WHY="g9b unmerged '$(unmerged)'"; return 1; }
  printf 'fpb_alpha_9001() { echo a; }\n' > "$R/config/fly-pool.d/1950-bh-9001-alpha.sh"
  out=$(cd "$R" && bin/fly-pool-build.sh --write 2>&1) && grep -q '^fpb_alpha_9001()' "$R/bin/fly-pool.sh" || { WHY="another path unmerged: $out"; return 1; }
  R="$T/g9c"; mkdir -p "$R/bin" "$R/config/fly-pool.d"
  scratch_install_closure bin/fly-pool-build.sh "$R" >/dev/null && cp -p "$FRAG"/[0-9][0-9][0-9][0-9]-*.sh "$R/config/fly-pool.d/" || { WHY="setup c"; return 1; }
  out=$(cd "$R" && bin/fly-pool-build.sh --write 2>&1) && [ -s "$R/bin/fly-pool.sh" ] || { WHY="no repo: $out"; return 1; }
  # An outer repo whose index has sub/bin/fly-pool.sh unmerged; the tree is sub/.
  R="$T/g9d"; mkdir -p "$R/sub/bin" "$R/sub/config/fly-pool.d" && git init -q -b main "$R" || { WHY="setup d"; return 1; }
  scratch_install_closure bin/fly-pool-build.sh "$R/sub" >/dev/null && cp -p "$FRAG"/[0-9][0-9][0-9][0-9]-*.sh "$R/sub/config/fly-pool.d/" \
    && (cd "$FRAG" && LC_ALL=C cat [0-9][0-9][0-9][0-9]-*.sh) > "$R/sub/bin/fly-pool.sh" && commit base || { WHY="setup d2"; return 1; }
  g checkout -q -b b && sed -i "${NHEAD}a\\: d_b" "$R/sub/bin/fly-pool.sh" && commit db && g checkout -q main \
    && sed -i "${NHEAD}a\\: d_a" "$R/sub/bin/fly-pool.sh" && commit da || { WHY="setup d3"; return 1; }
  g merge -q --no-edit b
  [ "$(unmerged)" = sub/bin/fly-pool.sh ] || { WHY="g9d unmerged '$(unmerged)'"; return 1; }
  out=$(cd "$R/sub" && bin/fly-pool-build.sh --write 2>&1) || { WHY="tree inside an outer repo: rc!=0: $out"; return 1; }
  (cd "$R/sub" && bin/fly-pool-build.sh --check) >/dev/null 2>&1 || { WHY="g9d --check after the write"; return 1; }
}
case_g9 && ok "G9 not unmerged (clean, another path, no repo, inside an outer repo): --write rc 0" || bad "G9 $WHY"

# --- M1: a guard that always returns 0 drops the hand line -------------------
m1() {
  MUT_GUARD=1 "case_$1" m >/dev/null 2>&1
  [ "$RC" = 0 ] && ! grep -qF -- "$2" "$R/bin/fly-pool.sh"
}
m1 g5 ': fpb_hand_b' && ok "M1 mutant guard (return 0): G5 resolves rc 0 and the theirs hand line is gone, so G5 is red" \
  || bad "M1 mutant guard: G5 did not lose the hand line (rc=$RC); the G5 assertions do not prove the guard"
m1 g6 ': fpb_hand_a' && ok "M1 mutant guard (return 0): G6 resolves rc 0 and the ours hand line is gone, so G6 is red" \
  || bad "M1 mutant guard: G6 did not lose the hand line (rc=$RC)"

# --- M2: no regenerate row anywhere -> G1 red --------------------------------
m2() {
  sed '/^bin\/fly-pool\.sh\t/d' "$T/h/config/regenerated-paths.conf" > "$T/norow.conf"
  # shellcheck disable=SC2030
  ( MC_REGENERATED_PATHS_CONF="$T/norow.conf"; case_g1 m2 >/dev/null 2>&1 ) && return 1
  # shellcheck disable=SC2030,SC2031
  ( MC_REGENERATED_PATHS_CONF="$T/no-such.conf"
    MC_REGENERATED_PATHS_DEFAULT=$(printf '%s\n' "$MC_REGENERATED_PATHS_DEFAULT" | grep -v '^bin/fly-pool\.sh	')
    case_g1 m2d >/dev/null 2>&1 ) && return 1
  return 0
}
m2 && ok "M2 no bin/fly-pool.sh row in the conf, or in the default: G1 is red" || bad "M2 G1 stayed green with no row"

# --- archie-fm: afm_rr_resolve_path ------------------------------------------
# afm <name> <setup...> — run afm_rr_resolve_path on bin/fly-pool.sh after
# `git merge origin-main` into the PR branch; sets RC, AFM_RR_NOTE/_Q/_SHAPE.
afm() {
  AFM_RR_REGEN_Q=""
  g merge -q --no-edit origin-main
  [ "$(unmerged)" = bin/fly-pool.sh ] || { WHY="unmerged: '$(unmerged)'"; RC=x; return 1; }
  afm_rr_resolve_path "$R" bin/fly-pool.sh "" >/dev/null 2>/dev/null; RC=$?
}
a1_kept() {
  [ "$RC" = 1 ] || { WHY="rc=$RC, want 1 (shape '$AFM_RR_SHAPE')"; return 1; }
  [ -z "$AFM_RR_REGEN_Q" ] || { WHY="AFM_RR_REGEN_Q='$AFM_RR_REGEN_Q'"; return 1; }
  case "$AFM_RR_NOTE" in *"merge guard"*"$2"*) ;; *) WHY="AFM_RR_NOTE='$AFM_RR_NOTE'"; return 1 ;; esac
  grep -q '^<<<<<<< ' "$R/bin/fly-pool.sh" || { WHY="no markers"; return 1; }
  grep -qF -- "$1" "$R/bin/fly-pool.sh" || { WHY="the PR's line '$1' is gone from the worktree file"; return 1; }
  # Capture the blob first: grep -q under pipefail would read git's SIGPIPE as a miss.
  local s2; s2=$(git -C "$R" show :2:bin/fly-pool.sh 2>/dev/null)
  grep -qF -- "$1" <<<"$s2" || { WHY="stage 2 lost '$1'"; return 1; }
}
case_a1() {
  mkrepo "a1$1" || { WHY="setup"; return 1; }
  g checkout -q -b origin-main main && frag_add 1950-bh-9002-beta.sh fpb_beta_9002 || { WHY="setup main"; return 1; }
  g checkout -q -b pr main && hand_add '  : fpb_hand_a' || { WHY="setup pr"; return 1; }
  afm || return 1
  a1_kept ': fpb_hand_a' 'hand-edited'
}
case_a1 "" && ok "A1 archie-fm, PR hand-edited the render: rc 1, nothing queued, the PR's hand line kept (worktree and stage 2)" || bad "A1 $WHY"

case_a1b() {
  mkrepo a1b || { WHY="setup"; return 1; }
  g checkout -q -b origin-main main && frag_add 1950-bh-9002-beta.sh fpb_beta_9002 || { WHY="setup main"; return 1; }
  g checkout -q -b pr pre && hand_add '  : fpb_hand_a' || { WHY="setup pr"; return 1; }
  afm || return 1
  a1_kept ': fpb_hand_a' 'predates the split'
}
case_a1b && ok "A1b archie-fm, PR side predates the split: rc 1, hand line kept" || bad "A1b $WHY"

case_a2() {
  mkrepo "a2$1" || { WHY="setup"; return 1; }
  g checkout -q -b origin-main main && frag_add 1950-bh-9002-beta.sh fpb_beta_9002 || { WHY="setup main"; return 1; }
  g checkout -q -b pr main && frag_add 1950-bh-9001-alpha.sh fpb_alpha_9001 || { WHY="setup pr"; return 1; }
  afm || return 1
}
( AFM_RR_LIB="$T/no-such-lib"; case_a2 c >/dev/null 2>&1
  [ "$RC" = 1 ] && [ -z "$AFM_RR_REGEN_Q" ] && grep -q '^<<<<<<< ' "$R/bin/fly-pool.sh" ) \
  && ok "A1c archie-fm, the guard lib cannot be sourced: rc 1, nothing taken" || bad "A1c a guard lib that cannot load did not refuse"

case_a2 "" || bad "A2 setup $WHY"
if [ "$RC" = 0 ] && [ "$AFM_RR_SHAPE" = regenerate ] && [ "$AFM_RR_REGEN_Q" = $'bin/fly-pool.sh\n' ]; then
  CMD=$(mc_regen_cmd_for_path bin/fly-pool.sh)
  if commit merge && (cd "$R" && eval "$CMD") >/dev/null 2>&1 && WHY="" && both_rendered; then
    ok "A2 archie-fm, two fragment siblings: rc 0 regenerate, then '$CMD' renders the PR's alpha and main's beta"
  else bad "A2 after the queued command: $WHY"; fi
else bad "A2 rc=$RC shape='$AFM_RR_SHAPE' q='$AFM_RR_REGEN_Q' note='$AFM_RR_NOTE'"; fi

# --- M3: archie-fm with no pre-check drops the PR's hand line ----------------
( afm_rr_regen_guard() { return 0; }
  case_a1 m3 >/dev/null 2>&1
  [ "$RC" = 0 ] && ! grep -qF ': fpb_hand_a' "$R/bin/fly-pool.sh" ) \
  && ok "M3 afm_rr_regen_guard() { return 0; }: A1's resolve takes main's side and the hand line is gone, so A1 is red" \
  || bad "M3 a no-op pre-check did not lose the PR's hand line; A1 does not prove the pre-check"

echo "fly-pool-merge: $PASS passed, $FAIL failed"
[ "$FAIL" = 0 ]
