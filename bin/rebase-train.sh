#!/bin/bash
# rebase-train.sh <project> — mechanize the DIRTY-PR class the orchestrator
# hand-cleared twice (2026-08-18/19, project-4 #1239/#1250/#1251/#1256 then
# #1253/#1259/#1263/#1267): sibling harness builds all append to the same
# package.json test-script lines, so every merge re-DIRTIES the rest and the
# sweep starves. This train rebases record-backed DIRTY harness PRs onto main,
# union-resolves ONLY the deterministic package.json script-line conflict
# (token union; *.test.tsx / .render. files go to the tsx tail invocation,
# everything else to the first node --test batch), verifies typecheck + unit,
# and force-pushes-with-lease. Any other conflict = skip + one ALERT, human
# judgment stays in the loop. Budget 2 rebases/run (each costs a typecheck).
#
# Rails: only PRs that carry a hub build record with VERDICT: APPROVE and a
# PR_CREATED line naming them (same discovery as merge-sweep); only DIRTY;
# authored by one of HARNESS_PR_AUTHORS; two strikes then park
# (state/rebase-train-skip.txt). The park is a conductor hand-off to
# bin/blocked-resolver.sh (BH-9167, bin/lib/rebase-train-handoff.sh).
# Kill switch: flags/automerge-disabled stops the train too (a rebase exists
# only to feed the sweep).
#
# SDLC item 1 (head-bound approval): a verified push here also REBINDS the
# approval to the head it produced, on the build record and on the ledger row.
# Without that the sweep — which now refuses a head that is not the reviewed sha
# — would park every PR this train fixes.
# Only a head that IS the reviewed sha (the ledger row, else the build record) is
# rebased: any other is left for its re-review, with no strike and no budget
# spent. With no recorded sha the PR is rebased and pushed, and nothing is rebound.
#
# The PR's prisma generate, typecheck and unit tests are the PR's code, so they
# run through bin/lib/pr-tree-run.sh: as nobody, with no secret, on a snapshot
# with its own copy of node_modules. A run that could not happen there is no
# strike and no pass. Every git command here runs with the repo's hooks off.
# BH-6718: the rebind waits on the BH-5791 caller check of the rebased head.
# Callers found, or a check that could not run, push without a rebind, and
# found callers request a lead review.
set -uo pipefail
PROJECT="${1:?project}"
H="${HARNESS:-/root/harness}"
. "${HARNESS:-/root/harness}/bin/lib/env-path.sh" 2>/dev/null || . "$(dirname "${BASH_SOURCE[0]}")/lib/env-path.sh" 2>/dev/null || harness_env_dir() { printf '%s\n' "${1:-${HARNESS:-/root/harness}}/env"; }; HENV=$(harness_env_dir "$H")

# >>> lane gate (BH-1165) — one off-switch and one source of numbers for this
# lane. lane_gate_or_exit exits 0 when flags/all-off, flags/lane-off-rebase-train
# (or its project row) is set; lane_env_apply then puts this
# lane's settings rows into the environment its own ${KNOB:-default} reads use.
# Both fail OPEN: an unreachable worker leaves the lane exactly as it is today.
# Registry: catalog/lanes.json. Operator: bin/harness-ctl.sh off rebase-train <project>.
# shellcheck disable=SC1091
. "${HARNESS:-/root/harness}/bin/lib/lane-gate.sh" 2>/dev/null || true
# The ONE verdict reader (bin/lib/verdict-parse.sh, BH-1625). Missing, every
# verdict reads unknown — never APPROVE.
. "${HARNESS:-/root/harness}/bin/lib/verdict-parse.sh" 2>/dev/null \
  || . "$(dirname "${BASH_SOURCE[0]}")/lib/verdict-parse.sh" 2>/dev/null || true
# The tsc heap (BH-9435): the row lane.fly-pool.<project>.tsc_heap_mb, then env
# TSC_HEAP_MB, then the RAM rule (bin/lib/tsc-heap.sh). It was a fixed 6144 here,
# and project-6's tsc aborted at it with exit 134. A missing lib is 6144, the
# documented last fallback.
. "${HARNESS:-/root/harness}/bin/lib/tsc-heap.sh" 2>/dev/null \
  || . "$(dirname "${BASH_SOURCE[0]}")/lib/tsc-heap.sh" 2>/dev/null \
  || rebase_tsc_heap() { echo "6144 fallback"; }
train_tsc_heap() { local h; read -r h _ <<<"$(rebase_tsc_heap "$PROJECT")"; echo "${h:-6144}"; }
# The one runner for code from a PR's tree (BH-11949). Without it nothing is
# rebased: a PR is said to be unverifiable, and parks still work.
# shellcheck source=bin/lib/pr-tree-run.sh
. "${HARNESS:-/root/harness}/bin/lib/pr-tree-run.sh" 2>/dev/null \
  || . "$(dirname "${BASH_SOURCE[0]}")/lib/pr-tree-run.sh" 2>/dev/null || true
