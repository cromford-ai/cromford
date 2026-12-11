# bin/lib/prepr-verify.sh — no PR on an unverified head (BH-9434).
# Sourced by bin/lib/rb/pr.sh (`# >>> prepr verify lib (BH-9434)`). Never run.
#
# THE DEFECT. A build opened its PR on a head it already knew was unverified:
# the repo suite never ran on the tree the pre-PR update made, a typecheck that
# CRASHED (tsc 134, heap) reset to the old base and only wrote a note, and a
# self-check that still refused after its tries only added a body section.
# CI was the first real test (project-6: 353 of 982 builds could-not-run).
#
# THE THREE STOPS. Each one is a settings row, default on. A row that cannot be
# read, or holds any value but 0/off/false/no, is on (fail closed).
#   run_build.verify.stop_on_red[.<project>]
#       The builder gate (HARNESS_SUITE_RUN) is red on the head about to be
#       pushed. `fix_rounds` fix rounds, then REVIEW_BLOCKED prepr-verify, exit 6.
#   run_build.verify.stop_on_could_not_run[.<project>]
#       The suite or the rebase typecheck could not run. `cnr_retries` retries
#       on a clean state, then BUILD_DEFERRED prepr-verify, exit 3, 1 alert.
#   run_build.verify.stop_on_self_check_refusal[.<project>]
#       bin/pr-self-check.sh still refuses after its tries in the open phase.
#       REVIEW_BLOCKED pr-self-check, exit 6.
# THE LIMITS. Settings rows too; a value out of range or not a number is the
# code fallback named here and in the seed
# (worker/jobs/schema.d/202611291509-bh-9434-run-build-verify-knobs.sql):
#   run_build.verify.fix_rounds     0..3,     fallback 1
#   run_build.verify.fix_timeout_s  60..7200, fallback 1800
#   run_build.verify.cnr_retries    0..3,     fallback 1
# THE SOFT ENV MISS (BH-11665). run_build.verify.soft_cnr_to_ci[.<project>]
# (seed worker/jobs/schema.d/202612110139-bh-11665-soft-cnr-to-ci.sql; read
# with pv_knob_on, so a row that cannot be read is on). When on, a suite record
# whose last HARNESS_EXIT is the sp_build_post shape `could-not-run: <ENV>[,
# <ENV>...] (suite rc N)` (the box lacks an env var that repo CI has) gets no
# clean-state retry and no gate hand-off: the PR opens with a could-not-run
# section, and repo CI runs the suite. Never written as a pass. 0 = as before.
# ROLLBACK: set a stop row to 0. That stop then behaves as before this ticket.
# shellcheck shell=bash

# _pv_get <name> — prints the value of run_build.verify.<name>.$PROJECT, else
# run_build.verify.<name>. rc 1 when neither row can be read.
_pv_get() {
  local v=""
  command -v setting_get >/dev/null 2>&1 || return 1
  if [ -n "${PROJECT:-}" ] && v=$(setting_get "run_build.verify.$1.$PROJECT" 2>/dev/null) && [ -n "$v" ]; then
    printf '%s' "$v"; return 0
  fi
  v=$(setting_get "run_build.verify.$1" 2>/dev/null) && [ -n "$v" ] && { printf '%s' "$v"; return 0; }
  return 1
}

# pv_knob_on <name> — rc 0 when the stop is on. Only 0/off/false/no turn it off.
pv_knob_on() {
  local v
  v=$(_pv_get "$1") || return 0
  case "$(printf '%s' "$v" | tr 'A-Z' 'a-z' | tr -d '[:space:]')" in
    0|off|false|no) return 1 ;;
  esac
  return 0
}

