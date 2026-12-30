#!/bin/bash
# tests/caller-token.bh-11954-test.sh — the hub's caller token client
# (BH-11974): bin/lib/caller-token.sh and its use in bin/lib/jobs/req.sh.
#
# The REAL _jobs_req / _jobs_req_file (bin/jobs-client.sh, closure installed in a
# scratch tree) through the REAL curl to a loopback stub that records every
# request's bearer, plus one end-to-end run against the REAL jobs worker.
#   K1  no hub token, no cache: HARNESS_SECRET, and no mint
#   K2  the hub mints once, caches (mode 600, `<iat> <exp> <token>`), sends the token
#   K3  a cache hit execs nothing but curl
#   K4  401 to an old token: one new mint, one more try (GET, POST, _jobs_req_file)
#   K5  401 to every token: no second mint, the old bearer works, one mint a window
#   K6  a mint that 404s: the old bearer, then recovery after the window
#   K7  the quarter-life rule, and a failed renewal keeps the live token until exp
#   K8  a purpose has its own file and job; `wait` and bad names are refused
#   K9  the open families' paths keep HARNESS_SECRET, the gated ones do not
#   K10 HARNESS_CALLER_TOKEN wins, and a refused one falls to HARNESS_SECRET
#   K11 no token and no secret in argv, in a log or in TMPDIR
#   K12 with caller-token.sh absent, req.sh sends HARNESS_SECRET
#   K13 the off-box backup holds no state/caller-token*, and its leak check refuses one
#   K14 the box lane refuses a project the box does not own (kept behaviour)
#   K15 END TO END: the real worker mints for this client; box_ccmd_forward
#       queues a row, with the hub token and (until BH-11978) without it
# Run from anywhere: HARNESS_TEST_SANDBOX=1 bash tests/caller-token.bh-11954-test.sh
# hub-load: installs bin/jobs-client.sh in a scratch tree and calls a loopback stub; no hub script runs
set -uo pipefail
. "$(dirname "$0")/lib/scratch.sh" || exit 1
HERE=$(cd "$(dirname "$0")/.." && pwd)
DIR=$HERE
. "$DIR/tests/lib/worker-catalogs.sh" || exit 1
worker_catalogs "$DIR" || exit 1
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); }
bad() { FAIL=$((FAIL+1)); echo "FAIL: $1"; }
is()  { if [ "$2" = "$3" ]; then ok; else bad "$1: got [$2], want [$3]"; fi; }
for c in python3 curl jq; do command -v "$c" >/dev/null 2>&1 || { echo "FAIL: $c is not on PATH"; exit 1; }; done
REAL_CURL=$(command -v curl)

scratch_install_closure bin/jobs-client.sh "$T" >/dev/null || { echo "FAIL: closure install"; exit 1; }
[ -f "$T/bin/lib/caller-token.sh" ] && ok || bad "the closure of jobs-client.sh does not carry bin/lib/caller-token.sh"
for f in "$HERE/bin/lib/caller-token.sh" "$HERE/worker/jobs/src/lib/caller.js" "$HERE/worker/jobs/src/routes/caller.js" \
         "$HERE/worker/jobs/src/lib/caller-policy.js" "$HERE/worker/jobs/src/lib/caller-participant.js"; do
  [ -s "$f" ] && ok || bad "missing $f"
done
SECRET=fixture-sek-11974; HUBTOK=fixture-hub-11974
mkdir -p "$T/srv" "$T/tmp" "$T/home" "$T/fakebin" "$T/logs" "$T/state" "$T/flags"

# The stub. Files in srv/ steer it: mint (ok | <http code>), life (seconds),
# reject (`all`, or one token): a caller token it answers 401.
cat > "$T/srv/stub.py" <<'PY'
import http.server, json, os, sys, time
root = sys.argv[1]
def cfg(n, d):
    try: return open(os.path.join(root, n)).read().strip() or d
    except OSError: return d
