#!/bin/bash
# tests/argv-fleet-bearer.bh-11951-test.sh — the 16 scripts that sent the fleet
# bearer as a curl argument now send it through bin/lib/curl-auth.sh (BH-11971,
# finding F261). `ps` shows every process's argv to every user of the machine.
#
# One case per script. It runs the REAL script (or the real lib function) on its
# real call path in a scratch harness, with curl as a recording stub. Each case
# runs twice:
#   A  lib present: every console URL the case names got at least one call whose
#      HEADER CHANNEL (-H @file) holds the exact bearer, and no argument of any
#      call holds the token. 0 calls is a FAIL, never a skip.
#   B  bin/lib/curl-auth.sh removed: the console gets 0 calls, no argument holds
#      the token, and the script takes the exit it takes on a failed request.
#
# Three scripts hard-code HARNESS=/root/harness. Their scratch copy has that one
# line rewritten, so the case can never touch a live harness.
# curl, gh, npm, npx, node, getent and sleep are stubs. 0 network calls.
# Run from anywhere: HARNESS_TEST_SANDBOX=1 bash tests/argv-fleet-bearer.bh-11951-test.sh
# hub-load: stubs bin/jobs-client.sh; the curl calls under test are only reachable through the real scripts, so each script runs whole.
set -uo pipefail
. "$(dirname "$0")/lib/scratch.sh" || exit 1
. "$(dirname "$0")/lib/gh-rest-stub.bh-10688.sh" || exit 1
. "$(dirname "$0")/lib/reconcile-fixture.sh" || exit 1
DIR=$(cd "$(dirname "$0")/.." && pwd)
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); }
bad() { FAIL=$((FAIL+1)); echo "FAIL: $1"; }
eq()  { [ "$2" = "$3" ] && ok || bad "$1: want [$3] got [$2]"; }
for c in git jq flock timeout; do command -v "$c" >/dev/null || { echo "FAIL: $c is missing on this box"; exit 1; }; done

TOK=tok-fixture-11971-fleet
QATOK="1791700000.$(printf 'cd%.0s' $(seq 1 32))"
H="$T/h"; FB="$T/fakebin"; ANS="$T/ans"
mkdir -p "$H/bin/lib" "$H/env" "$H/logs" "$H/locks" "$H/state" "$H/flags" "$H/builds" "$FB" "$ANS"
printf 'CONSOLE_URL=http://console.invalid\nHARNESS_SECRET=tok-fixture-11971-fleet\nJOBS_URL=https://jobs.invalid\n' > "$H/env/global.env"
cat > "$H/fleet.conf" <<'EOF'
alpha-os Example/alpha https://a.example /api/board 2 local
EOF
export FLEET_CONF="$H/fleet.conf" HARNESS="$H" HARNESS_ENV_DIR="$H/env" HARNESS_CHECKOUT="$T/ck" LANE_GATE_DISABLE=1 \
       JOBS_RETRIES=0 ALERTS_DB_ENABLED=1 PATH="$FB:$PATH" ANS QATOK TMPDIR="$T"
export GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@example.invalid GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@example.invalid
export GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=/dev/null
unset CONSOLE_URL HARNESS_SECRET CLOUDFLARE_API_TOKEN CLOUDFLARE_ACCOUNT_ID CONSOLE_WORKER_URL FLY_MACHINES_ROWS HARNESS_REPO

# --- the recording curl: $REC/<n>.argv, $REC/<n>.hdr, one pair per call -------
# It answers by URL, honours -w and -o, and appends "\n200" for the jobs worker.
cat > "$FB/curl" <<'FAKE'
#!/bin/bash
n=$BASHPID; while ! ( set -C; : > "$REC/$n.lock" ) 2>/dev/null; do n=$((n+1)); done
tr '\0' '\n' < "/proc/$$/cmdline" > "$REC/$n.argv"
: > "$REC/$n.hdr"; w=""; o=""; url=""
while [ $# -gt 0 ]; do
  case "$1" in
    -H) case "$2" in @*) cat "${2#@}" >> "$REC/$n.hdr" ;; esac; shift ;;
    -w) w=$2; shift ;;
    -o) o=$2; shift ;;
    -d|--data-binary|-X|--max-time|-m) shift ;;
    http://*|https://*) url=$1 ;;
  esac
  shift
