# bin/lib/stage-progress.sh — a pool build's stages run while they make
# progress (BH-11583, slice 1). Sourced by bin/lib/pool-stage.sh. Never run.
#
# THE DEFECT. The machine soft cap (BH-9065) ended a pool build's round after a
# fixed 7,200 s of work, also when the round was following its plan. project-6-os
# had 113 results `CAPPED stage=execute|fix|review after=7301s…9703s` in 7 days
# (65 execute, 27 fix, 21 review). Each one cut the running model session,
# started a new machine and paid the plan adoption and the context again.
#
# THE RULE (the operator, 2026-12-08). No fixed time limit stops work that follows its
# plan. A round continues while it shows progress and stops only when progress
# stops. The soft cap value is now a STALL WINDOW: the round ends (checkpoint,
# brief.md, `CAPPED …`, re-offer) only when its work clock passed that many
# seconds with NO REAL MILESTONE. The time since boot is compared to nothing.
#
# REAL MILESTONES. Each one is a fact that this lib reads from the tree or from
# the build dir. No value comes from a model's report.
#   step    a `<KEY> step <s>/<N> …` commit on $BASE..HEAD that was not there at
#           the last look (the lines bin/lib/execute-steps.sh writes)
#   work    the tree of the work in $WT (committed or not: `git add -A` into a
#           private index, then write-tree) is a tree that this round has not
#           had before. A change that goes back to an earlier tree is not new.
#   tests   a `SUITE-PROGRESS <phase> files=<d>/<t>` record of BH-11582 in
#           pipeline.log with d >= 1 (completed test files)
#   plan    $BUILD/plan.md is there and was not at the first look
#   review  $BUILD/review.md has a new text for a work tree that had no review
# STRONG AND WEAK (lead review, 2026-12-09). step, tests, plan and review are
# STRONG. work is WEAK evidence, the same class as CPU work in BH-11582: a
# session that rewrites the same files in a loop gives a new tree at each
# look. So work milestones alone move the window only while the time since
# the newest strong milestone (the round's start is the first) is under
# WORK_ONLY_S: job field work_only_s, knob POOL_MACHINE_WORK_ONLY_S, row
# lane.fly-pool.<project>.pool_machine_work_only_s, fallback 14400, 0 = a work
# tree change never counts. After that only a strong milestone moves it. The
# stop names its rule: `idle` (no milestone of any kind in the window) or
# `work-only` (work milestones in the window, but no strong one in time).
# NOT A MILESTONE: model output, tool calls and log lines. A session that only
# talks does not move the window. (The ticket lead asked that transcript
# activity is bounded; here it counts for nothing, which is the strict bound.)
#
# THE FIRST LOOK IS THE BASELINE. What is on the branch and in the build dir at
# the first look came from an earlier round or from the adoption, so it is
# recorded as seen and is no milestone of this round. One `base` row says how
# many step commits were there.
#
# THE LEDGER. $BUILD/milestones.tsv, one row per milestone:
#   <work-clock-s> TAB <stage> TAB <kind> TAB <value>
# It is the rule's source on the machine. Each milestone is also one
# stage_events row on the round's job (the claim is one round) through the
# pipeline's LIVE helper (bin/lib/rb/gates.sh, job_event), verdict MILESTONE,
# so the console's job page shows it with no new table. A stop writes one
# STALLED event.
#
# THE WINDOW is the job's soft_cap_s: knob POOL_MACHINE_SOFT_CAP_S, row
# lane.fly-pool.<project>.pool_machine_soft_cap_s, fallback 7200 (resolved on
# the hub, bin/fly-pool.sh pool_job_stamp). This lib reads no other number.
# The clock is the work clock of bin/lib/pool-stage.sh (ps_work_s): gate
# seconds are off it.
#
# Reads the caller's BUILD, WT, BASE, KEY. Every function returns 0/1 and never
# exits. ROLLBACK: there is no switch back to a limit on total time. Lower the
# row to stop a round with no milestone sooner.
# shellcheck shell=bash

# stp_steps -> `<sha> <subject>` of each step commit on $BASE..HEAD, oldest first.
stp_steps() {
  { [ -n "${WT:-}" ] && [ -n "${KEY:-}" ]; } || return 0
  { git -C "$WT" log --reverse --format='%H %s' "${BASE:-}..HEAD" 2>/dev/null \
      || git -C "$WT" log --reverse --format='%H %s' "origin/${BASE:-}..HEAD" 2>/dev/null; } \
    | awk -v k="${KEY} step " '{ s = substr($0, index($0, " ") + 1) }
        index(s, k) == 1 && substr(s, length(k) + 1) ~ /^[0-9]+\/[0-9]+( |$)/ { print }'
}

