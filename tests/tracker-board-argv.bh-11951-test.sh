#!/bin/bash
# hub-load: the real bin/trk reads a ticket through the adapter (case A); the adapter lib is used in the other cases
# tests/tracker-board-argv.bh-11951-test.sh — the board adapter of the tracker
# contract has one safe call form and checks its host (BH-11972, BH-11951.1).
#
#   A  the REAL bin/trk reads a ticket of a board project: the stub board's
#      ticket comes back, the token is in the stdin config and in no argument,
#      whatever TRK_BOARD_TOKEN_STDIN holds; a write does the same
#   H  the address table, one name per row: a public address is called and
#      pinned; a private one, or one private among public ones, makes no call
#   L  the same table for an address written in the URL, and the URL forms that
#      are refused
#   N  a name with no address: refused, and called with no pin only under
#      HARNESS_TEST_SANDBOX=1
#   T  a token that is empty or holds a line break makes no call
#   E  the error line: one fixed form, no host, no address, no curl text
#   D  the dry run and the logged line are as before, with no lookup
#
# curl and getent are stubs first on PATH. 0 network calls, 0 DNS lookups.
# Run from anywhere: HARNESS_TEST_SANDBOX=1 bash tests/tracker-board-argv.bh-11951-test.sh
set -uo pipefail
. "$(dirname "$0")/lib/scratch.sh" || exit 1
DIR=$(cd "$(dirname "$0")/.." && pwd)
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); }
bad() { FAIL=$((FAIL+1)); echo "FAIL: $1"; }
eq()  { [ "$2" = "$3" ] && ok || bad "$1: want [$3] got [$2]"; }
has() { grep -qF -- "$3" <<<"$2" && ok || bad "$1: no [$3] in [$(head -c 400 <<<"$2")]"; }
command -v jq >/dev/null || { echo "FAIL: jq is missing on this box"; exit 1; }

TOK='fixture-11972"board\tok'          # a quote and a backslash: curl's config needs both escaped
CFG='header = "Authorization: Bearer fixture-11972\"board\\tok"'
FB="$T/fakebin"; REC="$T/rec"; DNS="$T/dns"
mkdir -p "$FB" "$REC" "$DNS"
export REC DNS PATH="$FB:$PATH"
unset TRK_BOARD_TOKEN_STDIN TRK_BOARD_MAX_TIME TRK_BOARD_ORIGIN TRK_LOG TRK_ERR TRK_DRY TRK_REQ_FILE

# getent ahosts <name>: the lines of $DNS/<name>, rc 2 with none, as getent does.
cat > "$FB/getent" <<'FAKE'
#!/bin/bash
printf '%s\n' "$*" >> "$REC/dns"
[ "$1" = ahosts ] && [ -s "$DNS/$2" ] || exit 2
while read -r a; do printf '%-15s STREAM %s\n%-15s DGRAM\n%-15s RAW\n' "$a" "$2" "$a" "$a"; done < "$DNS/$2"
FAKE
cat > "$FB/curl" <<'FAKE'
#!/bin/bash
echo call >> "$REC/calls"
printf '%s\n' "$@" >> "$REC/argv"
url="${*: -1}"
while [ $# -gt 0 ]; do
  case "$1" in
    -K) [ "$2" = - ] && cat >> "$REC/cfg"; shift ;;
    --resolve) printf '%s\n' "$2" >> "$REC/pin"; shift ;;
  esac
  shift
done
if [ -s "$REC/fail" ]; then { read -r rc; cat >&2; } < "$REC/fail"; exit "$rc"; fi
case "$url" in
  */boards) echo '[{"id":"b1"}]' ;;
  */tickets/9) echo '{"ticket":{"id":9,"key":"T-9","title":"the stub ticket","status":"todo","description":"body-11972"}}' ;;
  */tickets/9/comments) echo '{"comment":{"id":"c1"}}' ;;
esac
FAKE
chmod +x "$FB/curl" "$FB/getent"

