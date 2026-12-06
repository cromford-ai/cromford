#!/bin/bash
# bin/lib/selection-gate.sh — the builder's pre-PR selection gate (BH-8062,
# shape B). Sourced by bin/lib/rb/pr.sh after the prepush gate and before the
# push, never executed.
#
# sg_block runs bin/selection-gate.sh (the merge-queue batch's selection for
# this head, on the fleet test host) in the checkout, copies its gate.txt to
# $BUILD/gate.txt and logs one `SELECTION-GATE rc=<rc> suites=<n> red=<list>`
# line. Then:
#   green, could-not-run, no-selection  SG_MARKER is set to the record the lead
#       review reads, `<!-- selection-gate: head=<40-hex> suites=<n> rc=<rc> -->`,
#       and it returns 0: the build goes on to the push. could-not-run and
#       no-selection are never green: the marker says which, and the batch
#       stays the backstop.
#   red  sg_notice posts one board comment that names the red suites, RESULT
#       is `GATE_RED <n> red: <suites>; see <build>/gate.txt`, and it returns 6.
#       The caller exits 6: nothing is pushed and no PR opens.
#   unattributed (BH-9061)  red, but gate.txt's baseline: starts
#       `could-not-run`: the base run never ran, so the gate cannot say the reds
#       are this diff's. $BUILD/gate.txt gets `unattributed: <suites>`, one log
#       line, the could-not-run alert, an rc=could-not-run marker plus one
#       sentence that names the suites, and it returns 0: the PR opens and the
#       merge queue is the gate of record. No RESULT, no notice.
# A checkout with no executable bin/selection-gate.sh (every other project) is
# not gated: one log line, rc 0, no marker. The knob SELECTION_GATE at 0 (in a
# checkout that has the gate): the gate does not run; sg_off_gate writes an
# rc=off gate.txt, SG_MARKER carries the rc=off record, which the lead review
# accepts, and it returns 0 with no alert.
#
# KNOBS (fly-pool lane, `lane_knob fly-pool <ENV> "$PROJECT"`, else the env,
# else the fallback named on each read): SELECTION_GATE, SELECTION_GATE_TIMEOUT_S,
# SELECTION_GATE_P, SELECTION_GATE_FIX_TIMEOUT_S (the bound on that fix turn), SELECTION_GATE_FIX_ROUNDS (0 = a red ends the build; 1 = one
# fix turn through CC, then the gate runs again), SELECTION_GATE_CNR_ALERT and
# SELECTION_GATE_CNR_KEEP_DAYS (sg_cnr_alert, r3 F4), SELECTION_GATE_WHY_MAX,
# SELECTION_GATE_RUN_TAIL_LINES and, BH-8901, SELECTION_GATE_BASELINE_RUN,
# SELECTION_GATE_BASELINE_TIMEOUT_S and SELECTION_GATE_BASELINE_KEEP_DAYS and,
# BH-9061, SELECTION_GATE_BASELINE_RESERVE_PAD_S and SELECTION_GATE_MAIN_TIMEOUT_MIN_S and, BH-9177,
# SELECTION_GATE_SUITE_REUSE, SELECTION_GATE_RERUN_RED and SELECTION_GATE_IMAGE_PROBE_S and, BH-9697,
# SELECTION_GATE_FRESH_MAIN, SELECTION_GATE_FRESH_FETCH_S, SELECTION_GATE_SUITE_QUARANTINE and
# SELECTION_GATE_QUARANTINE_MAX_NEW and, BH-9779, SELECTION_GATE_RETRY_OUTSIDE,
# SELECTION_GATE_RETRY_TIMEOUT_S and SELECTION_GATE_RETRY_MAX (_sg_run).
# A suite red once outside the change's impact set and green on its one retry
# (step 7, BH-9779) leaves red:; SG_MARKER gets one sentence that names it.
# A suite quarantined by the gate (red on the head and on main, BH-9697) is
# gate.txt's quarantined:, not red: or baseline-red:; the log line gets
# quarantined=<n>.
# A suite red on the merge base too is gate.txt's baseline-red:, not red: the
# log line gets baseline-red=<n> and SG_MARKER one sentence after the marker.
#
# The caller provides STAMP, RESULT, PROJECT, KEY, BUILD, BASE and, for the
# notice, TICKET, BUILDER_DIRECT_ON and HARNESS. The root is ${HARNESS:-${H:-}}
# only (D43): with none, the knobs fall back and no notice is posted.