# pv_int <name> <min> <max> <fallback> — prints the integer.
pv_int() {
  local v
  v=$(_pv_get "$1") || v=""
  v=$(printf '%s' "$v" | tr -d '[:space:]')
  case "$v" in ''|*[!0-9]*) echo "$4"; return 0 ;; esac
  v=$((10#$v))
  if [ "$v" -lt "$2" ] || [ "$v" -gt "$3" ]; then echo "$4"; else echo "$v"; fi
}

# pv_suite_class <file> — prints green|red|cnr|none for a HARNESS_SUITE_RUN
# record (the LAST HARNESS_EXIT line):
#   0 green; could-not-run[: x] cnr; no-test-script none; 2 from the impact
#   gate none (no selection); 1..123 red; 124 and above cnr (timeout, OOM, no
#   npm); no HARNESS_EXIT line, or any other value, cnr (never green).
pv_suite_class() {
  local f="$1" v
  [ -r "$f" ] || { echo cnr; return 0; }
  v=$(sed -n 's/^HARNESS_EXIT: *//p' "$f" | tail -1 | tr -d '\r')
  case "$v" in
    '') echo cnr ;;
    0) echo green ;;
    could-not-run*) echo cnr ;;
    no-test-script) echo none ;;
    *[!0-9]*) echo cnr ;;
    *)
      if [ "$v" = 2 ] && grep -q '^HARNESS_SUITE: impact gate' "$f"; then echo none
      elif [ "$v" -ge 124 ]; then echo cnr
      else echo red; fi ;;
  esac
}

# pv_soft_cnr <file> — rc 0 when the LAST `HARNESS_EXIT:` line of a suite
# record is the soft env miss sp_build_post writes (bin/lib/suite-preflight.sh):
# `could-not-run: <NAME>[, <NAME>...] (suite rc <n>)`, every NAME an env var
# name and none of them node_modules. Sets PV_SOFT_ITEMS to the list. Every
# other record (ENOSPC, HARNESS_PG, HARNESS_STALL, locale, a bare could-not-run,
# an exit code) is rc 1.
pv_soft_cnr() {
  local v
  PV_SOFT_ITEMS=""
  [ -r "${1:-}" ] || return 1
  v=$(sed -n 's/^HARNESS_EXIT: //p' "$1" 2>/dev/null | tail -1 | tr -d '\r')
  [[ "$v" =~ ^could-not-run:\ ([A-Z_][A-Z0-9_]*(,\ [A-Z_][A-Z0-9_]*)*)\ \(suite\ rc\ [0-9]+\)$ ]] || return 1
  PV_SOFT_ITEMS="${BASH_REMATCH[1]}"
  return 0
}

# pv_cause <file> — the box fault a could-not-run record names, on one line.
pv_cause() {
  local f="$1" l v
  if l=$(grep -m1 '^HARNESS_DISK:' "$f" 2>/dev/null); then printf '%s' "$l" | cut -c1-200; return 0; fi
  if l=$(grep -m1 '^HARNESS_PG: could-not-start' "$f" 2>/dev/null); then printf '%s' "$l" | cut -c1-200; return 0; fi
  if l=$(grep -m1 '^HARNESS_LOCALE: could-not-run' "$f" 2>/dev/null); then printf '%s' "$l" | cut -c1-200; return 0; fi
  if l=$(grep '^HARNESS_STALL:' "$f" 2>/dev/null | tail -1) && [ -n "$l" ]; then printf '%s' "$l" | cut -c1-300; return 0; fi
  v=$(sed -n 's/^HARNESS_EXIT: *//p' "$f" 2>/dev/null | tail -1)
  case "$v" in
    '') printf 'no HARNESS_EXIT line (the run did not finish)' ;;
    could-not-run) printf 'could-not-run with no named cause' ;;
    *) printf 'exit %s' "$v" | cut -c1-200 ;;
  esac
}

# _pv_free_mb — free MB on the worktree's filesystem, or ? when unreadable.
_pv_free_mb() { df -Pm . 2>/dev/null | awk 'NR==2 { print $4; f=1 } END { if (!f) print "?" }'; }

