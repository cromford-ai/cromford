#!/bin/bash
# hub-load: real ticks of bin/fly-pool.sh show which token each kind of row receives; bt_mint is sourced on its own in B1 to B3
# tests/fly-lead-token.bh-12116-test.sh — the machine of a lead-review row gets
# a token of role lead for that one review, and every other machine gets role
# build (BH-12116).
#
# The lib, bt_mint of bin/lib/builder-token.sh:
#   B1 an LR- key gives role lead with the repo and the full head.
#   B2 an LR- key with no head, a bad head, the head of another key or no repo
#      gives rc 1, a reason and no token. It never gives a build token.
#   B3 every other key gives role build and no head, also when a head is given.
# The pool, ticks of the real bin/fly-pool.sh:
#   E1 the token on the machine of an LR- row names the review of that row. With
#      the environment of that machine, the functions that bin/lead-review.sh calls
#      open the job, claim the request, beat, and post the report and the result.
#      The same works from /start, when no person asked. The machine of a ticket
#      row, and a review of another PR, are refused and change no row.
#   E2 a ticket row and an FXR- row get role build.
#   E3 an LR- job file with no valid head: no machine, the job stays queued, one
#      alert a day that names the reviews and not the builders.
#   E4 a worker that refuses role lead: no review machine, and the ticket row of
#      the same tick starts.
#   E5 no reuse across roles: a machine that ran an LR- row is destroyed and the
#      next ticket row gets a new machine with role build. An LR- or FXR- row is
#      not given to a used machine; it gets a new one with its own token.
#
# curl is a stub on PATH. It gives the token probe and every call of a review to
# worker.fetch in node, with a node:sqlite D1 (one file per review). fly, gh, ssh and scp are stubs. 0 network calls. A failure
# names claims, never a token.
# Run from anywhere: HARNESS_TEST_SANDBOX=1 bash tests/fly-lead-token.bh-12116-test.sh
set -uo pipefail
. "$(dirname "$0")/lib/scratch.sh" || exit 1
DIR=$(cd "$(dirname "$0")/.." && pwd)
. "$DIR/tests/lib/worker-catalogs.sh" || exit 1
worker_catalogs "$DIR" || exit 1
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); }
bad() { FAIL=$((FAIL+1)); echo "FAIL: $1"; }
eq()  { [ "$2" = "$3" ] && ok || bad "$1: want [$3] got [$2]"; }
SEC=tok-fixture-12116-harness
JU=https://jobs.test
HEAD=aaaaaaaa$(printf 'b%.0s' {1..32}); LR=LR-7-aaaaaaaa; FXR=FXR-9-abcdef12
export REPO_UNDER_TEST="$DIR"
claims() { local p=${1#hmt1.}; node -e 'process.stdout.write(Buffer.from(process.argv[1],"base64url").toString())' "${p%.*}" | jq -c '[.p,.k,.r,.repo,.head]' 2>/dev/null; }
LEADCLAIMS="[\"alpha\",\"$LR\",\"lead\",\"example-org/alpha\",\"$HEAD\"]"
buildclaims() { printf '["alpha","%s","build","example-org/alpha",null]' "$1"; }

# --- the stubs and the template hub ---------------------------------------------
TPL="$T/tpl"; FB="$T/fb"; HUBS="$T/hubs"
mkdir -p "$TPL"/{bin/lib,logs,flags,locks,env,fly,builds} "$TPL"/state/{fly,fly-pool,build-queue,remote-results,pool}/alpha "$FB" "$HUBS"
for f in bin/fly-pool.sh bin/fly-envbundle.sh bin/jobs-client.sh bin/lib/builder-token.sh; do
  scratch_install_closure "$f" "$TPL" >/dev/null || bad "S0 the closure of $f does not install"
done
# The disk of the machine: what the image has of the review lane.
M="$T/machine"; mkdir -p "$M"/{logs,state,env}
for f in bin/jobs-client.sh bin/lib/lead-reviews.sh bin/lib/lead-review/result.sh; do
  scratch_install_closure "$f" "$M" >/dev/null || bad "S0 the closure of $f does not install"
done
cp "$DIR/bin/result-prefix-ok.sh" "$DIR/bin/fleet-conf.sh" "$TPL/bin/"
printf 'alpha example-org/alpha - - 0 boxa 192.0.2.9\n' > "$TPL/fleet.conf"
printf 'FLY_API_TOKEN_ALPHA=tok-fixture-fly\n' > "$TPL/env/fly.env"
printf 'GH_APP_ID=1\n' > "$TPL/env/github-app.env"; printf '# none\n' > "$TPL/env/global.env"
printf '3\n' > "$TPL/flags/fly-pool-alpha"; printf 'pool-alpha\n' > "$TPL/flags/fly-pool-app-alpha"
printf '{"app":"pool-alpha"}\n' > "$TPL/state/fly/alpha.json"
printf 'registry.fly.io/pool-alpha:deploy-01\n' > "$TPL/state/fly/alpha.image"
printf '#!/bin/bash\nexit 0\n' > "$TPL/bin/beat.sh"; cp "$TPL/bin/beat.sh" "$TPL/bin/fly-sync-harness.sh"
printf '#!/bin/bash\nprintf "%%s\\n" "$*" >> "$HARNESS/alerts"\n' > "$TPL/bin/alert-line.sh"
cat > "$TPL/bin/gh-token.sh" <<'GT'
#!/bin/bash
case " $* " in
  *" --installation-id "*) echo 4242 ;;
  *" --expires-at "*) echo 2099-01-01T00:00:00Z ;;
  *) echo ghs_fixtureapp ;;
