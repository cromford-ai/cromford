#!/bin/bash
# hub-load: one real tick of bin/fly-pool.sh shows what a machine receives; the token lib is sourced on its own in L1 to L8
# tests/fly-machine-token.bh-11951-test.sh — a builder gets a one-project
# machine token and never the fleet bearer (BH-11972, BH-11951.1).
#
# The lib, bin/lib/builder-token.sh:
#   L1 bt_ttl: settings row, then env, then 43200; a bad value gives 43200; the
#      answer is at most 82800; the registry default is the code fallback.
#   L2 bt_mint: a token with p, k and r=build that the REAL worker accepts. It is
#      refused on another project. The life is the knob's.
#   L3 bt_mint fails: no token, a reason, and no secret in the reason.
#   L4 bt_apply: replaces the two lines, keeps the others, mode 600, read back.
#   L5 bt_apply refuses: no token, no file, a bearer, a line that stays.
#   L6 bt_app_token_ok: a real expiry only.
#   L7 bt_alert_once: one alert per project, kind and day.
#   L8 no argument of a child process holds the bearer or the token.
#
# The pool, one tick of the real bin/fly-pool.sh with the real bundler. The box
# still sends the bearer, a PAT and a MIGRATION_ line, as one that is not synced:
#   S1 push: global.env on the machine holds the machine token and the relay. The
#      worker takes that token for this project and not for another.
#   S2 pull: the same in the seed.
#   S3 the bearer, a PAT and MIGRATION_ are in no pushed file, no seed, no Fly
#      secret, no argument, no log and no alert.
#   X1 to X4 no machine: the mint, the probe, the env file, the App token. The job
#      stays queued, the temp dir goes, no cap slot is spent, one alert a day.
#   S4 a tick unsets an old HBUNDLE_G_HARNESS_SECRET, and pushes.
#
# The other launchers, each the real script (dph_fileset for the docker host):
#   D1 bin/fly-dispatch.sh pushes both tokens, job.json last. D2 no mint: the
#      machine is not started. D3, D4 a refusal after the claim gives it back.
#   D5 the active-job tick replaces the App token when it is due, and only with an
#      App token that dies later.
#   R1, R2 bin/fly-pool-rollout.sh. K1 to K3 bin/lib/docker-pool-host.sh.
# The machine:
#   B1 beat() of fly/builder-runner.sh gets through the relay of the real worker,
#      with and without bin/lib/curl-auth.sh. B2 so does the tailscale-failure beat
#      of fly/entrypoint.sh. No token is in an argument.
#
# curl is a stub on PATH. It gives the request to worker.fetch in node, with a
# node:sqlite D1. 0 network calls.
# Run from anywhere: HARNESS_TEST_SANDBOX=1 bash tests/fly-machine-token.bh-11951-test.sh
set -uo pipefail
. "$(dirname "$0")/lib/scratch.sh" || exit 1
DIR=$(cd "$(dirname "$0")/.." && pwd)
. "$DIR/tests/lib/worker-catalogs.sh" || exit 1
worker_catalogs "$DIR" || exit 1
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); }
bad() { FAIL=$((FAIL+1)); echo "FAIL: $1"; }
eq()  { [ "$2" = "$3" ] && ok || bad "$1: want [$3] got [$2]"; }
SEC=tok-fixture-11972-harness
JU=https://jobs.test
KNOB="$DIR/catalog/lanes.d/fly-pool.knobs.d/POOL_MACHINE_TOKEN_TTL_S.json"

mkdir -p "$T/fake" "$T/rec" "$T/h/bin" "$T/h/state" "$T/h/logs"
H="$T/h"
export REC="$T/rec" REPO_UNDER_TEST="$DIR"
[ -f "$DIR/bin/lib/builder-token.sh" ] && ok || bad "bin/lib/builder-token.sh is missing"
scratch_install_closure bin/lib/builder-token.sh "$H" >/dev/null || bad "the closure of builder-token.sh does not install"
printf '#!/bin/bash\nprintf "%%s\\n" "$*" >> "$REC/alerts"\n' > "$H/bin/alert-line.sh"; chmod +x "$H/bin/alert-line.sh"

# Every stub saves its own argv, then runs the real program.
for c in openssl jq od date grep sed mv chmod tr; do
  real=$(command -v "$c") || { echo "FAIL: $c is missing"; exit 1; }
  printf '#!/bin/bash\nprintf "%%s\\n" "$0" "$@" >> "$REC/argv"\nexec %q "$@"\n' "$real" > "$T/fake/$c"
done
cat > "$T/fake/curl" <<'FAKE'
#!/bin/bash
printf '%s\n' "$0" "$@" >> "$REC/argv"
echo x >> "$REC/calls"
w="" url=""
while [ $# -gt 0 ]; do
  case "$1" in
    -H) case "$2" in @*) cat "${2#@}" > "$REC/hdr" ;; esac; shift ;;
    -w) w=$2; shift ;;
    -X) export W_METHOD=$2; shift ;;
    -d) export W_BODY=$2; shift ;;
    -m|--connect-timeout) shift ;;
    http*) url=$1 ;;
  esac
  shift