done
printf '%s\n' "$url" > "$REC/$n.url"
b='{}'
case "$url" in
  */api/alerts/open)        b=$(cat "$ANS/alerts.json") ;;
  */api/alerts/resolve)     b='{"ok":true,"resolved":1}' ;;
  */api/builds/stale*)      b=$(cat "$ANS/stale.json") ;;
  */api/builds/close)       b='{"ok":true,"requested":1,"updated":1}' ;;
  */api/builds/unmerged)    b=$(cat "$ANS/unmerged.json") ;;
  */api/commands/claim)     b='{"commands":[]}' ;;
  */api/qa/session)         b="{\"ok\":true,\"token\":\"$QATOK\",\"expires_at\":1791700000}" ;;
  */pages/projects/*)       b='{"success":true,"result":{"deployment_configs":{"preview":{"env_vars":{}}}}}' ;;
esac
if [ -n "$o" ]; then printf '%s' "$b" > "$o"; else printf '%s' "$b"; fi
w=${w//'\n'/$'\n'}
printf '%s' "${w//'%{http_code}'/200}"
FAKE
printf '#!/bin/bash\nexit 0\n' > "$FB/sleep"
printf '#!/bin/bash\necho "192.0.2.1 github.com"\n' > "$FB/getent"   # a failing getent makes poll-commands rewrite resolv.conf
cat > "$FB/npm" <<'EOF'
#!/bin/bash
case "$1" in ci) exit 0 ;; run) mkdir -p dist; echo '<html>' > dist/index.html; exit 0 ;; esac
exit 1
EOF
printf '#!/bin/bash\necho "Deployment complete! https://x.example.invalid"\n' > "$FB/npx"
printf '#!/bin/bash\nprintf "SCREEN / 1280 ok\\nQA COVERAGE: screens=1 flows=0 shots=1\\nQA: PASS\\n"\n' > "$FB/node"
ghfake_install "$FB/gh"
ghfake_route "$FB/gh" 'pr\ view*' --printf 'MERGED\n' --rc 0
ghfake_route "$FB/gh" '*repos/o/console-fixture/pulls*' --cat "$ANS/openprs.http" --rc 0
ghfake_route "$FB/gh" '*/comments*' --printf 'HTTP/2.0 200 OK\r\n\r\n[]' --rc 0
ghfake_route "$FB/gh" '*' --printf 'HTTP/2.0 200 OK\r\n\r\n{"state":"closed","closed_at":"2026-09-10T12:00:00Z","merged_at":"2026-09-10T12:00:00Z","merge_commit_sha":"deadbeefcafe"}' --rc 0

# --- helpers of the harness that are not under test: stubs, written first ----
# (scratch_install_closure never overwrites a file that is there.)
for s in beat.sh alert-line.sh lane-alert.sh deploy-request.sh hub-lease.sh component-of.sh; do
  printf '#!/bin/bash\nexit 0\n' > "$H/bin/$s"
