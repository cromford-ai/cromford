# bin/lib/suite-progress.sh — the builder suite runs while it makes progress
# (BH-11582). Sourced by HARNESS_SUITE_RUN and HARNESS_IMPACT_GATE_RUN
# (bin/lib/rb/gates.sh, `# >>> harness suite run`). Never run.
#
# THE DEFECT. The suite run and the impact gate sat in a fixed 1,500 s limit.
# The project-6-os suite does not finish in 1,500 s on a pool machine, so 297
# builds in 7 days ended BUILD_DEFERRED prepr-verify could-not-run (exit 124)
# and started again from the plan.
#
# THE RULE (the operator, 2026-12-08). No fixed time limit stops work that follows its
# plan. The run continues while it shows progress and is stopped only when
# progress stops. No row sets a total limit.
#
# REAL PROGRESS is one of:
#   - a new result line in the run's output: a completed test file (vitest,
#     jest), a TAP result, or `impact-gate: done <suite>` (sgp_re);
#   - a new line in the side file HARNESS_SUITE_PROGRESS_FILE. THE CONTRACT:
#     sgp_run exports that variable to the command. A runner appends one line
#     per completed test file (`done <path>`; each new line that is not empty
#     counts). sgp_run owns the file: it is <outfile>.progress, made empty
#     before each run, so a line of an earlier run never counts. A runner only
#     appends. A repo whose reporter is silent while green adds a reporter that
#     writes this file (project-6-os: example-org/project-6#4145). When the file
#     has lines, they are the completed count (no double count with the output).
# WEAK PROGRESS is CPU work by the run's process tree: at least
#     suite_stall_cpu_s CPU seconds inside the last suite_stall_s seconds (a
#     sliding window: CPU used before the window counts no more). A reporter
#     that prints only failed files (vitest `--reporter=agent`) prints nothing
#     while a green suite runs, so the output alone cannot tell that suite from
#     a hung one. A run that waits on a lock, a socket or a dead database uses
#     no CPU. The fallback is 60 CPU seconds per 600 s, 10% of one core: a
#     working test run uses a full core or more, and an idle event loop with
#     its timers, GC or a waiting tsc or esbuild service stays far under it.
#     CPU WORK IS BOUNDED. A test in an endless synchronous loop uses CPU and
#     prints nothing, and the runner's per-test timeout cannot fire. So CPU
#     work keeps the run alive only while the time since the last real progress
#     (the run's start is the first) is under suite_stall_cpu_only_s. After
#     that, only real progress does. This is not a total limit: a run that
#     keeps completing test files has no limit.
#     project-6-os has a row of 7200 for now: `npm test --workspaces` there
#     writes no side-file line yet, and its green suite is silent.
#     HOW CPU IS READ. Linux: utime + stime + cutime + cstime of the root and
#     of each live descendant, from /proc/<pid>/stat (clock ticks, getconf
#     CLK_TCK). cutime and cstime hold the time of children that ended, so a
#     runner that forks one short-lived worker per file is counted. No /proc
#     (macOS): the TIME column of ps per process; a child that ended between
#     two looks is not counted there. SGP_PROC_ROOT is the suites' seam for
#     /proc, not a knob.
#     A box where ps cannot show the tree: CPU work is not counted (only real
#     progress is), and SGP_NOTE holds one line for pipeline.log that says so.
# THE STOP. No progress for suite_stall_s seconds: the process tree is ended
# (TERM, then KILL), sgp_run returns 124 and SGP_STALL holds the record line
# `HARNESS_STALL: …` with the completed and not-run counts. The caller writes
# it; the run is could-not-run, as a 124 was before. A root that is already gone
# when the watcher stops it ended by itself and keeps its own exit code. A root
# that the watcher's TERM reached is stopped (124), also when it exits 0 on TERM.
# FIXED VALUES THAT NEVER LIMIT WORK (no row): the watcher looks every 5 s (1 s
# for a window under 20 s), and a stopped tree gets 5 looks, 1 s apart, to end
# on TERM before the KILL.
#
# THE ROWS (settings, read through setting_get; a per-project row
# run_build.verify.<name>.<project> is read first; a value out of range or not
# a number is the code fallback named here and in the seed
# worker/jobs/schema.d/202612081200-bh-11582-suite-stall-knobs.sql):
#   run_build.verify.suite_stall_s      1..86400, fallback 600
#   run_build.verify.suite_stall_cpu_s  0..86400, fallback 60 (0 = CPU work is
#                                       not counted: only result lines are)
#   run_build.verify.suite_stall_cpu_only_s  0..86400, fallback 1800 (0 = CPU
#                                       work never counts)
# THE ENV ROWS (BH-11618). A process with no setting_get (a checkout's own
# pre-push gate) reads the rows from env HARNESS_SGP_ROWS: space-separated
# `<row-name>=<int>` words (`suite_stall_s=600 suite_stall_cpu_s=60 ...`), the
# output of sgp_rows. A row that setting_get answers wins; the env words come
# next, then the code fallback. The range check is the same for both. The
# builder writes the words with sgp_rows and hands them, with HARNESS_SGP_LIB
# (the path of this file), to a checkout's bin/prepush-gate.sh (bin/lib/rb/pr.sh
# _ppg_run), so that gate can run each component under sgp_run with the
# project's own windows.
# ROLLBACK: there is no switch back to the fixed limit. Lower suite_stall_s to
# stop a silent run sooner; set suite_stall_cpu_s to 0 to count result lines only.
# shellcheck shell=bash

