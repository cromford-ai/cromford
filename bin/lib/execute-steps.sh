# shellcheck shell=bash
# bin/lib/execute-steps.sh — BH-8883: run a big plan's execute stage as
# per-step sessions, with one step commit each. Sourced by
# bin/lib/rb/execute.sh, never run. Defining functions is its only effect at
# source time.
#
# WHY. project-6-os TK-3225: one execute session got an 8-step, 48.5 KB plan,
# read 54.2M context tokens and changed no file. A session per step keeps each
# context small, and a commit per step keeps the work of a session that dies.
#
# HOW. rb_execute's `# >>> execute prompt` block asks es_want_split. On "whole"
# (rc 1) no call is made here and the stage runs its one session as before.
# On "split" it calls es_run: the steps are dealt into sessions (es_groups),
# and each session runs through the stage's own `CC execute` with a step note
# before the unchanged execute prompt, on the outfile
# $BUILD/execute-step-<s>-run.txt. CC() gives that outfile the call
# fingerprint "$BUILD_CALL_FP:execute-step-<s>-run.txt", so step s of a rebuild
# is the same work to the call guard and the agent-call ledger.
#
# THE STEP LINES. After each session es_commit_step writes:
#   rc 0:                      one commit `<KEY> step <s>/<N> [p<hash8>]: <label>`,
#                              empty when nothing is staged (so every finished
#                              step, the last one too, has its line);
#   rc != 0, work staged:      one commit `<KEY> step <s>/<N> [p<hash8>] partial: <label>`;
#   rc != 0, nothing staged:   no commit.
# <hash8> (es_plan_hash) binds the line to the plan's steps and the session
# count. es_resume_point reads EVERY message line of $BASE..HEAD (not only the
# subjects) and takes the highest done k, so CKPT_SQUASH_WIP, which keeps every
# non-wip message line in the squashed body, does not change the answer.
#
# THE STAGE HAND-OVER. es_run stops at the first step with rc != 0. Then
# $BUILD/execute-run.txt and its sidecars (.json .session .class .noprogress
# .ctxkill) are a COPY of the last step that ran, and es_run returns that
# step's rc, so the result block and the BH-9123 relaunch loop act as for one
# whole session.
# NO SHARED TIME BUDGET (BH-11583). Before, the steps shared one stage timeout,
# and a split that needed more ended 124 `time budget spent before session
# <s> of <N>` with its plan half built. Each step commit is a milestone, so
# each session now gets the full stage timeout as its own limit, and the split
# has no limit on total time. On a pool machine the stall rule
# (bin/lib/stage-progress.sh) ends a round that adds no milestone. On a box
# (no pool round, no stall rule) only the session count bounds a split
# execute: at most one session per step group, each with its own timeout.
#
# BUILD-DIR FILES: execute-steps.plan.tsv (the steps), execute-steps.txt (one
# row per session: s N first last rc outcome sha12 seconds),
# execute-step-<s>-run.txt (+ sidecars), execute-steps-all.txt (every step's
# output, in order, one header line per attempt).
#
# THE KNOBS (catalog/lanes.d/_lib.execute-steps.json, resolved at call time by
# lib_env_apply execute-steps: settings row > env > registry):
#   EXECUTE_STEP_SPLIT_STEPS   default 8 (settings row
#       lib.execute-steps.execute_step_split_steps). Split when steps > it. 0 = off.
#   EXECUTE_STEP_SPLIT_KB      default 40 (settings row
#       lib.execute-steps.execute_step_split_kb). Split when bytes > it*1024. 0 = off.
#   EXECUTE_STEP_MAX_SESSIONS  default 8 (settings row
#       lib.execute-steps.execute_step_max_sessions). A value under 2 reads as 2.
# Both split knobs 0 = never split.
#
# THE FUNCTIONS
#   es_knobs                 sets _ES_STEPS, _ES_KB and _ES_MAX.
#   es_steps <plan>          one line per step: <n>\t<label>\t<VALIDATE line>.
#   es_decide <bytes> <steps> <steps_knob> <kb_knob>   pure. Prints
#                            `split rule=steps|kb` or `whole rule=one-step|under|off`.
#   es_groups <steps> <max>  one line per session: <s>\t<first>\t<last>.
#   es_plan_hash <steps-file> <N>   8 hex: sha256 of the steps file and N.
#   es_prepare <plan>        counts and decides; sets _ES_* (below). rc 0 = split.
#   es_want_split <plan>     es_prepare, and one pipeline.log line on "whole".
#   es_resume_point <hash8> <N>   the highest done k for this plan, or 0. Reads KEY, BASE.
#   es_resume_pending        rc 0 only when $BUILD/plan.md splits, the branch
#                            carries a step line of this plan hash, and the
#                            highest done k < N.
#   es_relaunch_done         after a whole BH-9123 relaunch ended rc 0 on a
#                            split es_run ran here: writes the N/N done line.
#   es_commit_step <s> <N> <label> <rc> [hash8]   prints committed|marker|partial|nochange.
#                            rc 1 when the commit fails.
#   es_note <s> <N> <first> <last> <steps-file> <resume-line>   the step note.
#   es_run <plan> <model> <timeout> <prompt>   the split; returns the stop rc.
#   _es_now                  date -u +%s, or ES_NOW when set (a test clock).

