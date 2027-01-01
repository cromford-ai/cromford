#!/bin/bash
# tests/machine-token-mint.bh-11951-test.sh — bin/lib/machine-token.sh makes a
# one-project token that the real jobs worker accepts, and keeps HARNESS_SECRET
# off every command line (BH-11971).
#
#   M1 mt_mint: one hmt1 line; the payload has the five claims and no more.
#   M2 bad input is rc 2 with no output: secret, name, role, ttl, no openssl.
#   M3 no argument of openssl, jq, curl, od or date holds the secret, its hex or the derived key.
#   M4 the REAL worker.fetch accepts the token for a short secret, one of
#      exactly 64 bytes, one over 64 bytes, special characters, and a trailing
#      newline; it answers 403 on another project's queue.
#   M5 mt_ready: rc 0 on 200 with the same claims, and 2 calls make 1 request.
#   M6 mt_ready: rc 1 on 401, 403, a 200 with other claims, a 200 that is not
#      JSON, a curl failure, no JOBS_URL, and an absent curl-auth.sh.
#
#   M7 mt_mint with a repo: the worker lets the token name that repo and no other.
#   M8 role lead (BH-12116): the real worker accepts it with its repo and head;
#      mt_mint is rc 2 for a lead token that does not name one whole review;
#      mt_ready is rc 1 when the answer has another repo or another head.
#
# curl is a stub on PATH. It gives the request to worker.fetch in node, with a
# node:sqlite D1. 0 network calls.
# Run from anywhere: HARNESS_TEST_SANDBOX=1 bash tests/machine-token-mint.bh-11951-test.sh
set -uo pipefail
. "$(dirname "$0")/lib/scratch.sh" || exit 1
DIR=$(cd "$(dirname "$0")/.." && pwd)
. "$DIR/tests/lib/worker-catalogs.sh" || exit 1
worker_catalogs "$DIR" || exit 1
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); }
bad() { FAIL=$((FAIL+1)); echo "FAIL: $1"; }
eq()  { [ "$2" = "$3" ] && ok || bad "$1: want [$3] got [$2]"; }
SEC=tok-fixture-11971-harness
LIB="$DIR/bin/lib/machine-token.sh"

mkdir -p "$T/fake" "$T/rec"
export REC="$T/rec" REPO_UNDER_TEST="$DIR"
# Every stub saves its own argv, then runs the real program.
for c in openssl jq od date; do
  real=$(command -v "$c") || { echo "FAIL: $c is missing"; exit 1; }
  printf '#!/bin/bash\ntr "\\0" "\\n" < "/proc/$$/cmdline" >> "$REC/argv"\nexec %q "$@"\n' "$real" > "$T/fake/$c"
done
cat > "$T/fake/curl" <<'FAKE'
#!/bin/bash
tr '\0' '\n' < "/proc/$$/cmdline" >> "$REC/argv"
echo x >> "$REC/calls"
w="" url=""
while [ $# -gt 0 ]; do
  case "$1" in
    -H) case "$2" in @*) cat "${2#@}" > "$REC/hdr" ;; esac; shift ;;
    -w) w=$2; shift ;;
    -m|--connect-timeout) shift ;;
    http*) url=$1 ;;
  esac
  shift
