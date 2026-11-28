# shellcheck shell=bash
# tests/lib/human-gate-harness.sh — the shared rig of the BH-9581 human-gate
# suites (the BH-9580 rig of tests/human-gate-format.bh-9559-test.sh, made
# reusable). Source it AFTER tests/lib/scratch.sh, with DIR (the repo root),
# T (the scratch dir) and the suite's ok/bad/done_ defined:
#
#   . "$(dirname "$0")/lib/human-gate-harness.sh" || exit 1
#   hgh_setup <entry script>...   the scratch harness $H with each script's
#                                 closure, the REAL jobs worker behind a fake
#                                 curl (file-backed node:sqlite D1 with the
#                                 composed jobs schema), fake gh, fake
#                                 lane-alert.sh / alert-line.sh /
#                                 archie-tg-send.sh / queue-line-put.sh /
#                                 trk (the tracker seam).
#                                 rc 0 ready; rc 3 = SKIP (no node:sqlite).
#   sql <statement>               rows, tab-separated, NULL for null.
#   setrow <key> <value>          one settings row.
#   gh_route <substring> <json>   the fake gh prints <json> for a call whose
#                                 argv holds <substring> (first match wins).
#   reqs <METHOD path-regex>      how many jobs requests matched.
# Logs: $T/req.log (jobs requests), $T/gh.log (gh argv), $T/gh.bodies (gh
# --input bodies), $T/alert.log, $T/tg.log, $T/qlp.log, $T/trk.log (bin/trk
# argv), $T/trk.bodies (the posted bodies), $T/order.log (trk and qlp calls in
# order).
# Fault switches: touch $T/outage (the worker is down), $T/gh-fail-post
# (every gh POST to .../comments fails), $T/gh-fail-read (every `gh api -i`
# read, the gh_rest shape, answers 502), $T/route404.<name> (any jobs request
# whose path holds <name> answers 404), $T/trk-fail (bin/trk answers rc 1).

hgh_setup() {
  local L
  command -v jq >/dev/null || return 3
  command -v node >/dev/null 2>&1 && node -e 'require("node:sqlite")' >/dev/null 2>&1 || return 3
  HARNESS_TEST_SANDBOX=1 "$DIR/bin/lanes-build.sh" --root "$DIR" --write >"$T/lb.out" 2>&1 || { echo "setup: lanes-build: $(tail -3 "$T/lb.out")"; return 1; }
  [ -f "$DIR/catalog/llm-sites.json" ] || (cd "$DIR" && bin/llm-sites-build.sh --compose) >"$T/ls.out" 2>&1 || return 1
  [ -f "$DIR/catalog/context-budgets.json" ] || (cd "$DIR" && bin/context-budgets-build.sh --compose) >"$T/cb.out" 2>&1 || return 1
  export HG_T="$T" HG_DB="$T/d1.sqlite" NODE_OPTIONS=--no-warnings
  cat >"$T/init.mjs" <<EOF
import { readFileSync } from 'node:fs';
import { DatabaseSync } from 'node:sqlite';
import { jobsSchemaFile } from '$DIR/worker/jobs/test/lib/jobs-schema.js';
new DatabaseSync(process.env.HG_DB).exec(readFileSync(jobsSchemaFile(), 'utf8'));
EOF
  cat >"$T/drv.mjs" <<EOF
import { DatabaseSync } from 'node:sqlite';
import worker from '$DIR/worker/jobs/src/index.js';
import { d1 } from '$DIR/worker/jobs/test/lib/d1-sqlite.bh-1030.js';
const db = new DatabaseSync(process.env.HG_DB);
const [method, url, body] = process.argv.slice(2);
const res = await worker.fetch(new Request(url, {
  method, headers: { authorization: 'Bearer fixture-secret-9581', 'content-type': 'application/json' },
  body: body ? body : undefined,
}), { DB: d1(db), HARNESS_SECRET: 'fixture-secret-9581' });
process.stdout.write((await res.text()) + '\n' + res.status);
EOF
  node "$T/init.mjs" || { echo "setup: the jobs schema did not apply"; return 1; }
  mkdir -p "$T/fakebin"
  cat >"$T/fakebin/curl" <<'STUB'
#!/bin/bash
URL=""; BODY=""; M=GET
while [ $# -gt 0 ]; do
  case "$1" in --data-binary|-d|--data) BODY="$2"; shift 2 ;; -X) M="$2"; shift 2 ;; http*://*) URL="$1"; shift ;; *) shift ;; esac
