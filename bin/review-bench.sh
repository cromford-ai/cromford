#!/bin/bash
# bin/review-bench.sh --model <id>[@claude] [--model ...] --lane <review lane>
#                     [--case <name> ...] [--dry-run] [--list] [--fresh]
#
# REVIEW BENCH (BH-10223, the BH-10210.0 tracer). Runs each selected review case
# (catalog/fixtures/review-bench/<case>/) against each --model on one review
# --lane, grades the answer with the case's judge.sh, and appends the run to
# state/review-bench/<UTC date>.json. Every cell is ONE no-tools agent-call.sh
# call on stage `reviewbench`, unless the cell ledger already holds the same
# fingerprint (model, runner, lane, prompt bytes); --fresh buys it again.
#
# No model and no lane is defaulted. A --model with no @runner runs on claude,
# the one runner with a verified no-tools flag; any other runner is refused.
# Contract: catalog/fixtures/review-bench/README.md.
#
# Exit: 0 = run done (null verdicts allowed), --list or --dry-run done;
#       2 = refused or could not run (nothing called, nothing written);
#       4 = the lane is off (flags/lane-off-review-bench or flags/all-off);
#       other = rb_post_results' rc (the state file is already written).
set -uo pipefail
EVAL_STAGE="reviewbench"   # agent-call.sh stage + lane in catalog/context-budgets.d/9990-review-bench.json
# Names the registry lane (catalog/lanes.d/review-bench.json) whose LLM knobs llm-gate.sh reads.
export AGENT_CALL_LANE=review-bench
SELF=$(cd "$(dirname "$0")" && pwd)
HARNESS="${HARNESS:-/root/harness}"
. "$SELF/lib/env-path.sh" 2>/dev/null || harness_env_dir() { printf '%s\n' "${1:-$HARNESS}/env"; }
HENV_REAL=$(harness_env_dir "$HARNESS")

usage() { sed -n '2,3p' "$0" >&2; exit 2; }
rb_die() { echo "review-bench: $*" >&2; exit 2; }

MODELS=(); LANE=""; CASES=(); DRY=0; LIST=0; FRESH=0
while [ $# -gt 0 ]; do
  case "$1" in
    --model)   [ $# -ge 2 ] || rb_die "--model needs a value"; MODELS+=("$2"); shift 2 ;;
    --lane)    [ $# -ge 2 ] || rb_die "--lane needs a value"; LANE="$2"; shift 2 ;;
    --case)    [ $# -ge 2 ] || rb_die "--case needs a value"; CASES+=("$2"); shift 2 ;;
    --dry-run) DRY=1; shift ;;
    --list)    LIST=1; shift ;;
    --fresh)   FRESH=1; shift ;;
    -h|--help) usage ;;
    *)         echo "review-bench: unknown argument: $1" >&2; usage ;;
  esac
done

# ---- the lane gate. The lane-off flag answers rc 4 here, before anything else
# runs; lane_gate_or_exit below is the registry's gate line (factory stop, load
# shed, liveness). The lib beside this script is the fallback.
. "$HARNESS/bin/lib/lane-gate.sh" 2>/dev/null || . "$SELF/lib/lane-gate.sh" 2>/dev/null || true
if command -v lane_paused >/dev/null 2>&1 && lane_paused review-bench; then
  echo "review-bench: lane off (${LANE_PAUSED_WHY:-lane-off-review-bench})"
  exit 4
fi
command -v lane_gate_or_exit >/dev/null 2>&1 && lane_gate_or_exit review-bench
command -v lane_env_apply    >/dev/null 2>&1 && lane_env_apply    review-bench

command -v jq >/dev/null 2>&1 || rb_die "jq is required (case metadata is JSON)"

# ---- fixtures: the knob, the deployed harness, the checkout, this script's own tree
pick_dir() { for d in "$@"; do [ -n "$d" ] && [ -d "$d" ] && { printf '%s' "$d"; return 0; }; done; return 1; }
FIX=$(pick_dir "${REVIEW_BENCH_FIXTURES:-}" "$HARNESS/catalog/fixtures/review-bench" \
               /root/harness-checkout/catalog/fixtures/review-bench "$SELF/../catalog/fixtures/review-bench") \
  || rb_die "no review-bench cases: no fixture root found (set REVIEW_BENCH_FIXTURES)"