esac
GT
printf '#!/bin/bash\nshift; exec "$@"\n' > "$FB/timeout"
printf '#!/bin/bash\nexit 0\n' > "$FB/sleep"; cp "$FB/sleep" "$FB/flock"
printf '#!/bin/bash\nexit 1\n' > "$FB/scp"
cat > "$FB/ssh" <<EOF
#!/bin/bash
case "\$*" in *build-queue*|*"touch "*) exit 0 ;; esac
printf '===GLOBAL===\nCLAUDE_CODE_OAUTH_TOKEN=fixture-claude\nHARNESS_SECRET=$SEC\nCONSOLE_URL=https://console.example.com\n'
printf '===PROJECT===\nQA_NOTE=kept\n'
EOF
cat > "$T/worker.mjs" <<'JS'
// <method> <url> <body>, the token on stdin: the body and the status of the real
// worker. D1_FILE is its database; without it the database is new and empty.
// OLD_WORKER=1 is a worker from before role lead: it does not know the token.
import { readFileSync } from 'node:fs';
const root = process.env.REPO_UNDER_TEST;
const { default: worker } = await import(`${root}/worker/jobs/src/index.js`);
const { openDb, d1 } = await import(`${root}/worker/jobs/test/lib/d1-sqlite.bh-1030.js`);
const [method, url, body] = process.argv.slice(2);
const authorization = readFileSync(0, 'utf8').trim();
const role = JSON.parse(Buffer.from(authorization.split('.')[1] ?? '', 'base64url').toString() || '{}').r;
let res = new Response('{"error":"unauthorized"}', { status: 401 });
if (!(process.env.OLD_WORKER && role === 'lead')) {
  const { DatabaseSync } = await import('node:sqlite');
  const DB = process.env.D1_FILE ? d1(new DatabaseSync(process.env.D1_FILE)) : (await openDb()).DB;
  const init = { method, headers: { authorization, 'content-type': 'application/json' } };
  if (method !== 'GET') init.body = body;
  res = await worker.fetch(new Request(url, init), { DB, HARNESS_SECRET: process.env.WORKER_SECRET });
}
process.stdout.write(`${await res.text()}\n${res.status}`);
JS
# <new file>: a database with the composed schema. <file> <pr> <head>: ask for a
# review as the lead does, with POST /api/lead-reviews; prints the request id.
# <file>: the review rows and their jobs, as one JSON line.
cat > "$T/db.mjs" <<'JS'
import { existsSync } from 'node:fs';
import { DatabaseSync } from 'node:sqlite';
const root = process.env.REPO_UNDER_TEST;
const [file, pr, head] = process.argv.slice(2);
const fresh = !existsSync(file);
const db = new DatabaseSync(file);
if (fresh) {
  const { jobsSchemaSql } = await import(`${root}/worker/jobs/test/lib/jobs-schema.js`);
  db.exec('PRAGMA synchronous=OFF; BEGIN'); db.exec(jobsSchemaSql()); db.exec('COMMIT');
} else if (pr) {
  const { default: worker } = await import(`${root}/worker/jobs/src/index.js`);
  const { d1 } = await import(`${root}/worker/jobs/test/lib/d1-sqlite.bh-1030.js`);
  const lead = 'tok-fixture-12116-lead', secret = process.env.WORKER_SECRET;
  const res = await worker.fetch(new Request('https://jobs.test/api/lead-reviews', {
    method: 'POST', body: JSON.stringify({ repo: 'example-org/alpha', pr: Number(pr), head_sha: head, requested_by: 'fixture' }),
    headers: { authorization: `Bearer ${secret}`, 'x-lead-verdict-token': lead, 'content-type': 'application/json' },
  }), { DB: d1(db), HARNESS_SECRET: secret, LEAD_VERDICT_TOKEN: lead });
  process.stdout.write(String((await res.json()).request?.id));
} else {
  const all = (q) => db.prepare(q).all();
  process.stdout.write(JSON.stringify({
    reviews: all('SELECT pr, head_sha, status, verdict, job_id, participant, heartbeat_at, report_ref FROM lead_review_requests'),
    jobs: all("SELECT id, project, ticket_id, status FROM jobs"),
    reports: all("SELECT job_id, detail FROM job_artifacts WHERE artifact_kind='lead_review_report'"),
  }));
}
JS
# The probe of the token and, in a review, every call go to the real worker. Any
# other call of a tick finds no row. A tick has no D1_FILE.
cat > "$FB/curl" <<EOF
#!/bin/bash
url="" auth="" method=GET body=""
while [ \$# -gt 0 ]; do
  case "\$1" in
    -X) method=\$2; shift ;;
    --data-binary) body=\$2; shift ;;
    -H) case "\$2" in @*) auth=\$(sed -n 's/^[Aa]uthorization: //p' "\${2#@}") ;; esac; shift ;;
    http*) url=\$1 ;;
  esac
  shift