_ES_LIB=$(cd "$(dirname "${BASH_SOURCE[0]}")" 2>/dev/null && pwd)
_es_now() { if [ -n "${ES_NOW:-}" ]; then printf '%s' "$ES_NOW"; else date -u +%s; fi; }
_es_int() { # _es_int <value> -> the value when it is a non-negative integer, else nothing
  case "${1:-}" in ''|*[!0-9]*) return 1 ;; *) printf '%s' "$((10#$1))" ;; esac
}
_es_log() {
  local ts
  if command -v STAMP >/dev/null 2>&1; then ts=$(STAMP); else ts=$(date -u +%Y-%m-%dT%H:%M:%SZ); fi
  echo "$ts [${PROJECT:-?}/${KEY:-?}] EXECUTE_STEPS: $*" >> "${BUILD:-/dev/null}/pipeline.log"
}
_es_kre() { printf '%s' "${KEY:-}" | sed 's/[][\.*^$+?(){}|/]/\\&/g'; }

# The np_knobs pattern (bin/lib/execute-no-progress.sh): lib_env_apply runs in
# a subshell, so its fail-closed exit cannot stop the caller, and the EXIT trap
# hands back on fd 3 every knob that resolved. LANE_GATE_DISABLE=1 (as
# rb_execute reads it) skips the settings read: env and fallbacks only.
es_knobs() {
  local kv="" k v
  if [ "${LANE_GATE_DISABLE:-0}" != 1 ]; then
    kv=$(
      exec 3>&1
      command -v lib_env_apply >/dev/null 2>&1 || . "$_ES_LIB/lane-gate.sh" >/dev/null 2>&1 || exit 0
      if [ -z "${LANE_REGISTRY:-}" ] && [ ! -r "$(_lg_registry)" ] && . "$_ES_LIB/lanes-registry.sh" >/dev/null 2>&1; then
        LANE_REGISTRY=$(lanes_json_path "$_ES_LIB/../.." 2>/dev/null) && export LANE_REGISTRY
      fi
      trap 'for k in EXECUTE_STEP_SPLIT_STEPS EXECUTE_STEP_SPLIT_KB EXECUTE_STEP_MAX_SESSIONS; do printf "%s\t%s\n" "$k" "${!k:-}" >&3; done' EXIT
      lib_env_apply execute-steps >/dev/null 2>&1) || true
  fi
  # Fallbacks: the rows lib.execute-steps.execute_step_split_steps (8),
  # lib.execute-steps.execute_step_split_kb (40) and
  # lib.execute-steps.execute_step_max_sessions (8).
  _ES_STEPS=$(_es_int "${EXECUTE_STEP_SPLIT_STEPS:-8}") || _ES_STEPS=8
  _ES_KB=$(_es_int "${EXECUTE_STEP_SPLIT_KB:-40}") || _ES_KB=40
  _ES_MAX=$(_es_int "${EXECUTE_STEP_MAX_SESSIONS:-8}") || _ES_MAX=8
  while IFS=$'\t' read -r k v; do
    v=$(_es_int "$v") || continue
    case "$k" in
      EXECUTE_STEP_SPLIT_STEPS)  _ES_STEPS="$v" ;;
      EXECUTE_STEP_SPLIT_KB)     _ES_KB="$v" ;;
      EXECUTE_STEP_MAX_SESSIONS) _ES_MAX="$v" ;;
    esac
  done <<<"$kv"
  return 0
}