# stp_work_tree -> the tree id of the work in $WT, committed or not. The real
# index is not touched: the add goes into a copy in the build dir. The excludes
# are lane-checkpoint's (CHECKPOINT_EXCLUDE), so a dependency dir is no work.
stp_work_tree() {
  local gi idx t tok
  local -a ex=()
  { [ -n "${WT:-}" ] && [ -n "${BUILD:-}" ]; } || return 1
  gi=$(git -C "$WT" rev-parse --git-path index 2>/dev/null) || return 1
  case "$gi" in /*) ;; *) gi="$WT/$gi" ;; esac
  for tok in ${CHECKPOINT_EXCLUDE:-node_modules .next}; do ex+=(":!$tok/*" ":!*/$tok/*"); done
  ex+=(":(exclude)__pycache__/*" ":(exclude)*/__pycache__/*" ":(exclude)*.pyc" ":(exclude)*.pyo")
  idx="$BUILD/milestones.index"
  if [ -f "$gi" ]; then cp -f "$gi" "$idx" 2>/dev/null || return 1; else rm -f "$idx"; fi
  t=""
  # A dependency dir that is a symlink makes git refuse its exclude pathspec
  # ("beyond a symbolic link"): then the add runs with .gitignore alone.
  if GIT_INDEX_FILE="$idx" git -C "$WT" add -A -- . "${ex[@]}" >/dev/null 2>&1 \
     || GIT_INDEX_FILE="$idx" git -C "$WT" add -A -- . >/dev/null 2>&1; then
    t=$(GIT_INDEX_FILE="$idx" git -C "$WT" write-tree 2>/dev/null)
  fi
  rm -f "$idx" "$idx.lock"
  [ -n "$t" ] && printf '%s\n' "$t"
}

_stp_seen() { LC_ALL=C grep -qxF -- "$1" "$BUILD/milestones.seen" 2>/dev/null; }
_stp_mark() { printf '%s\n' "$1" >> "$BUILD/milestones.seen"; }

# _stp_add <clock> <stage> <kind> <value> — one ledger row and one MILESTONE event.
_stp_add() {
  local v
  v=$(printf '%s' "$4" | tr '\t\n\r' '   ' | cut -c1-160)
  printf '%s\t%s\t%s\t%s\n' "$1" "$2" "$3" "$v" >> "$BUILD/milestones.tsv"
  command -v LIVE >/dev/null 2>&1 && LIVE "$2" MILESTONE "$3 $v"
  return 0
}

# stp_scan <stage> <work-clock-s> — reads the facts and writes the new
# milestones. The first call in a build dir is the baseline. rc 1 = no build dir.
stp_scan() {
  local stage="${1:-unknown}" now="${2:-0}" first=0 sha rest t n n0 i line rk added=0 base=0
  { [ -n "${BUILD:-}" ] && [ -d "$BUILD" ]; } || return 1
  [ -e "$BUILD/milestones.seen" ] || { first=1; : > "$BUILD/milestones.seen"; }
  while read -r sha rest; do
    [ -n "$sha" ] || continue
    _stp_seen "step $sha" && continue
    _stp_mark "step $sha"
    if [ "$first" = 1 ]; then base=$((base + 1)); else _stp_add "$now" "$stage" step "$rest"; added=1; fi
  done < <(stp_steps)
  t=$(stp_work_tree) || t=""
  if [ -n "$t" ] && ! _stp_seen "work $t"; then
    _stp_mark "work $t"
    # A step commit of this look is the same change: one row, not two.
    { [ "$first" = 1 ] || [ "$added" = 1 ]; } || _stp_add "$now" "$stage" work "tree ${t:0:12}"
  fi
  n=$(LC_ALL=C grep -cE 'SUITE-PROGRESS [^ ]+ files=[1-9][0-9]*/' "$BUILD/pipeline.log" 2>/dev/null); n=${n:-0}
  n0=$(sed -n 's/^tests-count //p' "$BUILD/milestones.seen" 2>/dev/null | tail -1); n0=${n0:-0}
  if [ "$n" -gt "$n0" ]; then
    if [ "$first" != 1 ]; then
      i=0
      while IFS= read -r line; do
        i=$((i + 1)); [ "$i" -gt "$n0" ] || continue
        _stp_add "$now" "$stage" tests "$(printf '%s' "$line" | sed -E 's/^.*SUITE-PROGRESS ([^ ]+ files=[0-9]+\/[^ ]+).*$/\1/')"
      done < <(LC_ALL=C grep -E 'SUITE-PROGRESS [^ ]+ files=[1-9][0-9]*/' "$BUILD/pipeline.log" 2>/dev/null)
    fi
    _stp_mark "tests-count $n"
  fi
  if [ -s "$BUILD/plan.md" ] && ! _stp_seen plan; then
    _stp_mark plan
    [ "$first" = 1 ] || _stp_add "$now" "$stage" plan "plan.md"
  fi
  if [ -s "$BUILD/review.md" ]; then
    rk=$(cksum < "$BUILD/review.md" 2>/dev/null | tr ' ' '-')
    if ! _stp_seen "review-text $rk"; then
      _stp_mark "review-text $rk"
      if ! _stp_seen "review-tree ${t:-none}"; then
        _stp_mark "review-tree ${t:-none}"
        [ "$first" = 1 ] || _stp_add "$now" "$stage" review "verdict for tree ${t:0:12}"
      fi
    fi
  fi
  [ "$first" = 1 ] && printf '%s\t%s\tbase\tsteps=%s tree=%s\n' "$now" "$stage" "$base" "${t:0:12}" >> "$BUILD/milestones.tsv"
  return 0
}