class H(http.server.BaseHTTPRequestHandler):
    count = 0
    def log_message(self, *a): pass
    def _do(self):
        n = int(self.headers.get("Content-Length") or 0)
        body = self.rfile.read(n).decode() if n else ""
        auth = (self.headers.get("authorization") or "").replace("Bearer ", "", 1)
        code, out = 200, {"ok": True}
        if self.path == "/api/caller/tokens":
            mode = cfg("mint", "ok")
            if mode == "ok" and self.headers.get("x-envelope-hub-token") == "fixture-hub-11974":
                H.count += 1; now = int(time.time())
                code, out = 201, {"token": "hc1.minted%d.%064d" % (H.count, H.count), "kind": "hub", "name": "hub", "iat": now, "exp": now + int(cfg("life", "86400"))}
            else: code, out = (403 if mode == "ok" else int(mode)), {"error": "fixture"}
        elif auth.startswith("hc1.") and cfg("reject", "") in ("all", auth): code, out = 401, {"error": "unauthorized"}
        with open(os.path.join(root, "reqs"), "a") as f:
            f.write("%s %s %s %d %s\n" % (self.command, self.path, auth, code, body))
        b = json.dumps(out, separators=(",", ":")).encode()
        self.send_response(code); self.send_header("Content-Length", str(len(b))); self.end_headers(); self.wfile.write(b)
    do_GET = do_POST = do_PUT = _do
s = http.server.HTTPServer(("127.0.0.1", 0), H)
open(os.path.join(root, "port"), "w").write(str(s.server_address[1]))
s.serve_forever()
PY
( trap - EXIT; exec python3 -I "$T/srv/stub.py" "$T/srv" ) & SRV=$!
WPID=""
__ct_exit() { local rc=$?
              [ "${__scratch_owner_pid:-}" = "${BASHPID:-$$}" ] || return 0
              kill "$SRV" ${WPID:+"$WPID"} 2>/dev/null; scratch_cleanup; exit "$rc"; }
trap __ct_exit EXIT
i=0; while [ ! -s "$T/srv/port" ] && [ "$i" -lt 100 ]; do sleep 0.05; i=$((i + 1)); done  # soak-ok: the step of a bounded wait that ends when the port file exists
[ -s "$T/srv/port" ] || { echo "FAIL: the stub did not start"; exit 1; }
URL="http://127.0.0.1:$(cat "$T/srv/port")"

# Every exec of curl and of the usual helpers is logged with its argv.
for c in curl mktemp rm mv cat date stat jq mkdir; do
  real=$(type -P "$c") || continue
  printf '#!/bin/bash\n[ -z "${EXECLOG:-}" ] || { a="%s $*"; printf "%%s\\n" "${a//$\x27\\n\x27/ }" >> "$EXECLOG"; }\nexec %s "$@"\n' "$c" "$real" > "$T/fakebin/$c"
  chmod +x "$T/fakebin/$c"
done