# A step is one colon-anchored VALIDATE line (the plan contract asks for one
# per task), outside fences and outside the contract sections, which carry
# commands that are not tasks. The label is the last level-3+ heading, or the
# first plain line, seen since the previous step. A level-1/2 heading is a
# section heading (`## Tasks`): it clears the label and is never one itself.
es_steps() { # es_steps <plan>
  [ -r "${1:-}" ] || return 1
  awk '
    function trim(s) { sub(/^[ \t]+/, "", s); sub(/[ \t]+$/, "", s); return s }
    function clean(s) {
      gsub(/[\001-\037\177]/, "", s)
      s = trim(s)
      sub(/^([-*+]|[0-9]+[.)])[ \t]+/, "", s)
      gsub(/\*\*/, "", s)
      s = trim(s)
      return substr(s, 1, 80)
    }
    BEGIN { fence = ""; skip = 0; label = ""; n = 0 }
    {
      line = $0
      t = trim(line)
      if (fence != "") { if (index(t, fence) == 1) fence = ""; next }
      if (t ~ /^```/) { fence = "```"; next }
      if (t ~ /^~~~/) { fence = "~~~"; next }
      if (line ~ /^#+[ \t]/) {
        match(line, /^#+/); lvl = RLENGTH
        h = trim(substr(line, lvl + 1))
        if (skip && lvl > skip) next
        skip = 0
        lh = tolower(h)
        if (lh ~ /^(system invariants|requirements coverage|acceptance tests|qa screens|verification|verify|shared files|spec changes from comments|spec trace|failure modes|reproduction|size|assumptions|changed symbols|design collision|sibling claims|tests that must change|entry points)/) {
          skip = lvl; next
        }
        label = (lvl >= 3) ? clean(h) : ""
        next
      }
      if (skip) next
      if (line ~ /^[ \t]*(([-*+]|[0-9]+[.)])[ \t]+)?(\*\*)?VALIDATE[ \t]*(\*\*)?:/) {
        n++
        v = t; gsub(/[\001-\037\177]/, "", v)
        printf "%d\t%s\t%s\n", n, label, substr(v, 1, 300)
        label = ""
        next
      }
      if (t == "") next
      if (t ~ /^(\*\*)?(SATISFIES|TRACE|FILES|DEPENDS)(\*\*)?[ \t]*:/) next
      if (label == "") label = clean(t)
    }
  ' "$1"
}

es_decide() { # es_decide <bytes> <steps> <steps_knob> <kb_knob>
  local b s sk kk
  b=$(_es_int "${1:-}") || b=""
  s=$(_es_int "${2:-}") || s=""
  sk=$(_es_int "${3:-}") || sk=0
  kk=$(_es_int "${4:-}") || kk=0
  if [ -z "$s" ] || [ "$s" -lt 2 ]; then echo "whole rule=one-step"; return 0; fi
  if [ "$sk" -gt 0 ] && [ "$s" -gt "$sk" ]; then echo "split rule=steps"; return 0; fi
  if [ "$kk" -gt 0 ] && [ -n "$b" ] && [ "$b" -gt $((kk * 1024)) ]; then echo "split rule=kb"; return 0; fi
  if [ "$sk" = 0 ] && [ "$kk" = 0 ]; then echo "whole rule=off"; return 0; fi
  echo "whole rule=under"
}

