#!/bin/bash
# gh-identity: raw-by-design — sourced by bin/lib/rb/gates.d/spec-adopt.sh inside bin/run-build.sh, whose gates stage has already armed the repo identity; its one raw read (the PR count for the branch, any state) belongs to that build.
# bin/lib/spec-adopt.sh — A SPEC-ONLY TICKET BRANCH IS ADOPTED, NOT BUILT BESIDE
# (#9406 item 6).
# Sourced, never executed: no `set -e`, no `exit`, nothing runs at source time.
#
# A build that pushed its spec commit (bin/lib/rb/spec.sh) and then died leaves
# origin/ticket/<key>[-rN] holding only `spec(<KEY>): ...` commits. The wip
# adopt (bin/lane-checkpoint.sh --resume-branch) does not take it (no wip
# commit), so the next build cut ticket/<key>-r(N+1) beside it and planned again
# from scratch. sa_find says whether the newest attempt is such a branch; the
# gates.d fragment then keeps its name and seeds plan.md from its tip.
#
# sa_find <worktree> <branch-stem> <key> <base>
#   rc 0  `<branch>\t<tip-sha>\t<spec-dir>\t<fork-iso>` — adopt it
#   rc 1  `none <why>`    — not a spec-only branch, or not ours to touch
#   rc 2  `unknown <why>` — a read failed; the caller does not adopt
# Only the NEWEST attempt is judged: a newer attempt with code supersedes an
# older plan. A branch with a PR in ANY state is never adopted (a closed PR is
# a person's decision, the bin/lib/stale-build-pr.sh rule).

# The SPEC_ID transform. Twin of bin/lib/rb/spec.sh (`SPEC_ID=$(printf ... |
# tr -c ...)`): change one, change both.
sa_spec_id() { printf '%s' "$1" | tr -c 'A-Za-z0-9._-' '-' | sed 's/^[.-]*//' | cut -c1-64; }

# Twin of PLAN_IS_BLOCKED's ERE in bin/run-build.sh (`# >>> plan blocked marker`).
SA_BLOCKED_ERE='^[[:space:]]*([#*]+[[:space:]]*)*(PLAN[_ -])?BLOCKED([^_[:alnum:]]|$)'