done
[ -z "${STUB_RC:-}" ] || exit "$STUB_RC"
code=$(node "$REC/../worker.mjs" "$url" "$REC/hdr" "$REC/body"); cat "$REC/body"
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
const { W_METHOD: method = 'GET', W_BODY: body, WORKER_SECRET: HARNESS_SECRET } = process.env;
// The console, as the relay calls it.
globalThis.fetch = async (u, o) => { writeFileSync(`${out}.console`, `${u} ${o.body}\n`); return new Response('{"ok":true}'); };
const res = await worker.fetch(new Request(url, { method, body, headers: { authorization, 'content-type': 'application/json' } }), { DB, HARNESS_SECRET, CONSOLE_URL: 'https://console.test' });
writeFileSync(out, await res.text());
console.log(res.status);
JS
reset() { rm -f "$REC/calls" "$REC/hdr" "$REC/argv" "$REC/body" "$REC/alerts"; unset STUB_RC; }
calls() { local n=0; [ -f "$REC/calls" ] && n=$(wc -l < "$REC/calls"); echo $((n)); }
alerts() { local n=0; [ -f "$REC/alerts" ] && n=$(wc -l < "$REC/alerts"); echo $((n)); }
# ask <token> <path>: the real worker's status; the body goes to $REC/b4.
ask() {
  printf 'Authorization: Bearer %s\n' "$1" > "$REC/h4"
  WORKER_SECRET="$SEC" node "$T/worker.mjs" "$JU$2" "$REC/h4" "$REC/b4" 2>/dev/null
}
# rows [key value]...: the settings cache that lane_knob reads, fresh.
rows() {
  local v='{}'
  while [ $# -ge 2 ]; do v=$(jq -c --arg k "$1" --arg v "$2" '.[$k]=$v' <<<"$v"); shift 2; done
  scratch_rm "$H/state/lane-gate"
  jq -nc --argjson v "$v" --argjson n "$(date +%s)" '{fetched_at:$n,values:$v,seeded:{}}' > "$H/state/settings-cache.json"
}
# lib <script> [args]: run the script in a fresh shell under set -u, as a lane
# does, with the lib sourced. rc 9 = the lib did not source.
lib() {
  local s=$1; shift
  HARNESS="$H" LANE_REGISTRY="$DIR/catalog/lanes.json" HARNESS_SECRET="${S-$SEC}" JOBS_URL="${U-$JU}" WORKER_SECRET="$SEC" \
    PATH="$T/fake:$PATH" bash -c 'set -uo pipefail; . "$HARNESS/bin/lib/builder-token.sh" 2>/dev/null || exit 9
'"$s" _ "$@" 2>"$T/err"
}
claims() { local p=${1#hmt1.}; node -e 'process.stdout.write(Buffer.from(process.argv[1],"base64url").toString())' "${p%.*}"; }

# --- L1 ------------------------------------------------------------------------
G=lane.fly-pool.pool_machine_token_ttl_s; GP=lane.fly-pool.alpha.pool_machine_token_ttl_s
ttl() { lib 'bt_ttl "${1:-}"' "${1-alpha}"; }
rows; eq "L1 no row, no env" "$(ttl)" 43200
eq "L1 the registry default is the fallback" "$(jq -r '.default' "$KNOB" 2>/dev/null)" 43200
for c in 600:600 1:1 43200:43200 82800:82800 82801:82800 86400:82800 0:43200 86401:43200 99999999:43200 abc:43200 :43200 -5:43200 1.5:43200 0600:43200; do
  rows $G "${c%%:*}"; eq "L1 row [${c%%:*}]" "$(ttl)" "${c##*:}"
  rows; eq "L1 env [${c%%:*}]" "$(POOL_MACHINE_TOKEN_TTL_S="${c%%:*}" ttl)" "${c##*:}"
done
rows $G 600 $GP 700; eq "L1 the project row wins" "$(ttl)" 700
eq "L1 another project reads the lane row" "$(ttl beta)" 600
eq "L1 no project reads the lane row" "$(ttl '')" 600
eq "L1 no lane-gate.sh: the env" "$(mv "$H/bin/lib/lane-gate.sh" "$T/lg"; POOL_MACHINE_TOKEN_TTL_S=650 ttl; mv "$T/lg" "$H/bin/lib/lane-gate.sh")" 650
eq "L1 lane-gate.sh stays out of the caller" "$(lib 'bt_ttl alpha >/dev/null; declare -F lane_knob || echo none')" none

# --- L2 ------------------------------------------------------------------------
rows $GP 600; reset
tk=$(lib 'bt_mint alpha BH-1 || exit; printf %s "$BT_TOKEN"'); eq "L2 rc" $? 0
eq "L2 claims" "$(claims "$tk" | jq -c '[.p,.k,.r,(.exp-.iat)]' 2>/dev/null)" '["alpha","BH-1","build",600]'
eq "L2 the real worker takes it" "$(ask "$tk" /api/machine-token/self)" 200
eq "L2 own queue" "$(ask "$tk" '/api/queue?project=alpha')" 200
eq "L2 another project" "$(ask "$tk" '/api/queue?project=beta')" 403
eq "L2 one probe" "$(calls)" 1
# BH-12113: the repo of fleet.conf is in the token; this D1 has no registry row.
eq "L2 no fleet.conf: no repo claim" "$(claims "$tk" | jq -c 'has("repo")' 2>/dev/null)" false
printf '#!/bin/bash\n[ "$1/$2" = alpha/repo ] && echo Acme/alpha-app\n' > "$H/bin/fleet-conf.sh"; chmod +x "$H/bin/fleet-conf.sh"
tk=$(lib 'bt_mint alpha BH-1 || exit; printf %s "$BT_TOKEN"')
eq "L2 the repo claim" "$(claims "$tk" | jq -r '.repo' 2>/dev/null)" Acme/alpha-app
eq "L2 the worker takes its repo" "$(ask "$tk" '/api/pr-owners?repo=Acme/alpha-app')" 200
eq "L2 and no other repo" "$(ask "$tk" '/api/pr-owners?repo=Acme/beta-app')" 403
rm -f "$H/bin/fleet-conf.sh"
rows $G 86400; tk=$(lib 'bt_mint alpha BH-1; printf %s "$BT_TOKEN"')
eq "L2 a knob of 86400 mints 82800" "$(claims "$tk" | jq -c '.exp-.iat' 2>/dev/null)" 82800

# --- L3 ------------------------------------------------------------------------
rows
# no <label> <reason word>: the token is empty, rc 1, and the reason is clean.
no() {
  local o; o=$(lib "BT_TOKEN=stale-fixture; ${L3:-:}"'; bt_mint "${1-alpha}" "${2-BH-1}"; printf "%s|%s|%s" $? "$BT_TOKEN" "$BT_WHY"' ${A3[@]+"${A3[@]}"})
  case "$o" in "1||"*"$2"*) ok ;; *) bad "L3 $1: got [$o]" ;; esac
  case "$o" in *"$SEC"*|*hmt1.*|*jobs.test*) bad "L3 $1: the reason holds a value [$o]" ;; *) ok ;; esac
}
A3=()
U='' no "no JOBS_URL" JOBS_URL
S='' no "no secret" HARNESS_SECRET
reset; export STUB_RC=28; no "the worker does not answer" probe; unset STUB_RC
S=tok-fixture-other no "another secret (401)" probe
A3=("a b" BH-1); no "a bad project name" mint
A3=(alpha ""); no "no key" mint
A3=(); L3='unset HARNESS H' no "no root" root
mv "$H/bin/lib/machine-token.sh" "$T/mtlib"; no "no machine-token.sh" machine-token.sh; mv "$T/mtlib" "$H/bin/lib/machine-token.sh"

