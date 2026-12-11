#!/bin/bash
# tests/egress-proxy-hardening.bh-10531-test.sh — the egress proxy caps and
# framing checks (BH-10531 item 5, child BH-10531.4).
#
#   B1..B4  body cap: cap+1 gets 413, a body at the cap is forwarded, the same
#           for a chunked body (the decoded bytes count)
#   C1..C2  connection cap: with EGRESS_PROXY_MAX_CONNECTIONS=2 a 3rd held
#           connection gets 503, a 4th is admitted after one closes
#   R1      read deadline: a stalled head with EGRESS_PROXY_READ_TIMEOUT_S=1
#           gets 408
#   F1..F4  framing: HTTP/2.0, CONNECT with Content-Length, CL+TE, two
#           Content-Length headers each get 400
#   H1..H2  Host binding: a Host that is not the target gets 400; no Host is
#           forwarded with the target's Host
#   K1..K2  knobs: `abc` and `0` fall back with one `WARN knob-invalid <name>`
#           line each, and the fallback cap holds (1 MiB)
#   S1..S2  `inner` with no setpriv on PATH: one WARN
#           capability-drop-unavailable line, rc 0 (needs `unshare -rn`;
#           else a named SKIP)
#   L1      bin/lib/egress.sh: the settings row lib.egress-proxy.* reaches the
#           proxy process env through lib_env_apply, and not the caller's shell
#
# Only a stub upstream on 127.0.0.1. No vendor, no outside network. Every read
# has a bounded socket timeout; no assertion is on wall-clock time.
#
# Run from anywhere: tests/egress-proxy-hardening.bh-10531-test.sh (exit 0 = pass)
set -uo pipefail
. "$(dirname "$0")/lib/scratch.sh" || exit 1
export PYTHONDONTWRITEBYTECODE=1
DIR=$(cd "$(dirname "$0")/.." && pwd)
LIB="$DIR/bin/lib/egress.sh"
PROXY="$DIR/bin/egress-proxy.py"
PASS=0; FAIL=0; SKIP=0
ok()   { PASS=$((PASS+1)); }
bad()  { FAIL=$((FAIL+1)); echo "FAIL: $1"; }
skip() { SKIP=$((SKIP+1)); echo "SKIP: $1"; }
command -v python3 >/dev/null || { echo "python3 missing — skipping"; exit 0; }
command -v jq >/dev/null || { echo "jq missing — skipping"; exit 0; }
NOW=$(date +%s)

BG=""
trap 'for p in $BG; do kill "$p" 2>/dev/null; done; __scratch_exit_trap' EXIT
waitfor() { local i; for i in $(seq 1 50); do [ -e "$1" ] && return 0; sleep 0.1; done; return 1; }

# --- the stub upstream: answers `got=<body bytes> host=<Host>` -----------------
cat > "$T/upstream.py" <<'EOF'
import http.server, sys, os
class H(http.server.BaseHTTPRequestHandler):
    def _any(self):
        n = int(self.headers.get('Content-Length') or 0)
        body = self.rfile.read(n) if n else b''
        out = f"got={len(body)} host={self.headers.get('Host')} te={self.headers.get('Transfer-Encoding')}".encode()
        self.send_response(200)
        self.send_header('Content-Length', str(len(out)))
        self.end_headers()
        self.wfile.write(out)
    do_GET = do_POST = _any
    def log_message(self, *a):
        pass
s = http.server.ThreadingHTTPServer(('127.0.0.1', 0), H)
tmp = sys.argv[1] + '.tmp'
with open(tmp, 'w') as f:
    f.write(f"{s.server_address[1]}\n")
os.rename(tmp, sys.argv[1])
s.serve_forever()
EOF
python3 -I "$T/upstream.py" "$T/up.port" 2>"$T/up.err" &
BG="$BG $!"
waitfor "$T/up.port" || bad "U0 the stub upstream never started: $(head -3 "$T/up.err")"
UP=$(cat "$T/up.port" 2>/dev/null)

