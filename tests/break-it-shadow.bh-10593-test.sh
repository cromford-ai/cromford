#!/bin/bash
# tests/break-it-shadow.bh-10593-test.sh — BH-10593 (BH-10211 scope 3): every
# break-it could-not-run names its reason, durably, and the runner has a
# no-spend probe. Fixture model answers only (tests/fixtures/break-it.bh-6970/,
# read-only), stub setting_get / model_for / agent-call, no network, no model.
#
#   part U  "$SRC/bin/lib/break-it.sh" against a scratch repo:
#     S1  shadow, all pass: clean shadow 0, no break-it.why.
#     S2  shadow, three cases: failed:1 shadow 0, no break-it.why.
#     S3  no setpriv on PATH: could-not-run; break-it.why = no-setpriv; the
#         replay file and break-it.meta hold why=no-setpriv.
#     S4  a setpriv that cannot switch: why probe-failed, no case ran.
#     S5  a timeout that exits 124: why timeout.
#     S6  no break-it.* snapshot dir is left after S3-S5.
#     S7  a replay of S3's head: no call, break-it.why = no-setpriv; a replay
#         file with no why= line (written before BH-10593) gives unrecorded.
#     S9  no-framework, no-route, low-time, call-refused, no-json, no-case,
#         bad-import, parse-error, result-count: each from its fixture.
#     S10 the build writes no break_it.mode row (out of scope).
#     S11 lr_bi_why (bin/lib/lead-review/libs.d/ fragment): the slug for
#         could-not-run, unrecorded with no file, nothing for other results.
#   part R  "$SRC/bin/lead-review.sh" tick, whole (the BH-6970 part R harness):
#     S8  the report and log line for could-not-run carry the why; clean and
#         failed:1 lines do not change; the result detail is break-it:<word>
#         and the land lane's own BIRE regex turns it into --break-it <word>.
#   part P  "$SRC/bin/break-it-probe.sh":
#     P1  root + real setpriv + nobody: `break-it-probe: clean (as nobody, Ns)`, rc 0.
#     P2  a setpriv that cannot switch: `could-not-run why=probe-failed`, rc 1.
#     P3  a checkout with no tests/: rc 2. No temp dir left in P1-P3.
# Run from anywhere: HARNESS_TEST_SANDBOX=1 bash tests/break-it-shadow.bh-10593-test.sh
set -uo pipefail
. "$(dirname "$0")/lib/scratch.sh" || exit 1
SRC=$(cd "$(dirname "$0")/.." && pwd)
FX="$SRC/tests/fixtures/break-it.bh-6970"
LIB="$SRC/bin/lib/break-it.sh"
PROBE="$SRC/bin/break-it-probe.sh"
PROMPT="$SRC/prompts/lead-review.d/break-it.md"
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); }
bad() { FAIL=$((FAIL+1)); echo "FAIL: $1"; }
command -v jq >/dev/null || { echo "jq missing — skipping"; exit 0; }
export GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@example.invalid GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@example.invalid
export GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=/dev/null
unset AGENT_CALL_FP AGENT_CALL_GUARD_STAGE AGENT_CALL_ROW_NOTE AGENT_CALL_ROLE AGENT_CALL_BUDGET_USD AGENT_CALL_NO_TOOLS \
  LEAD_REVIEW_BUILDS_ON_BUILDER HARNESS_VERDICT_AUTHORS HARNESS_OPERATOR_LOGIN BOX_NAME JOBS_BOX HUB_BOX_NAME HARNESS_SECRET

