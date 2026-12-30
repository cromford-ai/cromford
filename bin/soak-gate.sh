#!/bin/bash
# bin/soak-gate.sh — the new-test soak gate (BH-11757, tracer BH-11759).
#
# A PR that adds or changes a test file runs each such file many times, in
# sequence and in parallel, so a flaky new test is red on its own PR and not
# on a later merge-queue batch.
#
# Usage: bin/soak-gate.sh --base <ref> [--project <p>]
#   Run from inside the repo. The range is the PR's own changes:
#   merge base of <ref> and HEAD .. HEAD (three-dot).
#
# The soak over several CI jobs (BH-12035); none of these flags = the whole soak:
#   --plan --out <file>   select, run no suite, append state=planned|none, n=
#                         (groups), count= (suites) and groups= (JSON list) to
#                         <file>. n is the smaller of the suite count and the
#                         row ci.soak.jobs.
#   --group <i>/<n> --expect-count <c>   soak group i only. rc 1 when this
#                         checkout does not select <c> suites.
#   --judge <plan result> <state> <n> <soak result>   the fan-in: rc 0 or 1.
#
# Exit: 0 all pass (or the knob is off, or no test file changed)
#       1 any miss
#       2 could-not-run
#
# Output: one `soak:` line per decision. `soak: could-not-run (<why>)` is never
# a pass.
#
# Selection (BH-11759 T2): a path the diff added (A), modified (M) or renamed
# to (R, the new path) that matches one of
#   tests/*.sh  tests/mc/*.sh  tests/**/*.test.js  tests/**/*.test.ts
#   worker/jobs/test/*.test.js  console-ui/**/*.test.js
# A deleted test, tests/lib/*, tests/fixtures/**, any *.md and a mode-only
# change (status M with the same blob sha) are not selected.
set -uo pipefail
# The gate's own dir, resolved before the cd to the repo root below.
SELF_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
ROOT=$(cd "$SELF_DIR/.." && pwd)
# The default project is the harness's own, named from HARNESS_REPO (its
# default lives in the deployment defaults home), never a literal (BH-11432).
# shellcheck source=bin/lib/deployment.sh
. "${HARNESS_DEPLOYMENT_FILE-$SELF_DIR/lib/deployment.sh}" 2>/dev/null \
  || { echo "soak: could-not-run (cannot load bin/lib/deployment.sh)"; exit 2; }
SOAK_SELF_PROJECT="${HARNESS_REPO##*/}"

# shellcheck source=bin/lib/soak-groups.sh
. "$SELF_DIR/lib/soak-groups.sh" 2>/dev/null \
  || { echo "soak: could-not-run (cannot load bin/lib/soak-groups.sh)"; exit 2; }
if [ "${1:-}" = --judge ]; then
  shift; soak_judge "$@"; exit
fi

BASE=""
MODE=whole; OUT_FILE=""; GROUP=""; EXPECT=""
PROJECT_NAME="${PROJECT:-$SOAK_SELF_PROJECT}"
while [ $# -gt 0 ]; do
  case "$1" in
    --base)    BASE="${2:-}"; shift 2 || shift ;;
    --base=*)  BASE="${1#--base=}"; shift ;;
    --project) PROJECT_NAME="${2:-}"; shift 2 || shift ;;
    --project=*) PROJECT_NAME="${1#--project=}"; shift ;;
    --plan)    MODE=plan; shift ;;
    --out)     OUT_FILE="${2:-}"; shift 2 || shift ;;
    --group)   MODE=group; GROUP="${2:-}"; shift 2 || shift ;;
    --expect-count) EXPECT="${2:-}"; shift 2 || shift ;;
    -h|--help) sed -n '2,33p' "$0"; exit 0 ;;
    *) echo "soak: could-not-run (unknown argument $1)"; exit 2 ;;
  esac
