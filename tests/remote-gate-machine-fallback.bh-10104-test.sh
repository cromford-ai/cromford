#!/bin/bash
# tests/remote-gate-machine-fallback.bh-10104-test.sh — BH-10104: an unpinned
# bin/remote-gate.sh run whose test-host machine is short of free space tries
# the other started machines of the app before its exit 125.
#
# THE DEFECT. The host-side rg_room sweeps, measures again and exits 125 with
# "Retry on another machine (TESTHOST_TARGET)". The client returned that rc.
# Nothing tried another machine, while three idle machines had room.
#
# The REAL bin/remote-gate.sh runs under env -i. flyctl, ssh, rsync, nc, df and
# hostname are PATH shims; nothing talks to Fly. A job the gate sends is
# EXECUTED locally (RG_RUN_DIR per fake machine, the seam the other remote-gate
# suites use), so the room check, the marker and the probe are the real code.
#   F1  pool route (fly-ssh), A short, B has room: the run moves to B; one
#       machine list call with the route's token and FLY_ACCESS_TOKEN unset;
#       the move line names B, A and A's free MB; "reached ... B"; no marker on
#       stdout. F1c: the same in -- mode, stdout is the command's output only.
#   F2  every machine short: 125, the last remote-gate: line lists each one.
#       F2b a stopped machine is never probed. F2c free = need moves. F2d the
#       moved run comes back short (a race): the next one, then the listing.
#       F2e the list holds only A: one line, 125.
#   F3  TESTHOST_MACHINE pins: today's text, no list. F3b openssh with
#       TESTHOST_TARGET: the same. F3c TESTHOST_TARGET= (empty) is unpinned.
#       F3d a pinned command that prints a marker-shaped line: no fallback.
#   F4  order: fewest runs, then most free MB, then the lower machine id.
#   F5  the list fails / a probe prints nothing / no jq / 125 with no marker /
#       another run's mark / "RUNNER FAILURE" text from the command.
#   F6  openssh unpinned: B's probe and run go through a proxy this run starts
#       on a port above TESTHOST_PORT to B's private_ip. F6b A's hostname empty.
#   K1  REMOTE_GATE_MACHINE_FALLBACK=0: today's behavior, an empty mark.
#       K2 the knob 2: 125 before anything is sent.
#   J1  the real composed job, run locally short: the marker line on stdout;
#       an empty mark prints none. J2 the real probe job: ROOM <host> <free> 2.
#
# Run from anywhere: bash tests/remote-gate-machine-fallback.bh-10104-test.sh   (exit 0 = pass)
set -uo pipefail
. "$(dirname "$0")/lib/scratch.sh" || exit 1
unset POOL_MODE TESTHOST_KEY FLY_API_TOKEN FLY_ACCESS_TOKEN REMOTE_GATE_ROUTE_ENV TESTHOST_ROUTE_EXPIRES \
  REMOTE_GATE_TRANSPORT TESTHOST_MACHINE TESTHOST_TARGET RG_FLY_MACHINE RG_RUN_DIR RG_PROBE_ROOT FAKE_MACHINE
REPO=$(cd "$(dirname "$0")/.." && pwd)
GATE="$REPO/bin/remote-gate.sh"
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); }
bad() { FAIL=$((FAIL+1)); echo "FAIL: $1"; }
[ -f "$GATE" ] || { echo "FAIL: bin/remote-gate.sh is missing"; exit 1; }

FIX="$T/fix"; FB="$T/fakebin"; KEEP="$T/keep"
mkdir -p "$FB" "$KEEP" "$T/h/flags" "$T/h/logs" "$T/home" "$T/tmp"
: > "$T/h/flags/lane-off-testhost-tick"
export FIX FB
# Machine ids unique to this file.
A=0a10104f00aa01; B=0a10104f00bb02; C=0a10104f00cc03