# sgp_int <name> <min> <max> <fallback> — prints the integer of row
# run_build.verify.<name>[.<project>].
sgp_int() {
  local v=""
  if command -v setting_get >/dev/null 2>&1; then
    { [ -n "${PROJECT:-}" ] && v=$(setting_get "run_build.verify.$1.$PROJECT" 2>/dev/null) && [ -n "$v" ]; } \
      || v=$(setting_get "run_build.verify.$1" 2>/dev/null) || v=""
  fi
  if [ -z "$(printf '%s' "$v" | tr -d '[:space:]')" ] && [ -n "${HARNESS_SGP_ROWS:-}" ]; then
    local w ws=()
    v=""
    read -ra ws <<<"$HARNESS_SGP_ROWS"
    for w in ${ws[@]+"${ws[@]}"}; do
      [ "${w%%=*}" = "$1" ] && [ "$w" != "${w%%=*}" ] && { v="${w#*=}"; break; }
    done
  fi
  v=$(printf '%s' "$v" | tr -d '[:space:]')
  case "$v" in ''|*[!0-9]*) echo "$4"; return 0 ;; esac
  v=$((10#$v))
  if [ "$v" -lt "$2" ] || [ "$v" -gt "$3" ]; then echo "$4"; else echo "$v"; fi
}

# sgp_rows — the three windows, resolved as sgp_run resolves them, in the
# HARNESS_SGP_ROWS format: `suite_stall_s=<n> suite_stall_cpu_s=<n> suite_stall_cpu_only_s=<n>`.
sgp_rows() {
  printf 'suite_stall_s=%s suite_stall_cpu_s=%s suite_stall_cpu_only_s=%s\n' \
    "$(sgp_int suite_stall_s 1 86400 600)" \
    "$(sgp_int suite_stall_cpu_s 0 86400 60)" \
    "$(sgp_int suite_stall_cpu_only_s 0 86400 1800)"
  # fallbacks: rows run_build.verify.suite_stall_s (600), .suite_stall_cpu_s (60), .suite_stall_cpu_only_s (1800)
}

# sgp_re <kind: npm|impact> — the ERE of one result line.
#   impact  `impact-gate: done <suite> rc=<n>` (bin/test-impact-gate.sh)
#   npm     a vitest file line (` ✓ src/a.test.ts (3 tests) 12ms`, ` ❯ … (2 tests | 1 failed)`),
#           a jest file line (`PASS src/a.test.js`), or a TAP result (`ok 3 - name`).
sgp_re() {
  case "$1" in
    impact) printf '%s' '^impact-gate: done ' ;;
    *) printf '%s' '^[[:space:]]*(✓|✔|√|×|✗|✘|❯)[[:space:]]+[^[:space:]]+[[:space:]]+\([0-9]+( tests?)?[ |)]|^[[:space:]]*(PASS|FAIL)[[:space:]]+[^[:space:]>]+([[:space:]]+\([0-9.]+ ?m?s\))?[[:space:]]*$|^(not )?ok [0-9]+' ;;
  esac
}

# sgp_count <file> <first-line> <kind> — the result lines from <first-line> on.
sgp_count() { tail -n +"$2" "$1" 2>/dev/null | LC_ALL=C grep -cE -- "$(sgp_re "$3")"; }

