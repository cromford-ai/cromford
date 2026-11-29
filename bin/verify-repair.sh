#!/bin/bash
# bin/verify-repair.sh — verify a repair with the tests it is tied to (BH-10204).
#
#   bin/verify-repair.sh [--repo DIR] [--base REF] [--build DIR] [--failed FILE]
#                        [--skip-typecheck] [--dry-run]
#
# A fix round runs this in place of `npm run build`. It runs the tied set:
#   - the test files the repair changed,
#   - the tests mapped from the source files it changed,
#   - the tests that failed on the earlier head (the failed list),
# plus the project's always set (static guards), and never the whole suite —
# unless the selector says the change needs it (an unmapped path, an empty
# tied set, an always-full path). The whole suite still runs in the queue.
#
#   --repo DIR     the checkout (default: the current directory).
#   --base REF     the commit the repair starts from. Default: <build>/repair-base.sha,
#                  else `git merge-base origin/main HEAD`.
#   --build DIR    the build dir; supplies repair-base.sha and failed-tests.txt.
#   --failed FILE  the failed list, one repo-relative test path per line.
#                  Default: <build>/failed-tests.txt when it is not empty.
#   --skip-typecheck  do not run `npm run typecheck` (the caller runs it).
#   --dry-run      print the plan; run nothing; exit 0.
#
# Uncommitted and untracked files count: the diff is taken to a commit object
# of the working tree (rt_tree_commit). No ref, no index and no file changes.
#
# Exit: 0 green; 1 red; 2 usage; 3 could not run (no test script, a timeout,
# a runner that could not start).
#
# Knobs (catalog/lanes.d/_lib.repair-tests.json): REPAIR_SELECT (0 = run
# `npm run build` as before BH-10204), VERIFY_REPAIR_TIMEOUT_S (the run budget).
# No eval: every path goes to the runner as one argv item.
set -u

SELF_DIR=$(cd "$(dirname "$0")" && pwd)
H=$(cd "$SELF_DIR/.." && pwd)
export HARNESS="${HARNESS:-$H}"

usage() { sed -n '2,29p' "$0" | sed 's/^# \{0,1\}//'; }
die2() { echo "verify-repair: $*" >&2; exit 2; }

REPO=. BASE="" BUILDD="" FAILED="" DRY=0 SKIPTC=0
while [ $# -gt 0 ]; do
  case "$1" in
    --repo)   [ $# -ge 2 ] || die2 "--repo needs a directory"; REPO=$2; shift ;;
    --base)   [ $# -ge 2 ] || die2 "--base needs a ref"; BASE=$2; shift ;;
    --build)  [ $# -ge 2 ] || die2 "--build needs a directory"; BUILDD=$2; shift ;;
    --failed) [ $# -ge 2 ] || die2 "--failed needs a file"; FAILED=$2; shift ;;
    --dry-run) DRY=1 ;;
    --skip-typecheck) SKIPTC=1 ;;
    -h|--help) usage; exit 0 ;;
    *) die2 "unknown argument '$1' (bin/verify-repair.sh --help)" ;;
  esac
  shift
done

# shellcheck source=bin/lib/repair-tests.sh
. "$SELF_DIR/lib/repair-tests.sh" || { echo "verify-repair: bin/lib/repair-tests.sh missing" >&2; exit 3; }

