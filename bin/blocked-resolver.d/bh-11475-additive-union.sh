# shellcheck shell=bash
# bin/blocked-resolver.d/bh-11475-additive-union.sh — BH-11475 (C1 of
# BH-11156, item 5 of BH-10004): a fix round keeps both sides of an add-only
# conflict on a shared list or docs page, with no agent call when the conflict
# was the round's only work.
#
# WHY. Parallel PRs append lines to the same shared pages and lists
# (docs/API.md, docs/DATABASE.md, a change-log folder). The merge of main into
# a parked PR then conflicts where both sides only ADD lines. Before this file
# every such conflict went to a metered agent call, and a capped or failed
# round went to REBUILD FRESH. Keeping both sides is a mechanical answer:
# `git merge-file --union`.
#
# THE RULE. brau_union resolves the in-progress merge only when ALL of:
#   - the knob BR_ADDITIVE_UNION is 1 (0 or any other value: off);
#   - the conflicted set it is handed is the tree's own unmerged set, and a
#     merge is in progress (MERGE_HEAD);
#   - every conflicted path matches an entry of the additive list (ao_entry,
#     bin/lib/additive-overlap.sh, knob PLAN_OVERLAP_ADDITIVE_FILES); a `.prisma`
#     entry is excluded: a schema conflict goes to the agent;
#   - every path has the 3 stages (base, ours, theirs): add/add and
#     delete/modify are refused; no stage is binary (holds a NUL byte);
#   - each side, against the base, only adds lines (no changed or deleted line);
#   - the union output loses no line of either side and invents none (the
#     per-line count check, see _brau_one).
# It is all-or-nothing: one path that fails a check writes nothing, and git's
# markers stay for the agent. On a commit that fails (a hook), the unmerged
# state and the markers are restored (update-index --unresolve, checkout -m).
#
# Functions:
#   brau_on                         rc 0 when the knob is 1
#   brau_union <p> <rkey> <reason> <wt> <conflicts>
#                                   rc 0 and the merge commit's sha on stdout
#                                   when it resolved and committed the merge;
#                                   rc 1 and nothing on stdout otherwise
#   brau_skip_agent <p> <rkey> <reason> <wt> <brau_head> <brief>
#                                   rc 0 (skip the agent call) only when
#                                   <brau_head> is HEAD of <wt> and <brief> is
#                                   empty after white space is removed
#   _brau_one, _brau_added          helpers
#
# Call sites in br_fix_round (config/blocked-resolver.d/5200-br-preflight-after-push.txt,
# rendered to bin/blocked-resolver.sh), each on an existing line, each
# `command -v` guarded, so BR_OPT_OFF=bh-11475-additive-union runs as before:
#   the conflict branch's `cok=...` line: brau_union, then conflicts="";
#   the empty-brief terminal: spared when brau_head is set;
#   the agent call: brau_skip_agent is the first arm, before brvb_agent_done.
# The round still runs its verify, unresolved-path check, author check and push.
#
# Knob: BR_ADDITIVE_UNION (catalog/lanes.d/blocked-resolver.knobs.d/BR_ADDITIVE_UNION.json).
# Tests: tests/additive-union.bh-11475-test.sh.

# brau_on — rc 0 when BR_ADDITIVE_UNION is 1.
brau_on() {
  # BR_ADDITIVE_UNION: lane.blocked-resolver.BR_ADDITIVE_UNION (fallback 1)
  [ "${BR_ADDITIVE_UNION:-1}" = 1 ]
}

# _brau_added <base file> <side file> — rc 0 when <side> only adds lines to <base>.
_brau_added() {
  local d
  d=$(diff -- "$1" "$2" 2>/dev/null)
  [ "$?" -le 1 ] || return 1
  # A diff command line that changes (c) or deletes (d) is not add-only.
  ! grep -qE '^[0-9]+(,[0-9]+)?[cd][0-9]+(,[0-9]+)?$' <<<"$d"
}