# _sgp_tree <root-pid> — `<pid> <cpu-seconds>` for the root and each live
# descendant. ps prints [DD-]HH:MM:SS on Linux and M:SS.ss on macOS.
_sgp_tree() {
  ps -A -o pid= -o ppid= -o time= 2>/dev/null | awk -v root="$1" '
    { pid[NR] = $1; par[$1] = $2; t[$1] = $3 }
    END {
      keep[root] = 1; more = 1
      while (more) { more = 0; for (i = 1; i <= NR; i++) { p = pid[i]; if (!(p in keep) && (par[p] in keep)) { keep[p] = 1; more = 1 } } }
      for (p in keep) if (p in t) {
        s = t[p]; d = 0
        if (split(s, dd, "-") == 2) { d = dd[1]; s = dd[2] }
        n = split(s, a, ":"); x = 0
        for (j = 1; j <= n; j++) x = x * 60 + a[j]
        printf "%s %.2f\n", p, x + d * 86400
      }
    }'
}

# _sgp_cpu_gain <root-pid> <state-file> — prints the CPU the tree used since
# the last call, in hundredths of a second, and rewrites the state file.
# Prints `na` when ps shows no row for the tree (no ps on this box, or the root
# just left): the caller does not count CPU work then.
#   /proc (Linux): the sum of utime + stime + cutime + cstime over the live
#   tree. A child that ends moves its time into its parent's cutime, so the sum
#   only grows while the tree works, and the gain is the difference of two sums.
#   The first call is the baseline and prints 0.
#   No /proc: per process, from ps. A new process counts with all of its time;
#   a process that left counts no more.
_sgp_cpu_gain() {
  local now pr="${SGP_PROC_ROOT:-/proc}" tck tot prev p
  now=$(_sgp_tree "$1")
  [ -n "$now" ] || { echo na; return 0; }
  if [ -r "$pr/$1/stat" ]; then
    tck=$(getconf CLK_TCK 2>/dev/null)
    case "$tck" in ''|*[!0-9]*|0) tck=100 ;; esac   # 100: the Linux USER_HZ when getconf has no answer
    # After `pid (comm) ` the fields are state ppid … ; utime, stime, cutime and
    # cstime (fields 14 to 17 of the file) are fields 12 to 15 of that rest.
    tot=$(for p in $(printf '%s\n' "$now" | cut -d' ' -f1); do
            [ -r "$pr/$p/stat" ] && sed 's/^.*) //' "$pr/$p/stat" 2>/dev/null
          done | awk -v t="$tck" '{ s += $12 + $13 + $14 + $15 } END { printf "%d\n", s * 100 / t }')
    prev=$(sed -n 's/^T //p' "$2" 2>/dev/null | head -1)
    printf 'T %s\n' "${tot:-0}" > "$2"
    case "$prev" in ''|*[!0-9]*) echo 0; return 0 ;; esac
    if [ "${tot:-0}" -gt "$prev" ]; then echo $(( tot - prev )); else echo 0; fi
    return 0
  fi
  printf '%s\n' "$now" | awk -v sf="$2" '
    BEGIN { while ((getline l < sf) > 0) { split(l, a, " "); prev[a[1]] = a[2] } }
    NF == 2 { d = $2 - (($1 in prev) ? prev[$1] : 0); if (d > 0) g += d }
    END { printf "%d\n", g * 100 }'
  printf '%s\n' "$now" > "$2"
}

# _sgp_end_tree <root-pid> <mark> <mark-text> — the stop. Returns 1 and ends
# nothing when the root is already gone (it ended by itself). Else: TERM to the
# root and its descendants, then KILL to each one that is still there.
# THE MARK means "the watcher's TERM reached a live root". It is written as
# `pending` before the TERM, so sgp_run waits for this function, and it gets
# <mark-text> only after the TERM to the root succeeded. A root that ends by
# itself after that TERM was sent, while it was still alive, is recorded as
# stopped: a needless 124, never a false pass.
_sgp_end_tree() {
  local pids p n=0 alive
  pids=$(_sgp_tree "$1" | cut -d' ' -f1)
  echo pending > "$2"
  if ! kill -TERM "$1" 2>/dev/null; then rm -f "$2"; return 1; fi
  echo "$3" > "$2"
  for p in $pids; do [ "$p" = "$1" ] || kill -TERM "$p" 2>/dev/null; done
  [ -n "$pids" ] || pids="$1"
  # Up to 5 looks, 1 second apart, before the KILL: a runner that ends its own
  # workers on TERM gets up to 5 s to do it.
  while [ "$n" -lt 5 ]; do
    n=$((n+1)); alive=0
    for p in $pids; do kill -0 "$p" 2>/dev/null && { alive=1; break; }; done
    [ "$alive" = 1 ] || return 0
    sleep 1
  done
  for p in $pids; do kill -KILL "$p" 2>/dev/null; done
  return 0
}

