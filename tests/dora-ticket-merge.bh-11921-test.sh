#!/bin/bash
# tests/dora-ticket-merge.bh-11921-test.sh: the DORA digest reports ticket
# created to merge per project, its print mode writes nothing, and the hub's
# crontab runs it at 07:00Z (BH-11921).
#
#   A1  the worker's own payload: p50, p90 and n per project, and "no data" for
#       a project with no measured merge. Never a 0 for an empty sample
#   A2  a payload without the key is n/a with its source, not "no data"
#   T3  --print and --no-send --print leave the whole root byte-identical, with
#       the worker up and down; only GET requests, no beat, no alert
#   T4  the hub crontab holds the digest line one time, behind the hub lease
#
# The jobs client, the lane gate and every lib are the real ones; the fakes are
# `curl` and `gh` on PATH (no network) and bin/beat.sh.
# hub-load: stubs bin/beat.sh, and the digest reads bin/fleet-conf.sh and bin/jobs-client.sh.
# Run: HARNESS_TEST_SANDBOX=1 bash tests/dora-ticket-merge.bh-11921-test.sh
set -uo pipefail
. "$(dirname "$0")/lib/scratch.sh" || exit 1
. "$(dirname "$0")/lib/day-boundary.sh" || exit 1
clear_boundary 86400 60 || exit 1
DIR=$(cd "$(dirname "$0")/.." && pwd)
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); }
bad() { FAIL=$((FAIL+1)); echo "FAIL: $1"; }
eq()  { if [ "$2" = "$3" ]; then ok; else bad "$1: want [$3] got [$2]"; fi; }
command -v jq >/dev/null 2>&1 || { echo "FAIL: jq is required"; exit 1; }
command -v node >/dev/null 2>&1 || { echo "FAIL: node is required"; exit 1; }
[ -f "$DIR/bin/dora-digest.sh" ] && [ -f "$DIR/bin/dora-digest.py" ] || { echo "FAIL: the digest is missing"; exit 1; }
[ -f "$DIR/bin/dora_ticket_merge.py" ] || bad "bin/dora_ticket_merge.py is missing"
[ -f "$DIR/worker/jobs/src/lib/ticket-to-merge.js" ] || bad "worker/jobs/src/lib/ticket-to-merge.js is missing"

# ── the root, with the real lib closures ─────────────────────────────────────
R="$T/root"; OUT="$T/out"; mkdir -p "$R/bin" "$R/env" "$R/logs" "$R/flags" "$R/locks" "$R/builds/alpha-A-1" "$OUT" "$T/fake" "$T/home" "$T/tmp"
mkdir -p "$R/state/cost" "$R/state/quota" "$R/state/gh-rest-ledger" "$R/state/lane-gate" "$R/catalog"
cp -p "$DIR"/bin/dora-digest.py "$DIR"/bin/dora_*.py "$R/bin/"
# The slow setup steps do not depend on each other, so they run side by side.
for s in dora-digest gh-budget-report fleet-conf jobs-client alert-line; do
  { scratch_install_closure "bin/$s.sh" "$T/cl-$s" || echo "FAILED"; } > "$T/closure-$s.log" 2>&1 &
done
"$DIR/bin/lanes-build.sh" --root "$DIR" --to "$R/catalog/lanes.json" > "$T/lanes.log" 2>&1 || echo FAILED >> "$T/lanes.log" &
"$DIR/bin/compose-test-catalogs.sh" > "$T/compose.log" 2>&1 || echo FAILED >> "$T/compose.log" &
"$DIR/bin/render-cron.sh" hub > "$OUT/hub.cron" 2> "$T/cron.log" || echo FAILED >> "$T/cron.log" &
wait
for f in "$T"/closure-*.log "$T/lanes.log" "$T/compose.log" "$T/cron.log"; do
  if grep -q '^FAILED' "$f"; then bad "setup: $f: $(head -3 "$f")"; fi