# stp_count -> the milestones of this round (the base row is not one).
stp_count() {
  awk -F'\t' 'NF >= 3 && $3 != "base" { n++ } END { print n + 0 }' "${BUILD:-/nonexistent}/milestones.tsv" 2>/dev/null || echo 0
}

# stp_last_clock -> the work clock of the newest milestone, or 0: the round's
# start is the first.
stp_last_clock() {
  awk -F'\t' 'NF >= 3 && $3 != "base" && $1 ~ /^[0-9]+$/ { c = $1 } END { print c + 0 }' "${BUILD:-/nonexistent}/milestones.tsv" 2>/dev/null || echo 0
}

# stp_last_strong_clock -> the work clock of the newest STRONG milestone (any
# kind but work), or 0: the round's start is the first.
stp_last_strong_clock() {
  awk -F'\t' 'NF >= 3 && $3 != "base" && $3 != "work" && $1 ~ /^[0-9]+$/ { c = $1 } END { print c + 0 }' "${BUILD:-/nonexistent}/milestones.tsv" 2>/dev/null || echo 0
}

# stp_work_only_s -> the work-only window in seconds (POOL_WORK_ONLY_S, from
# the job's work_only_s). 14400 is the fallback of knob
# POOL_MACHINE_WORK_ONLY_S, row lane.fly-pool.<project>.pool_machine_work_only_s.
stp_work_only_s() {
  local w="${POOL_WORK_ONLY_S:-}"
  [[ "$w" =~ ^[0-9]+$ ]] || w=14400
  printf '%s\n' "$w"
}

# stp_last -> `<kind> <value> at <clock>s` of the newest milestone, or `none`.
stp_last() {
  local l
  l=$(awk -F'\t' 'NF >= 3 && $3 != "base" { r = $3 " " $4 " at " $1 "s" } END { print r }' "${BUILD:-/nonexistent}/milestones.tsv" 2>/dev/null)
  printf '%s\n' "${l:-none}"
}

# stp_judge <stage> <work-clock-s> — one look. Sets STP_IDLE (the work seconds
# since the milestone that counts) and STP_RULE (`idle` or `work-only`: the
# rule that names a stop at this look). Call it in the build's own shell.
stp_judge() {
  local now="${2:-0}" any strong w
  stp_scan "${1:-unknown}" "$now" || true
  any=$(stp_last_clock); strong=$(stp_last_strong_clock); w=$(stp_work_only_s)
  [ "$any" -le "$now" ] 2>/dev/null || any="$now"
  [ "$strong" -le "$now" ] 2>/dev/null || strong="$now"
  STP_RULE=idle
  if [ "$any" -gt "$strong" ] && { [ "$w" = 0 ] || [ $(( now - strong )) -ge "$w" ]; }; then
    # Work milestones are newer than the last strong one, and they count no more.
    STP_RULE=work-only; any="$strong"
  fi
  STP_IDLE=$(( now - any ))
  return 0
}

# stp_idle <stage> <work-clock-s> -> the work seconds since the milestone that
# counts (stp_judge), on stdout.
stp_idle() {
  stp_judge "${1:-unknown}" "${2:-0}"
  printf '%s\n' "$STP_IDLE"
}
