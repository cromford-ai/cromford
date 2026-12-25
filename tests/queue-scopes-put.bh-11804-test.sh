#!/bin/bash
# hub-load: names bin/merge-conductor.sh only as a path in a fixture PR file list (the serial-path case V2); no hub script runs or is sourced
# tests/queue-scopes-put.bh-11804-test.sh — BH-11804: bin/queue-scopes-put.sh,
# the supported path into the parallel merge queue for a PR that is not a
# harness PR (the conductor uploads no Mergify scopes for it).
#
#   V1-V6  the verdict gate, the PUT and its payload (the same qp_impact +
#          qp_scopes_json the conductor runs), the serial barrier, the file bound
#   X1-X4  the exit paths: no or malformed key (rc 2), a 500, a closed PR, a repo
#          that does not opt in, a repeat run on the same head (the ledger)
#   L1     the PARTITION-PUT actor line
#   R1-R2  the log lines read back by bin/queue-scopes-evidence.sh and by the
#          bin/queue-lanes-report.sh decision regex
#   B1     budget: 0 calls to a real host (fake curl + fake gh only)
#
# Every case runs the real tool (the production entry point) in a scratch root
# with stub `gh` and `curl` on PATH. No test calls Mergify, GitHub or the jobs
# worker.
#
# Run from anywhere: HARNESS_TEST_SANDBOX=1 bash tests/queue-scopes-put.bh-11804-test.sh
set -uo pipefail
. "$(dirname "$0")/lib/scratch.sh" || exit 1
REPO=$(cd "$(dirname "$0")/.." && pwd)
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); }
bad() { FAIL=$((FAIL+1)); echo "FAIL: $1"; }
command -v jq >/dev/null || { echo "jq missing — skipping"; exit 0; }

TOOL_REL=bin/queue-scopes-put.sh
[ -r "$REPO/$TOOL_REL" ] || { echo "FAIL: $REPO/$TOOL_REL does not exist (BH-11804 not built)"; echo "PASS=0 FAIL=1"; exit 1; }

# ── the scratch harness root ────────────────────────────────────────────────
H="$T/h"; mkdir -p "$H/logs" "$H/state/merge-conductor" "$H/config/mergify/repos" "$H/env" "$T/tmp" "$T/fakebin"
scratch_install_closure "$TOOL_REL" "$H" >/dev/null || { echo "FAIL: closure of $TOOL_REL"; exit 1; }
scratch_install_closure bin/test-impact.sh "$H" >/dev/null || { echo "FAIL: closure of bin/test-impact.sh"; exit 1; }
scratch_install_closure bin/queue-scopes-evidence.sh "$H" >/dev/null || { echo "FAIL: closure of bin/queue-scopes-evidence.sh"; exit 1; }
# A hand map, so the selection is exactly what the cases say it is.
MAP="$T/map"
{
  printf 'tests/always-test.sh\t*\n'
  printf 'tests/a-test.sh\tbin/a.sh\n'
  printf 'tests/b-test.sh\tbin/b.sh\n'
} | LC_ALL=C sort > "$MAP"
mkdir -p "$H/tests"
for s in always a b; do printf '#!/bin/bash\n:\n' > "$H/tests/$s-test.sh"; done
for f in a b; do printf '#!/bin/bash\n:\n' > "$H/bin/$f.sh"; done
SLUG=example-org/cromford
CONF="$H/config/mergify/repos/cromford.conf"
printf 'slug=%s\ncheck=x\nqueue_mode=parallel\n' "$SLUG" > "$CONF"
KEY='fixture-key-bh11804'
HEAD1=aaaaaaaa11111111111111111111111111111111
HEAD2=bbbbbbbb22222222222222222222222222222222
LOG="$H/logs/merge-conductor.log"

