#!/bin/bash
# bin/prequeue-combined.sh — ONE COMBINED TYPE CHECK OVER A SET OF PRs BEFORE
# THE MERGE QUEUE, AND A BISECT TO THE PR THAT BREAKS IT (BH-10235).
#
#   bin/prequeue-combined.sh --run --repo <git dir> --main <sha> \
#     --prefix <file> --candidates <file> --cmd <string> --out <dir> \
#     [--setup <string>] [--setup-paths "<pathspec ...>"] [--runner local|remote] [--max-probes N] [--err-lines N]
#
# WHY. Two PRs can each be green on main and red together: #1712 added a test
# that imports a module #1706 moved. The queue's full run was the first place
# that combination was ever checked, so the whole batch failed. This engine
# checks the combination before the queue sees it.
#
# INPUT. --prefix and --candidates hold one `<num> <head40>` line each, in
# queue order. The prefix is the project's QUEUED PRs: it is merged first and
# is never held. The candidates are the READY PRs the conductor is about to
# enqueue. The check (--cmd) runs as `bash -c "<cmd>"` in a throwaway tree:
# `git clone --shared --no-checkout <repo>`, then main plus the members merged
# with `git merge --no-ff`. --setup runs before a check only when the hash of
# the tree's lockfile set (`git ls-files -s '*lock*'`) differs from the last
# setup in this run. --runner remote sends each check through
# bin/remote-gate.sh <tree> -- bash -c "<setup && cmd>" (rc 125 = the run could
# not happen). PQC_REMOTE_GATE overrides that path (a test seam).
#
# THE VERDICT IS THE EXIT CODE, NEVER THE TEXT. A check that prints "error"
# and exits 0 is green. rc 126/127 (the command is not there) is could-not-run.
#
# ALGORITHM. P(k) = main + base + candidates 1..k, where base = the prefix
# plus the candidates already proven.
#   0. Merge every member once in order. A candidate that conflicts is
#      `hold-conflict`, with the conflicted paths as its reason and the first
#      member it conflicts with as its collider; it leaves the set. A prefix
#      member that conflicts leaves the set too (it is never held).
#   1. P(n) green: every candidate `enter`.
#   2. P(n) red: probe P(0) once. Red: `base-red`, every candidate `enter`
#      (fail open: the queue's own run owns a red main or a red queued PR).
#      Green: binary search the smallest k with P(k) red.
#   3. Collider: binary search the smallest i with main + base[1..i] +
#      candidates 1..k-1 [1..i] + c_k red. i = 0: `hold-alone` (c_k is red
#      merged onto main alone), collider `-`. Else `hold`, collider = that
#      member (a candidate before k, or a QUEUED prefix PR).
#   4. Candidates 1..k-1 are proven (P(k-1) is green): they `enter` and join
#      the base. Steps 1-3 repeat on the candidates after k.
#   Every check counts against --max-probes. Past it, every candidate not yet
#   decided is `unchecked` (it enters; the queue's run is its proof) and the
#   result is `incomplete`.
#
# OUTPUT, all in --out:
#   verdict.tsv  `<num>\t<head>\t<enter|hold|hold-alone|hold-conflict|unchecked>\t<collider|->`
#   <num>.errors the error lines of the red check that decided a hold: the
#                first --err-lines lines matching `error TS[0-9]+|: error `,
#                else the last --err-lines lines. A hold-conflict names paths.
#   summary      ONE line: result=<green|held:<n>|base-red|could-not-run|incomplete>
#                runs=<n> secs=<n> main=<sha12> set=#a,#b prefix=#q[,..] [why=<w>]
#   done         written LAST: the reader's commit marker.
# Exit 0 whenever a summary was written; 2 on bad usage (nothing written).
# The temp tree is removed on every exit path (trap). No network except the
# remote runner. No LLM call.
#
# KNOBS. --max-probes and --err-lines come from the conductor's settings rows
# lane.merge-conductor[.<project>].mc_combined_typecheck_max_probes and
# ..._err_lines (bin/merge-conductor.d/bh-10235-combined-typecheck.sh). The
# fallbacks below are used only when the flag is absent.
set -uo pipefail
ME=$(cd "$(dirname "$0")" && pwd)

usage() { echo "usage: $0 --run --repo <git dir> --main <sha> --prefix <file> --candidates <file> --cmd <string> --out <dir> [--setup <string>] [--setup-paths "<pathspec ...>"] [--runner local|remote] [--max-probes N] [--err-lines N]" >&2; exit 2; }

