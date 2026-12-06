#!/bin/bash
# bin/lib/pool-stage.sh — a pool build's stage hand-off and its soft cap
# (BH-9065). Sourced by bin/run-build.sh on a pool machine; never executed.
#
# TWO ANSWERS THAT ARE NOT VERDICTS. Both end this machine's part of the build
# and ask the hub to re-offer the key. The hub reap (bin/fly-pool.sh, `pool
# stage re-offer`) requeues the key with no deferral, death, CI-repair,
# EXECUTE_EMPTY or abandon count changed.
#
#   PLANNED stage=plan <KEY>
#     The job carried `stage:"plan"` (RB_STAGE_ONLY=plan): the hub spawned it on
#     a `model`-class machine because row lane.fly-pool.<p>.vm_class maps
#     `plan=model`. After the plan and its gates, the plan is published to the
#     coordination DB (the same /api/preplans row bin/run-preplan.sh writes),
#     and the hub re-offers the key as `stage:"execute"` on a compute machine.
#     That machine adopts the plan through the existing preplan relay
#     (PREPLAN_HIT, no PLAN call). A publish that fails hands nothing off: the
#     build goes on here, whole, as it did before this file.
#
#   CAPPED stage=<stage> after=<n>s
#     The job carried `soft_cap_s` (POOL_SOFT_CAP_S, row
#     lane.fly-pool.<p>.machine_soft_cap_s) and this machine has been up that
#     long. CC() asks ps_cap_due at each model-session boundary and clamps a
#     session's timeout to the time left. At the cap: the branch is
#     checkpointed and pushed (bin/lane-checkpoint.sh, the same wip commit a
#     dead lane leaves, which the next build resumes from), the plan is
#     published, brief.md is written, THEN the RESULT. "Landed" is read from
#     the tree, not from lane-checkpoint's rc (rc 0 also means "switched off"):
#     nothing uncommitted outside its excludes, and origin/<branch> is HEAD. A
#     checkpoint that did not land writes no CAPPED: the build goes on with its
#     full session timeouts, and the next boundary tries again.
#     Once the PR is open (RB_PR_OPEN, set by bin/lib/rb/pr.sh) the cap is off:
#     a CAPPED there would hide PR_CREATED and re-offer a key that has a PR.
#     BH-11442: the cap is also off once the last gate is green
#     (RB_CAP_GATES_GREEN, set by bin/lib/rb/pr.sh after the selection gate
#     block). The work is done there; a cap before the PR create (the pre-open
#     PR-body fix turn) only threw a green round away (BH-11255).
#
# The clock is the machine's own uptime (/proc/uptime): a Fly machine boots at
# spawn, and a reused machine keeps counting, which is the point of a
# per-machine cap. PS_UPTIME_S overrides it for the suites.
# BH-11442: the cap bounds model work, so the wall time of the deterministic
# gate runs (the pre-push gate and the selection gate, timed by ps_gate_run into
# $BUILD/cap-gate-seconds.tsv) is taken off that clock: ps_work_s. Knob
# POOL_CAP_EXCLUDE_GATES (row lane.fly-pool.<p>.pool_cap_exclude_gates, 1 = on)
# puts the gate time back on the clock at 0. RESULT keeps the real uptime.
#
# Reads the caller's BUILD, WT, BRANCH, BASE, PROJECT, KEY, HARNESS, and its
# RESULT/STAMP functions. Every function returns 0/1 and never exits.

# ps_uptime -> whole seconds this machine has been up, or nothing.
ps_uptime() {
  local u="${PS_UPTIME_S:-}"
  [ -n "$u" ] || u=$(cut -d' ' -f1 /proc/uptime 2>/dev/null)
  u="${u%%.*}"
  [[ "$u" =~ ^[0-9]+$ ]] && printf '%s\n' "$u"
}

# ps_knob <ENV> <fallback> -> the fly-pool lane knob, else the env of that
# name, a whole number, else the fallback (the _sg_knob shape of
# bin/lib/selection-gate.sh). Resolved in a subshell so lane-gate.sh's globals
# stay out.
ps_knob() {
  local root="${HARNESS:-${H:-}}" v=""
  if [ -n "$root" ] && [ -r "$root/bin/lib/lane-gate.sh" ]; then
    v=$( . "$root/bin/lib/lane-gate.sh" 2>/dev/null && lane_knob fly-pool "$1" "${PROJECT:-}" 2>/dev/null )
  fi
  [ -n "$v" ] || v="${!1:-}"
  case "$v" in ''|*[!0-9]*) v=$2 ;; esac
  printf '%s\n' "$v"
}