# ---- the judge lib and the 4 seams, sourced by name in the loop below:
#      review-bench-judge.sh review-bench-prompt.sh review-bench-cells.sh review-bench-ledger.sh review-bench-post.sh trap-eval-cells.sh
for lib in review-bench-judge review-bench-prompt review-bench-cells review-bench-ledger review-bench-post trap-eval-cells; do
  # shellcheck disable=SC1090
  . "$SELF/lib/$lib.sh" || rb_die "cannot source $SELF/lib/$lib.sh"
done

# ---- case selection: sample-*, defect-*, clean-* dirs with a meta.json, sorted
SEL=()
if [ ${#CASES[@]} -eq 0 ]; then
  for meta in "$FIX"/*/meta.json; do
    [ -f "$meta" ] || continue
    d=$(dirname "$meta")
    case "$(basename "$d")" in sample-*|defect-*|clean-*) SEL+=("$d") ;; esac
  done
else
  for c in "${CASES[@]}"; do
    case "$c" in sample-*|defect-*|clean-*) ;; *) rb_die "unknown --case: $c (not a sample-, defect- or clean- case)" ;; esac
    [ -d "$FIX/$c" ] || rb_die "unknown --case: $c (no such dir under $FIX)"
    SEL+=("$FIX/$c")
  done
fi
[ ${#SEL[@]} -gt 0 ] || rb_die "no review-bench cases under $FIX"

meta_get() { jq -r "$2" "$1/meta.json" 2>/dev/null; }

if [ "$LIST" = 1 ]; then
  for d in "${SEL[@]}"; do
    printf '%s %s\n' "$(basename "$d")" "$(meta_get "$d" '[.kind, .class, .project] | map(. // "?" | tostring) | join(" ")')"
  done
  exit 0
fi

# ---- refusals, all before any call or state write
[ ${#MODELS[@]} -gt 0 ] || rb_die "--model is required (no model is defaulted)"
for m in "${MODELS[@]}"; do
  case "$m" in ""|@*|*@) rb_die "--model '$m' has no model id or runner" ;; esac
  r=claude; [ "${m%@*}" = "$m" ] || r=${m##*@}
  [ "$r" = claude ] || rb_die "runner $r cannot enforce no-tools; only claude"
done
[ -n "$LANE" ] || rb_die "--lane is required (no lane is defaulted)"
MISSING=0
for d in "${SEL[@]}"; do
  for f in judge.sh meta.json diff.patch ticket.md; do
    [ -f "$d/$f" ] || { echo "review-bench: case $(basename "$d") is missing $f" >&2; MISSING=1; }
  done
done
[ "$MISSING" = 0 ] || exit 2

# ---- one run at a time; a held lock is a refusal, never a wait
mkdir -p "$HARNESS/locks" || rb_die "cannot create $HARNESS/locks"
exec 9>"$HARNESS/locks/review-bench.lock" || rb_die "cannot open $HARNESS/locks/review-bench.lock"
flock -n 9 || rb_die "another review-bench run is active ($HARNESS/locks/review-bench.lock)"

RB_STATE="$HARNESS/state"
SFILE="$RB_STATE/review-bench/$(date -u +%Y-%m-%d).json"
# An unreadable result file is never overwritten, and is found before any spend.
if [ "$DRY" = 0 ] && [ -e "$SFILE" ] && ! jq -e '.runs | type == "array"' "$SFILE" >/dev/null 2>&1; then
  rb_die "state file $SFILE is unreadable; not overwritten, nothing called"
fi

# ---- the credential scrub: prompt-eval.sh's grade block, extracted rather than
# copied (one list, as bin/trap-eval.sh does), plus HARNESS_SECRET by name.
GRADE=$(mktemp "${TMPDIR:-/tmp}/review-bench-grade.XXXXXX") || rb_die "cannot create a temp file"
awk '/^# >>> prompt_eval_grade/{f=1;next} /^# <<< prompt_eval_grade/{exit} f' "$SELF/prompt-eval.sh" > "$GRADE" 2>/dev/null
# shellcheck disable=SC1090
{ [ -s "$GRADE" ] && . "$GRADE" && declare -F scrub_env_names >/dev/null; } \
  || { rm -f "$GRADE"; rb_die "cannot extract scrub_env_names from $SELF/prompt-eval.sh; refusing to run unscrubbed"; }
rm -f "$GRADE"
SCRUB=(-u HARNESS_SECRET)
while IFS= read -r v; do [ -n "$v" ] && [ "$v" != HARNESS_SECRET ] && SCRUB+=(-u "$v"); done < <(compgen -e | scrub_env_names | sort)

TS=$(date -u +%Y%m%dT%H%M%SZ)
RUN="$RB_STATE/review-bench/runs/$TS-$$"
mkdir -p "$RUN" || rb_die "cannot create $RUN"
: > "$RUN/cells.jsonl"
printf '%s\n' "${SCRUB[@]}" | grep -v '^-u$' > "$RUN/env-scrub.txt"

# HARNESS_ENV_DIR at an EMPTY scratch dir: agent-call sources jobs-client.sh,
# which would re-read the scrubbed HARNESS_SECRET from <env dir>/global.env.
# ACCOUNTS_DIR keeps the runner accounts reachable (runner credentials by design).
S=$(mktemp -d "${TMPDIR:-/tmp}/review-bench.XXXXXX") || rb_die "cannot create a scratch dir"
trap 'case "$S" in */review-bench.*) rm -rf "$S" ;; esac' EXIT
mkdir "$S/gh" "$S/env"; : > "$S/gitconfig"
ISO=(GH_CONFIG_DIR="$S/gh" GIT_CONFIG_GLOBAL="$S/gitconfig"
     HARNESS_ENV_DIR="$S/env" ACCOUNTS_DIR="${ACCOUNTS_DIR:-$HENV_REAL/accounts.d}")

AGENT_CALL="${REVIEW_BENCH_AGENT_CALL:-$SELF/agent-call.sh}"
CALL_TIMEOUT="${REVIEW_BENCH_CALL_TIMEOUT:-900}"     # knob lane.review-bench.review_bench_call_timeout
case "$CALL_TIMEOUT" in ''|*[!0-9]*) CALL_TIMEOUT=900 ;; esac
JUDGE_TIMEOUT="${REVIEW_BENCH_JUDGE_TIMEOUT:-60}"    # knob lane.review-bench.review_bench_judge_timeout
case "$JUDGE_TIMEOUT" in ''|*[!0-9]*) JUDGE_TIMEOUT=60 ;; esac