RUN=0 REPO="" MAIN="" PREFIX_F="" CAND_F="" CMD="" SETUP="" SETUP_PATHS="*lock*" RUNNER=local OUT=""
MAX_PROBES=12   # fallback; row lane.merge-conductor.mc_combined_typecheck_max_probes
ERR_LINES=20    # fallback; row lane.merge-conductor.mc_combined_typecheck_err_lines
while [ $# -gt 0 ]; do
  case "$1" in
    --run) RUN=1; shift ;;
    --repo|--main|--prefix|--candidates|--cmd|--setup|--setup-paths|--runner|--out|--max-probes|--err-lines)
      [ $# -ge 2 ] || usage
      case "$1" in
        --repo) REPO="$2" ;; --main) MAIN="$2" ;; --prefix) PREFIX_F="$2" ;;
        --candidates) CAND_F="$2" ;; --cmd) CMD="$2" ;; --setup) SETUP="$2" ;;
        --runner) RUNNER="$2" ;; --out) OUT="$2" ;; --max-probes) MAX_PROBES="$2" ;;
        --err-lines) ERR_LINES="$2" ;; --setup-paths) SETUP_PATHS="$2" ;;
      esac
      shift 2 ;;
    *) usage ;;
  esac
done
[ -n "$SETUP_PATHS" ] || SETUP_PATHS="*lock*"
[ "$RUN" = 1 ] && [ -n "$REPO" ] && [ -n "$MAIN" ] && [ -n "$CMD" ] && [ -n "$OUT" ] || usage
[ -r "$PREFIX_F" ] && [ -r "$CAND_F" ] || usage
git -C "$REPO" rev-parse --git-dir >/dev/null 2>&1 || usage
case "$RUNNER" in local|remote) ;; *) usage ;; esac
case "$MAX_PROBES" in ''|*[!0-9]*|0) usage ;; esac
case "$ERR_LINES" in ''|*[!0-9]*|0) usage ;; esac
case "$MAIN" in *[!0-9a-f]*) usage ;; esac

T0=$SECONDS
RUNS=0
mkdir -p "$OUT" || exit 2
TMP=$(mktemp -d "${TMPDIR:-/tmp}/pqc.XXXXXX") || exit 2
CHILD=""
trap 'rm -rf "$TMP"' EXIT
trap '[ -n "$CHILD" ] && kill "$CHILD" 2>/dev/null; exit 143' TERM INT
TREE="$TMP/tree"

# Members: P_* = the prefix, C_* = the candidates, in file order.
P_N=() P_H=() C_N=() C_H=()
while read -r n h _; do case "$n" in ''|\#*) continue ;; esac; P_N+=("$n"); P_H+=("$h"); done < "$PREFIX_F"
while read -r n h _; do case "$n" in ''|\#*) continue ;; esac; C_N+=("$n"); C_H+=("$h"); done < "$CAND_F"
declare -A HEAD_OF=() VERD=() COLL=()
for i in "${!P_N[@]}"; do HEAD_OF[${P_N[$i]}]=${P_H[$i]}; done
for i in "${!C_N[@]}"; do HEAD_OF[${C_N[$i]}]=${C_H[$i]}; done

hashes() { local IFS=,; local a=() n; for n in "$@"; do a+=("#$n"); done; printf '%s' "${a[*]}"; }
SET=$(hashes "${C_N[@]}")
PRE=$(hashes "${P_N[@]}")

# finish <result> [why] — write verdict.tsv, summary, then done; exit 0.
finish() {
  local res="$1" why="${2:-}" n
  : > "$OUT/verdict.tsv"
  for n in "${C_N[@]}"; do
    printf '%s\t%s\t%s\t%s\n' "$n" "${HEAD_OF[$n]}" "${VERD[$n]:-unchecked}" "${COLL[$n]:--}" >> "$OUT/verdict.tsv"
  done
  printf 'result=%s runs=%s secs=%s main=%s set=%s prefix=%s%s\n' "$res" "$RUNS" "$((SECONDS - T0))" \
    "${MAIN:0:12}" "${SET:--}" "${PRE:--}" "${why:+ why=$why}" > "$OUT/summary"
  : > "$OUT/done"
  exit 0
}
# fail_open <why> — could-not-run: every candidate enters as it would today.
fail_open() {
  local n
  for n in "${C_N[@]}"; do VERD[$n]=enter; COLL[$n]=-; done
  finish could-not-run "$1"
}