# _ps_now -> epoch seconds (PS_NOW is the suites' clock seam, not a knob).
_ps_now() {
  local n="${PS_NOW:-}"
  [[ "$n" =~ ^[0-9]+$ ]] || n=$(date +%s)
  printf '%s\n' "$n"
}

# ps_gate_run <name> <cmd...> -> runs the command in this shell and returns its
# rc. Appends `<name>\t<seconds>` to $BUILD/cap-gate-seconds.tsv (BH-11442).
ps_gate_run() {
  local name="${1:-gate}" t0 t1 rc=0
  shift
  t0=$(_ps_now)
  "$@" || rc=$?
  t1=$(_ps_now)
  if [ -n "${BUILD:-}" ] && [ -d "$BUILD" ] && [ "$t1" -ge "$t0" ] 2>/dev/null; then
    printf '%s\t%s\n' "$name" "$(( t1 - t0 ))" >> "$BUILD/cap-gate-seconds.tsv"
  fi
  return "$rc"
}

# ps_gate_s -> the gate seconds recorded in this build dir, or 0. A malformed
# line is ignored.
ps_gate_s() {
  local f="${BUILD:-}/cap-gate-seconds.tsv"
  { [ -n "${BUILD:-}" ] && [ -s "$f" ]; } || { echo 0; return 0; }
  awk -F'\t' 'NF == 2 && $2 ~ /^[0-9]+$/ { s += $2 } END { print s + 0 }' "$f" 2>/dev/null || echo 0
}

# _ps_xg -> sets _PS_XG once per build shell: 1 when gate time is off the clock.
# POOL_CAP_EXCLUDE_GATES, row lane.fly-pool.<p>.pool_cap_exclude_gates; the 1
# is the documented fallback of that row.
_ps_xg() { [ -n "${_PS_XG:-}" ] || _PS_XG=$(ps_knob POOL_CAP_EXCLUDE_GATES 1); }

# ps_work_s -> the seconds on the cap clock: uptime minus the gate seconds
# (never below 0), or the uptime when the knob is 0. Nothing when no uptime.
ps_work_s() {
  local u g
  u=$(ps_uptime) || return 1
  _ps_xg
  if [ "$_PS_XG" = 1 ]; then
    g=$(ps_gate_s); u=$(( u - g )); [ "$u" -ge 0 ] || u=0
  fi
  printf '%s\n' "$u"
}

# ps_cap_keep_plan <brief-file> -> rc 0 when this build is the re-offer of a
# capped round whose plan was done and published (BH-11442): the brief is
# there, it says `- plan published for the next machine: yes`, the cap was not
# at the plan stage, and POOL_CAP_KEEP_PLAN (row
# lane.fly-pool.<p>.pool_cap_keep_plan; 1 is its documented fallback) is 1.
# The preplan adopt block (config/rb-plan.d/1000-preplan-adopt.txt) then keeps
# that plan when main only moved in its planned files, so the split execute
# resumes at the next session of the same plan hash.
ps_cap_keep_plan() {
  local f="${1:-}" st
  { [ -n "$f" ] && [ -s "$f" ]; } || return 1
  grep -qx -- '- plan published for the next machine: yes' "$f" 2>/dev/null || return 1
  st=$(sed -n 's/^- capped at stage: \([^,]*\),.*/\1/p' "$f" 2>/dev/null | head -1)
  { [ -n "$st" ] && [ "$st" != plan ]; } || return 1
  [ "$(ps_knob POOL_CAP_KEEP_PLAN 1)" = 1 ]
}

# ps_cap_s -> the cap in seconds, or nothing when off (absent, 0, not a number).
ps_cap_s() {
  local c="${POOL_SOFT_CAP_S:-}"
  [[ "$c" =~ ^[0-9]+$ ]] && [ "$c" -gt 0 ] && printf '%s\n' "$c"
}

