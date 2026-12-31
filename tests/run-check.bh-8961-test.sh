#!/bin/bash
# tests/run-check.bh-8961-test.sh — BH-8961: one ad-hoc check on a pool box.
# hub-load: end-to-end of the run-check lane; it installs and runs bin/run-check.sh and bin/fetch-artifact.sh as a box does
# bin/run-check.sh (the box lane, functions in bin/lib/run-check.sh) driven
# tick by tick over real curl against the REAL jobs worker
# (tests/lib/checks-worker.bh-8961.mjs) on node:sqlite, so
# worker/jobs/src/routes/checks.js, the project lease routes and POST/PATCH
# /api/jobs answer every request. The rest is local: a scratch HARNESS, a
# fixture fleet.conf that gives fixture-os to box fixture-box, a bare git repo
# as origin, and seams on PATH: docker (tests/lib/fake-docker-check.bh-8961.sh),
# timeout (scales its durations by FAKE_DOCKER_TIME_SCALE, as the fake
# docker's sleep does), curl and git (log every call, then run the real one),
# and fly, flyctl, orgo (log only). No test reaches a real box, docker daemon
# or GitHub.
#
#   R1 exit 3: failed, rc 3, tail, artifact check_log, lease released, jobs row
#   R2 echo: ok, rc 0             R3 timeout_s 60 + sleep 120: timeout
#   R3b exit 137 before timeout_s (an OOM kill): failed, rc 137, no timed out
#   R4 a ref that does not resolve: failed, rc null, clone failed
#   R5 a held box lease: nothing claimed, the check says it waits
#   R6 TERM mid-run: container killed, lease released; the sweep re-queues it
#   R7 the command cannot reach the host: no env, no host eval
#   L1 a box lease lost mid-run: the container is killed, the check re-queued
#   L2 a check lease lost mid-run: the container is killed, no result posted
#   I1 the same (project, ref, command) twice: one id, one run
#   C1-C8 the claim decision table      B1 budget rule refuses, then meters
#   P1 no image: no claim, one ALERTS line in two ticks
#   F1 bin/fetch-artifact.sh reads check_log under checks/
#   K1 retention of old check dirs      G1 the lane-off switch and the hub
#   N1 no request leaves 127.0.0.1      N2 no box launch
#   N3 the node suites (worker routes, coord row, MCP tools)
#
# Run from anywhere: HARNESS_TEST_SANDBOX=1 bash tests/run-check.bh-8961-test.sh
set -uo pipefail
# shellcheck source=tests/lib/scratch.sh
. "$(dirname "$0")/lib/scratch.sh" || exit 1
DIR=$(cd "$(dirname "$0")/.." && pwd)
. "$DIR/tests/lib/worker-catalogs.sh" || exit 1
worker_catalogs "$DIR" || exit 1
SRV="$DIR/tests/lib/checks-worker.bh-8961.mjs"
FAKE_DOCKER="$DIR/tests/lib/fake-docker-check.bh-8961.sh"
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); echo "  ok   $1"; }
bad() { FAIL=$((FAIL+1)); echo "  FAIL $1"; }
command -v node >/dev/null 2>&1 && command -v jq >/dev/null 2>&1 && command -v curl >/dev/null 2>&1 \
  && command -v git >/dev/null 2>&1 && command -v timeout >/dev/null 2>&1 && command -v setsid >/dev/null 2>&1 \
  || { echo "SKIP: node, jq, curl, git, timeout or setsid missing"; exit 0; }
for f in "$DIR/bin/run-check.sh" "$DIR/bin/lib/run-check.sh" "$DIR/worker/jobs/src/routes/checks.js"; do
  [ -f "$f" ] || { echo "FAIL setup: $f missing"; exit 1; }
done

H="$T/h"
mkdir -p "$H/logs" "$H/state" "$H/env" "$H/locks" "$H/flags" "$T/bin" "$T/repos"
: > "$H/env/global.env"
for L in bin/run-check.sh bin/jobs-client.sh bin/alert-line.sh bin/fleet-conf.sh bin/box-for.sh bin/box-name.sh bin/fetch-artifact.sh; do
  ( cd "$DIR" && scratch_install_closure "$L" "$H" ) >/dev/null 2>&1 || bad "setup: could not install $L"
done
# run-check.sh reads its default image tag from the runner's IMAGE line; the
# lane catalog's default is the independent copy R1 compares it with (BH-11432).
cp "$DIR/bin/run-tests-in-docker.sh" "$H/bin/run-tests-in-docker.sh"
WANT_IMAGE=$(jq -r '.. | objects | select((.name? // .key? // .env? // "") == "RUN_CHECK_IMAGE") | .default' "$DIR/catalog/lanes.d/run-check.json")
[ -n "$WANT_IMAGE" ] || bad "setup: catalog/lanes.d/run-check.json has no RUN_CHECK_IMAGE default"
printf 'fixture-os fixture/fixture-os - - 1 fixture-box 192.0.2.5\nother-os fixture/other-os - - 2 other-box 192.0.2.6\n' > "$H/fleet.conf"