# sgp_side_count <side-file> — the lines of the side file that are not empty.
sgp_side_count() { LC_ALL=C grep -c . "$1" 2>/dev/null; }

# _sgp_watch <root-pid> <outfile> <first-line> <kind> <stall-s> <cpu-s> <mark> <side-file> <cpu-only-s>
# — the watcher, in its own subshell. Returns when the root is gone. On a stall
# it ends the tree (_sgp_end_tree) with the mark `<idle-seconds> <rule: idle|cpu-only>`.
# <mark>.nocpu is made when ps shows no row for a live root.
_sgp_watch() {
  local pid="$1" out="$2" n0="$3" kind="$4" stall="$5" cpu="$6" mark="$7" side="$8" only="$9"
  local poll=5 last now c c0=0 sc sc0=0 g i wsum cpuok busy idle gt=() gg=()
  # The look interval follows the window: a window under 20 s is read each second.
  [ "$stall" -lt 20 ] && poll=1
  last=$(date +%s)          # the time of the last REAL progress; the start is the first
  : > "$mark.cpu"
  [ "$cpu" -gt 0 ] && _sgp_cpu_gain "$pid" "$mark.cpu" >/dev/null
  while kill -0 "$pid" 2>/dev/null; do
    sleep "$poll"
    kill -0 "$pid" 2>/dev/null || break
    now=$(date +%s)
    c=$(sgp_count "$out" "$n0" "$kind"); c=${c:-0}
    sc=$(sgp_side_count "$side"); sc=${sc:-0}
    if [ "$c" -gt "$c0" ] || [ "$sc" -gt "$sc0" ]; then c0="$c"; sc0="$sc"; last="$now"; fi
    idle=$(( now - last )); cpuok=0; busy=0
    if [ "$cpu" -gt 0 ]; then
      g=$(_sgp_cpu_gain "$pid" "$mark.cpu")
      case "$g" in
        ''|*[!0-9]*) kill -0 "$pid" 2>/dev/null && : > "$mark.nocpu" ;;
        *) gt+=("$now"); gg+=("$g") ;;
      esac
      # The CPU of the last <stall> seconds: a gain older than the window is dropped.
      wsum=0
      for i in ${gt[@]+"${!gt[@]}"}; do
        if [ "${gt[$i]}" -gt $(( now - stall )) ]; then wsum=$(( wsum + ${gg[$i]} )); else unset "gt[$i]" "gg[$i]"; fi
      done
      [ "$wsum" -ge $(( cpu * 100 )) ] && busy=1
      # CPU work counts only while the last real progress is newer than <cpu-only-s>.
      [ "$busy" = 1 ] && [ "$idle" -lt "$only" ] && cpuok=1
    fi
    if [ "$idle" -ge "$stall" ] && [ "$cpuok" = 0 ]; then
      kill -0 "$pid" 2>/dev/null || break
      if [ "$busy" = 1 ]; then _sgp_end_tree "$pid" "$mark" "$idle cpu-only"; else _sgp_end_tree "$pid" "$mark" "$idle idle"; fi
      break
    fi
  done
  return 0
}