abs() { case "$1" in /*) printf '%s' "$1" ;; *) printf '%s/%s' "$PWD" "$1" ;; esac; }
[ -n "$BUILDD" ] && BUILDD=$(abs "$BUILDD")
[ -n "$FAILED" ] && FAILED=$(abs "$FAILED")
[ -d "$REPO" ] || die2 "'$REPO' is not a directory"
cd -- "$REPO" || die2 "cannot enter '$REPO'"
git rev-parse --is-inside-work-tree >/dev/null 2>&1 || die2 "'$REPO' is not a git work tree"

# ── the inputs ────────────────────────────────────────────────────────────────
if [ -z "$BASE" ] && [ -n "$BUILDD" ] && [ -s "$BUILDD/repair-base.sha" ]; then
  BASE=$(head -1 "$BUILDD/repair-base.sha" | tr -d '[:space:]')
fi
[ -n "$BASE" ] || BASE=$(git merge-base origin/main HEAD 2>/dev/null)
BASESHA=$(git rev-parse --verify --quiet "${BASE:-none}^{commit}" 2>/dev/null) || {
  echo "verify-repair: the base does not resolve (${BASE:-none}); pass --base"; echo "verify-repair: exit 3"; exit 3; }
if [ -z "$FAILED" ] && [ -n "$BUILDD" ] && [ -s "$BUILDD/failed-tests.txt" ]; then
  FAILED="$BUILDD/failed-tests.txt"
fi
NF=0; [ -n "$FAILED" ] && [ -r "$FAILED" ] && NF=$(grep -c . "$FAILED" 2>/dev/null)
echo "verify-repair: base ${BASESHA:0:12}, failed list $NF path(s)"

BUDGET=$(rt_knob VERIFY_REPAIR_TIMEOUT_S)
[[ "$BUDGET" =~ ^[0-9]{1,5}$ ]] && [ "$BUDGET" -ge 1 ] || { echo "verify-repair: VERIFY_REPAIR_TIMEOUT_S is not a number ('$BUDGET')"; echo "verify-repair: exit 3"; exit 3; }

# rc_word <rc> — 0 green, 1 red, 3 could not run.
rc_word() { case "$1" in 0) echo 0 ;; 124|125|126|127) echo 3 ;; *) echo 1 ;; esac; }
# worst <a> <b> — red beats could-not-run beats green.
worst() { if [ "$1" = 1 ] || [ "$2" = 1 ]; then echo 1; elif [ "$1" = 3 ] || [ "$2" = 3 ]; then echo 3; else echo 0; fi; }
finish() { echo "verify-repair: exit $1"; exit "$1"; }

script_of() { # script_of <name>... — the first script package.json declares
  local s
  for s in "$@"; do
    jq -e --arg s "$s" '(.scripts // {}) | has($s)' package.json >/dev/null 2>&1 && { echo "$s"; return 0; }
  done
  return 1
}
run_script() { # run_script <script> — the whole script, under the budget; sets RS
  timeout "$BUDGET" npm run "$1"; RS=$(rc_word $?)
}

# ── off: as before BH-10204 ───────────────────────────────────────────────────
if ! rt_on; then
  S=$(script_of build test:unit test) || { echo "verify-repair: off (REPAIR_SELECT=0) and no build or test script"; finish 3; }
  echo "verify-repair: off (REPAIR_SELECT=0): npm run $S, as before"
  [ "$DRY" = 1 ] && finish 0
  run_script "$S"; finish "$RS"
fi

# ── this harness: its own impact gate ─────────────────────────────────────────
if [ -x bin/test-impact-gate.sh ]; then
  echo "verify-repair: plan: bin/test-impact-gate.sh --base ${BASESHA:0:12} (this harness), then the failed suites it did not run"
  [ "$DRY" = 1 ] && finish 0
  out=$(mktemp) || finish 3
  bin/test-impact-gate.sh --base "$BASESHA" 2>&1 | tee "$out"; g=${PIPESTATUS[0]}
  case "$g" in 0) R=0 ;; 1) R=1 ;; *) R=3 ;; esac
  if [ -n "$FAILED" ] && [ -r "$FAILED" ]; then
    while IFS= read -r s; do
      case "$s" in tests/*.sh) ;; *) continue ;; esac
      case "/$s/" in */../*) continue ;; esac
      [ -f "$s" ] || continue
      grep -qF -- "$s" "$out" && continue
      echo "verify-repair: file $s (failed on the earlier head)"
      timeout "$BUDGET" bash "$s"; R=$(worst "$R" "$(rc_word $?)")
    done < "$FAILED"
  fi
  rm -f "$out"
  finish "$R"
fi

FULLS=$(script_of test:unit test) || { echo "verify-repair: no test or test:unit script in package.json"; finish 3; }

# ── the plan ──────────────────────────────────────────────────────────────────
FILES=(); PLAN_ALL=""
if [ -n "$BUILDD" ] && [ -e "$BUILDD/failed-tests.unknown" ]; then
  # The earlier red run named no failed test (a compile error, an unknown
  # reporter, a crash): its failure is unknown, so everything runs.
  PLAN_ALL="the earlier red run named no failed test"
elif ! rt_has_selector . HEAD; then
  # AT-7: a project with no selector and no map runs the whole suite, as today.
  PLAN_ALL="no selector or map in this project"
else
  HEADC=$(rt_tree_commit .) || { echo "verify-repair: could not snapshot the working tree"; finish 3; }
  rf=$(mktemp) && sel=$(mktemp) && err=$(mktemp) || finish 3
  SARGS=(. "$BASESHA" "$HEADC")
  [ -n "$FAILED" ] && [ -r "$FAILED" ] && SARGS+=(--failed "$FAILED")
  TEST_SELECT_REASON_FILE="$rf" "$SELF_DIR/lib/test-select.sh" "${SARGS[@]}" > "$sel" 2> "$err"; src=$?
  reason=$(head -1 "$rf" 2>/dev/null)
  if [ "$src" = 0 ] && [ -s "$sel" ]; then
    mapfile -t FILES < "$sel"
    REASON_SEL=${reason#selected * }
  else
    reason=${reason:-$(head -1 "$err" 2>/dev/null)}
    PLAN_ALL="${reason:-selector rc $src}"
    PLAN_ALL=${PLAN_ALL#FULL: }
  fi
  rm -f "$rf" "$sel" "$err"
fi

# E2E specs need a browser and a server: they are named and left to CI.
PWDIR=""
for c in playwright.config.ts playwright.config.js playwright.config.mjs playwright.config.cjs; do
  [ -f "$c" ] || continue
  PWDIR=$(sed -nE "s/.*testDir:[[:space:]]*['\"]\\.?\\/?([^'\"]+)['\"].*/\\1/p" "$c" | head -1)
  PWDIR=${PWDIR%/}
  break
done
is_e2e() {
  case "/$1" in */e2e/*) return 0 ;; esac
  [ -n "$PWDIR" ] && case "$1" in "$PWDIR"/*) return 0 ;; esac
  return 1
}
UNIT=(); E2E=()
for f in ${FILES[@]+"${FILES[@]}"}; do
  if is_e2e "$f"; then E2E+=("$f"); else UNIT+=("$f"); fi
done
if [ -z "$PLAN_ALL" ] && [ "${#UNIT[@]}" = 0 ]; then
  # A run never has 0 tests: a selection of E2E specs only runs the unit suite whole.
  PLAN_ALL="the selection holds only E2E specs (left to CI)"
fi

if [ -n "$PLAN_ALL" ]; then
  echo "verify-repair: plan all: $PLAN_ALL"
else
  echo "verify-repair: plan selected ${#UNIT[@]} test file(s): $REASON_SEL"
  for f in "${UNIT[@]}"; do echo "verify-repair: file $f"; done
fi
for f in ${E2E[@]+"${E2E[@]}"}; do echo "verify-repair: e2e spec left to CI: $f"; done
[ "$DRY" = 1 ] && finish 0

# ── the run ───────────────────────────────────────────────────────────────────
R=0
if [ "$SKIPTC" = 0 ] && TC=$(script_of typecheck); then
  echo "verify-repair: npm run $TC"
  timeout "$BUDGET" npm run "$TC"; R=$(rc_word $?)
fi
if [ -n "$PLAN_ALL" ]; then
  echo "verify-repair: npm run $FULLS (whole suite)"
  run_script "$FULLS"; R=$(worst "$R" "$RS")
else
  # shellcheck source=bin/lib/verify-run.sh
  . "$SELF_DIR/lib/verify-run.sh" || finish 3
  out=$(mktemp) || finish 3
  vr_run_files . "$out" "$BUDGET" "${UNIT[@]}" >/dev/null; v=$?
  cat "$out"; rm -f "$out"
  case "$v" in
    0) ;;
    1) R=$(worst "$R" 1) ;;
    *) echo "verify-repair: could not run the files: $VR_WHY"; R=$(worst "$R" 3) ;;
  esac
fi
finish "$R"