command -v lane_gate_or_exit >/dev/null 2>&1 && lane_gate_or_exit rebase-train "$PROJECT"
command -v lane_env_apply    >/dev/null 2>&1 && lane_env_apply    rebase-train "$PROJECT"
# For the automerge-disabled read and job_verdict_rebind below. Fail-open like
# every other reader of this client: absent or a dead worker and the train
# behaves exactly as it did.
if [ -f "$H/bin/jobs-client.sh" ]; then # shellcheck source=/dev/null
  . "$H/bin/jobs-client.sh"; fi
REPO="${REPOS_ROOT:-/root/repos}/$PROJECT"
LOG="$H/logs/rebase-train.log"
SKIP="$H/state/rebase-train-skip.txt"; touch "$SKIP"
STAMP() { date -u '+%Y-%m-%d %H:%M:%SZ'; }
if command -v flag_active >/dev/null 2>&1; then flag_active automerge-disabled && exit 0
else [ -f "$H/flags/automerge-disabled" ] && exit 0; fi
[ -d "$REPO" ] || exit 0
exec 9>"$H/locks/rebase-train-$PROJECT.lock"; flock -n 9 || exit 0
# >>> BH-1061 wake backstop
if [ -r "$H/bin/lib/wake-lanes.sh" ]; then
  # shellcheck source=bin/lib/wake-lanes.sh
  . "$H/bin/lib/wake-lanes.sh"
fi
if command -v wake_backstop_skip >/dev/null 2>&1 && wake_backstop_skip rebase-train "$PROJECT"; then
  exit 0
fi
# <<< BH-1061 wake backstop
set -a; . "$HENV/global.env" 2>/dev/null; [ -f "$HENV/$PROJECT.env" ] && . "$HENV/$PROJECT.env"; set +a
# AND AGAIN, BELOW THE ENV LOAD (BH-1165 review). `set -a; . env/global.env`
# re-assigns every name it carries, so the call above lost each knob the box's
# env file also sets — the settings row was gone, the page went on reporting
# `source: settings`, and nothing errored: the exact shape this ticket exists to
# end. The call above still earns its place: the knobs this lane reads BEFORE
# this line have no other way to see a row. Applying twice is idempotent (the
# settings cache is already warm) and section 16 of tests/lanes-registry-test.sh
# is the ordering.
command -v lane_env_apply    >/dev/null 2>&1 && lane_env_apply    rebase-train "$PROJECT"
# >>> gh default auth
# THE TRAIN'S GITHUB IDENTITY (BH-470, #424). Every `gh` call this train makes —
# the PR list, the rebase's status reads, the verdict rebind — ran on the fleet
# PAT's one 5000/h bucket; they now run on this project's App installation token.
# Both sources are fail-open and the call is guarded, so a box whose bin/lib/
# predates #469 forks nothing and this train behaves exactly as it does today.
# shellcheck source=bin/lib/gh-app-auth.sh
[ -r "$H/bin/lib/gh-app-auth.sh" ] && . "$H/bin/lib/gh-app-auth.sh"
# shellcheck source=bin/lib/gh-limit-logger.sh
[ -r "$H/bin/lib/gh-limit-logger.sh" ] && . "$H/bin/lib/gh-limit-logger.sh"
if command -v gh_default_auth_for_project >/dev/null 2>&1; then
  gh_default_auth_for_project "$PROJECT" || true
fi
# <<< gh default auth
# WHOSE PRs ARE OURS. The harness author SET (bin/lib/gh-pr-list.sh,
# HARNESS_PR_AUTHORS) — since bin/gh-token.sh went live a harness PR is authored
# by the GitHub App (`app/cromford`) as often as by the PAT, and a
# hardcoded login matches only half of them (2026-09-14, project-5 #696/#697).
# shellcheck source=bin/lib/gh-pr-list.sh
for _P in "$(dirname "$0")/lib/gh-pr-list.sh" "$H/bin/lib/gh-pr-list.sh"; do
  # shellcheck source=/dev/null
  [ -r "$_P" ] && { . "$_P"; break; }
done
# BH-1585: the record's PR is read over REST and a merged one is never read
# again (bin/lib/pr-terminal.sh). Without the lib this lane reads nothing — it
# does not fall back to the `gh pr view` that was ~880 GraphQL calls an hour.
for _P in "$(dirname "$0")/lib/pr-terminal.sh" "$H/bin/lib/pr-terminal.sh"; do
  # shellcheck source=bin/lib/pr-terminal.sh
  [ -r "$_P" ] && { . "$_P"; break; }
