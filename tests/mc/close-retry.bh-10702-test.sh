#!/bin/bash
# tests/mc/close-retry.bh-10702-test.sh — BH-10702 T3: a ticket close that
# failed, with NO hub build record, is retried by the hourly lane
# bin/post-merge-sweeps.sh and succeeds.
#
# The production entry point (`bin/post-merge-sweeps.sh tick`) runs in a
# scratch harness with the REAL bin/merged-build-closeout.sh behind it, against
# a routed REST stub (tests/lib/gh-rest-fx.sh) and the fixtures of
# tests/fixtures/merged-build-closeout.bh-7731/ (read only). The other two
# sweeps are stubs that exit 0. The jobs ledger is a fake bin/jobs-client.sh
# over a TSV file of this suite's own.
#
#   C1  no builds/ dir. PATCH issues/1364 answers 403: after a tick #1364 is
#       not closed (skip:close-deferred), the lane log says `closeout rc=0`
#   C2  the PATCH answers 200: the next tick sends one PATCH to #1364 with
#       state closed, one `CLOSED project-6 #1364` line, still no builds/ dir
#   C3  a third tick sends no PATCH and no POST for #1364
#
#   HARNESS_TEST_SANDBOX=1 bash tests/mc/close-retry.bh-10702-test.sh   exit 0 = pass
set -uo pipefail
. "$(dirname "$0")/../lib/scratch.sh" || exit 1
DIR=$(cd "$(dirname "$0")/../.." && pwd)
# shellcheck source=tests/lib/gh-rest-fx.sh
. "$DIR/tests/lib/gh-rest-fx.sh" || exit 1
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); }
bad() { FAIL=$((FAIL+1)); echo "FAIL: $1"; }
command -v jq >/dev/null 2>&1 || { echo "jq missing — skipping"; exit 0; }
FX="$DIR/tests/fixtures/merged-build-closeout.bh-7731"
[ -r "$DIR/bin/post-merge-sweeps.sh" ] || { echo "FAIL: bin/post-merge-sweeps.sh is missing"; echo "close-retry.bh-10702: 0 passed, 1 failed"; exit 1; }
[ -r "$DIR/bin/merged-build-closeout.sh" ] && [ -r "$FX/project-6.tsv" ] || { echo "FAIL: script or fixture missing"; exit 1; }

mkdir -p "$T/h/logs" "$T/h/state" "$T/h/env" "$T/h/flags" "$T/tmp"
for S in bin/post-merge-sweeps.sh bin/merged-build-closeout.sh; do
  scratch_install_closure "$S" "$T/h" >/dev/null || { echo "FAIL: closure install $S"; exit 1; }
done
cp "$DIR/bin/fleet-conf.sh" "$T/h/bin/"
# The other two sweeps: stubs that log their call and exit 0.
for n in builds-merged-sweep lead-stale-review-sweep; do
  printf '#!/bin/bash\necho "%s $*" >> "%s/other-sweeps"\nexit 0\n' "$n" "$T" > "$T/h/bin/$n.sh"; chmod +x "$T/h/bin/$n.sh"
done
printf '#!/bin/bash\nprintf "%%s\\n" "$*" >> "%s/alerts"\nexit 0\n' "$T" > "$T/h/bin/alert-line.sh"; chmod +x "$T/h/bin/alert-line.sh"
# The jobs-DB seam: the two ledger verbs over this suite's own TSV file.
mkdir -p "$T/h/bin/lib/jobs"; [ -e "$T/h/bin/lib/jobs/req.sh" ] || : > "$T/h/bin/lib/jobs/req.sh"
cat > "$T/h/bin/jobs-client.sh" <<'JC'
job_ledger_get() {
  awk -F'\t' -v k="$1" -v v="$2" '$1 == k && $2 == v { s = $3 } END { if (s == "") exit 2; print s }' "$MBC_FX_LEDGER"
}
job_ledger_put() {
  printf '%s\t%s\t%s\t%s\n' "$1" "$2" "$3" "${4:-}" >> "$MBC_FX_LEDGER"
}
JC
export MBC_FX_LEDGER="$T/ledger-bh10702-$$.tsv"; : > "$MBC_FX_LEDGER"
printf '#!/bin/bash\nexit 0\n' > "$T/h/bin/lane-alert.sh"; chmod +x "$T/h/bin/lane-alert.sh"
: > "$T/h/env/global.env"
cat > "$T/h/fleet.conf" <<'FC'
project-6 example-org/project-6 - - 3 box-mk
lab       example-org/lab       - - 3 box-mk
FC
ghfx_init
# Tripwire: no call leaves the box.
printf '#!/bin/bash\necho "$*" >> "%s/curl-calls"\nexit 7\n' "$T" > "$T/fakebin/curl"; chmod +x "$T/fakebin/curl"
: > "$T/curl-calls"
# A PATCH that the route answers 2xx closes the issue for the re-read.
ghfx_extra <<'SH'
case "$A" in
  *"-X PATCH repos/"*"/issues/"*) n="${A#*-X PATCH repos/}"; n="${n%% *}"
    grep -q "^PATCH|repos/$n|403|" "$GHFX/routes" || touch "$GHFX/closed-${n//\//_}" ;;