done
[ -n "$BASE" ] || { echo "soak: could-not-run (--base <ref> is required)"; exit 2; }
if [ "$MODE" = plan ] && ! { [ -n "$OUT_FILE" ] && : >> "$OUT_FILE"; } 2>/dev/null; then
  echo "soak: could-not-run (--plan needs a writable --out <file>)"; exit 2
fi
if [ "$MODE" = group ]; then
  if ! [[ "$GROUP" =~ ^([1-9][0-9]*)/([1-9][0-9]*)$ ]] || [ "${BASH_REMATCH[1]}" -gt "${BASH_REMATCH[2]}" ]; then
    echo "soak: could-not-run (--group wants <i>/<n>, got '$GROUP')"; exit 2
  fi
  GROUP_I="${BASH_REMATCH[1]}"; GROUP_N="${BASH_REMATCH[2]}"
fi

# soak_plan_out <state> <n> <count> — the plan's output lines.
soak_plan_out() {
  printf 'state=%s\nn=%s\ncount=%s\ngroups=%s\n' "$1" "$2" "$3" "$(soak_groups_json "$2")" >> "$OUT_FILE" \
    || { echo "soak: could-not-run (cannot write $OUT_FILE)"; exit 2; }
}

REPO=$(git rev-parse --show-toplevel 2>/dev/null) \
  || { echo "soak: could-not-run (not inside a git repo)"; exit 2; }
cd "$REPO" || { echo "soak: could-not-run (cannot enter $REPO)"; exit 2; }

git rev-parse --verify --quiet "${BASE}^{commit}" >/dev/null \
  || { echo "soak: could-not-run (base $BASE not found)"; exit 2; }
git merge-base "$BASE" HEAD >/dev/null 2>&1 \
  || { echo "soak: could-not-run (no merge base of $BASE and HEAD)"; exit 2; }