# sgp_run <outfile> <kind: npm|impact> <total-files or ''> <cmd…>
# Runs the command with its output appended to <outfile> and returns its exit
# code, or 124 when the run was stopped for no progress. Sets:
#   SGP_STALL  the `HARNESS_STALL: …` record line of a stopped run, else empty
#   SGP_DONE   the result lines counted    SGP_TOTAL  the files named, or `unknown`
#   SGP_SECS   the run's wall seconds      SGP_OUTCOME done | stalled
#   SGP_NOTE   one line for pipeline.log when CPU could not be read, else empty
sgp_run() {
  local out="$1" kind="$2" total="${3:-}"; shift 3
  local stall cpu only n0 pid wpid rc t0 mark idle rule last notrun side sc
  SGP_STALL=""; SGP_DONE=0; SGP_TOTAL="${total:-unknown}"; SGP_SECS=0; SGP_OUTCOME=done; SGP_NOTE=""
  stall=$(sgp_int suite_stall_s 1 86400 600)             # fallback: row run_build.verify.suite_stall_s
  cpu=$(sgp_int suite_stall_cpu_s 0 86400 60)            # fallback: row run_build.verify.suite_stall_cpu_s
  only=$(sgp_int suite_stall_cpu_only_s 0 86400 1800)    # fallback: row run_build.verify.suite_stall_cpu_only_s
  n0=$(( $( { wc -l < "$out"; } 2>/dev/null || echo 0) + 1 ))
  mark="$out.sgp-stall"; rm -f "$mark" "$mark.cpu" "$mark.nocpu"
  # The side file is this run's own: empty at the start, so a line that an
  # earlier run left never counts.
  side="$out.progress"; : > "$side"
  t0=$(date +%s)
  HARNESS_SUITE_PROGRESS_FILE="$side" "$@" >> "$out" 2>&1 &
  pid=$!
  ( _sgp_watch "$pid" "$out" "$n0" "$kind" "$stall" "$cpu" "$mark" "$side" "$only" ) </dev/null >/dev/null 2>&1 &
  wpid=$!
  wait "$pid" 2>/dev/null; rc=$?
  # A stop in progress: the watcher wrote the mark before its TERM, so it is
  # let finish. Else it has nothing left to watch.
  [ -e "$mark" ] || kill "$wpid" 2>/dev/null
  wait "$wpid" 2>/dev/null
  # A mark that still says `pending` is of a watcher that was ended before its
  # TERM: the root ended by itself.
  [ "$(head -1 "$mark" 2>/dev/null)" = pending ] && rm -f "$mark"
  SGP_SECS=$(( $(date +%s) - t0 ))
  SGP_DONE=$(sgp_count "$out" "$n0" "$kind"); SGP_DONE=${SGP_DONE:-0}
  sc=$(sgp_side_count "$side"); sc=${sc:-0}
  [ "$sc" -gt 0 ] && SGP_DONE="$sc"
  [ -e "$mark.nocpu" ] && SGP_NOTE="watch unavailable for CPU (ps shows no row for the run): CPU work is not counted, only result lines and the side file are"
  if [ "$kind" = impact ] && [ -z "$total" ]; then
    total=$(tail -n +"$n0" "$out" 2>/dev/null | sed -n 's/^impact-gate: running up to \([0-9][0-9]*\) of .*/\1/p' | head -1)
    SGP_TOTAL="${total:-unknown}"
  fi
  # A mark always means stopped, whatever the root's exit code: a root that
  # traps TERM and exits 0 did not run its tests.
  if [ -e "$mark" ]; then
    idle=$(head -1 "$mark" 2>/dev/null | cut -d' ' -f1); idle=${idle:-$stall}
    rule=$(head -1 "$mark" 2>/dev/null | cut -s -d' ' -f2)
    if [ "$sc" -gt 0 ]; then last=$(LC_ALL=C grep . "$side" 2>/dev/null | tail -1 | tr -d '\r' | cut -c1-200)
    else last=$(tail -n +"$n0" "$out" 2>/dev/null | LC_ALL=C grep -E -- "$(sgp_re "$kind")" | tail -1 | tr -d '\r' | cut -c1-200); fi
    notrun=unknown
    case "$total" in ''|*[!0-9]*) ;; *) notrun=$(( total - SGP_DONE )); [ "$notrun" -ge 0 ] || notrun=0 ;; esac
    if [ "$rule" = cpu-only ]; then
      SGP_STALL="HARNESS_STALL: no result line for ${idle}s; CPU-only progress is allowed for ${only}s (row run_build.verify.suite_stall_cpu_only_s) — $SGP_DONE completed, $notrun not run — last progress line: ${last:-none}"
    else
      SGP_STALL="HARNESS_STALL: no progress for ${idle}s (window ${stall}s, row run_build.verify.suite_stall_s) — $SGP_DONE completed, $notrun not run — last progress line: ${last:-none}"
    fi
    SGP_OUTCOME=stalled
    rc=124
  fi
  rm -f "$mark" "$mark.cpu" "$mark.nocpu"
  return "$rc"
}
