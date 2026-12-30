#!/bin/bash
# bin/gate-prove.sh [--only <id>] [--dry-run] — the nightly proof of each gate
# (BH-11938). A gate that stops nothing looks the same as a gate with nothing to
# stop. So each night each gate in catalog/gates.d gets its bad example, which it
# must refuse, and its good example, which it must pass.
#
# ONE RUN. The two examples of a gate run one at a time, at nice 19, in a scratch
# copy of guardrails/, with a clean environment (no PR_LABELS, so no escape
# hatch). Root beside a live harness runs them as nobody, and never falls back to
# root. sgp_run stops an example that makes no progress (rows
# run_build.verify.suite_stall*); there is no limit on total time.
#
# THE VERDICT, from the two exit codes:
#   proven         good rc 0 and bad rc = expect_bad_rc
#   not-proven     the bad example passed, or the good example was refused
#   could-not-run  any other code (2, 124, 125, 127, a signal), or no run at all.
#                  It wins over the other example: a broken run proves nothing.
#
# THE ROW, then THE ALERT. Ledger kind gate_proof, key <gate id>, one row per
# gate, overwritten: detail {good_rc, bad_rc, secs, alert_open}. not-proven warns
# with id gate-proof-<id>. proven sends `resolved` with that id when an alert is
# open; alert_open carries that fact over a could-not-run night. With an
# unreadable previous row only not-proven is written: another write could lose an
# open alert. A row that is not stored sends no alert, and the next night tries
# again.
#
# OUTPUT, one line per gate, on stdout and in logs/gate-prove.log:
#   <iso> gate-prove <id> <verdict> good_rc=<n|-> bad_rc=<n|-> secs=<n>
#     previous=<status|none|unknown|not-read> row=<stored|not-stored|dry-run>
#     alert=<none|warn|resolved>
# alert=warn means that bin/alert-line.sh took the line, not that it was
# delivered. A `-not-sent` suffix means that alert-line.sh did not run.
#
# --dry-run runs the examples, reads and writes no row and sends no alert.
# Exit: 0 every gate is proven (and stored); 1 a gate is not proven, could not
# run or was not stored; 2 bad arguments, an invalid registry or no gate.
# OFF: flags/lane-off-gate-prove. Cron: cron/lanes/791-gate-prove.cron.
# Suite: tests/gate-prove.bh-11927-test.sh.
set -uo pipefail
H="${HARNESS:-/root/harness}"; export HARNESS="$H"
mkdir -p "$H/logs" "$H/locks"
LOG="$H/logs/gate-prove.log"
# shellcheck source=bin/lib/std/tmp.sh
. "$H/bin/lib/std/tmp.sh" || exit 2
# shellcheck source=bin/lib/suite-progress.sh
. "$H/bin/lib/suite-progress.sh" || exit 2
# shellcheck source=bin/lib/gate-registry.sh
. "$H/bin/lib/gate-registry.sh" || exit 2
# shellcheck source=bin/lib/gate-ledger.sh
. "$H/bin/lib/gate-ledger.sh" || exit 2
# shellcheck source=bin/lib/gate-prove.d/rules-pack.sh
. "$H/bin/lib/gate-prove.d/rules-pack.sh" || exit 2

iso() { date -u '+%Y-%m-%dT%H:%M:%SZ'; }
refuse() { echo "$(iso) gate-prove $*" >> "$LOG"; echo "gate-prove: $*" >&2; exit 2; }

ONLY=""; DRY=0
while [ $# -gt 0 ]; do
  case "$1" in
    --only) [ -n "${2:-}" ] || refuse "--only needs a gate id"; ONLY="$2"; shift 2 ;;
    --dry-run) DRY=1; shift ;;
    *) refuse "unknown argument $1 (usage: gate-prove.sh [--only <id>] [--dry-run])" ;;
  esac
done

# >>> lane gate (BH-1165): exits 0 on flags/all-off or flags/lane-off-gate-prove.
# shellcheck disable=SC1091
. "$H/bin/lib/lane-gate.sh" 2>/dev/null || true
command -v lane_gate_or_exit >/dev/null 2>&1 && lane_gate_or_exit gate-prove
command -v lane_env_apply    >/dev/null 2>&1 && lane_env_apply    gate-prove
# The stall rows, read one time and handed to every sgp_run through its env
# words: 3 settings reads for each example would be most of the run. The lane
# gate loads the client only when its 60 s cache is cold.
# shellcheck disable=SC1091
command -v setting_get >/dev/null 2>&1 || . "$H/bin/jobs-client.sh" >/dev/null 2>&1 || true
HARNESS_SGP_ROWS=$(sgp_rows); export HARNESS_SGP_ROWS
unset -f setting_get

exec 9>"$H/locks/gate-prove.lock" || refuse "cannot open the lock file"
flock -n 9 || { echo "$(iso) gate-prove another run holds the lock, skipping" >> "$LOG"; exit 0; }

ROWS=$(gr_rows 2>&1) || refuse "$ROWS"
[ -z "$ONLY" ] || ROWS=$(jq -c --arg i "$ONLY" 'select(.id == $i)' <<<"$ROWS")
[ -n "$ROWS" ] || refuse "no gate ${ONLY:-in the registry}"