done
# >>> train park hand-off libs (BH-9167)
# A park is a conductor hand-off to bin/blocked-resolver.sh
# (bin/lib/rebase-train-handoff.sh). The conductor lib calls `exit 1` when one
# of its modules fails to load, so a subshell loads it first and this shell
# sources it only after that probe passed. Fail-open: without either lib a park
# writes no hand-off and its ALERTS line says so. mc_init runs once, before the
# first hand-off read of the run.
for _P in "$(dirname "$0")/lib" "$H/bin/lib"; do
  [ -r "$_P/merge-conductor-lib.sh" ] && [ -r "$_P/rebase-train-handoff.sh" ] || continue
  # shellcheck source=/dev/null
  ( . "$_P/merge-conductor-lib.sh" ) >/dev/null 2>&1 || break
  # shellcheck source=/dev/null
  . "$_P/merge-conductor-lib.sh" >/dev/null 2>&1 && . "$_P/rebase-train-handoff.sh"
  break
done
RT_MC_INIT=0
rt_mc_init() { [ "$RT_MC_INIT" = 1 ] || { mc_init >/dev/null 2>&1; RT_MC_INIT=1; }; }
# <<< train park hand-off libs

BASE="${BASE_BRANCH:-main}"

RESOLVER=$(mktemp /tmp/rebase-train-resolver-XXXX.py)
trap 'rm -f "$RESOLVER"' EXIT
cat > "$RESOLVER" <<'PYEOF'
import json, os, re, sys
if os.path.islink('package.json'):   # it would write the target (BH-11949)
    print('NONTRIVIAL'); sys.exit(1)
s = open('package.json').read()
m = re.search(r'<<<<<<< HEAD\n(.*?)\n=======\n(.*?)\n>>>>>>> [^\n]+\n', s, re.S)
if not m or m.group(1).count('\n') > 0:
    print('NONTRIVIAL'); sys.exit(1)
ours, theirs = m.group(1), m.group(2)
km = re.search(r'"(test:[a-z-]+)":\s*"(.*)",?\s*$', ours)
if not km:
    print('NONTRIVIAL'); sys.exit(1)
key = km.group(1)
def val(line):
    mm = re.search(r'"' + re.escape(key) + r'":\s*"(.*)",?\s*$', line)
    return mm.group(1) if mm else None
o, t = val(ours), val(theirs)
if o is None or t is None:
    print('NONTRIVIAL'); sys.exit(1)
missing = [tok for tok in t.split(' ') if tok not in o.split(' ')
           and tok not in ('&&', 'node', 'npx', 'tsx', '--test')]
parts = o.split(' && ')
for tok in missing:
    if tok.endswith('.test.tsx') or '.render.' in tok:
        parts[-1] += ' ' + tok
    else:
        parts[0] += ' ' + tok
new = ' && '.join(parts)
s = s[:m.start()] + ours.replace(o, new) + '\n' + s[m.end():]
open('package.json', 'w').write(s)
json.load(open('package.json'))
print('resolved:', ' '.join(missing) if missing else '(no new tokens)')
PYEOF

# >>> PR code runner (BH-11949)
# Used inside train_one, below: $PR and an open snapshot are theirs.
# train_cnr — this box could not run the PR's code: no strike, no budget (rc 75).
train_cnr() {
  echo "$(STAMP) [$PROJECT] $PR could not be verified here: ${PTR_WHY:-unknown} — not pushed, no strike" >> "$LOG"
  exit 75
}
# train_last <file> — the last words of a run, on one line, for the log.
train_last() { tail -n 5 "$1" 2>/dev/null | tr -c '[:print:]' ' ' | cut -c1-300; }
# train_open <tree> — a snapshot of <tree> where the runner user has npm. The
# link is what the snapshot copies node_modules from; nothing runs through it.
train_open() {
  if [ -d "$REPO/node_modules" ] && [ ! -e "$1/node_modules" ] && [ ! -L "$1/node_modules" ]; then
    ln -s "$REPO/node_modules" "$1/node_modules" || true
  fi
  ptr_open "$1" "$(ptr_trusted_ref "$1" "origin/$BASE")" || return 125
  ptr_run "$PTR_GATE_TIMEOUT_S" "$PTR_W/tools.out" -- bash -c 'command -v node && command -v npm && command -v npx' && return 0
  PTR_WHY="${PTR_WHY:-the runner user has no node, npm or npx on its PATH}"
  return 125
}
# train_tsc <out> — the snapshot's `error TS` lines, sorted, in <out>. rc 124 =
# the bound ended it, 125 = could not run; then there is no <out>.
train_tsc() {
  local rc=0
  ptr_run "$PTR_GATE_TIMEOUT_S" "$PTR_W/tsc.out" "NODE_OPTIONS=--max-old-space-size=$(train_tsc_heap)" -- npx tsc --noEmit || rc=$?
  case "$rc" in 124|125) return "$rc" ;; esac
  grep "error TS" "$PTR_W/tsc.out" | sort -u > "$1"
  return 0
}
# <<< PR code runner