done
case "\$url" in
  */api/machine-token/self*) echo x >> "\$HARNESS/probes"; url="$JU/api/machine-token/self" ;;
  *) [ -n "\${D1_FILE:-}" ] || { printf '{}\n404\n'; exit 0; } ;;
esac
[ -z "\${D1_FILE:-}" ] || printf '%s %s\n' "\$method" "\${url#"$JU"}" >> "\$D1_FILE.calls"
exec node "$T/worker.mjs" "\$method" "\$url" "\$body" <<< "\$auth"
EOF
cat > "$FB/gh" <<'GH'
#!/bin/bash
case "$*" in
  *--paginate*) echo '[]' ;;
  *-i*pulls*) printf 'HTTP/1.1 200 OK\n\n[]\n' ;;
  *-i*git/ref*|*-i*branches*) printf 'HTTP/1.1 404 Not Found\n\n{}\n' ;;
  *-i*) printf 'HTTP/1.1 200 OK\n\n{"full_name":"x"}\n' ;;
  *issues/1*) echo '{"state":"open","labels":[{"name":"ai-build"}],"title":"","body":""}' ;;
esac
GH
# fly: each run gives a new machine id. A pushed file lands in push/<machine id>/.
cat > "$FB/fly" <<'FLY'
#!/bin/bash
printf '%s\n' "fly $*" >> "$HARNESS/fly.txt"
C=$(printf '%s' "$*" | tr -d '\\')
case "$*" in
  *"secrets list"*) echo '[{"Name":"HBUNDLE_SYNCED_AT"}]' ;;
  *"machine status"*) echo "State: started" ;;
  *"machines list"*) echo '[]' ;;
  *"ssh console"*)
    case "$C" in
      *"head -1 /run/harness/RESULT"*) cat "$HARNESS/result" 2>/dev/null || echo no ;;
      *"base64 -w0 /run/harness/RESULT"*) base64 -w0 "$HARNESS/result" 2>/dev/null ;;
      *"/run/harness/RESULT"*) echo no ;;
      *"wc -c"*) echo 42 ;;
      *harness/heartbeat*) echo 5 ;;
    esac
    m=$(grep -oE 'fa[0-9]{12}' <<<"$C" | head -n 1)
    f=$(sed -n 's/.*echo \([A-Za-z0-9+/=]*\) | base64 -d > \([^ ]*\) .*/\2/p' <<<"$C")
    if [ -n "$f" ]; then
      mkdir -p "$HARNESS/push/$m$(dirname "$f")"
      sed -n 's/.*echo \([A-Za-z0-9+/=]*\) | base64 -d > .*/\1/p' <<<"$C" | base64 -d > "$HARNESS/push/$m$f"
    fi ;;
  *"machine run"*) printf 'Machine ID: fa%012d\n' "$$" ;;
