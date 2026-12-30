#!/bin/bash
# tests/deploy-watch-check.bh-12016-test.sh — the live check after a deploy: what
# is a real failure, and what state each run leaves (BH-12016).
#
# WHAT IS UNDER TEST. The real bin/deploy-watch.sh and bin/lib/deploy-revert.sh
# in the scratch world of bin/lib/deploy-drill-fixture.sh.
#   T3  one failed check and then a good one: no revert, nothing at all
#   C*  the table of check answers
#   K*  the window and the knobs
#   X*  the exit paths, one named state each
# What happens after a real failure is in deploy-watch-decide.bh-12016-test.sh.
# Run from anywhere: bash tests/deploy-watch-check.bh-12016-test.sh
set -uo pipefail
# waited: the seconds that each call of the fake wait command got.
waited() { sed 's/^[a-z]* //' "$W/calls/sleep" 2>/dev/null; }
. "$(dirname "$0")/lib/scratch.sh" || exit 1
SRC=$(cd "$(dirname "$0")/.." && pwd)
. "$SRC/bin/lib/deploy-drill-fixture.sh" || { echo "FAIL: no fixture"; exit 1; }
PASS=0; FAIL=0
is() { if [ "$2" = "$3" ]; then PASS=$((PASS+1)); else FAIL=$((FAIL+1)); echo "FAIL: $1 (got '$2', want '$3')"; fi; }
has() { case "$2" in *"$3"*) PASS=$((PASS+1)) ;; *) FAIL=$((FAIL+1)); echo "FAIL: $1 ('$3' not in: ${2:0:400})" ;; esac; }
W="$T/w"; T0=$DDF_T0; T1=$((T0+3600)); export DDF_AT=$((T0+3000))
P=p0; ddf_make "$W" "$SRC/bin" "$P" || { echo "FAIL: the scratch world did not build"; exit 1; }
G=$(git -C "$W/origins/$P.git" rev-parse main); C=$(ddf_commit "$W" "$P" src/c.ts c 11); D=$(ddf_commit "$W" "$P" src/d.ts d 12)
row() { ddf_row "$W" deploy_watch "$P" | cut -f1; }
det() { ddf_row "$W" deploy_watch "$P" | cut -f2- | jq -r "$1" 2>/dev/null; }
wlog() { cat "$W/logs/deploy-watch.log" 2>/dev/null; }
# deploy_revert rows, alerts, PRs, rollback branches, labels, ticket calls, pauses, stops
quiet() { echo "$(awk -F'\t' '$1=="deploy_revert"' "$W/fake/ledger.tsv" 2>/dev/null | grep -c .) $(ddf_count "$W/calls/alerts") $(ddf_count "$W/calls/gh" '^pr create') $(git -C "$W/origins/$P.git" for-each-ref refs/heads/rollback | grep -c .) $(ddf_count "$W/calls/labels") $(ddf_count "$W/calls/ticket") $(ddf_count "$W/calls/pauses") $(awk -F'\t' '$1=="deploy_stop"' "$W/fake/ledger.tsv" 2>/dev/null | grep -c .)"; }
NOTHING="0 0 0 0 0 0 0 0"
# live [page answers] [sign-in answers]: C is served, G is the last good sha
live() {
  ddf_reset "$W"; ddf_good "$W" "$P" "$G"; ddf_serve "$W" "$P" "$C"; ddf_set "$W" deploy_watch.mode observe
  [ -z "${1:-}" ] || tr ',' '\n' <<<"$1" > "$W/fake/page-$P"
  [ -z "${2:-}" ] || tr ',' '\n' <<<"$2" > "$W/fake/signin-$P"
}
tick() { ddf_tick "$W" "$P" "${1:-$T1}"; }

# ── T3 ──────────────────────────────────────────────────────────────────────
live 500,200; ddf_set "$W" deploy_watch.mode act; ddf_drill_row "$W" green "$T0"; tick
is "T3 500 then 200: the window stays open" "$(row) $(det .checks.smoke.state)" "watching ok"
is "T3 one wait of 30 s" "$(waited)" 30
is "T3 two page loads" "$(ddf_count "$W/calls/pages")" 2
is "T3 no revert row, alert, PR, branch, label, ticket call, pause or stop" "$(quiet)" "$NOTHING"

