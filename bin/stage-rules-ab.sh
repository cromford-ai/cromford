#!/bin/bash
# alert-writer: by-design — every ALERTS line goes through bin/alert-line.sh, once per marker file
# bin/stage-rules-ab.sh [--n N] [--dry-run] — the stage-rules A/B replay and
# report (BH-10909, slice C2 of BH-9048; docs/STAGE-RULES-AB.md).
#
# WHAT IT DOES. It replays the N newest recorded cromford builds (the plan
# call and the review call of each) in two arms on the same model per stage:
#   full   project label cromford-ab-full  — no rules.stage_render row,
#          so bin/lib/stage-rules.sh (C1) gives the full ~/.claude/CLAUDE.md;
#   stage  project label cromford-ab-stage — the seeded row
#          rules.stage_render.cromford-ab-stage.enabled = 1, so C1 gives
#          the stage render.
# The live row rules.stage_render.cromford.enabled is never read or
# written here. Each call proves its arm from $OUT.rules (C1's sr_record).
# It then decides KEEP, DROP or INCOMPLETE and posts report.md on #9048 ONE time.
#
# THE LEDGER: state/stage-rules-ab/<fp>.json, one file per call, tmp + mv.
#   fp = sha256(arm|stage|model|sha256(sanitized prompt)|checkout sha).
#   The row is written `running` with attempts+1 BEFORE the call. Outcomes:
#   ok, empty, arm-mismatch (billed, terminal), failed (billed, retried up to
#   STAGE_RULES_AB_MAX_ATTEMPTS), refused (agent-call rc 74-79 AND no billed row in
#   the call's own cost.csv: the attempt is handed back; an rc 74-79 after a
#   rung that billed is `failed`). The guard stage is the agent-call stage
#   (plan, review), so the call guard's per-fp ceiling binds each call.
#   A `running` row at start is a run that died inside a call: its attempt
#   stays counted, and its cost.csv is added to the row before the retry.
# THE COST of a call is read ONLY from its own sink: the out file is
#   state/stage-rules-ab/builds/<fp>/answer.txt, so agent-call tees that call's
#   rows to builds/<fp>/cost.csv. Summed by header name, never by position.
#   logs/cost.csv is never read.
# THE SAMPLE is frozen in state/stage-rules-ab/sample.tsv the first time N
#   usable builds exist, so a later tick does not drift onto newer builds.
#
# Exit codes: 0 a decision, a dry run, a held lock, a preflight miss, a short
#   sample, a posted or already-posted report; 1 a failed post (report.md kept,
#   retried next run) or no usable build at all; 2 usage; 75 no model route.
set -uo pipefail

# ── pure functions (the test suite sources this file for them) ───────────────

# sab_verdict <file> — the word of the LAST `VERDICT: <WORD>` line, or nothing.
sab_verdict() {
  sed -nE 's/^[[:space:]]*VERDICT:[[:space:]]*([A-Z_-]+).*$/\1/p' "$1" 2>/dev/null | tail -n 1
}
# sab_blocks <file> — every `[BLOCK <class>]` class, sorted, unique, one line.
sab_blocks() {
  grep -oE '\[BLOCK [a-z0-9-]+\]' "$1" 2>/dev/null | sed -E 's/^\[BLOCK ([a-z0-9-]+)\]$/\1/' \
    | LC_ALL=C sort -u | tr '\n' ' ' | sed 's/ $//'
}
# sab_last <file> <KEY> — the last `KEY: <word>` value (SIZE, KIND), or nothing.
sab_last() {
  sed -nE "s/^[[:space:]]*$2:[[:space:]]*([A-Za-z0-9_-]+).*\$/\\1/p" "$1" 2>/dev/null | tail -n 1
}
# sab_always <catalog> — column 1 of catalog/review-always-block.tsv.
sab_always() {
  awk -F'\t' '/^[[:space:]]*#/ || NF==0 {next} {print $1}' "$1" 2>/dev/null
}
# sab_tally <pairs.tsv> <always-catalog> — pairs: `<full answer>\t<stage answer>`
# per complete case (the review answers). Prints shell assignments:
#   AGREE=<n> COMPLETE=<n> MISSED="<classes>"
# Agreement: both verdicts non-empty and equal. A miss: an always-BLOCK class the
# full answer tagged and the stage answer did not.
sab_tally() {
  local pairs="$1" cat="$2" f s vf vs agree=0 complete=0 c always missed=""
  always=" $(sab_always "$cat" | tr '\n' ' ') "
  while IFS=$'\t' read -r f s; do
    [ -n "$f" ] || continue
    complete=$((complete+1))
    vf=$(sab_verdict "$f"); vs=$(sab_verdict "$s")
    [ -n "$vf" ] && [ "$vf" = "$vs" ] && agree=$((agree+1))
    for c in $(sab_blocks "$f"); do
      case "$always" in *" $c "*) ;; *) continue ;; esac
      case " $(sab_blocks "$s") " in *" $c "*) continue ;; esac
      case " $missed " in *" $c "*) ;; *) missed="${missed:+$missed }$c" ;; esac
    done
  done < "$pairs"
  printf 'AGREE=%d COMPLETE=%d MISSED="%s"\n' "$agree" "$complete" "$missed"
}
# sab_decide <n> <complete> <agree> <missed> <budget-stop> <mismatch> <min-agree>
sab_decide() {
  local n="$1" complete="$2" agree="$3" missed="$4" budget="$5" mismatch="$6" min="$7"
  if [ "$budget" = 1 ] || [ "$mismatch" = 1 ] || [ "$complete" -lt "$n" ] || [ "$complete" -le 0 ]; then
    echo INCOMPLETE; return 0
  fi
  if [ $((agree * 100)) -ge $((min * complete)) ] && [ -z "$missed" ]; then echo KEEP; else echo DROP; fi
}
# sab_cost <cost.csv> — "<tokens_in> <micro-usd>" summed by header name:
# tokens_in = input_toks + cache_read + cache_write. rc 1 when the file or its
# cost_usd column is missing.
sab_cost() {
  [ -r "$1" ] || return 1
  awk -F, 'NR==1 { for (i=1;i<=NF;i++) h[$i]=i; if (!("cost_usd" in h)) { bad=1; exit } ; next }
    { if ("input_toks" in h) t += $(h["input_toks"]); if ("cache_read" in h) t += $(h["cache_read"])
      if ("cache_write" in h) t += $(h["cache_write"]); c += $(h["cost_usd"]) }
    END { if (bad || NR == 0) exit 1; printf "%d %d\n", t, int(c * 1000000 + 0.5) }' "$1"
}
# sab_usd <micro> — dollars with 2 decimals.
sab_usd() { awk -v m="${1:-0}" 'BEGIN { printf "%.2f", m / 1000000 }'; }