# _sg_knob <ENV> <fallback> — the fly-pool lane knob, else the env of that
# name, a whole number, else the fallback. Resolved in a subshell so
# lane-gate.sh's globals stay out.
_sg_knob() {
  local root="${HARNESS:-${H:-}}" v=""
  if [ -n "$root" ] && [ -r "$root/bin/lib/lane-gate.sh" ]; then
    v=$( . "$root/bin/lib/lane-gate.sh" 2>/dev/null && lane_knob fly-pool "$1" "${PROJECT:-}" 2>/dev/null )
  fi
  [ -n "$v" ] || v="${!1:-}"
  case "$v" in ''|*[!0-9]*) v=$2 ;; esac
  printf '%s' "$v"
}

_sg_log() { echo "$(STAMP) [${PROJECT:-}/${KEY:-}] $1" >> "$BUILD/pipeline.log"; }

# _sg_field <gate.txt> <name> — one field of gate.txt.
_sg_field() { sed -n "s/^$2: //p" "$1" 2>/dev/null | head -n 1; }

# sg_marker <gate.txt> [<unattributed list>] — the PR-body record for a
#   non-red gate.txt, or nothing when its head or count is unreadable (the lead
#   review then reads "missing"). An rc 1 gate.txt with an `unattributed:` list
#   (BH-9061; the second argument stands in for a field that could not be
#   written) is rc=could-not-run: the gate could not attribute its reds.
sg_marker() {
  local g="${1:-}" h n r u
  h=$(_sg_field "$g" head); n=$(_sg_field "$g" suites); r=$(_sg_field "$g" rc)
  [[ "$h" =~ ^[0-9a-f]{40}$ ]] && [[ "$n" =~ ^[0-9]+$ ]] || return 1
  if [ "$r" = 1 ]; then
    u=$(_sg_field "$g" unattributed); [ -n "$u" ] || u="${2:-}"
    [ -n "$u" ] && [ "$u" != - ] || return 1
    r=could-not-run
  fi
  case "$r" in 0|could-not-run|no-selection|off) ;; *) return 1 ;; esac
  printf '<!-- selection-gate: head=%s suites=%s rc=%s -->' "$h" "$n" "$r"
}

# sg_marker_replace <body> <marker> — PURE. The PR body with its selection-gate
#   record set to <marker> (r3, F3: a resolver fix round pushed a new head):
#   the first `<!-- selection-gate: … -->` becomes <marker>, every later one is
#   dropped (a line left empty by a drop is dropped with it), and a body with
#   none gets <marker> appended on its own line. Every other byte is kept, a
#   trailing \r included. stdout: the new body, no trailing newline added.
sg_marker_replace() {
  local body="${1:-}" mk="${2:-}" re='^(.*)<!--[[:space:]]*selection-gate:[^>]*>(.*)$' ph=$'\001' out=() lines=() l had seen=0 first=1 res=""
  mapfile -t lines <<<"$body"
  for l in "${lines[@]}"; do
    had=0
    while [[ "$l" =~ $re ]]; do l="${BASH_REMATCH[1]}$ph${BASH_REMATCH[2]}"; had=1; done
    if [ "$had" = 1 ]; then
      if [ "$seen" = 0 ]; then l="${l/$ph/$mk}"; seen=1; fi
      l="${l//$ph/}"
      [ "$l" = "" ] || [ "$l" = $'\r' ] && continue
    fi
    out+=("$l")
  done
  for l in "${out[@]}"; do
    if [ "$first" = 1 ]; then res="$l"; first=0; else res+=$'\n'"$l"; fi
  done
  if [ "$seen" = 0 ]; then
    if [ -n "$body" ]; then res+=$'\n'"$mk"; else res="$mk"; fi
  fi
  printf '%s' "$res"
}