es_groups() { # es_groups <steps> <max>
  local n m sess base extra s first=1 size
  n=$(_es_int "${1:-}") || return 1
  [ "$n" -gt 0 ] || return 0
  m=$(_es_int "${2:-}") || m=2
  [ "$m" -lt 2 ] && m=2
  sess=$(( n < m ? n : m ))
  base=$(( n / sess )); extra=$(( n % sess ))
  for ((s = 1; s <= sess; s++)); do
    size=$base; [ "$s" -le "$extra" ] && size=$((base + 1))
    printf '%s\t%s\t%s\n' "$s" "$first" "$((first + size - 1))"
    first=$((first + size))
  done
}

es_plan_hash() { # es_plan_hash <steps-file> <N>
  local sf="${1:-}" n="${2:-}" h
  [ -r "$sf" ] || return 1
  if command -v sha256sum >/dev/null 2>&1; then
    h=$({ cat "$sf"; printf 'sessions=%s\n' "$n"; } | sha256sum)
  else
    h=$({ cat "$sf"; printf 'sessions=%s\n' "$n"; } | shasum -a 256)
  fi
  h=${h%% *}
  [ "${#h}" -ge 8 ] || return 1
  printf '%s' "${h:0:8}"
}

# es_prepare <plan> — sets _ES_SF _ES_NSTEPS _ES_BYTES _ES_KBR _ES_RULE
# _ES_GROUPS _ES_NSESS _ES_HASH. rc 0 = split, 1 = whole. Makes no call.
#
# A request memo (lead review #11127 NOTE): rb_execute asks es_resume_pending,
# es_want_split and es_run in one stage, and each one calls es_prepare. The
# memo key is the build dir, the plan path and checksum, and the knob env
# values, so the settings read (es_knobs) and the steps-file write run once per
# stage. A changed plan, build dir or env knob, or a missing steps file, misses.
es_prepare() {
  local plan="${1:-}" mk=""
  if [ -n "${BUILD:-}" ] && [ -s "$plan" ]; then
    mk="$BUILD|$plan|$(cksum < "$plan" 2>/dev/null)|${LANE_GATE_DISABLE:-}|${EXECUTE_STEP_SPLIT_STEPS-}|${EXECUTE_STEP_SPLIT_KB-}|${EXECUTE_STEP_MAX_SESSIONS-}"
    if [ "${_ES_MEMO_KEY:-}" = "$mk" ] && [ -n "${_ES_SF:-}" ] && [ -e "$_ES_SF" ]; then
      return "${_ES_MEMO_RC:-1}"
    fi
  fi
  _ES_MEMO_KEY=""; _ES_MEMO_RC=1
  _ES_SF=""; _ES_NSTEPS=0; _ES_BYTES=0; _ES_KBR=0; _ES_RULE="rule=no-plan"; _ES_GROUPS=""; _ES_NSESS=0; _ES_HASH=""
  [ -n "$mk" ] || return 1
  _es_prepare_body "$plan"
  _ES_MEMO_RC=$?
  _ES_MEMO_KEY="$mk"
  return "$_ES_MEMO_RC"
}
_es_prepare_body() {
  local plan="$1" verdict
  es_knobs
  _ES_SF="$BUILD/execute-steps.plan.tsv"
  es_steps "$plan" > "$_ES_SF" 2>/dev/null || : > "$_ES_SF"
  _ES_NSTEPS=$(grep -c . "$_ES_SF")
  _ES_BYTES=$(wc -c < "$plan" | tr -d ' ')
  _ES_KBR=$(( (_ES_BYTES + 1023) / 1024 ))
  verdict=$(es_decide "$_ES_BYTES" "$_ES_NSTEPS" "$_ES_STEPS" "$_ES_KB")
  _ES_RULE=${verdict#* }
  case "$verdict" in split*) ;; *) return 1 ;; esac
  _ES_GROUPS=$(es_groups "$_ES_NSTEPS" "$_ES_MAX")
  _ES_NSESS=$(grep -c . <<<"$_ES_GROUPS")
  _ES_HASH=$(es_plan_hash "$_ES_SF" "$_ES_NSESS") || { _ES_RULE="rule=no-hash"; return 1; }
  return 0
}

es_want_split() { # es_want_split <plan>
  es_prepare "${1:-}" && return 0
  _es_log "whole ($_ES_RULE, $_ES_NSTEPS steps, $_ES_KBR KB)"
  return 1
}