# ── the scratch repo (the BH-6970 shape): bin/greet.sh, a shell head and a worker head ──
ORIG="$T/origin.git"; WK="$T/work"
git init -q --bare -b main "$ORIG"; git init -q -b main "$WK"
mkdir -p "$WK/bin" "$WK/tests" "$WK/worker/jobs/src" "$WK/worker/jobs/test"
printf '#!/bin/bash\necho "hi $1"\n' > "$WK/bin/greet.sh"
printf '#!/bin/bash\nexit 0\n' > "$WK/tests/base-test.sh"
printf '{"type":"module"}\n' > "$WK/worker/jobs/package.json"
printf 'export const add = (a, b) => a + b;\n' > "$WK/worker/jobs/src/add.js"
printf '// keep\n' > "$WK/worker/jobs/test/keep.test.js"
git -C "$WK" add -A; git -C "$WK" commit -qm base; git -C "$WK" push -q "$ORIG" main
printf '#!/bin/bash\n# greet <name>: hello <name>; no name says hello world\necho "hello ${1}"\n' > "$WK/bin/greet.sh"
git -C "$WK" commit -qam "BH-9001: greet"; HS=$(git -C "$WK" rev-parse HEAD)
git -C "$WK" push -q "$ORIG" "HEAD:refs/heads/h-shell"
git -C "$WK" checkout -q -b h-worker main
printf 'export const add = (a, b) => a + b; // sum\n' > "$WK/worker/jobs/src/add.js"; printf 'export const sub = (a, b) => a - b;\n' > "$WK/worker/jobs/src/sub.js"
git -C "$WK" add -A; git -C "$WK" commit -qm worker; HW=$(git -C "$WK" rev-parse HEAD); git -C "$WK" push -q "$ORIG" h-worker
WT="$T/wt"; git clone -q "$ORIG" "$WT"; git -C "$WT" fetch -q origin h-shell h-worker
NORIG="$T/norigin.git"; NWK="$T/nwork"; git init -q --bare -b main "$NORIG"; git init -q -b main "$NWK"
mkdir -p "$NWK/src"; printf 'a\n' > "$NWK/src/a.txt"; git -C "$NWK" add -A; git -C "$NWK" commit -qm base; git -C "$NWK" push -q "$NORIG" main
printf 'b\n' > "$NWK/src/a.txt"; git -C "$NWK" commit -qam change; HN=$(git -C "$NWK" rev-parse HEAD); git -C "$NWK" push -q "$NORIG" "HEAD:refs/heads/h"
NWT="$T/nwt"; git clone -q "$NORIG" "$NWT"; git -C "$NWT" fetch -q origin h; git -C "$NWT" checkout -q --detach "$HN"

# ═══════════════════════ part U: bin/lib/break-it.sh ═══════════════════════
UH="$T/uh"; mkdir -p "$UH/bin" "$UH/prompts/lead-review.d" "$UH/state" "$T/log" "$T/set" "$T/tbin" "$T/spbin"
cp "$PROMPT" "$UH/prompts/lead-review.d/"
cat > "$UH/bin/agent-call.sh" <<EOF
#!/bin/bash
echo "\$*" >> "$T/log/calls"
cat "$T/answer" > "\$5" 2>/dev/null
exit "\$(cat "$T/acrc" 2>/dev/null || echo 0)"
EOF
chmod +x "$UH/bin/agent-call.sh"
printf '#!/bin/bash\nexit 124\n' > "$T/tbin/timeout"; chmod +x "$T/tbin/timeout"
printf '#!/bin/bash\necho "setpriv: setgroups failed: Operation not permitted" >&2\nexit 1\n' > "$T/spbin/setpriv"; chmod +x "$T/spbin/setpriv"
HARNESS="$UH"; H="$UH"
setting_get() { [ -f "$T/set/$1" ] || return 2; cat "$T/set/$1"; }
model_for() { [ -e "$T/no-route" ] && return 75; [ "$1" = review-break-it ] && echo fixture-breakit-model; }
log() { echo "$*" >> "$T/log/lane"; }
# shellcheck source=bin/lib/break-it.sh
. "$LIB" || { echo "FAIL: bin/lib/break-it.sh does not source"; exit 1; }
jq -nc '{body:"## Acceptance tests\n- G1 no name prints hello world\n"}' > "$T/issue.json"
printf 'BH-9001: greet\n' > "$T/body.md"
OUTF="$T/review.out"
reset_u() { # reset_u <answer fixture|-> <mode> [head] — a clean slate for one bi_review
  scratch_rm "$UH/state/break-it"; scratch_rm "$T/wt.bi"; rm -f "$T/log/"*; mkdir -p "$T/log"
  rm -f "$T/acrc" "$T/no-route" "$T/set/"*
  [ "$1" = - ] || cp "$FX/$1" "$T/answer"
  printf '%s' "$2" > "$T/set/break_it.mode"
  printf 'Findings\n- none\n\nVERDICT: MERGE\n' > "$OUTF"
  git -C "$WT" checkout -q --detach "${3:-$HS}"
}
NOTES_MED="auto: builder APPROVE on x; review-tier:medium review-mode:full"
review() { # review <head> [left] [wt] -> BIR (the one output line)
  BIR=$(bi_review example-org/demo-os 77 "$1" demo-os "${3:-$WT}" main "$NOTES_MED" "BH-9001: greet" "$OUTF" "${2:-600}" "$T/issue.json" "$T/body.md")
}
calls() { [ -f "$T/log/calls" ] && wc -l < "$T/log/calls" | tr -d ' ' || echo 0; }
BIOD="$T/wt.bi"
why() { cat "${1:-$BIOD}/break-it.why" 2>/dev/null; }
REPLAY="$UH/state/break-it/example-org_demo-os-77-$HS.result"