# sg_cnr_alert <gate.txt> — F4 (r3). A could-not-run gate.txt, with the knob
#   SELECTION_GATE_CNR_ALERT at 1, writes ONE ALERTS.log line per box per UTC
#   day: the pool image has no test-host route, and a build that cannot reach
#   the host must not be silent. The day marker is
#   $root/state/selection-gate/cnr-<yyyymmdd>, made with mkdir (atomic, so two
#   builds on one box race to one line). Markers older than
#   SELECTION_GATE_CNR_KEEP_DAYS (default 14) days are deleted on the same call. Through bin/alert-line.sh only (no alert-line.sh:
#   one pipeline.log line, and no marker, so a later build tries again). rc 0
#   always (fail-open). A why that carries the runner's reason
#   (`<token>: <remote-gate line>`) is the alert's cause, so the generic
#   `Needed:` hint is left out; a bare token keeps it.
#   BH-9061: a gate.txt with an `unattributed:` list writes its own line, once
#   per box per UTC day, under its own marker cnr-unattributed-<yyyymmdd>, so a
#   could-not-run line that day does not hide it (nor it the could-not-run line).
sg_cnr_alert() {
  local g="${1:-}" root="${HARNESS:-${H:-}}" why day dir host msg keep u bs n
  [ -n "$root" ] || return 0
  u=$(_sg_field "$g" unattributed); case "$u" in -) u="" ;; esac
  [ "$(_sg_field "$g" rc)" = could-not-run ] || [ -n "$u" ] || return 0
  [ "$(_sg_knob SELECTION_GATE_CNR_ALERT 1)" = 1 ] || return 0   # lane.fly-pool.selection_gate_cnr_alert
  dir="$root/state/selection-gate"; mkdir -p "$dir" 2>/dev/null || return 0
  keep=$(_sg_knob SELECTION_GATE_CNR_KEEP_DAYS 14)   # lane.fly-pool.selection_gate_cnr_keep_days
  find "$dir" -maxdepth 1 -name 'cnr-*' -mtime "+$keep" -exec rm -rf {} + 2>/dev/null
  day=$(date -u +%Y%m%d)
  if [ "$(_sg_field "$g" rc)" != could-not-run ]; then
    mkdir "$dir/cnr-unattributed-$day" 2>/dev/null || return 0
    bs=$(_sg_field "$g" baseline); host=$(hostname 2>/dev/null || echo unknown-host)
    n=$(tr ',' '\n' <<<"$u" | grep -c .)
    msg="SELECTION GATE COULD NOT ATTRIBUTE $n red suite(s) on $host: the base run ${bs:-could-not-run}. Builds open PRs; the merge queue is the gate of record."
    if [ -x "$root/bin/alert-line.sh" ]; then
      HARNESS="$root" "$root/bin/alert-line.sh" --id "selection-gate-unattributed-$host-$day" "$msg" >/dev/null 2>&1
      _sg_log "SELECTION-GATE unattributed alert written ($bs)"
    else
      rmdir "$dir/cnr-unattributed-$day" 2>/dev/null
      _sg_log "SELECTION-GATE unattributed, and no bin/alert-line.sh to say so"
    fi
    return 0
  fi
  mkdir "$dir/cnr-$day" 2>/dev/null || return 0
  why=$(_sg_field "$g" why); host=$(hostname 2>/dev/null || echo unknown-host)
  msg="SELECTION GATE COULD NOT RUN on $host: ${why:-unknown}. Builds open PRs with no pre-PR selection run; the batch is the only check."
  case "$why" in *": "*) ;; *) msg+=" Needed: a test-host route on the builder image (flyctl + test-host cert), from an operator." ;; esac
  if [ -x "$root/bin/alert-line.sh" ]; then
    HARNESS="$root" "$root/bin/alert-line.sh" --id "selection-gate-cnr-$host-$day" "$msg" >/dev/null 2>&1
    _sg_log "SELECTION-GATE could-not-run alert written ($why)"
  else
    rmdir "$dir/cnr-$day" 2>/dev/null
    _sg_log "SELECTION-GATE could-not-run, and no bin/alert-line.sh to say so"
  fi
  return 0
}