sa_find() {
  local wt="$1" stem="$2" key="$3" base="${4:-main}" heads b baseref="" r mb sha id dir
  local line merges=0 wips=0 other="" p badp="" plan n fork slug parts=()
  if ! [[ "$key" =~ ^[A-Za-z][A-Za-z0-9]*-[0-9]+$ ]]; then
    if [[ "$key" =~ ^[A-Za-z][A-Za-z0-9]*-[0-9]+\.[0-9]+$ ]]; then echo "none child key"; else echo "none not a ticket key"; fi
    return 1
  fi
  [ -n "$wt" ] && [ -n "$stem" ] && git -C "$wt" rev-parse --is-inside-work-tree >/dev/null 2>&1 \
    || { echo "unknown no worktree"; return 2; }

  # Newest attempt first: the sed of do_resume_branch (bin/lane-checkpoint.sh).
  heads=$(git -C "$wt" ls-remote --heads origin "$stem" "$stem-r*" 2>/dev/null) || { echo "unknown ls-remote"; return 2; }
  b=$(awk -v s="$stem" '{sub(/^refs\/heads\//,"",$2); n=$2
         if (n==s || (index(n, s "-r")==1 && substr(n, length(s)+3) ~ /^[0-9]+$/)) print n}' <<<"$heads" \
      | sed -E 's/^(.*)-r([0-9]+)$/\2 \1-r\2/; t; s/^(.*)$/1 \1/' \
      | sort -rn -k1,1 | awk 'NR==1{print $2}')
  [ -n "$b" ] || { echo "none no branch"; return 1; }

  git -C "$wt" fetch origin "+refs/heads/$b:refs/remotes/origin/$b" --quiet 2>/dev/null || { echo "unknown fetch $b"; return 2; }
  for r in "refs/remotes/origin/$base" "refs/heads/$base"; do
    git -C "$wt" rev-parse -q --verify "$r" >/dev/null 2>&1 && { baseref="$r"; break; }
  done
  if [ -z "$baseref" ]; then
    git -C "$wt" fetch origin "+refs/heads/$base:refs/remotes/origin/$base" --quiet 2>/dev/null \
      && baseref="refs/remotes/origin/$base"
  fi
  [ -n "$baseref" ] || { echo "unknown no base $base"; return 2; }
  sha=$(git -C "$wt" rev-parse -q --verify "refs/remotes/origin/$b" 2>/dev/null) || { echo "unknown no ref $b"; return 2; }
  mb=$(git -C "$wt" merge-base "$baseref" "$sha" 2>/dev/null)
  [ -n "$mb" ] || { echo "unknown no merge-base"; return 2; }

  # Every commit past the fork: one parent, subject `spec(<KEY>): `.
  n=0
  while IFS= read -r line; do
    [ -n "$line" ] || continue
    n=$((n+1))
    # line = "<sha> <parent...>\t<subject>"
    read -r -a parts <<<"${line%%$'\t'*}"
    [ "${#parts[@]}" -gt 2 ] && merges=$((merges+1))
    case "${line#*$'\t'}" in
      "spec($key): "*) ;;
      wip:*) wips=$((wips+1)) ;;
      *) [ -n "$other" ] || other=${parts[0]:0:8} ;;
    esac
  done < <(git -C "$wt" log --format='%H %P%x09%s' "$mb..$sha" 2>/dev/null)
  [ "$n" -gt 0 ] || { echo "none no commits past the fork ($b)"; return 1; }
  [ "$merges" = 0 ] || { echo "none merge commit ($b)"; return 1; }
  [ "$wips" = 0 ] || { echo "none wip commits ($b)"; return 1; }
  [ -z "$other" ] || { echo "none non-spec commit $other ($b)"; return 1; }

  id=$(sa_spec_id "$key"); dir=".harness/specs/$id"
  while IFS= read -r p; do
    [ -n "$p" ] || continue
    case "$p" in "$dir/"*) ;; *) badp=$p; break ;; esac
  done < <(git -C "$wt" diff --name-only "$mb" "$sha" 2>/dev/null)
  [ -z "$badp" ] || { echo "none non-spec path $badp ($b)"; return 1; }

  plan=$(git -C "$wt" show "$sha:$dir/plan.md" 2>/dev/null)
  [ -n "$plan" ] || { echo "none no plan ($b)"; return 1; }
  if head -1 <<<"$plan" | grep -Eq "$SA_BLOCKED_ERE"; then echo "none blocked plan ($b)"; return 1; fi

  command -v gh >/dev/null 2>&1 || { echo "unknown pr-read (no gh)"; return 2; }
  # REST only (tests/gh-graphql-reads-lint.bh-1585-test.sh), the read of
  # bin/lib/ticket-branch-resume.sh. The slug: the gates stage's GH_AUTH_SLUG,
  # else the worktree's GitHub origin.
  slug=${GH_AUTH_SLUG:-}
  [ -n "$slug" ] || slug=$(git -C "$wt" remote get-url origin 2>/dev/null | sed -E 's#^(git@github\.com:|https://github\.com/)##; s#\.git$##')
  [[ "$slug" =~ ^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$ ]] || { echo "unknown pr-read (no repo slug)"; return 2; }
  n=$(gh api "repos/$slug/pulls?head=${slug%%/*}:$b&state=all&per_page=1" --jq length 2>/dev/null) || { echo "unknown pr-read ($b)"; return 2; }
  [[ "$n" =~ ^[0-9]+$ ]] || { echo "unknown pr-read ($b: '$n')"; return 2; }
  [ "$n" = 0 ] || { echo "none PR exists ($b, $n)"; return 1; }

  fork=$(TZ=UTC git -C "$wt" log -1 --format=%cd --date=format-local:%Y-%m-%dT%H:%M:%SZ "$mb" 2>/dev/null)
  [[ "$fork" =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z$ ]] || { echo "unknown fork date"; return 2; }
  printf '%s\t%s\t%s\t%s\n' "$b" "$sha" "$dir" "$fork"
  return 0
}