CACHE="$T/state/caller-token"
fresh() { # a clean client and stub
  rm -f "$T"/state/caller-token* "$T"/srv/{mint,life,reject} "$T"/logs/*; : > "$T/srv/reqs"; : > "$T/exec"
}
call() { # call [ENV=v ...] -- <snippet>: prints its stdout, then |rc=N
  local envs=(); while [ "$1" != -- ]; do envs+=("$1"); shift; done; shift
  env -i HOME="$T/home" PATH="$T/fakebin:$PATH" HARNESS="$T" HARNESS_DEPLOYMENT_FILE="$HERE/bin/lib/deployment.sh" TMPDIR="$T/tmp" \
    HARNESS_SECRET="$SECRET" JOBS_URL="$URL" JOBS_RETRIES=0 LOGTO="$T/exec" ${envs[@]+"${envs[@]}"} \
    bash -c "set -u; . \"$T/bin/jobs-client.sh\"; export EXECLOG=\"\$LOGTO\"; $1; echo \"|rc=\$?\"" 2>"$T/stderr"
}
hub() { call ENVELOPE_HUB_TOKEN="$HUBTOK" "$@"; }
mints() { grep -c '^POST /api/caller/tokens ' "$T/srv/reqs"; }
bearers() { grep -v ' /api/caller/tokens ' "$T/srv/reqs" | awk '{print $3 ":" $4}' | sed 's/\.0*[0-9]*:/:/' | paste -sd' ' -; }
tok() { printf 'hc1.%s.%064d' "$1" 7; }
now=$(date +%s)
put() { printf '%s %s %s\n' "$1" "$2" "$3" > "${4:-$CACHE}"; chmod 600 "${4:-$CACHE}"; }
OKOUT='{"ok":true}|rc=0'

# K1
fresh; is K1 "$(call -- '_jobs_req GET /api/jobs')" "$OKOUT"
is "K1 bearer" "$(bearers)" "$SECRET:200"; is "K1 mints" "$(mints)" 0
[ ! -e "$CACHE" ] && ok || bad "K1 wrote a cache"
is "K1 caller_token" "$(call -- 'caller_token')" "|rc=1"

# K2
fresh; is K2 "$(hub -- '_jobs_req GET /api/jobs; _jobs_req GET /api/jobs')" '{"ok":true}{"ok":true}|rc=0'
is "K2 bearers" "$(bearers)" "hc1.minted1:200 hc1.minted1:200"; is "K2 one mint" "$(mints)" 1
grep -qF "POST /api/caller/tokens $SECRET 201 {\"kind\":\"hub\",\"name\":\"hub\",\"projects\":[\"*\"]}" "$T/srv/reqs" && ok || bad "K2 the mint request: $(cat "$T/srv/reqs")"
is "K2 mode" "$(stat -c %a "$CACHE")" 600
grep -qE '^[0-9]+ [0-9]+ hc1\.minted1\.[0-9]{64}$' "$CACHE" && ok || bad "K2 cache line: $(cat "$CACHE")"
is "K2 a second process reads the cache" "$(call -- '_jobs_req GET /api/jobs')" "$OKOUT"; is "K2 still one mint" "$(mints)" 1
is "K2 only the cache is left" "$(ls "$T/state" | grep caller | tr '\n' ' ')" "caller-token "

# K3
fresh; put "$now" $((now + 9000)) "$(tok live)"
printf '{"f":1}' > "$T/body.json"
is K3 "$(hub -- "_jobs_req GET /api/jobs >/dev/null; _jobs_req POST /api/jobs '{}' >/dev/null; _jobs_req_file POST /api/jobs \"$T/body.json\" >/dev/null")" "|rc=0"
is "K3 bearers" "$(bearers)" "hc1.live:200 hc1.live:200 hc1.live:200"
is "K3 execs" "$(awk '{print $1}' "$T/exec" | sort | uniq -c | tr -s ' ')" " 3 curl"

# K4
for snip in '_jobs_req GET /api/jobs' "_jobs_req POST /api/jobs '{\"a\":1}'" "_jobs_req_file POST /api/jobs \"$T/body.json\""; do
  fresh; put $((now - 1000)) $((now + 9000)) "$(tok old)"; tok old > "$T/srv/reject"
  is "K4 $snip" "$(hub -- "$snip")" "$OKOUT"
  is "K4 bearers: $snip" "$(bearers)" "hc1.old:401 hc1.minted$(cut -d' ' -f3 "$CACHE" | sed 's/hc1\.minted//; s/\..*//'):200"
  is "K4 mints: $snip" "$(mints)" 1
done
fresh; put $((now - 1000)) $((now + 9000)) "$(tok old)"; tok old > "$T/srv/reject"
is "K4 a box, no hub token" "$(call -- '_jobs_req GET /api/jobs')" "$OKOUT"
is "K4 a box falls to the old bearer" "$(bearers)" "hc1.old:401 $SECRET:200"
[ ! -e "$CACHE" ] && ok || bad "K4 the refused token stayed in the cache"

# K5
fresh; echo all > "$T/srv/reject"
is K5 "$(hub -- '_jobs_req GET /api/jobs; for i in 1 2 3; do _jobs_req GET /api/jobs; done')" '{"ok":true}{"ok":true}{"ok":true}{"ok":true}|rc=0'
is "K5 mints" "$(mints)" 1
is "K5 bearers" "$(bearers | cut -d' ' -f2-)" "$SECRET:200 $SECRET:200 $SECRET:200 $SECRET:200"
echo $((now - 61)) > "$T/state/caller-token.wait"
is "K5 after the window" "$(hub -- '_jobs_req GET /api/jobs')" "$OKOUT"; is "K5 one more mint" "$(mints)" 2
fresh; echo all > "$T/srv/reject"; put $((now - 1000)) $((now + 9000)) "$(tok old)"
is "K5 an old token, then every token refused" "$(hub -- '_jobs_req GET /api/jobs')" "|rc=1"
is "K5 one more try, not two" "$(bearers | wc -w)" 2
is "K5 the next call works" "$(hub -- '_jobs_req GET /api/jobs')" "$OKOUT"; is "K5 mints after that" "$(mints)" 1

# K6
fresh; echo 404 > "$T/srv/mint"
is K6 "$(hub -- '_jobs_req GET /api/jobs; _jobs_req GET /api/jobs')" '{"ok":true}{"ok":true}|rc=0'
is "K6 bearers" "$(bearers)" "$SECRET:200 $SECRET:200"; is "K6 one mint tried" "$(mints)" 1
grep -q 'caller token: mint failed, http=404' "$T/logs/jobs-client.log" && ok || bad "K6 no log line"
[ ! -e "$T/logs/ALERTS.log" ] && ok || bad "K6 a failed mint paged: $(cat "$T/logs/ALERTS.log")"
rm -f "$T/srv/mint"; echo $((now - 61)) > "$T/state/caller-token.wait"
is "K6 recovery" "$(hub -- '_jobs_req GET /api/jobs')" "$OKOUT"
case "$(bearers)" in *" hc1.minted"*:200) ok ;; *) bad "K6 no recovery: $(bearers)" ;; esac
fresh; echo $((now + 9999)) > "$T/state/caller-token.wait"
hub -- '_jobs_req GET /api/jobs' >/dev/null; is "K6 a wait stamp from the future does not hold" "$(mints)" 1

