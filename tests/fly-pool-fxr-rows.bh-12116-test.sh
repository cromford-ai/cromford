#!/bin/bash
# hub-load: real ticks of bin/fly-pool.sh show whether a fix-round row of a merged or closed PR gets a machine
# tests/fly-pool-fxr-rows.bh-12116-test.sh — a fix round of a merged or closed
# PR ends before it gets a machine (BH-12116).
#
#   X1 a merged PR: the round is finished `box-paused` with the PR and its state,
#      the pool row is closed, the job file is removed, no machine.
#   X2 a PR that is closed and not merged: the same.
#   X3 an open PR starts a machine and nothing is finished.
#   X4 an unknown PR state, no url, a bad url and a url of another repo start a
#      machine, each with its reason in the log.
#   X5 a finish that fails: no machine, the row stays queued; the next tick
#      closes it.
#   X6 a round that is not held any more (409) or does not exist (404): the pool
#      row still closes. A finish whose first answer was lost closes it too.
#   X7 the url goes from the args of the round (bin/fix-round-claim.sh) through
#      frp_put and the row mapping to the job file, and the pool closes that job.
#      A url of another form is not stored, and the round is queued as before.
#
# curl is a stub on PATH. It gives the finish to the real worker.fetch in node,
# with the round in a node:sqlite D1. gh and fly are stubs. 0 network calls.
# Run from anywhere: HARNESS_TEST_SANDBOX=1 bash tests/fly-pool-fxr-rows.bh-12116-test.sh
set -uo pipefail
. "$(dirname "$0")/lib/scratch.sh" || exit 1
DIR=$(cd "$(dirname "$0")/.." && pwd)
. "$DIR/tests/lib/worker-catalogs.sh" || exit 1
worker_catalogs "$DIR" || exit 1
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); }
bad() { FAIL=$((FAIL+1)); echo "FAIL: $1"; }
eq()  { [ "$2" = "$3" ] && ok || bad "$1: want [$3] got [$2]"; }
export REPO_UNDER_TEST="$DIR"
SEC=tok-fixture-12116-harness
SLUG=example-org/alpha
CK8=$(printf '%s' ck | sha256sum | cut -c1-8)
KEY="FXR-12-$CK8"

# --- the stubs and the template hub ----------------------------------------------
TPL="$T/tpl"; FB="$T/fb"; HUBS="$T/hubs"
mkdir -p "$TPL"/{bin/lib,logs,flags,locks,env,fly,builds,prs,state/fly,state/fly-pool/alpha,state/build-queue/alpha} "$FB" "$HUBS"
for f in bin/fly-pool.sh bin/fix-round-claim.sh bin/jobs-client.sh bin/lib/fix-round-pool.sh bin/lib/lane-placement.sh bin/lib/queue-row-job.sh; do
  scratch_install_closure "$f" "$TPL" >/dev/null || bad "S0 the closure of $f does not install"