esac
exit 0
FLY
cp "$FB/fly" "$FB/flyctl"
chmod +x "$FB"/* "$TPL/bin/"*.sh

# newhub <hub>; put <hub> <key> <job JSON>
newhub() { cp -a "$TPL" "$HUBS/$1"; }
put() { jq -nc --arg k "$2" --argjson x "$3" '{ticket_id:"1",key:$k,attempt:1,deferrals:0,deaths:0,enqueued_at:"2026-10-19T00:00:00Z"} + $x' > "$HUBS/$1/state/build-queue/alpha/$2.json"; }
# lead <head>: the leadreview object as bin/lib/queue-row-job.sh writes it.
lead() { jq -nc --arg h "$1" '{ticket_id:"7",leadreview:{kind:"leadreview",slug:"example-org/alpha",pr:7,head:$h,request:"r1",mode:"full",url:"https://github.com/example-org/alpha/pull/7",item:{repo:"example-org/alpha",pr:7,head_sha:$h}}}'; }
FIX='{"ticket_id":"9","fixround":{"kind":"fixround","id":"9"}}'
# on <hub> [VAR=val]... <command>
on() {
  local h="$HUBS/$1"; shift
  env PATH="$FB:$PATH" HARNESS="$h" FLEET_CONF="$h/fleet.conf" FLY_BIN_DIR="$FB" HARNESS_ENV_DIR="$h/env" \
    HARNESS_SECRET="$SEC" JOBS_URL="$JU" WORKER_SECRET="$SEC" JOBS_BOX=hub JOBS_RETRIES=0 \
    POOL_MACHINE_PULL=0 BT_TODAY=20261231 "$@" 2>&1
}
tick() { local h=$1; shift; on "$h" "$@" bash "$DIR/bin/fly-pool.sh" alpha >> "$HUBS/$h/out"; }
runs() { local n=0; [ -f "$HUBS/$1/fly.txt" ] && n=$(grep -c 'machine run' "$HUBS/$1/fly.txt"); echo $((n)); }
# got <hub> <key>: the claims of the token on the machine that has this key's job.
got() { local e; e=$(envof "$1" "$2"); [ -z "$e" ] || claims "$(sed -n 's/^HARNESS_SECRET=//p' "$e")"; }
# envof <hub> <key>: the global.env that was pushed to that machine.
envof() {
  local j
  for j in "$HUBS/$1"/push/*/run/harness/job.json; do
    [ "$(jq -r '.key' "$j" 2>/dev/null)" = "$2" ] || continue
    printf '%s\n' "${j%/harness/job.json}/harness-env/global.env"
  done
}
queued() { [ -f "$HUBS/$1/state/build-queue/alpha/$2.json" ] && echo yes || echo no; }
log() { cat "$HUBS/$1/logs/fly-pool.log" 2>/dev/null; }

