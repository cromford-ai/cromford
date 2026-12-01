#!/bin/bash
# tests/remote-gate-proxy-pin.bh-10104-test.sh — BH-10104: on the openssh
# transport a pinned bin/remote-gate.sh run reaches its pinned machine, even
# when a proxy to another machine already listens on TESTHOST_PORT.
#
# THE DEFECT. _rg_ensure_proxy returned on any open TESTHOST_PORT. That proxy
# goes where it first went, so TESTHOST_TARGET and TESTHOST_MACHINE were
# ignored with no message, and the run landed on the proxy's machine.
#
# The REAL bin/remote-gate.sh runs under env -i; flyctl, ssh, rsync, nc, df and
# hostname are PATH shims (0 network calls). A fake `flyctl proxy P:22 <target>`
# binds a fake port to a machine; ssh on that port is that machine; each job is
# executed locally as that machine (RG_RUN_DIR seam).
#   P1  a proxy on 10022 to X; TESTHOST_MACHINE=Y: the run ends on Y through
#       its own proxy on 10023 to Y.vm.<app>.internal; one line names the ports.
#   P1b TESTHOST_TARGET=<Y's private_ip>, the list readable: ends on Y.
#   P2  the listening proxy goes to Y, the pin is Y: reused, no flyctl proxy.
#       P2b a hostname with a trailing CR still matches.
#   P3  the identity probe fails: own proxy. P3b TESTHOST_TARGET and the list
#       unreadable: own proxy.
#   P4  "reached test-host machine <id>" is on stderr, and the prep that prints
#       it ran before the first upload.
#   P5  after P1 the fixture's proxy is alive and the run's own proxy is gone.
#   P6  no closed port in TESTHOST_PORT+1 .. +REMOTE_GATE_PROXY_PORT_SCAN:
#       125, one line, nothing uploaded.
#
# Run from anywhere: bash tests/remote-gate-proxy-pin.bh-10104-test.sh   (exit 0 = pass)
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

FIX="$T/fix"; FB="$T/fakebin"
mkdir -p "$FB" "$T/h/flags" "$T/h/logs" "$T/home/.fly" "$T/tmp"
: > "$T/h/flags/lane-off-testhost-tick"
printf 'k\n' > "$T/home/.fly/testhost-key"; printf 'c\n' > "$T/home/.fly/testhost-key-cert.pub"
export FIX FB
# Machine ids unique to this file.
X=0b10104e00aa0e; Y=0b10104e00bb0f

cat > "$FB/flyctl" <<'STUB'
#!/bin/bash
echo "$*" >> "$FIX/fly-calls"
case "$1 ${2:-}" in
  "machine list")
    [ -f "$FIX/list-fails" ] && { echo "Error: machines list: unauthorized" >&2; exit 1; }
    first=1; printf '['
    for id in $(ls "$FIX/m"); do
      [ "$first" = 1 ] || printf ','; first=0
      printf '{"id":"%s","state":"started","private_ip":"%s"}' "$id" "$(cat "$FIX/m/$id/ip")"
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
esac
exit 0
STUB
cat > "$FB/runjob" <<'STUB'
#!/bin/bash
m=$1; mkdir -p "$FIX/jobs"
job=$(mktemp "$FIX/jobs/job.XXXXXX"); cat > "$job"
if grep -q '^rg_prep ' "$job"; then k=prep; else k=run; fi
echo "job $m $k" >> "$FIX/events"
RG_RUN_DIR="$FIX/m/$m/run" FAKE_MACHINE="$m" bash "$job"
STUB
cat > "$FB/nc" <<'STUB'
#!/bin/bash
for a in "$@"; do p=$a; done
[ -e "$FIX/port-$p" ]
STUB
cat > "$FB/ssh" <<'STUB'
#!/bin/bash
echo "$*" >> "$FIX/ssh-calls"
p=""; prev=""; for a in "$@"; do [ "$a" = root@localhost ] && break; [ "$prev" = -p ] && p=$a; prev=$a; done
m=$(cat "$FIX/port-$p" 2>/dev/null) || exit 255
while [ $# -gt 0 ] && [ "$1" != root@localhost ]; do shift; done; shift
case "${1:-}" in
  hostname) [ -f "$FIX/ident-fails" ] && exit 255; printf '%s%b\n' "$m" "${FAKE_HOST_CR:-}"; exit 0 ;;
  bash) exec "$FB/runjob" "$m" ;;
  flock) mkdir -p "$FIX/m/$m/run/base"; exit 0 ;;