done
[ -z "${STUB_RC:-}" ] || exit "$STUB_RC"
if [ -n "${STUB_BODY:-}" ]; then printf '%s' "$STUB_BODY"; code=${STUB_CODE:-200}
else code=$(node "$REC/../worker.mjs" "$url" "$REC/hdr" "$REC/body"); cat "$REC/body"; fi
w=${w//'\n'/$'\n'}
printf '%s' "${w//'%{http_code}'/$code}"
FAKE
chmod +x "$T/fake/"*
cat > "$T/worker.mjs" <<'JS'
import { readFileSync, writeFileSync } from 'node:fs';
const root = process.env.REPO_UNDER_TEST;
const { default: worker } = await import(`${root}/worker/jobs/src/index.js`);
const { openDb } = await import(`${root}/worker/jobs/test/lib/d1-sqlite.bh-1030.js`);
const [url, hdr, out] = process.argv.slice(2);
const { DB } = await openDb();
const authorization = readFileSync(hdr, 'utf8').trim().replace(/^Authorization: /, '');
const res = await worker.fetch(new Request(url, { headers: { authorization } }), { DB, HARNESS_SECRET: process.env.WORKER_SECRET });
writeFileSync(out, await res.text());
console.log(res.status);
JS
reset() { rm -f "$REC/calls" "$REC/hdr" "$REC/argv" "$REC/body"; unset STUB_RC STUB_BODY STUB_CODE; }
calls() { local n=0; [ -f "$REC/calls" ] && n=$(wc -l < "$REC/calls"); echo $((n)); }
# mint in a fresh shell, as a caller does: mt <secret> <args...>
mt() { local s=$1; shift; HARNESS_SECRET="$s" PATH="$T/fake:$PATH" bash -c '. "$1" && shift && mt_mint "$@"' _ "$LIB" "$@" 2>"$T/err"; }

[ -f "$LIB" ] && ok || bad "bin/lib/machine-token.sh is missing"

# --- M1 ----------------------------------------------------------------------
reset
out=$(mt "$SEC" alpha BH-1 build 600); eq "M1 rc" $? 0
[[ "$out" =~ ^hmt1\.[A-Za-z0-9_-]+\.[0-9a-f]{64}$ ]] && ok || bad "M1 shape: [$out]"
part=${out#hmt1.}; part=${part%.*}
claims=$(node -e 'process.stdout.write(Buffer.from(process.argv[1],"base64url").toString())' "$part")
eq "M1 claims" "$(jq -c '[.p,.k,.r,(.exp-.iat),keys]' <<<"$claims" 2>/dev/null)" '["alpha","BH-1","build",600,["exp","iat","k","p","r"]]'
now=$(date +%s); iat=$(jq -r '.iat // 0' <<<"$claims" 2>/dev/null)
[ $((now - ${iat:-0})) -ge 0 ] && [ $((now - ${iat:-0})) -le 30 ] && ok || bad "M1 iat [$iat] is not now [$now]"
eq "M1 stderr" "$(cat "$T/err")" ""

# --- M3 (on the argv M1 recorded) ----------------------------------------------
hex=$(printf '%s' "$SEC" | od -An -v -tx1 | tr -d ' \n')
key=$(S="$SEC" node -e 'process.stdout.write(require("crypto").createHmac("sha256",process.env.S).update("machine-token-v1").digest("hex"))')
grep -q openssl "$REC/argv" 2>/dev/null && ok || bad "M3 the openssl stub recorded nothing"
for v in "$SEC" "$hex" "$key"; do eq "M3 in argv: ${v:0:12}..." "$(grep -cF -- "$v" "$REC/argv" 2>/dev/null || true)" 0; done

# --- M2 ----------------------------------------------------------------------
no() { # no <label> <secret> <args...>
  local l=$1 o rc; shift
  o=$(mt "$@"); rc=$?
  eq "M2 $l" "$rc:$o" "2:"
}
no "no secret" "" alpha BH-1 build 60
no "blank secret" "  " alpha BH-1 build 60
for p in "" "a b" "a/b" $'a\nb' "$(printf 'a%.0s' {1..65})" 'a"b' 'é'; do no "project [$p]" "$SEC" "$p" BH-1 build 60; no "key [$p]" "$SEC" alpha "$p" build 60; done
for r in "" admin BUILD "build lane"; do no "role [$r]" "$SEC" alpha BH-1 "$r" 60; done
for n in "" 0 -1 1.5 86401 1e3 abc 060 99999999999999999999 '60 '; do no "ttl [$n]" "$SEC" alpha BH-1 build "$n"; done
no "3 arguments" "$SEC" alpha BH-1 build
for p in "" alpha-app Acme/ /a Acme/a/b 'Acme/a b' 'Acme/a"b' $'Acme/a\nb'; do no "repo [$p]" "$SEC" alpha BH-1 build 60 "$p"; done
no "6 arguments" "$SEC" alpha BH-1 build 60 Acme/a x
mkdir -p "$T/bare"; for c in bash jq od tr date; do ln -sf "$(command -v "$c")" "$T/bare/$c"; done
out=$(HARNESS_SECRET="$SEC" PATH="$T/bare" "$T/bare/bash" -c '. "$1"; mt_mint alpha BH-1 build 60' _ "$LIB" 2>/dev/null); eq "M2 no openssl" "$?:$out" "2:"
printf '#!/bin/bash\nexit 1\n' > "$T/bare/openssl"; chmod +x "$T/bare/openssl"
out=$(HARNESS_SECRET="$SEC" PATH="$T/bare" "$T/bare/bash" -c '. "$1"; mt_mint alpha BH-1 build 60' _ "$LIB" 2>/dev/null); eq "M2 openssl fails" "$?:$out" "2:"
for ttl in 1 86400; do out=$(mt "$SEC" alpha BH-1 lane "$ttl"); eq "M2 ttl $ttl is good" $? 0; done

# --- M4 the real worker --------------------------------------------------------
ask() { # ask <worker secret> <token> <path> -> status
  printf 'Authorization: Bearer %s\n' "$2" > "$REC/h4"
  WORKER_SECRET="$1" node "$T/worker.mjs" "https://jobs.test$3" "$REC/h4" "$REC/b4" 2>/dev/null
}
long=tok-fixture-$(printf 'x%.0s' {1..90}); b64=tok-fixture-$(printf 'y%.0s' {1..52})
eq "M4 the 64 byte secret has 64 bytes" "${#b64}" 64
n=0
for s in "$SEC" "$b64" "$long" 'tok-fixture-$`"\%é !' "$SEC"$'\n'; do
  n=$((n+1)); tk=$(mt "$s" alpha BH-1 build 600)
  eq "M4.$n /self" "$(ask "$s" "$tk" /api/machine-token/self)" 200
  eq "M4.$n claims" "$(jq -r '[.p,.k,.r]|join(" ")' "$REC/b4" 2>/dev/null)" "alpha BH-1 build"
done
tk=$(mt "$SEC" alpha BH-1 build 600)
eq "M4 own queue" "$(ask "$SEC" "$tk" '/api/queue?project=alpha')" 200
eq "M4 another project's queue" "$(ask "$SEC" "$tk" '/api/queue?project=beta')" 403
# M7 (BH-12113): the repo is a signed claim. This D1 has no registry row, as on a fleet that reads fleet.conf.
eq "M7 no repo claim, no registry row" "$(ask "$SEC" "$tk" '/api/pr-owners?repo=Acme/alpha-app')" 403
tr=$(mt "$SEC" alpha BH-1 build 600 Acme/alpha-app)
eq "M7 its own repo" "$(ask "$SEC" "$tr" '/api/pr-owners?repo=Acme/alpha-app')" 200
eq "M7 another repo" "$(ask "$SEC" "$tr" '/api/pr-owners?repo=Acme/beta-app')" 403
eq "M7 /self names it" "$(ask "$SEC" "$tr" /api/machine-token/self; jq -r .repo "$REC/b4")" $'200\nAcme/alpha-app'
eq "M4 another secret" "$(ask tok-fixture-other "$tk" /api/machine-token/self)" 401

# --- M5, M6 mt_ready -------------------------------------------------------------
# ready <lib> <n calls>: prints the rc of each call
ready() {
  HARNESS_SECRET="$SEC" JOBS_URL="${JU-https://jobs.test}" WORKER_SECRET="${WS:-$SEC}" PATH="$T/fake:$PATH" \
    bash -c '. "$1" || exit 9; for ((i=0;i<$2;i++)); do mt_ready alpha BH-1 build; printf "%s " $?; done' _ "$1" "$2" 2>/dev/null
}
reset; eq "M5 twice" "$(ready "$LIB" 2)" "0 0 "; eq "M5 one request" "$(calls)" 1
grep -q '^Authorization: Bearer hmt1\.' "$REC/hdr" 2>/dev/null && ok || bad "M5 the header channel holds no machine token"
eq "M5 token in argv" "$(grep -cE 'hmt1\.|'"$SEC" "$REC/argv" 2>/dev/null || true)" 0
reset; eq "M5 other claims are a new question" "$(HARNESS_SECRET="$SEC" JOBS_URL=https://jobs.test WORKER_SECRET="$SEC" PATH="$T/fake:$PATH" \
  bash -c '. "$1"; mt_ready alpha BH-1 build; a=$?; mt_ready beta BH-1 build; echo $a$?' _ "$LIB")" 00; eq "M5 two requests" "$(calls)" 2
reset; eq "M6 401" "$(WS=tok-fixture-other ready "$LIB" 2)" "1 1 "; eq "M6 a no is cached too" "$(calls)" 1
for b in '{"p":"beta","k":"BH-1","r":"build"}' '{"p":"alpha","k":"BH-2","r":"build"}' '{"p":"alpha","k":"BH-1","r":"lane"}' '{}' '<html>' '[]'; do
  reset; export STUB_BODY="$b"; eq "M6 200 with $b" "$(ready "$LIB" 1)" "1 "
done
reset; export STUB_BODY='{"p":"alpha","k":"BH-1","r":"build"}' STUB_CODE=403; eq "M6 403 with the claims" "$(ready "$LIB" 1)" "1 "
reset; export STUB_BODY='{"p":"alpha","k":"BH-1","r":"build"}' STUB_CODE=200; eq "M6 the same body with 200 is ready" "$(ready "$LIB" 1)" "0 "
reset; export STUB_RC=28; eq "M6 curl fails" "$(ready "$LIB" 1)" "1 "
reset; eq "M6 no JOBS_URL" "$(JU='' ready "$LIB" 1)" "1 "; eq "M6 no JOBS_URL, no call" "$(calls)" 0
mkdir -p "$T/lone"; cp "$LIB" "$T/lone/machine-token.sh" 2>/dev/null
reset; eq "M6 no curl-auth.sh" "$(ready "$T/lone/machine-token.sh" 1)" "1 "; eq "M6 no curl-auth.sh, no call" "$(calls)" 0

# --- M8 role lead ----------------------------------------------------------------
H=$(printf 'a%.0s' {1..40}); LK=LR-7-aaaaaaaa; R=Acme/alpha-app
reset; tl=$(mt "$SEC" alpha "$LK" lead 600 "$R" "$H"); eq "M8 rc" $? 0
eq "M8 /self" "$(ask "$SEC" "$tl" /api/machine-token/self; jq -r '[.p,.k,.r,.repo,.head]|join(" ")' "$REC/b4")" "200"$'\n'"alpha $LK lead $R $H"
no "lead, no repo and no head" "$SEC" alpha "$LK" lead 60
no "lead, no head" "$SEC" alpha "$LK" lead 60 "$R"
no "lead, a bad repo" "$SEC" alpha "$LK" lead 60 alpha-app "$H"
for h in "" "${H:1}" "${H}a" "${H^^}" "$H"$'\n' "$(printf 'b%.0s' {1..40})"; do no "lead, head [$h]" "$SEC" alpha "$LK" lead 60 "$R" "$h"; done
for k in BH-1 FXR-7-aaaaaaaa LR--aaaaaaaa LR-0-aaaaaaaa LR-7-aaaaaaa LR-7-aaaaaaaa-r1 xLR-7-aaaaaaaa; do no "lead, key [$k]" "$SEC" alpha "$k" lead 60 "$R" "$H"; done
for r in build lane; do no "$r with a head" "$SEC" alpha "$LK" "$r" 60 "$R" "$H"; done
lead_ready() { # lead_ready [args after the role] -> rc of mt_ready
  HARNESS_SECRET="$SEC" JOBS_URL=https://jobs.test WORKER_SECRET="$SEC" PATH="$T/fake:$PATH" \
    bash -c 'lib=$1; shift; . "$lib" || exit 9; mt_ready alpha LR-7-aaaaaaaa lead "$@"; echo $?' _ "$LIB" "$@" 2>/dev/null
}
reset; eq "M8 ready on the real worker" "$(lead_ready "$R" "$H")" 0; eq "M8 ready asked once" "$(calls)" 1
reset; eq "M8 ready with no head" "$(lead_ready "$R")" 1; eq "M8 ready with no head, no call" "$(calls)" 0
body() { jq -nc --arg repo "$1" --arg head "$2" '{p:"alpha",k:"LR-7-aaaaaaaa",r:"lead",repo:$repo,head:$head}'; }
reset; export STUB_BODY; STUB_BODY=$(body "$R" "$H"); eq "M8 the same claims" "$(lead_ready "$R" "$H")" 0
STUB_BODY=$(body Acme/beta-app "$H"); eq "M8 another repo" "$(lead_ready "$R" "$H")" 1
STUB_BODY=$(body "$R" "${H%a}c"); eq "M8 another head" "$(lead_ready "$R" "$H")" 1
STUB_BODY=$(jq -c 'del(.head)' <<<"$STUB_BODY"); eq "M8 no head in the answer" "$(lead_ready "$R" "$H")" 1
reset

echo "machine-token-mint: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