# K7: life 1000 s. 260 left is over a quarter, 200 left is under.
fresh; put $((now - 740)) $((now + 260)) "$(tok live)"; hub -- '_jobs_req GET /api/jobs' >/dev/null
is "K7 over a quarter" "$(bearers) $(mints)" "hc1.live:200 0"
fresh; put $((now - 800)) $((now + 200)) "$(tok live)"; hub -- '_jobs_req GET /api/jobs' >/dev/null; is "K7 under a quarter" "$(mints)" 1
case "$(bearers)" in hc1.minted*) ok ;; *) bad "K7 sent $(bearers)" ;; esac
fresh; echo 500 > "$T/srv/mint"; put $((now - 800)) $((now + 200)) "$(tok live)"; hub -- '_jobs_req GET /api/jobs; _jobs_req GET /api/jobs' >/dev/null
is "K7 a failed renewal keeps the live token" "$(bearers) $(mints)" "hc1.live:200 hc1.live:200 1"
fresh; echo 500 > "$T/srv/mint"; put $((now - 800)) $((now - 1)) "$(tok dead)"; hub -- '_jobs_req GET /api/jobs' >/dev/null
is "K7 an expired token is never sent" "$(bearers)" "$SECRET:200"
fresh; echo 'garbage here' > "$CACHE"; call -- '_jobs_req GET /api/jobs' >/dev/null; is "K7 a torn cache" "$(bearers)" "$SECRET:200"

# K8
fresh; hub JOBS_CALLER_PURPOSE=chat -- '_jobs_req GET /api/jobs' >/dev/null; hub -- '_jobs_req GET /api/jobs' >/dev/null
is "K8 two files" "$(ls "$T/state" | grep caller | tr '\n' ' ')" "caller-token caller-token.chat "
grep -qF '"projects":["*"],"job":"chat"}' "$T/srv/reqs" && ok || bad "K8 the mint names no job"
is "K8 chat is not the plain token" "$(call -- '[ "$(caller_token)" != "$(caller_token chat)" ]')" "|rc=0"
for p in wait Chat 'a b' ../x a.b; do is "K8 purpose [$p]" "$(hub "P=$p" -- 'caller_token "$P"')" "|rc=1"; done

# K9
fresh; put "$now" $((now + 9000)) "$(tok live)"
for p in "POST /webhooks/board" "GET /api/ci/suite-durations?x=1" "PUT /api/ci/test-tiers" "POST /api/suite-results/lookup" "PUT /api/suite-results" "GET /api/hosted-board/p1/boards"; do
  : > "$T/srv/reqs"; call -- "_jobs_req $p" >/dev/null; is "K9 open: $p" "$(bearers)" "$SECRET:200"
