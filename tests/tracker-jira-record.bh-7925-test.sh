#!/bin/bash
# tests/tracker-jira-record.bh-7925-test.sh — BH-7925: bin/tracker-jira-record.sh,
# the Jira fixture recorder, run as shipped against the offline Jira gateway
# stub (tests/lib/tracker-jira-stub.sh) plus a wrapper curl for the one route
# that stub does not play (GET /rest/api/3/search/jql). No network.
#
#   R1  record jproj <out> CROM-1 writes the 5 stub file names; the stub saw
#       only GET requests
#   R2  no token in the env file: rc 1, no out-dir, 0 requests
#   R3  the ratelimit arm: rc 75, no out-dir, no temp dir
#   R4  the scrub: every accountId is fixture-account-<n>, no avatarUrls, every
#       self on the fixture cloud id, the site host replaced, two runs give the
#       same bytes
#   R5  a leak the scrub cannot remove (the token in a comment; the credential
#       email in a comment when /myself shows no email): rc 1, nothing
#       written, stderr names the file and never the value
#   R6  a key outside the read allowlist (OTHER-1): rc 1, 0 requests
#   R7  compare: a path in both, hand-only (MISSING), recorded-only (silent),
#       array lengths folded
#   R8  the round trip: the stub serving the recorded dir gives the same
#       tracker_read as the source set; --rename CROM-1=SCRUM-9 rewrites the
#       key in every file and file name
#   R9  usage errors exit 2; an out-dir that exists is rc 1
#   R10 a mention of a user who authored nothing: attrs.id and attrs.text
#       scrubbed to fixture-account-<n> and @Fixture User <n>, the real id and
#       name gone from every file
#   R11 fail-closed leak checks: a free-text email outside example.com, an
#       unknown <digits>:<uuid> account id and a 24-hex account id each fail
#       the record (rc 1, nothing written, the kind named, the value not)
#   R12 no JIRA_SITE in the env file: rc 1, 0 requests
#   R13 compare: a file that is not valid JSON, on either side, fails
#   R14 the cloud id in upper case is scrubbed
#   HARNESS_TEST_SANDBOX=1 bash tests/tracker-jira-record.bh-7925-test.sh
set -uo pipefail
. "$(dirname "$0")/lib/scratch.sh" || exit 1
. "$(dirname "$0")/lib/tracker-jira-stub.sh" || exit 1
DIR=$(cd "$(dirname "$0")/.." && pwd)
command -v jq >/dev/null 2>&1 || { echo "jq missing — skipping"; exit 0; }
REC="$DIR/bin/tracker-jira-record.sh"
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); }
bad() { FAIL=$((FAIL+1)); echo "FAIL: $1"; }
unset HARNESS_ENV_DIR H

jira_stub_setup "$T" || { echo "stub setup failed"; exit 1; }
S="$JIRA_STUB_STATE"; SRC_FIX="$JIRA_STUB_FIX"
# The wrapper: GET search/jql serves search-page1.json (state copy first).
mkdir -p "$T/wstub"
cat > "$T/wstub/curl" <<'SH'
#!/bin/bash
m=GET; url=""; out=""; fmt=""; a=("$@")
while [ $# -gt 0 ]; do
  case "$1" in
    -X) m="$2"; shift ;;
    -o) out="$2"; shift ;;
    -w) fmt="$2"; shift ;;
    --data-binary|-d|-m|--max-time|--connect-timeout|-u|-H) shift ;;
    http*) url="$1" ;;
  esac
  shift
done
case "$m $url" in
  "GET $JIRA_STUB_GW/rest/api/3/search/jql?"*)
    printf '%s %s\n' "$m" "${url#"$JIRA_STUB_GW"}" | tee -a "$JIRA_STUB_STATE/requests.all" >> "$JIRA_STUB_STATE/requests"
    f="$JIRA_STUB_STATE/search-page1.json"; [ -r "$f" ] || f="$JIRA_STUB_FIX/search-page1.json"
    if [ -n "$out" ]; then cat "$f" > "$out"; else cat "$f"; fi
    printf '%s' "$fmt" | sed 's/%{http_code}/200/g'
    exit 0 ;;
esac
exec "$T_JSTUB" "${a[@]}"
SH
chmod +x "$T/wstub/curl"
export T_JSTUB="$T/jstub/curl" PATH="$T/wstub:$PATH"
cp "$HARNESS/env/jproj.env" "$T/jproj.env.good"