# --- L4 ------------------------------------------------------------------------
ENVF="$T/global.env"
env_file() { printf '%s\n' "$@" > "$ENVF"; chmod 644 "$ENVF"; }
reset
env_file A=1 "HARNESS_SECRET=$SEC" CONSOLE_URL=https://console.example.com "export HARNESS_SECRET=$SEC" "  export CONSOLE_URL=x" HARNESS_SECRET_NOTE=keep B='two words'
o=$(lib 'bt_mint alpha BH-1 && bt_apply "$1"; printf "%s " $?; printf %s "$BT_TOKEN"' "$ENVF"); eq "L4 rc" "${o%% *}" 0; tk=${o#* }
eq "L4 one secret line, the token" "$(grep -E 'HARNESS_SECRET=' "$ENVF")" "HARNESS_SECRET=$tk"
eq "L4 one console line, the relay" "$(grep -E 'CONSOLE_URL=' "$ENVF")" "CONSOLE_URL=$JU/api/machine-token/console"
eq "L4 the bearer is gone" "$(grep -cF -- "$SEC" "$ENVF")" 0
eq "L4 the other lines stay" "$(grep -vE '^(HARNESS_SECRET|CONSOLE_URL)=' "$ENVF" | paste -sd'|')" 'A=1|HARNESS_SECRET_NOTE=keep|B=two words'
eq "L4 mode" "$(stat -c %a "$ENVF")" 600
eq "L4 no other file" "$(find "$T" -maxdepth 1 -name 'global.env*' | wc -l | tr -d ' ')" 1
eq "L4 a shell that loads it" "$(env -i bash -c 'set -a; . "$1"; printf %s "$HARNESS_SECRET"' _ <(grep -v '^B=' "$ENVF"))" "$tk"
# --- L8 (on the argv that L4 recorded) --------------------------------------------
grep -q openssl "$REC/argv" 2>/dev/null && grep -q "$T/fake/curl" "$REC/argv" && ok || bad "L8 the stubs recorded nothing"
for v in "$SEC" hmt1.; do eq "L8 in argv: $v" "$(grep -cF -- "$v" "$REC/argv" 2>/dev/null || true)" 0; done
: > "$ENVF"; lib 'bt_mint alpha BH-1 && bt_apply "$1"' "$ENVF"; eq "L4 an empty file gets both lines" "$?:$(wc -l < "$ENVF" | tr -d ' ')" 0:2
printf 'A=1' > "$ENVF"; lib 'bt_mint alpha BH-1 && bt_apply "$1"' "$ENVF"; eq "L4 no newline at the end" "$?:$(head -n 1 "$ENVF")" 0:A=1

# --- L5 ------------------------------------------------------------------------
refuse() { # refuse <label> <script>
  env_file A=1 "HARNESS_SECRET=$SEC"
  lib "$2" "$ENVF" >/dev/null; eq "L5 $1" $? 1
}
refuse "no token yet" 'bt_apply "$1"'
eq "L5 no token: the file is as it was" "$(paste -sd'|' "$ENVF")" "A=1|HARNESS_SECRET=$SEC"
refuse "a token that is the bearer" 'BT_TOKEN=$HARNESS_SECRET; bt_apply "$1"'
refuse "a token with a second line" 'BT_TOKEN="hmt1.fixture.b
MIGRATION_TOKEN=x"; bt_apply "$1"'
refuse "no JOBS_URL" 'BT_TOKEN=hmt1.fixture.b; JOBS_URL=; bt_apply "$1"'
refuse "a JOBS_URL that a shell would run" 'BT_TOKEN=hmt1.fixture.b; JOBS_URL="https://jobs.test/\$(id)"; bt_apply "$1"'
refuse "no file" 'BT_TOKEN=hmt1.fixture.b; bt_apply "$1.none"'
eq "L5 no file: none is made" "$(find "$T" -maxdepth 1 -name 'global.env.*' | wc -l | tr -d ' ')" 0
refuse "no argument" 'BT_TOKEN=hmt1.fixture.b; bt_apply'
# The write fails in silence: the read back sees the old line.
refuse "the read back finds the bearer" 'mv() { :; }; BT_TOKEN=hmt1.fixture.b; bt_apply "$1"'

# --- L6 ------------------------------------------------------------------------
for x in 2026-10-06T09:00:00Z 2026-10-06T09:00:00+00:00; do lib 'bt_app_token_ok "$1"' "$x"; eq "L6 [$x]" $? 0; done
for x in "" "?" null never 0 5 today 2026-10-06 2026-99-99T09:00:00Z "2026-10-06T09:00:00Z x"; do lib 'bt_app_token_ok "$1"' "$x"; eq "L6 [$x]" $? 1; done
for x in ghp_ gho_ ghu_ github_pat_; do lib 'bt_app_token_ok 2026-10-06T09:00:00Z "$1"' "${x}fixture"; eq "L6 a person's token, $x" $? 1; done
lib 'bt_app_token_ok 2026-10-06T09:00:00Z ghs_fixture'; eq "L6 an App token" $? 0
lib 'bt_app_token_ok'; eq "L6 no argument" $? 1

# --- L7 ------------------------------------------------------------------------
al() { BT_TODAY="${DAY:-20261229}" lib 'bt_alert_once "$@"; echo $?' "$@"; }
reset
eq "L7 first" "$(al alpha machine-token 'text one')" 0; eq "L7 second" "$(al alpha machine-token 'text two')" 1; eq "L7 one line" "$(alerts)" 1
grep -qE -- '^--id builder-token-machine-token-alpha-[^ ]+ --project alpha text one$' "$REC/alerts" && ok || bad "L7 the line: $(cat "$REC/alerts" 2>/dev/null)"
eq "L7 another project" "$(al beta machine-token t)" 0; eq "L7 another kind" "$(al alpha machine t warn)" 0; eq "L7 three lines" "$(alerts)" 3
grep -q -- '--severity warn' "$REC/alerts" && ok || bad "L7 the severity is not passed on"
eq "L7 the next day" "$(DAY=20261230 al alpha machine t)" 0
eq "L7 the other kind keeps its mark" "$(al alpha machine-token t)" 1
eq "L7 the old mark is gone" "$(find "$H/state/builder-token" -name '*alpha*' | wc -l | tr -d ' ')" 2
eq "L7 no flags file" "$(find "$H" -path '*/flags/*' | wc -l | tr -d ' ')" 0
reset
eq "L7 8 at once, one alert" "$(BT_TODAY=20261231 lib 'for i in 1 2 3 4 5 6 7 8; do bt_alert_once alpha race t & done; wait'; alerts)" 1
scratch_rm "$H/state/builder-token"; : > "$H/state/builder-token"; eq "L7 no mark can be written" "$(al alpha machine-token t)" 2; rm -f "$H/state/builder-token"

# --- the pool -------------------------------------------------------------------
# One template hub; each case ticks its own copy, so the cases run side by side.
PAT=ghp_fixtureboxpat; TPL="$T/tpl"; FB="$T/fb"; HUBS="$T/hubs"
mkdir -p "$TPL"/{bin/lib,logs,flags,locks,env,fly,builds} "$TPL"/state/{fly,fly-pool,build-queue,remote-results,pool}/{alpha,beta} "$FB" "$HUBS"
for f in bin/fly-pool.sh bin/fly-envbundle.sh bin/jobs-client.sh bin/fly-dispatch.sh bin/fly-pool-rollout.sh bin/lib/docker-pool-host.sh; do
  scratch_install_closure "$f" "$TPL" >/dev/null || bad "S0 the closure of $f does not install"
done
cp "$DIR/bin/result-prefix-ok.sh" "$DIR/bin/fleet-conf.sh" "$TPL/bin/"
for p in alpha beta; do
  printf '%s example-org/%s - - 0 boxa 192.0.2.9\n' "$p" "$p" >> "$TPL/fleet.conf"
  printf 'FLY_API_TOKEN_%s=tok-fixture-fly\n' "${p^^}" >> "$TPL/env/fly.env"
  printf '3\n' > "$TPL/flags/fly-pool-$p"; printf 'pool-%s\n' "$p" > "$TPL/flags/fly-pool-app-$p"
  printf '{"app":"pool-%s"}\n' "$p" > "$TPL/state/fly/$p.json"
  printf 'registry.fly.io/pool-%s:deploy-01\n' "$p" > "$TPL/state/fly/$p.image"
  jq -nc '{ticket_id:"1",key:"BH-1",attempt:1,deferrals:0,deaths:0,enqueued_at:"2026-10-19T00:00:00Z"}' > "$TPL/state/build-queue/$p/BH-1.json"
done
printf 'GH_APP_ID=1\n' > "$TPL/env/github-app.env"; printf '# none\n' > "$TPL/env/global.env"
printf '#!/bin/bash\nexit 0\n' > "$TPL/bin/beat.sh"
printf '#!/bin/bash\nprintf "%%s\\n" "$*" >> "$HARNESS/alerts"\n' > "$TPL/bin/alert-line.sh"
cat > "$TPL/bin/gh-token.sh" <<'GT'
#!/bin/bash
case " $* " in
  *" --installation-id "*) echo 4242 ;;
  *" --expires-at "*) echo "${G_EXP-2099-01-01T00:00:00Z}" ;;
  *) echo "${G_TOK-ghs_fixtureapp}" ;;