esac
SH
# MBC_SINCE_DAYS: the fixture PRs merged in 2026-10; the lane runs the sweep
# with no --since, so the window is this knob (env, no settings row here).
export HARNESS="$T/h" TMPDIR="$T/tmp" PATH="$T/fakebin:$PATH" FLEET_CONF="$T/h/fleet.conf" GH_ETAG=0 \
  MBC_SINCE_DAYS=3650 LANE_GATE_DISABLE=1 LANE_START_SPREAD_S=0 JOBS_URL="http://jobs.fixture.test" JOBS_RETRIES=0
n_req() { grep -c -- "$1" "$T/gh-argv.log"; }
tick() { bash "$T/h/bin/post-merge-sweeps.sh" tick > "$T/out" 2>&1; RC=$?; }
lastv() { awk -F'\t' '$2 == "project-6" && $3 == "#1364" { v = $5 } END { print v }' "$T/h/logs/post-merge-sweeps.closeout.out"; }
ctx() { echo "rc=$RC lane=[$(tr '\n' '|' < "$T/h/logs/post-merge-sweeps.log")] v=[$(lastv)] mbc=[$(grep -E '#1364|summary' "$T/h/logs/merged-build-closeout.log" | tr '\n' '|')] gh=[$(grep -- '1364' "$T/gh-argv.log" | grep -v GET | tr '\n' '|')]"; }

# load_fixture <slug> <tsv>: as in tests/merged-build-closeout.bh-7731-test.sh.
load_fixture() {
  local S="$1" f="$2" iss="[]" prs="[]" fill
  while IFS=$'\t' read -r n it pn pt ref mat body files tl; do
    case "$n" in '#'*|'') continue ;; esac
    if [ "$n" != - ]; then
      iss=$(jq -c --argjson n "$n" --arg t "$it" '. + [{number:$n,title:$t,state:"open",labels:[{name:"ai-build"}]}]' <<<"$iss")
      # The issue reads open until a PATCH touched closed-<owner>_<repo>_issues_<n>.
      ghfx_route GET "repos/$S/issues/$n" 200 '{"state":"closed","labels":[{"name":"ai-build"}]}' "$T/closed-${S//\//_}_issues_$n"
      ghfx_route GET "repos/$S/issues/$n" 200 '{"state":"open","labels":[{"name":"ai-build"}]}'
      case "$tl" in
        broken)  ghfx_route GET "repos/$S/issues/$n/timeline*" 502 '{}' ;;
        child:*) ghfx_route GET "repos/$S/issues/$n/timeline*" 200 \
                   "$(jq -nc --argjson c "${tl#child:}" --arg b "Part of #$n" '[{event:"cross-referenced",source:{type:"issue",issue:{number:$c,state:"open",body:$b}}}]')" ;;
        *)       ghfx_route GET "repos/$S/issues/$n/timeline*" 200 '[]' ;;
      esac
      ghfx_route POST   "repos/$S/issues/$n/comments" 201 '{"id":1}'
      ghfx_route PATCH  "repos/$S/issues/$n" 200 '{"state":"closed"}'
      ghfx_route DELETE "repos/$S/issues/$n/labels/ai-build" 200 '[]'
    fi
    [ "$pn" = - ] && continue
    local pj
    pj=$(jq -nc --argjson n "$pn" --arg t "$pt" --arg r "$ref" --arg m "$mat" --arg b "$(printf '%b' "$body")" --arg s "$S" \
      '{number:$n,title:$t,head:{ref:$r},state:"closed",merged_at:(if $m == "-" then null else $m end),
        updated_at:"2026-10-20T07:00:00Z",body:$b,html_url:("https://github.com/" + $s + "/pull/" + ($n|tostring))}')
    prs=$(jq -c --argjson p "$pj" '. + [$p]' <<<"$prs")
    ghfx_route GET "repos/$S/pulls/$pn" 200 "$pj"
    if [ "$files" = docs ]; then
      ghfx_route GET "repos/$S/pulls/$pn/files*" 200 '[{"filename":"docs/x.md"},{"filename":"README.md"}]'
    else
      ghfx_route GET "repos/$S/pulls/$pn/files*" 200 '[{"filename":"bin/x.sh"},{"filename":"docs/x.md"}]'
    fi
  done < "$f"
  fill=$(jq -nc --arg s "$S" '[range(0;100) | {number:(9000+.),title:("ZZ-\(9000+.): filler"),head:{ref:"feature/filler"},
           state:"closed",merged_at:"2026-10-20T08:00:00Z",updated_at:"2026-10-20T08:00:00Z",
           html_url:("https://github.com/" + $s + "/pull/\(9000+.)")}]')
  ghfx_route GET "repos/$S/issues" 200 "$iss"
  ghfx_route GET "repos/$S/pulls?state=closed*&page=1" 200 "$fill"
  ghfx_route GET "repos/$S/pulls?state=closed*&page=2" 200 "$prs"
}
load_fixture example-org/project-6 "$FX/project-6.tsv"
load_fixture example-org/lab "$FX/lab.tsv"