# The drop to nobody (as in the BH-6970 suite): real where this box can do it,
# else a stub setpriv/chown/id so the cases still decide.
REAL_ID=$(command -v id)
ISO=0
if [ "$(id -u)" = 0 ] && command -v setpriv > /dev/null 2>&1 && id nobody > /dev/null 2>&1 \
   && setpriv --reuid="$(id -u nobody)" --regid="$(id -g nobody)" --clear-groups true > /dev/null 2>&1; then
  ISO=1
else
  mkdir -p "$T/isobin"
  printf '#!/bin/bash\nwhile [ "$#" -gt 0 ]; do case "$1" in --*) shift ;; *) break ;; esac; done\nexec "$@"\n' > "$T/isobin/setpriv"
  printf '#!/bin/bash\nexit 0\n' > "$T/isobin/chown"
  printf '#!/bin/bash\ncase "$*" in "-u nobody") exec %s -u ;; "-g nobody") exec %s -g ;; *) exec %s "$@" ;; esac\n' "$REAL_ID" "$REAL_ID" "$REAL_ID" > "$T/isobin/id"
  chmod +x "$T/isobin/setpriv" "$T/isobin/chown" "$T/isobin/id"
  PATH="$T/isobin:$PATH"; export PATH
  echo "note: no real setpriv drop here; a stub setpriv runs the cases as $(id -un)"
fi
# A PATH with every command this one has, except setpriv.
mkdir -p "$T/nosp"
IFS=: read -r -a _pdirs <<<"$PATH"
for d in "${_pdirs[@]}"; do
  [ -d "$d" ] || continue
  for f in "$d"/*; do
    b=${f##*/}; [ "$b" = setpriv ] && continue
    [ -x "$f" ] && [ ! -e "$T/nosp/$b" ] && ln -s "$f" "$T/nosp/$b"
  done
done
touch "$T/start.mark"

# ── S1 all pass: clean, no reason ──
reset_u all-pass.txt shadow; review "$HS"
[ "$BIR" = "clean shadow 0" ] && ok || bad "S1 '$BIR', want 'clean shadow 0': $(cat "$T/log/lane" 2>/dev/null)"
[ -e "$T/wt.bi/break-it.why" ] && bad "S1 a clean run wrote break-it.why: $(why)" || ok
grep -q '^why=' "$REPLAY" 2>/dev/null && bad "S1 a clean replay file has a why= line" || ok

# ── S2 one case fails: failed:1, no reason ──
reset_u three-cases.txt shadow; review "$HS"
[ "$BIR" = "failed:1 shadow 0" ] && ok || bad "S2 '$BIR', want 'failed:1 shadow 0'"
[ -e "$T/wt.bi/break-it.why" ] && bad "S2 a failed run wrote break-it.why: $(why)" || ok

# ── S3 no setpriv: could-not-run with why no-setpriv, in the replay file and meta ──
reset_u three-cases.txt shadow; PATH="$T/nosp" review "$HS"
[ "$BIR" = "could-not-run shadow 0" ] && ok || bad "S3 '$BIR', want 'could-not-run shadow 0'"
[ "$(why)" = no-setpriv ] && ok || bad "S3 break-it.why is '$(why)', want no-setpriv"
grep -qx 'why=no-setpriv' "$REPLAY" 2>/dev/null && ok || bad "S3 the replay file has no why=no-setpriv: $(cat "$REPLAY" 2>/dev/null)"
[ "$(head -n 1 "$REPLAY" 2>/dev/null)" = could-not-run ] && ok || bad "S3 the replay file's first line is not the word"
grep -qx 'why=no-setpriv' "$T/wt.bi/break-it.meta" 2>/dev/null && ok || bad "S3 break-it.meta has no why=no-setpriv"
grep -q 'setpriv is not installed' "$T/log/lane" && ok || bad "S3 the box log lost its line: $(cat "$T/log/lane" 2>/dev/null)"