done
case "$URL" in https://jobs.test*) ;; *) exit 22 ;; esac
case "$BODY" in @-) BODY=$(cat) ;; @*) BODY=$(cat "${BODY#@}") ;; esac
P="${URL#https://jobs.test}"
printf '%s %s\n' "$M" "$P" >> "$HG_T/req.log"
[ -e "$HG_T/outage" ] && exit 7
for f in "$HG_T"/route404.*; do
  [ -e "$f" ] || continue
  case "$P" in *"${f##*/route404.}"*) printf '{"error":"not found"}\n404'; exit 0 ;; esac
done
exec flock "$HG_DB.lock" node "$HG_T/drv.mjs" "$M" "$URL" "$BODY"
STUB
  cat >"$T/fakebin/gh" <<'STUB'
#!/bin/bash
A="$*"; IN=""
case " $A " in *" --input - "*) IN=$(cat) ;; esac
# A `-F body=@<file>` post (the tracker adapter's trk_gh_comment through
# gh_rest) is logged as the same {"body": ...} line an `--input -` post is.
for a in "$@"; do case "$a" in body=@*) IN=$(jq -nc --rawfile b "${a#body=@}" '{body: $b}') ;; esac; done
printf '%s\n' "$A" >> "$HG_T/gh.log"
[ -n "$IN" ] && printf '%s\n' "$IN" >> "$HG_T/gh.bodies"
# `gh api -i` (gh_rest, bin/lib/gh-rest.sh) reads a status line first.
I=0; case " $A " in *" -i "*) I=1 ;; esac
case "$A" in *"-X POST"*/comments*)
  if [ -e "$HG_T/gh-fail-post" ]; then [ "$I" = 1 ] && printf 'HTTP/2.0 502 Bad Gateway\r\n\r\n{}\n'; exit 1; fi
  [ "$I" = 1 ] && printf 'HTTP/2.0 201 Created\r\n\r\n'; echo '{"id":1}'; exit 0 ;; esac
case "$A" in *"-X POST"*/labels*) [ "$I" = 1 ] && printf 'HTTP/2.0 200 OK\r\n\r\n'; echo '[]'; exit 0 ;; esac
case " $A " in *" -i "*) [ -e "$HG_T/gh-fail-read" ] && { printf 'HTTP/2.0 502 Bad Gateway\r\n\r\n{}\n'; exit 1; }
                         printf 'HTTP/2.0 200 OK\r\n\r\n' ;; esac
if [ -f "$HG_T/gh-routes.tsv" ]; then
  while IFS=$'\t' read -r sub file; do
    case "$A" in *"$sub"*) cat "$file"; exit 0 ;; esac
  done < "$HG_T/gh-routes.tsv"
