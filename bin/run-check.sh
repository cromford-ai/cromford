#!/bin/bash
# bin/run-check.sh — every-box cron (* * * * *): run ONE queued ad-hoc check
# (MCP run_check, BH-8961) for a project this box owns, then post its result.
#
# WHY THIS EXISTS. A Mac session that needs a test run or a typecheck asks the
# fleet with run_check instead of running it on the Mac. The request is a
# `checks` row in the jobs worker (worker/jobs/src/routes/checks.js). The box
# that owns the project pulls it here, runs it in the test container and posts
# rc, status and a log tail. The hub relays nothing, so a hub restart strands
# no check. Functions: bin/lib/run-check.sh. Contract and knobs:
# docs/notes/2026-11-02-BH-8961-run-check.md.
#
# ONE TICK (each step that does something writes one logs/run-check.log line):
#   gate     lane_gate_or_exit run-check (flags/all-off, flags/lane-off-run-check).
#   lock     flock -n locks/run-check.lock. Dedupe only, never a wait.
#   knobs    each RUN_CHECK_* knob below must be in its range; else one
#            ALERTS line and exit 1.
#   sweep    remove checks/<project>-CHECK-<id>-<ts> dirs older than
#            RUN_CHECK_KEEP_DAYS.
#   identity BOX from bin/box-name.sh. The hub runs no check (exit 0). The
#            projects are `fleet-conf.sh --projects-on-box <BOX>`; none = exit 0.
#   preflight `docker info` and `docker image inspect RUN_CHECK_IMAGE`. Failed:
#            one ALERTS line per UTC day, exit 0, nothing claimed, so the
#            checks of this box's projects stay queued.
#   lease    pjl_acquire run-check <BOX> <BOX>.<pid> (bin/lib/project-lease.sh,
#            the BH-6883 lease, ttl RUN_CHECK_LEASE_TTL_S). Held = a check
#            already runs on this box: exit 0. So one check per box at a time.
#            The EXIT trap releases it on every path; a dead box's lease ends
#            at its TTL.
#   claim    POST /api/checks/claim {claimer, box, projects}. Null = exit 0.
#   meter    job_open <project> CHECK-<id>[-r<n>] check check run-check: a
#            jobs row kind=check, so the concurrency and budget rules of
#            POST /api/jobs cover a check. Refused (rc 9): requeue with
#            detail `refused: <reason>`, exit 0, nothing runs. The jobs API
#            did not answer (rc 1): requeue, exit 0.
#   clone    git fetch origin -- <ref> into a private ref of
#            $REPOS_ROOT/<project> (the box's own checkout and its own git
#            credentials), then a fresh clone of that commit into
#            checks/<project>-CHECK-<id>[-r<n>]-<ts>/src. Failed: result failed,
#            rc null, detail `clone failed: <git's first line>`. The clone
#            shares no file with the box's checkout, and its work tree, not its
#            .git, is given to uid 65534 (failed: rc null, `not isolated: ...`).
#   run      the command goes to <dir>/cmd.sh as a file, never through eval:
#            timeout --kill-after=RUN_CHECK_KILL_AFTER_S <timeout_s> docker run
#            --rm --name run-check-<id> --label harness.run-check=<id>
#            --cpus=<cpus> --user 65534:65534 --cap-drop ALL
#            --security-opt no-new-privileges -e HOME=/tmp -e <git safe.directory
#            /work> -v <dir>/src:/work -v <dir>/src/.git:/work/.git:ro
#            -v <dir>/cmd.sh:/check/cmd.sh:ro -w /work <image> bash
#            /check/cmd.sh > <dir>/check.log. A check is unreviewed code: it is
#            not root, and it reads the git history and cannot change it
#            (BH-11957). The -e words are constants, and there is no --env-file:
#            no variable of this box enters the container. From
#            before the clone, a background loop renews the box lease and the
#            check's heartbeat every RUN_CHECK_BEAT_S. A lost box lease kills the run and
#            re-queues the check (detail `lost: box lease ...`); a lost check
#            lease kills the run and posts nothing (the claim sweep owns it).
#   status   rc 0 = ok; rc 124 = timeout (and `docker rm -f`); rc 137 =
#            timeout only when the run lasted timeout_s, else failed with
#            detail `killed by SIGKILL ...` (an OOM kill is not a timeout);
#            else failed. A command that itself exits 124 reads as timeout.
#   record   POST /api/checks/<id>/result {status, rc, sha, log_tail (the
#            last log_tail_lines lines cut to log_tail_max_bytes, both from
#            the claim answer), artifact check_log}, then job_update
#            status=done|failed, then the lease is released. Not recorded:
#            ONE ALERTS line, exit 1; the row stays running until the claim
#            sweep after its lease_until re-queues or fails it.
#   TERM/INT the trap kills the container, closes the jobs row failed and
#            releases the lease; it posts no result (the sweep re-queues it).
# Exit: 0 done / nothing to do / gated / locked / lease held / worker down /
# preflight failed, 1 bad knob, no box name or a result not recorded,
# 143 TERM, 130 INT.
#
# Knobs (catalog/lanes.d/run-check.json; settable as lane rows):
# RUN_CHECK_IMAGE (the tag bin/run-tests-in-docker.sh builds), RUN_CHECK_LEASE_TTL_S
# (60..900, 180), RUN_CHECK_BEAT_S (1..300, 60), RUN_CHECK_KEEP_DAYS (1..90, 7),
# RUN_CHECK_KILL_AFTER_S (1..120, 10). REPOS_ROOT (/root/repos) is the
# checkouts' root, as for every lane.
# Run by hand: bin/run-check.sh
set -uo pipefail
H="${HARNESS:-/root/harness}"
export HARNESS="$H"
[ $# -eq 0 ] || { echo "usage: run-check.sh  (no arguments: the cron tick)" >&2; exit 2; }
# shellcheck source=bin/lib/env-path.sh
. "$H/bin/lib/env-path.sh" 2>/dev/null \
  || . "$(dirname "${BASH_SOURCE[0]}")/lib/env-path.sh" 2>/dev/null \
  || harness_env_dir() { printf '%s/env\n' "${1:-$H}"; }
HENV=$(harness_env_dir "$H")

# Lane gate (BH-1165): one off-switch and the settings rows for this lane's
# knobs. Both fail OPEN. Registry: catalog/lanes.json.
# shellcheck disable=SC1091
. "$H/bin/lib/lane-gate.sh" 2>/dev/null || true
command -v lane_gate_or_exit >/dev/null 2>&1 && lane_gate_or_exit run-check
set -a
# shellcheck disable=SC1091
. "$HENV/global.env" 2>/dev/null
set +a
command -v lane_env_apply    >/dev/null 2>&1 && lane_env_apply    run-check

# shellcheck source=bin/jobs-client.sh
. "$H/bin/jobs-client.sh" || exit 1
# shellcheck source=bin/lib/project-lease.sh
. "$H/bin/lib/project-lease.sh" || exit 1
# shellcheck source=bin/lib/hub-box.sh
. "$H/bin/lib/hub-box.sh" || exit 1
# shellcheck source=bin/lib/run-check.sh
. "$H/bin/lib/run-check.sh" || exit 1

LOG="$H/logs/run-check.log"
mkdir -p "$H/logs" "$H/locks" "$H/checks" 2>/dev/null
# shellcheck source=bin/lib/std/log.sh
. "$H/bin/lib/std/log.sh" || exit 1
alert() { HARNESS="$H" "$H/bin/alert-line.sh" "[run-check] $*"; }

exec 9>"$H/locks/run-check.lock"
flock -n 9 || exit 0

# Each fallback is the default of its catalog/lanes.d/run-check.json knob.
# The image tag has one home, the IMAGE line of bin/run-tests-in-docker.sh
# (BH-11432). An unreadable line gives "", which the name check below refuses.
IMAGE="${RUN_CHECK_IMAGE:-$(sed -n 's/^IMAGE="${IMAGE:-\([^}]*\)}"$/\1/p' "$H/bin/run-tests-in-docker.sh" 2>/dev/null)}"
TTL="${RUN_CHECK_LEASE_TTL_S:-180}"
BEAT="${RUN_CHECK_BEAT_S:-60}"
KEEP="${RUN_CHECK_KEEP_DAYS:-7}"
KILL_AFTER="${RUN_CHECK_KILL_AFTER_S:-10}"
REPOS="${REPOS_ROOT:-/root/repos}"
for kv in "RUN_CHECK_LEASE_TTL_S=$TTL=60=900" "RUN_CHECK_BEAT_S=$BEAT=1=300" "RUN_CHECK_KEEP_DAYS=$KEEP=1=90" \
          "RUN_CHECK_KILL_AFTER_S=$KILL_AFTER=1=120"; do
  IFS='=' read -r k v lo hi <<<"$kv"
  if ! [[ $v =~ ^[1-9][0-9]{0,5}$ ]] || [ "$v" -lt "$lo" ] || [ "$v" -gt "$hi" ]; then
    alert "run-check: $k '$v' is outside $lo..$hi; nothing claimed"; exit 1
  fi