# The origin: a bare repo with one commit; the box's checkout clones it.
git init -q --bare -b main "$T/origin.git"
git init -q -b main "$T/seed"
printf 'fixture-line-bh8961\n' > "$T/seed/hello.txt"
git -C "$T/seed" add hello.txt
git -C "$T/seed" -c user.name=fixture -c user.email=fixture@example.invalid commit -q -m seed
git -C "$T/seed" push -q "$T/origin.git" main
SEED_SHA=$(git -C "$T/seed" rev-parse HEAD)
git clone -q "$T/origin.git" "$T/repos/fixture-os"

# The seams on PATH. Only root can give the work tree to uid 65534, so without
# root chown is a no-op.
[ "$(id -u)" = 0 ] || { printf '#!/bin/bash\nexit 0\n' > "$T/bin/chown"; chmod +x "$T/bin/chown"; }
ln -s "$FAKE_DOCKER" "$T/bin/docker"
REAL_TIMEOUT=$(command -v timeout)
cat > "$T/bin/timeout" <<EOF
#!/bin/bash
printf '%s\n' "\$*" >> "$T/timeout.log"
scale() { awk -v s="\$1" -v k="\${FAKE_DOCKER_TIME_SCALE:-1}" 'BEGIN { printf "%.3f", s / k }'; }
a=()
while [ \$# -gt 0 ]; do
  case "\$1" in
    --kill-after=*) a+=("--kill-after=\$(scale "\${1#*=}")"); shift ;;
    -*) a+=("\$1"); shift ;;
    *) a+=("\$(scale "\$1")"); shift; break ;;
  esac
done
exec "$REAL_TIMEOUT" "\${a[@]}" "\$@"
EOF
REAL_CURL=$(command -v curl)
cat > "$T/bin/curl" <<EOF
#!/bin/bash
for a in "\$@"; do case "\$a" in http://*|https://*) h=\${a#*://}; printf '%s\n' "\${h%%[:/]*}" >> "$T/hosts.log" ;; esac; done
exec "$REAL_CURL" "\$@"
EOF
REAL_GIT=$(command -v git)
cat > "$T/bin/git" <<EOF
#!/bin/bash
printf '%s\n' "\$*" >> "$T/git.log"
exec "$REAL_GIT" "\$@"
EOF
for v in fly flyctl orgo; do printf '#!/bin/bash\nprintf "%%s\\n" "%s $*" >> "%s/launch.log"\nexit 1\n' "$v" "$T" > "$T/bin/$v"; done
chmod +x "$T/bin/timeout" "$T/bin/curl" "$T/bin/git" "$T/bin/fly" "$T/bin/flyctl" "$T/bin/orgo"
: > "$T/docker.log"; : > "$T/hosts.log"; : > "$T/git.log"; : > "$T/launch.log"; : > "$T/timeout.log"

export HARNESS="$H" HARNESS_ENV_DIR="$H/env" FLEET_CONF="$H/fleet.conf" REPOS_ROOT="$T/repos"
export HARNESS_SECRET=fixture-harness-secret BOX_NAME=fixture-box JOBS_BOX=fixture-box HUB_BOX_NAME=fixture-hub
export JOBS_SETTINGS_CACHE_S=0 JOBS_RETRIES=0 JOBS_OVERLOAD_RETRIES=0 JOBS_TIMEOUT=10
export FAKE_DOCKER_LOG="$T/docker.log" FAKE_DOCKER_STATE="$T/docker-state" FAKE_DOCKER_NO_IMAGE="$T/no-image"
export FAKE_DOCKER_NO_DAEMON="$T/no-daemon" FAKE_DOCKER_TIME_SCALE=30
# The payload durations (seconds) of the commands under test: the checked command's
# own sleep, run inside the fake docker at FAKE_DOCKER_TIME_SCALE, not a wait of
# this suite (tests/fixed-sleep-guard.bh-10689-test.sh scans literals only).
CMD_S_R3=120 CMD_S_R6=150 CMD_S_LOST=600
export RUN_CHECK_BEAT_S=1
export HOST_MARK="$T/host-mark"
export PATH="$T/bin:$PATH"

: > "$T/srv.log"; : > "$T/srv.port"
node "$SRV" "$T/srv.log" > "$T/srv.port" 2> "$T/srv.err" &
SPID=$!
for _ in $(seq 1 200); do [ -s "$T/srv.port" ] && break; kill -0 "$SPID" 2>/dev/null || break; sleep 0.05; done
PORT=$(head -1 "$T/srv.port")
if [ -z "$PORT" ]; then
  wait "$SPID"; [ "$?" = 3 ] && { echo "SKIP: node:sqlite unavailable in this runtime"; exit 0; }
  echo "setup: worker did not start: $(cat "$T/srv.err")"; exit 1
fi
export JOBS_URL="http://127.0.0.1:$PORT"
trap 'kill "$SPID" 2>/dev/null; scratch_cleanup' EXIT