fi
echo '[]'
STUB
  chmod +x "$T/fakebin/curl" "$T/fakebin/gh"
  : > "$T/req.log"; : > "$T/gh.log"; : > "$T/gh.bodies"
  H="$T/h"
  mkdir -p "$H/bin/lib" "$H/env" "$H/logs" "$H/state" "$H/builds" "$H/flags" "$H/locks" "$H/prompts"
  for L in bin/jobs-client.sh bin/lib/human-gate.sh bin/lib/human-gate-release.d/plan.sh \
           bin/lib/human-gate-release.d/conductor.sh bin/lib/human-gate-release.d/tackler.sh \
           bin/lib/human-gate-release.d/needs-human.sh bin/fleet-conf.sh \
           bin/lib/needs-human/release.sh bin/lib/gh-rest.sh bin/lib/gh-app-auth.sh \
           bin/lib/harness-self.sh bin/lib/keyed-wake.sh "$@"; do
    ( cd "$DIR" && scratch_install_closure "$L" "$H" ) >/dev/null || { echo "setup: could not install $L"; return 1; }
  done
  for L in $(cd "$DIR" && printf '%s ' bin/lib/jobs/*.sh bin/jobs-client.d/*.sh); do
    ( cd "$DIR" && scratch_install_closure "$L" "$H" ) >/dev/null || { echo "setup: could not install $L"; return 1; }
  done
  printf 'HARNESS_SECRET=fixture-secret-9581\nJOBS_URL=https://jobs.test\n' > "$H/env/global.env"
  local f
  for f in queue-line-put.sh:qlp lane-alert.sh:alert alert-line.sh:alert archie-tg-send.sh:tg; do
    printf '#!/bin/bash\nprintf "%%s\\n" "$*" >> "%s/%s.log"\n' "$T" "${f#*:}" > "$H/bin/${f%%:*}"
    chmod +x "$H/bin/${f%%:*}"
  done
  # The tracker seam hgr_plan posts a console answer through (bin/trk, the
  # BH-9581 refute review): argv to trk.log, the body to trk.bodies, and one
  # "trk <argv>" line to order.log beside queue-line-put's "qlp <argv>", so a
  # suite can prove the post came BEFORE the requeue. $T/trk-fail: rc 1.
  cat >"$H/bin/trk" <<STUB
#!/bin/bash
printf '%s\n' "\$*" >> "$T/trk.log"; printf 'trk %s\n' "\$*" >> "$T/order.log"
[ "\$4" = --body-file ] && { cat "\$5"; echo; } >> "$T/trk.bodies"
[ -e "$T/trk-fail" ] && exit 1
exit 0
STUB
  printf '#!/bin/bash\nprintf "%%s\\n" "$*" >> "%s/qlp.log"; printf "qlp %%s\\n" "$*" >> "%s/order.log"\n' "$T" "$T" > "$H/bin/queue-line-put.sh"
  chmod +x "$H/bin/trk" "$H/bin/queue-line-put.sh"
  : > "$T/qlp.log"; : > "$T/alert.log"; : > "$T/tg.log"; : > "$T/trk.log"; : > "$T/trk.bodies"; : > "$T/order.log"
  export HARNESS="$H" FLEET_CONF="$DIR/fleet.conf" HARNESS_ENV_DIR="$H/env" HARNESS_TEST_SANDBOX=1 \
    HARNESS_SECRET=fixture-secret-9581 JOBS_URL=https://jobs.test JOBS_RETRIES=0 LANE_GATE_DISABLE=1 JOBS_SETTINGS_CACHE_S=0 \
    PATH="$T/fakebin:$PATH" GH_TOKEN_LIVE_FILE="$T/no-such-token"
  unset GH_TOKEN HG_JOBS_CLIENT HG_ANSWERED_BY HG_REASON HG_ANSWERER 2>/dev/null
  return 0
}

sql() { node -e '
  const { DatabaseSync } = require("node:sqlite");
  const db = new DatabaseSync(process.env.HG_DB);
  const r = db.prepare(process.argv[1]).all();
  for (const row of r) console.log(Object.values(row).map((v) => v === null ? "NULL" : v).join("\t"));' "$1"; }
setrow() { sql "INSERT INTO settings (key,value,note,actor,updated_at) VALUES ('$1','$2','test','test','2026-11-13T00:00:00Z')
  ON CONFLICT(key) DO UPDATE SET value=excluded.value RETURNING key" >/dev/null; }
# hgh_seq — the next number of a per-scratch sequence (a file, so it counts
# across subshells). Unique ids without $RANDOM (D48).
hgh_seq() { local n; n=$(( $(cat "$T/hgh-seq" 2>/dev/null || echo 0) + 1 )); echo "$n" > "$T/hgh-seq"; echo "$n"; }
gh_route() { local f; f="$T/ghr.$(hgh_seq).json"; printf '%s\n' "$2" > "$f"; printf '%s\t%s\n' "$1" "$f" >> "$T/gh-routes.tsv"; }
reqs() { grep -cE "^$1" "$T/req.log"; }
# gate <repo> <key> <lane> <reason> <class> <deadline-iso|NULL> [created] [status] — one row, id on stdout.
gate() {
  local dl="'$6'"; [ "$6" = NULL ] && dl=NULL
  sql "INSERT INTO human_gates (repo,key,lane,reason,gate_class,question,question_fp,recommended,reasons_json,default_answer,deadline_at,status,created_at)
       VALUES ('$1','$2','$3','$4','$5','Question for $2 $3?','fp-$2-$3-$(hgh_seq)','the recommended answer','[\"r1\"]','the default answer',$dl,'${8:-open}','${7:-2026-11-12T00:00:00Z}') RETURNING id"
}
iso() { date -u -d "@$(( $(date -u +%s) + $1 ))" +%Y-%m-%dT%H:%M:%SZ; }