done
[[ $IMAGE =~ ^[A-Za-z0-9][A-Za-z0-9._/:@-]*$ ]] \
  || { alert "run-check: RUN_CHECK_IMAGE '$IMAGE' is not an image name; nothing claimed"; exit 1; }

rc_sweep_dirs "$KEEP"

BOX=$("$H/bin/box-name.sh" 2>/dev/null | tr -dc 'A-Za-z0-9._-')
[ -n "$BOX" ] || { alert "run-check: bin/box-name.sh gave no box name; nothing claimed"; exit 1; }
# The hub coordinates and runs no build work (bin/lib/hub-box.sh).
is_hub_box "$BOX" && exit 0
mapfile -t PROJECTS < <(rc_projects "$BOX")
[ "${#PROJECTS[@]}" -gt 0 ] || exit 0

if ! rc_preflight "$IMAGE"; then
  rc_alert_once "run-check preflight failed on $BOX: $RC_WHY; checks for ${PROJECTS[*]} stay queued"
  exit 0
fi

HOLDER="$BOX.$$"; [ "${#HOLDER}" -le 64 ] || HOLDER="${HOLDER: -64}"
FENCE=$(PJL_TTL_S="$TTL" pjl_acquire run-check "$BOX" "$HOLDER"); RC=$?
case "$RC" in
  0) ;;
  3) exit 0 ;;  # a check already runs on this box
  *) log "box lease: acquire failed (rc $RC); nothing claimed"; exit 0 ;;