NPROMPT=0; CALLS=0; REUSED=0
for m in "${MODELS[@]}"; do
  model=${m%@*}; runner=claude
  [ "$model" = "$m" ] || runner=${m##*@}
  for d in "${SEL[@]}"; do
    cname=$(basename "$d")
    kind=$(meta_get "$d" '.kind // empty'); class=$(meta_get "$d" '.class // empty')
    cell="$RUN/$(printf '%s@%s--%s' "$model" "$runner" "$cname" | tr -c 'A-Za-z0-9._@-' _)"
    mkdir -p "$cell" || rb_die "cannot create $cell"
    rb_prompt "$LANE" "$d" "$cell/prompt.md" || rb_die "cannot compose the prompt for $cname"
    fp=$(rb_cell_fp "$model" "$runner" "$LANE" "$cell/prompt.md") || rb_die "cannot fingerprint $cname"
    NPROMPT=$((NPROMPT+1))
    if [ "$DRY" = 1 ]; then
      echo "DRY $cname $model@$runner prompt=$cell/prompt.md"
      continue
    fi
    reused=0; verdict=""; pass=""; cm=""; reason=""; store=0
    if [ "$FRESH" = 0 ] && prev=$(rb_ledger_get "$fp"); then
      reused=1; REUSED=$((REUSED+1))
      verdict=$(jq -r '.verdict // empty' <<<"$prev"); pass=$(jq -r 'if .pass == null then "" else (.pass | tostring) end' <<<"$prev")
      cm=$(jq -r '.class_match // empty' <<<"$prev"); reason=$(jq -r '.reason // empty' <<<"$prev")
    else
      tag="rb-${fp:0:12}"; out="$cell/out.txt"
      # Truncated before the call: "the runner produced nothing" can never be
      # satisfied by a file that was already there.
      : > "$out"
      env "${SCRUB[@]}" "${ISO[@]}" AGENT_CALL_NO_TOOLS=1 EVAL_STAGE="reviewbench" \
          RUNNER_REVIEWBENCH="$runner" RUNNER_REVIEWBENCH_FALLBACK= COST_KEY="$tag" HARNESS_TICKET="$tag" \
          "$AGENT_CALL" "$EVAL_STAGE" review-bench "$model" "$CALL_TIMEOUT" "$out" "@$cell/prompt.md" \
          > "$cell/call.log" 2>&1
      CALLS=$((CALLS+1))
      cls=$(trap_eval_classify "$out" "$HARNESS/logs/cost.csv" "$tag" "$runner")
      if [ "${cls%%:*}" = null ]; then
        # The call never ran: nothing billed, nothing stored, the next run calls again.
        reason="${cls#null:}"
      else
        ( cd "$d" && env "${SCRUB[@]}" "${ISO[@]}" REVIEW_BENCH_JUDGE_LIB="$SELF/lib/review-bench-judge.sh" \
            timeout "$JUDGE_TIMEOUT" bash judge.sh "$out" ) > "$cell/judge.out" 2>&1
        jrc=$?
        case "$jrc" in
          0) pass=true ;;
          1) pass=false ;;
          *) reason="judge error rc=$jrc" ;;
        esac
        if [ -n "$pass" ]; then
          jl=$(grep -E '^judge: verdict=' "$cell/judge.out" | tail -1)
          verdict=$(sed -nE 's/^judge: verdict=(approve|block) .*/\1/p' <<<"$jl")
          cm=$(sed -nE 's/.* class_match=([01])$/\1/p' <<<"$jl")
        fi
        # A billed call with no verdict is terminal: stored, so it is not bought again.
        store=1
      fi
    fi
    jq -nc --arg case "$cname" --arg kind "$kind" --arg class "$class" --arg model "$model" \
       --arg runner "$runner" --arg lane "$LANE" --arg verdict "$verdict" --arg pass "$pass" \
       --arg cm "$cm" --arg reason "$reason" --arg fp "$fp" --argjson reused "$reused" \
      '{case:$case, kind:$kind, class:$class, model:$model, runner:$runner, lane:$lane,
        verdict:(if $verdict == "" then null else $verdict end),
        pass:(if $pass == "" then null else ($pass == "true") end),
        class_match:(if $cm == "" then null else ($cm | tonumber) end),
        reason:$reason, fp:$fp, reused:$reused}' > "$cell/cell.json" || rb_die "cannot write $cell/cell.json"
    cat "$cell/cell.json" >> "$RUN/cells.jsonl"
    if [ "$store" = 1 ]; then
      rb_ledger_put "$fp" "$cell/cell.json" || echo "review-bench: could not store the ledger cell for $cname" >&2
    fi
  done
