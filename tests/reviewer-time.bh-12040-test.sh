#!/bin/bash
# tests/reviewer-time.bh-12040-test.sh — BH-12040: the lead reviewer has its own
# time, and a stopped call that already holds its verdict is finished.
#
# Before: the reviewer got what the rules pack and the host suite left of
# LEAD_REVIEW_DEADLINE_S, no lane that runs outside a git worktree had the
# no-activity stop, and a call stopped at its timeout after it had written its
# verdict was bought again.
#
#   T1  the REAL bin/lead-review.sh: a rules pack that takes 3 s and one that
#       takes 0 s give agent-call the same time, 14400 with the knob unset; the
#       knob LEAD_REVIEW_REVIEWER_MAX_S sets it; a junk value is the default
#   T2  each part call gets the same time; the seconds of the reviewer are given
#       back to break-it, which still sees the time left before the call
#   T3  the REAL bin/agent-call.sh with AGENT_CALL_IDLE_NO_TREE=1 in a directory
#       that is no git worktree: a session with no activity is stopped (marker,
#       rc 143, 1 call); the session does not inherit the two opt-in envs
#   T4  tokens that grow: not stopped; without the opt-in: not armed; a
#       transcript that cannot be read: not stopped
#   T5  the in-build block of bin/run-build.sh gives `timeout` the deadline plus
#       the reviewer time plus 120 s; junk falls back
#   D1  cer_stopped_done: the table
#   D2  the real agent-call: a session stopped at its timeout, and one stopped
#       by the idle stop, each with a success envelope that ends in a verdict:
#       rc 0, 1 call, no marker, `stopped_rc=` on the cost row
#   D3  the real lead lane over the real agent-call on that answer: the verdict
#       is posted after 1 call
#   V1  no vendor call
# Run from anywhere: HARNESS_TEST_SANDBOX=1 bash tests/reviewer-time.bh-12040-test.sh
# hub-load: installs the closure of bin/jobs-client.sh into scratch roots; curl is a fake, no hub script runs against a hub
set -uo pipefail
. "$(dirname "$0")/lib/scratch.sh" || exit 1
SRC=$(cd "$(dirname "$0")/.." && pwd)
# The sections share no file, so they run side by side, each in its own scratch tree.
if [ -z "${BH12040_SECTION:-}" ]; then
  frc=0; pids=()
  for s in rules agent lane; do BH12040_SECTION=$s bash "${BASH_SOURCE[0]}" > "$T/$s.out" 2>&1 & pids+=($!); done
  for p in "${pids[@]}"; do wait "$p" || frc=1; done
  cat "$T"/*.out; exit "$frc"
fi
SECTION="$BH12040_SECTION"
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); }
bad() { FAIL=$((FAIL+1)); echo "FAIL: $1"; }
command -v jq >/dev/null || { echo "jq missing — skipping"; exit 0; }
command -v flock >/dev/null || { echo "FAIL: flock missing"; exit 1; }
export GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@example.invalid GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@example.invalid
export GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=/dev/null
export LEAD_REVIEW_MAX_PER_PR_DAY=200
unset AGENT_CALL_FP AGENT_CALL_GUARD_STAGE AGENT_CALL_TICKET AGENT_CALL_DONE_RE AGENT_CALL_IDLE_NO_TREE COST_KEY HARNESS_TICKET \
  LEAD_REVIEW_DIFF_MAX_BYTES LEAD_REVIEW_DEADLINE_S LEAD_REVIEW_REVIEWER_MAX_S LEAD_REVIEW_PART_REVIEW_ENABLED LEAD_REVIEW_PART_MAX \
  LEAD_REVIEW_PART_BYTES SESSION_IDLE_STOP_S SESSION_IDLE_FLOOR_MARGIN_S SESSION_IDLE_CHECK_POLLS HARNESS_SUITE_PROGRESS_FILE NP_NOW
R1=$'Findings\n- [BLOCK wrong-data] x\n\nVERDICT: BLOCK'
RE='^[#>* ]*VERDICT[*]*: *[*]* *(MERGE-WITH-NOTES|MERGE|BLOCK)[*]* *$'

if [ "$SECTION" = rules ]; then
# ══ D1: the rule "a stopped call is finished" ════════════════════════════════
mkdir -p "$T/d1"
env_json() { jq -nc --arg r "$1" --arg s "${2:-success}" --argjson e "${3:-false}" '{type:"result",subtype:$s,is_error:$e,result:$r}'; }
# d1 <name> <yes|no> <rc> <marker> <ere>; the envelope is on stdin
d1() {
  cat > "$T/d1/e.json"
  if ( . "$SRC/bin/lib/cli-end-reason.sh"; cer_stopped_done "$T/d1/e.json" "$3" "$4" "$5" ) 2>/dev/null; then got=yes; else got=no; fi
  [ "$got" = "$2" ] && ok || bad "D1 $1: want $2, got $got"
}
V=$'Findings\n- [BLOCK wrong-data] x\n\nVERDICT: BLOCK'
for rc in 124 137 143; do d1 "rc $rc with the verdict last" yes "$rc" 0 "$RE" < <(env_json "$V"); done
d1 "the idle marker with rc 0" yes 0 1 "$RE" < <(env_json "$V")
d1 "bold, blank lines after it" yes 124 0 "$RE" < <(env_json $'Findings\n- none\n\n**VERDICT: MERGE**\r\n\n  \n')
d1 "a bold label" yes 124 0 "$RE" < <(env_json $'Findings\n- none\n\n**VERDICT:** MERGE-WITH-NOTES')
d1 "two words" no 124 0 "$RE" < <(env_json $'Findings\n\nVERDICT: MERGE or BLOCK')
d1 "mid-sentence" no 124 0 "$RE" < <(env_json 'I first thought VERDICT: MERGE')
d1 "text after the verdict" no 124 0 "$RE" < <(env_json "$V"$'\nAnd one more thing')
d1 "is_error true" no 124 0 "$RE" < <(env_json "$V" success true)
d1 "another subtype" no 124 0 "$RE" < <(env_json "$V" error_max_turns)
d1 "an empty result" no 124 0 "$RE" < <(env_json '')
d1 "a result that is no string" no 124 0 "$RE" < <(jq -nc '{subtype:"success",is_error:false,result:["VERDICT: BLOCK"]}')
d1 "an empty envelope" no 124 0 "$RE" < <(printf '')
d1 "an envelope that is not JSON" no 124 0 "$RE" < <(printf 'VERDICT: BLOCK\n')
d1 "rc 1" no 1 0 "$RE" < <(env_json "$V")
d1 "rc 0 with no marker" no 0 0 "$RE" < <(env_json "$V")
d1 "no ERE" no 124 0 "" < <(env_json "$V")
d1 "an ERE that does not compile" no 124 0 "(" < <(env_json "$V")
# The ERE the lane passes is the one this table ran.
[ "$( . "$SRC/bin/lib/lead-review/reviewer-time.sh"; lr_done_re )" = "$RE" ] && ok || bad "D1 lr_done_re is not the ERE of this table"

# ══ T5: the outer limit of the in-build review ═══════════════════════════════
awk 'index($0, "# >>> inbuild lead review")==1 {f=1;next} index($0, "# <<< inbuild lead review")==1 {exit} f' "$SRC/bin/run-build.sh" > "$T/hook.sh"
mkdir -p "$T/hk/bin" "$T/hk/build" "$T/hkf"; printf '#!/bin/bash\nexit 0\n' > "$T/hk/bin/inbuild-lead-review.sh"
printf '#!/bin/bash\necho "$*" > "%s/hk/argv"\n' "$T" > "$T/hkf/timeout"; chmod +x "$T/hk/bin/inbuild-lead-review.sh" "$T/hkf/timeout"
t5() { # t5 <want> [VAR=VAL ...]
  local want="$1"; shift; rm -f "$T/hk/argv"
  env "$@" PATH="$T/hkf:$PATH" HARNESS="$T/hk" BUILD="$T/hk/build" PROJECT=p KEY=K VERDICT_WORD=APPROVE \
    PR_URL=https://github.com/o/r/pull/4 bash "$T/hook.sh"
  [[ "$(cat "$T/hk/argv" 2>/dev/null)" == "-k 30 $want "* ]] && ok || bad "T5 $*: want $want, got $(cut -c1-40 "$T/hk/argv" 2>/dev/null)"
}
t5 18120
t5 1920 LEAD_REVIEW_DEADLINE_S=1000 LEAD_REVIEW_REVIEWER_MAX_S=800
t5 15520 LEAD_REVIEW_DEADLINE_S=1000 LEAD_REVIEW_REVIEWER_MAX_S=junk
t5 4520 LEAD_REVIEW_DEADLINE_S=junk LEAD_REVIEW_REVIEWER_MAX_S=800

fi
# ══ T3, T4, D2: the real agent-call ══════════════════════════════════════════
mkdir -p "$T/fakebin"
# The fake claude: 3 transcript entries, then still for STUB_STILL_S seconds
# (STUB_TOKENS=1 goes on with entries). On TERM it ends as the CLI does: an
# envelope with STUB_RESULT, exit 0.
cat > "$T/fakebin/claude" <<'EOF'
#!/bin/bash
case " $* " in *" --help "*) printf -- '  --session-id <uuid>\n'; exit 0 ;; *" --version "*) echo 2.1.300; exit 0 ;; esac
sid=""; prev=""
for a in "$@"; do case "$prev" in --session-id|--resume) sid="$a" ;; esac; prev="$a"; done
cat > /dev/null
echo "claude $sid" >> "$HOME/calls.log"
printf 'idle=%s re=%s\n' "${AGENT_CALL_IDLE_NO_TREE-unset}" "${AGENT_CALL_DONE_RE-unset}" >> "$HOME/child-env"
P="$HOME/.claude/projects/-w"; mkdir -p "$P"; n=0
say() { jq -nc --arg r "${STUB_RESULT:-CLEAN DONE}" --arg s "$sid" '{type:"result",subtype:"success",is_error:false,result:$r,usage:{input_tokens:50,output_tokens:10,cache_read_input_tokens:0,cache_creation_input_tokens:0},session_id:$s,total_cost_usd:0.01}'; }
trap 'say; exit 0' TERM
entry() { n=$((n+1)); [ -n "${STUB_NO_TRANSCRIPT:-}" ] && return 0
  printf '{"type":"assistant","uuid":"u-%s","timestamp":"2026-12-09T18:00:00Z","message":{"id":"msg_%s","model":"claude-fable-5-1","usage":{"input_tokens":100,"output_tokens":10,"cache_read_input_tokens":0,"cache_creation_input_tokens":0}}}\n' "$n" "$n" >> "$P/$sid.jsonl"; }
entry; entry; entry; : > "$HOME/hang.marker"
for ((i = 0; i < ${STUB_STILL_S:-60} * 5; i++)); do [ -n "${STUB_TOKENS:-}" ] && entry; sleep 0.2; done  # soak-ok: the pace of the fake CLI; no assertion waits for it
say
EOF
printf '#!/bin/bash\necho "$0 $*" >> "$HOME/net.log"\nexit 7\n' > "$T/fakebin/grok"; cp "$T/fakebin/grok" "$T/fakebin/wget"
chmod +x "$T/fakebin/"*
if [ "$SECTION" = agent ]; then
cat > "$T/budgets.json" <<'EOF'
{"_units":"input_toks + cache_read","lanes":[{"lane":"rt","stage":"lead-review","project":"testproj","ceiling_tokens":2000000,"target_tokens":1000,"context_kill_tokens":1000000,"composition":[],"bounds":["[lane:context_kill] test fixture PENDING"]}]}
EOF
# ac <name> <timeout> [VAR=VAL ...] — one call in its own harness root $T/ac/<name>, in a cwd
# that is no git worktree. The clock file stands still until the fake claude is
# still, then jumps 10,000 s a second, so any window under that is passed.
ac() {
  local r="$T/ac/$1" to="$2" j; shift 2
  mkdir -p "$r"/{logs,locks,flags,state,bin,cwd,out,fb}
  scratch_install_closure bin/jobs-client.sh "$r" >/dev/null
  printf '#!/bin/bash\necho subscription\n' > "$r/bin/billing-mode.sh"; printf '#!/bin/bash\nexit 0\n' > "$r/bin/beat.sh"
  printf '#!/bin/bash\ncase "$*" in *jobs.invalid*) ;; *) echo "curl $*" >> "%s/net.log" ;; esac\nexit 7\n' "$r" > "$r/fb/curl"
  chmod +x "$r/bin/billing-mode.sh" "$r/bin/beat.sh" "$r/fb/curl"
  jq -nc --argjson fa "$(date -u +%s)" '{fetched_at:$fa,values:{},seeded:{}}' > "$r/state/settings-cache.json"
  date -u +%s > "$r/clock"
  ( for ((n = 0; n < 300; n++)); do [ -e "$r/hang.marker" ] && break; sleep 0.1; done  # soak-ok: a poll of hang.marker with a bound of 300 tries
    while [ -d "$r" ] && [ ! -e "$r/rc" ]; do echo $(( $(cat "$r/clock") + 10000 )) > "$r/clock.tmp" && mv -f "$r/clock.tmp" "$r/clock"; sleep 1; done ) &  # soak-ok: the ticker of the fake clock; it ends when the rc file is there
  j=$!
  ( cd "$r/cwd" && env PATH="$r/fb:$T/fakebin:$PATH" HARNESS="$r" HOME="$r" NP_NOW_FILE="$r/clock" CONTEXT_BUDGETS="$T/budgets.json" \
      CONTEXT_KILL_POLL_S=1 SESSION_IDLE_CHECK_POLLS=1 HARNESS_SECRET=fixture-secret JOBS_URL=https://jobs.invalid JOBS_RETRIES=0 \
      COST_TRANSCRIPT_ROWS=1 CALL_GUARD=0 LADDER_TIER2_GROK=0 LADDER_BACKOFF_SECS=0 "$@" \
      bash "$SRC/bin/agent-call.sh" lead-review testproj claude-fable-5-1 "$to" "$r/out/o.txt" "review it" >/dev/null 2>&1; echo $? > "$r/rc" )
  wait "$j" 2>/dev/null
}
# The calls do not share a file, so they run side by side.
ac still   120 AGENT_CALL_IDLE_NO_TREE=1 AGENT_CALL_DONE_RE="$RE" STUB_RESULT='half a review' &
ac tokens  120 AGENT_CALL_IDLE_NO_TREE=1 STUB_TOKENS=1 STUB_STILL_S=9 &
ac noopt   120 STUB_STILL_S=9 &
ac noread  120 AGENT_CALL_IDLE_NO_TREE=1 STUB_NO_TRANSCRIPT=1 STUB_STILL_S=9 &
ac tmo       4 AGENT_CALL_DONE_RE="$RE" STUB_RESULT="$R1" &
ac idledone 120 AGENT_CALL_IDLE_NO_TREE=1 AGENT_CALL_DONE_RE="$RE" STUB_RESULT="$R1" &
wait
rc() { cat "$T/ac/$1/rc" 2>/dev/null; }
calls() { grep -c '^claude ' "$T/ac/$1/calls.log" 2>/dev/null; }
OUTF() { echo "$T/ac/$1/out/o.txt"; }
[[ "$(cat "$(OUTF still).idle" 2>/dev/null)" == "rule=idle "*" window=2400 "*" wrote=0 "* ]] && [ "$(rc still)" = 143 ] && [ "$(calls still)" = 1 ] && ok \
  || bad "T3 rc=$(rc still) calls=$(calls still) marker='$(cat "$(OUTF still).idle" 2>/dev/null)': $(tail -3 "$T/ac/still/logs/failovers.log" 2>/dev/null)"
[ "$(sort -u "$T/ac/still/child-env" 2>/dev/null)" = "idle=unset re=unset" ] && ok || bad "T3 the session inherits the opt-in: $(cat "$T/ac/still/child-env" 2>/dev/null)"
for c in tokens noopt noread; do
  [ "$(rc $c)" = 0 ] && [ ! -e "$(OUTF $c).idle" ] && grep -q 'CLEAN DONE' "$(OUTF $c)" && ok || bad "T4 $c: rc=$(rc $c) marker='$(cat "$(OUTF $c).idle" 2>/dev/null)'"
done
for c in "tmo 124" "idledone 0"; do
  n=${c% *}; row=$(grep ',lead-review,claude,' "$T/ac/$n/logs/cost.csv" 2>/dev/null | tail -n 1)
  [ "$(rc "$n")" = 0 ] && [ "$(calls "$n")" = 1 ] && [ "$(cat "$(OUTF "$n")")" = "$R1" ] && ok || bad "D2 $n: rc=$(rc "$n") calls=$(calls "$n") out=$(tail -n 2 "$(OUTF "$n")" 2>/dev/null): $(tail -3 "$T/ac/$n/logs/failovers.log" 2>/dev/null)"
  [[ "$row" == *"stopped_rc="* ]] && [ ! -e "$(OUTF "$n").idle" ] && ok || bad "D2 $n: row '$row', marker $(ls "$(OUTF "$n")".* | paste -sd' ')"
done
[[ "$(tail -n 1 "$T/ac/tmo/logs/cost.csv")" == *"stopped_rc=124;end=success/0/"* ]] && ok || bad "D2 the note of the timeout: $(tail -n 1 "$T/ac/tmo/logs/cost.csv")"

fi
if [ "$SECTION" = lane ]; then
# ══ T1, T2, D3: the real lead lane ═══════════════════════════════════════════
HB="$T/h"; mkdir -p "$HB/bin" "$HB/prompts" "$HB/catalog/lanes.d" "$HB/state" "$HB/flags" "$HB/locks" "$T/repos" "$T/tmp" "$T/lb" "$T/log"
scratch_install_closure bin/lead-review.sh "$HB" >/dev/null || bad "closure of bin/lead-review.sh"
scratch_install_closure bin/jobs-client.sh "$HB" >/dev/null || bad "closure of bin/jobs-client.sh"
scratch_install_closure bin/transcript-scrub.sh "$HB" >/dev/null || bad "closure of bin/transcript-scrub.sh"
cp "$SRC/bin/box-for.sh" "$SRC/bin/fleet-conf.sh" "$HB/bin/"
cp "$SRC/catalog/lanes.d/_lib.json" "$SRC/catalog/lanes.d/_lib.lead-delta.json" "$HB/catalog/lanes.d/"
cp "$SRC/prompts/lead-review.md" "$SRC/prompts/lead-review-checklist.md" "$HB/prompts/"
echo box-demo > "$HB/state/box-name"
printf 'cromford example-org/cromford https://bh.test /api/board 1 box-demo\n' > "$HB/fleet.conf"
cat > "$HB/bin/agent-call.sh" <<EOF
#!/bin/bash
echo "\$4" >> "$T/log/times"
sleep "\$(cat "$T/agent.sleep" 2>/dev/null || echo 0)"
printf 'Findings\n- none\n\nVERDICT: MERGE\n' > "\$5"
EOF
cat > "$HB/bin/rules-pack.sh" <<EOF
#!/bin/bash
echo x >> "$T/log/pack"; sleep "\$(cat "$T/pack.sleep" 2>/dev/null || echo 0)"
EOF
printf '#!/bin/bash\nexit 0\n' > "$HB/bin/lane-alert.sh"; cp "$HB/bin/lane-alert.sh" "$HB/bin/beat.sh"
printf '#!/bin/bash\necho subscription\n' > "$HB/bin/billing-mode.sh"
chmod +x "$HB/bin/"*.sh
# break-it: the lane calls bi_review in a subshell of its own shell, so SECONDS is the lane's clock.
printf 'bi_review() { echo "${10} $SECONDS" >> "%s/log/bi"; echo "skipped:test off 0"; }\n' "$T" > "$HB/bin/lib/break-it.sh"
O="$T/origin.git"; W="$T/work"
fill() { mkdir -p "$(dirname "$1")"; awk -v n="$2" 'BEGIN { l = 0; while (l < n) { s = sprintf("row %07d filler\n", l); printf "%s", s; l += length(s) } }' > "$1"; }
git init -q --bare -b main "$O"; git init -q -b main "$W"
printf '# cromford fixture\n' > "$W/CLAUDE.md"
git -C "$W" add -A; git -C "$W" commit -qm base; git -C "$W" push -q "$O" main
pr() { git -C "$W" checkout -q -B "pr$1" main; eval "$2"; git -C "$W" add -A; git -C "$W" commit -qm "pr $1"; git -C "$W" push -q -f "$O" "HEAD:refs/pull/$1/head"; git -C "$W" rev-parse HEAD; }
SMALL=$(pr 52 'fill "$W/bin/small.sh" 1000')
PARTS=$(pr 51 'fill "$W/bin/u1.sh" 38000; fill "$W/bin/u2.sh" 38000')
git clone -q "$O" "$T/repos/cromford"
cat > "$T/lb/curl" <<EOF
#!/bin/bash
m=GET; body=""; url=""; prev=""
for a in "\$@"; do
  case "\$prev" in -X) m="\$a" ;; --data-binary|-d|--data) body="\$a" ;; esac
  case "\$a" in http*) url="\$a" ;; esac
  prev="\$a"
done
case "\$url" in https://jobs.test/*) ;; *) echo "\$url" >> "$T/log/vendor"; printf '{}\n599'; exit 0 ;; esac
p="\${url#https://jobs.test}"; code=200; out='{}'
( flock 9; printf '%s %s %s\n' "\$m" "\$p" "\$body" >> "$T/log/worker" ) 9>"$T/worker.lock"
case "\$m \$p" in
  "GET /api/conflict-hotspots"*) out='{"hotspots":[],"run":null,"total":0,"limit":10,"truncated":false}' ;;
  "GET /api/lead-reviews"*) out=\$(cat "$T/requests.json") ;;
  "POST /api/jobs") out='{"job":{"id":"job-7"}}' ;;
  "GET /api/model-routes/"*) out='{"ladder":[{"position":0,"model":"claude-fixture-1","runner":"claude"}],"source":"hub"}' ;;
  "GET /api/call-guard?"*) out='{"rows":[],"hours":24}' ;;
  "GET /api/ledger?"*) code=404; out='{"error":"not found"}' ;;
esac
printf '%s\n%s' "\$out" "\$code"
EOF
cat > "$T/lb/gh" <<EOF
#!/bin/bash
case "\$*" in *"-X GET repos/"*"/pulls/"*)
  printf 'HTTP/2 200\r\n\r\n'
  jq -nc --arg s "\$(cat "$T/livehead")" '{state:"open",head:{sha:\$s},base:{ref:"main"},title:"t",body:"b"}' ;;
esac
exit 0
EOF
chmod +x "$T/lb/curl" "$T/lb/gh"
LLOG="$HB/logs/lead-review.log"
lane() { # lane <pr> <sha> [VAR=VAL ...]
  local p="$1" s="$2"; shift 2
  rm -f "$T/log"/* "$LLOG"; scratch_rm "$HB/state/lead-reviews"; echo "$s" > "$T/livehead"
  jq -nc --argjson p "$p" --arg s "$s" '{requests:[{id:"lr-1",repo:"example-org/cromford",pr:$p,head_sha:$s,scope_notes:"n",prior_verdict_ref:"v",status:"requested"}],truncated:false}' > "$T/requests.json"
  ( cd "$T" && PATH="$T/lb:$PATH" HARNESS="$HB" HARNESS_SECRET=fixture-secret JOBS_URL=https://jobs.test JOBS_RETRIES=0 JOBS_BEAT_SECS=1 \
      TMPDIR="$T/tmp" REPOS_ROOT="$T/repos" FLEET_CONF="$HB/fleet.conf" LANE_GATE_DISABLE=1 GH_ETAG=0 LEAD_REVIEW_HOST_SUITE=always \
      LEAD_REVIEW_DIFF_MAX_BYTES=76000 env "$@" bash "$HB/bin/lead-review.sh" tick ) > "$T/out" 2>&1
}
result() { grep '^POST /api/lead-reviews/lr-1/result ' "$T/log/worker" 2>/dev/null | tail -n 1 | cut -d' ' -f3-; }
times() { paste -sd' ' "$T/log/times" 2>/dev/null; }
lane 52 "$SMALL"; fast=$(times); packs=$(grep -c x "$T/log/pack" 2>/dev/null)
echo 3 > "$T/pack.sleep"; lane 52 "$SMALL"; slow=$(times); rm -f "$T/pack.sleep"
[ "$packs" = 1 ] && [ "$fast" = 14400 ] && [ "$slow" = 14400 ] && ok || bad "T1 the reviewer's time: '$fast' with a fast rules pack, '$slow' with a slow one ($packs pack runs)"
lane 52 "$SMALL" LEAD_REVIEW_REVIEWER_MAX_S=900; [ "$(times)" = 900 ] && ok || bad "T1 the knob: '$(times)'"
lane 52 "$SMALL" LEAD_REVIEW_REVIEWER_MAX_S=junk; [ "$(times)" = 14400 ] && ok || bad "T1 a junk knob: '$(times)'"
echo 3 > "$T/agent.sleep"
lane 52 "$SMALL" LEAD_REVIEW_DEADLINE_S=1000; read -r left at < "$T/log/bi" || left=0 at=0
[ $((left + at)) -ge 1003 ] && [ "$left" -le 1000 ] && ok || bad "T2 break-it got $left s at second $at of a 1000 s deadline after a reviewer of 3 s"
lane 51 "$PARTS" LEAD_REVIEW_DEADLINE_S=1000; read -r left at < "$T/log/bi" || left=0 at=0; rm -f "$T/agent.sleep"
[ "$(times)" = "14400 14400" ] && ok || bad "T2 the part calls: '$(times)'"
[ $((left + at)) -ge 1006 ] && [ "$left" -le 1000 ] && ok || bad "T2 break-it after two parts of 3 s: $left s at second $at"

# D3: the same lane with the real agent-call and the fake claude, which is stopped at 4 s.
printf '#!/bin/bash\nexec bash "%s/bin/agent-call.sh" "$@"\n' "$SRC" > "$HB/bin/agent-call.sh"
cp "$T/fakebin/claude" "$T/fakebin/grok" "$T/lb/"; mkdir -p "$T/home"
lane 52 "$SMALL" HOME="$T/home" LEAD_REVIEW_REVIEWER_MAX_S=4 STUB_RESULT="$R1" CALL_GUARD=0 LADDER_TIER2_GROK=0 LADDER_BACKOFF_SECS=0 COST_TRANSCRIPT_ROWS=1
jq -e '.outcome == "done" and .verdict == "BLOCK"' <<<"$(result)" >/dev/null 2>&1 && [ "$(grep -c '^claude ' "$T/home/calls.log" 2>/dev/null)" = 1 ] && ok \
  || bad "D3 calls $(grep -c '^claude ' "$T/home/calls.log" 2>/dev/null), result $(result): $(tail -4 "$LLOG"); $(tail -3 "$HB/logs/failovers.log" 2>/dev/null)"

fi
cat "$T"/ac/*/net.log "$T/home/net.log" "$T/log/vendor" > "$T/net.all" 2>/dev/null
[ ! -s "$T/net.all" ] && ok || bad "V1 a vendor call: $(head -3 "$T/net.all")"
echo "reviewer-time.bh-12040 $SECTION: PASS=$PASS FAIL=$FAIL"
[ "$FAIL" -eq 0 ]