# ── S7 replay of S3's head: no call, the stored reason comes back ──
rm -f "$T/log/calls"; review "$HS"
[ "$BIR" = "could-not-run shadow 0" ] && [ "$(calls)" = 0 ] && ok || bad "S7 replay: '$BIR', $(calls) call(s)"
[ "$(why)" = no-setpriv ] && ok || bad "S7 the replay restored why '$(why)', want no-setpriv"
grep -v '^why=' "$REPLAY" > "$T/old.result"; cp "$T/old.result" "$REPLAY"
review "$HS"
[ "$(why)" = unrecorded ] && ok || bad "S7 an old replay file with no why= gave '$(why)', want unrecorded"
grep -qx 'why=unrecorded' "$T/wt.bi/break-it.meta" && ok || bad "S7 break-it.meta has no why=unrecorded"
grep -q '^why=' "$REPLAY" && bad "S7 a replay rewrote the replay file" || ok

# ── S4 a setpriv that cannot switch: probe-failed, no case ran ──
reset_u three-cases.txt shadow; PATH="$T/spbin:$PATH" review "$HS"
[ "$BIR" = "could-not-run shadow 0" ] && [ "$(why)" = probe-failed ] && ok || bad "S4 '$BIR' why '$(why)', want could-not-run probe-failed"
grep -q '^BREAKIT ' "$T/wt.bi/break-it.txt" 2>/dev/null && bad "S4 a case ran without the drop" || ok

# ── S5 a timeout: why timeout ──
reset_u three-cases.txt shadow; PATH="$T/tbin:$PATH" review "$HS"
[ "$BIR" = "could-not-run shadow 0" ] && [ "$(why)" = timeout ] && ok || bad "S5 '$BIR' why '$(why)', want could-not-run timeout"
grep -qx 'why=timeout' "$REPLAY" 2>/dev/null && ok || bad "S5 the replay file has no why=timeout"

# ── S6 no snapshot dir left ──
[ -n "$(find "${TMPDIR:-/tmp}" -maxdepth 1 -name 'break-it.*' -newer "$T/start.mark" 2>/dev/null)" ] && bad "S6 a snapshot dir is left behind" || ok

# ── S9 each reason slug from its fixture ──
s9() { # s9 <want slug> <want calls>
  [ "$BIR" = "could-not-run shadow 0" ] && ok || bad "S9 $1: '$BIR', want could-not-run"
  [ "$(why)" = "$1" ] && ok || bad "S9 want why '$1', got '$(why)': $(tail -n 2 "$T/log/lane" 2>/dev/null)"
  [ "$(calls)" = "$2" ] && ok || bad "S9 $1: $(calls) call(s), want $2"
}
reset_u three-cases.txt shadow; BIOD="$NWT.bi"; review "$HN" 600 "$NWT"; s9 no-framework 0; BIOD="$T/wt.bi"
reset_u three-cases.txt shadow; : > "$T/no-route"; review "$HS"; s9 no-route 0
reset_u three-cases.txt shadow; review "$HS" 90; s9 low-time 0
reset_u three-cases.txt shadow; echo 75 > "$T/acrc"; review "$HS"; s9 call-refused 1
[ -e "$REPLAY" ] && bad "S9 call-refused wrote a replay file" || ok
reset_u - shadow; printf 'Here: {"cases": [oops]}\n' > "$T/answer"; review "$HS"; s9 no-json 1
grep -qx 'why=no-json' "$REPLAY" 2>/dev/null && ok || bad "S9 no-json: the paid answer's replay file has no why="
reset_u zero-cases.txt shadow; review "$HS"; s9 no-case 1
# garbage.txt holds no {...}: jq yields an empty stream, so it ends at no-case too (BH-6970 behavior).
reset_u garbage.txt shadow; review "$HS"; s9 no-case 1
reset_u - shadow
printf '{"framework":"shell","imports":[],"cases":[{"name":"broken","body":"if then fi ("}]}\n' > "$T/answer"
review "$HS"; s9 parse-error 1
reset_u short-run.txt shadow; review "$HS"; s9 result-count 1
if command -v node >/dev/null 2>&1; then
  reset_u node-bad-import.txt shadow "$HW"; review "$HW"; s9 bad-import 1