AUTH="authorization: Bearer $HARNESS_SECRET"
hook() { curl -sS -X "$1" -d "$3" "$JOBS_URL$2"; }
setting() { hook PUT /__setting "$(jq -nc --arg k "$1" --arg v "$2" '{key:$k,value:$v}')" > /dev/null; }
row() { curl -sS "$JOBS_URL/__row?id=$1"; }
lease() { curl -sS "$JOBS_URL/__lease?box=${1:-fixture-box}"; }
jobrows() { curl -sS "$JOBS_URL/__job?ticket=$1"; }
# send <ref> <command> [timeout_s] [cpus] [project] — POST /api/checks as the coord proxy does; prints the answer.
send() {
  curl -sS -X POST -H "$AUTH" -H 'content-type: application/json' \
    -d "$(jq -nc --arg r "$1" --arg c "$2" --argjson t "${3:-null}" --argjson u "${4:-null}" --arg p "${5:-fixture-os}" \
      '{project:$p, ref:$r, command:$c, actor:"console:fixture"} + (if $t == null then {} else {timeout_s:$t} end)
       + (if $u == null then {} else {cpus:$u} end)')" \
    "$JOBS_URL/api/checks"
}
get() { curl -sS -H "$AUTH" "$JOBS_URL/api/checks/$1"; }
tick() { bash "$H/bin/run-check.sh" > "$T/tick.out" 2>&1; echo $? > "$T/tick.rc"; }
nowz() { date -u '+%Y-%m-%dT%H:%M:%SZ'; }
released() { local u; u=$(lease | jq -r '.lease_until // empty'); [ -n "$u" ] && [[ ! $u > $(nowz) ]]; }
runs() { grep -c '^run ' "$T/docker.log"; }
live() { "$T/bin/docker" ps; }
hook POST /__project '{"project":"fixture-os"}' > /dev/null
hook POST /__project '{"project":"other-os"}' > /dev/null

# ============================================================================
echo "R1: exit 3 ends failed with rc 3, a log tail and artifact check_log; the lease is released"
ID1=$(send main 'echo r1-line; cat hello.txt; exit 3' 60 2 | jq -r .check_id)
tick
R=$(row "$ID1")
[ "$(jq -r .status <<<"$R")" = failed ] && [ "$(jq -r .rc <<<"$R")" = 3 ] \
  && ok "R1 status failed, rc 3" || bad "R1 row: $R tick=$(cat "$T/tick.out")"
G=$(get "$ID1")
grep -q r1-line <<<"$(jq -r .log_tail <<<"$G")" && grep -q fixture-line-bh8961 <<<"$(jq -r .log_tail <<<"$G")" \
  && ok "R1 the log tail holds the command's output" || bad "R1 tail: $(jq -r .log_tail <<<"$G")"
[ "$(jq -c .artifact <<<"$G")" = "{\"project\":\"fixture-os\",\"build_id\":\"CHECK-$ID1\",\"name\":\"check_log\"}" ] \
  && ok "R1 artifact names fixture-os CHECK-$ID1 check_log" || bad "R1 artifact: $(jq -c .artifact <<<"$G")"
[ "$(jq -r .sha <<<"$G")" = "$SEED_SHA" ] && [ "$(jq -r .box <<<"$G")" = fixture-box ] \
  && ok "R1 the sha is the fetched commit; box fixture-box" || bad "R1 sha/box: $G"
released && ok "R1 the box lease is released" || bad "R1 lease: $(lease)"
DL=$(grep "^run " "$T/docker.log" | tail -1)
grep -q -- "--rm --name run-check-$ID1 " <<<"$DL" && grep -q -- " --cpus=2 " <<<"$DL" \
  && grep -qF -- " $WANT_IMAGE bash /check/cmd.sh" <<<"$DL" \
  && ok "R1 docker run --rm --name run-check-$ID1 --cpus=2 <image> bash /check/cmd.sh" || bad "R1 docker argv: $DL"
grep -q -- "--kill-after=10 60 docker run" "$T/timeout.log" && ok "R1 timeout --kill-after=10 60 docker run" || bad "R1 timeout argv: $(cat "$T/timeout.log")"
grep -q -- " --user 65534:65534 --cap-drop ALL --security-opt no-new-privileges " <<<"$DL" && grep -qE -- " -v ([^ ]+)/src:/work -v \1/src/\.git:/work/\.git:ro " <<<"$DL" \
  && ok "R1 the container is uid 65534 with no capability and a read-only .git" || bad "R1 docker argv, isolation: $DL"
J=$(jobrows "CHECK-$ID1")
[ "$(jq -r '.[0].kind' <<<"$J")" = check ] && [ "$(jq -r '.[0].status' <<<"$J")" = failed ] && [ "$(jq -r '.[0].project' <<<"$J")" = fixture-os ] \
  && ok "R1 one jobs row kind=check, closed failed" || bad "R1 jobs: $J"
grep -q "run-check: CHECK-$ID1 failed rc=3 box=fixture-box " "$H/logs/run-check.log" \
  && ok "R1 the log line names check, status, rc and box" || bad "R1 log: $(tail -3 "$H/logs/run-check.log")"