# Every message line of the range, not only the subjects: a wip squash folds
# the step lines into one body.
_es_lines() { git log --format=%B "$BASE..HEAD" 2>/dev/null; }

es_resume_point() { # es_resume_point <hash8> <N>
  [ -n "${KEY:-}" ] && [ -n "${BASE:-}" ] || return 1
  local h="${1:-}" n kre k
  n=$(_es_int "${2:-}") || return 1
  case "$h" in ''|*[!0-9a-f]*) return 1 ;; esac
  kre=$(_es_kre)
  k=$(_es_lines | sed -nE "s/^${kre} step ([0-9]+)\/${n} \[p${h}\]: .*/\1/p" \
        | awk -v n="$n" '$1 + 0 >= 1 && $1 + 0 <= n + 0 && $1 + 0 > m { m = $1 + 0 } END { print m + 0 }')
  printf '%s\n' "${k:-0}"
}

# Pending needs a step line (done or partial) of THIS plan hash. Step lines of
# another hash only (a reworded task or VALIDATE line, or a changed
# EXECUTE_STEP_MAX_SESSIONS, after a finished split) keep the ordinary
# checkpoint skip: re-running every session there pays again for done work
# (lead review #11127 BLOCK money, case 2).
es_resume_pending() {
  [ -n "${KEY:-}" ] && [ -n "${BASE:-}" ] && [ -n "${BUILD:-}" ] || return 1
  es_prepare "$BUILD/plan.md" || return 1
  local kre k
  kre=$(_es_kre)
  grep -qE "^${kre} step [0-9]+/${_ES_NSESS} \[p${_ES_HASH}\]( partial)?: " <<<"$(_es_lines)" || return 1
  k=$(es_resume_point "$_ES_HASH" "$_ES_NSESS") || return 1
  [ "${k:-0}" -lt "$_ES_NSESS" ]
}

# es_relaunch_done [who] — rb_execute calls it after a whole execute call
# ended rc 0: a BH-9123 relaunch, or a whole first call of the stage (a
# checkpoint-brief start of a later build, a replan on branch). When the split
# is unfinished — es_run ran it in this process (_ES_RAN), or the branch
# carries a step line of this plan hash below N (es_resume_pending) — that
# whole session finished the plan: write the split's own N/N done line
# (es_commit_step, so work the session left staged rides it) so a later entry
# of rb_execute reads the split as finished and skips, instead of paying for
# sessions k+1..N again (lead review #11127 BLOCK money, the in-process case
# 1 and the cross-build checkpoint-brief case of c75b581c). rc 1 when no split
# is open or the commit failed; rc 0 otherwise.
es_relaunch_done() {
  local who="${1:-the whole relaunch}" k out
  if [ "${_ES_RAN:-}" != 1 ]; then
    es_resume_pending || return 1
  fi
  [ -n "${_ES_HASH:-}" ] && [ "${_ES_NSESS:-0}" -gt 0 ] 2>/dev/null || return 1
  k=$(es_resume_point "$_ES_HASH" "$_ES_NSESS" 2>/dev/null) || k=0
  [ "${k:-0}" -lt "$_ES_NSESS" ] || return 0
  if ! out=$(es_commit_step "$_ES_NSESS" "$_ES_NSESS" "finished by $who (BH-9123)" 0 "$_ES_HASH"); then
    _es_log "$who finished the split, but its $_ES_NSESS/$_ES_NSESS line did not commit"
    return 1
  fi
  _es_log "$who finished the split after step $k of $_ES_NSESS: $_ES_NSESS/$_ES_NSESS line $(git rev-parse --short=12 HEAD 2>/dev/null) ($out)"
  return 0
}