# pv_clean_state — abort a merge or rebase in progress, reset the tracked
# tree to HEAD and remove untracked files. Ignored files (node_modules) stay.
pv_clean_state() {
  local a b gd
  a=$(_pv_free_mb)
  gd=$(git rev-parse --absolute-git-dir 2>/dev/null)
  if [ -n "$gd" ]; then
    [ -e "$gd/MERGE_HEAD" ] && git merge --abort >/dev/null 2>&1
    { [ -d "$gd/rebase-merge" ] || [ -d "$gd/rebase-apply" ]; } && git rebase --abort >/dev/null 2>&1
  fi
  git reset -q --hard HEAD >/dev/null 2>&1
  git clean -fdq >/dev/null 2>&1
  b=$(_pv_free_mb)
  echo "$(STAMP) [${PROJECT:-?}/${KEY:-?}] prepr-verify: clean state, free disk ${a}MB -> ${b}MB" >> "$BUILD/pipeline.log"
  return 0
}

# pv_tc_retry — called after each rebase_typecheck in `# >>> rebase verify`.
# An INCONCLUSIVE typecheck (crash, timeout) gets `cnr_retries` more runs on a
# clean state while stop_on_could_not_run is on. PV_TC_RUNS counts the runs.
pv_tc_retry() {
  local n max
  PV_TC_RUNS=1
  [ -n "${TC_INCONCLUSIVE:-}" ] || return 0
  pv_knob_on stop_on_could_not_run || return 0
  max=$(pv_int cnr_retries 0 3 1)   # fallback: row run_build.verify.cnr_retries
  n=0
  while [ -n "${TC_INCONCLUSIVE:-}" ] && [ "$n" -lt "$max" ]; do
    n=$((n+1))
    echo "$(STAMP) [${PROJECT:-?}/${KEY:-?}] prepr-verify: rebase typecheck INCONCLUSIVE ($TC_INCONCLUSIVE) — retry $n/$max on a clean state (BH-9434)" >> "$BUILD/pipeline.log"
    pv_clean_state
    rebase_typecheck
    PV_TC_RUNS=$((PV_TC_RUNS+1))
  done
  return 0
}

# _pv_defer <step> <runs> <cause> — the could-not-run stop. Returns 3.
_pv_defer() {
  local host; host=$(hostname 2>/dev/null || echo unknown)
  echo "$(STAMP) [$PROJECT/$KEY] prepr-verify: $1 could-not-run $2 time(s) ($3) — BUILD_DEFERRED, no PR (BH-9434)" >> "$BUILD/pipeline.log"
  [ -x "${HARNESS:-}/bin/alert-line.sh" ] && "$HARNESS/bin/alert-line.sh" --project "$PROJECT" \
    "[$PROJECT/$KEY] BOX FAULT on $host: $1 could-not-run $2 time(s) ($3) — BUILD_DEFERRED, no PR (prepr-verify)"
  RESULT "BUILD_DEFERRED prepr-verify could-not-run: $1 on $host ($3) after $2 run(s) — no PR opened"
  return 3
}

# _pv_reuse — prints the newest suite record that is green on this exact,
# clean HEAD. rc 1 when there is none.
_pv_reuse() {
  local f head rec="" hh
  head=$(git rev-parse HEAD 2>/dev/null) || return 1
  [ -z "$(git status --porcelain 2>/dev/null)" ] || return 1
  # The newest by mtime; a record with no HARNESS_EXIT (killed) is skipped.
  for f in "$BUILD/harness-suite-fix.txt" "$BUILD/harness-suite-head.txt" "$BUILD/harness-suite.txt"; do
    [ -f "$f" ] && grep -q '^HARNESS_EXIT:' "$f" || continue
    { [ -z "$rec" ] || [ "$f" -nt "$rec" ]; } && rec="$f"
  done
  [ -n "$rec" ] || return 1
  hh=$(sed -n 's/^HARNESS_HEAD: *//p' "$rec" | tail -1)
  [ "$hh" = "$head" ] || return 1
  [ "$(pv_suite_class "$rec")" = green ] || return 1
  printf '%s' "$rec"
}