# ============================================================================
echo "R2: echo ends ok with rc 0"
ID2=$(send main 'echo r2-ok' | jq -r .check_id)
tick
R=$(row "$ID2")
[ "$(jq -r .status <<<"$R")" = ok ] && [ "$(jq -r .rc <<<"$R")" = 0 ] && ok "R2 ok, rc 0" || bad "R2 row: $R tick=$(cat "$T/tick.out")"
grep -q -- " --cpus=4 " <<<"$(grep "^run --rm --name run-check-$ID2 " "$T/docker.log")" && ok "R2 the default cpus is 4" || bad "R2 docker: $(tail -1 "$T/docker.log")"
[ "$(jq -r '.[0].status' <<<"$(jobrows "CHECK-$ID2")")" = done ] && ok "R2 the jobs row closed done" || bad "R2 jobs: $(jobrows "CHECK-$ID2")"

# ============================================================================
echo "R3: timeout_s 60 with a 120 s command ends in timeout; the container is removed"
ID3=$(send main "echo before-sleep; sleep $CMD_S_R3; echo after-sleep" 60 | jq -r .check_id)  # determinism: ok — the sleep is the command under test, run by the fake docker at FAKE_DOCKER_TIME_SCALE, not a wait
S0=$(date +%s); tick; S1=$(date +%s)
R=$(row "$ID3")
[ "$(jq -r .status <<<"$R")" = timeout ] && ok "R3 status timeout (rc $(jq -r .rc <<<"$R"))" || bad "R3 row: $R tick=$(cat "$T/tick.out")"
[ $((S1 - S0)) -lt 10 ] && ok "R3 the tick ended in $((S1 - S0))s (time scale 30)" || bad "R3 the tick took $((S1 - S0))s"
grep -q "^rm -f run-check-$ID3$" "$T/docker.log" && ok "R3 docker rm -f run-check-$ID3" || bad "R3 docker log: $(tail -3 "$T/docker.log")"
grep -q after-sleep <<<"$(jq -r .log_tail <<<"$R")" && bad "R3 the command ran past its timeout" || ok "R3 the command did not run past its timeout"
released && ok "R3 the box lease is released" || bad "R3 lease: $(lease)"
[ -z "$(live)" ] && ok "R3 no run-check container is left" || bad "R3 live: $(live)"

# ============================================================================
echo "R3b: a SIGKILL (rc 137) before timeout_s is failed, not timeout (an OOM kill)"
ID3B=$(send main 'echo r3b-oom; exit 137' 60 | jq -r .check_id)
tick
R=$(row "$ID3B")
[ "$(jq -r .status <<<"$R")" = failed ] && [ "$(jq -r .rc <<<"$R")" = 137 ] \
  && ok "R3b status failed, rc 137" || bad "R3b row: $R tick=$(cat "$T/tick.out")"
D=$(get "$ID3B" | jq -r .detail)
grep -q "timed out" <<<"$D" && bad "R3b detail claims a timeout: $D" || ok "R3b the detail does not say timed out"
grep -q "^killed by SIGKILL after [0-9]*s of 60s (rc 137" <<<"$D" && ok "R3b detail: $D" || bad "R3b detail: $D"
released && ok "R3b the box lease is released" || bad "R3b lease: $(lease)"
# rc_status itself: 124 is timeout(1)'s own code; 137 is a timeout only at timeout_s.
RS=$(bash -c '. "$1/bin/lib/run-check.sh" >/dev/null 2>&1; for a in "0" "3" "124" "137 179 180" "137 180 180" "137 200 180" "137"; do printf "%s=%s " "${a// /,}" "$(rc_status $a)"; done' _ "$H")
[ "$RS" = "0=ok 3=failed 124=timeout 137,179,180=failed 137,180,180=timeout 137,200,180=timeout 137=failed " ] \
  && ok "R3b rc_status table: $RS" || bad "R3b rc_status table: $RS"

# ============================================================================
echo "R4: a ref that does not resolve fails with rc null, detail clone failed"
ID4=$(send no-such-branch 'echo r4' | jq -r .check_id)
N=$(runs); tick
R=$(row "$ID4")
[ "$(jq -r .status <<<"$R")" = failed ] && [ "$(jq -r .rc <<<"$R")" = null ] && grep -q '^clone failed: .*no-such-branch' <<<"$(jq -r .detail <<<"$R")" \
  && ok "R4 failed, rc null, detail clone failed with git's reason" || bad "R4 row: $R tick=$(cat "$T/tick.out")"
[ "$(runs)" = "$N" ] && released && ok "R4 no docker run; the lease is released" || bad "R4 runs $N -> $(runs) lease $(lease)"
[ "$(jq -r '.[0].status' <<<"$(jobrows "CHECK-$ID4")")" = failed ] && ok "R4 the jobs row closed failed" || bad "R4 jobs: $(jobrows "CHECK-$ID4")"
# A sha ref resolves too.
ID4B=$(send "$SEED_SHA" 'cat hello.txt' | jq -r .check_id)
tick
[ "$(jq -r .status <<<"$(row "$ID4B")")" = ok ] && [ "$(jq -r .sha <<<"$(row "$ID4B")")" = "$SEED_SHA" ] \
  && ok "R4 a commit sha as ref runs that commit" || bad "R4 sha ref: $(row "$ID4B") tick=$(cat "$T/tick.out")"

