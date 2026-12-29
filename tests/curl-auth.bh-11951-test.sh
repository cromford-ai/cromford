#!/bin/bash
# tests/curl-auth.bh-11951-test.sh — bin/lib/curl-auth.sh keeps a secret off
# curl's command line, and the beat and the turn status use it (BH-11971,
# findings F261 and F108).
#
#   T1 curl_auth: the token is in the received header and in no argument.
#   T2 the stdin body, the rc (0, 22, 28) and the -w output are intact.
#   T3 an empty token, or one with LF or CR: 0 calls, rc 2 (both functions).
#   T4 curl_secret_url: the URL is not in argv; `"` and `\` survive the quoting,
#      read back by the stub and by the real curl (a file:// URL, no network).
#   T5 the real bin/beat.sh delivers its payload and bearer, no token in argv.
#   T6 the real cmd_status acks the command, no token in argv, never fails.
#   T7 a lock the caller holds on fd 9 is still held after the call.
#   T8 the lib is absent: beat rc 1 under BEAT_STRICT and 0 without it, and
#      cmd_status rc 0, all with 0 calls. There is no argv form to fall back to.
#
# curl is a stub on PATH that saves its own /proc/<pid>/cmdline.
# Run from anywhere: HARNESS_TEST_SANDBOX=1 bash tests/curl-auth.bh-11951-test.sh
# hub-load: T5 and T8 run the real bin/beat.sh, because the claim is that its own request keeps the bearer off argv.
set -uo pipefail
. "$(dirname "$0")/lib/scratch.sh" || exit 1
DIR=$(cd "$(dirname "$0")/.." && pwd)
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); }
bad() { FAIL=$((FAIL+1)); echo "FAIL: $1"; }
eq()  { [ "$2" = "$3" ] && ok || bad "$1: want [$3] got [$2]"; }
TOK=tok-fixture-11971
REAL_CURL=$(command -v curl || true)

# --- the recording stub: $REC/<n>.argv|hdr|cfg|body, one set per call --------
mkdir -p "$T/fake"
cat > "$T/fake/curl" <<'FAKE'
#!/bin/bash
n=$(( $(cat "$REC/n" 2>/dev/null || echo 0) + 1 )); echo "$n" > "$REC/n"
tr '\0' '\n' < "/proc/$$/cmdline" > "$REC/$n.argv"
: > "$REC/$n.hdr"; w=""
while [ $# -gt 0 ]; do
  case "$1" in
    -H) case "$2" in @*) cat "${2#@}" >> "$REC/$n.hdr" ;; esac; shift ;;
    -K) cat "$2" > "$REC/$n.cfg"; shift ;;
    -d|--data-binary) if [ "$2" = @- ]; then cat > "$REC/$n.body"; else printf '%s' "$2" > "$REC/$n.body"; fi; shift ;;
    -w) w=$2; shift ;;
    -o) shift ;;
  esac
  shift
done
printf '%s' "${w//'%{http_code}'/${STUB_CODE:-200}}"
exit "${STUB_RC:-0}"
FAKE
chmod +x "$T/fake/curl"
rec() { export REC="$T/rec-$1"; mkdir -p "$REC"; }
calls() { cat "$REC/n" 2>/dev/null || echo 0; }
in_argv() { grep -cF -- "$1" "$REC/1.argv" 2>/dev/null || true; }
export PATH="$T/fake:$PATH"
unset BEAT_STRICT CONSOLE_URL STUB_RC STUB_CODE

LIB="$DIR/bin/lib/curl-auth.sh"
[ -f "$LIB" ] && ok || bad "bin/lib/curl-auth.sh is missing"
# shellcheck source=bin/lib/curl-auth.sh
. "$LIB" 2>/dev/null

# --- T1 ----------------------------------------------------------------------
rec t1; curl_auth "$TOK" -s "https://console.example/x"
eq T1_calls "$(calls)" 1
eq T1_header "$(cat "$REC/1.hdr" 2>/dev/null)" "Authorization: Bearer $TOK"
eq T1_argv_token "$(in_argv "$TOK")" 0
eq T1_argv_url "$(in_argv https://console.example/x)" 1

