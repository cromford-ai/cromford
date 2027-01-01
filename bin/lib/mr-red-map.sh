#!/bin/bash
# bin/lib/mr-red-map.sh — Mr Red's culprit map (BH-9540, lever 1 and lever 5
# of #9532). Sourced by bin/staff/mr-red.d/10-culprit.sh. Functions only; it
# runs nothing on source and builds no path from an empty root.
#
#   mrm_failing_suites <log-file>...
#       the sorted, unique repo paths of the failing suites in CI job logs.
#       The leading ISO timestamp and ANSI escapes are cut first. A suite is
#       exactly one of:
#         `--- tests/<x>.sh rc=<n> ...` with n != 0     (the shard runner)
#         `FAIL tests/<x>.sh (rc <n>)`                  (bin/selection-gate.sh)
#         `not ok <n> - ...` at column 0, then a `location: '<abs>/worker/...
#            .test.js[:l:c]'` line in its indented YAML block (node:test TAP)
#         `FAIL  <path>.test.ts[ > case]`               (vitest)
#       Anything else is not a suite. A `not ok` block with no location is
#       counted: one `mrm: unparsed=<n>` line on stderr. A path with a `..`
#       segment is never a suite (it could name a file outside the tree).
#   mrm_members <draft-pull-json-file>
#       the members of a merge-queue draft, one number per line: the
#       `- number: N` lines under `pull_requests:` of the body's yaml (to the
#       next top-level key), else the title `merge queue: checking #a + #b
#       together`. Then `base=<checking_base_sha>` (40 hex, or empty). rc 1
#       when no member parses.
#   mrm_signal_rows <why-file> <suite>
#       the `--why` rows (suite TAB kind TAB source) whose first column is
#       exactly <suite> and whose kind is self, reads or named. always, full,
#       source, closure, learned and regression rows are not a culprit signal.
#   mrm_select <tree> <changed-file> <out> <timeout-s>
#       TI_BATCH_SELECT=1 <tree>/bin/test-impact.sh select --changed <file>
#       --why --map-only, run in <tree>, stdout to <out>. The rc passes
#       through (124 = timeout).
#   mrm_candidates <suite> <why-dir>
#       the members <n> of <why-dir>/<n>.tsv with one signal row or more.
#   mrm_has_suite <tree> <suite>
#       rc 0 when <suite> is a regular file of <tree> and its path has no `..`
#       segment. The one definition of "the tree has this suite" (BH-12177).
#   mrm_proof_run <tree> <suite> <timeout-s> <out-file>
#       runs one suite once, in the foreground: `bash <suite>` (a
#       worker/...test.js suite: `node --test`) under `timeout -k 10`. Prints
#       the rc; 127 when mrm_has_suite is false (it is not run; a suite can
#       exit 127 itself, so a caller asks mrm_has_suite, not the rc). The
#       suite is code no CI ran in this merged form, so
#       it runs isolated (the #388 hub wipe; bin/test-impact-gate.sh
#       isolated_run is the same runner for the builder): in a fresh snapshot
#       of <tree> (no .git link back to the clone), under `env -i` (PATH,
#       HOME, TMPDIR, LANG only: no HARNESS, H, T, SCRATCH, token or
#       secret), and as root it runs as `nobody` through setpriv. It never
#       sets HARNESS_TEST_SANDBOX. As root with no way to switch to nobody it
#       runs nothing and prints `norun`; the caller fails the try. A non-root
#       caller runs the suite as itself, still under `env -i`.
#       A node suite gets what CI gives it first, as the same user under
#       the same env -i: `npm ci --ignore-scripts` in its nearest package dir
#       (when the lockfile lists a dependency and node_modules is absent) and
#       bin/compose-test-catalogs.sh (the worker `pretest`: the git-ignored
#       catalog renders). A prep step that fails prints `norun`, never a red
#       rc.
#       MRM_PROOF_ENV is a list of extra variable NAMES copied into the clean
#       environment (the test seam for fixture counters; unset in a lane).
#       MRM_PROOF_TMP is the parent of the snapshot (default /tmp: nobody
#       must reach it).
#   mrm_draft_fetch <clone> <slug> <draft-n> <draft-head>
#       fetches refs/pull/<draft-n>/head into refs/mr-red/draft-<n>; rc 0 only
#       when it resolves to <draft-head> (the head the batch CI ran on).
#   mrm_base_on_main <clone> <slug> <base> <draft-head>
#       fetches origin's main into refs/mr-red/main; rc 0 only when <base> is
#       a commit of main AND an ancestor of the draft head. The base comes
#       from a PR body anyone with write access can edit, and mrm_select runs
#       <base>'s bin/test-impact.sh outside the isolated runner. So the base
#       must be code main already holds (CI ran it), never a PR branch sha
#       (BH-9540 security review). Call it before mrm_tree: a base on main is
#       then in the clone, and mrm_tree never fetches a sha by itself.
#   mrm_in_batch <clone> <draft-head> <sha>
#       rc 0 when <sha> is an ancestor of the draft head: that member head is
#       the one the batch merged (Mergify merge_method merge keeps each member
#       head as a parent). A head pushed after the batch is not; rc 1.
#   mrm_tree <clone> <slug> <base> [<pr> [<pin>]]
#       a detached scratch worktree of <clone> at <base>, with <pin> (the
#       member head bound to the batch, BH-9540 r10) merged in when given,
#       else refs/pull/<pr>/head as fetched now. Git runs through
#       _lw_warm_git (bin/lib/lane-run-warm.sh: the token as an http header,
#       never in argv; LANE_RUN_WARM_URL_BASE is its test seam). The worktree
#       and the merge run with the repo's hooks off (BH-12075: with a relative
#       core.hooksPath a hook is a file the PR commits). No
#       bin/lib/pr-tree-run.sh beside this file = rc 1. Prints
#       `<tree> <pr-head>`; prints `conflict` (rc 3) on a merge conflict and
#       removes the tree; rc 1 on a git failure.
#   mrm_tree_rm <clone> <tree>
#       removes a scratch worktree.
#   mrm_verdict <proofs-jsonl-file>
#       one JSON object from the proof rows {suite, pr, runs, result}:
#       {verdict, culprit, culprits, main_red, flaky, unproven}. The table is
#       in docs/notes/2026-11-28-BH-9540-mr-red-culprit.md. A `main` row with
#       the result `absent` (the base tree has no such suite) is not a red: the
#       member rows decide, and with none of them the suite is unproven.
#   mrm_fp12 <kind> <repo> <part>...
#       the first 12 hex of sha256 of the `|`-joined arguments.
# Note: docs/notes/2026-11-28-BH-9540-mr-red-culprit.md.