# prepare — the scratch copy and the command prefix. rc 1 with WHY set: no
# example can run. Root beside a live harness needs setpriv, proved by a probe
# with the flags of the real run.
S="" WHY="" PFX=()
prepare() {
  local uid gid
  std_mktemp S -d "${TMPDIR:-/tmp}/gate-prove.XXXXXX" 2>/dev/null || { WHY="no temp dir"; return 1; }
  mkdir "$S/tree" "$S/home" "$S/tmp" && cp -R "$H/guardrails" "$S/tree/" && chmod 711 "$S" || { WHY="the copy failed"; return 1; }
  PFX=(nice -n 19)
  if [ "$(id -u)" -eq 0 ] && [ -d "${HARNESS_ROOT_OVERRIDE:-/root/harness}" ]; then
    uid=$(id -u nobody) && gid=$(id -g nobody) && chown -R "$uid:$gid" "$S/tree" "$S/home" "$S/tmp" \
      || { WHY="cannot hand the copy to nobody"; return 1; }
    PFX+=(setpriv --reuid="$uid" --regid="$gid" --clear-groups)
  fi
  PFX+=(env -i PATH="$PATH" HOME="$S/home" TMPDIR="$S/tmp" LANG=C.UTF-8)
  cd "$S/tree" && "${PFX[@]}" bash -c '[ -r guardrails ] && [ -w "$TMPDIR" ]' >/dev/null 2>&1 \
    || { WHY="the probe failed: the examples cannot run as this user"; return 1; }
}
prepare 2>/dev/null || echo "$(iso) gate-prove no example can run: $WHY" | tee -a "$LOG" >&2

# run_example <id> <cmd or ''> <example> — sets RC, or `-` when it did not run.
# 9>&-: a process that outlives the run (the watcher's sleep) must not keep the
# lock, or the next run would skip.
run_example() {
  RC=-
  [ -z "$WHY" ] && [ -e "$3" ] || return 0
  if [ -n "$2" ]; then sgp_run "$S/out" npm "" "${PFX[@]}" bash -c "${2//'{example}'/$3}" </dev/null 9>&-
  else gp_run_rules_pack "$1" "$3" "$S/out" </dev/null 9>&-; fi
  RC=$?
}

# verdict <good-rc> <bad-rc> <expect>
verdict() {
  case "$1" in 0|1|"$3") ;; *) echo could-not-run; return ;; esac
  case "$2" in 0|1|"$3") ;; *) echo could-not-run; return ;; esac
  if [ "$1" != 0 ] || [ "$2" = 0 ]; then echo not-proven
  elif [ "$2" = "$3" ]; then echo proven
  else echo could-not-run; fi
}

PREV="" PREV_OK=1
[ "$DRY" = 1 ] || PREV=$(gl_rows gate_proof) || PREV_OK=0

# prove <row> — one gate: run, decide, write, alert, log. rc 1 unless proven and
# stored (or proven in a dry run).
prove() {
  local id cmd good bad expect g b v t0 secs prev=none open=false row=not-stored alert=none sev="" det
  { read -r id; read -r expect; read -r good; read -r bad; IFS= read -r cmd; } \
    < <(jq -r '.id, .expect_bad_rc, .good, .bad, (.cmd | gsub("\n"; "; "))' <<<"$1")
  t0=$SECONDS
  run_example "$id" "$cmd" "$bad"; b=$RC
  run_example "$id" "$cmd" "$good"; g=$RC
  secs=$((SECONDS - t0))
  v=$(verdict "$g" "$b" "$expect")
  if [ "$DRY" = 1 ]; then prev=not-read; row=dry-run
  elif [ "$PREV_OK" = 0 ]; then prev=unknown
  else
    # A could-not-run row whose detail cannot be read may hide an open alert.
    read -r prev open < <(jq -r --arg i "$id" 'select(.key == $i)
      | ((.detail // "") | fromjson? // {} | .alert_open?) as $o
      | "\(.status) \(if .status == "not-proven" then true elif $o == null then .status != "proven" else $o end)"' <<<"$PREV") \
      || { prev=none; open=false; }
  fi
  if [ "$DRY" = 0 ] && { [ "$prev" != unknown ] || [ "$v" = not-proven ]; }; then
    case "$v" in
      not-proven) sev=warn; open=true ;;
      proven) [ "$open" = true ] && sev=resolved; open=false ;;
    esac
    det=$(jq -nc --arg g "$g" --arg b "$b" --argjson s "$secs" --argjson o "$open" \
      '{good_rc: ($g | tonumber? // null), bad_rc: ($b | tonumber? // null), secs: $s, alert_open: $o}')
    if gl_put gate_proof "$id" "$v" "$det"; then
      row=stored
      if [ -n "$sev" ]; then
        alert=$sev
        "$H/bin/alert-line.sh" --severity "$sev" --id "gate-proof-$id" \
          "gate $id is $v: its bad example gave rc $b (want $expect), its good example gave rc $g (want 0). See logs/gate-prove.log" \
          >/dev/null 2>&1 || alert=$sev-not-sent
      fi
    fi
  fi
  echo "$(iso) gate-prove $id $v good_rc=$g bad_rc=$b secs=$secs previous=$prev row=$row alert=$alert" | tee -a "$LOG"
  [ "$v" = proven ] && [ "$row" != not-stored ]
}

RCALL=0
while IFS= read -r R; do prove "$R" || RCALL=1; done <<<"$ROWS"
exit "$RCALL"