done

if [ "$DRY" = 1 ]; then
  echo "review-bench: dry run, 0 calls, $NPROMPT prompts in $RUN"
  exit 0
fi

SCORES=$(rb_score "$RUN/cells.jsonl") || rb_die "cannot score $RUN/cells.jsonl"
printf '%s\n' "$SCORES" > "$RUN/scores.json"

# ---- the daily result file: read-modify-write under the run lock, tmp + mv
mkdir -p "$(dirname "$SFILE")" || rb_die "cannot create $(dirname "$SFILE")"
if [ -e "$SFILE" ]; then
  jq -e '.runs | type == "array"' "$SFILE" >/dev/null 2>&1 || rb_die "state file $SFILE is unreadable; not overwritten (run kept in $RUN)"
  BASE="$SFILE"
else
  BASE="$S/base.json"
  jq -n --arg d "$(basename "$SFILE" .json)" '{date:$d, runs:[]}' > "$BASE" || rb_die "cannot write $BASE"
fi
TMP=$(mktemp "$SFILE.XXXXXX") || rb_die "cannot create a temp file beside $SFILE"
if ! jq --arg id "$TS-$$" --arg lane "$LANE" --argjson scores "$SCORES" --slurpfile cells "$RUN/cells.jsonl" \
     '.runs += [{run_id:$id, lane:$lane, dry_run:false, scores:$scores, cells:$cells}]' "$BASE" > "$TMP" \
   || ! mv -f "$TMP" "$SFILE"; then
  rm -f "$TMP"; rb_die "cannot write $SFILE (run kept in $RUN)"
fi

rb_report "$SCORES"
rb_criterion "$SCORES"
echo "review-bench: wrote $SFILE ($CALLS calls, $REUSED reused; run $RUN)"

rb_post_results "$SFILE"
exit $?