# ============================================================================
echo "R5 (C7): a held box lease claims nothing; the check stays queued and says so"
curl -sS -X POST -H "$AUTH" -d '{"lane":"run-check","project":"fixture-box","holder":"other-holder","ttl_s":600}' "$JOBS_URL/api/project-leases/acquire" > "$T/acq.json"
ID5=$(send main 'echo r5' | jq -r .check_id)
N=$(runs); tick
[ "$(jq -r .status <<<"$(row "$ID5")")" = queued ] && [ "$(runs)" = "$N" ] \
  && ok "R5 the row stays queued, no docker run" || bad "R5 row: $(row "$ID5") runs $N -> $(runs)"
[ "$(get "$ID5" | jq -r .detail)" = "waiting for a free box" ] && ok "R5 GET detail says waiting for a free box" || bad "R5 GET: $(get "$ID5")"
[ "$(lease | jq -r .holder)" = other-holder ] && ok "R5 the other holder keeps the lease" || bad "R5 lease: $(lease)"
curl -sS -X POST -H "$AUTH" -d "$(jq -nc --argjson f "$(jq .fence "$T/acq.json")" '{lane:"run-check",project:"fixture-box",holder:"other-holder",fence:$f}')" "$JOBS_URL/api/project-leases/release" > /dev/null
tick
[ "$(jq -r .status <<<"$(row "$ID5")")" = ok ] && ok "R5 once the lease is free the next tick runs it" || bad "R5 after release: $(row "$ID5")"

# ============================================================================
echo "R6: TERM mid-run kills the container and releases the lease; the sweep re-queues the check"
ID6=$(send main "echo r6-start; sleep $CMD_S_R6; echo r6-end" | jq -r .check_id)  # determinism: ok — the sleep is the command under test, run by the fake docker at FAKE_DOCKER_TIME_SCALE, not a wait
bash "$H/bin/run-check.sh" > "$T/tick6.out" 2>&1 & TP=$!
for _ in $(seq 1 100); do [ -f "$T/docker-state/run-check-$ID6.pid" ] && break; sleep 0.1; done
kill -TERM "$TP"; wait "$TP"; RC6=$?
[ "$RC6" = 143 ] && ok "R6 the lane exits 143 on TERM" || bad "R6 rc $RC6: $(cat "$T/tick6.out")"
grep -q "^rm -f run-check-$ID6$" "$T/docker.log" && [ -z "$(live)" ] && ok "R6 docker rm -f run-check-$ID6; nothing left running" || bad "R6 docker: $(tail -3 "$T/docker.log") live=$(live)"
released && ok "R6 the box lease is released" || bad "R6 lease: $(lease)"
[ "$(jq -r .status <<<"$(row "$ID6")")" = running ] && ok "R6 the row stays running until its lease ends" || bad "R6 row: $(row "$ID6")"
[ "$(jq -r '.[0].status' <<<"$(jobrows "CHECK-$ID6")")" = failed ] && ok "R6 the trap closed the jobs row failed" || bad "R6 jobs: $(jobrows "CHECK-$ID6")"
hook POST /__expire "{\"id\":$ID6}" > /dev/null
setting checks.max_attempts 3
ID6B=$(send main 'echo r6-other' | jq -r .check_id)
tick
R=$(row "$ID6")
[ "$(jq -r .attempts <<<"$R")" = 1 ] && [ "$(jq -r .status <<<"$R")" = ok ] && grep -q r6-end <<<"$(jq -r .log_tail <<<"$R")" \
  && ok "C2 the sweep re-queued it (attempts 1) and this tick ran it to the end" || bad "C2 row: $R tick=$(cat "$T/tick.out")"
[ "$(jq -r .status <<<"$(row "$ID6B")")" = queued ] && ok "C3 the older check went first; the newer one waits" || bad "C3 row: $(row "$ID6B")"
# Park it so later cases claim what they send.
hook POST /__claim "{\"id\":$ID6B,\"claimer\":\"parked.1\",\"box\":\"parked\"}" > /dev/null
[ "$(jq -r '.[0].status' <<<"$(jobrows "CHECK-$ID6-r1")")" = done ] && ok "R6 the retry metered its own jobs row CHECK-$ID6-r1" || bad "R6 jobs r1: $(jobrows "CHECK-$ID6-r1")"
setting checks.max_attempts 2

# ============================================================================
echo "R7: the command cannot reach the host"
ID7=$(send main 'touch "$HOST_MARK"; echo "mark=[$HOST_MARK] home=[$HOME]"' | jq -r .check_id)
rm -f "$HOST_MARK"
tick
[ ! -e "$HOST_MARK" ] && ok "R7 no file at the host path" || bad "R7 $HOST_MARK exists"
grep -q 'mark=\[\] home=\[/tmp\]' <<<"$(jq -r .log_tail <<<"$(row "$ID7")")" \
  && ok "R7 no variable of the lane reached the command" || bad "R7 tail: $(jq -r .log_tail <<<"$(row "$ID7")")"