fresh() { rm -f "$S/requests" "$S/arm" "$S/myself.json"; export JIRA_STUB_FIX="$SRC_FIX" JIRA_STUB_GW="$JIRA_GW"; cp "$T/jproj.env.good" "$HARNESS/env/jproj.env"; }
run() { RC=0; "$REC" "$@" > "$T/out.txt" 2> "$T/err.txt" || RC=$?; }
leftovers() { ls -d "$1".tmp.* 2>/dev/null; }

# R1
fresh
run record jproj "$T/r1" CROM-1
[ "$RC" = 0 ] && ok || bad "R1 record rc 0 (rc=$RC err=$(cat "$T/err.txt"))"
[ "$(cd "$T/r1" 2>/dev/null && ls | tr '\n' ' ')" = "comments-CROM-1.json issue-CROM-1.json myself.json search-page1.json transitions-CROM-1.json " ] \
  && ok || bad "R1 the 5 stub file names: $(ls "$T/r1" 2>/dev/null | tr '\n' ' ')"
[ -s "$S/requests" ] && [ "$(grep -vc '^GET ' "$S/requests")" = 0 ] && ok || bad "R1 only GET requests: $(cat "$S/requests")"
grep -q '^GET /rest/api/3/search/jql?jql=project%20in%20%28%22CROM%22%29%20AND%20labels%20%3D%20%22ai-build%22' "$S/requests" \
  && ok || bad "R1 the search asks the key's project and the build label: $(grep search "$S/requests")"
[ -z "$(leftovers "$T/r1")" ] && ok || bad "R1 no temp dir left"
[ "$(jq -r '.comments | length' "$T/r1/comments-CROM-1.json")" = "$(jq -r '.comments | length' "$SRC_FIX/comments-CROM-1.json")" ] \
  && ok || bad "R1 the whole thread is recorded"

# R2 no token
fresh
grep -v '^JIRA_API_TOKEN=' "$T/jproj.env.good" > "$HARNESS/env/jproj.env"
run record jproj "$T/r2" CROM-1
[ "$RC" = 1 ] && [ ! -e "$T/r2" ] && [ -z "$(leftovers "$T/r2")" ] && ok || bad "R2 no token: rc 1, nothing written (rc=$RC)"
[ "$(jira_req_count .)" = 0 ] && ok || bad "R2 no request without a context: $(jira_requests)"
grep -q 'context for jproj did not load' "$T/err.txt" && ok || bad "R2 one line says the context failed: $(cat "$T/err.txt")"

# R3 rate limit
fresh; echo ratelimit > "$S/arm"
run record jproj "$T/r3" CROM-1
[ "$RC" = 75 ] && [ ! -e "$T/r3" ] && [ -z "$(leftovers "$T/r3")" ] && ok || bad "R3 ratelimit: rc 75, no out-dir, no temp dir (rc=$RC)"