# --- T2 ----------------------------------------------------------------------
for rc in 0 22 28; do
  rec "t2-$rc"
  out=$(printf '{"a":"b c"}' | STUB_RC=$rc STUB_CODE=207 curl_auth "$TOK" -w 'code=%{http_code}' --data-binary @- https://console.example/x); got=$?
  eq "T2_rc_$rc" "$got" "$rc"
  eq "T2_w_$rc" "$out" "code=207"
  eq "T2_body_$rc" "$(cat "$REC/1.body" 2>/dev/null)" '{"a":"b c"}'
done

# --- T3 ----------------------------------------------------------------------
rec t3
for fn in curl_auth curl_secret_url; do
  for v in "" $'fixture\nX: y' $'fixture\r'; do
    $fn "$v" -s https://console.example/x; eq "T3_${fn}_rc" "$?" 2
  done
  $fn; eq "T3_${fn}_noargs_rc" "$?" 2
done
eq T3_calls "$(calls)" 0

# --- T4 ----------------------------------------------------------------------
URL='https://tg.example/bot-fixture"q\w/send?a=1'
rec t4; curl_secret_url "$URL" -s -w '%{http_code}' >/dev/null; eq T4_rc "$?" 0
eq T4_argv_url "$(in_argv bot-fixture)" 0
# Read the config the way curl does: a backslash takes the next character.
eq T4_decoded "$(sed -E 's/^url = "(.*)"$/\1/; s/\\(.)/\1/g' "$REC/1.cfg" 2>/dev/null)" "$URL"
eq T4_one_line "$(grep -c . "$REC/1.cfg" 2>/dev/null)" 1
if [ -n "$REAL_CURL" ]; then
  mkdir -p "$T/real"; ln -s "$REAL_CURL" "$T/real/curl"
  F="$T/a\"b\\c"; echo landed > "$F"
  eq T4_real_curl "$(PATH="$T/real:$PATH"; hash -r; curl_secret_url "file://$F" -s 2>&1)" landed
fi

# --- T5: the real beat -------------------------------------------------------
H="$T/h"; mkdir -p "$H/env" "$H/state" "$H/logs" "$H/flags"
printf 'CONSOLE_URL=https://console.example\nHARNESS_SECRET=%s\n' "$TOK" > "$H/env/global.env"
scratch_install_closure bin/beat.sh "$H" >/dev/null || bad "T5 cannot install the beat closure"
scratch_install_closure bin/lib/orc-reply-ledger.sh "$H" >/dev/null || bad "T6 cannot install the ledger closure"
BEAT_JSON='{"kind":"build","project":"alpha","ticket":"BH-1","stage":"plan"}'
beat() { HARNESS="$H" bash "$H/bin/beat.sh" "$BEAT_JSON"; }
rec t5; BEAT_STRICT=1 beat; eq T5_rc "$?" 0
eq T5_calls "$(calls)" 1
eq T5_argv_token "$(in_argv "$TOK")" 0
eq T5_header "$(cat "$REC/1.hdr" 2>/dev/null)" "Authorization: Bearer $TOK"
eq T5_payload "$(cat "$REC/1.body" 2>/dev/null)" "$BEAT_JSON"
eq T5_url "$(in_argv https://console.example/api/beat)" 1
rec t5b; STUB_CODE=500 BEAT_STRICT=1 beat; eq T5_strict_500 "$?" 1
rec t5c; STUB_RC=28 BEAT_STRICT=1 beat; eq T5_strict_timeout "$?" 1
rec t5d; STUB_CODE=500 beat; eq T5_lax_500 "$?" 0

# --- T6: the real cmd_status -------------------------------------------------
status() {
  ( set -uo pipefail
    HARNESS="$H" CMD_ID=21082 CONSOLE_URL=https://console.example HARNESS_SECRET=$TOK
    # shellcheck source=bin/lib/orc-reply-ledger.sh
    . "$H/bin/lib/orc-reply-ledger.sh"; cmd_status "answered:x" )
}
rec t6; status; eq T6_rc "$?" 0
eq T6_calls "$(calls)" 1
eq T6_argv_token "$(in_argv "$TOK")" 0
eq T6_header "$(cat "$REC/1.hdr" 2>/dev/null)" "Authorization: Bearer $TOK"
eq T6_body "$(cat "$REC/1.body" 2>/dev/null)" '{"ok":true,"result":"answered:x"}'
eq T6_url "$(in_argv https://console.example/api/commands/21082/ack)" 1
rec t6b; STUB_RC=7 status; eq T6_down_rc "$?" 0

# --- T7: a caller's lock on fd 9 --------------------------------------------
rec t7
( exec 9>"$T/lock"; flock -n 9 || exit 9
  curl_auth "$TOK" -s https://console.example/x
  curl_secret_url https://console.example/x -s
  if flock -n "$T/lock" true; then exit 1; fi )
eq T7_lock_kept "$?" 0
eq T7_calls "$(calls)" 2

# --- T8: no lib --------------------------------------------------------------
scratch_rm "$H/bin/lib/curl-auth.sh"
rec t8
BEAT_STRICT=1 beat 2>/dev/null; eq T8_strict_rc "$?" 1
beat 2>/dev/null; eq T8_lax_rc "$?" 0
( unset -f curl_auth curl_secret_url; status ) 2>/dev/null; eq T8_status_rc "$?" 0
eq T8_calls "$(calls)" 0

echo "curl-auth.bh-11951: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