[ "${#C_N[@]}" -gt 0 ] || finish green
GIT=(git -C "$TREE" -c user.name=prequeue-combined -c user.email=prequeue-combined@localhost -c commit.gpgsign=false)
git clone -q --shared --no-checkout "$REPO" "$TREE" >/dev/null 2>&1 || fail_open clone
git -C "$TREE" cat-file -e "$MAIN^{commit}" 2>/dev/null || fail_open missing-main
for n in "${!HEAD_OF[@]}"; do
  git -C "$TREE" cat-file -e "${HEAD_OF[$n]}^{commit}" 2>/dev/null || fail_open "missing-head-$n"
done

# tree_reset — the tree at main. Ignored files (an installed node_modules)
# stay, so a setup is not paid again for an unchanged lockfile set.
tree_reset() {
  "${GIT[@]}" checkout -q --detach -f "$MAIN" >/dev/null 2>&1 && "${GIT[@]}" reset -q --hard >/dev/null 2>&1 \
    && "${GIT[@]}" clean -fdq >/dev/null 2>&1
}
# tree_merge <num> — merge one member; rc 1 on a conflict (paths in $CONFLICT).
CONFLICT=""
tree_merge() {
  CONFLICT=""
  "${GIT[@]}" merge --no-edit --no-ff -q "${HEAD_OF[$1]}" >/dev/null 2>&1 && return 0
  CONFLICT=$("${GIT[@]}" diff --name-only --diff-filter=U 2>/dev/null | tr '\n' ' ' | sed 's/ $//')
  "${GIT[@]}" merge --abort >/dev/null 2>&1 || "${GIT[@]}" reset -q --hard >/dev/null 2>&1
  # No conflicted path (unrelated histories, a missing object): CONFLICT stays
  # empty, and the conflict pass fails open — a could-not-run, never a hold.
  return 1
}
# tree_build <num...> — main + the members in order; rc 1 when any conflicts.
tree_build() {
  local n
  tree_reset || return 1
  for n in "$@"; do tree_merge "$n" || return 1; done
  return 0
}

# ---- 0. the conflict pass --------------------------------------------------
tree_reset || fail_open checkout
BASE=()
for n in "${P_N[@]}"; do tree_merge "$n" && BASE+=("$n"); done
CANDS=()
for n in "${C_N[@]}"; do
  if tree_merge "$n"; then CANDS+=("$n"); continue; fi
  [ -n "$CONFLICT" ] || fail_open merge-error
  paths="$CONFLICT"
  # The collider: the first member after which <n> conflicts.
  col=-; acc=()
  for m in - "${BASE[@]}" "${CANDS[@]}"; do
    [ "$m" = - ] || acc+=("$m")
    tree_build "${acc[@]}" || break
    if ! tree_merge "$n"; then [ "$m" = - ] || col="$m"; break; fi
  done
  VERD[$n]=hold-conflict; COLL[$n]=$col
  printf 'merge conflict in: %s\n' "$paths" > "$OUT/$n.errors"
  # Back to the tree the loop above was building on.
  tree_build "${BASE[@]}" "${CANDS[@]}" || fail_open rebuild
done