CF=$(ls -d "$H/checks/fixture-os-CHECK-$ID7-"*/cmd.sh 2>/dev/null | head -1)
[ "$(cat "$CF" 2>/dev/null)" = 'touch "$HOST_MARK"; echo "mark=[$HOST_MARK] home=[$HOME]"' ] \
  && ok "R7 cmd.sh holds the command bytes as sent" || bad "R7 cmd.sh: $(cat "$CF" 2>/dev/null)"

# ============================================================================
echo "L1: a box lease lost mid-run kills the container and re-queues the check"
ID8=$(send main "echo l1; sleep $CMD_S_LOST" | jq -r .check_id)  # determinism: ok — the sleep is the command under test, run by the fake docker at FAKE_DOCKER_TIME_SCALE, not a wait
bash "$H/bin/run-check.sh" > "$T/tick8.out" 2>&1 & TP=$!
for _ in $(seq 1 100); do [ -f "$T/docker-state/run-check-$ID8.pid" ] && break; sleep 0.1; done
hook POST /__steal '{"box":"fixture-box"}' > /dev/null
S0=$(date +%s); wait "$TP"; S1=$(date +%s)
R=$(row "$ID8")
[ "$(jq -r .status <<<"$R")" = queued ] && grep -q '^lost: box lease' <<<"$(jq -r .detail <<<"$R")" \
  && ok "L1 queued again, detail lost: box lease" || bad "L1 row: $R tick=$(cat "$T/tick8.out")"
grep -q "^rm -f run-check-$ID8$" "$T/docker.log" && [ -z "$(live)" ] && ok "L1 docker rm -f run-check-$ID8 within $((S1 - S0))s" || bad "L1 docker: $(tail -3 "$T/docker.log")"
[ "$(lease | jq -r .holder)" = thief ] && ok "L1 the new holder keeps the box lease" || bad "L1 lease: $(lease)"
curl -sS -X POST -H "$AUTH" -d "$(jq -nc --argjson f "$(lease | jq .fence)" '{lane:"run-check",project:"fixture-box",holder:"thief",fence:$f}')" "$JOBS_URL/api/project-leases/release" > /dev/null
# Park it so later cases claim what they send.
hook POST /__claim "{\"id\":$ID8,\"claimer\":\"parked.1\",\"box\":\"parked\"}" > /dev/null

# ============================================================================
echo "L2: a check lease lost mid-run (heartbeat 409) kills the container and posts no result"
ID9=$(send main "echo l2; sleep $CMD_S_LOST" | jq -r .check_id)  # determinism: ok — the sleep is the command under test, run by the fake docker at FAKE_DOCKER_TIME_SCALE, not a wait
hook PUT /__answer "$(jq -nc --arg p "/api/checks/$ID9/heartbeat" '{prefix:$p,status:409,body:"{\"error\":\"lost\"}"}')" > /dev/null
bash "$H/bin/run-check.sh" > "$T/tick9.out" 2>&1 & TP=$!
for _ in $(seq 1 100); do [ -f "$T/docker-state/run-check-$ID9.pid" ] && break; sleep 0.1; done
wait "$TP"
hook PUT /__answer '{}' > /dev/null
R=$(row "$ID9")
[ "$(jq -r .status <<<"$R")" = running ] && [ "$(jq -r .log_tail <<<"$R")" = null ] \
  && ok "L2 no result posted; the row waits for the sweep" || bad "L2 row: $R tick=$(cat "$T/tick9.out")"
grep -q "^rm -f run-check-$ID9$" "$T/docker.log" && [ -z "$(live)" ] && ok "L2 docker rm -f run-check-$ID9" || bad "L2 docker: $(tail -3 "$T/docker.log")"
released && ok "L2 the box lease is released" || bad "L2 lease: $(lease)"
[ "$(jq -r '.[0].status' <<<"$(jobrows "CHECK-$ID9")")" = failed ] && ok "L2 the jobs row closed failed" || bad "L2 jobs: $(jobrows "CHECK-$ID9")"
hook POST /__expire "{\"id\":$ID9}" > /dev/null
setting checks.max_attempts 1
curl -sS -X POST -H "$AUTH" -d '{"claimer":"sweep.1","box":"sweep","projects":["no-such-project"]}' "$JOBS_URL/api/checks/claim" > /dev/null
setting checks.max_attempts 2
[ "$(jq -r .status <<<"$(row "$ID9")")" = failed ] && ok "L2 the next claim sweep ends it (max attempts 1)" || bad "L2 sweep: $(row "$ID9")"

# ============================================================================
echo "I1: the same (project, ref, command) twice is one check id and one run"
A=$(send main 'echo i1-once')
B=$(send main 'echo i1-once')
[ "$(jq -r .check_id <<<"$A")" = "$(jq -r .check_id <<<"$B")" ] && [ "$(jq -r .deduped <<<"$B")" = true ] \
  && ok "I1 one check id, the resend deduped" || bad "I1 answers: $A / $B"