# --- the raw client: send a request file, print the status code ---------------
# raw.py <port> <request-file> [hold-secs]: prints the 3-digit status of the
# first response line, `closed` on EOF with no answer, `timeout` after 10 s.
cat > "$T/raw.py" <<'EOF'
import socket, sys, re
s = socket.create_connection(("127.0.0.1", int(sys.argv[1])), timeout=10)
with open(sys.argv[2], 'rb') as f:
    s.sendall(f.read())
buf = b""
try:
    while b"\r\n" not in buf:
        d = s.recv(65536)
        if not d:
            break
        buf += d
    if b"\r\n\r\n" in buf or b"\r\n" in buf:
        # read the rest so the body is in the output too (bounded)
        try:
            s.settimeout(3)
            while True:
                d = s.recv(65536)
                if not d:
                    break
                buf += d
                if len(buf) > 1 << 20:
                    break
        except socket.timeout:
            pass
except socket.timeout:
    print("timeout"); sys.exit(0)
m = re.match(rb"HTTP/1\.[01] ([0-9]{3})", buf)
if not m:
    print("closed"); sys.exit(0)
body = buf.split(b"\r\n\r\n", 1)[1] if b"\r\n\r\n" in buf else b""
print(m.group(1).decode(), body.decode('latin-1').strip())
EOF
# hold.py <port> <stop-file>: connect, send nothing, close when stop-file exists
cat > "$T/hold.py" <<'EOF'
import socket, sys, os, time
s = socket.create_connection(("127.0.0.1", int(sys.argv[1])), timeout=10)
for _ in range(600):
    if os.path.exists(sys.argv[2]):
        break
    time.sleep(0.05)
s.close()
EOF
# req <name> <printf-format> [args...] — write a request file
# shellcheck disable=SC2059
req() { local n="$1" fmt="$2"; shift 2; printf "$fmt" "$@" > "$T/req.$n"; }
raw() { python3 -I "$T/raw.py" "$1" "$T/req.$2" 2>/dev/null; }

# start <name> [VAR=VAL ...] — serve + fwd with that env; sets P_<name> port
start() {
  local n="$1"; shift
  mkdir -p "$T/$n"
  env "$@" python3 "$PROXY" serve --sock "$T/$n/s" --stage execute --log "$T/$n/egress.log" --id "$n" \
    --hosts "127.0.0.1:$UP" 2>"$T/$n/serve.err" &
  BG="$BG $!"
  waitfor "$T/$n/s" || bad "$n: serve socket never appeared: $(head -3 "$T/$n/serve.err")"
  python3 "$PROXY" fwd --listen 127.0.0.1:0 --sock "$T/$n/s" --port-file "$T/$n/port" 2>"$T/$n/fwd.err" &
  BG="$BG $!"
  waitfor "$T/$n/port" || bad "$n: fwd never wrote its port"
  printf -v "P_$n" '%s' "$(cat "$T/$n/port" 2>/dev/null)"
}
A="http://127.0.0.1:$UP"

