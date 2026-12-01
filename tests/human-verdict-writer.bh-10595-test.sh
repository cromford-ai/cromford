#!/bin/bash
# tests/human-verdict-writer.bh-10595-test.sh — BH-10595 (slice C4 of BH-10211):
# a --source human verdict from bin/lead-verdict.sh goes out only with the human
# verdict token (HUMAN_VERDICT_TOKEN_FILE). With no readable, non-empty token
# file the post is refused: rc 1, one stderr line, no GitHub call, no POST. The
# ticket names this suite tests/human-verdict-writer.bh-10211-test.sh; it is
# keyed by this slice (BH-10595). Driven through the real CLI against a stub gh
# (head + statuses) and a stub curl (the worker) that keeps a copy of the header
# file it was handed.
#   H1 human + 0600 token file  -> one POST; header carries the token; not in argv/stdout/stderr; rc 0
#   H2 human, no token file     -> rc 1; 0 POSTs; 0 gh calls; stderr names the file; no header file left
#   H3 empty / blank / CRLF-only file -> same as H2
#   H4 unreadable file (chmod 000; skipped as root) -> same as H2
#   H5 --source lead, no human file -> posts, rc 0, no human header
#   H6 --source box             -> posts, no lead or human header
#   H7 token file with CRLF and a second line -> token sent once, trimmed; rc 0
#   H8 no run writes /api/settings or touches the human_verdict_mode rows
#   M1 mutation: a copy with both guards reverted posts again (H2 goes red)
# Run from anywhere: HARNESS_TEST_SANDBOX=1 bash tests/human-verdict-writer.bh-10595-test.sh
set -uo pipefail
. "$(dirname "$0")/lib/scratch.sh" || exit 1
. "$(dirname "$0")/lib/gh-rest-stub.bh-10688.sh" || exit 1
. "$(dirname "$0")/lib/lpp-stub.sh" || exit 1
DIR=$(cd "$(dirname "$0")/.." && pwd)
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); }
bad() { FAIL=$((FAIL+1)); echo "FAIL: $1"; }
command -v jq >/dev/null || { echo "jq missing — skipping"; exit 0; }

SLUG=example-org/demo-os
HEAD1=dddddddd10595105951059510595105951059510
G="$T/gh"; W="$T/worker"; mkdir -p "$G" "$W" "$T/fakebin" "$T/tmp" "$T/tok"
cp "$DIR/tests/lib/rest-emit.sh" "$T/fakebin/restpr"; chmod +x "$T/fakebin/restpr"
lpp_install "$T/fakebin" "$T/lpp.json" "$T/lpp-down"

ghfake_install "$T/fakebin/gh" --log "${G}/calls" --then-rc 0
ghfake_route "$T/fakebin/gh" '*"api -i -X GET repos/"*"/pulls/"[0-9]*' --restpr --with OPEN --with "${HEAD1}" --with ticket/x --with main
ghfake_route "$T/fakebin/gh" '*"api -i -X POST repos/"*"/statuses/"*' --restpr --with --raw --with 201 --with '{"id":1}'
ghfake_route "$T/fakebin/gh" '*' --out ''
# The stub worker. Every curl argv goes to $W/argv and $T/argv-all; a -H @file
# (not the jobs bearer fd) is copied to $W/hdrs. POST /api/verdicts answers 201.
cat > "$T/fakebin/curl" <<EOF
#!/bin/bash
printf '%s\n' "\$*" >> "$W/argv"; printf '%s\n' "\$*" >> "$T/argv-all"
URL="\${!#}"; M=GET; D=""
while [ \$# -gt 0 ]; do case "\$1" in
  -X) M="\$2"; shift 2 ;;
  --data-binary) D="\$2"; shift 2 ;;
  -H) case "\$2" in @/dev/fd/*) ;; @*) cat "\${2#@}" >> "$W/hdrs" ;; *) printf '%s\n' "\$2" >> "$W/hdrs" ;; esac; shift 2 ;;
  *) shift ;;
esac; done
case "\$M \$URL" in
$(lpp_curl_case M URL D)
  "POST "*/api/verdicts)
    printf '%s\n' "\$D" >> "$W/posted"
    hv=false; grep -qx 'x-human-verdict-token: human-fixture-token' "$W/hdrs" 2>/dev/null && hv=true
    printf '%s\n201\n' "\$(jq -c --argjson hv "\$hv" '{verdict:(. + {id:41,created_at:"2026-11-29T10:00:00Z"}),human_verified:\$hv,human_verdict_mode:"shadow"}' <<<"\$D")" ;;
  *) printf '{"error":"unknown endpoint"}\n404\n' ;;
esac
EOF
chmod +x "$T/fakebin/gh" "$T/fakebin/curl"
printf 'lead-fixture-token\n' > "$T/tok/lead"; chmod 600 "$T/tok/lead"
printf 'human-fixture-token\n' > "$T/tok/human"; chmod 600 "$T/tok/human"