# ── the stubs ───────────────────────────────────────────────────────────────
M="$T/mergify"; G="$T/gh"; mkdir -p "$M" "$G"
# curl: a PUT to https://mergify.test/ records argv, stdin, body; answers
# $M/code (default 204). Any other URL is a real host: recorded in $T/realhost.
cat > "$T/fakebin/curl" <<EOF
#!/bin/bash
url=""; BODY=""; prev=""
for a in "\$@"; do
  case "\$a" in http://*|https://*) url="\$a" ;; esac
  [ "\$prev" = --data-binary ] && BODY="\$a"; prev="\$a"
done
case "\$url" in
  https://mergify.test/*) ;;
  *) printf 'curl %s\n' "\$url" >> "$T/realhost"; exit 7 ;;
esac
n=\$(( \$(cat "$M/n" 2>/dev/null || echo 0) + 1 )); echo "\$n" > "$M/n"
printf '%s\n' "\$@" > "$M/argv.\$n"
cat > "$M/stdin.\$n"
printf '%s' "\$BODY" > "$M/body.\$n"
printf '%s' "\$(cat "$M/code" 2>/dev/null || echo 204)"
EOF
cp "$REPO/tests/lib/rest-emit.sh" "$T/fakebin/restpr"
# gh: the PR read ($G/state, $G/head, $G/ref), the combined status
# ($G/status: a JSON statuses array; $G/status-500 fails it), the file pages
# ($G/files, one path per line, 100 per page; $G/files-500 fails them).
cat > "$T/fakebin/gh" <<EOF
#!/bin/bash
printf '%s\n' "\$*" >> "$G/calls"
case "\$*" in
  *"-X GET repos/$SLUG/pulls/"*"/files"*)
    [ -f "$G/files-500" ] && { restpr --raw 500 '{"message":"boom"}'; exit 0; }
    p=\$(sed -n 's/.*[?&]page=\([0-9]*\).*/\1/p' <<<"\$*")
    restpr --raw 200 "\$(sed -n "\$(( (p - 1) * 100 + 1 )),\$(( p * 100 ))p" "$G/files" | jq -R -s -c 'split("\n") | map(select(length > 0)) | map({filename: .})')" ;;
  *"-X GET repos/$SLUG/pulls/"[0-9]*)
    restpr --raw 200 "\$(jq -nc --arg s "\$(cat "$G/state" 2>/dev/null || echo open)" --arg h "\$(cat "$G/head")" --arg r "\$(cat "$G/ref" 2>/dev/null || echo mac/bh-1-x)" \
      '{state:\$s, title:"mac: a change", head:{ref:\$r, sha:\$h}, labels:[]}')" ;;
  *"-X GET repos/$SLUG/commits/"*"/status"*)
    [ -f "$G/status-500" ] && { restpr --raw 500 '{"message":"boom"}'; exit 0; }
    restpr --raw 200 "\$(jq -c '{state:"pending", statuses:.}' "$G/status")" ;;
  *) printf 'gh %s\n' "\$*" >> "$T/realhost"; exit 1 ;;
esac
exit 0
EOF
chmod +x "$T/fakebin/curl" "$T/fakebin/gh" "$T/fakebin/restpr"