done
printf '#!/bin/bash\nexit 1\n' > "$H/bin/hub-lease.sh"
printf '#!/bin/bash\necho alpha-os\n' > "$H/bin/fleet-projects-or-alert.sh"
# The jobs client: no queue rows, no jobs, one alert the flush valve claims.
cat > "$H/bin/jobs-client.sh" <<'EOF'
#!/bin/bash
queue_list() { :; }; job_rows() { :; }; job_update() { :; }; job_ledger_put() { :; }; alerts_list() { :; }; alert_resolve() { :; }
machines_rows_on() { return 1; }
setting_get() { case "$1" in deploy.*.kind) echo none ;; *) return 2 ;; esac; }
alert_flush_claim() { printf 'row1\tx\tx\talpha-os\tx\tx\tx\tx\tx\tx\tx\tcritical\ta queued alert\n'; }
alert_state_set() { printf '%s\n' "$*" >> "$ANS/state-set"; }
[ "${1:-}" = setting-get ] && exit 2
return 0 2>/dev/null || exit 0
EOF
chmod +x "$FB"/* "$H"/bin/*.sh

SCRIPTS="alert-flush alerts-medic alerts-groom alerts-hygiene-sweep alerts-merge-resolve alerts-resolve-closed-prs
  deploy-kind-resolve poll-commands push-proposal-assets reconcile-prs stale-build-reaper sweep-stale-builds
  console-preview-deploy console-postmerge-qa fleet-conf project-of lib/alerts-open-read lib/console-alert-resolve"
for s in $SCRIPTS; do
  scratch_install_closure "bin/$s.sh" "$H" >/dev/null || bad "closure of bin/$s.sh"
done
for s in alerts-medic poll-commands push-proposal-assets; do
  sed -i "s#^HARNESS=/root/harness\$#HARNESS=$H#" "$H/bin/$s.sh"
  eq "root_rewritten_$s" "$(grep -c "^HARNESS=$H\$" "$H/bin/$s.sh")" 1
  eq "no_live_root_$s" "$(grep -c '^HARNESS=/root/harness$' "$H/bin/$s.sh")" 0
done
rcfx_arm "$H" "$DIR" || bad "rcfx_arm"

# --- a checkout with one console commit and one open PR (the last two cases) --
O="$T/origin.git"; CK="$T/ck"
git init -q --bare -b main "$O"; git init -q -b main "$CK"
mkdir -p "$CK/console-ui/src" "$CK/console-ui/functions/api" "$CK/worker/jobs" "$CK/catalog"
echo '{"name":"console-ui"}' > "$CK/console-ui/package.json"; echo 1 > "$CK/console-ui/src/a.js"; echo 1 > "$CK/console-ui/functions/api/f.js"
echo '{}' > "$CK/catalog/x.json"; echo '{ "account_id": "acct-fixture" }' > "$CK/worker/jobs/wrangler.jsonc"
git -C "$CK" add -A; git -C "$CK" commit -qm base; git -C "$CK" remote add origin "$O"; git -C "$CK" push -q origin main
SHA=$(git -C "$CK" rev-parse HEAD)
git -C "$CK" checkout -q -b pr; echo 2 > "$CK/console-ui/src/a.js"; git -C "$CK" commit -qam pr
git -C "$CK" push -q origin HEAD:refs/pull/11/head; PRSHA=$(git -C "$CK" rev-parse HEAD); git -C "$CK" checkout -q main
printf 'HTTP/2.0 200 OK\r\n\r\n%s' "$(jq -nc --arg s "$PRSHA" '[{number:11,head:{ref:"ticket/x",sha:$s,repo:{full_name:"o/console-fixture"}},base:{ref:"main"}}]')" > "$ANS/openprs.http"

# --- answers ------------------------------------------------------------------
alerts() { # alerts [<akey> <project> <line>] — the console's open list
  if [ $# = 0 ]; then echo '{"alerts":[]}' > "$ANS/alerts.json"
  else jq -nc --arg k "$1" --arg p "$2" --arg l "$3" '{alerts:[{id:7,akey:$k,project:$p,line:$l}]}' > "$ANS/alerts.json"; fi
}
echo '{"ok":true,"builds":[{"bkey":"b1","project":"alpha-os","ticket_key":"AL-1","stage":"executing","updated_at":"2026-08-20T00:00:00Z","pr_url":""}]}' > "$ANS/stale.json"
echo '{"builds":[{"bkey":"alpha-os-AL-2-202609101201","pr_url":"https://github.com/Example/alpha/pull/88"}]}' > "$ANS/unmerged.json"

# --- one function per case ----------------------------------------------------
c_alert_flush()  { : > "$H/flags/alerts-db"; rm -f "$ANS/state-set"; bash "$H/bin/alert-flush.sh"; local rc=$?; rm -f "$H/flags/alerts-db"; return $rc; }
c_alerts_medic() { alerts; bash "$H/bin/alerts-medic.sh" alpha-os; }
MQLINE='Merge queue: #88 needs a hand https://github.com/Example/alpha/pull/88'
c_alerts_groom() { alerts mq-stuck:alpha-os:88 alpha-os "$MQLINE"; bash "$H/bin/alerts-groom.sh"; }
c_groom_no_read_lib() { # line 179: the read the groomer makes when alerts-open-read.sh is not on the box
  mv "$H/bin/lib/alerts-open-read.sh" "$T/aor.keep"; c_alerts_groom; local rc=$?; mv "$T/aor.keep" "$H/bin/lib/alerts-open-read.sh"; return $rc; }
c_hygiene()      { alerts auth:x fleet '[auth] box-a CLAUDE AUTH DOWN: the MCP server plugin:vercel answered 401'; bash "$H/bin/alerts-hygiene-sweep.sh" --apply; }
c_merge_resolve() { alerts alert:x alpha-os '[pipeline-health] Example/alpha #88 has lead-verdict success for 3h and is not in the merge queue'
  bash "$H/bin/alerts-merge-resolve.sh" --closed Example/alpha#88; }
c_closed_prs()   { alerts mq-stuck:alpha-os:88 alpha-os "$MQLINE"; bash "$H/bin/alerts-resolve-closed-prs.sh" Example/alpha#88; }
c_deploy_kind()  { alerts deployfail:alpha-os:abc alpha-os 'deploy failed'; bash "$H/bin/deploy-kind-resolve.sh" alpha-os; }
c_open_read()    { alerts; ( set -a; . "$H/env/global.env"; set +a; export -n HARNESS_SECRET; . "$H/bin/lib/alerts-open-read.sh"; alerts_open_read "$T/open.json" ); }
c_console_resolve() { alerts k-1 alpha-os x; ( . "$H/bin/lib/console-alert-resolve.sh"; console_alert_resolve_akey k-1 fixture ); }
c_poll()         { bash "$H/bin/poll-commands.sh"; }
c_assets()       { mkdir -p "$T/idea"; echo png > "$T/idea/desktop.png"; bash "$H/bin/push-proposal-assets.sh" pk-1 "$T/idea"; }
c_reconcile()    { scratch_rm "$H/state/reconcile-prs"; scratch_rm "$H/state/reconcile-terminal"; mkdir -p "$H/state/reconcile-prs/gone" "$H/state/reconcile-prs/failed"; bash "$H/bin/reconcile-prs.sh"; }
c_reaper()       { STALE_REAPER_ACT=1 STALE_REAPER_OPEN_PR=0 bash "$H/bin/stale-build-reaper.sh"; }
c_sweep()        { bash "$H/bin/sweep-stale-builds.sh"; }
CON() { env HARNESS_REPO=o/console-fixture GH_ETAG=0 CONSOLE_WORKER_URL=http://console.invalid CONSOLE_PAGES_URL=https://pages.example.invalid \
          HARNESS_TEST_SANDBOX=1 CONSOLE_PREVIEW_BUILD_USER=self CONSOLE_PREVIEW_BUILD_TMP="$T" "$@"; }
c_preview()      { echo 'CLOUDFLARE_API_TOKEN=cf-fixture' > "$H/env/cloudflare.env"; scratch_rm "$H/state/console-preview-deploy"
  CON CONSOLE_PREVIEW_DEPLOY=1 bash "$H/bin/console-preview-deploy.sh"; local rc=$?; rm -f "$H/env/cloudflare.env"; return $rc; }
c_postmerge()    { local q="$H/state/console-postmerge-qa"; echo 'CLOUDFLARE_API_TOKEN=cf-fixture' > "$H/env/cloudflare.env"
  scratch_rm "$q"; mkdir -p "$q/dist-$SHA"; echo '<html>' > "$q/dist-$SHA/index.html"
  CON CONSOLE_POSTMERGE_QA=1 bash "$H/bin/console-postmerge-qa.sh" "$SHA" "$q/dist-$SHA"; local rc=$?; rm -f "$H/env/cloudflare.env"; return $rc; }

# case fn | console paths that must carry the bearer | rc with the lib | rc without
CASES='c_alert_flush|/api/beat|0|0
c_alerts_medic|/api/alerts/open|0|0
c_alerts_groom|/api/alerts/open /api/alerts/resolve|0|0
c_groom_no_read_lib|/api/alerts/open /api/alerts/resolve|0|0
c_hygiene|/api/alerts/open /api/alerts/resolve|0|1
c_merge_resolve|/api/alerts/open /api/alerts/resolve|0|0
c_closed_prs|/api/alerts/open /api/alerts/resolve|0|0
c_deploy_kind|/api/alerts/open /api/alerts/resolve|0|0
c_open_read|/api/alerts/open|0|1
c_console_resolve|/api/alerts/open /api/alerts/resolve|0|3
c_poll|/api/commands/claim|0|0
c_assets|/api/proposal-asset|0|1
c_reconcile|/api/builds/unmerged /api/builds/reconcile|0|0
c_reaper|/api/builds/stale?hours=1 /api/builds/close|0|3
c_sweep|/api/builds/stale?hours=24 /api/builds/close|0|3
c_preview|/api/qa/session|0|0
c_postmerge|/api/qa/session|0|0'

leaks()   { cat "$REC"/*.argv 2>/dev/null | grep -cF -- "$TOK"; }
console() { cat "$REC"/*.url 2>/dev/null | grep -c '^http://console\.invalid/'; }
carried() { # carried <path> — calls to that console URL with the exact bearer in the header channel
  local u n=0
  for u in "$REC"/*.url; do
    [ "$(cat "$u" 2>/dev/null)" = "http://console.invalid$1" ] || continue
    grep -qxF "Authorization: Bearer $TOK" "${u%.url}.hdr" && n=$((n+1))
  done
  echo "$n"
}
run_case() { # run_case <A|B> <fn>
  export REC="$T/rec-$1-$2"; mkdir -p "$REC"
  "$2" > "$REC/out" 2>&1 < /dev/null; RC=$?
}

# --- A: the lib is on the box -------------------------------------------------
while IFS='|' read -r fn paths rcA rcB; do
  run_case A "$fn"
  eq "A_${fn}_rc" "$RC" "$rcA"
  for p in $paths; do
    [ "$(carried "$p")" -ge 1 ] && ok || bad "A_$fn: no call to $p with the bearer in the header channel (calls to it: $(cat "$REC"/*.url | grep -cxF "http://console.invalid$p"); out: $(tail -n 3 "$REC/out"))"
  done
  eq "A_${fn}_argv_leaks" "$(leaks)" 0
  [ "$fn" = c_alert_flush ] && eq A_alert_flush_delivered "$(cat "$ANS/state-set" 2>/dev/null)" "row1 new flush"
done <<<"$CASES"

# --- B: the lib is not on the box ---------------------------------------------
rm -f "$H/bin/lib/curl-auth.sh"
while IFS='|' read -r fn paths rcA rcB; do
  run_case B "$fn"
  eq "B_${fn}_rc" "$RC" "$rcB"
  eq "B_${fn}_argv_leaks" "$(leaks)" 0
  eq "B_${fn}_console_calls" "$(console)" 0
  # A claim the box could not deliver stays open, so the worker offers it again.
  [ "$fn" = c_alert_flush ] && { [ ! -e "$ANS/state-set" ] && ok || bad "B_alert_flush recorded a delivery it did not make"; }
done <<<"$CASES"

echo "argv-fleet-bearer: $PASS passed, $FAIL failed"
[ "$FAIL" = 0 ]