H="$T/h"; mkdir -p "$H/logs" "$H/state"
scratch_install_closure bin/lead-verdict.sh "$H" >/dev/null || { echo "FAIL: closure of bin/lead-verdict.sh"; exit 1; }
scratch_install_closure bin/jobs-client.sh "$H" >/dev/null || { echo "FAIL: closure of bin/jobs-client.sh"; exit 1; }

export PATH="$T/fakebin:$PATH" HARNESS="$H" HARNESS_SECRET=s-fixture JOBS_URL=https://jobs.test JOBS_RETRIES=0 \
  JOBS_BOX=mac-fixture TMPDIR="$T/tmp" LEAD_VERDICT_TOKEN_FILE="$T/tok/lead" HUMAN_VERDICT_TOKEN_FILE="$T/tok/human" \
  GH_APP_TOKENS=0
unset LEAD_VERDICT_CONTEXT GH_TOKEN HARNESS_PARTICIPANT_TOKEN_FILE

SCRIPT="$H/bin/lead-verdict.sh"
reset() { rm -f "$G"/* "$W"/*; }
rows() { [ -f "$W/posted" ] && grep -c . "$W/posted" || echo 0; }
verdict_calls() { local n; n=$(grep -c 'api/verdicts' "$W/argv" 2>/dev/null); echo "${n:-0}"; }
gh_calls() { [ -f "$G/calls" ] && grep -c . "$G/calls" || echo 0; }
cli() { bash "$SCRIPT" "$@" >"$T/cli.out" 2>"$T/cli.err"; }
hdr_files() { find "$T/tmp" -name 'lead-verdict-h.*' 2>/dev/null | grep -c .; }

# refused <case> — the H2 contract: rc 1, nothing posted, no GitHub call, the line.
refused() {
  local c="$1" rc="$2"
  [ "$rc" = 1 ] && ok || bad "$c rc must be 1 (rc $rc, err $(cat "$T/cli.err"))"
  [ "$(rows)" = 0 ] && [ "$(verdict_calls)" = 0 ] && ok || bad "$c nothing may be posted (rows $(rows), verdict calls $(verdict_calls))"
  [ "$(gh_calls)" = 0 ] && ok || bad "$c no GitHub call (head read or status): $(tr '\n' '|' < "$G/calls" 2>/dev/null)"
  grep -q 'HUMAN_VERDICT_TOKEN_FILE' "$T/cli.err" && grep -q 'Nothing was posted' "$T/cli.err" && ok \
    || bad "$c stderr must name HUMAN_VERDICT_TOKEN_FILE and say Nothing was posted: $(cat "$T/cli.err")"
  [ "$(grep -c . "$T/cli.err")" = 1 ] && ok || bad "$c one stderr line: $(cat "$T/cli.err")"
  [ "$(hdr_files)" = 0 ] && ok || bad "$c no lead-verdict-h.* file may be left"
}

# --- H1 ---------------------------------------------------------------------
reset
cli post "$SLUG" 41 "$HEAD1" MERGE --source human; RC=$?
[ "$RC" = 0 ] && ok || bad "H1 rc must be 0 (rc $RC, err $(cat "$T/cli.err"))"
[ "$(rows)" = 1 ] && ok || bad "H1 one POST /api/verdicts (rows $(rows))"
[ "$(grep -c '^x-human-verdict-token: human-fixture-token$' "$W/hdrs" 2>/dev/null)" = 1 ] && ok \
  || bad "H1 the header file must carry the human token once: $(sed 's/:.*/: …/' "$W/hdrs" 2>/dev/null | tr '\n' '|')"
grep -q 'human-fixture-token' "$W/argv" && bad "H1 the human token is on curl's argv" || ok
grep -q 'human-fixture-token' "$T/cli.out" "$T/cli.err" && bad "H1 the human token was printed" || ok
[ "$(hdr_files)" = 0 ] && ok || bad "H1 the header file must be gone"

# --- H2 ---------------------------------------------------------------------
reset
HUMAN_VERDICT_TOKEN_FILE="$T/tok/missing" cli post "$SLUG" 41 "$HEAD1" MERGE --source human; RC=$?
refused H2 "$RC"
# A BLOCK is refused the same way (the MCP post_block path).
reset
HUMAN_VERDICT_TOKEN_FILE="$T/tok/missing" cli post "$SLUG" 41 "$HEAD1" BLOCK --source human; RC=$?
refused H2-block "$RC"

# --- H3 ---------------------------------------------------------------------
: > "$T/tok/empty"; printf '   \n' > "$T/tok/blank"; printf '\r\n' > "$T/tok/crlf"
for f in empty blank crlf; do
  chmod 600 "$T/tok/$f"; reset
  HUMAN_VERDICT_TOKEN_FILE="$T/tok/$f" cli post "$SLUG" 41 "$HEAD1" MERGE --source human; RC=$?
  refused "H3-$f" "$RC"
done

# --- H4 ---------------------------------------------------------------------
if [ "$(id -u)" = 0 ]; then
  echo "H4 skipped: root reads a mode-000 file"
else
  printf 'human-fixture-token\n' > "$T/tok/noread"; chmod 000 "$T/tok/noread"; reset
  HUMAN_VERDICT_TOKEN_FILE="$T/tok/noread" cli post "$SLUG" 41 "$HEAD1" MERGE --source human; RC=$?
  refused H4 "$RC"
fi

# --- H5 ---------------------------------------------------------------------
reset
HUMAN_VERDICT_TOKEN_FILE="$T/tok/missing" cli post "$SLUG" 41 "$HEAD1" BLOCK --source lead; RC=$?
[ "$RC" = 0 ] && ok || bad "H5 a lead post with no human file is rc 0 (rc $RC, err $(cat "$T/cli.err"))"
[ "$(rows)" = 1 ] && ok || bad "H5 the lead row was posted (rows $(rows))"
grep -q 'x-human-verdict-token' "$W/hdrs" 2>/dev/null && bad "H5 a lead post sends no human header" || ok
grep -qx 'x-lead-verdict-token: lead-fixture-token' "$W/hdrs" 2>/dev/null && ok || bad "H5 the lead token rides"
grep -q 'HUMAN_VERDICT_TOKEN_FILE' "$T/cli.err" && bad "H5 no human-token line on a lead post: $(cat "$T/cli.err")" || ok

# --- H6 ---------------------------------------------------------------------
reset
HUMAN_VERDICT_TOKEN_FILE="$T/tok/missing" cli post "$SLUG" 41 "$HEAD1" MERGE --source box; RC=$?
[ "$RC" = 0 ] && ok || bad "H6 box rc 0 (rc $RC, err $(cat "$T/cli.err"))"
[ "$(rows)" = 1 ] && ok || bad "H6 the box row was posted (rows $(rows))"
grep -q 'x-human-verdict-token\|x-lead-verdict-token' "$W/hdrs" 2>/dev/null && bad "H6 a box post sends no lead/human header" || ok

# --- H7 ---------------------------------------------------------------------
printf 'human-fixture-token\r\nsecond-line\n' > "$T/tok/two"; chmod 600 "$T/tok/two"; reset
HUMAN_VERDICT_TOKEN_FILE="$T/tok/two" cli post "$SLUG" 41 "$HEAD1" MERGE --source human; RC=$?
[ "$RC" = 0 ] && ok || bad "H7 rc 0 (rc $RC, err $(cat "$T/cli.err"))"
[ "$(grep -c '^x-human-verdict-token: ' "$W/hdrs" 2>/dev/null)" = 1 ] \
  && grep -qx 'x-human-verdict-token: human-fixture-token' "$W/hdrs" && ok \
  || bad "H7 the token is sent once, trimmed: $(grep -c 'x-human-verdict-token' "$W/hdrs" 2>/dev/null)"
grep -q 'second-line' "$W/hdrs" && bad "H7 the second line must not be sent" || ok

# --- H8 ---------------------------------------------------------------------
# A post reads lead_authority_mode (GET); it never writes a settings row and
# never touches human_verdict_mode or human_verdict_sig_mode.
SETTINGS=$(grep 'api/settings' "$T/argv-all" 2>/dev/null)
grep -qE -- '-X (POST|PUT|PATCH|DELETE)' <<<"$SETTINGS" && bad "H8 a run wrote /api/settings: $SETTINGS" || ok
grep -q 'human_verdict' <<<"$SETTINGS" && bad "H8 a run touched a human_verdict settings row: $SETTINGS" || ok

# --- M1 ---------------------------------------------------------------------
# Revert both guards in a copy: the token check always passes and the
# lv_post_lead guard is the old warning. H2 must go red: the post goes out.
MUT="$H/bin/lead-verdict-m1.sh"
sed -e 's/^lv_human_token_ok() {$/lv_human_token_ok() { return 0/' \
    -e 's/rm -f "\$hdr"; lv_no_human_token$/echo "lead-verdict: old warning" >\&2/' "$H/bin/lead-verdict.sh" > "$MUT"
if cmp -s "$MUT" "$H/bin/lead-verdict.sh" || [ "$(diff "$MUT" "$H/bin/lead-verdict.sh" | grep -c '^<')" != 2 ]; then
  bad "M1 the mutation did not apply to both guards"
else
  reset; SCRIPT="$MUT"
  HUMAN_VERDICT_TOKEN_FILE="$T/tok/missing" cli post "$SLUG" 41 "$HEAD1" MERGE --source human; RC=$?
  SCRIPT="$H/bin/lead-verdict.sh"
  [ "$RC" = 0 ] && [ "$(rows)" = 1 ] && ok || bad "M1 the mutant must post (rc $RC, rows $(rows)): H2 would not catch the old path"
fi

echo "human-verdict-writer: $PASS PASS, $FAIL FAIL"
[ "$FAIL" = 0 ]