tick; tick
[ "$(grep -c "^run --rm --name run-check-$(jq -r .check_id <<<"$A") " "$T/docker.log")" = 1 ] \
  && ok "I1 one docker run in two ticks" || bad "I1 docker runs: $(grep -c "run-check-$(jq -r .check_id <<<"$A") " "$T/docker.log")"
C=$(send main 'echo i1-once')
[ "$(jq -r .status <<<"$C")" = ok ] && ok "I1 a resend after the run returns its result, status ok" || bad "I1 after: $C"

# ============================================================================
echo "C1-C8: the claim decision table"
# C1 (a queued check of an owned project is claimed) is R1. C2 and C3 are in R6.
IDO=$(send main 'echo other-project' 60 4 other-os | jq -r .check_id)
N=$(runs); tick
[ "$(jq -r .status <<<"$(row "$IDO")")" = queued ] && [ "$(runs)" = "$N" ] \
  && ok "C4 a check of a project another box owns is not claimed" || bad "C4 row: $(row "$IDO")"
IDL=$(send main 'echo live-lease' | jq -r .check_id)
hook POST /__claim "{\"id\":$IDL,\"claimer\":\"elsewhere.1\",\"box\":\"elsewhere\"}" > /dev/null
tick
R=$(row "$IDL")
[ "$(jq -r .claimed_by <<<"$R")" = elsewhere.1 ] && [ "$(jq -r .status <<<"$R")" = running ] \
  && ok "C5 a running check with a live lease is not taken" || bad "C5 row: $R"
hook POST /__expire "{\"id\":$IDL}" > /dev/null
setting checks.max_attempts 1
tick
R=$(row "$IDL")
[ "$(jq -r .status <<<"$R")" = failed ] && grep -q '^lost' <<<"$(jq -r .detail <<<"$R")" \
  && ok "C6 a lost check at max attempts is failed, detail lost, not run" || bad "C6 row: $R"
setting checks.max_attempts 2
# C7 (lease held by another holder) is R5; C8 (image missing) is P1.

# ============================================================================
echo "B1: a concurrency rule kind=check max 0 re-queues with the reason and runs nothing"
hook POST /__rule '{"scope":"repo","selector":"*","kind":"check","max":0}' > /dev/null
IDB=$(send main 'echo b1' | jq -r .check_id)
N=$(runs); tick
R=$(row "$IDB")
# The detail quotes the rule's own scope ("REFUSED repo :: ..."), not the
# fallback: job_open runs in $(...), so the lane reads its stdout, never the
# JOB_REFUSED its subshell set.
[ "$(jq -r .status <<<"$R")" = queued ] && grep -q '^refused: REFUSED repo :: ' <<<"$(jq -r .detail <<<"$R")" \
  && ok "B1 queued, detail $(jq -r .detail <<<"$R" | cut -c1-40)..." || bad "B1 row: $R tick=$(cat "$T/tick.out")"
[ "$(runs)" = "$N" ] && released && ok "B1 no docker run; the lease is released" || bad "B1 runs $N -> $(runs) lease $(lease)"
[ "$(jq -r 'length' <<<"$(jobrows "CHECK-$IDB")")" = 0 ] && ok "B1 no jobs row opened" || bad "B1 jobs: $(jobrows "CHECK-$IDB")"
hook POST /__rule '{"scope":"repo","selector":"*","kind":"check","max":null}' > /dev/null
tick
[ "$(jq -r .status <<<"$(row "$IDB")")" = ok ] && [ "$(jq -r '.[0].kind + " " + .[0].status' <<<"$(jobrows "CHECK-$IDB")")" = "check done" ] \
  && ok "B1 with the rule gone it runs, metered as a kind=check row" || bad "B1 after: $(row "$IDB") $(jobrows "CHECK-$IDB")"

# ============================================================================
echo "P1 (C8): no image claims nothing and writes one ALERTS line in two ticks"
touch "$FAKE_DOCKER_NO_IMAGE"
IDP=$(send main 'echo p1' | jq -r .check_id)
A0=$(grep -c 'run-check preflight failed' "$H/logs/ALERTS.log" 2>/dev/null)
tick; tick
[ "$(jq -r .status <<<"$(row "$IDP")")" = queued ] && ok "P1 the check stays queued" || bad "P1 row: $(row "$IDP")"
[ "$(( $(grep -c 'run-check preflight failed' "$H/logs/ALERTS.log" 2>/dev/null) - A0 ))" = 1 ] \
  && ok "P1 one ALERTS line" || bad "P1 alerts: $(grep 'preflight' "$H/logs/ALERTS.log" 2>/dev/null)"
grep -q "claim" <<<"$(tail -4 "$T/srv.log")" && bad "P1 a claim was sent" || ok "P1 no claim was sent"
rm -f "$FAKE_DOCKER_NO_IMAGE"
tick
[ "$(jq -r .status <<<"$(row "$IDP")")" = ok ] && ok "P1 with the image back the check runs" || bad "P1 after: $(row "$IDP")"