es_commit_step() { # es_commit_step <s> <N> <label> <rc> [hash8]
  local s="$1" n="$2" label="$3" rc="${4:-0}" h="${5:-${_ES_HASH:-}}" subj tok
  # The lane checkpoint's excludes (bin/lane-checkpoint.sh): build junk and
  # python bytecode never ride a machine commit.
  local -a ex=()
  for tok in ${CHECKPOINT_EXCLUDE:-node_modules .next}; do
    ex+=(":!$tok/*" ":!*/$tok/*")
  done
  ex+=(":(exclude)__pycache__/*" ":(exclude)*/__pycache__/*" ":(exclude)*.pyc" ":(exclude)*.pyo")
  # BH-9211: the build branch is pushed, so a step commit carries THE row
  # (gi_git), never the repo's local config or a lane default; the same rule
  # as bin/lane-checkpoint.sh. Missing lib = gi_git undefined = the commit
  # fails and nothing is pushed.
  # shellcheck source=bin/lib/git-identity.sh
  command -v gi_git >/dev/null 2>&1 \
    || . "$(dirname "${BASH_SOURCE[0]}")/git-identity.sh" 2>/dev/null \
    || . "${HARNESS:-${H:-}}/bin/lib/git-identity.sh" 2>/dev/null
  git add -A -- . "${ex[@]}" 2>/dev/null
  if [ "$rc" = 0 ]; then
    subj="${KEY:-?} step $s/$n [p$h]: $label"
    if git diff --cached --quiet 2>/dev/null; then
      gi_git commit -q --allow-empty --no-verify -m "$subj" >/dev/null 2>&1 || return 1
      echo marker; return 0
    fi
    gi_git commit -q --no-verify -m "$subj" >/dev/null 2>&1 || return 1
    echo committed; return 0
  fi
  if git diff --cached --quiet 2>/dev/null; then echo nochange; return 0; fi
  subj="${KEY:-?} step $s/$n [p$h] partial: $label"
  gi_git commit -q --no-verify -m "$subj" >/dev/null 2>&1 || return 1
  echo partial
}

es_note() { # es_note <s> <N> <first> <last> <steps-file> <resume-line>
  local s="$1" n="$2" first="$3" last="$4" sf="$5" resume="${6:-}"
  printf 'EXECUTE STEP %s OF %s. The plan is large, so the harness runs it as %s sessions and commits after each one.\n' "$s" "$n" "$n"
  [ -n "$resume" ] && printf '%s\n' "$resume"
  printf 'This session does ONLY these plan tasks:\n'
  awk -F'\t' -v a="$first" -v b="$last" '$1 >= a && $1 <= b { printf "- %s — %s\n", $2, $3 }' "$sf"
  printf 'Earlier tasks are already committed: run `git log --oneline %s..HEAD` and read them first. Later tasks run in later sessions; do not start them.\n' "${BASE:-main}"
  printf 'Run only your tasks'"'"' VALIDATE commands and APPEND their blocks to %s/validate.txt.\n' "${BUILD:-.}"
  printf 'If your tasks add the acceptance tests, append their failing output to %s/red.txt.\n' "${BUILD:-.}"
  printf 'Commit your work before you finish.\n'
  if [ "$s" = "$n" ]; then
    printf 'This is the LAST step: also run the repo'"'"'s load-bearing suites once, write %s/evidence-proposed.txt, and print your INTENT line.\n' "${BUILD:-.}"
  else
    printf 'Do not run the full load-bearing suites; the last step does.\n'
  fi
  printf -- '---\n\n'
}

# _es_handover <outfile> — execute-run.txt and its sidecars become a copy of
# the step outfile, so the result block reads that step as the session.
_es_handover() {
  local src="${1:-}" suf
  for suf in json session class noprogress ctxkill; do rm -f "$BUILD/execute-run.txt.$suf"; done
  [ -n "$src" ] || return 0
  cp -f "$src" "$BUILD/execute-run.txt" 2>/dev/null || : > "$BUILD/execute-run.txt"
  for suf in json session class noprogress ctxkill; do
    [ -e "$src.$suf" ] && cp -f "$src.$suf" "$BUILD/execute-run.txt.$suf"
  done
  return 0
}