esac

ID=""; JOB=""; RUN_PID=""; BEAT_PID=""; CNAME=""; LOSTF=""; RUNPIDF=""
cleanup() {
  [ -n "$BEAT_PID" ] && kill "$BEAT_PID" 2>/dev/null
  [ -n "$RUN_PID" ] && kill -TERM "$RUN_PID" 2>/dev/null
  [ -n "$CNAME" ] && docker rm -f "$CNAME" >/dev/null 2>&1
  [ -n "$JOB" ] && job_update "$JOB" status=failed >/dev/null 2>&1
  [ -n "$LOSTF" ] && rm -f "$LOSTF" "$RUNPIDF"
  if [ -n "$FENCE" ]; then
    pjl_release run-check "$BOX" "$HOLDER" "$FENCE" >/dev/null 2>&1 || log "box lease: release answered rc $? (the TTL ends it)"
  fi
  FENCE=""
}
trap cleanup EXIT
trap 'log "TERM${ID:+ during CHECK-$ID}; container removed, lease released, no result posted"; exit 143' TERM
trap 'log "INT${ID:+ during CHECK-$ID}; container removed, lease released, no result posted"; exit 130' INT

CLAIM=$(rc_claim "$HOLDER" "$BOX" "${PROJECTS[@]}"); RC=$?
if [ "$RC" = 2 ]; then
  log "claim route not deployed (HTTP 404); nothing claimed"; exit 0
elif [ "$RC" != 0 ]; then
  log "claim failed (HTTP ${JOBS_HTTP:-none}); nothing claimed"; exit 0