done
for p in "POST /api/hosted-board-admin/setup" "POST /api/hosted-board-webhooks/drain" "GET /api/suite-results/passes?repo=x" "GET /api/jobs"; do
  : > "$T/srv/reqs"; call -- "_jobs_req $p" >/dev/null; is "K9 gated: $p" "$(bearers)" "hc1.live:200"
done
: > "$T/srv/reqs"; call -- "_jobs_req_file PUT /api/suite-results \"$T/body.json\"" >/dev/null; is "K9 open, _jobs_req_file" "$(bearers)" "$SECRET:200"

# K10
: > "$T/srv/reqs"; hub HARNESS_CALLER_TOKEN="$(tok env)" -- '_jobs_req GET /api/jobs' >/dev/null; is "K10 env wins" "$(bearers) $(mints)" "hc1.env:200 0"
tok env > "$T/srv/reject"; : > "$T/srv/reqs"
is "K10 a refused env token" "$(call HARNESS_CALLER_TOKEN="$(tok env)" -- '_jobs_req GET /api/jobs')" "$OKOUT"; is "K10 bearers" "$(bearers)" "hc1.env:401 $SECRET:200"
[ -s "$CACHE" ] && ok || bad "K10 a refused env token dropped the cache"
fresh; call HARNESS_CALLER_TOKEN=$'hc1.x\nx-evil: 1' -- '_jobs_req GET /api/jobs' >/dev/null; is "K10 a value that is no token is not sent" "$(bearers)" "$SECRET:200"

# K11
fresh; tok old > "$T/srv/reject"; put $((now - 1000)) $((now + 9000)) "$(tok old)"
hub -- "_jobs_req GET /api/jobs; _jobs_req_file POST /api/jobs \"$T/body.json\"" >/dev/null
echo 500 > "$T/srv/mint"; rm -f "$CACHE"; hub -- '_jobs_req GET /api/jobs' >/dev/null
[ "$(grep -c '^curl ' "$T/exec")" -ge 5 ] && ok || bad "K11 not vacuous: $(cat "$T/exec")"
[ -s "$T/logs/jobs-client.log" ] && ok || bad "K11 not vacuous: no log"
LEAK=$(grep -rlE "hc1\.|$SECRET|$HUBTOK" "$T/exec" "$T/logs" "$T/tmp" "$T/stderr"); is "K11 leaks" "$LEAK" ""

# K12
fresh; mv "$T/bin/lib/caller-token.sh" "$T/ct.away"
is K12 "$(hub -- "_jobs_req GET /api/jobs; _jobs_req_file POST /api/jobs \"$T/body.json\"")" '{"ok":true}{"ok":true}|rc=0'
is "K12 bearers" "$(bearers)" "$SECRET:200 $SECRET:200"; is "K12 stderr" "$(cat "$T/stderr")" ""
mv "$T/ct.away" "$T/bin/lib/caller-token.sh"