# =============================================================================
# B — the body cap (EGRESS_PROXY_BODY_MAX=1000)
# =============================================================================
start b EGRESS_PROXY_BODY_MAX=1000
B1000=$(head -c 1000 /dev/zero | tr '\0' a); B1001="${B1000}b"
req b1 'POST %s/ HTTP/1.1\r\nHost: 127.0.0.1:%s\r\nContent-Length: 1001\r\n\r\n%s' "$A" "$UP" "$B1001"
R=$(raw "$P_b" b1); [ "${R%% *}" = 413 ] && ok || bad "B1 cap+1 bytes: '$R', want 413"
req b2 'POST %s/ HTTP/1.1\r\nHost: 127.0.0.1:%s\r\nContent-Length: 1000\r\n\r\n%s' "$A" "$UP" "$B1000"
R=$(raw "$P_b" b2); [ "$R" = "200 got=1000 host=127.0.0.1:$UP te=None" ] && ok || bad "B2 a body at the cap: '$R', want 200 got=1000"
# chunked: 600 + 401 decoded bytes = 1001 -> 413; 600 + 400 = 1000 -> forwarded
C600="${B1000:0:600}"; C401="${B1000:0:401}"; C400="${B1000:0:400}"
req b3 'POST %s/ HTTP/1.1\r\nHost: 127.0.0.1:%s\r\nTransfer-Encoding: chunked\r\n\r\n258\r\n%s\r\n191\r\n%s\r\n0\r\n\r\n' "$A" "$UP" "$C600" "$C401"
R=$(raw "$P_b" b3); [ "${R%% *}" = 413 ] && ok || bad "B3 chunked cap+1 decoded bytes: '$R', want 413"
req b4 'POST %s/ HTTP/1.1\r\nHost: 127.0.0.1:%s\r\nTransfer-Encoding: chunked\r\n\r\n258;ext=1\r\n%s\r\n190\r\n%s\r\n0\r\n\r\n' "$A" "$UP" "$C600" "$C400"
R=$(raw "$P_b" b4); [ "$R" = "200 got=1000 host=127.0.0.1:$UP te=None" ] && ok || bad "B4 chunked body at the cap: '$R', want 200 got=1000 te=None"
req b5 'POST %s/ HTTP/1.1\r\nHost: 127.0.0.1:%s\r\nTransfer-Encoding: chunked\r\n\r\nzz\r\nxx\r\n0\r\n\r\n' "$A" "$UP"
R=$(raw "$P_b" b5); [ "${R%% *}" = 400 ] && ok || bad "B5 bad chunk size: '$R', want 400"

# =============================================================================
# C — the connection cap (EGRESS_PROXY_MAX_CONNECTIONS=2)
# =============================================================================
start c EGRESS_PROXY_MAX_CONNECTIONS=2 EGRESS_PROXY_READ_TIMEOUT_S=60
req get 'GET %s/ HTTP/1.1\r\nHost: 127.0.0.1:%s\r\n\r\n' "$A" "$UP"
R=$(raw "$P_c" get); [ "${R%% *}" = 200 ] && ok || bad "C0 one connection under the cap: '$R', want 200"
python3 -I "$T/hold.py" "$P_c" "$T/c/stop1" & BG="$BG $!"
python3 -I "$T/hold.py" "$P_c" "$T/c/stop2" & BG="$BG $!"
# Bounded: retry until the two held connections are counted by the proxy.
R=""; for _i in $(seq 1 50); do R=$(raw "$P_c" get); [ "${R%% *}" = 503 ] && break; sleep 0.1; done
[ "${R%% *}" = 503 ] && ok || bad "C1 3rd connection while 2 are held: '$R', want 503"
: > "$T/c/stop1"
R=""; for _i in $(seq 1 50); do R=$(raw "$P_c" get); [ "${R%% *}" = 200 ] && break; sleep 0.1; done
[ "${R%% *}" = 200 ] && ok || bad "C2 4th connection after one held closed: '$R', want 200"
: > "$T/c/stop2"

# =============================================================================
# R — the read deadline (EGRESS_PROXY_READ_TIMEOUT_S=1)
# =============================================================================
start r EGRESS_PROXY_READ_TIMEOUT_S=1
req r1 'GET %s/ HTTP/1.1\r\nHost: 127.0.0.1:%s\r\n' "$A" "$UP"
R=$(raw "$P_r" r1); [ "${R%% *}" = 408 ] && ok || bad "R1 stalled head: '$R', want 408"
req r2 'POST %s/ HTTP/1.1\r\nHost: 127.0.0.1:%s\r\nContent-Length: 10\r\n\r\nabc' "$A" "$UP"
R=$(raw "$P_r" r2); [ "${R%% *}" = 408 ] && ok || bad "R2 stalled body: '$R', want 408"