else
  echo "note: node missing; S9 bad-import is skipped"
fi

# ── S10 no break_it.mode write anywhere in the change ──
grep -nE 'setting_set|break_it\.mode' "$PROBE" 2>/dev/null | grep -v '^[0-9]*:#' && bad "S10 the probe names break_it.mode or setting_set" || ok
grep -n 'setting_set' "$LIB" && bad "S10 bin/lib/break-it.sh writes a setting" || ok
# The probe's knob has a seed row (worker/jobs/schema.d/202611281200-bh-10593-break-it-probe.sql).
SEEDP="$SRC/worker/jobs/schema.d/202611281200-bh-10593-break-it-probe.sql"
grep -q "('break_it.probe_left_s','120'," "$SEEDP" 2>/dev/null && ok || bad "S10 no seed row for break_it.probe_left_s"
grep -q "_bi_int probe_left_s 60 3600 120" "$PROBE" && ok || bad "S10 the probe does not read break_it.probe_left_s with fallback 120"

# ── S11 lr_bi_why, the lead-review libs.d fragment that reads break-it.why ──
WHYLIB="$SRC/bin/lib/lead-review/libs.d/202611281300-bh-10593-break-it-why.sh"
( unset -f lr_bi_why; . "$WHYLIB" || exit 9; d="$T/why11"; mkdir -p "$d"
  [ -z "$(lr_bi_why clean "$d")" ] || exit 1
  [ -z "$(lr_bi_why failed:1 "$d")" ] || exit 2
  [ "$(lr_bi_why could-not-run "$d")" = unrecorded ] || exit 3
  printf 'no-setpriv\nextra\n' > "$d/break-it.why"
  [ "$(lr_bi_why could-not-run "$d")" = no-setpriv ] || exit 4
  [ -z "$(lr_bi_why skipped:nolib "$d")" ] || exit 5
  printf 'Bad_Slug!42\n' > "$d/break-it.why"
  [ "$(lr_bi_why could-not-run "$d")" = adlug ] || exit 6 ) && ok || bad "S11 lr_bi_why step $? failed"

# ═══════════════════════ part R: bin/lead-review.sh tick (S8) ═══════════════════════
unset -f setting_get model_for log
unset HARNESS H
HB="$T/hb"; mkdir -p "$HB/bin" "$HB/prompts/lead-review.d" "$HB/catalog/lanes.d" "$HB/state" "$HB/env" "$T/brepos" "$T/bbin" "$T/rlog" "$T/tmp"
cat > "$HB/bin/agent-call.sh" <<EOF
#!/bin/bash
echo "\${AGENT_CALL_ROLE:-<unset>}" >> "$T/rlog/roles"
if [ "\${AGENT_CALL_ROLE:-}" = review-break-it ]; then cat "$T/banswer" > "\$5"
else printf 'Findings\n- none\n\nVERDICT: MERGE\n' > "\$5"; fi
exit 0
EOF
chmod +x "$HB/bin/agent-call.sh"
scratch_install_closure bin/lead-review.sh "$HB" >/dev/null || bad "R closure of bin/lead-review.sh"
scratch_install_closure bin/jobs-client.sh "$HB" >/dev/null || bad "R closure of bin/jobs-client.sh"
cp "$SRC/bin/box-for.sh" "$SRC/bin/fleet-conf.sh" "$HB/bin/"
cp "$SRC/catalog/lanes.d/_lib.json" "$SRC/catalog/lanes.d/_lib.lead-delta.json" "$HB/catalog/lanes.d/"
cp "$SRC/catalog/review-always-block.tsv" "$SRC/catalog/review-nits.tsv" "$SRC/catalog/review-golive.tsv" "$HB/catalog/" 2>/dev/null
cp "$SRC/prompts/lead-review.md" "$SRC/prompts/lead-review-checklist.md" "$SRC/prompts/lead-review-builds-on.md" "$HB/prompts/"
cp "$PROMPT" "$HB/prompts/lead-review.d/"
echo box-demo > "$HB/state/box-name"
printf 'demo-os example-org/demo-os https://demo.test /api/board 1 box-demo\n' > "$HB/fleet.conf"
BLOG="$HB/logs/lead-review.log"
git -C "$WK" push -q "$ORIG" "$HS:refs/pull/77/head"
git clone -q "$ORIG" "$T/brepos/demo-os"
cat > "$T/bbin/curl" <<EOF
#!/bin/bash
m=GET; url=""; prev=""; body=""
for a in "\$@"; do
  case "\$prev" in -X) m="\$a" ;; --data-binary|-d|--data) body="\$a" ;; esac
  case "\$a" in http*) url="\$a" ;; esac
  prev="\$a"