esac
exit 255
STUB
cat > "$FB/rsync" <<'STUB'
#!/bin/bash
rsh=""; args=()
while [ $# -gt 0 ]; do case "$1" in -e) rsh=$2; shift 2; continue ;; esac; args+=("$1"); shift; done
n=${#args[@]}; src=${args[n-2]}; dest=${args[n-1]}
p=$(sed -n 's/.* -p \([0-9]*\).*/\1/p' <<<"$rsh"); m=$(cat "$FIX/port-$p" 2>/dev/null) || exit 12
echo "rsync $m" >> "$FIX/events"
path=${dest#*:}; sub=${path#/srv/tmp/runs/*/}
mkdir -p "$FIX/m/$m/run/$sub" && cp -a "$src." "$FIX/m/$m/run/$sub"
STUB
cat > "$FB/df" <<'STUB'
#!/bin/bash
[ -n "${FAKE_MACHINE:-}" ] || exec /bin/df "$@"
echo "Filesystem 1024-blocks Used Available Capacity Mounted on"
echo "tmpfs 99999999 0 99999999 1% /srv/tmp"
STUB
cat > "$FB/hostname" <<'STUB'
#!/bin/bash
echo "${FAKE_MACHINE:-gatebox}"
STUB
printf '#!/bin/bash\necho "        Valid: from 2026-01-01T00:00:00 to 2099-01-01T00:00:00"\n' > "$FB/ssh-keygen"
chmod +x "$FB"/*

SRC="$T/src"; mkdir -p "$SRC"; echo hi > "$SRC/f"
CMD=(sh -c 'echo "ran on $(hostname)"')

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
reset() {
  stop_proxies; scratch_rm "$FIX"; mkdir -p "$FIX/m/$X" "$FIX/m/$Y"
  echo "2001:db8::e" > "$FIX/m/$X/ip"; echo "2001:db8::f" > "$FIX/m/$Y/ip"; echo "$X" > "$FIX/first"
}
# fixture_proxy <port> <machine> — a proxy the gate did not start; FPID.
fixture_proxy() {
  local i
  ( exec "$FB/flyctl" proxy "$1:22" "$2.vm.fixture.internal" -a fixture ) >/dev/null 2>&1 &
  FPID=$!
  for ((i = 0; i < 50; i++)); do [ -e "$FIX/port-$1" ] && break; sleep 0.1; done
  rm -f "$FIX/fly-calls"
}
gate() { # gate <env...> -- <gate args...>; GOUT / GERR / GRC
  local envs=()
  while [ "$1" != -- ]; do envs+=("$1"); shift; done; shift
  GOUT=$(cd "$T" && env -i PATH="$FB:/usr/bin:/bin" HOME="$T/home" HARNESS="$T/h" JOBS_URL= FIX="$FIX" FB="$FB" TMPDIR="$T/tmp" \
    TESTHOST_APP=fixture TESTHOST_PORT=10022 TESTHOST_ORG=fixture-org REMOTE_GATE_PROXY_WAIT_S=3 \
    ${envs[@]+"${envs[@]}"} bash "$GATE" "$@" 2>"$T/gerr"); GRC=$?
  GERR=$(cat "$T/gerr")
}
proxies() { cat "$FIX/fly-calls" 2>/dev/null | grep -c '^proxy '; }

# ── P1 + P5 ─────────────────────────────────────────────────────────────────
reset; fixture_proxy 10022 "$X"
gate TESTHOST_MACHINE="$Y" -- "$SRC" -- "${CMD[@]}"
[ "$GRC" = 0 ] && [ "$GOUT" = "ran on $Y" ] && ok || bad "P1 pinned Y behind a proxy to X: exit $GRC, stdout '$GOUT' (want 'ran on $Y'): $GERR"
grep -qx "proxy 10023:22 $Y.vm.fixture.internal -a fixture" "$FIX/fly-calls" 2>/dev/null && ok \
  || bad "P1 want the run's own proxy on 10023 to $Y.vm.fixture.internal: $(cat "$FIX/fly-calls" 2>/dev/null)"
grep -qxF "remote-gate: the proxy on port 10022 goes to $X, not the pinned $Y; this run uses its own proxy on port 10023" <<<"$GERR" \
  && ok || bad "P1 the one line naming the ports: $GERR"
kill -0 "$FPID" 2>/dev/null && ok || bad "P5 the fixture's proxy on 10022 (not the gate's) was stopped"
OWN=$(awk '$1 == 10023 { print $2 }' "$FIX/proxy-pids" 2>/dev/null)
[ -n "$OWN" ] && gone "$OWN" && [ ! -e "$FIX/port-10023" ] && ok || bad "P5 the run's own proxy (pid '$OWN') is still up"
# P4 on the same run.
grep -qx "remote-gate: reached test-host machine $Y" <<<"$GERR" && ok || bad "P4 no 'reached test-host machine $Y': $GERR"
[ "$(grep -m1 -n "^job $Y prep" "$FIX/events" | cut -d: -f1)" -lt "$(grep -m1 -n '^rsync ' "$FIX/events" | cut -d: -f1)" ] 2>/dev/null \
  && ok || bad "P4 the prep (which prints 'reached') did not run before the first upload: $(cat "$FIX/events" 2>/dev/null)"

# ── P1b ─────────────────────────────────────────────────────────────────────
reset; fixture_proxy 10022 "$X"
gate TESTHOST_TARGET="2001:db8::f" -- "$SRC" -- "${CMD[@]}"
[ "$GRC" = 0 ] && [ "$GOUT" = "ran on $Y" ] && ok || bad "P1b TESTHOST_TARGET to Y: exit $GRC, stdout '$GOUT': $GERR"
grep -qx "proxy 10023:22 2001:db8::f -a fixture" "$FIX/fly-calls" 2>/dev/null && ok || bad "P1b the own proxy target: $(cat "$FIX/fly-calls")"
stop_proxies

# ── P2 / P2b ────────────────────────────────────────────────────────────────
for cr in '' '\r'; do
  reset; fixture_proxy 10022 "$Y"
  gate TESTHOST_MACHINE="$Y" FAKE_HOST_CR="$cr" -- "$SRC" -- "${CMD[@]}"
  [ "$GRC" = 0 ] && [ "$GOUT" = "ran on $Y" ] && [ "$(proxies)" = 0 ] && ok \
    || bad "P2 (cr '$cr') the proxy already goes to Y: exit $GRC, stdout '$GOUT', proxy calls $(proxies): $GERR"
  stop_proxies
done

# ── P3 / P3b ────────────────────────────────────────────────────────────────
reset; fixture_proxy 10022 "$Y"; : > "$FIX/ident-fails"
gate TESTHOST_MACHINE="$Y" -- "$SRC" -- "${CMD[@]}"
grep -qx "proxy 10023:22 $Y.vm.fixture.internal -a fixture" "$FIX/fly-calls" 2>/dev/null && grep -qF 'goes to an unread machine, not the pinned' <<<"$GERR" \
  && ok || bad "P3 the identity probe failed, so the run must use its own proxy: $(cat "$FIX/fly-calls" 2>/dev/null) / $GERR"
stop_proxies
reset; fixture_proxy 10022 "$X"; : > "$FIX/list-fails"
gate TESTHOST_TARGET="2001:db8::f" -- "$SRC" -- "${CMD[@]}"
[ "$GRC" = 0 ] && [ "$GOUT" = "ran on $Y" ] && grep -qx "proxy 10023:22 2001:db8::f -a fixture" "$FIX/fly-calls" && ok \
  || bad "P3b TESTHOST_TARGET with no list: exit $GRC, stdout '$GOUT': $GERR"
stop_proxies

# ── P6 ──────────────────────────────────────────────────────────────────────
reset; fixture_proxy 10022 "$X"; : > "$FIX/port-10023"; : > "$FIX/port-10024"; : > "$FIX/port-10025"
gate TESTHOST_MACHINE="$Y" REMOTE_GATE_PROXY_PORT_SCAN=3 -- "$SRC" -- "${CMD[@]}"
[ "$GRC" = 125 ] && ok || bad "P6 no free port: exit $GRC, want 125"
[ "$(grep -c 'no closed port' <<<"$GERR")" = 1 ] && grep -qF '10023-10025' <<<"$GERR" && ok || bad "P6 want one line naming the ports: $GERR"
grep -q '^rsync' "$FIX/events" 2>/dev/null && bad "P6 uploaded anyway" || ok

reset; stop_proxies
echo "remote-gate-proxy-pin.bh-10104: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