esac
GT
printf '#!/bin/bash\nshift; exec "$@"\n' > "$FB/timeout"
printf '#!/bin/bash\nexit 0\n' > "$FB/sleep"; cp "$FB/sleep" "$FB/flock"
printf '#!/bin/bash\nd=$(%q "$@") || exit 1; echo "$d" >> "$HARNESS/tmpdirs"; echo "$d"\n' "$(command -v mktemp)" > "$FB/mktemp"
printf '#!/bin/bash\nexit 1\n' > "$FB/scp"
cat > "$FB/ssh" <<EOF
#!/bin/bash
case "\$*" in *build-queue*|*"touch "*) exit 0 ;; esac
printf '===GLOBAL===\nCLAUDE_CODE_OAUTH_TOKEN=fixture-claude\nHARNESS_SECRET=$SEC\nCONSOLE_URL=https://console.example.com\nGH_TOKEN=$PAT\n'
printf '===PROJECT===\nQA_NOTE=kept\nMIGRATION_TOKEN=fixture-migration\n'
EOF
# The probe goes to the real worker; every other call of the hub finds no row.
cat > "$FB/curl" <<EOF
#!/bin/bash
printf '%s\n' "\$@" >> "\$HARNESS/argv"
a=(); self=0
for x in "\$@"; do case "\$x" in http*/api/machine-token/self*) x="$JU/api\${x#*/api}"; self=1 ;; esac; a+=("\$x"); done
# REC is set here: bin/fly-pool.sh has a variable of that name.
[ "\$self" = 1 ] && REC="\$HARNESS/rec" exec bash "$T/fake/curl" "\${a[@]}"
printf '{}\n404\n'
EOF
cat > "$FB/gh" <<'GH'
#!/bin/bash
printf '%s\n' "$@" >> "$HARNESS/argv"
case "$*" in
  *--paginate*) echo '[]' ;;
  *-i*pulls*) printf 'HTTP/1.1 200 OK\n\n[]\n' ;;
  *-i*git/ref*|*-i*branches*) printf 'HTTP/1.1 404 Not Found\n\n{}\n' ;;
  *-i*) printf 'HTTP/1.1 200 OK\n\n{"full_name":"x"}\n' ;;
  *issues/1*) echo '{"state":"open","labels":[{"name":"ai-build"}],"title":"","body":""}' ;;