# --- B1 to B3 --------------------------------------------------------------------
newhub lib
# mint <hub> <key> [head]: "<rc>|<claims>|<reason>"
mint() {
  local o rc t
  o=$(on "$1" bash -c 'set -uo pipefail; . "$HARNESS/bin/lib/builder-token.sh"; shift; BT_TOKEN=stale-fixture; bt_mint alpha "$@"; printf "%s|%s|%s" $? "$BT_TOKEN" "$BT_WHY"' _ "$@")
  rc=${o%%|*}; t=${o#*|}; t=${t%%|*}
  printf '%s|%s|%s' "$rc" "$([ -z "$t" ] || claims "$t")" "${o##*|}"
}
# mcase <label> <want> <hub> <key> [head]: the cases run side by side, then are read.
N=0; LABELS=(); WANTS=(); mkdir -p "$T/mint"
mcase() { local l=$1 w=$2; shift 2; LABELS[N]=$l; WANTS[N]=$w; mint "$@" > "$T/mint/$N" & N=$((N+1)); [ $((N % 6)) -ne 0 ] || wait; }
mcase "B1 a lead token" "0|$LEADCLAIMS|" lib $LR "$HEAD"
mcase "B2 no head" "1||$LR has no full head" lib $LR
for h in "" "${HEAD:0:39}" "${HEAD}b" "${HEAD^^}" "$HEAD x" aaaaaaaa; do
  mcase "B2 the head [$h]" "1||$LR has no full head" lib $LR "$h"
done
mcase "B2 the head of another key" "1||the mint failed" lib $LR "$(printf 'c%.0s' {1..40})"
mcase "B2 a key that is not a whole review" "1||the mint failed" lib LR-7 "$HEAD"
newhub norepo; printf 'alpha - - - 0 boxa 192.0.2.9\n' > "$HUBS/norepo/fleet.conf"
mcase "B2 no repo" "1||fleet.conf has no repo for alpha" norepo $LR "$HEAD"
for k in BH-1 $FXR RR-7-aaaaaaaa XLR-7-aaaaaaaa; do
  mcase "B3 $k" "0|$(buildclaims "$k")|" lib "$k"
  mcase "B3 $k with a head" "0|$(buildclaims "$k")|" lib "$k" "$HEAD"
done
wait
for ((i = 0; i < N; i++)); do eq "${LABELS[i]}" "$(cat "$T/mint/$i")" "${WANTS[i]}"; done

# --- the ticks -------------------------------------------------------------------
newhub mix; put mix BH-1 '{}'; put mix $LR "$(lead "$HEAD")"; put mix $FXR "$FIX"
newhub nohead; put nohead $LR "$(lead "$HEAD" | jq -c 'del(.leadreview.head)')"
newhub other; put other $LR "$(lead "$(printf 'c%.0s' {1..40})")"
newhub old; put old BH-1 '{}'; put old $LR "$(lead "$HEAD")"
# used <hub> <key> <RESULT>: machine $USED ran <key> and is done. It has no
# vm_class, so the machine class refuses no row.
USED=fa999999999999
used() {
  newhub "$1"; printf '%s\n' "$3" > "$HUBS/$1/result"
  jq -nc --arg m "$USED" --arg k "$2" '{machine:$m,key:$k,ticket_id:"7",attempt:1,spawned_at:"2026-10-19 00:00:00Z"}' > "$HUBS/$1/state/fly-pool/alpha/$USED.json"
}
used wasreview $LR "LEAD_REVIEWED r1 APPROVE"; put wasreview BH-1 '{}'
used wasfix FXR-3-abcdef12 "FIX_ROUND_FINISHED terminal finish=ok"
put wasfix $LR "$(lead "$HEAD")"; put wasfix $FXR "$FIX"; put wasfix BH-1 '{}'
touch -d '2026-10-19 00:00' "$HUBS/wasfix/state/build-queue/alpha/"{$LR,$FXR}.json
tick wasreview &
tick wasfix &
tick mix &
{ tick nohead; tick nohead; } &
tick other &
{ tick old OLD_WORKER=1; tick old OLD_WORKER=1; } &
wait

eq "E1 the token of the review machine" "$(got mix $LR)" "$LEADCLAIMS"

# review <name> <key> <request id, or - for /start>: on the machine of <key>, the
# steps of review_one in bin/lead-review.sh with its own functions. The out file
# has one line per step. The only bearer is the one that the pool pushed.
printf '# Lead review\n\nfixture report\n' > "$T/report.md"
review() {
  env -u HARNESS_SECRET PATH="$FB:$PATH" D1_FILE="$T/$1.db" WORKER_SECRET="$SEC" HARNESS="$M" JOBS_URL="$JU" JOBS_BOX=pool-fixture \
    JOBS_RETRIES=0 LEAD_REVIEW_EPHEMERAL=1 bash -c 'set -uo pipefail
      H=$HARNESS; HARNESS_SECRET=$(sed -n "s/^HARNESS_SECRET=//p" "$1"); id=$2 sha=$3 key="lr-7-${3:0:12}" R=""
      log() { echo "log: $*"; }
      . "$H/bin/jobs-client.sh"; . "$H/bin/lib/lead-reviews.sh"; . "$H/bin/lib/lead-review/result.sh"
      job=$(job_open alpha "$key" lead_review review lead-review) || { echo "no job: $job"; exit 1; }
      if [ "$id" = - ]; then
        res=$(lr_start example-org/alpha 7 "$sha" "$job" "$JOBS_BOX") || { echo "no start: $res"; exit 1; }
        id=$(jq -r .request.id <<<"$res"); echo started
      else
        claim_req "$id" "$job" "$key" || exit 1
        echo claimed
      fi
      lr_heartbeat "$id" "$job" >/dev/null || { echo "no beat"; exit 1; }
      echo beat
      finish_done "$id" "$job" "$sha" MERGE "$4" fixture-model "no suite" "$key"
      echo "R=$R"' _ "$(envof mix "$2")" "$3" "$HEAD" "$T/report.md" > "$T/$1.out" 2>&1
}
db() { WORKER_SECRET="$SEC" node --no-warnings "$T/db.mjs" "$@"; }
db "$T/base.db" || bad "S0 no database"
OTHERHEAD=$(printf 'd%.0s' {1..40})
for n in asked start builder otherpr; do cp "$T/base.db" "$T/$n.db"; done
{ db "$T/asked.db" 7 "$HEAD" > "$T/asked.id"; review asked $LR "$(cat "$T/asked.id")"; } &
review start $LR - &
{ db "$T/builder.db" 7 "$HEAD" > "$T/builder.id"; review builder BH-1 "$(cat "$T/builder.id")"; } &
{ db "$T/otherpr.db" 8 "$OTHERHEAD" > "$T/otherpr.id"; review otherpr $LR "$(cat "$T/otherpr.id")"; } &
wait
HOLDER="machine:$(sed -n 's/^HARNESS_SECRET=//p' "$(envof mix $LR)" | tr -d '\n' | sha256sum | cut -c1-24)"
for n in asked start; do
  s=$(db "$T/$n.db"); first=claimed; [ $n = asked ] || first=started
  eq "E1 $n: the steps" "$(grep -v '^log: done' "$T/$n.out" | paste -sd' ')" "$first beat R=done"
  eq "E1 $n: the review has its result" "$(jq -c '[.reviews[] | [.pr,.head_sha,.status,.verdict,.participant]]' <<<"$s")" "[[7,\"$HEAD\",\"done\",\"MERGE\",\"$HOLDER\"]]"
  eq "E1 $n: one job, of this project and head, done" "$(jq -c '[.jobs[] | [.project,.ticket_id,.status]]' <<<"$s")" "[[\"alpha\",\"lr-7-${HEAD:0:12}\",\"done\"]]"
  eq "E1 $n: the result, the report and the job belong together" "$(jq -r '.jobs[0].id as $j | [.reviews[0].job_id == $j, .reports[0].job_id == $j, .reviews[0].report_ref == "artifact:\($j)/lead_review_report", (.reports[0].detail | contains("fixture report"))] | all' <<<"$s")" true
done
eq "E1 the calls of an asked review" "$(sed -E 's#/(lead-reviews|jobs)/[0-9a-f][^/]{7,}#/\1/ID#' "$T/asked.db.calls" | grep lead-reviews | paste -sd,)" "POST /api/lead-reviews/ID/claim,POST /api/lead-reviews/ID/heartbeat,POST /api/lead-reviews/ID/result"
for n in builder otherpr; do
  grep -q 'refused: .*not allowed for this machine token' "$T/$n.out" && ok || bad "E1 $n: the claim is not refused: $(cat "$T/$n.out")"
  eq "E1 $n: the review stays free" "$(db "$T/$n.db" | jq -c '[.reviews[] | [.status,.verdict,.job_id,.participant]]')" '[["requested",null,null,null]]'
done

eq "E2 a ticket row" "$(got mix BH-1)" "$(buildclaims BH-1)"
eq "E2 a fix-round row" "$(got mix $FXR)" "$(buildclaims $FXR)"
eq "E2 three machines, three probes" "$(runs mix):$(grep -c x "$HUBS/mix/probes")" 3:3
eq "E2 no token in an argument" "$(grep -v 'base64 -d' "$HUBS/mix/fly.txt" | grep -c 'hmt1\.')" 0
eq "E2 no alert of this lib" "$(cat "$HUBS/mix/alerts" 2>/dev/null | grep -c builder-token-)" 0

for h in nohead other; do
  eq "E3 $h: no machine" "$(runs $h)" 0
  eq "E3 $h: the job stays queued" "$(queued $h $LR)" yes
  eq "E3 $h: one alert" "$(grep -c -- '--id builder-token-lead-token-alpha-' "$HUBS/$h/alerts" 2>/dev/null)" 1
  eq "E3 $h: no alert about builders" "$(cat "$HUBS/$h/alerts" 2>/dev/null | grep -cE 'no builder can start|builder-token-machine-token')" 0
done
grep -qF "$LR: no machine token ($LR has no full head) — no machine spawned" "$HUBS/nohead/logs/fly-pool.log" && ok || bad "E3 the reason: $(log nohead)"
eq "E3 no probe was made" "$(cat "$HUBS/nohead/probes" "$HUBS/other/probes" 2>/dev/null)" ""

eq "E4 the ticket row starts" "$(got old BH-1)" "$(buildclaims BH-1)"
eq "E4 the review has no machine" "$(got old $LR)" ""
eq "E4 one machine" "$(runs old)" 1
eq "E4 the review stays queued" "$(queued old $LR)" yes
eq "E4 one alert in two ticks, about reviews" "$(grep -c -- '--id builder-token-lead-token-alpha-' "$HUBS/old/alerts" 2>/dev/null):$(grep -c 'no builder can start' "$HUBS/old/alerts" 2>/dev/null)" 1:0

# handed <hub>: the keys of the jobs that the used machine received.
handed() { cat "$HUBS/$1/push/$USED/run/harness/job.json"* 2>/dev/null | jq -r .key | paste -sd' '; }
destroyed() { grep -c "machine destroy $USED" "$HUBS/$1/fly.txt"; }
eq "E5 a review machine takes no other row" "$(handed wasreview)" ""
eq "E5 the review machine is destroyed" "$(destroyed wasreview)" 1
eq "E5 the builder after a review" "$(runs wasreview):$(got wasreview BH-1)" "1:$(buildclaims BH-1)"
grep -qF "$USED ran lead review row $LR" "$HUBS/wasreview/logs/fly-pool.log" && ok || bad "E5 the reason: $(log wasreview)"
eq "E5 a used machine passes the review and the fix round, and takes the ticket" "$(handed wasfix)" BH-1
eq "E5 that machine is not destroyed" "$(destroyed wasfix)" 0
eq "E5 the review and the fix round get new machines" "$(runs wasfix)" 2
eq "E5 the review has its own token" "$(got wasfix $LR)" "$LEADCLAIMS"
eq "E5 the fix round has its own token" "$(got wasfix $FXR)" "$(buildclaims $FXR)"

echo "fly-lead-token: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