# _pv_run <round> — runs the suite into harness-suite-prepr[-f<round>].txt,
# then retries a could-not-run on a clean state. Sets PV_FILE, PV_CLASS and
# adds to PV_RUNS.
_pv_run() {
  local base="harness-suite-prepr" n=0
  [ "$1" -gt 0 ] && base="harness-suite-prepr-f$1"
  PV_FILE="$BUILD/$base.txt"
  HARNESS_SUITE_RUN "$base.txt" prepr
  PV_RUNS=$((PV_RUNS+1))
  PV_CLASS=$(pv_suite_class "$PV_FILE")
  # BH-11665: a soft env miss gets no retry; a clean state cannot set an env var.
  while [ "$PV_CLASS" = cnr ] && [ "$n" -lt "$PV_CNR_MAX" ] && [ "$PV_STOP_CNR" = 1 ] \
        && ! { [ "${PV_SOFT_ON:-0}" = 1 ] && pv_soft_cnr "$PV_FILE"; }; do
    n=$((n+1))
    echo "$(STAMP) [$PROJECT/$KEY] prepr-verify: suite could-not-run ($(pv_cause "$PV_FILE")) — retry $n/$PV_CNR_MAX on a clean state (BH-9434)" >> "$BUILD/pipeline.log"
    pv_clean_state
    PV_FILE="$BUILD/$base-r$n.txt"
    HARNESS_SUITE_RUN "$base-r$n.txt" prepr
    PV_RUNS=$((PV_RUNS+1))
    PV_CLASS=$(pv_suite_class "$PV_FILE")
  done
}