# sg_off_gate <tree> <outdir> — the gate.txt of a gate the knob turned off, in
#   the 9-field format of bin/selection-gate.sh write_gate (rc `off`), through
#   a temp file and one rename. rc 1, and no file, when <tree> has no HEAD.
sg_off_gate() {
  local tree="${1:-.}" od="${2:-}" h t
  h=$(git -C "$tree" rev-parse HEAD 2>/dev/null) || h=""
  [[ "$h" =~ ^[0-9a-f]{40}$ ]] && [ -n "$od" ] || return 1
  mkdir -p "$od" 2>/dev/null || return 1
  t="$od/gate.txt.tmp.$$"
  printf 'head: %s\nbase: -\nsuites: 0\nrc: off\nred: -\nnoted: -\nmode: -\nwhy: SELECTION_GATE=0\nquarantine: -\n' "$h" > "$t" \
    && mv -f "$t" "$od/gate.txt" || { rm -f "$t"; return 1; }
}

# _sg_run <timeout> <par> — one run of the gate; its exit code. Next to
#   $BUILD/gate.txt it writes $BUILD/gate-run.tail.txt, the last
#   SELECTION_GATE_RUN_TAIL_LINES lines of run.txt with every line that holds a
#   Fly token replaced by `<token line dropped>` (the pool record carries both
#   files to the hub; run.txt stays on the machine).
_sg_run() {
  local rc=0 n t
  rm -rf "$BUILD/selection-gate"
  # lane.fly-pool.selection_gate_baseline_run, lane.fly-pool.selection_gate_baseline_timeout_s,
  # lane.fly-pool.selection_gate_baseline_keep_days (BH-8901),
  # lane.fly-pool.selection_gate_baseline_reserve_pad_s, lane.fly-pool.selection_gate_main_timeout_min_s (BH-9061),
  # lane.fly-pool.selection_gate_suite_reuse, lane.fly-pool.selection_gate_rerun_red,
  # lane.fly-pool.selection_gate_image_probe_s (BH-9177; the suite ledger, bin/lib/selection-gate-reuse.sh),
  # lane.fly-pool.selection_gate_fresh_main, lane.fly-pool.selection_gate_fresh_fetch_s,
  # lane.fly-pool.selection_gate_suite_quarantine, lane.fly-pool.selection_gate_quarantine_max_new (BH-9697)
  # lane.fly-pool.selection_gate_retry_outside, lane.fly-pool.selection_gate_retry_timeout_s,
  # lane.fly-pool.selection_gate_retry_max (BH-9779; step 7, bin/lib/selection-gate-retry.sh)
  SELECTION_GATE_WHY_MAX=$(_sg_knob SELECTION_GATE_WHY_MAX 160) \
    SELECTION_GATE_BASELINE_RUN=$(_sg_knob SELECTION_GATE_BASELINE_RUN 1) \
    SELECTION_GATE_BASELINE_TIMEOUT_S=$(_sg_knob SELECTION_GATE_BASELINE_TIMEOUT_S 900) \
    SELECTION_GATE_BASELINE_KEEP_DAYS=$(_sg_knob SELECTION_GATE_BASELINE_KEEP_DAYS 2) \
    SELECTION_GATE_BASELINE_RESERVE_PAD_S=$(_sg_knob SELECTION_GATE_BASELINE_RESERVE_PAD_S 60) \
    SELECTION_GATE_MAIN_TIMEOUT_MIN_S=$(_sg_knob SELECTION_GATE_MAIN_TIMEOUT_MIN_S 300) \
    SELECTION_GATE_SUITE_REUSE=$(_sg_knob SELECTION_GATE_SUITE_REUSE 1) \
    SELECTION_GATE_RERUN_RED=$(_sg_knob SELECTION_GATE_RERUN_RED 1) \
    SELECTION_GATE_IMAGE_PROBE_S=$(_sg_knob SELECTION_GATE_IMAGE_PROBE_S 60) \
    SELECTION_GATE_FRESH_MAIN=$(_sg_knob SELECTION_GATE_FRESH_MAIN 1) \
    SELECTION_GATE_FRESH_FETCH_S=$(_sg_knob SELECTION_GATE_FRESH_FETCH_S 60) \
    SELECTION_GATE_SUITE_QUARANTINE=$(_sg_knob SELECTION_GATE_SUITE_QUARANTINE 1) \
    SELECTION_GATE_QUARANTINE_MAX_NEW=$(_sg_knob SELECTION_GATE_QUARANTINE_MAX_NEW 3) \
    SELECTION_GATE_RETRY_OUTSIDE=$(_sg_knob SELECTION_GATE_RETRY_OUTSIDE 1) \
    SELECTION_GATE_RETRY_TIMEOUT_S=$(_sg_knob SELECTION_GATE_RETRY_TIMEOUT_S 600) \
    SELECTION_GATE_RETRY_MAX=$(_sg_knob SELECTION_GATE_RETRY_MAX 3) \
    SUITE_REUSE_RUN_KEY="$(basename "$BUILD")-selection-$(date +%s)" \
    bin/selection-gate.sh --tree . --base "$BASE" --out "$BUILD/selection-gate" --timeout "$1" -P "$2" \
    > "$BUILD/selection-gate.txt" 2>&1 || rc=$?   # lane.fly-pool.selection_gate_why_max
  if [ -s "$BUILD/selection-gate/gate.txt" ]; then cp -f "$BUILD/selection-gate/gate.txt" "$BUILD/gate.txt"
  else rm -f "$BUILD/gate.txt"; fi
  rm -f "$BUILD/gate-run.tail.txt"
  if [ -f "$BUILD/selection-gate/run.txt" ]; then
    n=$(_sg_knob SELECTION_GATE_RUN_TAIL_LINES 40)   # lane.fly-pool.selection_gate_run_tail_lines
    [ "$n" -ge 1 ] 2>/dev/null || n=40
    t="$BUILD/gate-run.tail.txt.tmp.$$"
    tail -n "$n" "$BUILD/selection-gate/run.txt" | sed -E '/FlyV1|fm2_/s/.*/<token line dropped>/' > "$t" \
      && mv -f "$t" "$BUILD/gate-run.tail.txt" || rm -f "$t"
  fi
  return "$rc"
}