fi
ID=$(jq -r '.check.id // empty' <<<"$CLAIM" 2>/dev/null)
[ -n "$ID" ] || exit 0
[[ $ID =~ ^[1-9][0-9]*$ ]] || { log "claim answered a non-numeric check id '$ID'; nothing run"; ID=""; exit 0; }
P=$(jq -r '.check.project' <<<"$CLAIM"); REF=$(jq -r '.check.ref' <<<"$CLAIM")
CMD=$(jq -r '.check.command' <<<"$CLAIM")
CPUS=$(jq -r '.check.cpus' <<<"$CLAIM"); TO=$(jq -r '.check.timeout_s' <<<"$CLAIM")
ATT=$(jq -r '.check.attempts // 0' <<<"$CLAIM")
# The result route caps the tail by the same rows; 80 and 16000 are only the
# fallbacks of checks.log_tail_lines and checks.log_tail_max_bytes.
TAIL_LINES=$(jq -r '.limits.log_tail_lines // 80' <<<"$CLAIM")
TAIL_BYTES=$(jq -r '.limits.log_tail_max_bytes // 16000' <<<"$CLAIM")
log "CHECK-$ID claimed: project=$P ref=$REF cpus=$CPUS timeout_s=$TO attempts=$ATT"

requeue() {
  rc_requeue "$ID" "$HOLDER" "$1" || log "CHECK-$ID: requeue not recorded (HTTP ${JOBS_HTTP:-none}); the claim sweep re-queues it"
  log "CHECK-$ID re-queued: $1"
}

TICKET=$(rc_ticket "$ID" "$ATT")
JOB=$(job_open "$P" "$TICKET" check check run-check); RC=$?
if [ "$RC" = 9 ]; then
  # The reason is job_open's own stdout ("REFUSED <scope> :: <why>" or
  # "IN_FLIGHT <box> <job>"). Its JOB_REFUSED died with the $(...) subshell.
  WHY=$JOB; JOB=""; requeue "refused: ${WHY:-a jobs rule}"; exit 0
elif [ "$RC" != 0 ] || [ -z "$JOB" ]; then
  JOB=""; requeue "waiting: the jobs ledger did not open a row (rc $RC)"; exit 0
fi

SHA=""
T0=$(date +%s)
# post_result <status> <rc|null> <detail> — the claimer's result, then the
# jobs row, then (by the EXIT trap) the lease.
post_result() {
  local tailf body jstat=failed
  [ "$1" = ok ] && jstat=done
  tailf=$(mktemp "${TMPDIR:-/tmp}/run-check-tail.XXXXXX") || tailf=/dev/null
  [ "$tailf" = /dev/null ] || rc_tail "$CDIR/check.log" "$TAIL_LINES" "$TAIL_BYTES" > "$tailf"
  body=$(jq -nc --arg c "$HOLDER" --arg s "$1" --argjson rc "$2" --arg sha "$SHA" --rawfile t "$tailf" --arg d "${3:0:500}" \
    --arg a "$( [ -f "$CDIR/check.log" ] && echo check_log )" \
    '{claimer:$c, status:$s, rc:$rc, sha:(if $sha == "" then null else $sha end), log_tail:$t,
      artifact:(if $a == "" then null else $a end), detail:(if $d == "" then null else $d end)}')
  [ "$tailf" = /dev/null ] || rm -f "$tailf"
  if rc_result "$ID" "$body"; then
    job_update "$JOB" status="$jstat" >/dev/null 2>&1; JOB=""
    log "run-check: CHECK-$ID $1 rc=$2 box=$BOX $(( $(date +%s) - T0 ))s${3:+ ($3)}"
    return 0
  fi
  job_update "$JOB" status="$jstat" >/dev/null 2>&1; JOB=""
  log "run-check: CHECK-$ID $1 rc=$2 box=$BOX result not recorded (HTTP ${JOBS_HTTP:-none})"
  alert "run-check: result not recorded for CHECK-$ID on $BOX (HTTP ${JOBS_HTTP:-none}); the row stays running until the claim sweep after its lease_until"
  exit 1
}