done
case "\$body" in @*) body=\$(cat "\${body#@}") ;; esac
p="\${url#https://jobs.test}"
printf '%s %s %s\n' "\$m" "\$p" "\$body" >> "$T/rlog/worker"
code=200; out='{}'
case "\$m \$p" in
  "GET /api/lead-reviews"*) out=\$(cat "$T/requests.json") ;;
  "POST /api/jobs") out='{"job":{"id":"job-7"}}' ;;
  "GET /api/settings/break_it.mode") out='{"setting":{"key":"break_it.mode","value":"shadow"}}' ;;
  "GET /api/settings/"*) code=404; out='{"error":"no such setting"}' ;;
  "GET /api/model-routes/review-break-it"*) out='{"ladder":[{"position":0,"model":"fixture-breakit-model","runner":"claude"}],"source":"hub"}' ;;
  "GET /api/model-routes/"*) out='{"ladder":[{"position":0,"model":"fixture-lead-model","runner":"claude"}],"source":"hub"}' ;;
esac
printf '%s\n%s' "\$out" "\$code"
EOF
cat > "$T/bbin/gh" <<EOF
#!/bin/bash
case "\$*" in
  *"-X GET repos/"*"/pulls/"*"/reviews"*) printf 'HTTP/2 200\r\n\r\n[]\n' ;;
  *"-X GET repos/"*"/pulls/"*)
    printf 'HTTP/2 200\r\n\r\n'
    jq -nc --arg s "$HS" '{state:"open",head:{sha:\$s,ref:"ticket/bh-9001",repo:{full_name:"example-org/demo-os"}},base:{ref:"main"},title:"BH-9001: greet",body:"BH-9001\n\n## Acceptance tests\n- G1 no name prints hello world\n"}' ;;
esac
exit 0
EOF
chmod +x "$T/bbin/curl" "$T/bbin/gh"
# The land lane's own regex, read from the script (part L of BH-6970 pins its table).
BIRE_LINE=$(grep -m1 "^ *BIRE='" "$SRC/bin/lead-review-land.sh" | sed 's/^ *//')
eval "$BIRE_LINE"
tick() { # tick <tag> <answer fixture> [extra PATH dir]
  rm -f "$T/rlog/"*; scratch_rm "$HB/state/lead-reviews"; scratch_rm "$HB/state/lead-review"; scratch_rm "$HB/state/break-it"
  scratch_rm "$HB/state/model-routes"; mkdir -p "$HB/state/lead-reviews"; rm -f "$BLOG"
  cp "$FX/$2" "$T/banswer"
  jq -nc --arg s "$HS" --arg n "$NOTES_MED" '{requests:[{id:"lr-1",repo:"example-org/demo-os",pr:77,head_sha:$s,
    scope_notes:$n,prior_verdict_ref:"v",status:"requested"}],truncated:false}' > "$T/requests.json"
  ( cd "$T" && env PATH="${3:+$3:}$T/bbin:$PATH" HARNESS="$HB" HARNESS_SECRET=test-secret JOBS_URL=https://jobs.test \
      JOBS_RETRIES=0 JOBS_BEAT_SECS=1 TMPDIR="$T/tmp" REPOS_ROOT="$T/brepos" FLEET_CONF="$HB/fleet.conf" \
      LANE_GATE_DISABLE=1 GH_ETAG=0 bash "$HB/bin/lead-review.sh" tick ) > "$T/rout.$1" 2>&1
  cp "$HB/state/lead-reviews/lr-77-${HS:0:12}.md" "$T/report.$1" 2>/dev/null || : > "$T/report.$1"
  cp "$BLOG" "$T/rlane.$1" 2>/dev/null || : > "$T/rlane.$1"
  RDET=$(sed -n 's#^POST /api/lead-reviews/lr-1/result \(.*\)$#\1#p' "$T/rlog/worker" 2>/dev/null | head -n 1 | jq -r '.detail // ""' 2>/dev/null)
  LAND=-; [[ "$RDET" =~ $BIRE ]] && LAND="${BASH_REMATCH[2]}"
}
tick s8c all-pass.txt
grep -qx -- '- break-it (BH-6970): clean (mode shadow)' "$T/report.s8c" && ok || bad "S8 clean report line changed: $(grep -- '- break-it' "$T/report.s8c")"
[ "$RDET" = "break-it:clean" ] && [ "$LAND" = clean ] && ok || bad "S1 detail '$RDET' land '$LAND', want break-it:clean -> clean: $(tail -n 4 "$T/rlane.s8c")"
tick s8f three-cases.txt
grep -qx -- '- break-it (BH-6970): failed:1 (mode shadow)' "$T/report.s8f" && ok || bad "S8 failed report line changed: $(grep -- '- break-it' "$T/report.s8f")"
[ "$RDET" = "break-it:failed:1" ] && [ "$LAND" = failed:1 ] && ok || bad "S2 detail '$RDET' land '$LAND', want break-it:failed:1 -> failed:1"
tick s8n three-cases.txt "$T/spbin"
grep -qx -- '- break-it (BH-6970): could-not-run (mode shadow; why: probe-failed)' "$T/report.s8n" && ok \
  || bad "S8 the could-not-run report line has no why: $(grep -- '- break-it' "$T/report.s8n") $(tail -n 4 "$T/rlane.s8n")"