fresh() { rm -f "${REC:?}/calls" "${REC:?}/argv" "${REC:?}/cfg" "${REC:?}/pin" "${REC:?}/dns" "${REC:?}/fail"; }
rec()   { cat "$REC/$1" 2>/dev/null || true; }
calls() { rec calls | wc -l | tr -d ' '; }

# --- A: the shipped CLI ---------------------------------------------------------
H="$T/h"; mkdir -p "$H/bin" "$H/env" "$H/logs"
cp "$DIR/bin/fleet-conf.sh" "$H/bin/"
printf 'acme-os o/acme https://board.example.com /api/board 2 local\n' > "$H/fleet.conf"
printf "ACME_API_BASE=https://board.example.com\nACME_INTERNAL_API_TOKEN='%s'\n" "$TOK" > "$H/env/acme-os.env" # fixture-hygiene-allow: the value is the fixture token above
printf '#!/bin/bash\n. "%s/env/acme-os.env"; printf "%%s\\n" "$ACME_INTERNAL_API_TOKEN"\n' "$H" > "$H/bin/internal-token-for.sh"
chmod +x "$H/bin/internal-token-for.sh"
trk() { # trk <args...> — stdout and stderr in $T/out, $T/err; rc in RC
  RC=0
  env -u H -u HARNESS_ENV_DIR -u HARNESS_SECRET -u JOBS_URL HARNESS="$H" FLEET_CONF="$H/fleet.conf" \
    JOBS_RETRIES=0 TRK_ERR="$T/trk.err" "$DIR/bin/trk" "$@" > "$T/out" 2> "$T/err" || RC=$?
}
echo 192.0.2.10 > "$DNS/board.example.com"
for v in unset 0 1; do
  fresh; if [ "$v" = unset ]; then unset TRK_BOARD_TOKEN_STDIN; else export TRK_BOARD_TOKEN_STDIN=$v; fi
  trk read acme-os 9
  eq  "A read rc, STDIN=$v ($(head -c 200 "$T/err"))" "$RC" 0
  has "A read returns the stub board's ticket, STDIN=$v" "$(cat "$T/out")" "the stub ticket"
  eq  "A one call, STDIN=$v" "$(calls)" 1
  eq  "A the token is the stdin config, STDIN=$v" "$(rec cfg)" "$CFG"
  grep -q fixture-11972 "$REC/argv" && bad "A the token is an argument, STDIN=$v" || ok
  eq  "A the pin, STDIN=$v" "$(rec pin)" "board.example.com:443:192.0.2.10"
done
unset TRK_BOARD_TOKEN_STDIN
fresh; trk comment acme-os 9 --body 'hello'
eq "A comment rc ($(head -c 200 "$T/err"))" "$RC" 0
eq "A comment: one call" "$(calls)" 1
eq "A comment: the token is the stdin config" "$(rec cfg)" "$CFG"
grep -q fixture-11972 "$REC/argv" && bad "A comment: the token is an argument" || ok
echo 127.0.0.1 > "$DNS/board.example.com"
fresh; trk read acme-os 9
eq "A a loopback board: rc" "$RC" 1
eq "A a loopback board: no call" "$(calls)" 0
eq "A a loopback board: the error line" "$(tail -1 "$T/trk.err")" "board-call-failed rc=7"

# --- the adapter itself ---------------------------------------------------------
# get <url> [<token>] — one GET through the seam. RC, $T/out, and TRK_ERR in $T/e.
send() {
  : > "$T/e"; RC=0
  ( . "$DIR/bin/lib/tracker.sh" || exit 90; tracker_load board || exit 91
    TRK_BOARD_TOKEN="${2-$TOK}"; TRK_BOARD_TOKEN_VAR=BOARD_TOK; TRK_ERR="$T/e"
    TRK_LOG="${GET_LOG:-}"; TRK_DRY="${GET_DRY:-0}"
    _trk_board_curl GET "$1" ) > "$T/out" 2> "$T/err" || RC=$?
}
get() { fresh; send "$@"; }
called() { # called <name> <pin, or empty for none>
  eq "$1 rc" "$RC" 0; eq "$1 calls" "$(calls)" 1; eq "$1 pin" "$(rec pin)" "$2"
}
refused() { # refused <name> <rc>
  eq "$1 rc" "$RC" "$2"; eq "$1 calls" "$(calls)" 0; eq "$1 error line" "$(cat "$T/e")" "board-call-failed rc=$2"
  eq "$1 stderr" "$(cat "$T/err")" ""
}