# ── C the check table: page | sign-in | status, failed check, smoke, sign-in ─
while IFS='|' read -r pg si want; do
  live "$pg" "$si"; tick
  is "C page ${pg:-200} sign-in ${si:-landed}" "$(row) $(det '"\(.fail.check // "-") \(.checks.smoke.last) \(.checks.signin.last)"')" "$want"
done <<'TABLE'
||watching - ok ok
307||watching - ok ok
500,500||failed smoke fail null
404,404||failed smoke fail null
000,000||failed smoke fail null
429,429||watching - unknown null
403||watching - unknown null
500,429||watching - unknown null
|bounce,bounce|failed signin ok fail
|timeout,timeout|failed signin ok fail
|bounce,landed|watching - ok ok
|clerk503|watching - ok unknown
|clerk429|watching - ok unknown
|nobrowser|watching - ok unknown
|banned|watching - ok unknown
|hang|watching - ok unknown
|bounce,clerk503|watching - ok unknown
TABLE
for rc in 75 90 91; do
  live; echo "$rc" > "$W/fake/unban-rc"; tick
  is "C the QA wrapper answers $rc: unknown, and no browser" "$(row) $(det .checks.signin.last) $(ddf_count "$W/calls/signins")" "watching unknown 0"
done
is "C an unknown check keeps the state it had" "$(det '"\(.checks.signin.state) \(.checks.signin.ok_sha)"')" "ok $G"
live "500,500 $D"; tick
is "C production moved during the check: not a failure of the old sha" "$(row) $(det '"\(.sha) \(.checks.smoke.last)"') $(quiet)" "watching $C unknown $NOTHING"
is "C the account wait reaches the QA wrapper" "$(live; tick; cat "$W/calls/unban")" "$P user_fixture1 wait=20"

# ── K the window and the knobs ──────────────────────────────────────────────
live; tick; tick $((T1+DDF_WINDOW_S-60)); is "K inside the window: checked again" "$(row) $(ddf_count "$W/calls/pages")" "watching 2"
tick $((T1+DDF_WINDOW_S)); is "K the window is over: good, with the passed sha" "$(row) $(det .checks.smoke.ok_sha) $(ddf_count "$W/calls/pages")" "good $C 2"
tick $((T1+DDF_WINDOW_S+300)); is "K after the window: no check" "$(ddf_count "$W/calls/pages")" 2
ddf_serve "$W" "$P" "$D"; tick $((T1+DDF_WINDOW_S+600))
is "K a new served sha opens a new window; the last good sha is its base" "$(row) $(det '"\(.sha) \(.checks.smoke.base) \(.checks.signin.base)"')" "watching $D $C $C"
live 429; tick; tick $((T1+DDF_WINDOW_S)); is "K smoke never answered: unproven, and the good sha stays" "$(row) $(det .checks.smoke.ok_sha)" "unproven $G"
live; ddf_set "$W" deploy_watch.window_min 10; tick; tick $((T1+600)); is "K window_min is a settings row" "$(row)" good
live 500,200; ddf_set "$W" deploy_watch.recheck_wait_s 7; tick; is "K recheck_wait_s is a settings row" "$(waited)" 7
live 500,200; ddf_set "$W" deploy_watch.recheck_wait_s soon; tick; is "K a bad value is the fallback" "$(waited)" 30
has "K a bad value is logged" "$(wlog)" "bad value 'soon' for deploy_watch.recheck_wait_s"
live 500,200; touch "$W/settings-down"; tick; is "K no answer from the settings is the fallback" "$(row) $(waited)" "watching 30"
knob() { env -i PATH="$PATH" bash -c '. "$0/bin/lib/deploy-revert.sh"; LOG=/dev/null; dr_knob "$1"' "$SRC" "$1"; }
seed() { sed -n "s/^ *('deploy_watch\.$1', *'\([^']*\)'.*/\1/p" "$SRC"/worker/jobs/schema.d/*bh-12016-deploy-watch-knobs.sql; }
while read -r k v; do is "K $k: seed and fallback" "$(seed "$k") $(knob "$k")" "$v $v"; done <<'KNOBS'
window_min 30
recheck_wait_s 30
batch_max 20
signin_wait_s 20
signin_timeout_s 180
version_timeout_s 15
claim_stale_s 1800
parallel 4
review_rows 200
KNOBS

# ── X the exit paths ────────────────────────────────────────────────────────
live 500; ddf_serve "$W" "$P" ""; R0=$(ddf_row "$W" deploy_watch "$P"); tick
is "X production names no sha: nothing is written, nothing is checked" "$([ "$(ddf_row "$W" deploy_watch "$P")" = "$R0" ] && echo same) $(ddf_count "$W/calls/pages") $(quiet)" "same 0 $NOTHING"
has "X the log says that production names no sha" "$(wlog)" "production names no sha — nothing checked"
live 500; ddf_serve "$W" "$P" "${C:0:8}"; tick
is "X a short sha: nothing is checked" "$(ddf_count "$W/calls/pages") $(quiet)" "0 $NOTHING"
has "X the log names the cause and not the answer" "$(wlog)" "its version is 8 characters, not a full 40-character sha — nothing checked"
live 500; touch "$W/worker-down"; tick; rm -f "$W/worker-down"
is "X the ledger does not answer: no check, no alert" "$(row) $(ddf_count "$W/calls/pages") $(quiet)" "good 0 $NOTHING"
live 500; echo deploy_watch > "$W/put-down"; tick; rm -f "$W/put-down"
is "X the failure was not recorded: nothing acts on it" "$(row) $(quiet)" "good $NOTHING"
tick; is "X the next tick records it" "$(row) $(det .decision)" "failed observed"
n=$(ddf_count "$W/calls/pages"); tick $((T1+300)); is "X a decided failure is not checked again" "$(ddf_count "$W/calls/pages")" "$n"
live; sed -i '/^QA_/d' "$W/env/$P.env"; tick
is "X no QA env: missing, with the two names" "$(row) $(det '"\(.checks.signin.state) \(.checks.signin.need|join(","))"') $(ddf_count "$W/calls/signins")" "watching missing QA_CLERK_SECRET_KEY,QA_TEST_USER_ID 0"
printf 'QA_CLERK_SECRET_KEY=key-fixture-1\nQA_TEST_USER_ID=user_fixture1\n' >> "$W/env/$P.env"
live; ddf_set "$W" "deploy.$P.kind" none; tick; is "X a project that deploys nothing is not checked" "$(det .sha) $(ddf_count "$W/calls/pages")" "$G 0"
ddf_run "$W" "$T1" deploy-watch.sh clear-stop "$P" x >/dev/null 2>&1; is "X there is no clear-stop verb" "$?" 2
ddf_run "$W" "$T1" deploy-watch.sh --project >/dev/null 2>&1; is "X --project needs a project" "$?" 2
ddf_run "$W" "$T1" deploy-watch.sh --project nope >/dev/null 2>&1; is "X an unknown project" "$?" 2
# No version address: the newest successful production deployment is served.
live; sed -i 's/^VERSION_URL=/#&/' "$W/env/$P.env"
printf 'org/%s\t%s\t%s\t%s\t%s\n' "$P" 9 "$D" Preview success "$P" 8 "$D" Production failure "$P" 7 "$C" Production success "$P" 6 "$G" Production success > "$W/fake/deployments.tsv"
tick; is "X no version address: GitHub says what is served" "$(row) $(det .sha)" "watching $C"
sed -i 's/^#VERSION_URL=/VERSION_URL=/' "$W/env/$P.env"
# --box: the projects of this box only, each with its own row.
ddf_reset "$W"; ddf_project "$W" p1; ddf_project "$W" p2; ddf_project "$W" project-3; sed -i '/^p2 /s/box-drill/box-other/' "$W/fleet.conf"
ddf_run "$W" "$T1" deploy-watch.sh --box; is "X --box exits 0" "$?" 0
is "X --box: this box's projects; not another box, not a hand release" "$(awk -F'\t' '$1=="deploy_watch"{print $2}' "$W/fake/ledger.tsv" | sort -u | paste -sd,)" "p0,p1"
is "0 vendor calls" "$(cat "$W/calls/vendor")" ""

# The scratch world must run the shipped script, not a copy or a stub.
is "the world runs the real deploy-watch.sh" "$(readlink -f "$W/bin/deploy-watch.sh")" "$(readlink -f "$SRC/bin/deploy-watch.sh")"
echo "deploy-watch-check: $PASS passed, $FAIL failed"
[ "$FAIL" = 0 ]