grep -q 'break-it: could-not-run (mode shadow, why probe-failed)' "$T/rlane.s8n" && ok || bad "S8 the lane log line has no why"
[ "$RDET" = "break-it:could-not-run" ] && [ "$LAND" = could-not-run ] && ok || bad "S8 detail '$RDET' changed (want break-it:could-not-run)"

# ═══════════════════════ part P: bin/break-it-probe.sh ═══════════════════════
mkdir -p "$T/ptmp"; NOTESTS="$T/notests"; git init -q -b main "$NOTESTS"; printf 'a\n' > "$NOTESTS/a"; git -C "$NOTESTS" add -A; git -C "$NOTESTS" commit -qm a
probe() { # probe <checkout> [extra PATH dir] -> POUT, PRC
  POUT=$(env -u HARNESS_SECRET PATH="${2:+$2:}$PATH" TMPDIR="$T/ptmp" HARNESS="$T/no-harness" bash "$PROBE" "$1" 2>"$T/probe.err"); PRC=$?
}
if [ ! -f "$PROBE" ]; then
  bad "P0 bin/break-it-probe.sh does not exist"
else
  if [ "$ISO" = 1 ]; then
    probe "$WT"
    [ "$PRC" = 0 ] && [[ "$POUT" =~ ^break-it-probe:\ clean\ \(as\ nobody,\ [0-9]+s\)$ ]] && ok || bad "P1 rc $PRC '$POUT': $(cat "$T/probe.err")"
  else
    echo "note: P1 skipped: this box cannot drop to nobody (not root, no setpriv or no nobody)"
  fi
  probe "$WT" "$T/spbin"
  [ "$PRC" = 1 ] && [ "$POUT" = "break-it-probe: could-not-run why=probe-failed" ] && ok || bad "P2 rc $PRC '$POUT', want rc 1 why=probe-failed"
  probe "$NOTESTS"
  [ "$PRC" = 2 ] && [ "$POUT" = "break-it-probe: could-not-run why=no-tests-dir" ] && ok || bad "P3 rc $PRC '$POUT', want rc 2 why=no-tests-dir"
  [ -z "$(ls -A "$T/ptmp" 2>/dev/null)" ] && ok || bad "P3 the probe left files in TMPDIR: $(ls -A "$T/ptmp")"
  [ -e "$T/no-harness" ] && bad "P3 the probe wrote under HARNESS" || ok
  grep -nE 'agent-call|gh_rest|curl ' "$PROBE" | grep -v '^[0-9]*: *#' && bad "P0 the probe names a network or model call" || ok
fi

echo "break-it-shadow.bh-10593: PASS=$PASS FAIL=$FAIL"
[ "$FAIL" -eq 0 ]