done
cp -Rp "$T"/cl-*/bin "$R/"
printf '#!/bin/bash\nprintf "%%s\\n" "$1" >> "%s/beats"\n' "$OUT" > "$R/bin/beat.sh"; chmod +x "$R/bin/beat.sh"
printf 'alpha o/alpha - - 2 hub\nbravo o/bravo - - 2 hub\ncharlie o/charlie - - 2 hub\ndelta o/delta - - 2 hub\n' > "$R/fleet.conf"
printf 'HARNESS_SECRET=fixture-secret\n' > "$R/env/global.env"
NOWL=$(date -u -d '2 hours ago' '+%Y-%m-%d %H:%M:%SZ')
printf '%s MERGED o/alpha#1 by conductor (record x)\n' "$NOWL" > "$R/logs/merge-conductor.log"
echo "$NOWL [alpha/A-1] STAGE-TIMING suite start=1 end=61 secs=60" > "$R/builds/alpha-A-1/pipeline.log"
echo 'ts,project,stage,cost_usd,billing_mode,auth_account' > "$R/state/cost/fleet-cost.csv"
printf '%s\tlane-x\tGET\tp\tpulls\t200\t1\n' "$(date -u +%FT%TZ)" > "$R/state/gh-rest-ledger/$(date -u +%Y%m%d%H).tsv"
echo hub > "$R/state/box-name"