BUDGET=2
# BH-1585: `pool-*-*` is a subset of `*-*`, so every pool record came round TWICE
# and was read twice. Each record is visited once.
declare -A SEEN_REC=()
PR_URL_RE='https://github.com/[^ ]+/pull/[0-9]+'
for D in "$H"/builds/pool-*-*/ "$H"/builds/*-*/; do
  [ "$BUDGET" -gt 0 ] || break
  [ -n "${SEEN_REC[$D]:-}" ] && continue
  SEEN_REC[$D]=1
  [ -f "$D/RESULT" ] || continue
  # No fork per record (BH-6044): this loop visits every project's records, so
  # line 1 is read with `read` and the URL and project tests are bash matches.
  R=""; { IFS= read -r R < "$D/RESULT"; } 2>/dev/null
  case "$R" in "PR_CREATED https://"*) ;; *) continue ;; esac
  PR=""; [[ "$R" =~ $PR_URL_RE ]] && PR="${BASH_REMATCH[0]}"
  [ -n "$PR" ] || continue
  case "$PR" in */"$PROJECT"/*) ;; *) continue ;; esac
  # >>> train park hand-off (BH-9167)
  # A PARKED PR IS HANDED OFF, NEVER DROPPED. A skip-listed PR is never rebased
  # again. It is dropped with no read only when its hand-off to
  # bin/blocked-resolver.sh stands (rth_handed). Otherwise it is read, and if it
  # is still OPEN + DIRTY + ours the park is written now (the parks made before
  # BH-9167 had none). No hand-off spends BUDGET.
  PARKED=0; PKEY=${PR#https://github.com/}; PKEY="${PKEY%/pull/*}#${PR##*/}"
  grep -qxF "$PR" "$SKIP" && PARKED=1
  if [ "$PARKED" = 1 ] && ! command -v rth_handoff >/dev/null 2>&1; then continue; fi
  verdict_is APPROVE -L "$D/review.md" 2>/dev/null || continue
  # BH-1585: a record whose PR is known merged (or closed, inside the recheck
  # window) costs no call at all; every other one is ONE REST read, and a
  # merged/closed answer is written onto the record so the next run skips it.
  command -v prt_read >/dev/null 2>&1 || continue
  prt_known_terminal "$D" "$PR" && continue
  if [ "$PARKED" = 1 ]; then
    rt_mc_init
    rth_handed "$PKEY" "$(mc_row_field "$PKEY" 4)" && continue
  fi
  PRJ=$(mktemp "${TMPDIR:-/tmp}/rebase-train-pr.XXXXXX") || continue
  PRC=0; prt_read "$D" "$PR" "$PRJ" || PRC=$?
  STATE=""; [ "$PRC" = 0 ] && STATE=$(prt_fields "$PRJ")
  rm -f "$PRJ"
  read -r PSTATE PMERGE PAUTHOR BR PHEAD _ <<<"$STATE"
  [ "${PSTATE:-}" = "OPEN" ] && [ "${PMERGE:-}" = "DIRTY" ] && harness_pr_author_match "${PAUTHOR:-}" || continue
  if [ "$PARKED" = 1 ]; then
    RTH=$(rth_handoff "$PR" "${PHEAD:-}" "$D" "$(rth_park_why "$LOG" "$PR")") || true
    echo "$(STAMP) [$PROJECT] $PR parked earlier — ${RTH:-no-conductor-lib}" >> "$LOG"
    continue
  fi

  STRIKES=$(grep -c "STRIKE $PR$" "$LOG" 2>/dev/null); STRIKES=${STRIKES:-0}
  if [ "$STRIKES" -ge 2 ]; then
    echo "$PR" >> "$SKIP"
    RTH=no-conductor-lib
    if command -v rth_handoff >/dev/null 2>&1; then
      rt_mc_init
      RTH=$(rth_handoff "$PR" "${PHEAD:-}" "$D" "$(rth_park_why "$LOG" "$PR")") || true
    fi
    case "$RTH" in
      handed|conductor-park|already)
        RMSG="handed to bin/blocked-resolver.sh as $(mc_row_field "$PKEY" 7 | cut -d: -f1) (its ladder: merge main, agent fix round, fresh rebuild)" ;;
      *) RMSG="hand-off NOT written (${RTH:-no-conductor-lib}): no lane owns this PR" ;;
    esac
    HARNESS="$H" "$H/bin/alert-line.sh" "[rebase-train] $PR parked after 2 failed rounds — $RMSG"
    continue
  fi
  # <<< train park hand-off

  # >>> reviewed tip (BH-11949)
  # The approval is for ONE sha: the ledger's, else the build record's (`-` or an
  # outage is no claim). A rebase of any other head would run code that nobody
  # reviewed, and then move the approval onto it.
  TRAIN_REVIEWED=""
  if command -v job_verdict >/dev/null 2>&1; then
    TRAIN_REVIEWED=$(job_verdict "$PR" 2>/dev/null | cut -f6)
    [ "$TRAIN_REVIEWED" != - ] || TRAIN_REVIEWED=""
  fi
  [ -n "$TRAIN_REVIEWED" ] || { IFS= read -r TRAIN_REVIEWED < "$D/reviewed-sha"; } 2>/dev/null
  TRAIN_REVIEWED=${TRAIN_REVIEWED//[[:space:]]/}
  if [ -n "$TRAIN_REVIEWED" ] && [ "${PHEAD:-}" != "$TRAIN_REVIEWED" ]; then
    echo "$(STAMP) [$PROJECT] $PR not rebased: its head ${PHEAD:0:12} is not the reviewed sha ${TRAIN_REVIEWED:0:12} — left for its re-review" >> "$LOG"
    continue
  fi
  # <<< reviewed tip

  WT="/root/worktrees/train-$PROJECT-$(basename "$PR")"
  echo "$(STAMP) [$PROJECT] $PR rebasing ($BR)" >> "$LOG"
  if ! command -v ptr_open >/dev/null 2>&1; then
    ( PTR_WHY="bin/lib/pr-tree-run.sh is not on this box"; train_cnr )
    continue
  fi
  # rc 75 = the PR was not judged (an unreviewed tip, or could not run).
  train_one() (
    set -e
    trap ptr_close EXIT; trap 'exit 143' TERM INT HUP
    cd "$REPO"
    git fetch origin "$BASE" "$BR" --quiet
    # The head this rebase starts from: the push below leases on it (BH-2504).
    TRAIN_LEASE=$(git rev-parse --verify -q "origin/$BR")
    if [ -n "$TRAIN_REVIEWED" ] && [ "$TRAIN_LEASE" != "$TRAIN_REVIEWED" ]; then
      echo "$(STAMP) [$PROJECT] $PR not rebased: its head moved to ${TRAIN_LEASE:0:12} after the read, and the reviewed sha is ${TRAIN_REVIEWED:0:12} — left for its re-review" >> "$LOG"
      exit 75
    fi
    git worktree remove --force "$WT" 2>/dev/null || true
    git worktree add "$WT" "origin/$BR" --quiet
    cd "$WT"
    git rebase "origin/$BASE" >/dev/null 2>&1 || true
    # Two deterministic conflict classes get auto-resolved, per stopped commit
    # (a multi-commit rebase can stop more than once); anything else strikes.
    # (1) package.json test-script token union. (2) Markdown both-sides-append
    # — CLAUDE.md/build-log/RECENT-CHANGES conflicts where each build appends
    # its own section at the same anchor: keep BOTH blocks, main's first (the
    # by-hand resolution used on project-2 #322, project-3 #215, project-5 #29 — every
    # one was this shape).
    ROUNDS=0
    while [ -d "$(git rev-parse --git-path rebase-merge)" ] || [ -d "$(git rev-parse --git-path rebase-apply)" ]; do
      ROUNDS=$((ROUNDS+1))
      [ "$ROUNDS" -le 6 ] || { git rebase --abort 2>/dev/null || true; echo "$(STAMP) [$PROJECT] STRIKE $PR" >> "$LOG"; echo "$(STAMP) [$PROJECT] $PR rebase stopped >6 times — left for judgment" >> "$LOG"; exit 0; }
      FAIL=0
      # python3 -I: the cwd is the PR's tree, and without it `import re` runs a
      # re.py that the PR commits, as root (BH-11949).
      for CF in $(git diff --name-only --diff-filter=U); do
        case "$CF" in
          package.json)
            python3 -I "$RESOLVER" >> "$LOG" 2>&1 || { FAIL=1; break; }
            git add package.json ;;
          vercel.json)
            python3 -I - <<'VJEOF' || { FAIL=1; break; }