# sg_notice — one board comment for a red gate, built from $BUILD/gate.txt
#   only (a fixed template, no model). Only on a GitHub-Issues board with the
#   builder's direct path armed (the pb_notice condition); anywhere else rc 4
#   and the results sweep posts it (prompts/cromford.md, GATE_RED). A
#   second call for the same build posts nothing ($BUILD/gate-red-noticed).
#   rc 0 posted (SG_NOTED holds "<repo>#<num>"), 1 the post failed, 3 already
#   posted, 4 not this path.
sg_notice() {
  local root="${HARNESS:-${H:-}}" g="$BUILD/gate.txt" red n bp repo num bf
  SG_NOTED=""
  [ -e "$BUILD/gate-red-noticed" ] && { SG_NOTED=$(cat "$BUILD/gate-red-noticed" 2>/dev/null); return 3; }
  [ "${BUILDER_DIRECT_ON:-0}" = 1 ] && [ -n "$root" ] && [ -x "$root/bin/fleet-conf.sh" ] || return 4
  red=$(_sg_field "$g" red); [ -n "$red" ] && [ "$red" != - ] || return 4
  n=$(tr ',' '\n' <<<"$red" | grep -c .)
  bp=$("$root/bin/fleet-conf.sh" "$PROJECT" board_prefix 2>/dev/null) || bp=""
  [ "$bp" = - ] || return 4
  repo=$("$root/bin/fleet-conf.sh" "$PROJECT" repo 2>/dev/null) || repo=""
  case "${TICKET:-}" in ''|*[!0-9]*) num=$(sed -nE 's/^[A-Za-z]+-([0-9]+)$/\1/p' <<<"${KEY:-}") ;; *) num="$TICKET" ;; esac
  [ -n "$repo" ] && [ "$repo" != - ] && [ -n "$num" ] || return 4
  command -v gh_rest_comment >/dev/null 2>&1 || . "$root/bin/lib/gh-rest.sh" 2>/dev/null
  command -v gh_rest_comment >/dev/null 2>&1 || return 4
  bf=$(mktemp "${TMPDIR:-/tmp}/selection-gate-body.XXXXXX") || return 1
  {
    printf '<!-- harness-status: selection-gate -->\n'
    printf 'The build is done, but %s test suite(s) failed when we ran the full merge-queue selection for this change on our test host:\n\n' "$n"
    tr ',' '\n' <<<"$red" | sed 's/^/- `/; s/$/`/'
    printf '\nWe did not open a PR. Details are in the build record (gate.txt).\n'
  } > "$bf"
  if ! gh_rest_comment "$repo" "$num" "$bf"; then
    rm -f "$bf"; _sg_log "SELECTION-GATE notice NOT posted on $repo#$num (HTTP ${GH_REST_STATUS:-000}); the sweep posts it"
    return 1
  fi
  rm -f "$bf"
  SG_NOTED="$repo#$num"
  printf '%s\n' "$SG_NOTED" > "$BUILD/gate-red-noticed"
  _sg_log "SELECTION-GATE notice posted on $repo#$num"
  return 0
}