es_run() { # es_run <plan> <model> <timeout> <prompt>
  local plan="${1:-}" model="${2:-}" timeout="${3:-}" prompt="${4:-}"
  _ES_RAN=""
  [ -n "${BUILD:-}" ] || return 1
  if ! es_prepare "$plan"; then
    _es_log "whole ($_ES_RULE) — es_run makes no call"
    return 1
  fi
  local sf="$_ES_SF" nsess="$_ES_NSESS" hash="$_ES_HASH" k start resume="" kre
  k=$(es_resume_point "$hash" "$nsess" 2>/dev/null) || k=0
  k=${k:-0}
  start=$((k + 1))
  kre=$(_es_kre)
  if [ "$k" -gt 0 ]; then
    resume="Steps 1..$k of this split are already committed on this branch."
  elif grep -qE "^${kre} step [0-9]+/[0-9]+ " <<<"$(_es_lines)"; then
    resume="This branch already carries step commits from an earlier run under another plan or split; read them before you edit."
  fi
  _es_log "split ($_ES_RULE, $_ES_NSTEPS steps, $_ES_KBR KB) -> $nsess sessions, starting at session $start (plan p$hash)"

  _es_handover ""
  if [ "$start" -gt "$nsess" ]; then
    printf 'EXECUTE_STEPS all %s sessions are already committed on this branch (plan p%s)\n' "$nsess" "$hash" > "$BUILD/execute-run.txt"
    _es_log "all $nsess sessions are already committed — no call"
    return 0
  fi
  : > "$BUILD/execute-run.txt"
  _ES_RAN=1
  # One header per attempt: a resume or a second attempt in the same build dir
  # appends, and the header says where each attempt starts.
  printf '=== execute steps attempt: sessions %s..%s of plan p%s ===\n' "$start" "$nsess" "$hash" >> "$BUILD/execute-steps-all.txt"

  local rem s first last label out rc outcome t1 f last_out="" final=0
  # fd 9, not stdin: the session under CC must never read the group list.
  while IFS=$'\t' read -r s first last <&9; do
    [ -n "$s" ] && [ "$s" -ge "$start" ] || continue
    # BH-11583: each session gets the full timeout; the steps share no budget.
    rem="$timeout"
    label=$(awk -F'\t' -v a="$first" '$1 == a { print $2 }' "$sf")
    [ -n "$label" ] || label="task $first"
    [ "$last" != "$first" ] && label="$label (+$((last - first)) more)"
    out="$BUILD/execute-step-$s-run.txt"
    # The sidecars of an earlier attempt of this step belong to that call.
    rm -f "$out"
    for f in "$out".*; do [ -e "$f" ] && rm -f "$f"; done
    t1=$(_es_now)
    rc=0
    CC execute "$model" "$rem" "$out" "$(es_note "$s" "$nsess" "$first" "$last" "$sf" "$resume")
$prompt" || rc=$?
    last_out="$out"
    { cat "$out" 2>/dev/null
      printf '=== end of execute step %s of %s (rc=%s) ===\n' "$s" "$nsess" "$rc"; } >> "$BUILD/execute-steps-all.txt"
    if ! outcome=$(es_commit_step "$s" "$nsess" "$label" "$rc" "$hash"); then
      _es_log "step $s commit FAILED — stopping"
      printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' "$s" "$nsess" "$first" "$last" "$rc" failed "$(git rev-parse --short=12 HEAD 2>/dev/null)" "$(( $(_es_now) - t1 ))" >> "$BUILD/execute-steps.txt"
      final=1
      break
    fi
    printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' "$s" "$nsess" "$first" "$last" "$rc" "$outcome" "$(git rev-parse --short=12 HEAD 2>/dev/null)" "$(( $(_es_now) - t1 ))" >> "$BUILD/execute-steps.txt"
    case "$outcome" in
      committed|marker) _es_log "step $s of $nsess committed $(git rev-parse --short=12 HEAD 2>/dev/null) ($outcome)" ;;
      partial)          _es_log "step $s of $nsess partial commit $(git rev-parse --short=12 HEAD 2>/dev/null) (rc=$rc)" ;;
      *)                _es_log "step $s of $nsess made no commit (rc=$rc)" ;;
    esac
    if [ "$rc" != 0 ]; then
      _es_log "stopped at step $s of $nsess (rc=$rc)"
      final=$rc
      break
    fi
  done 9<<<"$_ES_GROUPS"
  _es_handover "$last_out"
  return "$final"
}