# ---- the check -------------------------------------------------------------
LOCKH=""
CAPPED=0
declare -A PROBE_RC=()
# probe <num...> — rc 0 green, 1 red; 3 = the probe cap is spent. The output
# of a red probe is kept in $TMP/out.<signature>. A probe already run is not
# run again.
probe() {
  local sig h rc out
  sig=$(printf '%s_' main "$@"); sig=${sig%_}
  if [ -n "${PROBE_RC[$sig]:-}" ]; then return "${PROBE_RC[$sig]}"; fi
  [ "$RUNS" -lt "$MAX_PROBES" ] || { CAPPED=1; return 3; }
  tree_build "$@" || fail_open "rebuild-$sig"
  out="$TMP/out.$sig"
  RUNS=$((RUNS + 1))
  if [ "$RUNNER" = remote ]; then
    "${PQC_REMOTE_GATE:-$ME/remote-gate.sh}" "$TREE" -- bash -c "${SETUP:+$SETUP && }$CMD" > "$out" 2>&1 &
    CHILD=$!; wait "$CHILD"; rc=$?; CHILD=""
    [ "$rc" = 125 ] && fail_open remote
  else
    if [ -n "$SETUP" ]; then
      # The setup inputs: the tracked files under --setup-paths (default the
      # lockfiles). A probe whose inputs differ from the last setup pays the
      # setup again (a generated client must match the schema of THIS tree).
      h=$(set -f; git -C "$TREE" ls-files -s -- $SETUP_PATHS 2>/dev/null | sha256sum | cut -c1-16)
      if [ "$h" != "$LOCKH" ]; then
        ( cd "$TREE" && bash -c "$SETUP" ) > "$TMP/setup.out" 2>&1 &
        CHILD=$!; wait "$CHILD"; rc=$?; CHILD=""
        [ "$rc" = 0 ] || fail_open "setup-rc-$rc"
        LOCKH="$h"
      fi
    fi
    ( cd "$TREE" && bash -c "$CMD" ) > "$out" 2>&1 &
    CHILD=$!; wait "$CHILD"; rc=$?; CHILD=""
  fi
  case "$rc" in 126|127) fail_open "check-rc-$rc" ;; esac
  [ "$rc" = 0 ] && rc=0 || rc=1
  PROBE_RC[$sig]=$rc
  return "$rc"
}
# errors_from <num> <member...> — the error lines of the red probe of those members.
errors_from() {
  local n="$1" sig f; shift
  sig=$(printf '%s_' main "$@"); sig=${sig%_}; f="$TMP/out.$sig"
  [ -r "$f" ] || return 0
  if grep -Eq 'error TS[0-9]+|: error ' "$f"; then
    grep -E 'error TS[0-9]+|: error ' "$f" | head -n "$ERR_LINES" > "$OUT/$n.errors"
  else
    tail -n "$ERR_LINES" "$f" > "$OUT/$n.errors"
  fi
}
# stop_capped — the cap is spent: every undecided candidate is unchecked.
stop_capped() { finish incomplete; }

# ---- 1-4. rounds -------------------------------------------------------------
ROUND=1
while [ "${#CANDS[@]}" -gt 0 ]; do
  nc=${#CANDS[@]}
  probe "${BASE[@]}" "${CANDS[@]}"; rc=$?
  [ "$rc" = 3 ] && stop_capped
  if [ "$rc" = 0 ]; then
    for n in "${CANDS[@]}"; do VERD[$n]=enter; done
    break
  fi
  if [ "$ROUND" = 1 ]; then
    probe "${BASE[@]}"; rc=$?
    [ "$rc" = 3 ] && stop_capped
    if [ "$rc" = 1 ]; then
      for n in "${CANDS[@]}"; do VERD[$n]=enter; COLL[$n]=-; done
      finish base-red
    fi
  fi
  # Smallest k with P(k) red: P(lo) green, P(hi) red.
  lo=0; hi=$nc
  while [ $((hi - lo)) -gt 1 ]; do
    mid=$(((lo + hi) / 2))
    probe "${BASE[@]}" "${CANDS[@]:0:mid}"; rc=$?
    if [ "$rc" = 3 ]; then
      for n in "${CANDS[@]:0:lo}"; do VERD[$n]=enter; done
      stop_capped
    fi
    if [ "$rc" = 1 ]; then hi=$mid; else lo=$mid; fi
  done
  k=$hi; ck=${CANDS[$((k - 1))]}
  # Candidates before k are proven: they join the base.
  for n in "${CANDS[@]:0:k-1}"; do VERD[$n]=enter; done
  L=("${BASE[@]}" "${CANDS[@]:0:k-1}")
  # Smallest i with main + L[1..i] + ck red: i = len(L) is red (P(k)).
  clo=-1; chi=${#L[@]}
  while [ $((chi - clo)) -gt 1 ]; do
    mid=$(((clo + chi) / 2))
    probe "${L[@]:0:mid}" "$ck"; rc=$?
    if [ "$rc" = 3 ]; then
      VERD[$ck]=hold; COLL[$ck]=-; errors_from "$ck" "${L[@]}" "$ck"
      stop_capped
    fi
    if [ "$rc" = 1 ]; then chi=$mid; else clo=$mid; fi
  done
  if [ "$chi" = 0 ]; then VERD[$ck]=hold-alone; COLL[$ck]=-
  else VERD[$ck]=hold; COLL[$ck]=${L[$((chi - 1))]}; fi
  errors_from "$ck" "${L[@]:0:chi}" "$ck"
  BASE=("${L[@]}")
  CANDS=("${CANDS[@]:k}")
  ROUND=$((ROUND + 1))
done

held=0
for n in "${C_N[@]}"; do case "${VERD[$n]:-}" in hold*) held=$((held + 1)) ;; esac; done
[ "$held" -gt 0 ] && finish "held:$held"
finish green