# sg_unattributed <red> <baseline> — the BH-9061 branch of sg_block: the reds
#   stand, but the base run could not run, so the gate cannot attribute them.
#   Appends `unattributed: <red>` to $BUILD/gate.txt (tmp + mv; a failed write
#   is logged and the marker still names the suites), logs one line, fires the
#   could-not-run alert and sets SG_MARKER. Writes no RESULT, posts no notice.
sg_unattributed() {
  local red="$1" bs="$2" n t g="$BUILD/gate.txt"
  n=$(tr ',' '\n' <<<"$red" | grep -c .)
  t="$g.tmp.$$"
  { cat "$g" && printf 'unattributed: %s\n' "$red"; } > "$t" 2>/dev/null && mv -f "$t" "$g" 2>/dev/null \
    || { rm -f "$t"; _sg_log "SELECTION-GATE could not write unattributed: to $g"; }
  _sg_log "SELECTION-GATE unattributed=$n red=[$red] baseline=$bs: the base run could not run, so the PR opens and the merge queue is the gate of record"
  sg_cnr_alert "$g"
  SG_MARKER=$(sg_marker "$g" "$red") || SG_MARKER=""
  [ -n "$SG_MARKER" ] || return 0
  SG_MARKER+=$'\n'"Selection gate: $n suite(s) failed on the head and the base run could not run ($bs), so the gate could not attribute them (unattributed): $(tr ',' '\n' <<<"$red" | sed 's/^/`/; s/$/`/' | paste -sd, - | sed 's/,/, /g'). The merge queue is the gate of record."
}

# _sg_timed <timeout> <par> — _sg_run, timed off the soft-cap clock through
# ps_gate_run (bin/lib/pool-stage.sh, BH-11442) when that lib is loaded.
_sg_timed() {
  if command -v ps_gate_run >/dev/null 2>&1; then ps_gate_run selection _sg_run "$@"; else _sg_run "$@"; fi
}