done
cp "$DIR/bin/result-prefix-ok.sh" "$DIR/bin/fleet-conf.sh" "$TPL/bin/"
printf 'alpha %s - - 0 boxa 192.0.2.9\n' "$SLUG" > "$TPL/fleet.conf"
printf 'HARNESS_SECRET=%s\nJOBS_URL=https://jobs.test\n' "$SEC" > "$TPL/env/global.env"
: > "$TPL/env/fly.env"
printf '3\n' > "$TPL/flags/fly-pool-alpha"; printf 'pool-alpha\n' > "$TPL/flags/fly-pool-app-alpha"
printf '{"app":"pool-alpha"}\n' > "$TPL/state/fly/alpha.json"
printf 'registry.fly.io/pool-alpha:deploy-01\n' > "$TPL/state/fly/alpha.image"
echo ok > "$TPL/finish.mode"
printf '#!/bin/bash\nexit 0\n' > "$TPL/bin/beat.sh"
printf '#!/bin/bash\necho b1\n' > "$TPL/bin/box-name.sh"
printf '#!/bin/bash\nmkdir -p "$2"; : > "$2/global.env"; : > "$2/$1.env"\n' > "$TPL/bin/fly-envbundle.sh"
printf '#!/bin/bash\nprintf "%%s\\n" "$*" >> "$HARNESS/alerts"\n' > "$TPL/bin/alert-line.sh"
chmod +x "$TPL/bin/"*.sh
. "$DIR/tests/lib/pool-creds.bh-11972.sh" || exit 1
pool_creds "$TPL"
printf '#!/bin/bash\nshift; exec "$@"\n' > "$FB/timeout"
printf '#!/bin/bash\nexit 0\n' > "$FB/sleep"; cp "$FB/sleep" "$FB/flock"
cat > "$T/worker.mjs" <<'JS'
// <body> <state file>: POST /api/fix-rounds/finish on the real worker. The state
// file holds the rounds; it is loaded into an empty D1 and written back.
import { readFileSync, writeFileSync } from 'node:fs';
const root = process.env.REPO_UNDER_TEST;
const { default: worker } = await import(`${root}/worker/jobs/src/index.js`);
const { openDb } = await import(`${root}/worker/jobs/test/lib/d1-sqlite.bh-1030.js`);
const [body, file] = process.argv.slice(2);
const { DB } = await openDb();
for (const r of JSON.parse(readFileSync(file, 'utf8'))) {
  const c = Object.keys(r);
  await DB.prepare(`INSERT INTO fix_round_jobs (${c}) VALUES (${c.map((_, i) => `?${i + 1}`)})`).bind(...Object.values(r)).run();
}
const res = await worker.fetch(new Request('https://jobs.test/api/fix-rounds/finish', {
  method: 'POST', body, headers: { authorization: `Bearer ${process.env.HARNESS_SECRET}`, 'content-type': 'application/json' },
}), { DB, HARNESS_SECRET: process.env.HARNESS_SECRET });
writeFileSync(file, JSON.stringify((await DB.prepare('SELECT * FROM fix_round_jobs').all()).results));
process.stdout.write(`${await res.text()}\n${res.status}`);
JS
# finish.mode fail: the worker is down. lost: it does the work, the answer is lost.
cat > "$FB/curl" <<EOF
#!/bin/bash
method=GET url="" body=""
while [ \$# -gt 0 ]; do
  case "\$1" in
    -X) method=\$2; shift ;;
    --data-binary) body=\$2; shift ;;
    http*) url=\$1 ;;
  esac
  shift
done
p=\${url#https://jobs.test}
printf '%s %s %s\n' "\$method" "\$p" "\$body" >> "\$HARNESS/calls"
case "\$method \$p" in
  "POST /api/fix-rounds/finish")
    m=\$(cat "\$HARNESS/finish.mode")
    [ "\$m" != fail ] || { printf '{"error":"fixture outage"}\n500'; exit 0; }
    out=\$(HARNESS_SECRET=$SEC node "$T/worker.mjs" "\$body" "\$HARNESS/rounds.json")
    [ "\$m" != lost ] || exit 28
    printf '%s' "\$out"; exit 0 ;;
  "GET /api/queue"*) printf '{"queue":[]}\n200'; exit 0 ;;
  "POST /api/queue") printf '{"queued":{"status":"queued"},"duplicate":false}\n200'; exit 0 ;;
  "GET /api/routing/alpha") printf '{"routing":{"builder":"pool","halted":0}}\n200'; exit 0 ;;
  "GET /api/settings/lane_placement.blocked-resolver-fix.alpha")
    printf '{"setting":{"key":"lane_placement.blocked-resolver-fix.alpha","value":"fly"}}\n200'; exit 0 ;;
  "GET /api/settings")
    printf '{"settings":[{"key":"lane_placement.blocked-resolver-fix.alpha","value":"fly"}]}\n200'; exit 0 ;;
esac
printf '{}\n404'
EOF
# gh: a PR read answers from prs/<n>: line 1 the status code, then the body.
cat > "$FB/gh" <<'GH'
#!/bin/bash
p=""; for a in "$@"; do case "$a" in repos/*) p=$a ;; esac; done
printf '%s\n' "${p:-$*}" >> "$HARNESS/gh-calls"
case "$p" in
  repos/example-org/alpha) printf 'HTTP/1.1 200 OK\r\n\r\n{"full_name":"example-org/alpha"}\n'; exit 0 ;;
  repos/*/pulls/[0-9]*) f="$HARNESS/prs/${p##*/}"
    [ -f "$f" ] && { printf 'HTTP/1.1 %s X\r\n\r\n' "$(head -n 1 "$f")"; tail -n +2 "$f"; exit 0; } ;;