# One dir per attempt (CHECK-<id>[-r<n>]): a retry never reuses a dead run's
# clone. fetch-artifact.sh check_log reads the newest dir of CHECK-<id>.
CDIR="$H/checks/$P-$TICKET-$(date -u '+%Y%m%d%H%M%S')"
[ -e "$CDIR" ] && CDIR="$CDIR-$$"
mkdir -p "$CDIR"
LOSTF="$CDIR/.lost"
RUNPIDF="$CDIR/.run.pid"
# The beat starts before the clone, so a slow fetch of a big repo cannot
# outlive the box lease or the check lease. A lost lease kills the run when
# one is running (its pid is in .run.pid) and stops the run from starting.
(
  trap - EXIT TERM INT
  while sleep "$BEAT"; do
    PJL_TTL_S="$TTL" pjl_renew run-check "$BOX" "$HOLDER" "$FENCE" >/dev/null; r=$?
    if [ "$r" = 3 ]; then echo box > "$LOSTF"; [ -s "$RUNPIDF" ] && kill -TERM "$(cat "$RUNPIDF")" 2>/dev/null; exit 0; fi
    rc_heartbeat "$ID" "$HOLDER"; r=$?
    if [ "$r" = 3 ]; then echo check > "$LOSTF"; [ -s "$RUNPIDF" ] && kill -TERM "$(cat "$RUNPIDF")" 2>/dev/null; exit 0; fi
  done
) 9>&- &
BEAT_PID=$!

if ! rc_checkout "$REPOS/$P" "$REF" "$ID" "$CDIR/src"; then
  kill "$BEAT_PID" 2>/dev/null; BEAT_PID=""
  post_result failed null "clone failed: $RC_WHY"
  exit 0
fi
SHA="$RC_SHA"
if ! rc_hand_over "$CDIR/src"; then
  kill "$BEAT_PID" 2>/dev/null; BEAT_PID=""
  post_result failed null "not isolated: $RC_WHY"
  exit 0
fi
printf '%s\n' "$CMD" > "$CDIR/cmd.sh"; chmod 644 "$CDIR/cmd.sh"

CNAME="run-check-$ID"
RRC=""; RUN_S=0
if [ ! -s "$LOSTF" ]; then
  TR0=$(date +%s)
  # nobody has no home dir in the image, and git reads a repo of another user
  # only when it is named safe.
  timeout --kill-after="$KILL_AFTER" "$TO" \
    docker run --rm --name "$CNAME" --label "harness.run-check=$ID" --cpus="$CPUS" \
      --user "$RC_UID:$RC_UID" --cap-drop ALL --security-opt no-new-privileges \
      -e HOME=/tmp -e GIT_CONFIG_COUNT=1 -e GIT_CONFIG_KEY_0=safe.directory -e GIT_CONFIG_VALUE_0=/work \
      -v "$CDIR/src:/work" -v "$CDIR/src/.git:/work/.git:ro" -v "$CDIR/cmd.sh:/check/cmd.sh:ro" -w /work "$IMAGE" bash /check/cmd.sh \
    > "$CDIR/check.log" 2>&1 9>&- &
  RUN_PID=$!
  echo "$RUN_PID" > "$RUNPIDF"
  log "CHECK-$ID running as $CNAME (pid $RUN_PID) at $SHA"
  wait "$RUN_PID"; RRC=$?
  RUN_S=$(( $(date +%s) - TR0 ))
  RUN_PID=""
fi
kill "$BEAT_PID" 2>/dev/null; BEAT_PID=""

LOST=$(cat "$LOSTF" 2>/dev/null)
STATUS=$(rc_status "$RRC" "$RUN_S" "$TO")
# A run that ended on its own was removed by --rm; any other end removes it here.
if [ -n "$LOST" ] || [ "$STATUS" = timeout ]; then docker rm -f "$CNAME" >/dev/null 2>&1; fi
CNAME=""
if [ "$LOST" = box ]; then
  job_update "$JOB" status=failed >/dev/null 2>&1; JOB=""
  requeue "lost: box lease lost on $BOX mid-run"
  exit 0
elif [ "$LOST" = check ]; then
  job_update "$JOB" status=failed >/dev/null 2>&1; JOB=""
  log "CHECK-$ID: the check lease was lost mid-run (heartbeat 409); run killed, no result posted"
  exit 0
fi
DETAIL=""
[ "$STATUS" = timeout ] && DETAIL="timed out after ${TO}s"
# A SIGKILL before timeout_s is not a timeout: say what it was, with the real time.
[ "$STATUS" = failed ] && [ "$RRC" = 137 ] && DETAIL="killed by SIGKILL after ${RUN_S}s of ${TO}s (rc 137; often out of memory)"
post_result "$STATUS" "$RRC" "$DETAIL"
exit 0