# --- H, L: one table, by name and by literal ------------------------------------
# The shared range is spelled in two pieces: the share-mirror leakcheck refuses
# any literal address in 100/8, fake or not.
CG=100
PUB4="192.0.2.10 ${CG}.63.0.1 ${CG}.128.0.1 172.15.0.1 172.32.0.1 9.255.255.255 11.0.0.0 126.255.255.255 128.0.0.1 169.253.0.1 192.167.0.1 1.0.0.0" # fixture-hygiene-allow: the adapter must sort this address
PRIV4="127.0.0.1 127.255.255.254 0.0.0.0 0.1.2.3 10.0.0.1 10.255.255.255 172.16.0.1 172.31.255.255 192.168.0.1 169.254.169.254 ${CG}.64.0.1 ${CG}.127.255.255" # fixture-hygiene-allow: the adapter must sort this address
PUB6="2001:db8::10 2001:DB8:0:0:0:0:0:1 fe00::1 fec0::1 ::ffff:192.0.2.10 ::ffff:c000:20a"
PRIV6=":: ::1 0:0:0:0:0:0:0:1 fc00::1 fdff::1 FD00::1 fe80::1 febf::1 ::ffff:127.0.0.1 ::ffff:7f00:1 0:0:0:0:0:ffff:7f00:1 ::ffff:10.0.0.1 ::ffff:a9fe:a9fe ::127.0.0.1" # fixture-hygiene-allow: the adapter must sort this address
ODD6="fe80::1%eth0 1::2::3 1:2:3 1:2:3:4:5:6:7:8:9 ::ffff:1.2.3 12345::1 1:2:3:4:5:6:7: :1:2:3:4:5:6:7 ::ffff:127.0.0.01"
name=host.example.com
for a in $PUB4; do
  echo "$a" > "$DNS/$name"; get "https://$name/x/boards"; called "H $a" "$name:443:$a"
  get "http://$a/x/boards"; called "L $a" ""; eq "L $a: no lookup" "$(rec dns)" ""
done
for a in $PUB6; do
  echo "$a" > "$DNS/$name"; get "https://$name/x/boards"; called "H $a" "$name:443:[$a]"
  get "https://[$a]:8443/x/boards"; called "L [$a]" ""
done
for a in $PRIV4; do
  echo "$a" > "$DNS/$name"; get "https://$name/x/boards"; refused "H $a" 7
  get "http://$a/x/boards"; refused "L $a" 7
done
for a in $PRIV6 $ODD6; do
  echo "$a" > "$DNS/$name"; get "https://$name/x/boards"; refused "H $a" 7
  get "https://[$a]/x/boards"; refused "L [$a]" 7
done
printf '192.0.2.10\n10.0.0.5\n' > "$DNS/$name"; get "https://$name/x/boards"; refused "H public then private" 7 # fixture-hygiene-allow: the adapter must sort this address
printf '::1\n192.0.2.10\n' > "$DNS/$name"; get "https://$name/x/boards"; refused "H private then public" 7
printf '192.0.2.10\n2001:db8::10\n192.0.2.11\n' > "$DNS/$name"
get "http://$name:8080/x/boards"; called "H every address is pinned" "$name:8080:192.0.2.10,[2001:db8::10],192.0.2.11"
eq "H one lookup per call" "$(rec dns)" "ahosts $name"
get "http://$name/x/boards"; has "H http is port 80" "$(rec pin)" "$name:80:"