calls() { cat "$M/n" 2>/dev/null || echo 0; }
# count <pattern> <file> — matching lines, 0 for none or no file.
count() { local n; n=$(grep -c -- "$1" "$2" 2>/dev/null) || true; printf '%s' "${n:-0}"; }
ghcalls() { count . "$G/calls"; }
filecalls() { count /files "$G/calls"; }
LEDGER_DIR="$H/state/merge-conductor/queue-partition"
# reset <head> [files...] — a fresh case: no calls, no ledger, an empty log.
reset() {
  rm -f "$M"/* "$G"/*; scratch_rm "$LEDGER_DIR"; : > "$LOG"
  printf '%s\n' "$1" > "$G/head"; shift
  printf '%s\n' "${@:-bin/a.sh}" > "$G/files"
  printf '[]\n' > "$G/status"
}
# status <context>=<state> ... — the combined status statuses on the head.
status() {
  local a out='[]'
  for a in "$@"; do out=$(jq -c --arg c "${a%%=*}" --arg s "${a#*=}" '. + [{context:$c, state:$s, updated_at:"2026-12-15T10:00:00Z", description:"fixture"}]' <<<"$out"); done
  printf '%s\n' "$out" > "$G/status"
}
# run <args...> — the real tool, as shipped, in the scratch root.
run() {
  ( export PATH="$T/fakebin:$PATH" HARNESS="$H" HARNESS_ENV_DIR="$H/env" TMPDIR="$T/tmp" \
      MERGIFY_API_URL=https://mergify.test/v1 QP_MAP="$MAP" QP_SCOPE_MODE=impact JOBS_URL="" HARNESS_SECRET="" \
      GH_APP_TOKENS=0 QSP_ACTOR="${QSP_ACTOR:-op-fixture@box-fixture}"
    bash "$H/$TOOL_REL" "$@" ) > "$T/out" 2> "$T/err"
}
# expect_json <files...> — what the conductor's own functions give for that list.
expect_json() {
  printf '%s\n' "$@" > "$T/exp.changed"
  ( export HARNESS="$H" QP_MAP="$MAP" QP_SCOPE_MODE=impact QP_TITLE="mac: a change" QP_HEAD_REF=mac/bh-1-x QP_LABELS=""
    . "$H/bin/lib/queue-partition.sh"; qp_impact "$T/exp.changed" > "$T/exp.impact"; qp_scopes_json "$T/exp.impact" )
}

# ── V1: a mac/* PR with a lead verdict: exactly 1 PUT, the conductor's payload ─
reset "$HEAD1" bin/a.sh; status lead-verdict=success
MERGIFY_CI_KEY="$KEY" run "$SLUG" 41; RC=$?
[ "$RC" = 0 ] && ok || bad "V1 rc 0 (rc $RC, err $(cat "$T/err"))"
[ "$(calls)" = 1 ] && ok || bad "V1 exactly 1 PUT (calls $(calls))"
grep -qx -- "https://mergify.test/v1/repos/$SLUG/commits/$HEAD1/scopes" "$M/argv.1" 2>/dev/null && grep -qx PUT "$M/argv.1" && ok \
  || bad "V1 the PUT goes to /repos/<slug>/commits/<head>/scopes: $(cat "$M/argv.1" 2>/dev/null)"
EXP=$(expect_json bin/a.sh)
[ -n "$EXP" ] && [ "$(cat "$M/body.1" 2>/dev/null)" = "$EXP" ] && ok || bad "V1 the body is qp_scopes_json's payload for the same files: got $(cat "$M/body.1" 2>/dev/null) want $EXP"
[ "$(jq -r '.scopes | join(",")' <<<"$EXP")" = tests_a-test.sh ] && ok || bad "V1 premise: the fixture map scopes bin/a.sh to tests/a-test.sh: $EXP"
grep -q "scopes are on ${HEAD1:0:12}" "$T/out" && grep -q 'merge-queue' "$T/out" && ok || bad "V1 stdout names the next step: $(cat "$T/out")"
[ -f "$LEDGER_DIR/example-org_cromford_41" ] && ok || bad "V1 the conductor's ledger is written"

# ── V2: a PR that changes bin/merge-conductor.sh gets the serial barrier ────
reset "$HEAD1" bin/a.sh bin/merge-conductor.sh; status lead-verdict=success
MERGIFY_CI_KEY="$KEY" run "$SLUG" 42; RC=$?
[ "$RC" = 0 ] && [ "$(calls)" = 1 ] && ok || bad "V2 rc 0 and 1 PUT (rc $RC, calls $(calls), err $(cat "$T/err"))"
[ "$(jq -c . "$M/body.1" 2>/dev/null)" = '{"scopes":[],"all_scopes":true}' ] && ok || bad "V2 the payload is the all_scopes barrier: $(cat "$M/body.1" 2>/dev/null)"
grep -q "PARTITION $SLUG#42@${HEAD1:0:12} lane=serial scopes=0 reason=serial path (bin/merge-conductor.sh)" "$LOG" && ok \
  || bad "V2 the decision line names the serial path: $(cat "$LOG")"

# ── V3: no verdict status on the head: 0 PUT, rc 1, one reason line ─────────
reset "$HEAD1" bin/a.sh
MERGIFY_CI_KEY="$KEY" run "$SLUG" 43; RC=$?
[ "$RC" = 1 ] && [ "$(calls)" = 0 ] && ok || bad "V3 no verdict: rc 1 and 0 PUT (rc $RC, calls $(calls))"
[ "$(grep -c . "$T/err")" = 1 ] && grep -q "^queue-scopes-put: refused: no lead-verdict or harness-verdict success on ${HEAD1:0:12}" "$T/err" && ok \
  || bad "V3 exactly 1 stderr line with the reason: $(cat "$T/err")"
[ "$(filecalls)" = 0 ] && ok || bad "V3 no file list is read after a refusal (file calls $(filecalls))"
# a pending lead-verdict is no clearance either
reset "$HEAD1" bin/a.sh; status lead-verdict=pending
MERGIFY_CI_KEY="$KEY" run "$SLUG" 43; RC=$?
[ "$RC" = 1 ] && [ "$(calls)" = 0 ] && grep -q '(pending)' "$T/err" && ok || bad "V3 a pending lead-verdict refuses (rc $RC, calls $(calls), err $(cat "$T/err"))"
# a failed status read is never a clearance
reset "$HEAD1" bin/a.sh; status lead-verdict=success; touch "$G/status-500"
MERGIFY_CI_KEY="$KEY" run "$SLUG" 43; RC=$?
[ "$RC" = 1 ] && [ "$(calls)" = 0 ] && ok || bad "V3 a failed status read refuses (rc $RC, calls $(calls), err $(cat "$T/err"))"

# ── V4: a lead BLOCK beside a builder success: 0 PUT ────────────────────────
reset "$HEAD1" bin/a.sh; status lead-verdict=failure harness-verdict=success
MERGIFY_CI_KEY="$KEY" run "$SLUG" 44; RC=$?
[ "$RC" = 1 ] && [ "$(calls)" = 0 ] && grep -q '(failure)' "$T/err" && ok || bad "V4 lead failure vetoes (rc $RC, calls $(calls), err $(cat "$T/err"))"

# ── V5: harness-verdict success alone clears ────────────────────────────────
reset "$HEAD1" bin/b.sh; status harness-verdict=success
MERGIFY_CI_KEY="$KEY" run "$SLUG" 45; RC=$?
[ "$RC" = 0 ] && [ "$(calls)" = 1 ] && ok || bad "V5 harness-verdict success: rc 0, 1 PUT (rc $RC, calls $(calls), err $(cat "$T/err"))"
[ "$(cat "$M/body.1" 2>/dev/null)" = "$(expect_json bin/b.sh)" ] && ok || bad "V5 payload: $(cat "$M/body.1" 2>/dev/null)"

# ── V6: more than QP_MAX_FILES files: the barrier, and the read stops early ─
reset "$HEAD1" $(for i in $(seq 1 250); do printf 'bin/f%03d.sh ' "$i"; done); status lead-verdict=success
MERGIFY_CI_KEY="$KEY" run "$SLUG" 46; RC=$?
[ "$RC" = 0 ] && [ "$(jq -c . "$M/body.1" 2>/dev/null)" = '{"scopes":[],"all_scopes":true}' ] && ok \
  || bad "V6 250 files is the barrier (rc $RC, body $(cat "$M/body.1" 2>/dev/null), err $(cat "$T/err"))"
[ "$(filecalls)" = 1 ] && ok || bad "V6 the file read stops after page 1 once the count passes QP_MAX_FILES (file calls $(filecalls))"
grep -q "reason=too-many-files (100 > 25)" "$LOG" && ok || bad "V6 the decision names too-many-files: $(cat "$LOG")"
# the bound is the knob: QP_MAX_FILES=300 reads every page (100, 100, 50)
reset "$HEAD1" $(for i in $(seq 1 250); do printf 'bin/f%03d.sh ' "$i"; done); status lead-verdict=success
QP_MAX_FILES=300 MERGIFY_CI_KEY="$KEY" run "$SLUG" 46; RC=$?
[ "$(filecalls)" = 3 ] && ok || bad "V6 with QP_MAX_FILES=300 all 3 pages are read (file calls $(filecalls), rc $RC)"
# the settings row lane.merge-conductor.qp_max_files decides, over the lib's
# default and over an env value (the conductor's lane_env_apply order)
row() { jq -nc --argjson fa "$(date +%s)" --arg v "$1" '{fetched_at:$fa, values:{"lane.merge-conductor.qp_max_files":$v}, seeded:{}}' > "$H/state/settings-cache.json"; }
F15=$(for i in $(seq 1 15); do printf 'bin/f%03d.sh ' "$i"; done)
F30=$(for i in $(seq 1 30); do printf 'bin/f%03d.sh ' "$i"; done)
row 10; reset "$HEAD1" $F15; status lead-verdict=success
MERGIFY_CI_KEY="$KEY" run "$SLUG" 46; RC=$?
[ "$RC" = 0 ] && grep -q "reason=too-many-files (15 > 10)" "$LOG" && ok || bad "V6 a row of 10 sends 15 files serial (rc $RC): $(cat "$LOG")"
row 40; reset "$HEAD1" $F30; status lead-verdict=success
MERGIFY_CI_KEY="$KEY" run "$SLUG" 46; RC=$?
[ "$RC" = 0 ] && grep -q "PARTITION $SLUG#46@" "$LOG" && ! grep -q too-many-files "$LOG" && ok || bad "V6 a row of 40 does not stop 30 files (rc $RC): $(cat "$LOG")"
row 10; reset "$HEAD1" $F15; status lead-verdict=success
QP_MAX_FILES=300 MERGIFY_CI_KEY="$KEY" run "$SLUG" 46; RC=$?
[ "$RC" = 0 ] && grep -q "reason=too-many-files (15 > 10)" "$LOG" && ok || bad "V6 the row beats an env value (rc $RC): $(cat "$LOG")"
printf '{"fetched_at":0,"values":{},"seeded":{}}\n' > "$H/state/settings-cache.json"
# a failed page is never read as a complete list
reset "$HEAD1" bin/a.sh; status lead-verdict=success; touch "$G/files-500"
MERGIFY_CI_KEY="$KEY" run "$SLUG" 46; RC=$?
[ "$RC" = 1 ] && [ "$(calls)" = 0 ] && ok || bad "V6 a failed file page refuses (rc $RC, calls $(calls), err $(cat "$T/err"))"

# ── X1: no key, or a malformed key: rc 2, 0 PUT, 0 gh calls, key never shown ─
reset "$HEAD1" bin/a.sh; status lead-verdict=success
( unset MERGIFY_CI_KEY; run "$SLUG" 47 ); RC=$?
[ "$RC" = 2 ] && [ "$(calls)" = 0 ] && [ "$(ghcalls)" = 0 ] && ok || bad "X1 no key: rc 2, 0 PUT, 0 gh (rc $RC, calls $(calls), gh $(ghcalls))"
grep -q 'MERGIFY_CI_KEY not set' "$T/err" && ok || bad "X1 the reason is named: $(cat "$T/err")"
# the key from global.env, parsed (never sourced): a key there is used
reset "$HEAD1" bin/a.sh; status lead-verdict=success
printf 'OTHER=1\nMERGIFY_CI_KEY="%s"\n' "$KEY" > "$H/env/global.env"
( unset MERGIFY_CI_KEY; run "$SLUG" 47 ); RC=$?
[ "$RC" = 0 ] && [ "$(calls)" = 1 ] && grep -q "Authorization: Bearer $KEY\"" "$M/stdin.1" && ok \
  || bad "X1 the key comes from global.env when the env has none (rc $RC, calls $(calls), err $(cat "$T/err"))"
rm -f "$H/env/global.env"
BADKEY='bad"key-fixture'
reset "$HEAD1" bin/a.sh; status lead-verdict=success
MERGIFY_CI_KEY="$BADKEY" run "$SLUG" 47; RC=$?
[ "$RC" = 2 ] && [ "$(calls)" = 0 ] && [ "$(ghcalls)" = 0 ] && ok || bad "X1 malformed key: rc 2, 0 PUT, 0 gh (rc $RC, calls $(calls), gh $(ghcalls))"
grep -q 'MERGIFY_CI_KEY is malformed' "$T/err" && ok || bad "X1 malformed is named: $(cat "$T/err")"
ALL=$(cat "$T/out" "$T/err" "$LOG" 2>/dev/null)
grep -qF -- "$BADKEY" <<<"$ALL" && bad "X1 the malformed key is never printed or logged" || ok
# the good key never reaches argv, stdout, stderr or the log
reset "$HEAD1" bin/a.sh; status lead-verdict=success
MERGIFY_CI_KEY="$KEY" run "$SLUG" 47
ALL=$(cat "$T/out" "$T/err" "$LOG" "$M"/argv.* 2>/dev/null)
grep -qF -- "$KEY" <<<"$ALL" && bad "X1 the key is never on argv, stdout, stderr or the log" || ok

# ── X2: Mergify answers 500: rc 1, not uploaded, no ledger ──────────────────
reset "$HEAD1" bin/a.sh; status lead-verdict=success; echo 500 > "$M/code"
MERGIFY_CI_KEY="$KEY" run "$SLUG" 48; RC=$?
[ "$RC" = 1 ] && ok || bad "X2 a 500 is rc 1 (rc $RC)"
grep -q "PARTITION $SLUG#48: scopes not uploaded on ${HEAD1:0:12} (HTTP 500)" "$LOG" && ok || bad "X2 the log says not uploaded: $(cat "$LOG")"
grep -q "PARTITION-PUT $SLUG#48@${HEAD1:0:12} by=op-fixture@box-fixture failed (HTTP 500)" "$LOG" && ok || bad "X2 the actor line says failed: $(cat "$LOG")"
grep -q 'scopes uploaded' "$LOG" && bad "X2 no uploaded line on a 500" || ok
[ -f "$LEDGER_DIR/example-org_cromford_48" ] && bad "X2 no ledger on a 500" || ok
grep -q 'queue-scopes-put: refused: .*HTTP 500' "$T/err" && ok || bad "X2 stderr names the answer: $(cat "$T/err")"

# ── X3: a closed PR; a repo that does not opt in; mode off ──────────────────
reset "$HEAD1" bin/a.sh; status lead-verdict=success; echo closed > "$G/state"
MERGIFY_CI_KEY="$KEY" run "$SLUG" 49; RC=$?
[ "$RC" = 1 ] && [ "$(calls)" = 0 ] && grep -q 'not open' "$T/err" && ok || bad "X3 a closed PR refuses (rc $RC, calls $(calls), err $(cat "$T/err"))"
printf 'slug=%s\ncheck=x\n' "$SLUG" > "$CONF"
reset "$HEAD1" bin/a.sh; status lead-verdict=success
MERGIFY_CI_KEY="$KEY" run "$SLUG" 49; RC=$?
[ "$RC" = 1 ] && [ "$(calls)" = 0 ] && [ "$(ghcalls)" = 0 ] && grep -q 'does not take manual scopes' "$T/err" && ok \
  || bad "X3 a conf with no queue_mode= refuses with 0 calls (rc $RC, calls $(calls), gh $(ghcalls), err $(cat "$T/err"))"
printf 'slug=%s\ncheck=x\nqueue_mode=parallel\n' "$SLUG" > "$CONF"
reset "$HEAD1" bin/a.sh; status lead-verdict=success
MERGIFY_CI_KEY="$KEY" run example-org/other-repo 49; RC=$?
[ "$RC" = 1 ] && [ "$(calls)" = 0 ] && ok || bad "X3 a repo with no conf refuses (rc $RC, calls $(calls))"
# usage
run "$SLUG"; RC=$?
[ "$RC" = 64 ] && ok || bad "X3 one argument is a usage error, rc 64 (rc $RC)"
run 'bad slug' 1; RC=$?
[ "$RC" = 64 ] && ok || bad "X3 a bad slug is a usage error, rc 64 (rc $RC)"

# ── X4: a second run on the same head: 0 more PUT ───────────────────────────
reset "$HEAD1" bin/a.sh; status lead-verdict=success
MERGIFY_CI_KEY="$KEY" run "$SLUG" 50
MERGIFY_CI_KEY="$KEY" run "$SLUG" 50; RC=$?
[ "$RC" = 0 ] && [ "$(calls)" = 1 ] && ok || bad "X4 the same head + payload is not PUT twice (rc $RC, calls $(calls))"
grep -q "PARTITION $SLUG#50: scopes uploaded on ${HEAD1:0:12} (already uploaded)" "$LOG" && ok || bad "X4 the ledger hit is logged: $(cat "$LOG")"
# a new head is a new PUT
printf '%s\n' "$HEAD2" > "$G/head"
MERGIFY_CI_KEY="$KEY" run "$SLUG" 50; RC=$?
[ "$RC" = 0 ] && [ "$(calls)" = 2 ] && ok || bad "X4 a new head is PUT again (rc $RC, calls $(calls))"

# ── L1: the actor line ──────────────────────────────────────────────────────
reset "$HEAD1" bin/a.sh; status lead-verdict=success
QSP_ACTOR='operator-fixture@hub-fixture' MERGIFY_CI_KEY="$KEY" run "$SLUG" 51
grep -Eq "^[0-9]{4}-[0-9]{2}-[0-9]{2} [0-9:]{8}Z PARTITION-PUT $SLUG#51@${HEAD1:0:12} by=operator-fixture@hub-fixture uploaded \(HTTP 204\)$" "$LOG" && ok \
  || bad "L1 one PARTITION-PUT line with the actor: $(cat "$LOG")"
[ "$(grep -c 'PARTITION-PUT' "$LOG")" = 1 ] && ok || bad "L1 exactly one actor line: $(cat "$LOG")"
grep -q "PARTITION-SCOPES $SLUG#51@${HEAD1:0:12} tests_a-test.sh" "$LOG" && ok || bad "L1 the scopes line: $(cat "$LOG")"

# ── R1: bin/queue-scopes-evidence.sh reads the result line as ok ────────────
EV=$(HARNESS="$H" bash "$H/bin/queue-scopes-evidence.sh" cromford 2>&1); RC=$?
[ "$RC" = 0 ] && grep -q 'newest=ok' <<<"$EV" && ok || bad "R1 queue-scopes-evidence reads newest=ok (rc $RC): $EV"
# ── R2: the decision line matches the queue-lanes-report regex ──────────────
DLINE=$(grep -o "PARTITION $SLUG#51@[0-9a-f]* lane=[a-z]* scopes=[0-9]* reason=.*" "$LOG")
REST="${DLINE#PARTITION "$SLUG"#}"
grep -Eq '^[0-9]+@[0-9a-f]+ lane=(scoped|serial) scopes=[0-9]+ reason=' <<<"$REST" && ok || bad "R2 the decision line parses: $DLINE"

# ── B1: budget — nothing reached a real host ────────────────────────────────
[ ! -s "$T/realhost" ] && ok || bad "B1 a call reached a real host: $(cat "$T/realhost")"

echo "PASS=$PASS FAIL=$FAIL"
[ "$FAIL" = 0 ]