# _mrm_runner — load bin/lib/pr-tree-run.sh on first use, for ptr_nohooks. rc 1 =
# it is not here, and the caller runs no git in a PR's tree.
_mrm_runner() {
  declare -F ptr_nohooks >/dev/null && return 0
  # shellcheck source=bin/lib/pr-tree-run.sh
  . "${BASH_SOURCE[0]%/*}/pr-tree-run.sh" 2>/dev/null || return 1
  declare -F ptr_nohooks >/dev/null
}

mrm_failing_suites() {
  local f
  for f in "$@"; do
    [ -r "$f" ] || continue
    awk '
      function strip(s) {
        gsub(/\033\[[0-9;?]*[A-Za-z]/, "", s)
        sub(/\r$/, "", s)
        sub(/^[0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9]T[0-9:.]+Z ?/, "", s)
        return s
      }
      function close_tap() { if (intap && !found) unparsed++; intap = 0; found = 0 }
      {
        l = strip($0)
        if (intap) {
          if (l ~ /^[ \t]/) {
            if (!found && match(l, /location: \x27[^\x27]*\/worker\/[^:\x27]+\.test\.(m?js|ts)(:[0-9]+)*\x27/)) {
              p = substr(l, RSTART, RLENGTH)
              sub(/^.*\/worker\//, "worker/", p)
              sub(/(:[0-9]+)*\x27$/, "", p)
              print p; found = 1
            }
            next
          }
          close_tap()
        }
        if (l ~ /^--- tests\/[^ ]+\.sh rc=[0-9]+( |$)/) {
          split(l, a, " "); rc = a[3]; sub(/^rc=/, "", rc)
          if (rc + 0 != 0) print a[2]
          next
        }
        if (l ~ /^FAIL tests\/[^ ]+\.sh \(rc [0-9]+\)$/) { split(l, a, " "); print a[2]; next }
        if (l ~ /^not ok [0-9]+ - /) { intap = 1; found = 0; next }
        if (l ~ /^ ?FAIL +[^ ]+\.(test|spec)\.[cm]?[jt]sx?( |$)/) {
          sub(/^ ?FAIL +/, "", l); split(l, a, " "); print a[1]; next
        }
      }
      END { close_tap(); if (unparsed > 0) printf "mrm: unparsed=%d\n", unparsed > "/dev/stderr" }
    ' "$f"
  done | { grep -Ev '(^|/)\.\.(/|$)' || true; } | LC_ALL=C sort -u
}

mrm_members() {
  local f="${1:-}" out base
  [ -r "$f" ] || return 1
  out=$(jq -r '(.body // "") | split("\n") | map(sub("\r$"; "")) as $l
    | ([range(0; $l | length) | select($l[.] | test("^pull_requests:\\s*$"))] | first) as $at
    | if $at == null then empty else
        foreach $l[$at + 1:][] as $x ({stop: false, n: null};
          if .stop then . elif ($x | test("^\\s")) | not then {stop: true, n: null}
          else {stop: false, n: ($x | capture("^ {0,2}- number: (?<n>[0-9]+)\\s*$").n // null)} end;
          select(.stop | not) | .n // empty)
      end' "$f" 2>/dev/null | awk '!seen[$0]++')
  if [ -z "$out" ]; then
    out=$(jq -r '((.title // "") | capture("^merge queue: checking (?<m>(#[0-9]+( \\+ )?)+) together")? | .m)
      // "" | [scan("#([0-9]+)")[0]] | .[]' "$f" 2>/dev/null | awk '!seen[$0]++')
  fi
  [ -n "$out" ] || return 1
  base=$(jq -r '(.body // "") | [match("(?:^|\n)checking_base_sha: ([0-9a-f]{40})[ \t\r]*(?:\n|$)"; "g").captures[0].string] | first // empty' "$f" 2>/dev/null)
  printf '%s\n' "$out"
  printf 'base=%s\n' "$base"
}

mrm_signal_rows() {
  [ -r "${1:-}" ] || return 0
  awk -F'\t' -v s="${2:-}" '$1 == s && ($2 == "self" || $2 == "reads" || $2 == "named")' "$1"
}

mrm_select() {
  local tree="${1:-}" changed="${2:-}" out="${3:-}" t="${4:-300}"
  [ -x "$tree/bin/test-impact.sh" ] && [ -r "$changed" ] && [ -n "$out" ] || return 1
  # main's own selector (CI ran it: the caller proved <tree> is a commit of
  # main with mrm_base_on_main), but the lane's root, tokens and secret
  # still stay out of its environment
  ( cd "$tree" && env $(_mrm_scrub_args) TI_BATCH_SELECT=1 timeout -k 10 "$t" ./bin/test-impact.sh select --changed "$changed" --why --map-only ) \
    > "$out" 2>/dev/null
}

# the `-u NAME` arguments that keep the lane's root, tokens and secret out of
# a child: env -u takes a name that is not set too
_mrm_scrub_args() {
  local v
  for v in HARNESS H HARNESS_CHECKOUT HARNESS_ROOT_OVERRIDE HARNESS_TEST_SANDBOX T SCRATCH \
      HARNESS_SECRET GH_TOKEN GITHUB_TOKEN GH_ENTERPRISE_TOKEN MERGIFY_TOKEN FLEET_CONF; do
    printf -- '-u\n%s\n' "$v"
  done
}

mrm_candidates() {
  local suite="${1:-}" dir="${2:-}" f
  for f in "$dir"/*.tsv; do
    [ -f "$f" ] || continue
    [ -n "$(mrm_signal_rows "$f" "$suite")" ] && basename "$f" .tsv
  done | LC_ALL=C sort -n
}

mrm_has_suite() {
  case "/${2:-}/" in */../*) return 1 ;; esac
  [ -f "${1:-}/${2:-}" ]
}

mrm_proof_run() {
  local tree="${1:-}" suite="${2:-}" t="${3:-1200}" out="${4:-/dev/null}" rc=0 w uid="" gid="" v
  local -a as=() keep=() cmd
  mrm_has_suite "$tree" "$suite" || { printf '127\n'; return 0; }
  _mrm_runner || { printf 'norun\n'; return 0; }
  if [ "$(id -u)" -eq 0 ]; then
    # root: the suite runs as nobody, or not at all
    command -v setpriv >/dev/null 2>&1 && uid=$(id -u nobody 2>/dev/null) && gid=$(id -g nobody 2>/dev/null) \
      && setpriv --reuid="$uid" --regid="$gid" --clear-groups true >/dev/null 2>&1 \
      || { printf 'norun\n'; return 0; }
    as=(setpriv --reuid="$uid" --regid="$gid" --clear-groups)
  fi
  w=$(mktemp -d "${MRM_PROOF_TMP:-/tmp}/mr-red-proof.XXXXXX") || { printf 'norun\n'; return 0; }
  # the snapshot: the files of <tree> without its .git link to the clone, as
  # a repo of its own (a suite may read git), owned by the user that runs it
  if ! { mkdir -p "$w/repo" "$w/home" "$w/tmp" \
      && tar -C "$tree" --exclude=./.git -cf - . | tar -x --no-same-owner -C "$w/repo" \
      && ptr_nohooks git -C "$w/repo" -c init.defaultBranch=main init -q \
      && ptr_nohooks git -C "$w/repo" add -A \
      && ptr_nohooks git -C "$w/repo" -c user.name=mr-red -c user.email=mr-red@harness -c commit.gpgsign=false \
           -c gc.auto=0 commit -q --no-verify --allow-empty -m snapshot \
      && chmod 711 "$w" \
      && { [ -z "$uid" ] || chown -R "$uid:$gid" "$w/repo" "$w/home" "$w/tmp"; }; } >/dev/null 2>&1; then
    rm -rf "$w"; printf 'norun\n'; return 0
  fi
  for v in ${MRM_PROOF_ENV:-}; do
    [[ $v =~ ^[A-Za-z_][A-Za-z0-9_]*$ ]] && [ -n "${!v+x}" ] && keep+=("$v=${!v}")
  done
  case "$suite" in
    *.test.js|*.test.mjs|*.test.ts) cmd=(node --test "$w/repo/$suite") ;;
    *) cmd=(bash "$w/repo/$suite") ;;
  esac
  : > "$out" 2>/dev/null
  # A node suite runs where CI runs it: CI installs the package's lockfile
  # dependencies (`npm ci`) and composes the git-ignored catalog renders
  # (catalog/lanes.json and kin, the pretest bin/compose-test-catalogs.sh)
  # first. A snapshot of tracked files has neither, so the suite would be red
  # on any tree (the refute review: a false main-side issue). The proof does
  # both, as the same user under the same env -i; npm runs no package script.
  # A prep step that fails is not a red suite: nothing runs, the answer is
  # norun (a failed try).
  if [ "${cmd[0]}" = node ] && ! _mrm_node_prep "$w" "$suite" "$t" "${as[@]}" >> "$out" 2>&1 < /dev/null; then
    rm -rf "$w"; printf 'norun\n'; return 0
  fi
  ( cd "$w/repo" && timeout -k 10 "$t" "${as[@]}" env -i PATH="$PATH" HOME="$w/home" TMPDIR="$w/tmp" \
      LANG=C.UTF-8 LC_ALL=C.UTF-8 "${keep[@]}" "${cmd[@]}" ) >> "$out" 2>&1 < /dev/null || rc=$?
  rm -rf "$w"
  printf '%s\n' "$rc"
}

# _mrm_node_prep <snapshot> <suite> <timeout-s> [<as>...] — in <snapshot>/repo:
# `npm ci --ignore-scripts` in the suite's nearest package dir when its
# package-lock.json lists a dependency and it has no node_modules, then
# bin/compose-test-catalogs.sh when the tree has it. rc 1 when a step fails.
_mrm_node_prep() {
  local w="$1" suite="$2" t="$3" d
  shift 3
  local -a run=(timeout -k 10 "$t" "$@" env -i PATH="$PATH" HOME="$w/home" TMPDIR="$w/tmp" LANG=C.UTF-8 LC_ALL=C.UTF-8)
  d=$(dirname "$suite")
  while [ "$d" != . ] && [ "$d" != / ] && [ ! -f "$w/repo/$d/package.json" ]; do d=$(dirname "$d"); done
  if [ -f "$w/repo/$d/package-lock.json" ] && [ ! -e "$w/repo/$d/node_modules" ] \
     && [ "$(jq -r '(.packages[""].dependencies // .dependencies // {}) | length' "$w/repo/$d/package-lock.json" 2>/dev/null)" != 0 ]; then
    ( cd "$w/repo/$d" && "${run[@]}" npm ci --ignore-scripts --no-audit --no-fund ) || return 1
  fi
  if [ -f "$w/repo/bin/compose-test-catalogs.sh" ]; then
    ( cd "$w/repo" && "${run[@]}" bash bin/compose-test-catalogs.sh ) || return 1
  fi
  return 0
}

mrm_tree() {
  local clone="${1:-}" slug="${2:-}" base="${3:-}" pr="${4:-}" pin="${5:-}" tree head ref
  [ -e "$clone/.git" ] && [[ $base =~ ^[0-9a-f]{40}$ ]] || return 1
  [ -z "$pr" ] || [[ $pr =~ ^[0-9]+$ ]] || return 1
  [ -z "$pin" ] || { [ -n "$pr" ] && [[ $pin =~ ^[0-9a-f]{40}$ ]]; } || return 1
  declare -F _lw_warm_git >/dev/null || return 1
  _mrm_runner || return 1
  if ! git -C "$clone" cat-file -e "$base^{commit}" 2>/dev/null; then
    _lw_warm_git "$slug" -C "$clone" fetch -q origin "$base" >/dev/null 2>&1 || return 1
  fi
  if [ -n "$pin" ]; then
    # The bound head: mrm_draft_fetch brought it in as an ancestor of the draft.
    git -C "$clone" cat-file -e "$pin^{commit}" 2>/dev/null || return 1
    head=$pin; ref=$pin
  elif [ -n "$pr" ]; then
    _lw_warm_git "$slug" -C "$clone" fetch -q origin "+refs/pull/$pr/head:refs/mr-red/pr-$pr" >/dev/null 2>&1 || return 1
    head=$(git -C "$clone" rev-parse "refs/mr-red/pr-$pr" 2>/dev/null) || return 1
    ref="refs/mr-red/pr-$pr"
  else
    head=$base
  fi
  tree=$(mktemp -d "${TMPDIR:-/tmp}/mr-red-tree.XXXXXX") || return 1
  rmdir "$tree"
  ptr_nohooks git -C "$clone" worktree add -q --detach "$tree" "$base" >/dev/null 2>&1 || return 1
  if [ -n "$pr" ] && ! ptr_nohooks git -C "$tree" -c user.name=mr-red -c user.email=mr-red@invalid merge --no-edit -q "$ref" >/dev/null 2>&1; then
    mrm_tree_rm "$clone" "$tree"
    printf 'conflict\n'; return 3
  fi
  printf '%s %s\n' "$tree" "$head"
}

mrm_draft_fetch() {
  local clone="${1:-}" slug="${2:-}" n="${3:-}" dh="${4:-}" got
  [ -e "$clone/.git" ] && [[ $n =~ ^[0-9]+$ ]] && [[ $dh =~ ^[0-9a-f]{40}$ ]] || return 1
  declare -F _lw_warm_git >/dev/null || return 1
  _lw_warm_git "$slug" -C "$clone" fetch -q origin "+refs/pull/$n/head:refs/mr-red/draft-$n" >/dev/null 2>&1 || return 1
  got=$(git -C "$clone" rev-parse "refs/mr-red/draft-$n" 2>/dev/null) || return 1
  [ "$got" = "$dh" ]
}

mrm_base_on_main() {
  local clone="${1:-}" slug="${2:-}" base="${3:-}" dh="${4:-}"
  [ -e "$clone/.git" ] && [[ $base =~ ^[0-9a-f]{40}$ ]] && [[ $dh =~ ^[0-9a-f]{40}$ ]] || return 1
  declare -F _lw_warm_git >/dev/null || return 1
  _lw_warm_git "$slug" -C "$clone" fetch -q origin "+refs/heads/main:refs/mr-red/main" >/dev/null 2>&1 || return 1
  git -C "$clone" cat-file -e "$base^{commit}" 2>/dev/null \
    && git -C "$clone" merge-base --is-ancestor "$base" refs/mr-red/main 2>/dev/null \
    && git -C "$clone" merge-base --is-ancestor "$base" "$dh" 2>/dev/null
}

mrm_in_batch() {
  [[ ${3:-} =~ ^[0-9a-f]{40}$ ]] && [[ ${2:-} =~ ^[0-9a-f]{40}$ ]] || return 1
  git -C "${1:-}" cat-file -e "$3^{commit}" 2>/dev/null || return 1
  git -C "$1" merge-base --is-ancestor "$3" "$2" 2>/dev/null
}

mrm_tree_rm() {
  [ -n "${2:-}" ] || return 0
  { _mrm_runner && ptr_nohooks git -C "${1:-}" worktree remove --force "$2" >/dev/null 2>&1; } || rm -rf -- "$2"
  return 0
}

mrm_verdict() {
  jq -sc '
    group_by(.suite) | map(
      . as $rows | ($rows[0].suite) as $s
      | ($rows | map(select(.pr == "main")) | first) as $m
      | ($rows | map(select(.pr != "main"))) as $c
      | if $m != null and ($m.result == "main-red" or $m.result == "main-slow") then {suite: $s, kind: "main-red", prs: []}
        elif ($c | map(select(.result == "culprit")) | length) > 0 then
          {suite: $s, kind: "culprit", prs: ($c | map(select(.result == "culprit") | .pr) | unique)}
        elif ($c | length) > 0 and ($c | all(.result == "unproven")) then {suite: $s, kind: "unproven", prs: []}
        elif ($c | length) == 0 then {suite: $s, kind: "unproven", prs: []}
        else {suite: $s, kind: "flaky", prs: []} end)
    | . as $per
    | ($per | map(select(.kind == "culprit"))) as $cu
    | ($per | map(select(.kind == "main-red") | .suite)) as $mr
    | {verdict: (if ($cu | length) > 0 and ($mr | length) > 0 then "mixed"
                 elif ($cu | length) > 0 then "culprit"
                 elif ($mr | length) > 0 then "main-side"
                 elif ($per | any(.kind == "flaky")) then "flaky"
                 else "unproven" end),
       culprit: (if ($cu | length) > 0 then ($cu | map(.prs[]) | unique | map("#\(.)") | join(",")) else null end),
       culprits: ($cu | map({key: .suite, value: .prs}) | from_entries),
       main_red: $mr,
       flaky: ($per | map(select(.kind == "flaky") | .suite)),
       unproven: ($per | map(select(.kind == "unproven") | .suite))}' "${1:-/dev/null}"
}

mrm_fp12() {
  local IFS='|'
  printf '%s' "$*" | sha256sum | cut -c1-12
}