# soak_is_test <path> — rc 0 when the path is a test file the gate soaks.
soak_is_test() {
  local p="$1"
  case "$p" in
    *.md) return 1 ;;
    tests/lib/*|tests/fixtures/*) return 1 ;;
  esac
  case "$p" in
    tests/mc/*.sh)  [[ "${p#tests/mc/}" != */* ]] ;;
    tests/*.sh)     [[ "${p#tests/}" != */* ]] ;;
    tests/*.test.js|tests/*.test.ts) return 0 ;;
    worker/jobs/test/*.test.js) [[ "${p#worker/jobs/test/}" != */* ]] ;;
    console-ui/*.test.js) return 0 ;;
    *) return 1 ;;
  esac
}

# soak_select <base> — print one selected path per line, in diff order.
# --raw -z records: ":<om> <nm> <osha> <nsha> <status>" NUL <path> NUL, and a
# rename carries two paths (old, new). --no-abbrev keeps the full blob shas.
soak_select() {
  local meta path old_path status osha nsha
  while IFS= read -r -d '' meta; do
    meta="${meta#:}"
    # shellcheck disable=SC2086 # field split of the fixed raw header on purpose
    set -- $meta
    osha="$3"; nsha="$4"; status="$5"
    case "$status" in
      R*|C*) IFS= read -r -d '' old_path || break
             IFS= read -r -d '' path || break ;;
      *)     IFS= read -r -d '' path || break ;;
    esac
    case "$status" in
      A|R*) ;;
      M) [ "$osha" = "$nsha" ] && continue ;;   # mode-only change
      *) continue ;;
    esac
    soak_is_test "$path" && printf '%s\n' "$path"
  done < <(git diff --raw -z -M --no-abbrev --diff-filter=AMR "${BASE}...HEAD")
}

SELECTED=()
while IFS= read -r f; do
  [ -n "$f" ] && SELECTED+=("$f")
done < <(soak_select)

# A group soaks a part of the list the plan counted. Another list here would
# leave a suite out with no red anywhere, so it is a failure, not a warning.
if [ "$MODE" = group ] && [ "${#SELECTED[@]}" != "$EXPECT" ]; then
  echo "soak: plan mismatch (${#SELECTED[@]} selected here, ${EXPECT:-no count} in the plan)"
  exit 1
fi

if [ "${#SELECTED[@]}" -eq 0 ]; then
  echo "soak: no new or changed test files"
  [ "$MODE" = plan ] && soak_plan_out none 0 0
  exit 0
fi

# Knobs (BH-11759 T3), settings rows read through the jobs client's
# setting-get verb (the bin/test-impact-gate.sh topred pattern). rc 0 = the
# row's value, rc 2 = no row; any other rc, a bad value or no client means the
# code fallback. Under HARNESS_TEST_SANDBOX=1 the only client is
# SOAK_GATE_JOBS_CLIENT, so a test never calls the real jobs API.
H="${HARNESS:-${H:-/root/harness}}"
SOAK_JC=""
if [ "${HARNESS_TEST_SANDBOX:-}" = 1 ]; then
  SOAK_JC="${SOAK_GATE_JOBS_CLIENT:-}"
elif [ -x "$H/bin/jobs-client.sh" ]; then SOAK_JC="$H/bin/jobs-client.sh"
elif [ -x "$ROOT/bin/jobs-client.sh" ]; then SOAK_JC="$ROOT/bin/jobs-client.sh"
fi
[ -n "$SOAK_JC" ] && [ -x "$SOAK_JC" ] || SOAK_JC=""

# soak_knob <key> — print the row's value and return 0, or return 1 (no
# client, no row, unreadable). The caller validates the value.
soak_knob() {
  local v
  [ -n "$SOAK_JC" ] || return 1
  v=$("$SOAK_JC" setting-get "$1" 2>/dev/null) || return 1
  v=$(printf '%s' "$v" | tr -d '[:space:]')
  printf '%s' "$v"
}

# ci.soak.enabled.<project>: fallback 1 for the harness's own project (mirror of its
# seeded row; PR-path CI has no jobs token), 0 for every other project.
ENABLED_KEY="ci.soak.enabled.$PROJECT_NAME"
ENABLED_SRC=""
if v=$(soak_knob "$ENABLED_KEY") && { [ "$v" = 0 ] || [ "$v" = 1 ]; }; then
  ENABLED="$v"
else
  ENABLED=0; [ "$PROJECT_NAME" = "$SOAK_SELF_PROJECT" ] && ENABLED=1   # fallback of row ci.soak.enabled.<project>
  ENABLED_SRC=", fallback"
fi
if [ "$ENABLED" = 0 ]; then
  echo "soak: off ($ENABLED_KEY=0$ENABLED_SRC)"
  [ "$MODE" = plan ] && soak_plan_out none 0 0
  exit 0
fi

if [ "$MODE" = plan ]; then
  # ci.soak.jobs: integer 1..99, else fallback 6 (row ci.soak.jobs).
  if v=$(soak_knob ci.soak.jobs) && [[ "$v" =~ ^[1-9][0-9]?$ ]]; then SOAK_JOBS="$v"; JOBS_SRC=row
  else SOAK_JOBS=6; JOBS_SRC=fallback; fi
  n=$(soak_group_count "${#SELECTED[@]}" "$SOAK_JOBS")
  line="soak: plan ${#SELECTED[@]} suite(s) in $n group(s), jobs=$SOAK_JOBS source=$JOBS_SRC."
  for ((g = 1; g <= n; g++)); do
    line="$line group $g:"
    for k in "${!SELECTED[@]}"; do soak_in_group "$k" "$g" "$n" && line="$line ${SELECTED[k]}"; done
    line="$line;"
  done
  echo "$line"
  soak_plan_out planned "$n" "${#SELECTED[@]}"
  exit 0
fi
if [ "$MODE" = group ]; then
  MINE=()
  for k in "${!SELECTED[@]}"; do soak_in_group "$k" "$GROUP_I" "$GROUP_N" && MINE+=("${SELECTED[k]}"); done
  SELECTED=(${MINE[@]+"${MINE[@]}"})
  echo "soak: group $GROUP_I/$GROUP_N, ${#SELECTED[@]} of $EXPECT suite(s)"
fi

KNOB_SRC=row
# ci.soak.runs: integer >= 1, else fallback 5 (row ci.soak.runs).
if v=$(soak_knob ci.soak.runs) && [[ "$v" =~ ^[1-9][0-9]*$ ]]; then SOAK_RUNS="$v"
else SOAK_RUNS=5; KNOB_SRC=fallback; fi
# ci.soak.parallel: integer >= 0, else fallback 2 (row ci.soak.parallel).
if v=$(soak_knob ci.soak.parallel) && [[ "$v" =~ ^(0|[1-9][0-9]*)$ ]]; then SOAK_PARALLEL="$v"
else SOAK_PARALLEL=2; KNOB_SRC=fallback; fi
echo "soak: knobs runs=$SOAK_RUNS parallel=$SOAK_PARALLEL source=$KNOB_SRC" >&2

# soak_pkg_dir <path> — the dir a node test runs from: its package dir.
soak_pkg_dir() {
  case "$1" in
    worker/jobs/*) echo worker/jobs ;;
    console-ui/*)  echo console-ui ;;
    *)             echo . ;;
  esac
}

# soak_pkg_ready <dir> — rc 0 when a node test can run in <dir>: no
# package.json, a package.json with no dependencies, or node_modules present.
soak_pkg_ready() {
  local d="$1"
  [ -f "$d/package.json" ] || return 0
  [ -d "$d/node_modules" ] && return 0
  jq -e '((.dependencies // {}) + (.devDependencies // {})) | length == 0' \
    "$d/package.json" >/dev/null 2>&1
}

CNR=()   # could-not-run reasons
RUN=()   # files the runner will soak
for f in ${SELECTED[@]+"${SELECTED[@]}"}; do
  case "$f" in
    *.test.js|*.test.ts)
      d=$(soak_pkg_dir "$f")
      if ! soak_pkg_ready "$d"; then
        echo "soak: could-not-run (no node_modules in $d) $f"
        CNR+=("no node_modules in $d")
        continue
      fi ;;
  esac
  echo "soak: selected $f"
  RUN+=("$f")
done

# ---- the runner (BH-11759 T4) ----
# Each file in RUN runs $SOAK_RUNS times in sequence, then $SOAK_PARALLEL
# copies start together. m = runs + parallel. Each run goes through sgp_run
# (bin/lib/suite-progress.sh, kind impact): no progress for the stall window
# (row run_build.verify.suite_stall_s) stops it as rc 124, could-not-run. There
# is no total-time limit (BH-11582). After a stall the file's remaining runs
# are not started: they would stall the same way.
# Progress: one `done <file> run <i>` line per finished run, appended to the
# HARNESS_SUITE_PROGRESS_FILE this gate was given (sgp_run gives each run its
# own side file, so the gate's value is kept here first).
SOAK_PROGRESS="${HARNESS_SUITE_PROGRESS_FILE:-}"
for lib in suite-progress.sh soak-static.sh; do
  # shellcheck source=/dev/null
  . "$SELF_DIR/lib/$lib" 2>/dev/null \
    || { echo "soak: could-not-run (cannot load bin/lib/$lib)"; exit 2; }
done
command -v sgp_run >/dev/null 2>&1 && command -v soak_static_check >/dev/null 2>&1 \
  || { echo "soak: could-not-run (sgp_run or soak_static_check not defined)"; exit 2; }
# sgp_run reads the stall rows through setting_get when it exists: give it the
# same jobs client as the soak knobs (none under the sandbox but the fake).
if [ -n "$SOAK_JC" ] && ! command -v setting_get >/dev/null 2>&1; then
  setting_get() { soak_knob "$1"; }
fi
export PROJECT="$PROJECT_NAME"

SOAK_TMP=$(mktemp -d "${TMPDIR:-/tmp}/soak-gate.XXXXXX") \
  || { echo "soak: could-not-run (mktemp -d failed)"; exit 2; }
trap 'rm -rf "$SOAK_TMP"' EXIT

# soak_one <file> <i> <outdir> — one run of <file>; writes <outdir>/run<i>.rc
# and, on a stall, <outdir>/run<i>.stall. Output in <outdir>/run<i>.out.
soak_one() {
  local f="$1" i="$2" od="$3" d rel rc
  case "$f" in
    *.test.js|*.test.ts)
      d=$(soak_pkg_dir "$f"); rel="${f#"$d"/}"
      ( cd "$REPO/$d" && sgp_run "$od/run$i.out" impact "" node --test "$rel"
        rc=$?; [ -n "$SGP_STALL" ] && printf '%s\n' "$SGP_STALL" > "$od/run$i.stall"; exit "$rc" ) ;;
    *)
      ( cd "$REPO" && sgp_run "$od/run$i.out" impact "" bash "$f"
        rc=$?; [ -n "$SGP_STALL" ] && printf '%s\n' "$SGP_STALL" > "$od/run$i.stall"; exit "$rc" ) ;;
  esac
  rc=$?
  echo "$rc" > "$od/run$i.rc"
  [ -n "$SOAK_PROGRESS" ] && printf 'done %s run %s\n' "$f" "$i" >> "$SOAK_PROGRESS"
  return 0
}

MISS=0
M=$((SOAK_RUNS + SOAK_PARALLEL))
k=0
for f in ${RUN[@]+"${RUN[@]}"}; do
  k=$((k + 1))
  if ! soak_static_check "$f" "$BASE"; then
    echo "soak: static check failed $f"
    MISS=1
    continue
  fi
  od="$SOAK_TMP/$k"; mkdir -p "$od"
  stalled=""
  i=0
  while [ "$i" -lt "$SOAK_RUNS" ]; do
    i=$((i + 1))
    soak_one "$f" "$i" "$od"
    [ -e "$od/run$i.stall" ] && { stalled="$i"; break; }
  done
  if [ -z "$stalled" ] && [ "$SOAK_PARALLEL" -gt 0 ]; then
    pids=()
    while [ "$i" -lt "$M" ]; do
      i=$((i + 1))
      soak_one "$f" "$i" "$od" &
      pids+=("$!")
    done
    wait "${pids[@]}"
    for j in $(seq $((SOAK_RUNS + 1)) "$M"); do
      [ -e "$od/run$j.stall" ] && { stalled="$j"; break; }
    done
  fi
  # Count: a run passed only with rc 0 and no stall record.
  n=0; first_fail=""
  for j in $(seq 1 "$M"); do
    [ -e "$od/run$j.rc" ] || continue
    [ -e "$od/run$j.stall" ] && continue
    if [ "$(cat "$od/run$j.rc")" = 0 ]; then n=$((n + 1))
    elif [ -z "$first_fail" ]; then first_fail="$j"; fi
  done
  if [ -n "$first_fail" ]; then
    echo "soak: $n/$M passed $f"
    echo "soak: first failing run $first_fail of $f, last 20 lines:"
    tail -n 20 "$od/run$first_fail.out" 2>/dev/null | sed 's/^/  | /'
    MISS=1
  elif [ -n "$stalled" ]; then
    echo "soak: could-not-run (run $stalled stalled) $f"
    sed 's/^/  /' "$od/run$stalled.stall"
    CNR+=("run $stalled of $f stalled")
  else
    echo "soak: $n/$M passed $f"
  fi
done

# A miss wins over could-not-run.
if [ "$MISS" = 1 ]; then exit 1; fi
if [ "${#CNR[@]}" -gt 0 ]; then
  echo "soak: could-not-run (${#CNR[@]} file(s): ${CNR[0]}$( [ "${#CNR[@]}" -gt 1 ] && echo ', ...'))"
  exit 2
fi
exit 0