# _brau_one <wt> <path> <outdir> — writes the union of <path> to <outdir>/<n>; rc 1 with a reason on stdout.
_brau_one() {
  local wt="$1" f="$2" od="$3" e stages x
  local -a sb=()
  e=$(ao_entry "$f") || { printf 'not on the additive list'; return 1; }
  case "$e" in *.prisma) printf 'a schema file (%s)' "$e"; return 1 ;; esac
  stages=$(git -C "$wt" ls-files -u -- "$f" 2>/dev/null)
  for x in 1 2 3; do sb[x]=$(awk -v n="$x" '$3 == n {print $2}' <<<"$stages"); done
  [ -n "${sb[1]}" ] && [ -n "${sb[2]}" ] && [ -n "${sb[3]}" ] && [ "$(grep -c . <<<"$stages")" = 3 ] \
    || { printf 'not a 3-stage conflict (add/add or delete/modify)'; return 1; }
  for x in 1 2 3; do
    git -C "$wt" cat-file blob "${sb[x]}" > "$od/$x" 2>/dev/null || { printf 'stage %s would not read' "$x"; return 1; }
    [ "$(tr -d '\000' < "$od/$x" | wc -c)" = "$(wc -c < "$od/$x")" ] || { printf 'binary'; return 1; }
  done
  _brau_added "$od/1" "$od/2" || { printf 'this branch changed or deleted a line'; return 1; }
  _brau_added "$od/1" "$od/3" || { printf 'the merged-in side changed or deleted a line'; return 1; }
  git merge-file -p --union "$od/2" "$od/1" "$od/3" > "$od/out" 2>/dev/null
  [ -s "$od/out" ] || { printf 'merge-file wrote nothing'; return 1; }
  # The per-line count check: no line of either side lost, no line invented.
  # Each line appears at least as often as on the side with more copies, and at
  # most base + both sides' adds (an identical add on both sides may merge into
  # one copy, as git's own merge does).
  awk 'FNR == 1 {k++} {c[k, $0]++; l[$0] = 1}
       END { for (x in l) { b = c[1, x]; o = c[2, x]; t = c[3, x]; u = c[4, x]
               if (u < (o > t ? o : t) || u > o + t - b) exit 1 } }' \
    "$od/1" "$od/2" "$od/3" "$od/out" || { printf 'the union lost or added a line'; return 1; }
  return 0
}

# brau_union <p> <rkey> <reason> <wt> <conflicts>
brau_union() {
  local p="${1:-}" rkey="${2:-}" reason="${3:-}" wt="${4:-}" conflicts="${5:-}" f why tmp i=0 tree sha
  local -a paths=()
  brau_on || return 1
  [ -n "$wt" ] && [ -n "$conflicts" ] || return 1
  git -C "$wt" rev-parse -q --verify MERGE_HEAD >/dev/null 2>&1 || return 1
  tree=$(git -C "$wt" diff --name-only --diff-filter=U 2>/dev/null | LC_ALL=C sort -u)
  [ "$tree" = "$(printf '%s\n' "$conflicts" | sed '/^$/d' | LC_ALL=C sort -u)" ] || {
    say "$p/$rkey [$reason]: additive union: the conflicted set handed in is not the tree's own — the agent resolves it (BH-11475)"; return 1; }
  if ! command -v ao_entry >/dev/null 2>&1; then
    # shellcheck source=bin/lib/additive-overlap.sh
    . "${H:-${HARNESS:-}}/bin/lib/additive-overlap.sh" 2>/dev/null || . "${BASH_SOURCE[0]%/*}/../lib/additive-overlap.sh" 2>/dev/null || return 1
  fi
  AO_PROJECT="$p"; AO_REPO_DIR="$wt"
  tmp=$(mktemp -d "${TMPDIR:-/tmp}/brau.XXXXXX") || return 1
  while IFS= read -r f; do
    [ -n "$f" ] || continue
    i=$((i + 1)); mkdir -p "$tmp/$i"
    if ! why=$(_brau_one "$wt" "$f" "$tmp/$i"); then
      say "$p/$rkey [$reason]: additive union refused on $f ($why) — the markers stay for the fix round (BH-11475)"
      rm -rf "$tmp"; return 1
    fi
    paths+=("$f")
  done <<<"$tree"
  # All checks passed: write every path, then one merge commit.
  i=0
  for f in "${paths[@]}"; do i=$((i + 1)); cat "$tmp/$i/out" > "$wt/$f"; done
  rm -rf "$tmp"
  if ! git -C "$wt" add -- "${paths[@]}" >/dev/null 2>&1 || ! git -C "$wt" commit -q --no-edit >/dev/null 2>&1; then
    git -C "$wt" update-index --unresolve -- "${paths[@]}" >/dev/null 2>&1
    git -C "$wt" checkout -m -- "${paths[@]}" >/dev/null 2>&1
    say "$p/$rkey [$reason]: additive union: the merge commit failed — markers restored, the fix round resolves it (BH-11475)"
    return 1
  fi
  sha=$(git -C "$wt" rev-parse HEAD 2>/dev/null) || return 1
  say "$p/$rkey [$reason]: kept both sides of $(printf '%s ' "${paths[@]}")with git merge-file --union — ${sha:0:8} (BH-11475)"
  printf '%s\n' "$sha"
}

# brau_skip_agent <p> <rkey> <reason> <wt> <brau_head> <brief>
brau_skip_agent() {
  local p="${1:-}" rkey="${2:-}" reason="${3:-}" wt="${4:-}" bh="${5:-}" brief="${6:-}"
  [ -n "$bh" ] && [ -n "$wt" ] || return 1
  [ "$(git -C "$wt" rev-parse HEAD 2>/dev/null)" = "$bh" ] || return 1
  [ -z "$(tr -d '[:space:]' <<<"$brief")" ] || return 1
  say "$p/$rkey [$reason]: the additive union ${bh:0:8} was the round's only work (empty brief) — no agent call, the round verifies and pushes it (BH-11475)"
  return 0
}