import json, os, re, sys
# Both-added crons[]-entry conflicts (project-1 #580, 2026-08-19): each side
# added its own {path, schedule} fields inside one object slot. Union = close
# the first object, open the second. Anything that doesn't json-parse after
# the merge, or that DROPS a pre-existing cron path, fails to the strike path.
p = 'vercel.json'
if os.path.islink(p):
    sys.exit(1)   # it would write the target (BH-11949)
s = open(p).read()
def union(m):
    return m.group(1) + '\n    },\n    {\n' + m.group(2) + '\n'
new, n = re.subn(r'<<<<<<< [^\n]*\n(.*?)\n=======\n(.*?)\n>>>>>>> [^\n]*\n', union, s, flags=re.S)
if n == 0 or '<<<<<<<' in new:
    sys.exit(1)
try:
    d = json.loads(new)
except Exception:
    sys.exit(1)
paths = [c.get('path') for c in d.get('crons', [])]
if len(paths) != len(set(paths)):
    sys.exit(1)   # duplicate cron = the union guessed wrong
open(p, 'w').write(new)
VJEOF
            git add vercel.json ;;
          *.md)
            python3 -I - "$CF" <<'MDEOF' || { FAIL=1; break; }
import os, re, sys
p = sys.argv[1]
if os.path.realpath(p) != os.path.join(os.path.realpath('.'), os.path.normpath(p)):
    sys.exit(1)   # a symlink: it would write the target (BH-11949)