# sg_block — see the header. rc 0 go on, 6 red (RESULT written).
sg_block() {
  local to par fr rc red n why hn br bn bs line qn rg note=""
  SG_MARKER=""
  if [ ! -x bin/selection-gate.sh ]; then
    _sg_log "SELECTION-GATE skipped (repo carries no bin/selection-gate.sh)"; return 0
  fi
  if [ "$(_sg_knob SELECTION_GATE 1)" = 0 ]; then   # lane.fly-pool.selection_gate
    rm -rf "$BUILD/selection-gate"
    if sg_off_gate . "$BUILD/selection-gate"; then
      cp -f "$BUILD/selection-gate/gate.txt" "$BUILD/gate.txt"
      SG_MARKER=$(sg_marker "$BUILD/gate.txt") || SG_MARKER=""
      _sg_log "SELECTION-GATE off (SELECTION_GATE=0), record rc=off"
    else
      _sg_log "SELECTION-GATE off (SELECTION_GATE=0), no record (no HEAD)"
    fi
    return 0
  fi
  to=$(_sg_knob SELECTION_GATE_TIMEOUT_S 2400)       # lane.fly-pool.selection_gate_timeout_s
  par=$(_sg_knob SELECTION_GATE_P 12)                # lane.fly-pool.selection_gate_p
  fr=$(_sg_knob SELECTION_GATE_FIX_ROUNDS 0)         # lane.fly-pool.selection_gate_fix_rounds
  _sg_timed "$to" "$par"; rc=$?
  if [ "$rc" = 1 ] && [ "$fr" -ge 1 ] && command -v CC >/dev/null 2>&1; then
    _sg_log "SELECTION-GATE red=[$(_sg_field "$BUILD/gate.txt" red)] -> one fix round"
    CC fix "${FIX_MODEL:-}" "$(_sg_knob SELECTION_GATE_FIX_TIMEOUT_S 1800)" "$BUILD/selection-gate-fix-run.txt" "The merge-queue test selection for branch ${BRANCH:-HEAD} is red on the test host in: $(_sg_field "$BUILD/gate.txt" red). The run output is in $BUILD/selection-gate/run.txt. Fix the code so those suites pass. Never weaken, skip or delete a test to get green. Commit your work. Do NOT push." || true
    _sg_timed "$to" "$par"; rc=$?
  fi
  red=$(_sg_field "$BUILD/gate.txt" red); n=$(_sg_field "$BUILD/gate.txt" suites)
  why=$(_sg_field "$BUILD/gate.txt" why); case "$why" in ''|-) why="" ;; *) why=" why=$why" ;; esac
  hn=$(_sg_field "$BUILD/gate.txt" host-noted); case "$hn" in ''|-) hn="" ;; *) hn=" host-noted=$(tr ',' '\n' <<<"$hn" | grep -c .)" ;; esac
  br=$(_sg_field "$BUILD/gate.txt" baseline-red); bn=0
  case "$br" in ''|-) br="" ;; *) bn=$(tr ',' '\n' <<<"$br" | grep -c .) ;; esac
  qn=$(_sg_field "$BUILD/gate.txt" quarantined); qn=${qn%% *}
  case "$qn" in ''|-) qn="" ;; *) qn=" quarantined=$(tr ',' '\n' <<<"$qn" | grep -c .)" ;; esac
  _sg_log "SELECTION-GATE rc=$(_sg_field "$BUILD/gate.txt" rc) suites=${n:-?} red=${red:--} exit=$rc$why$hn${br:+ baseline-red=$bn}$qn"
  if [ "$rc" = 1 ] && [ -n "$red" ] && [ "$red" != - ]; then
    # BH-9061: a red the base run could not check is unattributed, not GATE_RED.
    bs=$(_sg_field "$BUILD/gate.txt" baseline)
    case "$bs" in could-not-run*) sg_unattributed "$red" "$bs"; return 0 ;; esac
    if sg_notice; then
      command -v bd_note >/dev/null 2>&1 || . "${HARNESS:-${H:-}}/bin/lib/builder-direct.sh" 2>/dev/null
      command -v bd_note >/dev/null 2>&1 && note=$(bd_note "$SG_NOTED")
    fi
    line="GATE_RED $(tr ',' '\n' <<<"$red" | grep -c .) red: $red; see $BUILD/gate.txt"
    RESULT "$line$note"
    return 6
  fi
  sg_cnr_alert "$BUILD/gate.txt"
  SG_MARKER=$(sg_marker "$BUILD/gate.txt") || SG_MARKER=""
  # BH-8901: the suites that failed on the base too, on their own line after
  # the marker (LR_GR_RE reads the marker line alone).
  # BH-9779: the suites that passed on their one retry outside the impact set.
  rg=$(_sg_field "$BUILD/gate.txt" retry)
  case "$rg" in "ran "*": green "*) rg=${rg#*: green }; rg=${rg%%;*} ;; *) rg=- ;; esac
  if [ -n "$SG_MARKER" ] && [ -n "$rg" ] && [ "$rg" != - ]; then
    SG_MARKER+=$'\n'"Selection gate: $(tr ',' '\n' <<<"$rg" | grep -c .) suite(s) failed once outside this change's impact set and passed on one retry (flaky, recorded): $(tr ',' '\n' <<<"$rg" | sed 's/^/`/; s/$/`/' | paste -sd, - | sed 's/,/, /g')."
  fi
  if [ -n "$SG_MARKER" ] && [ -n "$br" ]; then
    SG_MARKER+=$'\n'"Selection gate: $bn suite(s) also failed on the base $(_sg_field "$BUILD/gate.txt" base | cut -c1-12) and did not count (baseline-red): $(tr ',' '\n' <<<"$br" | sed 's/^/`/; s/$/`/' | paste -sd, - | sed 's/,/, /g')."
  fi
  return 0
}