esac
GH
# fly: the calls go to argv. A pushed file lands in push/, a seed file in seed/ and
# an imported secret in secrets/.
cat > "$FB/fly" <<'FLY'
#!/bin/bash
printf '%s\n' "fly $*" >> "$HARNESS/fly.txt"
C=$(printf '%s' "$*" | tr -d '\\')
case "$*" in
  *"secrets list"*) printf '[{"Name":"%s"},{"Name":"HBUNDLE_SYNCED_AT"}]\n' "${F_LISTED:-HBUNDLE_G_IS_SANDBOX}" ;;
  *"secrets import"*) mkdir -p "$HARNESS/secrets"; while IFS= read -r l; do [ -z "$l" ] || printf '%s' "${l#*=}" > "$HARNESS/secrets/${l%%=*}"; done ;;
  *"machine status"*) echo "State: started" ;;
  *"machines list"*) if [ -n "${F_ROLL:-}" ]; then echo '[{"id":"1234567890abcd","state":"started"}]'; else echo '[]'; fi ;;
  # The dispatcher puts a file under a stage name, then moves it.
  *"sftp put"*/.stage.*)
    [ -z "${F_PUTFAIL:-}" ] || exit 1
    mkdir -p "$HARNESS/stage"; cp "${@: -2:1}" "$HARNESS/stage/$(basename "${@: -1}")" ;;
  *"ssh console"*)
    case "$C" in
      *"cat /run/harness/RESULT"*) [ -z "${F_ROLL:-}" ] || echo "SMOKE_OK fixture" ;;
      *"/run/harness/RESULT"*) echo no ;;
      *"wc -c"*) echo 42 ;;
      *harness/heartbeat*) echo 5 ;;
      *"mv -f "*)
        read -r a b < <(sed "s/.*mv -f '\([^']*\)' '\([^']*\)'.*/\1 \2/" <<<"$C")
        mkdir -p "$HARNESS/push$(dirname "$b")"; mv -f "$HARNESS/stage/$(basename "$a")" "$HARNESS/push$b"; echo "$b" >> "$HARNESS/order" ;;
    esac
    f=$(sed -n 's/.*echo \([A-Za-z0-9+/=]*\) | base64 -d > \([^ ]*\) .*/\2/p' <<<"$C")
    if [ -n "$f" ]; then
      mkdir -p "$HARNESS/push$(dirname "$f")"
      sed -n 's/.*echo \([A-Za-z0-9+/=]*\) | base64 -d > .*/\1/p' <<<"$C" | base64 -d > "$HARNESS/push$f"
    fi ;;
  *"machine run"*)
    for a in "$@"; do case "$a" in /run/*=/*) mkdir -p "$HARNESS/seed$(dirname "${a%%=*}")"; cp "${a#*=}" "$HARNESS/seed${a%%=*}" ;; esac; done
    echo 'Machine ID: 1234567890abcd' ;;
esac
exit 0
FLY
cp "$FB/fly" "$FB/flyctl"
printf '#!/bin/bash\necho "$2" >> "$HARNESS/api"\n[ "$2" = start ] && echo started || echo "${F_ST:-started}"\n' > "$TPL/bin/fly-api.sh"
printf '#!/bin/bash\nexit 0\n' > "$TPL/bin/fly-sync-harness.sh"
printf '#!/bin/bash\nr=registry.fly.io/builder-$1:deployment-02; echo "image: $r"; echo "$r" > "$HARNESS/state/fly/$1.image"\n' > "$TPL/bin/fly-image-build.sh"
chmod +x "$FB"/* "$TPL/bin/"*.sh
mkdir -p "$T/co/bin" "$T/co/fly"; echo x > "$T/co/bin/x"
printf '#!/bin/bash\n' > "$T/co/fly/builder-runner.sh"; chmod +x "$T/co/fly/builder-runner.sh"
git -C "$T/co" init -q && git -C "$T/co" add -A && git -C "$T/co" -c user.email=t@t -c user.name=t commit -qm fixture || bad "S0 the checkout fixture"
newhub() { cp -a "$TPL" "$HUBS/$1"; cp -a "$T/co" "$HUBS/$1-checkout"; mkdir -p "$HUBS/$1/rec"; ln -sf "$T/worker.mjs" "$HUBS/$1/worker.mjs"; }
# ptick <hub> <project> [VAR=val]...: one tick of the pool.
ptick() { local h=$1 p=$2; shift 2; on "$h" "$@" bash "$DIR/bin/fly-pool.sh" "$p"; }
# on <hub> [VAR=val]... <command>: run it as a lane of that hub does.
on() {
  local h="$HUBS/$1"; shift
  env PATH="$FB:$PATH" HARNESS="$h" FLEET_CONF="$h/fleet.conf" FLY_BIN_DIR="$FB" HARNESS_ENV_DIR="$h/env" \
    HARNESS_SECRET="$SEC" JOBS_URL="$JU" WORKER_SECRET="$SEC" JOBS_BOX=hub JOBS_RETRIES=0 \
    POOL_MACHINE_PULL=0 BT_TODAY=20261229 "$@" > "$h/out" 2>&1
}
val() { sed -n "s/^$2=//p" "$1" 2>/dev/null; }
# good <label> <hub> <file>: the file that the machine loads.
good() { eq "$1 one machine" "$(grep -c 'machine run' "$HUBS/$2/fly.txt" 2>/dev/null)" 1; creds "$@"; }
# creds <label> <hub> <file> [key] [GitHub token]
creds() {
  local h="$HUBS/$2" t; t=$(val "$3" HARNESS_SECRET)
  eq "$1 claims" "$(claims "$t" 2>/dev/null | jq -c '[.p,.k,.r]' 2>/dev/null)" "[\"alpha\",\"${4:-BH-1}\",\"build\"]"
  eq "$1 the relay" "$(val "$3" CONSOLE_URL)" "$JU/api/machine-token/console"
  eq "$1 the App token" "$(val "$3" GH_TOKEN)" "${5-ghs_fixtureapp}"
  eq "$1 the token is in no argument" "$(cat "$h/argv" "$h/fly.txt" 2>/dev/null | grep -vE 'base64 -d' | grep -cE 'hmt1\.|ghs_fixture')" 0
  eq "$1 the worker takes it" "$(ask "$t" '/api/queue?project=alpha'):$(ask "$t" '/api/queue?project=beta')" 200:403
  clean "$1" "$h"
}
# clean <label> <hub dir>: S3. The fixtures that hold the values are the ssh stub
# and this shell, so every file of the hub is in scope but one: the raw extract
# that the hub keeps for a box that is down (BH-9889). It is mode 600, it stays on
# the hub, and the bundler filters it on the way out.
clean() {
  local v
  for v in "$SEC" "$PAT" fixture-migration; do
    eq "$1 holds [${v:0:12}]" "$(grep -rlF --exclude-dir=bundle-cache -- "$v" "$2" 2>/dev/null | sed "s|^$2/||" | paste -sd' ')" ""
  done
}
# refused <label> <hub> <reason> <alert kind>
refused() {
  local h="$HUBS/$2" d left=0
  eq "$1 no machine" "$(grep -c 'machine run' "$h/fly.txt" 2>/dev/null)" "$( [ -e "$h/fly.txt" ] && echo 0)"
  [ -f "$h/state/build-queue/alpha/BH-1.json" ] && ok || bad "$1 the job must stay queued"
  [ ! -s "$h/state/pool/alpha/BH-1.spawns" ] && ok || bad "$1 a cap slot was spent"
  while IFS= read -r d; do case "$d" in /dev/shm/pool.*) [ -e "$d" ] && left=1 ;; esac; done < <(cat "$h/tmpdirs" 2>/dev/null)
  eq "$1 the temp dir is gone" "$left" 0
  grep -qF -- "BH-1: $3" "$h/logs/fly-pool.log" && ok || bad "$1 the reason [$3]: $(cat "$h/logs/fly-pool.log")"
  eq "$1 alerts" "$(grep -c -- "--id builder-token-$4-alpha-" "$h/alerts" 2>/dev/null)" 1
  clean "$1" "$h"
}
# x <hub> [VAR=val]...: a case that must be refused, two ticks on one day.
x() { newhub "$1"; ptick "$1" alpha "${@:2}"; ptick "$1" alpha "${@:2}"; }
newhub push; newhub pull; newhub sweep; newhub unarmed; rm -f "$HUBS/unarmed/env/github-app.env"
ptick push alpha &
ptick pull alpha POOL_MACHINE_PULL=1 &
ptick sweep alpha POOL_MACHINE_PULL=1 F_LISTED=HBUNDLE_G_HARNESS_SECRET &
newhub nolib; rm -f "$HUBS/nolib/bin/lib/builder-token.sh"
ptick nolib alpha &
{ ptick unarmed alpha; ptick unarmed alpha; } &
x mint HARNESS_SECRET= &
{ x probe WORKER_SECRET=tok-fixture-other; ptick probe beta WORKER_SECRET=tok-fixture-other; } &
wait
x apply "JOBS_URL=$JU/a~b" &
x notoken G_TOK= &
x noexpiry G_EXP= &
x pat G_TOK=ghp_fixturemint &
wait

# --- the dispatcher, the rollout and the docker host ------------------------------
# dhub <hub>: alpha has one persistent builder and is not on the pool.
dhub() { newhub "$1"; rm -f "$HUBS/$1/flags/"*; : > "$HUBS/$1/flags/builder-fly-alpha"; }
dtick() { on "$@" bash "$DIR/bin/fly-dispatch.sh"; }
# dx <hub> [VAR=val]...: two ticks that must be refused.
dx() { dhub "$1"; dtick "$@"; dtick "$@"; }
rhub() { newhub "$1"; rm -f "$HUBS/$1/flags/"*; printf 'FLY_ORG=testorg\n' >> "$HUBS/$1/env/fly.env"; }
roll() { on "$@" F_ROLL=1 HARNESS_CHECKOUT="$T/co" FLYCTL_DIR="$FB" bash "$DIR/bin/fly-pool-rollout.sh" alpha; echo $? > "$HUBS/$1/rc"; }
dock() {
  newhub "$1"
  on "$@" DPH_CHECKOUT_DEFAULT="$T/co" bash -c 'set -uo pipefail; . "$HARNESS/bin/lib/docker-pool-host.sh"; dph_fileset alpha BH-1 "$HARNESS/work" dk-1; echo $? > "$HARNESS/rc"'
}
NEAR=$(date -u -d '+10 minutes' +%Y-%m-%dT%H:%M:%SZ)
{
  dhub disp; dtick disp G_EXP="$NEAR"
  cp -a "$HUBS/disp" "$HUBS/disp-first"
  # The old expiry again (gh-token.sh gave the token it had), a PAT, a push that fails.
  dtick disp G_EXP="$NEAR" G_TOK=ghs_fixturesame; dtick disp G_TOK=ghp_fixturemint; dtick disp G_TOK=ghs_fixturelost F_PUTFAIL=1
  cp "$HUBS/disp/push/run/harness-env/gh-token" "$HUBS/disp/kept"
  dtick disp G_TOK=ghs_fixturenew
  # Not due now: no push.
  dtick disp G_TOK=ghs_fixturethird
} &
dx dmint HARNESS_SECRET= F_ST=stopped &
dx dpat G_TOK=ghp_fixturemint &
dx dnoexp G_EXP= &
dx dapply "JOBS_URL=$JU/a~b" &
{ dhub dnolib; rm -f "$HUBS/dnolib/bin/lib/builder-token.sh"; dtick dnolib; } &
wait
{ rhub roll; roll roll; } &
{ rhub rmint; roll rmint HARNESS_SECRET=; roll rmint HARNESS_SECRET=; } &
{ rhub rapply; roll rapply "JOBS_URL=$JU/a~b"; } &
dock dock &
dock kmint HARNESS_SECRET= &
dock kpat G_TOK=ghp_fixturemint &
dock knoexp G_EXP= &
wait

good "S1 push" push "$HUBS/push/push/run/harness-env/global.env"
eq "S1 the project file" "$(cat "$HUBS/push/push/run/harness-env/alpha.env" 2>/dev/null | paste -sd'|')" 'QA_NOTE=kept|REPO_SLUG=example-org/alpha'
eq "S1 the job left the queue" "$(ls "$HUBS/push/state/build-queue/alpha")" ""
eq "S1 no alert of this lib" "$(grep -c 'builder-token-' "$HUBS/push/alerts" 2>/dev/null)" "$( [ -e "$HUBS/push/alerts" ] && echo 0)"
grep -q 'spawned 1234567890abcd for BH-1 (pull' "$HUBS/pull/logs/fly-pool.log" && ok || bad "S2 the pull path: $(cat "$HUBS/pull/logs/fly-pool.log")"
# The secret-backed part of the seed is one tar file, in base64.
mkdir -p "$HUBS/pull/untar"
for f in "$HUBS/pull/secrets/"SEED_*; do base64 -d < "$f" | tar -xz -C "$HUBS/pull/untar" 2>/dev/null; done
good "S2 pull" pull "$HUBS/pull/untar/run/harness-env/global.override.env"
eq "S2 the token is in no --file-local file" "$(grep -rlF hmt1. "$HUBS/pull/seed" 2>/dev/null)" ""
eq "S2 the token is in no argument" "$(grep -c 'hmt1\.' "$HUBS/pull/fly.txt")" 0

refused "X1 no mint" mint "no machine token (HARNESS_SECRET is empty)" machine-token
eq "X1 no lib: no machine" "$(grep -c 'machine run' "$HUBS/nolib/fly.txt" 2>/dev/null)" "$( [ -e "$HUBS/nolib/fly.txt" ] && echo 0)"
grep -q 'BH-1: no machine token (bin/lib/builder-token.sh is missing)' "$HUBS/nolib/logs/fly-pool.log" && [ -f "$HUBS/nolib/state/build-queue/alpha/BH-1.json" ] \
  && ok || bad "X1 no lib: the reason and the queued job: $(cat "$HUBS/nolib/logs/fly-pool.log")"
refused "X2 no probe" probe "no machine token (the jobs worker did not accept the probe of the machine token)" machine-token
eq "X2 another project has its own alert" "$(grep -c -- '--id builder-token-machine-token-beta-' "$HUBS/probe/alerts")" 1
eq "X2 no temp dir was made" "$(grep -c '^/dev/shm/pool\.' "$HUBS/probe/tmpdirs" 2>/dev/null)" "$( [ -e "$HUBS/probe/tmpdirs" ] && echo 0)"
refused "X3 the env file" apply "the machine token did not land in the env file" builder-credential
refused "X4 no App token" notoken "no App token for example-org/alpha" builder-credential
refused "X4 no expiry" noexpiry "the GitHub token for example-org/alpha is not an App token (expiry none)" builder-credential
refused "X4 a PAT with an expiry" pat "the GitHub token for example-org/alpha is not an App token" builder-credential
refused "X4 not armed" unarmed "this hub is not armed for App tokens" builder-credential

eq "S4 one unset" "$(grep -c 'secrets unset --stage -a pool-alpha HBUNDLE_G_HARNESS_SECRET$' "$HUBS/sweep/fly.txt")" 1
grep -q 'push path (the pool-alpha secrets still held HBUNDLE_G_HARNESS_SECRET' "$HUBS/sweep/logs/fly-pool.log" && ok || bad "S4 the reason: $(cat "$HUBS/sweep/logs/fly-pool.log")"
good "S4 push" sweep "$HUBS/sweep/push/run/harness-env/global.env"

PE="$HUBS/disp-first/push/run"
creds "D1 dispatch" disp-first "$PE/harness-env/global.env"
eq "D1 the live token file" "$(cat "$PE/harness-env/gh-token" 2>/dev/null)" ghs_fixtureapp
eq "D1 the project file" "$(paste -sd'|' "$PE/harness-env/alpha.env" 2>/dev/null)" 'QA_NOTE=kept|REPO_SLUG=example-org/alpha'
eq "D1 the job goes last" "$(tail -n 1 "$HUBS/disp-first/order" 2>/dev/null)" /run/harness/job.json
eq "D1 the job is active" "$(jq -r '.key' "$HUBS/disp-first/state/fly/alpha-active.json" 2>/dev/null)" BH-1
eq "D1 the temp dir is gone" "$(for d in $(grep '^/dev/shm/flyenv\.' "$HUBS/disp-first/tmpdirs"); do ls -d "$d" 2>/dev/null; done)" ""
grep -q '^/dev/shm/flyenv\.' "$HUBS/disp-first/tmpdirs" 2>/dev/null && ok || bad "D1 the temp dir was not in /dev/shm"
# drefused <label> <hub> <reason> <alert kind>
drefused() {
  local h="$HUBS/$2" d left=0
  eq "$1 nothing is pushed" "$(find "$h/push" -type f 2>/dev/null)" ""
  [ -f "$h/state/build-queue/alpha/BH-1.json" ] && [ ! -e "$h/state/fly/alpha-active.json" ] && ok || bad "$1 the job must be back in the queue"
  while IFS= read -r d; do case "$d" in /dev/shm/flyenv.*) [ -e "$d" ] && left=1 ;; esac; done < <(cat "$h/tmpdirs" 2>/dev/null)
  eq "$1 the temp dir is gone" "$left" 0
  grep -qF -- "BH-1: $3" "$h/logs/fly-dispatch.log" && ok || bad "$1 the reason [$3]: $(cat "$h/logs/fly-dispatch.log" "$h/out")"
  eq "$1 alerts" "$(grep -c -- "--id builder-token-$4-alpha-" "$h/alerts" 2>/dev/null)" 1
  clean "$1" "$h"
}
drefused "D2 no mint" dmint "no machine token (HARNESS_SECRET is empty)" machine-token
eq "D2 the machine is not started" "$(grep -c start "$HUBS/dmint/api" 2>/dev/null)" 0
eq "D2 no bundle was built" "$(grep -c '^/dev/shm/flyenv' "$HUBS/dmint/tmpdirs" 2>/dev/null)" "$( [ -e "$HUBS/dmint/tmpdirs" ] && echo 0)"
grep -q 'BH-1: no machine token (bin/lib/builder-token.sh is missing)' "$HUBS/dnolib/logs/fly-dispatch.log" && [ ! -e "$HUBS/dnolib/push" ] \
  && ok || bad "D2 no lib: $(cat "$HUBS/dnolib/logs/fly-dispatch.log")"
drefused "D3 a PAT" dpat "the GitHub token for example-org/alpha is not an App token" builder-credential
drefused "D3 no expiry" dnoexp "the GitHub token for example-org/alpha is not an App token (expiry none)" builder-credential
drefused "D4 the env file" dapply "the machine token did not land in the env file" builder-credential
L="$HUBS/disp/logs/fly-dispatch.log"
eq "D5 the old token stays" "$(cat "$HUBS/disp/kept" 2>/dev/null)" ghs_fixtureapp
eq "D5 no fresher token: one line a tick" "$(grep -c 'no fresher App token' "$L")" 2
eq "D5 a push that fails: one line" "$(grep -c 'could not push the refreshed App token' "$L")" 1
eq "D5 the new token" "$(cat "$HUBS/disp/push/run/harness-env/gh-token" 2>/dev/null)" ghs_fixturenew
eq "D5 the new expiry is on the record" "$(jq -r '.key+" "+.gh_token_expires_at' "$HUBS/disp/state/fly/alpha-active.json" 2>/dev/null)" "BH-1 2099-01-01T00:00:00Z"
eq "D5 one refresh" "$(grep -c 'refreshed the App token' "$L")" 1
eq "D5 no token in the log" "$(grep -cE 'gh[ps]_fixture' "$L")" 0

good "R1 rollout" roll "$HUBS/roll/push/run/harness-env/global.env" SMOKE ""
eq "R1 rc" "$(cat "$HUBS/roll/rc")" 0
[ -e "$HUBS/roll/flags/fly-pool-alpha" ] && ok || bad "R1 the pool is not on: $(cat "$HUBS/roll/logs/fly-pool-rollout.log")"
eq "R2 no mint: rc" "$(cat "$HUBS/rmint/rc")" 1
eq "R2 no mint: no smoke machine" "$(grep -c 'machine run' "$HUBS/rmint/fly.txt")" 0
eq "R2 no mint: the image pointer goes back" "$(cat "$HUBS/rmint/state/fly/alpha.image")" registry.fly.io/pool-alpha:deploy-01
eq "R2 no mint: one alert in two passes" "$(grep -c -- '--id builder-token-machine-token-alpha-' "$HUBS/rmint/alerts" 2>/dev/null)" 1
grep -q 'no machine token (HARNESS_SECRET is empty)' "$HUBS/rmint/logs/fly-pool-rollout.log" && [ ! -e "$HUBS/rmint/flags/fly-pool-alpha" ] \
  && ok || bad "R2 no mint: the reason, and the pool stays off: $(cat "$HUBS/rmint/logs/fly-pool-rollout.log")"
grep -q 'step=machine-token' "$HUBS/rapply/logs/fly-pool-rollout.log" && [ "$(cat "$HUBS/rapply/rc")" = 1 ] && [ ! -e "$HUBS/rapply/push/run/harness-env/global.env" ] \
  && ok || bad "R2 the env file: $(cat "$HUBS/rapply/logs/fly-pool-rollout.log")"
clean "R2 no mint" "$HUBS/rmint"; clean "R2 the env file" "$HUBS/rapply"

eq "K1 rc" "$(cat "$HUBS/dock/rc")" 0
creds "K1 docker" dock "$HUBS/dock/work/env/global.env"
# krefused <hub> <reason> <alert kind>
krefused() {
  eq "K $1 rc" "$(cat "$HUBS/$1/rc")" 1
  grep -qF -- "$2" "$HUBS/$1/out" && ok || bad "K $1 the reason [$2]: $(cat "$HUBS/$1/out")"
  eq "K $1 one alert" "$(grep -c -- "--id builder-token-$3-alpha-" "$HUBS/$1/alerts" 2>/dev/null)" 1
  clean "K $1" "$HUBS/$1"
}
krefused kmint "no machine token (HARNESS_SECRET is empty)" machine-token
eq "K2 no mint: no bundle" "$(find "$HUBS/kmint/work" -type f 2>/dev/null)" ""
krefused kpat "is not an App token" builder-credential
krefused knoexp "is not an App token (expiry none)" builder-credential

# --- the machine ------------------------------------------------------------------
rows; tk=$(lib 'bt_mint alpha BH-1; printf %s "$BT_TOKEN"')
# on_machine <harness root> <script>: runs it with what bt_apply writes.
on_machine() {
  reset; rm -f "$REC/body.console"
  env PATH="$T/fake:$PATH" WORKER_SECRET="$SEC" HARNESS_SECRET="$tk" CONSOLE_URL="$JU/api/machine-token/console" HARNESS="$1" bash -c 'set -uo pipefail
'"$2" > "$T/out" 2>&1
}
BEAT=$(sed -n '/^# --- console beat/,/^# --- model prices/p' "$DIR/fly/builder-runner.sh")
B='{"kind":"build","project":"alpha","ticket_key":"BH-1","stage":"builder_start"}'
for root in "$H" "$T/none"; do
  on_machine "$root" "$BEAT
beat '$B'"
  eq "B1 the console gets the beat ($(basename "$root"))" "$(cat "$REC/body.console" 2>/dev/null)" "https://console.test/api/beat $B"
  eq "B1 no token in argv ($(basename "$root"))" "$(calls):$(grep -c 'hmt1\.' "$REC/argv")" 1:0
done
TSUP=$(sed -n '/^if tailscale up /,/^fi$/p' "$DIR/fly/entrypoint.sh")
on_machine "$T/none" 'log() { :; }; tailscale() { return 1; }; TS_UP_ARGS=(x); PROJECT=alpha; HOST="builder-alpha"
'"$TSUP"; eq "B2 it exits 1" $? 1
eq "B2 the console gets the alert" "$(cut -d' ' -f2- "$REC/body.console" 2>/dev/null | jq -c '[.kind,.project,.host,.detail]' 2>/dev/null)" '["fleet_alert","alpha","builder-alpha","tailscale up failed on builder alpha"]'
eq "B2 no token in argv" "$(calls):$(grep -c 'hmt1\.' "$REC/argv")" 1:0

echo "fly-machine-token: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