# ============================================================================
echo "F1: bin/fetch-artifact.sh reads check_log under checks/"
P=$(bash "$H/bin/fetch-artifact.sh" --path fixture-os "CHECK-$ID1" check_log); RC=$?
[ "$RC" = 0 ] && [[ $P == "$H/checks/fixture-os-CHECK-$ID1-"*/check.log ]] && grep -q r1-line "$P" \
  && ok "F1 rc 0, $P holds the full log" || bad "F1 rc=$RC path=$P"
OUT=$(bash "$H/bin/fetch-artifact.sh" fixture-os "CHECK-$ID1" check_log cmd-fixture-f1); RC=$?
[ "$RC" = 0 ] && grep -q r1-line <<<"$(jq -r .content <<<"$OUT")" && ok "F1 the JSON answer carries the log" || bad "F1 json rc=$RC $OUT"
bash "$H/bin/fetch-artifact.sh" --path fixture-os "CHECK-$ID1" pipeline > /dev/null 2>&1; RC=$?
[ "$RC" != 0 ] && ok "F1 another artifact name does not read the checks dir (rc $RC)" || bad "F1 pipeline resolved under checks/"

# ============================================================================
echo "K1: check dirs older than RUN_CHECK_KEEP_DAYS are removed"
mkdir -p "$H/checks/fixture-os-CHECK-999-20000101000000" "$H/checks/fixture-os-CHECK-998-20000101000000"
touch -d '10 days ago' "$H/checks/fixture-os-CHECK-999-20000101000000"
tick
[ ! -d "$H/checks/fixture-os-CHECK-999-20000101000000" ] && [ -d "$H/checks/fixture-os-CHECK-998-20000101000000" ] \
  && ok "K1 the 10-day-old dir is gone, a fresh one stays" || bad "K1 checks: $(ls "$H/checks")"

# ============================================================================
echo "G1: the lane-off switch and the hub box claim nothing"
IDG=$(send main 'echo g1' | jq -r .check_id)
touch "$H/flags/lane-off-run-check"; tick; rm -f "$H/flags/lane-off-run-check"
[ "$(jq -r .status <<<"$(row "$IDG")")" = queued ] && ok "G1 lane-off-run-check: nothing claimed" || bad "G1 lane-off: $(row "$IDG")"
BOX_NAME=fixture-hub JOBS_BOX=fixture-hub HUB_BOX_NAME=fixture-hub tick
[ "$(jq -r .status <<<"$(row "$IDG")")" = queued ] && ok "G1 the hub box claims nothing" || bad "G1 hub: $(row "$IDG")"

# ============================================================================
echo "N1/N2: no request leaves 127.0.0.1; no box launch"
OTHER=$(grep -v '^127\.0\.0\.1$' "$T/hosts.log" | sort -u)
[ -s "$T/hosts.log" ] && [ -z "$OTHER" ] && ok "N1 every HTTP request went to 127.0.0.1 ($(wc -l < "$T/hosts.log"))" || bad "N1 hosts: $OTHER"
GH=$(grep -Ei 'github|https?://' "$T/git.log")
[ -s "$T/git.log" ] && [ -z "$GH" ] && ok "N1 no git call names GitHub or an http remote ($(wc -l < "$T/git.log") calls)" || bad "N1 git: $GH"
[ ! -s "$T/launch.log" ] && ok "N2 no fly, flyctl or orgo call" || bad "N2 launch: $(cat "$T/launch.log")"
[ -z "$(live)" ] && ok "N2 no run-check container is left running" || bad "N2 live: $(live)"

# ============================================================================
echo "N3: the node suites of the worker routes, the coord row and the MCP tools"
for f in "$DIR/worker/jobs/src/routes/retention.d/bh-8961-checks.js" "$DIR/console-ui/functions/_lib/coord-writes.d/8961-checks.js" \
         "$DIR/mcp/tools/checks.mjs"; do
  [ -f "$f" ] || bad "N3 $f missing"
done
( cd "$DIR/worker/jobs" && node --test test/checks.bh-8961.test.js test/checks-explain.bh-8961.test.js ) > "$T/n1.out" 2>&1 \
  && ok "N3 worker/jobs/test/checks.bh-8961.test.js and checks-explain.bh-8961.test.js" || bad "N3 worker: $(grep -E '^not ok' "$T/n1.out" | head -5)"
( cd "$DIR/console-ui" && node scripts/coord-writes-build.mjs >/dev/null && node --test tests/coord-writes-checks.bh-8961.test.js ) > "$T/n2.out" 2>&1 \
  && ok "N3 console-ui/tests/coord-writes-checks.bh-8961.test.js" || bad "N3 console: $(grep -E '^not ok' "$T/n2.out" | head -5)"
( cd "$DIR/mcp" && node --test test/checks.bh-8961.test.mjs ) > "$T/n3.out" 2>&1 \
  && ok "N3 mcp/test/checks.bh-8961.test.mjs" || bad "N3 mcp: $(grep -E '^not ok' "$T/n3.out" | head -5)"

echo "PASS=$PASS FAIL=$FAIL"
[ "$FAIL" = 0 ]