s = open(p).read()
def union(m):
    return m.group(1) + "\n\n" + m.group(2) + "\n"
new, n = re.subn(r'<<<<<<< [^\n]*\n(.*?)\n=======\n(.*?)\n>>>>>>> [^\n]*\n', union, s, flags=re.S)
if n == 0 or '<<<<<<<' in new:
    sys.exit(1)
open(p, 'w').write(new)
MDEOF
            git add "$CF" ;;
          *) FAIL=1; break ;;
        esac
      done
      if [ "$FAIL" = 1 ]; then
        CONF=$(git diff --name-only --diff-filter=U | tr '\n' ' ')
        git rebase --abort 2>/dev/null || true
        echo "$(STAMP) [$PROJECT] STRIKE $PR" >> "$LOG"
        echo "$(STAMP) [$PROJECT] $PR conflict outside the auto classes (${CONF:-resolver failed}) — left for judgment" >> "$LOG"
        exit 0
      fi
      GIT_EDITOR=true git rebase --continue >/dev/null 2>&1 || true
    done
    [ "$ROUNDS" -gt 0 ] && echo "$(STAMP) [$PROJECT] $PR conflicts auto-unioned across $ROUNDS stop(s)" >> "$LOG"
    # Baseline-aware typecheck: some repos carry known-red baseline errors
    # (project-2: brand.tsx png decl + vendor oauth tests). A rebase is pushable
    # when it introduces NO NEW error lines vs origin/$BASE — computed once
    # per train run per project and cached.
    BASEF="$H/state/tsc-baseline-$PROJECT.txt"
    if [ ! -s "$BASEF" ] || [ "$(find "$BASEF" -mmin -240 2>/dev/null | wc -l)" -eq 0 ]; then
      # Throwaway worktree — NEVER check out $BASE in the shared repo (builds
      # hold worktrees off it; flipping its HEAD mid-build corrupts them).
      BWT="/root/worktrees/train-baseline-$PROJECT"
      ( cd "$REPO" && git worktree remove --force "$BWT" 2>/dev/null; git worktree add "$BWT" "origin/$BASE" --quiet ) 2>/dev/null || : > "$BASEF"
      if [ -d "$BWT" ]; then
        BRC=0
        train_open "$BWT" || BRC=$?
        if [ "$BRC" = 0 ]; then
          # Best effort, as main's client only has to be good enough to compare.
          ptr_run "$PTR_GEN_TIMEOUT_S" "$PTR_W/prisma.out" -- npx prisma generate || true
          train_tsc "$PTR_W/base.txt" && cp "$PTR_W/base.txt" "$BASEF" || BRC=$?
        fi
        git -C "$REPO" worktree remove --force "$BWT" 2>/dev/null || true
        [ "$BRC" != 125 ] || train_cnr
        [ "$BRC" = 0 ] || { echo "$(STAMP) [$PROJECT] $PR no typecheck baseline for $BASE: ${PTR_WHY:-rc $BRC} — not pushed, no strike" >> "$LOG"; exit 0; }
      fi
    fi
    train_open "$WT" || train_cnr
    # The hub's generated prisma client matches whatever schema last ran
    # generate there. A branch that touches schema.prisma or prisma/schema/ then
    # typechecks and unit-tests against the stale client and strikes falsely
    # (project-3 TK-80/TK-81, 2026-08-23). Regenerate for THIS tree, in its snapshot,
    # before verifying it. A generate that fails says nothing about the rebase:
    # not pushed, no strike.
    # >>> prisma regenerate (BH-1171)
    if [ -f prisma/schema.prisma ] || [ -d prisma/schema ]; then
      PGRC=0; ptr_run "$PTR_GEN_TIMEOUT_S" "$PTR_W/prisma.out" -- npx prisma generate || PGRC=$?
      [ "$PGRC" != 125 ] || train_cnr
      [ "$PGRC" = 0 ] || { echo "$(STAMP) [$PROJECT] $PR prisma generate failed (rc $PGRC): $(train_last "$PTR_W/prisma.out") — not pushed, no strike" >> "$LOG"; exit 0; }
    fi
    # <<< prisma regenerate
    TRC=0; train_tsc "$PTR_W/tsc.txt" || TRC=$?
    [ "$TRC" != 125 ] || train_cnr
    [ "$TRC" = 0 ] \
      || { echo "$(STAMP) [$PROJECT] STRIKE $PR" >> "$LOG"; echo "$(STAMP) [$PROJECT] $PR typecheck: $PTR_WHY — not pushed" >> "$LOG"; exit 0; }
    NEWERR=$(comm -13 "$BASEF" "$PTR_W/tsc.txt" | wc -l)
    [ "$NEWERR" -eq 0 ] \
      || { echo "$(STAMP) [$PROJECT] STRIKE $PR" >> "$LOG"; echo "$(STAMP) [$PROJECT] $PR typecheck: $NEWERR NEW error(s) vs baseline — not pushed" >> "$LOG"; exit 0; }
    if grep -q '"test:unit"' package.json; then
      URC=0; ptr_run "$PTR_GATE_TIMEOUT_S" "$PTR_W/unit.out" -- npm run test:unit || URC=$?
      [ "$URC" != 125 ] || train_cnr
      [ "$URC" = 0 ] \
        || { echo "$(STAMP) [$PROJECT] STRIKE $PR" >> "$LOG"; echo "$(STAMP) [$PROJECT] $PR unit tests RED post-rebase (${PTR_WHY:-rc $URC}) — not pushed" >> "$LOG"; exit 0; }
    fi
    ptr_close
    # >>> caller check (BH-6718)
    # The BH-5791 caller check, on the head this train is about to push. A rebase
    # onto a main that added a caller of an interface this PR changes (the #4332
    # class) passes typecheck in shell, SQL, JSON and untyped JS. So the approval
    # carries over only when the check ran and left no caller gone or unexplained.
    # Anything else still pushes, but the head-bound block below does not rebind,
    # and a found caller asks the lead to review the new head. A check that could
    # not run is not a pass. CALLER_CHECK_MAX_LINES=0 (the BH-5791 off switch)
    # keeps the old rebind.
    # With no reviewed sha on record there is no approval to move (BH-11949): the
    # check still runs, for the lead's request, and TRAIN_NOBIND stops the rebind.
    TRAIN_REBIND=0; CK_N=0; CK_WHY=""; CK_IFS=""; TRAIN_NOBIND=""
    [ -n "${TRAIN_REVIEWED-unset}" ] || TRAIN_NOBIND="no reviewed sha is recorded"
    # shellcheck source=bin/lib/caller-check.sh
    command -v cc_conf >/dev/null 2>&1 || . "$H/bin/lib/caller-check.sh" 2>/dev/null || true
    if ! command -v cc_conf >/dev/null 2>&1 || [ ! -x "$H/bin/caller-check.sh" ]; then
      CK_WHY="could-not-run (the caller-check lib or CLI is missing on $(hostname))"
    else
      cc_conf "$PROJECT"
      if [ "$CK_MAX_LINES" = 0 ]; then
        TRAIN_REBIND=1
        echo "$(STAMP) [$PROJECT] $PR caller check: off (CALLER_CHECK_MAX_LINES=0) — ${TRAIN_NOBIND:-the approval is rebound as before}" >> "$LOG"
      else
        CK_BASE=$(git merge-base "origin/$BASE" HEAD 2>/dev/null) || CK_BASE=unresolved
        CK_PLAN=/dev/null; [ -s "$D/plan.md" ] && CK_PLAN="$D/plan.md"
        CK_OUT="$D/callers-rebase-train.txt"; CK_RC=0; CK_SUM=""
        "$H/bin/caller-check.sh" --repo . --base "$CK_BASE" --head HEAD --plan "$CK_PLAN" \
          --out "$CK_OUT" >/dev/null 2>>"$LOG" || CK_RC=$?
        { IFS= read -r CK_SUM < "$CK_OUT"; } 2>/dev/null || true
        CK_SUM=${CK_SUM#CALLERS: }
        if [ "$CK_RC" = 0 ] && [[ "$CK_SUM" =~ noreason=([0-9]+)\ gone=([0-9]+) ]]; then
          CK_N=$(( BASH_REMATCH[1] + BASH_REMATCH[2] ))
          if [ "$CK_N" = 0 ]; then
            TRAIN_REBIND=1
            echo "$(STAMP) [$PROJECT] $PR caller check: $CK_SUM — ${TRAIN_NOBIND:-the approval carries over}" >> "$LOG"
          else
            CK_IFS=$(awk -F'\t' '$1 == "CALLER" && $4 == "left alone" && ($5 == "no reason in the plan" || $5 ~ /^definition gone/) && !s[$2]++ { o = o (n++ ? "," : "") $2 } END { print o }' "$CK_OUT" 2>/dev/null) || CK_IFS=""
            CK_WHY="$CK_SUM on ${CK_IFS:-an unnamed interface}"
          fi
        else
          CK_WHY="could-not-run (rc=$CK_RC${CK_SUM:+: $CK_SUM})"
        fi
      fi
    fi
    [ -z "$CK_WHY" ] || echo "$(STAMP) [$PROJECT] $PR caller check: $CK_WHY — the approval will NOT be rebound" >> "$LOG"
    [ -z "$TRAIN_NOBIND" ] || TRAIN_REBIND=0
    # <<< caller check (BH-6718)
    # The ticket's hold is re-read at the push, and the lease is the head this
    # rebase began from (BH-2504) — never a bare --force-with-lease, whose
    # expected value is whatever the last fetch happened to see.
    # shellcheck source=bin/lib/hold-push.sh
    . "$(dirname "${BASH_SOURCE[0]}")/lib/hold-push.sh" 2>/dev/null || . "$H/bin/lib/hold-push.sh"
    HOLD_PUSH_LOG="$LOG" hold_push "$PROJECT" - "$WT" origin HEAD "$BR" "$TRAIN_LEASE" 2>/dev/null \
      || { echo "$(STAMP) [$PROJECT] $PR rebased + verified but NOT pushed (a HOLD on the ticket, an unreadable hold, or the branch moved) — left as it was" >> "$LOG"; exit 0; }
    # >>> head-bound approval
    # SDLC item 1: the sweep is head-bound now, so a train that pushes a NEW
    # head without moving the approval onto it would hand the sweep a mismatch
    # on every PR it touches — a park and a hand merge each time, which is
    # exactly the starvation class this train was built to kill. This rebase is
    # mechanical work on the tree a reviewer already read: union-resolved to two
    # deterministic conflict classes only, typechecked against main's own
    # baseline, unit-tested. So it rebinds, the same way bin/run-build.sh
    # carries its own pre-PR rebase forward and bin/merge-queue.sh its own.
    #
    # REBINDS, NEVER CLAIMS: both writes only move a sha that already exists.
    # A record or a ledger row that made no head-bound claim keeps making none
    # (job_verdict_rebind returns 2 and writes nothing), so a train run cannot
    # turn a pre-item-1 build into a gated one.
    NEWSHA=$(git rev-parse HEAD)
    if [ "${TRAIN_REBIND:-1}" = 1 ]; then
      if [ -s "$D/reviewed-sha" ]; then echo "$NEWSHA" > "$D/reviewed-sha"; fi
      if type job_verdict_rebind >/dev/null 2>&1; then
        if job_verdict_rebind "$PR" "$NEWSHA" >/dev/null 2>&1; then
          echo "$(STAMP) [$PROJECT] $PR approval rebound to the rebased head $NEWSHA" >> "$LOG"
        fi
      fi
    else
      # BH-6718: the caller check above did not pass, or no sha was recorded
      # (TRAIN_NOBIND). Neither write runs: with a recorded sha the sweep sees a
      # head nobody reviewed and holds it. A found caller asks the
      # lead for a review of THIS head (pushed above, so the lead can read it).
      echo "$(STAMP) [$PROJECT] $PR approval NOT rebound to $NEWSHA (${TRAIN_NOBIND:-caller check})" >> "$LOG"
      if [ "${CK_N:-0}" -gt 0 ]; then
        CK_SLUG=${PR#https://github.com/}; CK_SLUG=${CK_SLUG%/pull/*}; LV_RC=0
        "$H/bin/lead-verdict.sh" request "$CK_SLUG" "${PR##*/}" "$NEWSHA" \
          --notes "rebase-train: caller check found $CK_N callers (${CK_IFS:-unnamed})" >/dev/null 2>>"$LOG" || LV_RC=$?
        if [ "$LV_RC" = 0 ]; then
          echo "$(STAMP) [$PROJECT] $PR lead review requested on ${NEWSHA:0:12}" >> "$LOG"
        else
          echo "$(STAMP) [$PROJECT] $PR lead review request failed (rc=$LV_RC) — the sweep holds the PR until a review binds ${NEWSHA:0:12}" >> "$LOG"
        fi
      fi
    fi
    # <<< head-bound approval
    # >>> train final line (BH-6718)
    if [ "${TRAIN_REBIND:-1}" = 1 ]; then
      echo "$(STAMP) [$PROJECT] $PR rebased + verified + pushed — sweep takes it next tick" >> "$LOG"
    elif [ -n "${TRAIN_NOBIND:-}" ]; then
      echo "$(STAMP) [$PROJECT] $PR rebased + verified + pushed — nothing to rebind, $TRAIN_NOBIND" >> "$LOG"
    else
      echo "$(STAMP) [$PROJECT] $PR rebased + verified + pushed — NOT rebound, the sweep waits for a review of the new head" >> "$LOG"
    fi
    # <<< train final line
  )
  # A bare call: under `||` or `if` bash would ignore the set -e in train_one.
  ptr_nohooks train_one; TRC=$?
  git -C "$REPO" worktree remove --force "$WT" 2>/dev/null || true
  [ "$TRC" = 75 ] || BUDGET=$((BUDGET-1))
done
exit 0