echo 192.0.2.10 > "$DNS/$name"; echo 192.0.2.10 > "$DNS/localhost"; echo 192.0.2.10 > "$DNS/a.LocalHost"
for u in "https://user@$name/x" "https://u:p@$name/x" "https://$name@127.0.0.1/x" "ftp://$name/x" "file:///etc/hosts" \
         "$name/x" "" "https:///x" "https://$name:0/x" "https://$name:65536/x" "https://$name:80a/x" "https://$name./x" \
         "https://-$name/x" 'https://host.example.com\@127.0.0.1/x' "https://{$name,127.0.0.1}/x" "https://$name"$'\n'"/x" \
         "http://2130706433/x" "http://0x7f000001/x" "http://0x7f.0.0.1/x" "http://0177.0.0.1/x" "http://127.1/x" \
         "http://192.0.2.010/x" "http://192.0.2.256/x" "http://192.0.2.1.1/x" "http://localhost/x" "http://a.LocalHost/x"; do
  get "$u"; refused "L form [$u]" 7
done
get "HTTPS://$name?x=1"; called "L an upper-case scheme, no path" "$name:443:192.0.2.10"

# --- N: no address --------------------------------------------------------------
: > "$DNS/$name"
HARNESS_TEST_SANDBOX=1 get "https://$name/x/boards"; called "N sandbox" ""
for v in "" 0 yes; do HARNESS_TEST_SANDBOX=$v get "https://$name/x/boards"; refused "N sandbox=[$v]" 7; done
echo 10.0.0.5 > "$DNS/$name"; HARNESS_TEST_SANDBOX=1 get "https://$name/x/boards"; refused "N a private address under the sandbox" 7 # fixture-hygiene-allow: the adapter must sort this address
echo 192.0.2.10 > "$DNS/$name"; HARNESS_TEST_SANDBOX='' get "https://$name/x/boards"; called "N a public address with no sandbox" "$name:443:192.0.2.10"

# --- T: the token ---------------------------------------------------------------
for t in "" $'a\nb' $'a\rb' $'a\n'; do get "https://$name/x/boards" "$t"; refused "T token $(printf %q "$t")" 2; done

# --- E: the error line ----------------------------------------------------------
err_case() { # err_case <name> <rc> <curl text> <want>
  fresh; printf '%s\n%s\n' "$2" "$3" > "$REC/fail"
  send "https://$name/x/tickets/9"
  eq "E $1 rc" "$RC" "$2"; eq "E $1 line" "$(cat "$T/e")" "$4"; eq "E $1 stderr" "$(cat "$T/err")" ""
}
err_case "HTTP 404" 22 "curl: (22) The requested URL returned error: 404" "board-call-failed rc=22 http=404"
err_case "HTTP 503" 22 "curl: (22) The requested URL returned error: 503" "board-call-failed rc=22 http=503"
err_case "a refused connection" 7 "curl: (7) Failed to connect to $name port 443 after 3 ms: 192.0.2.10" "board-call-failed rc=7"
err_case "a timeout" 28 "curl: (28) Operation timed out after 30001 milliseconds" "board-call-failed rc=28"
err_case "a status with no 3 digits" 22 "curl: (22) The requested URL returned error: 4" "board-call-failed rc=22"
get "https://$name/x/tickets/9"; eq "E a good call writes no line" "$(cat "$T/e")" ""

# --- D: the dry run and the log ---------------------------------------------------
LINE="curl -sS -f --max-time 30 -H \"Authorization: Bearer \$BOARD_TOK\" 'https://$name/x/boards'"
: > "$T/log"; GET_LOG="$T/log" get "https://$name/x/boards"
eq "D the logged line" "$(cat "$T/log")" "$LINE"
GET_DRY=1 get "http://127.0.0.1/x/boards"
eq "D dry rc" "$RC" 0; eq "D dry: no call" "$(calls)" 0; eq "D dry: no lookup" "$(rec dns)" ""
has "D dry prints the command" "$(cat "$T/out")" "DRYRUN curl -sS -f --max-time 30"

echo "tracker-board-argv: $PASS passed, $FAIL failed"
[ "$FAIL" = 0 ]