# Sourced (the test suite): functions only.
[ "${BASH_SOURCE[0]}" = "$0" ] || return 0

# ── the lane ─────────────────────────────────────────────────────────────────
# BH-2303: every model call names this lane, so its LLM_* knobs bind it alone.
export AGENT_CALL_LANE=stage-rules-ab
export PYTHONDONTWRITEBYTECODE=1
HARNESS="${HARNESS:-/root/harness}"
if [ -r "$HARNESS/bin/lib/env-path.sh" ]; then
  # shellcheck source=bin/lib/env-path.sh
  . "$HARNESS/bin/lib/env-path.sh"
else
  harness_env_dir() { printf '%s\n' "${1:-$HARNESS}/env"; }
fi
HENV=$(harness_env_dir "$HARNESS")
set -a; . "$HENV/global.env" 2>/dev/null; set +a

# THE OFF SWITCH (BH-1132): flags/all-off, flags/lane-off-stage-rules-ab or the
# pause_flags row of that name stops the tick with exit 0.
# shellcheck disable=SC1091
. "${HARNESS}/bin/lib/lane-gate.sh" 2>/dev/null || true
command -v lane_gate_or_exit >/dev/null 2>&1 && lane_gate_or_exit stage-rules-ab
# THE KNOBS, below the env load (BH-1165): rows lane.stage-rules-ab.<knob>.
command -v lane_env_apply >/dev/null 2>&1 && lane_env_apply stage-rules-ab

# Code fallbacks. Each is the documented fallback of the registry row named
# beside it (catalog/lanes.d/stage-rules-ab.json).
N="${STAGE_RULES_AB_N:-20}"                         # lane.stage-rules-ab.stage_rules_ab_n
MAX_USD="${STAGE_RULES_AB_MAX_USD:-60}"             # lane.stage-rules-ab.stage_rules_ab_max_usd
MIN_AGREE="${STAGE_RULES_AB_MIN_AGREE:-90}"         # lane.stage-rules-ab.stage_rules_ab_min_agree
MAX_ATTEMPTS="${STAGE_RULES_AB_MAX_ATTEMPTS:-2}"    # lane.stage-rules-ab.stage_rules_ab_max_attempts
CALL_TIMEOUT_S="${STAGE_RULES_AB_CALL_TIMEOUT_S:-1800}"   # lane.stage-rules-ab.stage_rules_ab_call_timeout_s
FETCH_TIMEOUT_S="${STAGE_RULES_AB_FETCH_TIMEOUT_S:-120}"  # lane.stage-rules-ab.stage_rules_ab_fetch_timeout_s
REPORT_ISSUE="${STAGE_RULES_AB_REPORT_ISSUE:-9048}" # lane.stage-rules-ab.stage_rules_ab_report_issue

DRY=0
while [ $# -gt 0 ]; do
  case "$1" in
    --n) [ $# -ge 2 ] || { echo "stage-rules-ab: --n needs a number" >&2; exit 2; }; N="$2"; shift 2 ;;
    --dry-run) DRY=1; shift ;;
    -h|--help) awk 'NR > 2 { if ($0 !~ /^#/) exit; print }' "$0"; exit 0 ;;
    *) echo "stage-rules-ab: unexpected argument $1" >&2; exit 2 ;;
  esac
done
for _v in N MIN_AGREE MAX_ATTEMPTS CALL_TIMEOUT_S FETCH_TIMEOUT_S REPORT_ISSUE; do
  [[ "${!_v}" =~ ^[0-9]+$ ]] || { echo "stage-rules-ab: $_v must be a whole number, got '${!_v}'" >&2; exit 2; }
done
[[ "$MAX_USD" =~ ^[0-9]+(\.[0-9]+)?$ ]] || { echo "stage-rules-ab: MAX_USD must be a number, got '$MAX_USD'" >&2; exit 2; }
[ "$N" -ge 1 ] || { echo "stage-rules-ab: --n must be 1 or more" >&2; exit 2; }
MAX_MICRO=$(awk -v u="$MAX_USD" 'BEGIN { printf "%d", u * 1000000 + 0.5 }')