esac
printf 'HTTP/1.1 404 Not Found\r\n\r\n{}\n'
GH
cat > "$FB/fly" <<'FLY'
#!/bin/bash
case "$*" in
  *"machines list"*)  echo '[]' ;;
  *"machine status"*) echo "State: started" ;;
  *stat*heartbeat*)   echo 5 ;;
  *"machine run"*)    echo x >> "$HARNESS/runs"; printf 'Machine ID: %014x\n' "$$" ;;
esac
exit 0
FLY
cp "$FB/fly" "$FB/flyctl"; chmod +x "$FB"/*

MERGED='200 {"number":7,"state":"closed","merged":true}'
CLOSED='200 {"number":7,"state":"closed","merged":false}'
OPEN='200 {"number":7,"state":"open","merged":false}'
URL="https://github.com/$SLUG/pull/7"
meta() { jq -nc --arg u "$1" '{kind:"fixround",id:12,box:"b1",project:"alpha",cap_key:"ck",attempt:1,by:"fix-round-claim"} + (if $u == "" then {} else {url:$u} end)'; }
round() { # round <status> <claimed_by>: the fix_round_jobs row of the round
  jq -nc --arg s "$1" --arg b "$2" '[{id:12,project:"alpha",cap_key:"ck",box:"b1",args:"[]",status:$s,attempt:1,claimed_by:$b,enqueued_at:"2026-12-31T00:00:00Z",updated_at:"2026-12-31T00:00:00Z"}]'
}
# newhub <hub> <"code body" of PR 7>
newhub() {
  cp -a "$TPL" "$HUBS/$1"; round claimed b1 > "$HUBS/$1/rounds.json"
  printf '%s\n%s\n' "${2%% *}" "${2#* }" > "$HUBS/$1/prs/7"
}
# map <hub> <key> <meta>: the job file, as the row mapping of the hub writes it.
map() {
  ( . "$DIR/bin/lib/queue-row-job.sh"
    HARNESS="$HUBS/$1" queue_row_job_file alpha "$HUBS/$1/state/build-queue/alpha/$2.json" "$2" 12 0 "$3" ) > /dev/null
}
put() { map "$1" "${3:-$KEY}" "$(meta "$2")" || bad "$1: the row mapping refused the row"; } # put <hub> <url> [key]
on() { # on <hub> <command>
  local h="$HUBS/$1"; shift
  env -u BOX_NAME -u GH_TOKEN PATH="$FB:$PATH" HARNESS="$h" FLEET_CONF="$h/fleet.conf" FLY_BIN_DIR="$FB" HARNESS_ENV_DIR="$h/env" \
    FLY_API_TOKEN_ALPHA=tok-fixture-fly JOBS_BOX=hub JOBS_RETRIES=0 JOBS_SETTINGS_CACHE_S=0 LANE_GATE_CACHE_S=0 POOL_MACHINE_PULL=0 "$@"
}
tick() { on "$1" bash "$DIR/bin/fly-pool.sh" alpha >> "$HUBS/$1/out" 2>&1; }
lines() { local n=0; [ -f "$1" ] && n=$(grep -c "$2" "$1"); echo $((n)); }
runs() { lines "$HUBS/$1/runs" x; }
finishes() { lines "$HUBS/$1/calls" '^POST /api/fix-rounds/finish '; }
queued() { [ -f "$HUBS/$1/state/build-queue/alpha/${2:-$KEY}.json" ] && echo yes || echo no; }
closed() { sed -n 's#^PATCH /api/queue ##p' "$HUBS/$1/calls" 2>/dev/null | jq -r --arg k "${2:-$KEY}" 'select(.key == $k) | "\(.status) \(.reason)"'; }
result() { # the stored round: "<status> <word> <decoded reason>"
  local s r; IFS=$'\t' read -r s r < <(jq -r '.[0] | [.status, (.result // "-")] | @tsv' "$HUBS/$1/rounds.json")
  case "$r" in *" "*) r="${r%% *} $(base64 -d <<<"${r#* }")" ;; esac
  printf '%s %s' "$s" "$r"
}
saw() { grep -qF -- "$3" "$HUBS/$2/logs/fly-pool.log" && ok || bad "$1: no log line [$3]: $(grep -F FXR "$HUBS/$2/logs/fly-pool.log")"; }

newhub merged "$MERGED"; put merged "$URL"
newhub retry "$MERGED"; put retry "$URL" "$KEY-r2"
newhub closed "$CLOSED"; put closed "$URL"
newhub open "$OPEN"; put open "$URL"
newhub unknown '500 oops'; put unknown "$URL"
newhub nourl "$MERGED"; put nourl ""
newhub other "$MERGED"; put other "https://github.com/example-org/beta/pull/7"
newhub badurl "$MERGED"; put badurl "$URL"
# No producer writes this one: the pool's own check of the job file.
J="$HUBS/badurl/state/build-queue/alpha/$KEY.json"
jq -c '.fixround.url = "\(.fixround.url // "")/files"' "$J" > "$T/j" && mv "$T/j" "$J"
newhub fail "$MERGED"; put fail "$URL"; echo fail > "$HUBS/fail/finish.mode"
newhub lost "$MERGED"; put lost "$URL"; echo lost > "$HUBS/lost/finish.mode"
newhub taken "$MERGED"; put taken "$URL"; round claimed b2 > "$HUBS/taken/rounds.json"
newhub gone "$MERGED"; put gone "$URL"; echo '[]' > "$HUBS/gone/rounds.json"
# offer <hub> <args[3]>: the box runs the claimed round, as its own tick does.
# meta.json is the meta of the pool row that it puts.
offer() {
  local h="$HUBS/$1"
  jq -nc --arg u "$2" '{id:12,project:"alpha",cap_key:"ck",attempt:1,record_in:null,args:["alpha","rk","why",$u,"rec","tk"]}' > "$h/row.json"
  on "$1" bash "$h/bin/fix-round-claim.sh" --run 12 "$h/row.json" >> "$h/out" 2>&1
  sed -n 's#^POST /api/queue ##p' "$h/calls" | jq -r '.meta' > "$h/meta.json"
}
BADURLS=("" "-" "https://u/1" "http://github.com/$SLUG/pull/7" "https://github.com.example.com/$SLUG/pull/7" "$URL/files" "$URL"$'\n'"x" "$URL"$'\n'
         "https://github.com/$SLUG/pull/0" "https://github.com/$SLUG/issues/7" "https://github.com/a/b/c/pull/7")
newhub e2e "$MERGED"
for i in "${!BADURLS[@]}"; do newhub "bad$i" "$MERGED"; done
# The hubs share nothing, so the cases run side by side, four at a time.
N=0; bg() { "$@" & N=$((N+1)); [ $((N % 4)) -ne 0 ] || wait; }
twice() { tick "$1"; cp -a "$HUBS/$1" "$HUBS/$1-1"; echo ok > "$HUBS/$1/finish.mode"; tick "$1"; }
e2e() { offer e2e "$URL"; map e2e "$KEY" "$(cat "$HUBS/e2e/meta.json")"; cp "$HUBS/e2e/state/build-queue/alpha/$KEY.json" "$HUBS/e2e/job.json"; tick e2e; }
for h in merged retry closed open unknown nourl other badurl taken gone; do bg tick "$h"; done
bg twice fail; bg twice lost; bg e2e
for i in "${!BADURLS[@]}"; do bg offer "bad$i" "${BADURLS[i]}"; done
wait

# --- X1, X2 ------------------------------------------------------------------------
endcase() { # endcase <label> <hub> <state> [key]
  eq "$1: no machine" "$(runs "$2")" 0
  eq "$1: the round" "$(result "$2")" "done box-paused PR #7 is $3: the round did not run"
  eq "$1: one finish" "$(finishes "$2")" 1
  eq "$1: the pool row" "$(closed "$2" "${4:-}")" "done empty: pr-closed (PR #7 $3)"
  eq "$1: the job file is removed" "$(queued "$2" "${4:-}")" no
  eq "$1: no alert" "$(cat "$HUBS/$2/alerts" 2>/dev/null)" ""
  saw "$1" "$2" "${4:-$KEY}: PR #7 is $3"
}
endcase "X1 merged" merged merged
endcase "X1 merged, a round that was offered again" retry merged "$KEY-r2"
endcase "X2 closed" closed closed

# --- X3, X4 ------------------------------------------------------------------------
startcase() { # startcase <label> <hub>
  eq "$1: one machine" "$(runs "$2")" 1
  eq "$1: no finish" "$(finishes "$2")" 0
  eq "$1: the round stays claimed" "$(result "$2")" "claimed -"
  eq "$1: the pool row is not closed" "$(closed "$2")" ""
}
startcase "X3 open" open
eq "X3 the PR was read one time" "$(lines "$HUBS/open/gh-calls" "^repos/$SLUG/pulls/7\$")" 1
startcase "X4 unknown" unknown; saw "X4 unknown" unknown "$KEY: PR #7 state unreadable (read answered 500)"
startcase "X4 no url" nourl;    saw "X4 no url" nourl "$KEY: the row names no PR"
startcase "X4 bad url" badurl;  saw "X4 bad url" badurl "$KEY: the row names no PR"
startcase "X4 other repo" other; saw "X4 other repo" other "$KEY: the PR is in example-org/beta, not in $SLUG"
for h in nourl badurl other; do eq "X4 $h: PR 7 is not read" "$(lines "$HUBS/$h/gh-calls" 'pulls/7$')" 0; done

# --- X5, X6: <hub>-1 is the hub after its first tick --------------------------------
CLOSEROW="no:done empty: pr-closed (PR #7 merged):0"
state() { echo "$(queued "$1"):$(closed "$1"):$(runs "$1")"; }
eq "X5 a failed finish: the row stays queued, no machine" "$(state fail-1)" "yes::0"
eq "X5 the round stays claimed" "$(result fail-1)" "claimed -"
saw "X5" fail-1 "$KEY: PR #7 is merged, but the finish of round 12 failed"
eq "X5 the next tick ends the round" "$(result fail)" "done box-paused PR #7 is merged: the round did not run"
eq "X5 the next tick closes the row" "$(state fail)" "$CLOSEROW"
for h in taken gone; do eq "X6 $h: the row closes with no machine" "$(state $h)" "$CLOSEROW"; done
eq "X6 the round of another box is not changed" "$(result taken)" "claimed -"
eq "X6 a lost answer: the row stays queued, no machine" "$(state lost-1)" "yes::0"
eq "X6 a lost answer: the next tick closes the row" "$(state lost)" "$CLOSEROW"

# --- X7 ---------------------------------------------------------------------------
eq "X7 the meta has the url" "$(jq -r .url "$HUBS/e2e/meta.json")" "$URL"
eq "X7 the job file has the url" "$(jq -r '.fixround.url' "$HUBS/e2e/job.json")" "$URL"
endcase "X7 end to end" e2e merged
map e2e "$KEY" "$(jq -c '{kind,fixround:.}' "$HUBS/e2e/meta.json")"
eq "X7 the nested form keeps the url" "$(jq -r '.fixround.url' "$HUBS/e2e/state/build-queue/alpha/$KEY.json")" "$URL"
for i in "${!BADURLS[@]}"; do
  u="${BADURLS[i]}"; h="$HUBS/bad$i"
  eq "X7 a bad url [$u] is not stored, the row is queued" "$(jq -c '[.kind,.id,has("url")]' "$h/meta.json")" '["fixround",12,false]'
  # The mapping checks it again. A bad url never costs the round.
  map "bad$i" "$KEY" "$(jq -c --arg u "$u" '.url = $u' "$h/meta.json")"
  eq "X7 the mapping drops a bad url [$u] and keeps the round" "$(jq -c '[.fixround.id, (.fixround | has("url"))]' "$h/state/build-queue/alpha/$KEY.json" 2>/dev/null)" '[12,false]'
done

echo "fly-pool-fxr-rows.bh-12116: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