# The payload is the one the worker computes, from rows with known times.
export TZ=UTC
cat > "$T/payload.mjs" <<JS
import { computeDora } from "$DIR/worker/jobs/src/lib/core.js";
import { ticketToMerge } from "$DIR/worker/jobs/src/lib/ticket-to-merge.js";
const now = Date.parse("2026-12-20T07:00:00Z"), at = (h) => new Date(now - h * 3600e3).toISOString();
const rows = [], merges = [], artifacts = [];
const add = (project, n, issued) => {
  const key = \`https://github.com/o/\${project}/pull/\${n}\`;
  merges.push({ key, status: "merged", created_at: at(2) });
  artifacts.push({ artifact_kind: "pr_url", artifact_ref: key, job_id: key, job_kind: "build", project, ticket_id: "X-" + n, job_created_at: at(2.5), updated_at: at(2) });
  rows.push({ key, merged_at: at(2), project, ticket_id: "X-" + n, issue_created_at: issued === null ? null : at(2 + issued) });
};
for (let i = 1; i <= 10; i++) add("alpha", i, i);
add("bravo", 1, 49); add("bravo", 2, null);
add("charlie", 1, null);
process.stdout.write(JSON.stringify(computeDora({
  days: 1, since: at(24), now, merges, artifacts, launches: [], ticketToMerge: ticketToMerge(rows) })));
JS
node "$T/payload.mjs" > "$OUT/payload.json" 2> "$T/payload.err" || bad "setup: the worker payload: $(tail -3 "$T/payload.err")"
jq -c 'del(.totals.ticket_to_merge) | .projects |= map(del(.ticket_to_merge))' "$OUT/payload.json" > "$OUT/payload-old.json" 2>/dev/null

cat > "$T/fake/curl" <<SH
#!/bin/bash
m=GET; url=""; prev=""
for a in "\$@"; do [ "\$prev" = -X ] && m="\$a"; prev="\$a"; case "\$a" in http://*|https://*) url="\$a" ;; esac; done
echo "\$m \$url" >> "$OUT/requests"
[ -e "$OUT/down" ] && exit 7
case "\$url" in
  */api/metrics/dora\?*) cat "$OUT/answer.json"; printf '\n200' ;;
  */api/settings) printf '{"settings":[]}\n200' ;;
  *) printf '{"error":"not found"}\n404' ;;
esac
SH
printf '#!/bin/bash\necho "gh $*" >> "%s/requests"\nexit 1\n' "$OUT" > "$T/fake/gh"
chmod +x "$T/fake/curl" "$T/fake/gh"

digest() { # digest <args>: one run of the real script from the scratch root
  ( cd "$T" && HARNESS="$R" FLEET_CONF="$R/fleet.conf" HOME="$T/home" TMPDIR="$T/tmp" JOBS_URL=https://jobs.invalid JOBS_RETRIES=0 \
      JOBS_BOX=hub PATH="$T/fake:$PATH" bash "$R/bin/dora-digest.sh" "$@" > "$OUT/stdout" 2> "$OUT/stderr" )
}
manifest() { # path, type, mode, size, mtime and sha256 of everything under the root
  ( cd "$R" && find . -printf '%p %y %m %s %T@ %l\n' | sort; find . -type f -print0 | sort -z | xargs -0 sha256sum )
}

# ── A1 ───────────────────────────────────────────────────────────────────────
cp "$OUT/payload.json" "$OUT/answer.json"
digest --no-send --print --out-dir "$OUT/a1"
eq "A1 the run exits 0" "$?" 0
J=$(find "$OUT/a1" -name '*.json' | head -1)
eq "A1 the first request is one GET that asks for the number" "$(grep -c 'metrics/dora' "$OUT/requests" 2>/dev/null) $(grep -m1 'metrics/dora' "$OUT/requests" 2>/dev/null)" \
  "1 GET https://jobs.invalid/api/metrics/dora?days=1&ticket_to_merge=1"
eq "A1 the two projects with a sample, highest n first" "$(grep '^ticket to merge [a-z]*:' "$OUT/stdout")" \
"ticket to merge alpha: p50 5h p90 9h (n=10 of 10 merges)
ticket to merge bravo: p50 2d1h p90 2d1h (n=1 of 2 merges)"
eq "A1 no measured merge is no data, also for a project the worker does not name" "$(grep '^ticket to merge: ' "$OUT/stdout")" "ticket to merge: no data: charlie, delta"
if grep -qE 'ticket to merge.*(p50|p90) 0' "$OUT/stdout"; then bad "A1 the text prints 0 for an empty sample"; else ok; fi
eq "A1 the lines come directly after the fleet lines" "$(awk '/^fleet \$:/ { getline; print; exit }' "$OUT/stdout" | cut -d: -f1)" "ticket to merge alpha"
eq "A1 the json row holds the sample" "$(jq -c '.repos[] | select(.project=="bravo") | .ticket_to_merge | [.p50_s,.p90_s,.n,.unmeasured_n]' "$J" 2>/dev/null)" "[176400,176400,1,1]"
eq "A1 the json fleet object holds the total" "$(jq -c '.fleet.ticket_to_merge | [.status,.total.p50_s,.total.n,.total.unmeasured_n]' "$J" 2>/dev/null)" '["ok",21600,11,2]'
DORA_MAX_ROWS=1 digest --no-send --print --out-dir "$OUT/a1b"
eq "A1 DORA_MAX_ROWS bounds the lines and says how many are cut" "$(grep '^ticket to merge' "$OUT/stdout")" \
"ticket to merge alpha: p50 5h p90 9h (n=10 of 10 merges)
ticket to merge: +1 more in the json
ticket to merge: no data: charlie, delta"
jq -c '.projects[0].ticket_to_merge += {p50_s:0,p90_s:0,n:1,unmeasured_n:0}' "$OUT/payload.json" > "$OUT/answer.json"
digest --no-send --print --out-dir "$OUT/a1c"
grep -q '^ticket to merge alpha: p50 0s p90 0s (n=1 of 1 merges)$' "$OUT/stdout" && ok || bad "A1 a real 0 s sample prints with its n: $(grep '^ticket to merge' "$OUT/stdout")"

# ── A2 ───────────────────────────────────────────────────────────────────────
NA="ticket to merge: n/a (source /api/metrics/dora ticket_to_merge absent)"
cp "$OUT/payload-old.json" "$OUT/answer.json"
digest --no-send --print --out-dir "$OUT/a2"
eq "A2 a worker that does not send the key" "$(grep '^ticket to merge' "$OUT/stdout")" "$NA"
DORA_LEDGER=0 digest --no-send --print --out-dir "$OUT/a2b"
eq "A2 no ledger read" "$(grep '^ticket to merge' "$OUT/stdout")" "$NA"

# ── T3 ───────────────────────────────────────────────────────────────────────
cp "$OUT/payload.json" "$OUT/answer.json"
for d in dora lane-gate gh-budget settings-cache.json; do scratch_rm "$R/state/$d"; done
printf '{"fetched_at":1,"values":{},"seeded":{}}' > "$R/state/settings-cache.json"
printf 'DORA_MAX_ROWS=1\n' > "$R/flags/dora-digest.conf"
readonly_case() { # readonly_case <name> <args>
  local name="$1" rc; shift
  : > "$OUT/requests"; rm -f "$OUT/beats"
  manifest > "$OUT/before"
  digest "$@"; rc=$?
  manifest > "$OUT/after"
  eq "T3 $name exits 0" "$rc" 0
  if cmp -s "$OUT/before" "$OUT/after"; then ok; else bad "T3 $name changed the root: $(diff "$OUT/before" "$OUT/after" | head -8)"; fi
  eq "T3 $name: the text is on stdout" "$(head -1 "$OUT/stdout" | cut -c1-21)" "DORA + unit economics"
  eq "T3 $name: the last line says so" "$(tail -1 "$OUT/stdout")" "print mode: no file was written"
  [ ! -e "$OUT/beats" ] && ok || bad "T3 $name sent a beat"
  eq "T3 $name: no request but a read" "$(grep -E '^(POST|PUT|PATCH|DELETE) |(-X|--method) (POST|PUT|PATCH|DELETE)' "$OUT/requests" | head -3)" ""
  eq "T3 $name: the private root is gone" "$(find "$T/tmp" -mindepth 1 -maxdepth 1 -name 'dora-digest*' | wc -l | tr -d ' ')" 0
}
readonly_case "--print" --print
grep -q '^ticket to merge: +1 more in the json$' "$OUT/stdout" && ok || bad "T3 the read-only run still reads flags/dora-digest.conf"
grep -q '^conflicts (fleet): ' "$OUT/stdout" && grep -q 'conductor.log 1 lines in window' "$OUT/stdout" && ok \
  || bad "T3 the read-only run reads the real logs: $(grep '^sources' "$OUT/stdout")"
grep -q 'github REST: 1 calls' "$OUT/stdout" && ok || bad "T3 the read-only run reads the real gh ledger: $(grep '^github' "$OUT/stdout")"
readonly_case "--no-send --print" --no-send --print
: > "$OUT/down"
readonly_case "--print with the worker down" --print
rm -f "$R/logs/merge-conductor.log"
readonly_case "--print with no merge source at all" --print
rm -f "$OUT/down"
# The switches stop the print too, and still nothing is written.
touch "$R/flags/lane-off-dora-digest"
manifest > "$OUT/before"; digest --print; manifest > "$OUT/after"
eq "T3 lane-off-dora-digest stops the print" "$(cat "$OUT/stdout")" ""
if cmp -s "$OUT/before" "$OUT/after"; then ok; else bad "T3 a stopped print changed the root: $(diff "$OUT/before" "$OUT/after" | head -5)"; fi
rm -f "$OUT/beats"; digest
[ ! -e "$R/state/dora/latest.txt" ] && [ ! -e "$OUT/beats" ] && ok || bad "T3 lane-off-dora-digest stops the cron form too"
rm -f "$R/flags/lane-off-dora-digest"
# The other half: without --print the lane writes and posts as before.
digest
[ -s "$R/state/dora/latest.txt" ] && [ -s "$OUT/beats" ] && ok || bad "T3 the cron form still writes state/dora and sends one beat"

# ── T4 ───────────────────────────────────────────────────────────────────────
eq "T4 the hub crontab holds the digest line one time" "$(grep -v '^#' "$OUT/hub.cron" | grep 'dora-digest\.sh')" \
  "0 7 * * * /root/harness/bin/hub-lease.sh check && /root/harness/bin/dora-digest.sh >/dev/null 2>&1"

echo "dora-ticket-merge: $PASS passed, $FAIL failed"
[ "$FAIL" = 0 ]