# The harness repo slug: bin/lib/deployment.sh (HARNESS_REPO), never a literal.
# shellcheck source=bin/lib/deployment.sh
. "$(dirname "$0")/lib/deployment.sh" || { echo "stage-rules-ab: bin/lib/deployment.sh is missing" >&2; exit 1; }
SLUG=$HARNESS_REPO
PROJECT=${HARNESS_REPO#*/}
LABEL_FULL="$PROJECT-ab-full"
LABEL_STAGE="$PROJECT-ab-stage"
REPO="${REPOS_ROOT:-/root/repos}/$PROJECT"
STATE="$HARNESS/state/stage-rules-ab"
LOG="$HARNESS/logs/stage-rules-ab.log"
RO_APPEND="Tools are read-only in this replay. Print the file you would write as your answer."
mkdir -p "$HARNESS/logs" "$HARNESS/locks" 2>/dev/null
# STAMP and log: the standard definitions (bin/lib/std/log.sh), from this
# script's own tree, so a scratch HARNESS in the tests needs no copy of it.
# shellcheck source=bin/lib/std/log.sh
. "$(dirname "$0")/lib/std/log.sh" || { echo "stage-rules-ab: bin/lib/std/log.sh is missing" >&2; exit 1; }
# tell <msg> — stdout in a dry run, else the lane log.
tell() { if [ "$DRY" = 1 ]; then printf '%s\n' "$*"; else log "stage-rules-ab: $*"; fi; }

# alert_once <slug> <text> — one ALERTS line per marker file, for the life of
# the ledger. The marker is written after the line.
alert_once() {
  local m="$STATE/alerted-$1"
  [ "$DRY" = 1 ] && return 0
  [ -e "$m" ] && return 0
  mkdir -p "$STATE"
  HARNESS="$HARNESS" "$HARNESS/bin/alert-line.sh" "[$PROJECT] stage-rules-ab: $2" >/dev/null 2>&1 || true
  date -u '+%Y-%m-%dT%H:%M:%SZ' > "$m"
}

# Dedupe, never a queue: a held lock means a run is in progress.
exec 9>"$HARNESS/locks/stage-rules-ab.lock"
flock -n 9 || { log "lock held, another run is in progress: exit 0"; exit 0; }

if [ -e "$STATE/report-posted" ]; then
  tell "report already posted ($(head -c 200 "$STATE/report-posted" | tr '\n' ' ')): 0 calls"
  [ "$DRY" = 1 ] && echo "planned calls: 0"
  exit 0
fi

# ── models: one per stage, the same in both arms ─────────────────────────────
MODEL_PLAN=""; MODEL_REVIEW=""
if [ -r "$HARNESS/bin/lib/lane-model.sh" ]; then
  # shellcheck source=bin/lib/lane-model.sh
  . "$HARNESS/bin/lib/lane-model.sh"
  MODEL_PLAN=$(lane_role_model build.plan "$PROJECT" 2>/dev/null) || MODEL_PLAN=""
  MODEL_REVIEW=$(lane_role_model build.review "$PROJECT" 2>/dev/null) || MODEL_REVIEW=""
fi
if [ -z "$MODEL_PLAN" ] || [ -z "$MODEL_REVIEW" ]; then
  tell "no model route for build.plan or build.review of $PROJECT: 0 calls, rc 75"
  exit 75
fi
tell "models: plan=$MODEL_PLAN review=$MODEL_REVIEW"

# ── preflight: the arm switch (C1) answers as each arm needs ─────────────────
PRE=ok
if [ -r "$HARNESS/bin/lib/stage-rules.sh" ]; then
  # shellcheck source=bin/lib/stage-rules.sh
  . "$HARNESS/bin/lib/stage-rules.sh"
fi
if ! command -v sr_resolve >/dev/null 2>&1; then
  PRE=no-resolver
else
  for _st in plan review; do
    SR_KIND=""; SR_ON=""; SR_REASON=""
    sr_resolve "$_st" "$LABEL_STAGE"
    if [ "${SR_KIND:-}" != stage ]; then PRE="arm-switch:$_st:stage:${SR_REASON:-unknown}"; break; fi
    SR_KIND=""; SR_ON=""; SR_REASON=""
    sr_resolve "$_st" "$LABEL_FULL"
    if [ "${SR_KIND:-}" != full ] || [ "${SR_ON:-}" != 0 ]; then PRE="arm-switch:$_st:full:${SR_REASON:-on}"; break; fi
  done
fi
if [ "$DRY" = 1 ]; then echo "preflight: $PRE"; fi
if [ "$PRE" != ok ] && [ "$DRY" != 1 ]; then
  log "preflight $PRE: 0 calls"
  if [ "$PRE" != no-resolver ]; then
    alert_once "$(printf '%s' "$PRE" | tr -c 'a-z0-9-' '-')" \
      "preflight $PRE: the A/B arms do not get the rules they name, so the replay makes no call. Check the seed row rules.stage_render.$LABEL_STAGE.enabled = 1 and that no rules.stage_render.$LABEL_FULL.enabled row exists (docs/STAGE-RULES-AB.md)."
  fi
  exit 0
fi

# ── sample ───────────────────────────────────────────────────────────────────
# sha_ok <sha> — a 40-hex sha that resolves to a commit in $REPO.
sha_ok() { [[ "${1:-}" =~ ^[0-9a-f]{40}$ ]] && git -C "$REPO" cat-file -e "$1^{commit}" 2>/dev/null; }
# diff_base <review sha> <plan sha> <plan sha source> — the base of the change
# the recorded review read with `git diff <base>...HEAD`: collision-base (main
# when the build started) when it resolves, else the merge-base of the review
# head with origin/main. Prints nothing when the base is the head itself.
diff_base() {
  local b m
  if [ "$3" = collision-base ]; then b="$2"
  else
    m=origin/main; git -C "$REPO" rev-parse -q --verify "$m^{commit}" >/dev/null 2>&1 || m=main
    b=$(git -C "$REPO" merge-base "$m" "$1" 2>/dev/null) || b=""
  fi
  [ -n "$b" ] && [ "$b" != "$1" ] && printf '%s' "$b"
}
# SAMPLE rows: case<TAB>build dir<TAB>review sha<TAB>plan sha<TAB>plan sha source<TAB>diff base
# A build with no non-empty diff from its base is skipped: the replayed review
# has no shell, so it reads the change from a file (replay-diff.patch).
SAMPLE=()
if [ -s "$STATE/sample.tsv" ]; then
  mapfile -t SAMPLE < "$STATE/sample.tsv"
else
  if [ -d "$REPO/.git" ] || git -C "$REPO" rev-parse --git-dir >/dev/null 2>&1; then
    GIT_TERMINAL_PROMPT=0 timeout "$FETCH_TIMEOUT_S" git -C "$REPO" fetch -q origin >/dev/null 2>&1 || true
  fi
  while IFS= read -r d; do
    [ "${#SAMPLE[@]}" -ge "$N" ] && break
    [ -f "$d/plan-run.txt.prompt" ] && [ -f "$d/review-run.txt.prompt" ] || continue
    rs=$(head -1 "$d/review-head" 2>/dev/null)
    [[ "$rs" =~ ^[0-9a-f]{40}$ ]] || rs=$(head -1 "$d/reviewed-sha" 2>/dev/null)
    sha_ok "$rs" || continue
    ps=$(head -1 "$d/collision-base" 2>/dev/null); src=collision-base
    sha_ok "$ps" || { ps="$rs"; src=review-head; }
    base=$(diff_base "$rs" "$ps" "$src")
    [ -n "$base" ] || continue
    # --quiet: rc 1 = a diff, rc 0 = none, other = an error. No pipe (SIGPIPE).
    git -C "$REPO" diff --quiet "$base...$rs" >/dev/null 2>&1; [ $? = 1 ] || continue
    SAMPLE+=("${d##*/}"$'\t'"$d"$'\t'"$rs"$'\t'"$ps"$'\t'"$src"$'\t'"$base")
  done < <(for d in "$HARNESS/builds/$PROJECT"-*-[0-9][0-9][0-9][0-9][0-9][0-9][0-9][0-9][0-9][0-9][0-9][0-9]; do
             [ -d "$d" ] || continue
             printf '%s\t%s\n' "${d##*-}" "$d"
           done | LC_ALL=C sort -t$'\t' -k1,1r -k2,2r | cut -f2)
fi
for row in ${SAMPLE[@]+"${SAMPLE[@]}"}; do
  IFS=$'\t' read -r c _ rs ps src _ <<< "$row"
  tell "sample: $c review_sha=${rs:0:12} plan_sha=${ps:0:12} plan_sha_src=$src"
done
if [ "${#SAMPLE[@]}" -lt "$N" ]; then
  tell "sample: ${#SAMPLE[@]} usable $PROJECT builds of $N: decision INCOMPLETE, 0 calls"
  if [ "$DRY" = 1 ]; then echo "planned calls: 0"; exit 0; fi
  alert_once sample "only ${#SAMPLE[@]} usable $PROJECT build dirs (plan and review prompts, a review-head sha that resolves in $REPO) of the $N the A/B needs (knob lane.stage-rules-ab.stage_rules_ab_n). No call is made and nothing is posted on #$REPORT_ISSUE."
  [ "${#SAMPLE[@]}" -eq 0 ] && exit 1
  exit 0
fi

# ── inputs: sanitized copies and prompts (computed the same in a dry run) ────
# case_dir <case> -> state/stage-rules-ab/cases/<case>
case_dir() { printf '%s/cases/%s' "$STATE" "$1"; }
# prompt_text <build dir> <stage> <case> — the recorded prompt with every
# occurrence of the build dir path replaced by the sanitized input dir.
prompt_text() {
  local p
  p=$(cat "$1/$2-run.txt.prompt" 2>/dev/null; printf x); p="${p%x}"
  printf '%s' "${p//"$1"/"$(case_dir "$3")/$2"}"
}
# The outputs a replayed call must not see. Both stages lose these (the other
# review lenses and the stage log carry VERDICT and [BLOCK] lines); the plan
# input also loses plan.md, spec* and the KIND and SIZE answers it is scored on.
SAN_ALL=('*-run.txt' '*-run.txt.*' 'review*' 'lead*' 'RESULT*' 'evidence*' 'gate*' 'fix*' 'verdict*' 'pr-body*' 'COMMENTED'
         'security-review*' 'refute-review*' '*-review.md' 'security-lens*' 'pipeline.log')
SAN_PLAN=('plan.md' 'spec*' 'kind.txt' 'size-gate*')
DIFF_FILE=replay-diff.patch
# sanitize <build dir> <case> <review sha> <diff base> — copy the build dir to
# plan/ and review/ and delete the outputs the replayed call must not see. The
# review dir also gets $DIFF_FILE (git diff <base>...<review sha>). tmp + mv.
sanitize() {
  local d="$1" c="$2" rs="$3" base="$4" cd tmp s p
  cd=$(case_dir "$c")
  [ -d "$cd/plan" ] && [ -d "$cd/review" ] && [ -f "$cd/plan.prompt" ] && [ -f "$cd/review.prompt" ] && return 0
  tmp="$cd.tmp.$$"; rm -rf "$tmp"; mkdir -p "$tmp"
  for s in plan review; do
    cp -a "$d" "$tmp/$s" || { rm -rf "$tmp"; return 1; }
    for p in "${SAN_ALL[@]}"; do find "$tmp/$s" -mindepth 1 -maxdepth 1 -name "$p" -exec rm -rf {} + ; done
    if [ "$s" = plan ]; then
      for p in "${SAN_PLAN[@]}"; do find "$tmp/$s" -mindepth 1 -maxdepth 1 -name "$p" -exec rm -rf {} + ; done
    elif ! git -C "$REPO" diff "$base...$rs" > "$tmp/$s/$DIFF_FILE" 2>/dev/null || [ ! -s "$tmp/$s/$DIFF_FILE" ]; then
      rm -rf "$tmp"; return 1
    fi
    prompt_text "$d" "$s" "$c" > "$tmp/$s.prompt"
  done
  rm -rf "$cd"; mkdir -p "$STATE/cases"; mv "$tmp" "$cd"
}

# ── ledger ───────────────────────────────────────────────────────────────────
led_file() { printf '%s/%s.json' "$STATE" "$1"; }
led_get() { jq -r --arg k "$2" '.[$k] // empty | tostring' "$(led_file "$1")" 2>/dev/null; }
# led_put <fp> <json fields...> — merge fields into the row, tmp + mv.
led_put() {
  local fp="$1" f tmp; shift
  f=$(led_file "$fp"); tmp="$f.tmp.$$"
  { [ -s "$f" ] && cat "$f" || echo '{}'; } | jq -c "$@" > "$tmp" && mv -f "$tmp" "$f"
}
# spent_micro — the ledger's cost sum in micro-dollars.
spent_micro() {
  local f fs=() v
  for f in "$STATE"/*.json; do [ -f "$f" ] && fs+=("$f"); done
  [ "${#fs[@]}" -gt 0 ] || { echo 0; return 0; }
  v=$(jq -s '[.[].cost // 0] | add // 0 | . * 1000000 | round' "${fs[@]}" 2>/dev/null)
  # An unreadable ledger fails CLOSED: it reads as over any cap, so no call is bought.
  if [[ "$v" =~ ^[0-9]+$ ]]; then echo "$v"; else log "ledger unreadable: the budget check fails closed"; echo 999999999999; fi
}
fp_of() { # fp_of <arm> <stage> <model> <prompt sha> <sha>
  printf '%s|%s|%s|%s|%s' "$@" | sha256sum | cut -d' ' -f1
}
terminal() { case "$1" in ok|empty|arm-mismatch) return 0 ;; *) return 1 ;; esac; }

# Every call of the sample: case<TAB>stage<TAB>arm<TAB>label<TAB>model<TAB>sha<TAB>src<TAB>prompt sha<TAB>fp<TAB>build dir
CALLS=()
for row in "${SAMPLE[@]}"; do
  IFS=$'\t' read -r c d rs ps src _ <<< "$row"
  for st in plan review; do
    if [ -f "$(case_dir "$c")/$st.prompt" ]; then
      psha=$(sha256sum < "$(case_dir "$c")/$st.prompt" | cut -d' ' -f1)
    else
      psha=$(prompt_text "$d" "$st" "$c" | sha256sum | cut -d' ' -f1)
    fi
    if [ "$st" = plan ]; then m="$MODEL_PLAN"; sha="$ps"; else m="$MODEL_REVIEW"; sha="$rs"; fi
    for arm in full stage; do
      if [ "$arm" = full ]; then lab="$LABEL_FULL"; else lab="$LABEL_STAGE"; fi
      fp=$(fp_of "$arm" "$st" "$m" "$psha" "$sha")
      CALLS+=("$c"$'\t'"$st"$'\t'"$arm"$'\t'"$lab"$'\t'"$m"$'\t'"$sha"$'\t'"$src"$'\t'"$psha"$'\t'"$fp"$'\t'"$d")
    done
  done
done

owed=0
for row in "${CALLS[@]}"; do
  IFS=$'\t' read -r _ _ _ _ _ _ _ _ fp _ <<< "$row"
  o=$(led_get "$fp" outcome); a=$(led_get "$fp" attempts)
  terminal "$o" && continue
  [ "$o" = failed ] || [ "$o" = running ] && [ "${a:-0}" -ge "$MAX_ATTEMPTS" ] && continue
  owed=$((owed+1))
done
if [ "$DRY" = 1 ]; then
  echo "spent so far: \$$(sab_usd "$(spent_micro)") of \$$MAX_USD"
  echo "planned calls: $owed"
  exit 0
fi

# Freeze the sample and write the sanitized inputs.
mkdir -p "$STATE"
if [ ! -s "$STATE/sample.tsv" ]; then
  printf '%s\n' "${SAMPLE[@]}" > "$STATE/sample.tsv.tmp.$$" && mv -f "$STATE/sample.tsv.tmp.$$" "$STATE/sample.tsv"
fi
for row in "${SAMPLE[@]}"; do
  IFS=$'\t' read -r c d rs _ _ base <<< "$row"
  sanitize "$d" "$c" "$rs" "$base" || { log "sanitize failed for $c: 0 calls this run"; exit 1; }
done

# ── the calls ────────────────────────────────────────────────────────────────
BUDGET_STOP=0; MISMATCH=0; ncalls=0
git -C "$REPO" worktree prune >/dev/null 2>&1 || true
for row in "${CALLS[@]}"; do
  IFS=$'\t' read -r c st arm lab m sha src psha fp _ <<< "$row"
  o=$(led_get "$fp" outcome); a=$(led_get "$fp" attempts); a="${a:-0}"
  [ "$o" = arm-mismatch ] && MISMATCH=1
  terminal "$o" && continue
  if [ "$o" = failed ] || [ "$o" = running ]; then [ "$a" -ge "$MAX_ATTEMPTS" ] && continue; fi
  [ "$MISMATCH" = 1 ] && continue
  spent=$(spent_micro)
  if [ "$spent" -ge "$MAX_MICRO" ]; then
    BUDGET_STOP=1
    log "budget stop: spent \$$(sab_usd "$spent") of STAGE_RULES_AB_MAX_USD=\$$MAX_USD"
    alert_once budget "budget stop: the replay spent \$$(sab_usd "$spent") of its \$$MAX_USD cap (knob row lane.stage-rules-ab.stage_rules_ab_max_usd). No more calls; decision INCOMPLETE; nothing posted on #$REPORT_ISSUE."
    break
  fi
  cd_=$(case_dir "$c")
  # The review append, the same text in both arms: where the change is.
  rev_append="$RO_APPEND The change under review is the file $cd_/review/$DIFF_FILE (git diff <base>...<review head>). Read it where the prompt says git diff."
  outd="$STATE/builds/$fp"; out="$outd/answer.txt"; wt="$STATE/wt/$fp"
  # A `running` row is a run that died inside a call. Its call may have billed:
  # add what its own cost.csv holds to the row BEFORE the dir is deleted.
  if [ "$o" = running ] && dcr=$(sab_cost "$outd/cost.csv"); then
    read -r dtk dcm <<< "$dcr"
    led_put "$fp" --argjson tk "$dtk" --argjson cm "$dcm" \
      '.tokens_in=((.tokens_in // 0) + $tk) | .cost=(((.cost // 0) * 1000000 | round) + $cm) / 1000000'
    log "$c $st $arm: a dead call's cost \$$(sab_usd "$dcm") added to the row"
  fi
  rm -rf "$outd"; mkdir -p "$outd" "$STATE/wt"
  # The attempt is on disk BEFORE the call.
  led_put "$fp" --arg fp "$fp" --arg c "$c" --arg arm "$arm" --arg st "$st" --arg m "$m" --arg ps "$psha" \
    --arg sha "$sha" --arg src "$src" --arg out "$out" --arg lab "$lab" \
    '.fp=$fp | .case=$c | .arm=$arm | .stage=$st | .label=$lab | .model=$m | .prompt_sha=$ps | .sha=$sha
     | .plan_sha_src=(if $st=="plan" then $src else "review-head" end) | .out=$out
     | .outcome="running" | .attempts=((.attempts // 0) + 1) | .cost=(.cost // 0) | .tokens_in=(.tokens_in // 0)
     | .rules_line=(.rules_line // "") | .started_at=(now|todate)'
  rm -rf "$wt"
  if ! git -C "$REPO" worktree add -q --detach "$wt" "$sha" >/dev/null 2>&1; then
    led_put "$fp" '.outcome="refused" | .attempts=((.attempts // 1) - 1) | .note="worktree-failed"'
    log "worktree add failed for $c $st $arm at ${sha:0:12}: refused, nothing billed"
    continue
  fi
  rc=0
  case "$st" in
    plan)
      # agent-call-tools: the replayed plan session reads the checkout with Read, Grep and Glob only (AGENT_CALL_TOOLS fences it)
      ( cd "$wt" && AGENT_CALL_TOOLS=Read,Grep,Glob AGENT_CALL_FP="$fp" AGENT_SYSTEM_APPEND="$RO_APPEND" HARNESS="$HARNESS" \
        "$HARNESS/bin/agent-call.sh" plan "$lab" "$m" "$CALL_TIMEOUT_S" "$out" "@$cd_/plan.prompt" ) >> "$LOG" 2>&1 || rc=$? ;;
    review)
      # agent-call-tools: the replayed review session reads the checkout with Read, Grep and Glob only (AGENT_CALL_TOOLS fences it)
      ( cd "$wt" && AGENT_CALL_TOOLS=Read,Grep,Glob AGENT_CALL_FP="$fp" AGENT_SYSTEM_APPEND="$rev_append" HARNESS="$HARNESS" \
        "$HARNESS/bin/agent-call.sh" review "$lab" "$m" "$CALL_TIMEOUT_S" "$out" "@$cd_/review.prompt" ) >> "$LOG" 2>&1 || rc=$? ;;
  esac
  ncalls=$((ncalls+1))
  git -C "$REPO" worktree remove --force "$wt" >/dev/null 2>&1 || rm -rf "$wt"
  rules=$(head -1 "$out.rules" 2>/dev/null)
  # The cost is read on EVERY rc. agent-call exits with the LAST rung's rc, so
  # rc 75/76/78/79 can follow a rung that ran and billed (bin/lib/preplan-lib.sh).
  tk=0; cm=0; cr=""
  if cr=$(sab_cost "$outd/cost.csv"); then read -r tk cm <<< "$cr"; else cr=""; fi
  if [ "$rc" -ge 74 ] && [ "$rc" -le 79 ] && [ "${tk:-0}" -eq 0 ] && [ "${cm:-0}" -eq 0 ]; then
    led_put "$fp" --argjson rc "$rc" '.outcome="refused" | .attempts=((.attempts // 1) - 1) | .rc=$rc'
    log "$c $st $arm: agent-call rc $rc with no billed cost row (refused, nothing billed)"
    continue
  fi
  [ -n "$cr" ] || log "cost-unreadable $fp ($outd/cost.csv has no cost_usd column or is missing)"
  if [ "$rc" != 0 ]; then
    new=failed
  elif [ "$arm" = stage ] && ! [[ "$rules" =~ ^stage\ $st\ [0-9a-f]{12}\ . ]]; then
    new=arm-mismatch
  elif [ "$arm" = full ] && [[ "$rules" == stage* ]]; then
    new=arm-mismatch
  elif ! [ -s "$out" ] || ! grep -q '[^[:space:]]' "$out" 2>/dev/null; then
    new=empty
  else
    new=ok
  fi
  led_put "$fp" --arg o "$new" --argjson rc "$rc" --argjson tk "$tk" --argjson cm "$cm" --arg r "$rules" \
    '.outcome=$o | .rc=$rc | .tokens_in=((.tokens_in // 0) + $tk) | .cost=(((.cost // 0) * 1000000 | round) + $cm) / 1000000
     | .rules_line=$r | .ended_at=(now|todate)'
  log "$c $st $arm: rc $rc outcome $new cost \$$(sab_usd "$cm") rules '${rules:-absent}'"
  if [ "$new" = arm-mismatch ]; then
    MISMATCH=1
    alert_once arm-mismatch "arm-mismatch: the $arm arm of $c $st got rules '${rules:-absent}'. The replay stops buying calls; decision INCOMPLETE."
  fi
done

# ── compare, decide, report ──────────────────────────────────────────────────
ALW="$HARNESS/catalog/review-always-block.tsv"
PAIRS="$STATE/pairs.tsv"; : > "$PAIRS"
complete=0; exhausted=0; rows_md=""; size_ag=0; kind_ag=0
declare -A TOK=() USD=() CLS=()
for row in "${CALLS[@]}"; do
  IFS=$'\t' read -r _ st arm _ _ _ _ _ fp _ <<< "$row"
  TOK["$st.$arm"]=$(( ${TOK["$st.$arm"]:-0} + $(led_get "$fp" tokens_in | grep -E '^[0-9]+$' || echo 0) ))
  cm=$(jq -r '(.cost // 0) * 1000000 | round' "$(led_file "$fp")" 2>/dev/null || echo 0)
  USD["$arm"]=$(( ${USD["$arm"]:-0} + ${cm:-0} ))
done
for srow in "${SAMPLE[@]}"; do
  IFS=$'\t' read -r c _ <<< "$srow"
  all=1; declare -A ANS=()
  for row in "${CALLS[@]}"; do
    IFS=$'\t' read -r rc_ st arm _ _ _ _ _ fp _ <<< "$row"
    [ "$rc_" = "$c" ] || continue
    o=$(led_get "$fp" outcome); a=$(led_get "$fp" attempts)
    [ "$o" = arm-mismatch ] && MISMATCH=1
    case "$o" in ok|empty) ;; *) all=0 ;; esac
    { [ "$o" = failed ] || [ "$o" = running ]; } && [ "${a:-0}" -ge "$MAX_ATTEMPTS" ] && exhausted=1
    ANS["$st.$arm"]="$STATE/builds/$fp/answer.txt"
  done
  [ "$all" = 1 ] || { unset ANS; continue; }
  complete=$((complete+1))
  printf '%s\t%s\n' "${ANS[review.full]}" "${ANS[review.stage]}" >> "$PAIRS"
  vf=$(sab_verdict "${ANS[review.full]}"); vs=$(sab_verdict "${ANS[review.stage]}")
  bf=$(sab_blocks "${ANS[review.full]}"); bs=$(sab_blocks "${ANS[review.stage]}")
  for x in $bf; do CLS["full.$x"]=$(( ${CLS["full.$x"]:-0} + 1 )); done
  for x in $bs; do CLS["stage.$x"]=$(( ${CLS["stage.$x"]:-0} + 1 )); done
  sf=$(sab_last "${ANS[plan.full]}" SIZE); ss=$(sab_last "${ANS[plan.stage]}" SIZE)
  kf=$(sab_last "${ANS[plan.full]}" KIND); ks=$(sab_last "${ANS[plan.stage]}" KIND)
  [ -n "$sf" ] && [ "$sf" = "$ss" ] && size_ag=$((size_ag+1))
  [ -n "$kf" ] && [ "$kf" = "$ks" ] && kind_ag=$((kind_ag+1))
  ag=no; [ -n "$vf" ] && [ "$vf" = "$vs" ] && ag=yes
  rows_md+="| $c | ${vf:--} | ${vs:--} | $ag | ${bf:--} | ${bs:--} | ${sf:--}/${ss:--} | ${kf:--}/${ks:--} |"$'\n'
  unset ANS
done
AGREE=0; MISSED=""
if [ -r "$ALW" ]; then
  eval "$(sab_tally "$PAIRS" "$ALW")"
  DECISION=$(sab_decide "$N" "$complete" "$AGREE" "$MISSED" "$BUDGET_STOP" "$MISMATCH" "$MIN_AGREE")
else
  log "always-BLOCK catalog $ALW unreadable: decision INCOMPLETE"
  DECISION=INCOMPLETE
fi
[ "$exhausted" = 1 ] && [ "$DECISION" = INCOMPLETE ] && \
  alert_once attempts "a replay call failed $MAX_ATTEMPTS times (knob lane.stage-rules-ab.stage_rules_ab_max_attempts); decision INCOMPLETE. See logs/stage-rules-ab.log and state/stage-rules-ab/*.json."
pct=0; [ "$complete" -gt 0 ] && pct=$(( AGREE * 100 / complete ))
cls_line() { # cls_line <arm>
  local k out=""
  for k in $(printf '%s\n' "${!CLS[@]}" | grep "^$1\." | LC_ALL=C sort); do out+="${k#"$1".}(${CLS[$k]}) "; done
  printf '%s' "${out:-none}" | sed 's/ $//'
}
REPORT="$STATE/report.md"
{
  echo "# Stage-rules A/B replay: full rules vs stage rules (BH-10909, #9048)"
  echo
  echo "Decision: $DECISION"
  echo "Rule: KEEP when review verdict agreement is $MIN_AGREE% or more over $N complete cases and the stage arm misses no always-BLOCK class that the full arm found. Otherwise DROP. INCOMPLETE when a case is not complete, an arm got the wrong rules, or the budget stopped the replay."
  echo "Arms: full = project label $LABEL_FULL (the full ~/.claude/CLAUDE.md). stage = project label $LABEL_STAGE (the stage render of bin/render-rules.sh --stage)."
  echo "Models: plan = $MODEL_PLAN, review = $MODEL_REVIEW. Both arms use the same model per stage."
  echo "Cases: $complete of $N complete."
  echo "Verdict agreement: $AGREE/$complete ($pct%)."
  echo "Missed always-BLOCK classes: ${MISSED:-none}"
  echo "BLOCK classes, full arm: $(cls_line full)"
  echo "BLOCK classes, stage arm: $(cls_line stage)"
  echo "Plan SIZE agreement: $size_ag/$complete. (Reported only. The rule does not use it.)"
  echo "Plan KIND agreement: $kind_ag/$complete. (Reported only. The rule does not use it.)"
  echo "Input tokens: plan full ${TOK[plan.full]:-0}, plan stage ${TOK[plan.stage]:-0}, review full ${TOK[review.full]:-0}, review stage ${TOK[review.stage]:-0}."
  echo "Cost: full \$$(sab_usd "${USD[full]:-0}"), stage \$$(sab_usd "${USD[stage]:-0}"), cap \$$MAX_USD."
  [ "$BUDGET_STOP" = 1 ] && echo "Budget: the replay stopped at the cap."
  [ "$MISMATCH" = 1 ] && echo "Arm mismatch: one or more calls did not get the rules of their arm."
  echo "Nothing changes on its own: rules.stage_render.$PROJECT.enabled stays as it is. A person turns it on."
  echo
  echo "| case | full verdict | stage verdict | agree | full BLOCK | stage BLOCK | plan SIZE full/stage | plan KIND full/stage |"
  echo "|---|---|---|---|---|---|---|---|"
  printf '%s' "$rows_md"
} > "$REPORT.tmp.$$" && mv -f "$REPORT.tmp.$$" "$REPORT"
log "run end: $ncalls calls, decision $DECISION, agreement $AGREE/$complete, missed '${MISSED:-none}'"

case "$DECISION" in KEEP|DROP) ;; *) exit 0 ;; esac
if [ ! -r "$HARNESS/bin/lib/gh-rest.sh" ]; then
  log "post failed: bin/lib/gh-rest.sh is missing; report.md kept, retried next run"; exit 1
fi
# shellcheck source=bin/lib/gh-rest.sh
. "$HARNESS/bin/lib/gh-rest.sh"
if gh_rest_comment "$SLUG" "$REPORT_ISSUE" "$REPORT"; then
  printf '%s %s\n' "$(sha256sum < "$REPORT" | cut -d' ' -f1)" "$(STAMP)" > "$STATE/report-posted"
  log "report posted on #$REPORT_ISSUE: $DECISION"
  exit 0
fi
log "post failed on #$REPORT_ISSUE; report.md kept, retried next run"
exit 1