# =============================================================================
# F — framing (on the B instance)
# =============================================================================
req f1 'GET %s/ HTTP/2.0\r\nHost: 127.0.0.1:%s\r\n\r\n' "$A" "$UP"
R=$(raw "$P_b" f1); [ "${R%% *}" = 400 ] && ok || bad "F1 HTTP/2.0: '$R', want 400"
req f2 'CONNECT 127.0.0.1:%s HTTP/1.1\r\nContent-Length: 5\r\n\r\nhello' "$UP"
R=$(raw "$P_b" f2); [ "${R%% *}" = 400 ] && ok || bad "F2 CONNECT with Content-Length: '$R', want 400"
req f3 'POST %s/ HTTP/1.1\r\nHost: 127.0.0.1:%s\r\nContent-Length: 5\r\nTransfer-Encoding: chunked\r\n\r\n5\r\nhello\r\n0\r\n\r\n' "$A" "$UP"
R=$(raw "$P_b" f3); [ "${R%% *}" = 400 ] && ok || bad "F3 Content-Length with Transfer-Encoding: '$R', want 400"
req f4 'POST %s/ HTTP/1.1\r\nHost: 127.0.0.1:%s\r\nContent-Length: 5\r\nContent-Length: 6\r\n\r\nhello!' "$A" "$UP"
R=$(raw "$P_b" f4); [ "${R%% *}" = 400 ] && ok || bad "F4 two Content-Length headers: '$R', want 400"

# =============================================================================
# H — Host binding
# =============================================================================
req h1 'GET %s/ HTTP/1.1\r\nHost: evil.test\r\n\r\n' "$A"
R=$(raw "$P_b" h1); [ "${R%% *}" = 400 ] && ok || bad "H1 Host not the target: '$R', want 400"
req h2 'GET %s/ HTTP/1.1\r\nUser-Agent: t\r\n\r\n' "$A"
R=$(raw "$P_b" h2); [ "$R" = "200 got=0 host=127.0.0.1:$UP te=None" ] && ok || bad "H2 no Host: '$R', want the target's Host"
R=$(raw "$P_b" get); [ "$R" = "200 got=0 host=127.0.0.1:$UP te=None" ] && ok || bad "H3 plain GET: '$R'"

# =============================================================================
# K — knob fallback: `abc` and `0` are not positive ints
# =============================================================================
start k EGRESS_PROXY_BODY_MAX=abc EGRESS_PROXY_MAX_CONNECTIONS=0
for kn in EGRESS_PROXY_BODY_MAX EGRESS_PROXY_MAX_CONNECTIONS; do
  n=$(grep -c "stage=execute WARN knob-invalid $kn " "$T/k/egress.log" 2>/dev/null)
  [ "$n" = 1 ] && ok || bad "K1 WARN knob-invalid $kn lines: '$n', want 1 ($(head -5 "$T/k/egress.log" 2>/dev/null))"
done
for kn in EGRESS_PROXY_READ_TIMEOUT_S EGRESS_PROXY_STREAM_IDLE_S; do
  grep -q "knob-invalid $kn" "$T/k/egress.log" 2>/dev/null && bad "K1 WARN for unset $kn" || ok
done
req k1 'POST %s/ HTTP/1.1\r\nHost: 127.0.0.1:%s\r\nContent-Length: 1048577\r\n\r\n' "$A" "$UP"
R=$(raw "$P_k" k1); [ "${R%% *}" = 413 ] && ok || bad "K2 fallback cap+1 (1048577): '$R', want 413"
head -c 1048576 /dev/zero > "$T/mib"
{ printf 'POST %s/ HTTP/1.1\r\nHost: 127.0.0.1:%s\r\nContent-Length: 1048576\r\n\r\n' "$A" "$UP"; cat "$T/mib"; } > "$T/req.k2"
R=$(raw "$P_k" k2); [ "$R" = "200 got=1048576 host=127.0.0.1:$UP te=None" ] && ok || bad "K2 fallback cap (1048576): '$R', want 200"