# ps_cap_due -> rc 0 when the cap is on and reached. Only in the build's own
# shell: a backgrounded review lens that hit it would end only its subshell,
# so the lens runs on and the parent's next boundary caps the build.
# PS_MAIN_PID names the build's shell when it is not $$ (the suites).
ps_cap_due() {
  local c u
  [ -z "${RB_PR_OPEN:-}" ] || return 1
  [ -z "${RB_CAP_GATES_GREEN:-}" ] || return 1
  [ "${BASHPID:-$$}" = "${PS_MAIN_PID:-$$}" ] || return 1
  c=$(ps_cap_s) || return 1
  _ps_xg
  u=$(ps_work_s) || return 1
  [ "$u" -ge "$c" ]
}

# ps_cap_clamp <timeout-s> -> the timeout, cut to the time left before the cap.
# Unchanged when the cap is off, when the PR is open or the last gate is green
# (RB_CAP_GATES_GREEN), and when the cap is
# already reached: CC() gets here past the cap only when ps_cap_fire could not
# land the checkpoint, and that build goes on with its full timeout.
ps_cap_clamp() {
  local to="${1:-}" c u left
  [[ "$to" =~ ^[0-9]+$ ]] || { printf '%s\n' "$to"; return 0; }
  [ -z "${RB_PR_OPEN:-}" ] || { printf '%s\n' "$to"; return 0; }
  [ -z "${RB_CAP_GATES_GREEN:-}" ] || { printf '%s\n' "$to"; return 0; }
  c=$(ps_cap_s) && u=$(ps_work_s) || { printf '%s\n' "$to"; return 0; }
  left=$(( c - u )); [ "$left" -ge 1 ] || { printf '%s\n' "$to"; return 0; }
  [ "$left" -lt "$to" ] && to="$left"
  printf '%s\n' "$to"
}

# ps_plan_publish -> rc 0 when $BUILD/plan.md is published as this key's
# pre-plan (the record shape bin/run-preplan.sh publishes). rc 1 otherwise.
ps_plan_publish() {
  local d="$BUILD/handoff-plan" f
  [ -s "$BUILD/plan.md" ] || return 1
  command -v preplan_put >/dev/null 2>&1 || . "$HARNESS/bin/jobs-client.sh" 2>/dev/null
  command -v preplan_put >/dev/null 2>&1 && command -v preplan_record >/dev/null 2>&1 || return 1
  rm -rf "$d"; mkdir -p "$d" || return 1
  cp -f "$BUILD/plan.md" "$d/plan.md" || return 1
  for f in ticket-fp plan-thread-at; do [ -s "$BUILD/$f" ] && cp -f "$BUILD/$f" "$d/$f"; done
  printf '%s\n' "$KEY" > "$d/key"
  preplan_record "$d" "$WT" "$BASE" || return 1
  preplan_put "$PROJECT" "$KEY" "$d" >/dev/null
}

# ps_plan_handoff -> rc 0 when this is a plan-stage job and the plan is handed
# off (RESULT written; the caller exits 0). rc 1 = go on and execute here.
ps_plan_handoff() {
  [ "${RB_STAGE_ONLY:-}" = plan ] || return 1
  if ps_plan_publish; then
    echo "$(STAMP) [$PROJECT/$KEY] STAGE hand-off: plan published — the hub re-offers $KEY as execute on a compute machine" >> "$BUILD/pipeline.log"
    RESULT "PLANNED stage=plan $KEY"
    return 0
  fi
  echo "$(STAMP) [$PROJECT/$KEY] STAGE hand-off refused: the plan could not be published (http ${JOBS_HTTP:-none}) — executing on this machine" >> "$BUILD/pipeline.log"
  return 1
}

# ps_tree_landed -> rc 0 when the worktree's work is on origin: nothing
# uncommitted outside lane-checkpoint's excludes, and origin/$BRANCH is HEAD
# (lane-checkpoint moves that ref only after its push lands).
ps_tree_landed() {
  local -a ex=() ; local tok head remote
  for tok in ${CHECKPOINT_EXCLUDE:-node_modules .next}; do ex+=(":!$tok/*" ":!*/$tok/*"); done
  ex+=(":(exclude)__pycache__/*" ":(exclude)*/__pycache__/*" ":(exclude)*.pyc" ":(exclude)*.pyo")
  [ -z "$(git -C "$WT" status --porcelain --untracked-files=all -- . "${ex[@]}" 2>/dev/null)" ] || return 1
  head=$(git -C "$WT" rev-parse -q --verify HEAD 2>/dev/null) || return 1
  remote=$(git -C "$WT" rev-parse -q --verify "refs/remotes/origin/$BRANCH" 2>/dev/null) || return 1
  [ "$head" = "$remote" ]
}