# _pv_cnr <step> <runs> <cause> [suite-file] — the gate could not run. On a
# pool machine the build goes to a GATE-ONLY RETRY (BH-11583: ps_gate_handoff,
# bin/lib/pool-stage.sh): RESULT `CAPPED stage=gate`, exit 3, and the next
# machine starts at this gate. Off the pool, or when the hand-off is not
# possible: BUILD_DEFERRED as before (_pv_defer). Never a pass.
_pv_cnr() {
  command -v ps_gate_handoff >/dev/null 2>&1 || . "${HARNESS:-${H:-}}/bin/lib/pool-stage.sh" 2>/dev/null || . "${BASH_SOURCE[0]%/*}/pool-stage.sh" 2>/dev/null || true
  if [ "${BUILDER_EXEC:-}" = 1 ] && command -v ps_gate_handoff >/dev/null 2>&1 && ps_gate_handoff "$1" "$2" "$3" "${4:-}"; then
    local host; host=$(hostname 2>/dev/null || echo unknown)
    # One id per project and host (BH-11583, review note 3 of #11604): each
    # gate-only try of a ticket on one faulty host is the same alert, not a new one.
    [ -x "${HARNESS:-}/bin/alert-line.sh" ] && "$HARNESS/bin/alert-line.sh" --id "box-fault-gate-$PROJECT-$(printf '%s' "$host" | tr -c 'A-Za-z0-9._-' '_')" --project "$PROJECT" \
      "[$PROJECT/$KEY] BOX FAULT on $host: $1 could-not-run $2 time(s) ($3) — gate-only retry, no PR (prepr-verify)"
    return 3
  fi
  _pv_defer "$1" "$2" "$3"
}
# pv_block — the pre-PR verify gate. Runs just before `# >>> pre-pr squash`.
# rc 0 = go on to the push and the PR; 3 = deferred; 6 = blocked.
pv_block() {
  local h0 rounds tmo done=0 pre gd s12 m12 reused why
  PV_STOP_RED=1; PV_STOP_CNR=1; PV_RUNS=0; PV_SOFT_ON=1
  pv_knob_on stop_on_red || PV_STOP_RED=0
  pv_knob_on soft_cnr_to_ci || PV_SOFT_ON=0   # fallback on: row run_build.verify.soft_cnr_to_ci
  pv_knob_on stop_on_could_not_run || PV_STOP_CNR=0
  if [ "$PV_STOP_RED" = 0 ] && [ "$PV_STOP_CNR" = 0 ]; then
    echo "$(STAMP) [$PROJECT/$KEY] prepr-verify: off (stop_on_red=0, stop_on_could_not_run=0)" >> "$BUILD/pipeline.log"
    return 0
  fi
  PV_CNR_MAX=$(pv_int cnr_retries 0 3 1)   # fallback: row run_build.verify.cnr_retries
  # 1. The rebase typecheck did not finish (its retry is pv_tc_retry).
  case "${REBASE_NOTE:-}" in
    *REBASE_VERIFY_INCONCLUSIVE*"typecheck did not finish"*)
      if [ "$PV_STOP_CNR" = 1 ]; then
        _pv_cnr "rebase typecheck" "${PV_TC_RUNS:-1}" "${TC_INCONCLUSIVE:-typecheck INCONCLUSIVE}"
        return 3
      fi ;;
  esac
  # 2. A green record of the suite on this exact head is reused.
  if reused=$(_pv_reuse); then
    echo "$(STAMP) [$PROJECT/$KEY] prepr-verify: reused $(basename "$reused") (green on $(git rev-parse --short=12 HEAD))" >> "$BUILD/pipeline.log"
    PREPR_SECTION="${PREPR_SECTION:-}"$'\n## Pre-PR verify\n\n'"Green: \`$(basename "$reused")\` ran on this head, tree \`$(git rev-parse --short=12 'HEAD^{tree}')\`."$'\n'
    return 0
  fi
  h0=$(git rev-parse HEAD)
  _pv_run 0
  # 3. Red: fix rounds on the box.
  if [ "$PV_CLASS" = red ] && [ "$PV_STOP_RED" = 1 ]; then
    rounds=$(pv_int fix_rounds 0 3 1)      # fallback: row run_build.verify.fix_rounds
    tmo=$(pv_int fix_timeout_s 60 7200 1800) # fallback: row run_build.verify.fix_timeout_s
    gd=$(git rev-parse --absolute-git-dir 2>/dev/null)
    while [ "$PV_CLASS" = red ] && [ "$done" -lt "$rounds" ] && command -v CC >/dev/null 2>&1; do
      done=$((done+1))
      pre=$(git rev-parse HEAD)
      echo "$(STAMP) [$PROJECT/$KEY] prepr-verify: suite red on $(git rev-parse --short=12 HEAD) -> fix round $done/$rounds (BH-9434)" >> "$BUILD/pipeline.log"
      CC fix "${FIX_MODEL:-}" "$tmo" "$BUILD/prepr-verify-fix-run-$done.txt" "The repo test suite is red on branch ${BRANCH:-HEAD} at $pre, just before its PR opens. The suite output is in $PV_FILE. Fix the code so the failing tests pass. Commit your work so that no merge or rebase is in progress and the tree is clean. Do NOT push. Never weaken, skip or delete a test to get green." || true
      why=""
      if [ -n "$gd" ] && { [ -e "$gd/MERGE_HEAD" ] || [ -d "$gd/rebase-merge" ] || [ -d "$gd/rebase-apply" ]; }; then why="a merge or rebase is in progress"
      elif [ -n "$(git status --porcelain 2>/dev/null)" ]; then why="the tree is not clean"
      elif [ "$(git rev-parse HEAD)" = "$pre" ]; then why="HEAD did not move"; fi
      if [ -n "$why" ]; then
        echo "$(STAMP) [$PROJECT/$KEY] prepr-verify: fix round $done did not land: $why — reset to $(git rev-parse --short=12 "$pre")" >> "$BUILD/pipeline.log"
        pv_clean_state
        git reset -q --hard "$pre" >/dev/null 2>&1
        continue
      fi
      _pv_run "$done"
    done
    if [ "$PV_CLASS" = green ]; then
      PREPR_SECTION="${PREPR_SECTION:-}"$'\n## Pre-PR verify fix round\n\n'"The builder gate was red on \`$(git rev-parse --short=12 "$h0")\` before the PR. Fix round $done on the build box made it green (\`$(basename "$PV_FILE")\`, tree \`$(git rev-parse --short=12 'HEAD^{tree}')\`). The fix commits sit above the reviewed head, so the head-bound gate re-reviews them."$'\n'
      echo "$(STAMP) [$PROJECT/$KEY] prepr-verify: fix round $done landed, suite green on $(git rev-parse --short=12 HEAD)" >> "$BUILD/pipeline.log"
      return 0
    fi
    if [ "$PV_CLASS" = red ]; then
      s12=$(git rev-parse --short=12 "$h0"); m12=$(git rev-parse --short=12 "origin/${BASE:-main}" 2>/dev/null || echo unresolved)
      { echo "step: builder gate (HARNESS_SUITE_RUN prepr)"
        echo "head: $h0"
        echo "base: origin/${BASE:-main} $m12"
        echo "fix rounds: $done of $rounds"
        echo "--- $(basename "$PV_FILE") (first 60 lines)"; sed -n '1,60p' "$PV_FILE"
      } > "$BUILD/prepr-verify-block.txt"
      pv_clean_state
      git reset -q --hard "$h0" >/dev/null 2>&1
      echo "$(STAMP) [$PROJECT/$KEY] prepr-verify: builder gate red on $s12 after $done fix round(s) — REVIEW_BLOCKED, no PR (BH-9434)" >> "$BUILD/pipeline.log"
      [ -x "${HARNESS:-}/bin/alert-line.sh" ] && "$HARNESS/bin/alert-line.sh" --project "$PROJECT" \
        "[$PROJECT/$KEY] BLOCKED: the builder gate is red on $s12 after $done fix round(s) (prepr-verify) (pr)"
      command -v escalate_block >/dev/null 2>&1 && escalate_block "prepr-verify" "The builder gate is red on $s12 (origin/${BASE:-main} $m12) after $done fix round(s). Details: prepr-verify-block.txt."
      RESULT "REVIEW_BLOCKED prepr-verify: the builder gate is red on $s12 (origin/${BASE:-main} $m12) after $done fix round(s); see $BUILD/prepr-verify-block.txt"
      return 6
    fi
  fi
  # 4. Still could-not-run.
  if [ "$PV_CLASS" = cnr ] && [ "$PV_STOP_CNR" = 1 ]; then
    # BH-11665: the box lacks an env var that repo CI has. Another machine has
    # the same lack, so the PR opens and CI runs the suite. Not a pass.
    if [ "$PV_SOFT_ON" = 1 ] && pv_soft_cnr "$PV_FILE"; then
      echo "$(STAMP) [$PROJECT/$KEY] prepr-verify: suite could-not-run on this box ($PV_SOFT_ITEMS) — the PR opens and repo CI runs the suite (BH-11665)" >> "$BUILD/pipeline.log"
      PREPR_SECTION="${PREPR_SECTION:-}"$'\n## Pre-PR verify: could-not-run on the build box (CI decides)\n\n'"The builder gate could not run on this box: the box lacks $PV_SOFT_ITEMS (\`$(basename "$PV_FILE")\`, $PV_RUNS run). A retry cannot set an env var, so the PR opens and the repo CI runs the suite with its own environment. This is not a pass. Row run_build.verify.soft_cnr_to_ci."$'\n'
      return 0
    fi
    _pv_cnr "builder gate" "$PV_RUNS" "$(pv_cause "$PV_FILE")" "$PV_FILE"
    return 3
  fi
  case "$PV_CLASS" in
    green)
      echo "$(STAMP) [$PROJECT/$KEY] prepr-verify: green ($(basename "$PV_FILE") on $(git rev-parse --short=12 HEAD))" >> "$BUILD/pipeline.log"
      PREPR_SECTION="${PREPR_SECTION:-}"$'\n## Pre-PR verify\n\n'"Green: \`$(basename "$PV_FILE")\` ran on this head, tree \`$(git rev-parse --short=12 'HEAD^{tree}')\`."$'\n' ;;
    none)
      echo "$(STAMP) [$PROJECT/$KEY] prepr-verify: no suite to run ($(basename "$PV_FILE"): $(sed -n 's/^HARNESS_EXIT: *//p' "$PV_FILE" | tail -1))" >> "$BUILD/pipeline.log" ;;
    *)
      echo "$(STAMP) [$PROJECT/$KEY] prepr-verify: suite $PV_CLASS, the stop is off — going on" >> "$BUILD/pipeline.log"
      PREPR_SECTION="${PREPR_SECTION:-}"$'\n## Pre-PR verify: '"$PV_CLASS"$' (stop off)\n\n'"The builder gate was $PV_CLASS on this head (\`$(basename "$PV_FILE")\`). Its stop row is 0, so the PR opened. CI decides it."$'\n' ;;
  esac
  return 0
}