# K13: the real bin/state-backup.sh against a directory bucket.
B="$T/bk"; mkdir -p "$B/env" "$B/state" "$B/logs" "$B/bin" "$T/bkbin" "$T/s3"
printf '#!/bin/bash\ncat\n' > "$T/bkbin/age"
cat > "$T/bkbin/aws" <<SH
#!/bin/bash
v=\$2; k=; b=; while [ \$# -gt 0 ]; do case \$1 in --key) k=\$2;; --body) b=\$2;; esac; shift; done
o="$T/s3/\${k//\//_}"
case \$v in put-object) cp "\$b" "\$o"; echo '{}';; head-object) [ -f "\$o" ] || exit 254; echo "{\"ContentLength\":\$(stat -c%s "\$o")}";; *) echo '{"Contents":[]}';; esac
SH
REALTAR=$(type -P tar)
printf '#!/bin/bash\nA=(); for a in "$@"; do [ -n "${KEEP_CT:-}" ] && [[ "$a" == --exclude=state/caller-token* ]] || A+=("$a"); done\nexec %s "${A[@]}"\n' "$REALTAR" > "$T/bkbin/tar"
command -v zstd >/dev/null 2>&1 || printf '#!/bin/bash\nexec cat\n' > "$T/bkbin/zstd"
chmod +x "$T"/bkbin/*
printf 'BACKUP_S3_ENDPOINT=https://s3.test.invalid\nBACKUP_S3_ACCESS_KEY_ID=fixture\nBACKUP_S3_SECRET_ACCESS_KEY=fixture\nBACKUP_AGE_RECIPIENT=fixture\n' > "$B/env/global.env"
echo small > "$B/state/box-id"
for s in '' .chat .wait .99.tmp; do tok backed > "$B/state/caller-token$s"; done
backup() { env PATH="$T/bkbin:$PATH" HARNESS="$B" HARNESS_ROOT="$B" HARNESS_CHECKOUT="$T/none" ORCHESTRATOR_DIR="$T/none" ETC_HARNESS_ENV="$T/none" BACKUP_NOW="$1" "${@:2}" bash "$HERE/bin/state-backup.sh"; }
backup 1789514400 >"$T/bk1" 2>&1; is "K13 rc" "$?" 0
OBJ=$(ls "$T"/s3/* 2>/dev/null | head -1)
LIST=$(PATH="$T/bkbin:$PATH" "$REALTAR" --zstd -tf "$OBJ" 2>&1)
grep -qx state/box-id <<<"$LIST" && ok || bad "K13 not vacuous: $LIST"
grep -q caller-token <<<"$LIST" && bad "K13 the token left the box: $LIST" || ok
tok rotated > "$B/state/caller-token"; touch -d @1789514460 "$B/state/caller-token"
backup 1789515300 >"$T/bk2" 2>&1
grep -q 'skip: inputs unchanged' "$B/logs/state-backup.log" && ok || bad "K13 a new token alone shipped a new object: $(tail -2 "$B/logs/state-backup.log")"
rm -f "$T"/s3/*; backup 1789516200 KEEP_CT=1 BACKUP_FORCE=1 >"$T/bk3" 2>&1; is "K13 leak check rc" "$?" 1
grep -q leak-check "$B/logs/ALERTS.log" && ok || bad "K13 no leak-check alert"
is "K13 nothing uploaded" "$(ls "$T/s3")" ""

# K14: the real lane against a stub curl that hands it a foreign and an owned row.
L="$T/lane"; mkdir -p "$L/state" "$L/env" "$L/logs" "$L/locks" "$T/lanebin"
scratch_install_closure bin/box-console-commands.sh "$L" >/dev/null || bad "K14 closure install"
scratch_install_closure bin/jobs-client.sh "$L" >/dev/null || bad "K14 jobs-client closure"
scratch_install_closure bin/box-for.sh "$L" >/dev/null || bad "K14 box-for closure"
echo project-4 > "$L/state/box-id"
printf 'JOBS_URL=https://jobs.invalid\nHARNESS_SECRET=%s\n' "$SECRET" > "$L/env/global.env"
printf 'proj-a Org/a https://a.example /api/board 2 box-project-4-1\nproj-b Org/b https://b.example /api/board 2 box-project-3-2\n' > "$L/fleet.conf"
jq -nc '[{command_id:"foreign",box:"project-4",type:"run_triage",project:"proj-b",payload:"{}"},{command_id:"none",box:"project-4",type:"run_triage",project:null,payload:"{}"}]' > "$L/claim.json"
cat > "$T/lanebin/curl" <<'SH'
#!/bin/bash
u="${!#}"; b=; while [ $# -gt 0 ]; do [ "$1" = --data-binary ] && b=$2; shift; done
case "$u" in
  */claim) if [ -f "$LANE/claim.json" ]; then cat "$LANE/claim.json"; rm -f "$LANE/claim.json"; else printf '[]'; fi; printf '\n200\n' ;;
  */result) printf '%s %s\n' "${u##*box-console-commands/}" "$b" >> "$LANE/results"; printf '{"ok":true}\n200\n' ;;
  *) printf '{}\n404\n' ;;