# ps_cap_fire <stage> -> rc 0 when the build is capped (RESULT written; the
# caller exits 3). rc 1 when the checkpoint did not land: no CAPPED.
ps_cap_fire() {
  local stage="${1:-unknown}" u c rc=0 head="" wip=0 pub=no before="" sig=""
  u=$(ps_uptime); c=$(ps_cap_s)
  # BH-9778: the cap signature and the hand-over note (soft: no lib, no lines).
  command -v pcf_sig_line >/dev/null 2>&1 || . "$HARNESS/bin/lib/pool-cap-forward.sh" 2>/dev/null || . "${BASH_SOURCE[0]%/*}/pool-cap-forward.sh" 2>/dev/null || true
  command -v chn_note >/dev/null 2>&1 || . "$HARNESS/bin/lib/cap-handover-note.sh" 2>/dev/null || . "${BASH_SOURCE[0]%/*}/cap-handover-note.sh" 2>/dev/null || true
  if [ -n "${WT:-}" ] && [ -n "${BRANCH:-}" ] && git -C "$WT" rev-parse --git-dir >/dev/null 2>&1; then
    before=$(git -C "$WT" rev-parse -q --verify HEAD 2>/dev/null)
    "$HARNESS/bin/lane-checkpoint.sh" "$BUILD" "$WT" "$BRANCH" cap >/dev/null 2>&1 || rc=$?
    if [ "$rc" != 0 ]; then
      echo "$(STAMP) [$PROJECT/$KEY] SOFT CAP reached (${u:-?}s of ${c:-?}s) but the checkpoint did not land (rc $rc) — not capped, the build goes on" >> "$BUILD/pipeline.log"
      return 1
    fi
    if ! ps_tree_landed; then
      echo "$(STAMP) [$PROJECT/$KEY] SOFT CAP reached (${u:-?}s of ${c:-?}s) but the tree is not on origin/$BRANCH (checkpoint skipped or switched off) — not capped, the build goes on" >> "$BUILD/pipeline.log"
      return 1
    fi
    head=$(git -C "$WT" rev-parse --short=12 HEAD 2>/dev/null)
    wip=$(git -C "$WT" log --format=%s "$BASE..HEAD" 2>/dev/null | grep -c '^wip: checkpoint ')
    command -v pcf_sig_line >/dev/null 2>&1 && sig=$(pcf_sig_line "$stage" "${c:-0}" "$(git -C "$WT" rev-parse 'HEAD^{tree}' 2>/dev/null)" "$(pcf_progress "$WT" "$BASE" "$before" "${u:-}")")
  fi
  [ "$stage" != plan ] && ps_plan_publish && pub=yes
  {
    echo "# Soft-cap brief — $KEY"
    echo
    echo "- capped at stage: $stage, after ${u:-?}s (cap ${c:-?}s)"
    echo "- branch: ${BRANCH:-none}${head:+ at $head} (${wip} wip checkpoint commit(s), pushed)"
    echo "- plan published for the next machine: $pub"
    echo "- build dir on this machine: $(basename "$BUILD")"
    [ -z "$sig" ] || echo "$sig"
    _ps_xg; echo "- gate seconds off the cap clock: $([ "$_PS_XG" = 1 ] && ps_gate_s || echo 0)"
    echo
    command -v chn_note >/dev/null 2>&1 && { chn_note "$BUILD"; echo; }
    echo "Last pipeline lines:"
    tail -5 "$BUILD/pipeline.log" 2>/dev/null | sed 's/^/    /'
  } > "$BUILD/brief.md"
  echo "$(STAMP) [$PROJECT/$KEY] SOFT CAP reached at $stage after ${u:-?}s — branch checkpointed, brief.md written, the hub re-offers $KEY on a fresh machine" >> "$BUILD/pipeline.log"
  RESULT "CAPPED stage=$stage after=${u:-0}s"
  return 0
}