# ── C1: a 403 close with no hub build record is deferred ─────────────────────
sed -i '/^PATCH|repos\/example-org\/project-6\/issues\/1364|/s/|200|/|403|/' "$T/routes"
[ ! -e "$T/h/builds" ] && ok || bad "C1 precondition: the scratch harness has no builds/ dir"
tick
[ "$RC" = 0 ] && ok || bad "C1 tick exits 0 $(ctx)"
[ "$(lastv)" = skip:close-deferred ] && ok || bad "C1 #1364 is skip:close-deferred $(ctx)"
[ ! -e "$T/closed-example-org_project-6_issues_1364" ] && ok || bad "C1 #1364 is not closed $(ctx)"
grep -q 'CLOSED project-6 #1364' "$T/h/logs/merged-build-closeout.log" && bad "C1 no CLOSED line for a refused close $(ctx)" || ok
grep -qE '^[^ ]+ closeout rc=0 secs=' "$T/h/logs/post-merge-sweeps.log" && ok || bad "C1 the lane log says closeout rc=0 $(ctx)"
grep -qx 'builds-merged-sweep --apply' "$T/other-sweeps" && ok || bad "C1 the builds sweep ran in acting mode"

# ── C2: the next tick retries the close and it lands ─────────────────────────
sed -i '/^PATCH|repos\/example-org\/project-6\/issues\/1364|/s/|403|/|200|/' "$T/routes"
ghfx_log_reset
tick
[ "$RC" = 0 ] && ok || bad "C2 tick exits 0 $(ctx)"
[ "$(n_req '-X PATCH repos/example-org/project-6/issues/1364 ')" = 1 ] && ok || bad "C2 one PATCH to #1364 $(ctx)"
grep -- '-X PATCH repos/example-org/project-6/issues/1364 ' "$T/gh-argv.log" | grep -q 'state=closed' && ok || bad "C2 the PATCH sets state closed $(ctx)"
[ "$(lastv)" = closed ] && ok || bad "C2 #1364 is closed $(ctx)"
[ "$(grep -c 'CLOSED project-6 #1364' "$T/h/logs/merged-build-closeout.log")" = 1 ] && ok || bad "C2 one CLOSED project-6 #1364 line $(ctx)"
[ ! -e "$T/h/builds" ] && ok || bad "C2 no builds/ dir is created $(ctx)"

# ── C3: a third tick sends nothing for #1364 ─────────────────────────────────
ghfx_log_reset
tick
[ "$(n_req '-X PATCH repos/example-org/project-6/issues/1364')" = 0 ] && [ "$(n_req '-X POST repos/example-org/project-6/issues/1364')" = 0 ] && ok \
  || bad "C3 no PATCH and no POST for #1364 $(ctx)"
[ "$(lastv)" = skip:already-closed ] && ok || bad "C3 #1364 is skip:already-closed $(ctx)"

[ "$(grep -v 'http://jobs.fixture.test/' "$T/curl-calls" | grep -c http)" = 0 ] && ok || bad "no network: $(cat "$T/curl-calls")"
echo "close-retry.bh-10702: $PASS passed, $FAIL failed"
[ "$FAIL" = 0 ]