# pv_self_check_stop <lines-before> — after `# <<< pr body fix round`. A NEW
# `open … verdict=refused` line in self-check-prepush.txt ends the build with
# no PR. A stack-wait refusal (PSC_STACK_STOP, #10106) is never stopped here.
# rc 0 = go on; 6 = blocked.
pv_self_check_stop() {
  local n0="${1:-0}" rec="$BUILD/self-check-prepush.txt" l tries ids
  [ -r "$rec" ] || return 0
  case "$n0" in ''|*[!0-9]*) n0=0 ;; esac
  l=$(tail -n +"$((n0+1))" "$rec" | grep '^open ' | tail -1)
  case "$l" in *" verdict=refused "*) ;; *) return 0 ;; esac
  [ -z "${PSC_STACK_STOP:-}" ] || return 0
  if ! pv_knob_on stop_on_self_check_refusal; then
    echo "$(STAMP) [$PROJECT/$KEY] pr self-check: refused, stop_on_self_check_refusal=0 — the PR opens (BH-9434)" >> "$BUILD/pipeline.log"
    return 0
  fi
  tries=$(sed -n 's/.*tries=\([0-9]*\).*/\1/p' <<<"$l")
  ids=$(sed -n 's/.*rules=\(.*\)$/\1/p' <<<"$l")
  if [ -s "$BUILD/pr-body-findings.md" ]; then cp "$BUILD/pr-body-findings.md" "$BUILD/self-check-block.txt"
  else printf '%s\n' "$l" > "$BUILD/self-check-block.txt"; fi
  echo "$(STAMP) [$PROJECT/$KEY] pr self-check: refused after $tries tries ($ids) — REVIEW_BLOCKED, no PR (BH-9434)" >> "$BUILD/pipeline.log"
  [ -x "${HARNESS:-}/bin/alert-line.sh" ] && "$HARNESS/bin/alert-line.sh" --project "$PROJECT" \
    "[$PROJECT/$KEY] BLOCKED: pr self-check refused after $tries tries: $ids (pr-self-check) (pr)"
  command -v escalate_block >/dev/null 2>&1 && escalate_block "pr-self-check" "bin/pr-self-check.sh refused after $tries tries: $ids. Details: self-check-block.txt."
  RESULT "REVIEW_BLOCKED pr-self-check: refused after $tries tries: $ids; see $BUILD/self-check-block.txt"
  return 6
}