# =============================================================================
# S — inner with no setpriv: one WARN, rc 0
# =============================================================================
if command -v unshare >/dev/null 2>&1 && unshare -rn true 2>/dev/null; then
  mkdir -p "$T/s/nobin"
  PY=$(command -v python3)
  unshare -rn -- env PATH="$T/s/nobin" "$PY" -B "$PROXY" inner --sock "$T/s/sock" --stage execute \
    --log "$T/s/egress.log" --id s1 -- /bin/sh -c 'exit 0' >/dev/null 2>"$T/s/err" </dev/null
  SRC=$?
  [ "$SRC" = 0 ] && ok || bad "S1 inner with no setpriv rc=$SRC, want 0 ($(head -3 "$T/s/err"))"
  n=$(grep -c 'stage=execute WARN capability-drop-unavailable id=s1$' "$T/s/egress.log" 2>/dev/null)
  [ "$n" = 1 ] && ok || bad "S1 WARN capability-drop-unavailable lines: '$n', want 1 ($(cat "$T/s/egress.log" 2>/dev/null))"
  grep -q 'INNER direct_log=[a-z]* caps=kept id=s1$' "$T/s/egress.log" && ok || bad "S1 INNER line: $(grep INNER "$T/s/egress.log")"
  if command -v setpriv >/dev/null 2>&1; then
    unshare -rn -- "$PY" -B "$PROXY" inner --sock "$T/s/sock" --stage execute \
      --log "$T/s/egress.log" --id s2 -- /bin/sh -c 'exit 0' >/dev/null 2>"$T/s/err2" </dev/null
    SRC=$?
    [ "$SRC" = 0 ] && ok || bad "S2 inner with setpriv rc=$SRC ($(head -3 "$T/s/err2"))"
    grep -q 'WARN capability-drop-unavailable id=s2' "$T/s/egress.log" && bad "S2 WARN with setpriv present" || ok
  else skip "S2 setpriv not on this host"; fi
else skip "S1-S2 need unshare -rn (user namespaces) on this host"; fi

# =============================================================================
# L — the lib: settings row -> lib_env_apply -> the proxy process env only
# =============================================================================
REG="$T/lanes.json"
"$DIR/bin/lanes-build.sh" --root "$DIR" --to "$REG" >/dev/null 2>"$T/lanes-build.err" || bad "L0 lanes-build could not compose: $(head -3 "$T/lanes-build.err")"
jq -e '.libs[]|select(.id=="egress-proxy")|.knobs|map(.env)|sort == ["EGRESS_PROXY_BODY_MAX","EGRESS_PROXY_MAX_CONNECTIONS","EGRESS_PROXY_READ_TIMEOUT_S","EGRESS_PROXY_STREAM_IDLE_S"]' "$REG" >/dev/null 2>&1 \
  && ok || bad "L0 the registry has no egress-proxy lib with the 4 knobs"
mkdir -p "$T/l/state" "$T/l/builds/b1" "$T/l/stub"
jq -nc --argjson fa "$NOW" --arg up "127.0.0.1:$UP" \
  '{fetched_at:$fa,values:{"egress.stage.execute.hosts":$up,"lib.egress-proxy.egress_proxy_body_max":"4096"},seeded:{}}' \
  > "$T/l/state/settings-cache.json"
printf '#!/bin/bash\nexit 0\n' > "$T/l/stub/unshare"; chmod +x "$T/l/stub/unshare"
L1=$(cd "$T/l" && HARNESS="$T/l" LANE_REGISTRY="$REG" PATH="$T/l/stub:$PATH" bash -c '
  unset EGRESS_PROXY_BODY_MAX EGRESS_PROXY_MAX_CONNECTIONS EGRESS_PROXY_READ_TIMEOUT_S EGRESS_PROXY_STREAM_IDLE_S
  . "$1"
  eg_begin execute "$2/builds/b1/out.txt" claude
  env_proxy=$(tr "\0" "\n" < "/proc/$_EG_PID/environ" 2>/dev/null | grep "^EGRESS_PROXY_BODY_MAX=")
  w=n; [ "${#EG_WRAP[@]}" -gt 0 ] && w=y
  echo "proxy=${env_proxy:-none} shell=${EGRESS_PROXY_BODY_MAX:-none} wrap=$w"
  eg_end' _ "$LIB" "$T/l" 2>"$T/l/err")
[ "$L1" = "proxy=EGRESS_PROXY_BODY_MAX=4096 shell=none wrap=y" ] && ok || bad "L1 knob to the proxy only: '$L1' ($(head -3 "$T/l/err"))"

echo "egress-proxy-hardening.bh-10531-test: $PASS passed, $FAIL failed, $SKIP skipped"
[ "$FAIL" -eq 0 ]