# R4 the scrub, on a site whose cloud id and host are not the fixture ones
fresh
RCLOUD=44444444-4444-4444-4444-444444444444
mkdir -p "$T/fx4"
for f in "$SRC_FIX"/*.json; do sed "s/33333333-3333-3333-3333-333333333333/$RCLOUD/g" "$f" > "$T/fx4/$(basename "$f")"; done
jq '.avatarUrls = {"48x48": "https://avatar-management.example/fixture.png"} | .displayName = "Robin Fixture"' "$T/fx4/myself.json" > "$T/fx4/m" && mv "$T/fx4/m" "$T/fx4/myself.json"
jq '.fields.description.content[0].content[0].text = "See https://acme-fixture.atlassian.net/browse/CROM-1 and ask Robin Fixture"' "$T/fx4/issue-CROM-1.json" > "$T/fx4/i" && mv "$T/fx4/i" "$T/fx4/issue-CROM-1.json"
export JIRA_STUB_FIX="$T/fx4" JIRA_STUB_GW="https://api.atlassian.com/ex/jira/$RCLOUD"
sed -e "s#^JIRA_BASE=.*#JIRA_BASE=$JIRA_STUB_GW#" -e 's#^JIRA_SITE=.*#JIRA_SITE=https://acme-fixture.atlassian.net#' "$T/jproj.env.good" > "$HARNESS/env/jproj.env"
run record jproj "$T/r4a" CROM-1; rc1=$RC
run record jproj "$T/r4b" CROM-1; rc2=$RC
[ "$rc1" = 0 ] && [ "$rc2" = 0 ] && ok || bad "R4 both runs rc 0 (rc=$rc1/$rc2 err=$(cat "$T/err.txt"))"
ids=$(jq -r '.. | objects | .accountId? // empty' "$T/r4a"/*.json | sort -u | tr '\n' ' ')
[ -n "$ids" ] && ! grep -qv '^fixture-account-[0-9]*$' <<<"$(printf '%s\n' $ids)" && ok || bad "R4 every accountId is fixture-account-<n>: $ids"
[ "$(jq -r .accountId "$T/r4a/myself.json")" = fixture-account-1 ] && [ "$(jq -r .displayName "$T/r4a/myself.json")" = "Fixture User 1" ] \
  && [ "$(jq -r .emailAddress "$T/r4a/myself.json")" = user1@example.com ] && ok || bad "R4 /myself is account 1: $(jq -c '{accountId,displayName,emailAddress}' "$T/r4a/myself.json")"
[ "$(jq '[.. | objects | select(has("avatarUrls"))] | length' "$T/r4a"/*.json | sort -u)" = 0 ] && ok || bad "R4 no avatarUrls"
selfs=$(jq -r '.. | objects | .self? // empty | select(startswith("http"))' "$T/r4a"/*.json)
[ -n "$selfs" ] && ! grep -qv '^https://api.atlassian.com/ex/jira/33333333-3333-3333-3333-333333333333/' <<<"$selfs" && ok || bad "R4 every self on the fixture cloud id: $selfs"
grep -rqF -e "$RCLOUD" -e acme-fixture -e 'Robin Fixture' -e 557058: "$T/r4a" && bad "R4 the real cloud id, host, name or an account id is left: $(grep -rlF -e "$RCLOUD" -e acme-fixture -e 'Robin Fixture' -e 557058: "$T/r4a")" || ok
[ "$(jq -r '.fields.description.content[0].content[0].text' "$T/r4a/issue-CROM-1.json")" = "See https://sandbox-example.atlassian.net/browse/CROM-1 and ask Fixture User 1" ] \
  && ok || bad "R4 the site host and the name in text: $(jq -r '.fields.description.content[0].content[0].text' "$T/r4a/issue-CROM-1.json")"
diff -r "$T/r4a" "$T/r4b" >/dev/null && ok || bad "R4 two runs give the same bytes"

# R5 a leak the scrub cannot remove
fresh
mkdir -p "$T/fx5"; cp "$SRC_FIX"/*.json "$T/fx5/"
jq --arg t "$JIRA_TOKEN_FX" '.comments[0].body.content[0].content[0].text = "token " + $t' "$SRC_FIX/comments-CROM-1.json" > "$T/fx5/comments-CROM-1.json"
export JIRA_STUB_FIX="$T/fx5"
run record jproj "$T/r5" CROM-1
[ "$RC" = 1 ] && [ ! -e "$T/r5" ] && [ -z "$(leftovers "$T/r5")" ] && ok || bad "R5 the token in a comment: rc 1, nothing written (rc=$RC)"
grep -q 'comments-CROM-1.json still holds the API token' "$T/err.txt" && ok || bad "R5 the line names the file and the kind: $(cat "$T/err.txt")"
grep -qF -- "$JIRA_TOKEN_FX" "$T/err.txt" "$T/out.txt" && bad "R5 the token reached the output" || ok
fresh
jq 'del(.emailAddress)' "$SRC_FIX/myself.json" > "$S/myself.json"
jq --arg e "$JIRA_EMAIL_FX" '.comments[0].body.content[0].content[0].text = "mail " + $e' "$SRC_FIX/comments-CROM-1.json" > "$T/fx5/comments-CROM-1.json"
export JIRA_STUB_FIX="$T/fx5"
run record jproj "$T/r5b" CROM-1
[ "$RC" = 1 ] && [ ! -e "$T/r5b" ] && grep -q 'still holds the credential email' "$T/err.txt" && ok || bad "R5 the credential email in a comment: rc 1 (rc=$RC err=$(cat "$T/err.txt"))"
grep -qF -- "$JIRA_EMAIL_FX" "$T/err.txt" && bad "R5 the email reached stderr" || ok

# R6 outside the allowlist
fresh
run record jproj "$T/r6" OTHER-1
[ "$RC" = 1 ] && [ ! -e "$T/r6" ] && [ "$(jira_req_count .)" = 0 ] && ok || bad "R6 OTHER-1: rc 1 and 0 requests (rc=$RC reqs=$(jira_requests))"
run record jproj "$T/r6b" CROM-1 OTHER-1
[ "$RC" = 1 ] && [ "$(jira_req_count .)" = 0 ] && ok || bad "R6 a refused key among good ones sends nothing (rc=$RC)"

# R7 compare
mkdir -p "$T/c/rec" "$T/c/fix"
printf '{"a":1,"b":{"c":[1,2,3]},"d":[{"e":1},{"e":2}],"only_hand":{"x":1},"z":[]}' > "$T/c/fix/x.json"
printf '{"a":2,"b":{"c":[]},"d":[{"e":9}],"only_rec":1,"z":[5]}' > "$T/c/rec/x.json"
printf '{"h":1}' > "$T/c/fix/hand-only-file.json"
RC=0; out=$("$REC" compare "$T/c/rec" "$T/c/fix") || RC=$?
[ "$RC" = 1 ] && [ "$out" = "MISSING x.json .only_hand.x" ] && ok || bad "R7 one MISSING line for the hand-only path (rc=$RC out=[$out])"
printf '{"a":2,"b":{"c":[]},"d":[{"e":9}],"only_hand":{"x":0},"z":[5]}' > "$T/c/rec/x.json"
RC=0; out=$("$REC" compare "$T/c/rec" "$T/c/fix") || RC=$?
[ "$RC" = 0 ] && [ -z "$out" ] && ok || bad "R7 every hand path in the recorded file: rc 0 and silent (rc=$RC out=[$out])"
# the hand-written fixtures against a recording of them (R1): the recorder
# keeps every path the stub served, so nothing is missing
RC=0; out=$("$REC" compare "$T/r1" "$SRC_FIX") || RC=$?
[ "$RC" = 0 ] && [ -z "$out" ] && ok || bad "R7 the recording of the hand-written set lacks no path (rc=$RC out=$out)"
# a recording that lost a field the adapter reads is named
jq 'del(.fields.status.statusCategory)' "$T/r1/issue-CROM-1.json" > "$T/c/issue-CROM-1.json"
mkdir -p "$T/c/rec2"; cp "$T/r1"/*.json "$T/c/rec2/"; cp "$T/c/issue-CROM-1.json" "$T/c/rec2/"
RC=0; out=$("$REC" compare "$T/c/rec2" "$SRC_FIX") || RC=$?
[ "$RC" = 1 ] && [ "$out" = "$(printf 'MISSING issue-CROM-1.json .fields.status.statusCategory.id\nMISSING issue-CROM-1.json .fields.status.statusCategory.key\nMISSING issue-CROM-1.json .fields.status.statusCategory.name')" ] \
  && ok || bad "R7 a lost statusCategory is three MISSING lines (rc=$RC out=$out)"

# R8 the round trip
fresh
rt() { # rt <fixture dir> — tracker_read CROM-1's id, title, status, comment count
  ( export JIRA_STUB_FIX="$1"; rm -f "$S/writes"
    . "$DIR/bin/lib/tracker.sh" && tracker_load jira && trk_jira_context jproj 2>/dev/null \
      && tracker_read CROM-1 | jq -c '[.id, .title, .status, (.comments | length)]' )
}
src=$(rt "$SRC_FIX"); got=$(rt "$T/r1")
[ -n "$src" ] && [ "$src" = "$got" ] && ok || bad "R8 the recorded set reads back the same: src=$src got=$got"
fresh
jira_set tracker_jira.jproj.read_projects "CROM CMNT SCRUM"
mkdir -p "$T/fx8"; cp "$SRC_FIX"/*.json "$T/fx8/"
jq '.fields.description.content[0].content[0].text = "After CROM-10 and XCROM-1, then CROM-1."' "$SRC_FIX/issue-CROM-1.json" > "$T/fx8/issue-CROM-1.json"
export JIRA_STUB_FIX="$T/fx8"
run record --rename CROM-1=SCRUM-9 jproj "$T/r8" CROM-1
[ "$RC" = 0 ] && [ -r "$T/r8/issue-SCRUM-9.json" ] && [ -r "$T/r8/comments-SCRUM-9.json" ] && [ -r "$T/r8/transitions-SCRUM-9.json" ] \
  && ok || bad "R8 --rename names the files SCRUM-9 (rc=$RC files=$(ls "$T/r8" 2>/dev/null | tr '\n' ' '))"
grep -rqE '(^|[^A-Z])CROM-1([^0-9]|$)' "$T/r8" && bad "R8 CROM-1 is left in: $(grep -rlE '(^|[^A-Z])CROM-1([^0-9]|$)' "$T/r8")" || ok
[ "$(jq -r .key "$T/r8/issue-SCRUM-9.json")" = SCRUM-9 ] && ok || bad "R8 the key is SCRUM-9"
[ "$(jq -r '.fields.description.content[0].content[0].text' "$T/r8/issue-SCRUM-9.json")" = "After CROM-10 and XCROM-1, then SCRUM-9." ] \
  && ok || bad "R8 --rename leaves CROM-10 and XCROM-1 alone: $(jq -r '.fields.description.content[0].content[0].text' "$T/r8/issue-SCRUM-9.json")"
jira_set tracker_jira.jproj.read_projects "CROM CMNT"

# R9 usage and an existing out-dir
for args in "" "frob" "record jproj" "record --rename x jproj $T/r9 CROM-1" "compare $T/c/rec"; do
  # shellcheck disable=SC2086 # the words, split on purpose
  RC=0; "$REC" $args >/dev/null 2>&1 || RC=$?
  [ "$RC" = 2 ] && ok || bad "R9 '$args' must exit 2 (rc=$RC)"
done
fresh
run record jproj "$T/r1" CROM-1
[ "$RC" = 1 ] && grep -q 'already exists' "$T/err.txt" && ok || bad "R9 an out-dir that exists is rc 1 (rc=$RC)"

# R10 a mention of a user who authored nothing
fresh
mkdir -p "$T/fx10"; cp "$SRC_FIX"/*.json "$T/fx10/"
MID=712020:22222222-2222-2222-2222-222222222222
jq --arg id "$MID" '.fields.description.content[0].content += [{"type":"mention","attrs":{"id":$id,"text":"@Jane Realname","accessLevel":""}},{"type":"text","text":" ask Jane Realname"}]' \
  "$SRC_FIX/issue-CROM-1.json" > "$T/fx10/issue-CROM-1.json"
export JIRA_STUB_FIX="$T/fx10"
run record jproj "$T/r10" CROM-1
[ "$RC" = 0 ] && ok || bad "R10 record with a mention rc 0 (rc=$RC err=$(cat "$T/err.txt"))"
mn=$(jq -c '[.. | objects | select(.type == "mention") | .attrs | {id, text}] | last' "$T/r10/issue-CROM-1.json" 2>/dev/null)
n=$(jq -r '.id // "" | ltrimstr("fixture-account-")' <<<"${mn:-null}" 2>/dev/null)
[[ "$n" =~ ^[0-9]+$ ]] && [ "$mn" = "{\"id\":\"fixture-account-$n\",\"text\":\"@Fixture User $n\"}" ] \
  && ok || bad "R10 the mention is fixture-account-<n> and @Fixture User <n>: $mn"
grep -rqF -e "$MID" -e 'Jane Realname' "$T/r10" && bad "R10 the real mention id or name is left: $(grep -rlF -e "$MID" -e 'Jane Realname' "$T/r10")" || ok
[ "$(jq -r '.fields.description.content[0].content | last | .text' "$T/r10/issue-CROM-1.json")" = " ask Fixture User $n" ] \
  && ok || bad "R10 the mention name in plain text is scrubbed: $(jq -r '.fields.description.content[0].content | last | .text' "$T/r10/issue-CROM-1.json")"

# R11 fail-closed leak checks the scrub cannot fix
r11() { # r11 <name> <text> <kind>
  fresh
  mkdir -p "$T/fx11"; cp "$SRC_FIX"/*.json "$T/fx11/"
  jq --arg t "$2" '.comments[0].body.content[0].content[0].text = $t' "$SRC_FIX/comments-CROM-1.json" > "$T/fx11/comments-CROM-1.json"
  export JIRA_STUB_FIX="$T/fx11"
  run record jproj "$T/r11-$1" CROM-1
  [ "$RC" = 1 ] && [ ! -e "$T/r11-$1" ] && [ -z "$(leftovers "$T/r11-$1")" ] && ok || bad "R11 $1: rc 1, nothing written (rc=$RC err=$(cat "$T/err.txt"))"
  grep -q "comments-CROM-1.json still holds $3" "$T/err.txt" && ok || bad "R11 $1: the line names the file and the kind: $(cat "$T/err.txt")"
  grep -qF -- "$4" "$T/err.txt" "$T/out.txt" && bad "R11 $1: the value reached the output" || ok
}
r11 email "mail jane.realname@realco-fixture.io please" "an email address outside example.com" jane.realname@realco-fixture.io
r11 uuid-id "owner 712020:55555555-5555-5555-5555-555555555555" "an account id" 712020:55555555
r11 hex-id "owner 5b10ac8d82e05b22cc7d4ef5 here" "an account id" 5b10ac8d82e05b22cc7d4ef5

# R12 no JIRA_SITE
fresh
grep -v '^JIRA_SITE=' "$T/jproj.env.good" > "$HARNESS/env/jproj.env"
run record jproj "$T/r12" CROM-1
[ "$RC" = 1 ] && [ ! -e "$T/r12" ] && [ -z "$(leftovers "$T/r12")" ] && ok || bad "R12 no JIRA_SITE: rc 1, nothing written (rc=$RC err=$(cat "$T/err.txt"))"
[ "$(jira_req_count .)" = 0 ] && ok || bad "R12 no request without a site: $(jira_requests)"
grep -q 'no JIRA_SITE' "$T/err.txt" && ok || bad "R12 the line names JIRA_SITE: $(cat "$T/err.txt")"

# R13 compare refuses a file that is not JSON
mkdir -p "$T/c13/rec" "$T/c13/fix"
printf '{"a":1}' > "$T/c13/rec/x.json"; printf '{not json' > "$T/c13/fix/x.json"
RC=0; "$REC" compare "$T/c13/rec" "$T/c13/fix" > "$T/out.txt" 2> "$T/err.txt" || RC=$?
[ "$RC" = 1 ] && grep -q 'x.json is not valid JSON' "$T/err.txt" && ok || bad "R13 an invalid hand-written file fails compare (rc=$RC err=$(cat "$T/err.txt"))"
printf '{"a":1}' > "$T/c13/fix/x.json"; printf '{not json' > "$T/c13/rec/x.json"
RC=0; "$REC" compare "$T/c13/rec" "$T/c13/fix" > "$T/out.txt" 2> "$T/err.txt" || RC=$?
[ "$RC" = 1 ] && grep -q 'x.json is not valid JSON' "$T/err.txt" && ok || bad "R13 an invalid recorded file fails compare (rc=$RC err=$(cat "$T/err.txt"))"

# R14 the cloud id in upper case
fresh
RCLOUD14=1111111b-1111-1111-1111-111111111111
mkdir -p "$T/fx14"
for f in "$SRC_FIX"/*.json; do sed "s/33333333-3333-3333-3333-333333333333/$RCLOUD14/g" "$f" > "$T/fx14/$(basename "$f")"; done
jq --arg c "$(tr 'a-f' 'A-F' <<<"$RCLOUD14")" '.fields.description.content[0].content[0].text = "cloud " + $c' "$T/fx14/issue-CROM-1.json" > "$T/fx14/i" && mv "$T/fx14/i" "$T/fx14/issue-CROM-1.json"
export JIRA_STUB_FIX="$T/fx14" JIRA_STUB_GW="https://api.atlassian.com/ex/jira/$RCLOUD14"
sed -e "s#^JIRA_BASE=.*#JIRA_BASE=$JIRA_STUB_GW#" "$T/jproj.env.good" > "$HARNESS/env/jproj.env"
run record jproj "$T/r14" CROM-1
[ "$RC" = 0 ] && ok || bad "R14 record rc 0 (rc=$RC err=$(cat "$T/err.txt"))"
[ "$(jq -r '.fields.description.content[0].content[0].text' "$T/r14/issue-CROM-1.json" 2>/dev/null)" = "cloud 33333333-3333-3333-3333-333333333333" ] \
  && ok || bad "R14 the upper-case cloud id is scrubbed: $(jq -r '.fields.description.content[0].content[0].text' "$T/r14/issue-CROM-1.json" 2>/dev/null)"
grep -rqiF -- "$RCLOUD14" "$T/r14" && bad "R14 the real cloud id is left" || ok

LEAK=$(grep -rlF -- "$JIRA_TOKEN_FX" "$T"/r* "$S" 2>/dev/null)
[ -z "$LEAK" ] && ok || bad "the token reached: $LEAK"

echo "tracker-jira-record.bh-7925: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