esac
SH
printf '#!/bin/bash\nexit 0\n' > "$T/lanebin/sleep"
printf '#!/bin/bash\necho ran >> "$LANE/ran"\n' > "$L/bin/run-triage.sh"
chmod +x "$T"/lanebin/* "$L/bin/run-triage.sh"
env -i HOME="$T/home" PATH="$T/lanebin:$PATH" LANE="$L" HARNESS="$L" FLEET_CONF="$L/fleet.conf" ETC_HARNESS_ENV="$T/none" TMPDIR="$T/tmp" \
  HARNESS_DEPLOYMENT_FILE="$HERE/bin/lib/deployment.sh" bash "$L/bin/box-console-commands.sh" >"$L/out" 2>&1
grep -q '^foreign/result .*"ok":0,"result":"refused: proj-b is not owned by project-4"' "$L/results" 2>/dev/null && ok || bad "K14 foreign project: $(cat "$L/results" "$L/out" 2>/dev/null)"
grep -q '^none/result .*"ok":0,"result":"refused:' "$L/results" 2>/dev/null && ok || bad "K14 no project: $(cat "$L/results" 2>/dev/null)"
[ ! -e "$L/ran" ] && ok || bad "K14 a refused row ran"

# K15: the real worker over HTTP.
if ! command -v node >/dev/null 2>&1; then bad "K15 node is not on PATH"; else
  bash "$HERE/bin/compose-test-catalogs.sh" >/dev/null 2>"$T/compose.err" || bad "K15 catalogs: $(cat "$T/compose.err")"
  cat > "$T/srv/worker.mjs" <<'JS'
import { createServer } from 'node:http';
import { writeFileSync } from 'node:fs';
const [, , root, out] = process.argv;
const worker = (await import(`${root}/worker/jobs/src/index.js`)).default;
const { openDb } = await import(`${root}/worker/jobs/test/lib/d1-sqlite.bh-1030.js`);
const { DB } = await openDb();
const env = { DB, HARNESS_SECRET: 'fixture-sek-11974', ENVELOPE_HUB_TOKEN: 'fixture-hub-11974', HUMAN_VERDICT_SIG_KEY: 'sig-key-fixture-11974' };
const s = createServer((req, res) => {
  const c = []; req.on('data', (d) => c.push(d)); req.on('end', async () => {
    const headers = Object.fromEntries(Object.entries(req.headers).filter(([k]) => k !== 'content-length'));
    const r = await worker.fetch(new Request(`http://jobs.invalid${req.url}`, { method: req.method, headers, body: req.method === 'GET' ? undefined : Buffer.concat(c) }), env);
    res.writeHead(r.status); res.end(await r.text());
  });
});
s.listen(0, '127.0.0.1', () => writeFileSync(out, String(s.address().port)));
JS
  ( trap - EXIT; exec node --no-warnings "$T/srv/worker.mjs" "$HERE" "$T/srv/wport" 2>"$T/srv/werr" ) & WPID=$!
  i=0; while [ ! -s "$T/srv/wport" ] && [ "$i" -lt 400 ]; do sleep 0.05; i=$((i + 1)); done  # soak-ok: the step of a bounded wait that ends when the port file exists
  if [ ! -s "$T/srv/wport" ]; then bad "K15 the worker did not start: $(cat "$T/srv/werr")"; else
    fresh; W="http://127.0.0.1:$(cat "$T/srv/wport")"
    FWD=". \"$HERE/bin/lib/jobs/box-console-commands.sh\"; box_ccmd_forward c1 box-a chat project-3 '{}' | jq -r .created"
    # The create rule is unmarked until the hub holds its token (BH-11978 marks it):
    # today's hub, with no hub token, still queues with the old bearer.
    is "K15 no hub token: queued as before" "$(call JOBS_URL="$W" -- "${FWD/ c1 / c0 }")" $'true\n|rc=0'
    is "K15 the hub: queued" "$(hub JOBS_URL="$W" -- "$FWD")" $'true\n|rc=0'
    is "K15 whoami" "$(call JOBS_URL="$W" -- "_jobs_req GET /api/caller/whoami | jq -c '[.kind,.name]'")" $'["hub","hub"]\n|rc=0'
    is "K15 the row" "$(hub JOBS_URL="$W" -- "_jobs_req GET /api/box-console-commands/c1 | jq -r .command.status")" $'queued\n|rc=0'
  fi
fi

echo "caller-token.bh-11954: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