# flyctl: every call logged. `machine list` prints the fixture machines as Fly's
# JSON (or fails / prints garbage on a flag file). `proxy P:22 [target]` binds
# a fake port to a machine and stays up until TERM. `ssh console -C hostname`
# answers like an unpinned call. `ssh console --machine <id> -C "bash -s"`
# executes the job as that machine.
cat > "$FB/flyctl" <<'STUB'
#!/bin/bash
echo "$*" >> "$FIX/fly-calls"
case "$1 ${2:-}" in
  "machine list")
    echo "FLY_ACCESS_TOKEN=${FLY_ACCESS_TOKEN-<unset>} FLY_API_TOKEN=${FLY_API_TOKEN-<unset>}" >> "$FIX/list-env"
    [ -f "$FIX/list-fails" ] && { echo "Error: machines list: unauthorized" >&2; exit 1; }
    ids=$(ls "$FIX/m"); [ -f "$FIX/list-reverse" ] && ids=$(ls -r "$FIX/m")
    first=1; printf '['
    for id in $ids; do
      [ "$first" = 1 ] || printf ','; first=0
      printf '{"id":"%s","state":"%s","private_ip":"%s","region":"sjc"}' "$id" "$(cat "$FIX/m/$id/state")" "$(cat "$FIX/m/$id/ip")"
    done
    printf ']\n'; exit 0 ;;
  "proxy "*)
    port=${2%%:*}; tgt=""; [ "${3:-}" != -a ] && tgt=${3:-}
    if [ -z "$tgt" ]; then m=$(cat "$FIX/first")
    else case "$tgt" in
      *.vm.*.internal) m=${tgt%%.vm.*} ;;
      *) m=$(grep -lxF -- "$tgt" "$FIX"/m/*/ip 2>/dev/null | head -n 1); m=$(basename "$(dirname "$m")") ;;
    esac; fi
    [ -e "$FIX/port-$port" ] && exit 1
    echo "$port $$" >> "$FIX/proxy-pids"
    echo "$m" > "$FIX/port-$port"
    trap 'rm -f "$FIX/port-$port"; exit 0' TERM INT
    n=0; while [ "$n" -lt 600 ]; do sleep 0.2; n=$((n + 1)); done
    rm -f "$FIX/port-$port"; exit 0 ;;
  "ssh console")
    m=""; cmd=""
    while [ $# -gt 0 ]; do case "$1" in --machine) m=$2; shift ;; -C) cmd=$2; break ;; esac; shift; done
    case "$cmd" in
      hostname) f=$(cat "$FIX/first"); printf 'No machine specified, using %s in region sjc\n%s\n' "$f" "$f"; exit 0 ;;
      "bash -s") exec "$FB/runjob" "$m" ;;
    esac
    exit 1 ;;
esac
exit 0
STUB
# runjob <machine> — the job on stdin, executed as that machine.
cat > "$FB/runjob" <<'STUB'
#!/bin/bash
m=$1; mkdir -p "$FIX/jobs"
job=$(mktemp "$FIX/jobs/job.XXXXXX"); cat > "$job"
if grep -q 'remote-gate room probe' "$job"; then k=probe
elif grep -q '^rg_prep ' "$job"; then k=prep
elif grep -q 'mount.lock mkdir -p' "$job"; then k=mkdir
else k=run; fi
mv "$job" "$job.$m.$k"; job="$job.$m.$k"
echo "job $m $k" >> "$FIX/events"
[ "$k" = probe ] && [ -f "$FIX/m/$m/mute" ] && exit 255
[ "$k" = mkdir ] && sed -i "s#^flock .* mkdir -p .*#mkdir -p '$FIX/m/$m/run/base'#" "$job"
RG_RUN_DIR="$FIX/m/$m/run" RG_PROBE_ROOT="$FIX/m/$m/srv" FAKE_MACHINE="$m" bash "$job"; rc=$?
[ "$k" = probe ] && [ -f "$FIX/m/$m/shrink" ] && cp "$FIX/m/$m/shrink" "$FIX/m/$m/free"
exit "$rc"
STUB
cat > "$FB/nc" <<'STUB'
#!/bin/bash
for a in "$@"; do p=$a; done
[ -e "$FIX/port-$p" ]
STUB
# ssh (openssh): the machine is the one the port's proxy goes to.
cat > "$FB/ssh" <<'STUB'
#!/bin/bash
echo "$*" >> "$FIX/ssh-calls"
p=""; prev=""; for a in "$@"; do [ "$a" = root@localhost ] && break; [ "$prev" = -p ] && p=$a; prev=$a; done
m=$(cat "$FIX/port-$p" 2>/dev/null) || exit 255
while [ $# -gt 0 ] && [ "$1" != root@localhost ]; do shift; done; shift
case "${1:-}" in
  hostname) printf '%s\n' "$m"; exit 0 ;;
  bash) exec "$FB/runjob" "$m" ;;
  flock) mkdir -p "$FIX/m/$m/run/base"; echo "job $m mkdir" >> "$FIX/events"; exit 0 ;;
esac
exit 255
STUB
# rsync: copies the tree into the machine's run dir; logs the machine.
cat > "$FB/rsync" <<'STUB'
#!/bin/bash
rsh=""; args=()
while [ $# -gt 0 ]; do case "$1" in -e) rsh=$2; shift 2; continue ;; esac; args+=("$1"); shift; done
n=${#args[@]}; src=${args[n-2]}; dest=${args[n-1]}
if [ -n "${RG_FLY_MACHINE:-}" ]; then m=$RG_FLY_MACHINE
else p=$(sed -n 's/.* -p \([0-9]*\).*/\1/p' <<<"$rsh"); m=$(cat "$FIX/port-$p" 2>/dev/null) || exit 12; fi
echo "rsync $m" >> "$FIX/events"
path=${dest#*:}; sub=${path#/srv/tmp/runs/*/}
mkdir -p "$FIX/m/$m/run/$sub" && cp -a "$src." "$FIX/m/$m/run/$sub"
STUB
cat > "$FB/df" <<'STUB'
#!/bin/bash
[ -n "${FAKE_MACHINE:-}" ] || exec /bin/df "$@"
f=$(cat "$FIX/m/$FAKE_MACHINE/free" 2>/dev/null || echo 0)
echo "Filesystem 1024-blocks Used Available Capacity Mounted on"
echo "tmpfs 99999999 0 $((f * 1024)) 1% /srv/tmp"
STUB
cat > "$FB/hostname" <<'STUB'
#!/bin/bash
[ -n "${FAKE_MACHINE:-}" ] && [ -f "$FIX/m/$FAKE_MACHINE/nohost" ] && exit 1
echo "${FAKE_MACHINE:-gatebox}"
STUB
printf '#!/bin/bash\necho "        Valid: from 2026-01-01T00:00:00 to 2099-01-01T00:00:00"\n' > "$FB/ssh-keygen"
chmod +x "$FB"/*
# A PATH with no jq (F5c): every tool of /usr/bin and /bin but jq.
NJ="$T/nojq"; mkdir -p "$NJ"
for f in /usr/bin/* /bin/*; do b=${f##*/}; [ "$b" = jq ] || [ -e "$NJ/$b" ] || ln -s "$f" "$NJ/$b" 2>/dev/null; done

mkdir -p "$T/home/.fly"; printf 'k\n' > "$T/home/.fly/testhost-key"; printf 'c\n' > "$T/home/.fly/testhost-key-cert.pub"
E="$T/env"; mkdir -p "$E"; chmod 700 "$E"
printf 'REMOTE_GATE_TRANSPORT=fly-ssh\nFLY_API_TOKEN=FlyV1 fm2_fixture-token-10104\n' > "$E/testhost.env"

SRC="$T/src"; mkdir -p "$SRC/tests"
printf '#!/bin/bash\nhostname > "$FIX/ran-on"\necho suite-ran\n' > "$SRC/tests/ok.sh"

# gone <pid> — the pid exits within 3 s (a TERMed fake proxy ends on its next tick).
gone() { local i; for ((i = 0; i < 30; i++)); do kill -0 "$1" 2>/dev/null || return 0; sleep 0.1; done; return 1; }
stop_proxies() {
  local port pid
  [ -f "$FIX/proxy-pids" ] || return 0
  while read -r port pid; do kill "$pid" 2>/dev/null; done < "$FIX/proxy-pids"
  # Wait: a TERMed proxy removes its port file on exit, and must not remove
  # the next case's.
  while read -r port pid; do gone "$pid"; done < "$FIX/proxy-pids"
  return 0
}
reset() { stop_proxies; scratch_rm "$FIX"; mkdir -p "$FIX/m"; echo "$A" > "$FIX/first"; }
mach() { # mach <id> <free MB> [runs] [state] [ip]
  local d="$FIX/m/$1" i
  mkdir -p "$d/srv/runs"; echo "$2" > "$d/free"
  for ((i = 1; i <= ${3:-0}; i++)); do mkdir -p "$d/srv/runs/r$i"; done
  echo "${4:-started}" > "$d/state"; echo "${5:-2001:db8::${1: -2}}" > "$d/ip"
}
# gate <env...> -- <gate args...>; GOUT / GERR / GRC. Needs 500 MB (factor 0).
gate() {
  local envs=() p="$FB:/usr/bin:/bin"
  while [ "$1" != -- ]; do envs+=("$1"); shift; done; shift
  GOUT=$(cd "$T" && env -i PATH="$p" HOME="$T/home" HARNESS="$T/h" JOBS_URL= FIX="$FIX" FB="$FB" TMPDIR="$T/tmp" \
    TESTHOST_APP=fixture TESTHOST_PORT=10022 TESTHOST_ORG=fixture-org REMOTE_GATE_PROXY_WAIT_S=3 \
    REMOTE_GATE_MIN_FREE_MB=500 REMOTE_GATE_FREE_FACTOR=0 \
    ${envs[@]+"${envs[@]}"} bash "$GATE" "$@" 2>"$T/gerr"); GRC=$?
  GERR=$(cat "$T/gerr")
}
pool() { gate POOL_MODE=1 HARNESS_ENV_DIR="$E" FLY_ACCESS_TOKEN=fixture-user-token "$@"; }
lists() { cat "$FIX/fly-calls" 2>/dev/null | grep -c '^machine list'; }
ranon() { cat "$FIX/ran-on" 2>/dev/null; }
lastrg() { printf '%s\n%s\n' "$GOUT" "$GERR" | grep '^remote-gate:' | grep -v '^remote-gate:   ' | tail -n 1; }
ev() { cat "$FIX/events" 2>/dev/null; }

# ── F1 ──────────────────────────────────────────────────────────────────────
reset; mach "$A" 100; mach "$B" 9000
pool -- "$SRC" tests/ok.sh
[ "$GRC" = 0 ] && ok || bad "F1 exit $GRC, want 0 (the run moves to B): $GERR"
[ "$(ranon)" = "$B" ] && ok || bad "F1 ran on '$(ranon)', want $B"
[ "$(lists)" = 1 ] && ok || bad "F1 want exactly one machine list call, got $(lists)"
grep -q -- '-a fixture --json' <<<"$(grep '^machine list' "$FIX/fly-calls" 2>/dev/null)" && ok || bad "F1 the list call: $(cat "$FIX/fly-calls")"
[ "$(sort -u "$FIX/list-env" 2>/dev/null)" = "FLY_ACCESS_TOKEN=<unset> FLY_API_TOKEN=FlyV1 fm2_fixture-token-10104" ] && ok \
  || bad "F1 the list must use the route's token with FLY_ACCESS_TOKEN unset: $(cat "$FIX/list-env" 2>/dev/null)"
grep -qF "remote-gate: test-host machine $A has 100 MB free, need 500; this run moves to $B (9000 MB free, 0 runs); refused: $A 100 MB" <<<"$GERR" \
  && ok || bad "F1 the move line: $GERR"
grep -qx "remote-gate: reached test-host machine $B" <<<"$GERR" && ok || bad "F1 no 'reached test-host machine $B' line: $GERR"
grep -q '@@remote-gate-room' <<<"$GOUT$GERR" && bad "F1 the room marker reached the caller: $GOUT" || ok
grep -q "^job $A probe" <<<"$(ev)" && bad "F1 the short machine A was probed again: $(ev)" || ok
grep -q "^rsync $B" <<<"$(ev)" && ok || bad "F1 no upload to B: $(ev)"
cp "$FIX"/jobs/*."$A".run "$KEEP/run-armed" 2>/dev/null
cp "$FIX"/jobs/*."$B".probe "$KEEP/probe" 2>/dev/null

# F1c: -- mode; stdout is the command's own output.
reset; mach "$A" 100; mach "$B" 9000
pool -- "$SRC" -- sh -c 'echo "cmd on $(hostname)"'
[ "$GRC" = 0 ] && [ "$GOUT" = "cmd on $B" ] && ok || bad "F1c exit $GRC, stdout '$GOUT' (want 'cmd on $B'): $GERR"

# ── F2 ──────────────────────────────────────────────────────────────────────
reset; mach "$A" 100; mach "$B" 200
pool -- "$SRC" tests/ok.sh
[ "$GRC" = 125 ] && ok || bad "F2 exit $GRC, want 125"
grep -qxF "remote-gate: RUNNER FAILURE — no test-host machine has room for this run, need 500 MB: $A 100 MB, $B 200 MB; this says nothing about the branch; nothing ran" <<<"$(lastrg)" \
  && ok || bad "F2 the last remote-gate: line: $(lastrg)"
grep -q "^rsync $B" <<<"$(ev)" && bad "F2 uploaded to a short B: $(ev)" || ok
# F2b: a stopped machine is never probed.
reset; mach "$A" 100; mach "$B" 200; mach "$C" 9000 0 stopped
pool -- "$SRC" tests/ok.sh
[ "$GRC" = 125 ] && ! grep -q "^job $C" <<<"$(ev)" && ok || bad "F2b exit $GRC; a stopped C was probed: $(ev)"
# F2c: free = need is enough.
reset; mach "$A" 100; mach "$B" 500
pool -- "$SRC" tests/ok.sh
[ "$GRC" = 0 ] && [ "$(ranon)" = "$B" ] && ok || bad "F2c free = need: exit $GRC, ran on '$(ranon)'"
# F2d: B and C probe with room, then their runs come back short.
reset; mach "$A" 100; mach "$B" 9000; mach "$C" 8000
echo 150 > "$FIX/m/$B/shrink"; echo 160 > "$FIX/m/$C/shrink"
pool -- "$SRC" tests/ok.sh
[ "$GRC" = 125 ] && ok || bad "F2d exit $GRC, want 125"
[ "$(grep -c ' run$' <<<"$(ev)")" = 3 ] && grep -q "^job $B run" <<<"$(ev)" && grep -q "^job $C run" <<<"$(ev)" \
  && ok || bad "F2d want one run attempt on each of A, B, C: $(ev)"
grep -qF "$A 100 MB, $B 150 MB, $C 160 MB" <<<"$(lastrg)" && ok || bad "F2d the listing: $(lastrg)"
# F2d2: only B comes back short; C takes the run.
reset; mach "$A" 100; mach "$B" 9000; mach "$C" 8000; echo 150 > "$FIX/m/$B/shrink"
pool -- "$SRC" tests/ok.sh
[ "$GRC" = 0 ] && [ "$(ranon)" = "$C" ] && ok || bad "F2d2 exit $GRC, ran on '$(ranon)', want $C: $GERR"
# F2e: the list holds only A.
reset; mach "$A" 100
pool -- "$SRC" tests/ok.sh
[ "$GRC" = 125 ] && grep -q 'no other started machine' <<<"$(lastrg)" && ok || bad "F2e exit $GRC: $(lastrg)"

# ── F3 ──────────────────────────────────────────────────────────────────────
reset; mach "$A" 100; mach "$B" 9000
pool TESTHOST_MACHINE="$A" -- "$SRC" tests/ok.sh
[ "$GRC" = 125 ] && ok || bad "F3 pinned: exit $GRC, want 125"
grep -qF 'Retry on another machine (TESTHOST_TARGET)' <<<"$GOUT$GERR" && ok || bad "F3 today's text is gone: $GOUT"
[ "$(lists)" = 0 ] && ! grep -q -- "--machine $B" "$FIX/fly-calls" && ok || bad "F3 a pinned run read the list or reached B: $(cat "$FIX/fly-calls")"
grep -q "RG_ROOM_MARK=''" "$FIX"/jobs/*."$A".run && ok || bad "F3 a pinned run baked a non-empty mark"
# F3b: openssh, TESTHOST_TARGET pins.
reset; mach "$A" 100; mach "$B" 9000
gate TESTHOST_TARGET="2001:db8::01" -- "$SRC" tests/ok.sh
[ "$GRC" = 125 ] && grep -qF 'Retry on another machine (TESTHOST_TARGET)' <<<"$GOUT$GERR" && [ "$(lists)" = 0 ] \
  && ok || bad "F3b openssh pinned by TESTHOST_TARGET: exit $GRC, lists $(lists): $GERR"
# F3c: TESTHOST_TARGET= (empty) is unpinned.
reset; mach "$A" 100; mach "$B" 9000
pool TESTHOST_TARGET= -- "$SRC" tests/ok.sh
[ "$GRC" = 0 ] && [ "$(ranon)" = "$B" ] && ok || bad "F3c an empty TESTHOST_TARGET must not pin: exit $GRC, ran on '$(ranon)'"
# F3d: a pinned command prints a marker-shaped line and exits 125.
reset; mach "$A" 9000; mach "$B" 9000
pool TESTHOST_MACHINE="$A" -- "$SRC" -- sh -c "echo '@@remote-gate-room-1-1@@ $B 1 500'; exit 125"
[ "$GRC" = 125 ] && [ "$(lists)" = 0 ] && ok || bad "F3d a pinned marker-shaped line: exit $GRC, lists $(lists)"

# ── F4 ──────────────────────────────────────────────────────────────────────
reset; mach "$A" 100; mach "$B" 9000 1; mach "$C" 6000 0
pool -- "$SRC" tests/ok.sh
[ "$GRC" = 0 ] && [ "$(ranon)" = "$C" ] && ok || bad "F4 the idle machine wins: exit $GRC, ran on '$(ranon)', want $C"
grep -qF "this run moves to $C (6000 MB free, 0 runs)" <<<"$GERR" && ok || bad "F4 the move line: $GERR"
reset; mach "$A" 100; mach "$B" 6000 0; mach "$C" 9000 0
pool -- "$SRC" tests/ok.sh
[ "$(ranon)" = "$C" ] && ok || bad "F4b equal runs, more free wins: ran on '$(ranon)', want $C"
reset; mach "$A" 100; mach "$B" 7000; mach "$C" 7000; : > "$FIX/list-reverse"
pool -- "$SRC" tests/ok.sh
[ "$(ranon)" = "$B" ] && ok || bad "F4c a tie goes to the lower id whatever the list order: ran on '$(ranon)', want $B"

# ── F5 ──────────────────────────────────────────────────────────────────────
reset; mach "$A" 100; mach "$B" 9000; : > "$FIX/list-fails"
pool -- "$SRC" tests/ok.sh
[ "$GRC" = 125 ] && ok || bad "F5 exit $GRC, want 125"
[ "$(grep -c 'machine list could not be read' <<<"$GERR")" = 1 ] && grep -q 'machine list could not be read' <<<"$(lastrg)" \
  && ok || bad "F5 want one 'machine list could not be read' line, last: $GERR"
grep -q ' probe$' <<<"$(ev)" && bad "F5 probed with no list: $(ev)" || ok
# F5b: B's probe prints nothing.
reset; mach "$A" 100; mach "$B" 9000; : > "$FIX/m/$B/mute"
pool -- "$SRC" tests/ok.sh
[ "$GRC" = 125 ] && grep -qF "$B ? MB" <<<"$(lastrg)" && ! grep -q "^rsync $B" <<<"$(ev)" && ok || bad "F5b exit $GRC: $(lastrg)"
# F5c: no jq. With no jq the registry cannot be read, so every knob comes from the env.
reset; mach "$A" 100; mach "$B" 9000
GOUT=$(cd "$T" && env -i PATH="$FB:$NJ" HOME="$T/home" HARNESS="$T/h" JOBS_URL= FIX="$FIX" FB="$FB" TMPDIR="$T/tmp" \
  TESTHOST_APP=fixture REMOTE_GATE_MIN_FREE_MB=500 REMOTE_GATE_FREE_FACTOR=0 POOL_MODE=1 HARNESS_ENV_DIR="$E" \
  REMOTE_GATE_SWEEP_MIN=30 REMOTE_GATE_LOCK_WAIT_S=30 REMOTE_GATE_CERT_ISSUE_TIMEOUT_S=60 REMOTE_GATE_TMPFS_SIZE=1g \
  REMOTE_GATE_MACHINE_FALLBACK=1 REMOTE_GATE_MACHINE_LIST_TIMEOUT_S=20 REMOTE_GATE_PROXY_PORT_SCAN=20 \
  bash "$GATE" "$SRC" tests/ok.sh 2>"$T/gerr"); GRC=$?; GERR=$(cat "$T/gerr")
[ "$GRC" = 125 ] && grep -q 'machine list could not be read (jq is not on PATH)' <<<"$GERR" && ok || bad "F5c no jq: exit $GRC: $GERR"
# F5d: a 125 with no marker (a failure that is not the room check).
reset; mach "$A" 9000; mach "$B" 9000
pool -- "$SRC" -- sh -c 'echo "remote-gate: compose-lanes-build failed (rc 1): x" >&2; exit 125'
[ "$GRC" = 125 ] && [ "$(lists)" = 0 ] && ok || bad "F5d a 125 with no marker started the fallback: exit $GRC, lists $(lists)"
# F5e: a marker with another run's mark is not stripped and not acted on.
reset; mach "$A" 9000; mach "$B" 9000
pool -- "$SRC" -- sh -c "echo '@@remote-gate-room-1-1@@ $A 1 500'; exit 125"
[ "$GRC" = 125 ] && [ "$(lists)" = 0 ] && grep -qF '@@remote-gate-room-1-1@@' <<<"$GOUT" && ok \
  || bad "F5e another run's mark: exit $GRC, lists $(lists), stdout '$GOUT'"
# F5f: "RUNNER FAILURE" text from the command.
reset; mach "$A" 9000; mach "$B" 9000
pool -- "$SRC" -- sh -c 'echo "remote-gate: RUNNER FAILURE — the test host has 1 MB free"; exit 125'
[ "$GRC" = 125 ] && [ "$(lists)" = 0 ] && ok || bad "F5f RUNNER FAILURE text started the fallback: lists $(lists)"

# ── F6 ──────────────────────────────────────────────────────────────────────
reset; mach "$A" 100; mach "$B" 9000
gate -- "$SRC" tests/ok.sh
[ "$GRC" = 0 ] && [ "$(ranon)" = "$B" ] && ok || bad "F6 openssh: exit $GRC, ran on '$(ranon)', want $B: $GERR"
grep -qx "proxy 10023:22 2001:db8::02 -a fixture" "$FIX/fly-calls" && ok || bad "F6 want B's own proxy on 10023 to its private_ip: $(cat "$FIX/fly-calls")"
grep -q "^job $A probe" <<<"$(ev)" && bad "F6 A was probed though its marker named it: $(ev)" || ok
OWN=$(awk '$1 == 10023 { print $2 }' "$FIX/proxy-pids" 2>/dev/null)
[ -n "$OWN" ] && gone "$OWN" && ok || bad "F6 the run's own proxy (pid '${OWN}') is still up after the run"
# F6b: A's hostname cannot be read: A is probed, short, not chosen.
reset; mach "$A" 100; mach "$B" 9000; : > "$FIX/m/$A/nohost"
gate -- "$SRC" tests/ok.sh
[ "$GRC" = 0 ] && [ "$(ranon)" = "$B" ] && ok || bad "F6b A's marker host empty: exit $GRC, ran on '$(ranon)': $GERR"
grep -qF "remote-gate: test-host machine ? has 100 MB free" <<<"$GERR" && ok || bad "F6b A is named '?': $GERR"

# ── K1 / K2 ─────────────────────────────────────────────────────────────────
reset; mach "$A" 100; mach "$B" 9000
pool REMOTE_GATE_MACHINE_FALLBACK=0 -- "$SRC" tests/ok.sh
[ "$GRC" = 125 ] && [ "$(lists)" = 0 ] && grep -qF 'Retry on another machine (TESTHOST_TARGET)' <<<"$GOUT$GERR" && ok \
  || bad "K1 the knob off: exit $GRC, lists $(lists)"
grep -q "RG_ROOM_MARK=''" "$FIX"/jobs/*."$A".run && ok || bad "K1 the knob off baked a non-empty mark"
cp "$FIX"/jobs/*."$A".run "$KEEP/run-off" 2>/dev/null
for v in 2 x; do
  reset; mach "$A" 100; mach "$B" 9000
  pool REMOTE_GATE_MACHINE_FALLBACK="$v" -- "$SRC" tests/ok.sh
  [ "$GRC" = 125 ] && grep -q 'REMOTE_GATE_MACHINE_FALLBACK' <<<"$GERR" && ! grep -q 'bash -s' "$FIX/fly-calls" 2>/dev/null \
    && ok || bad "K2 the knob '$v': exit $GRC, want 125 before anything is sent: $GERR"
done

# ── J1 / J2: the real jobs, run locally ─────────────────────────────────────
reset; mach "$A" 1
jrun() { # jrun <job> — the job as machine A, with a base to measure
  rm -rf "$T/jr"; mkdir -p "$T/jr/base"
  JOUT=$(env -i PATH="$FB:/usr/bin:/bin" HOME="$T/home" FIX="$FIX" RG_RUN_DIR="$T/jr" FAKE_MACHINE="$A" bash "$1" 2>/dev/null); JRC=$?
  # The saved job is the fly-ssh text: the job's own rc is on the rc marker line.
  local r; r=$(sed -n 's/^@@remote-gate-rc-[^ ]*@@ \([0-9]*\)$/\1/p' <<<"$JOUT" | tail -n 1)
  [ -n "$r" ] && JRC=$r
}
if [ -s "$KEEP/run-armed" ]; then
  MARK=$(sed -n "s/.*RG_ROOM_MARK=\([^ ]*\)$/\1/p" "$KEEP/run-armed" | head -n 1)
  jrun "$KEEP/run-armed"
  [ "$JRC" = 125 ] && grep -qxF "$MARK $A 1 500" <<<"$JOUT" && ok || bad "J1 the armed job, short: rc $JRC, want the line '$MARK $A 1 500' in: $JOUT"
else bad "J1 F1 left no armed run job"; fi
if [ -s "$KEEP/run-off" ]; then
  jrun "$KEEP/run-off"
  [ "$JRC" = 125 ] && ! grep -q '@@remote-gate-room' <<<"$JOUT" && grep -qF 'Retry on another machine (TESTHOST_TARGET)' <<<"$JOUT" \
    && ok || bad "J1 an empty mark printed a marker (rc $JRC): $JOUT"
else bad "J1 K1 left no run job"; fi
if [ -s "$KEEP/probe" ]; then
  mkdir -p "$T/pr/runs/x1" "$T/pr/runs/x2"; echo 4321 > "$FIX/m/$A/free"
  JOUT=$(env -i PATH="$FB:/usr/bin:/bin" FIX="$FIX" RG_RUN_DIR="$T/jr" RG_PROBE_ROOT="$T/pr" FAKE_MACHINE="$A" bash "$KEEP/probe" 2>/dev/null); JRC=$?
  [ "$JRC" = 0 ] && grep -qx "ROOM $A 4321 2" <<<"$JOUT" && ok || bad "J2 the probe job: rc $JRC: $JOUT"
else bad "J2 F1 left no probe job"; fi

reset; stop_proxies
echo "remote-gate-machine-fallback.bh-10104: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
