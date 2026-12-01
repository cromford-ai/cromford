#!/bin/bash
# tests/resume-leg-cost.bh-11155-test.sh — a resumed claude leg writes only its
# own cost, and the no-progress ceiling rule counts tokens from the resume.
#
# THE DEFECT (BH-11155). bin/agent-call.sh's cost_row_source read the WHOLE
# session transcript for a row, and a leg started with `--resume <sid>` reuses
# the session id. So every leg after a resume wrote the cumulative session
# cost: 464 of 466 resumed pairs rose, and sum minus max per session was
# 1,801 USD over 359 sessions in 7 days. The no-progress ceiling rule read the
# same whole-session total, so a resumed session that was near its ceiling was
# stopped 15-19 s after the resume (30 kills, 524 USD).
#
# Cases:
#   R1  cost_row_source with a leg-1 baseline: the row is leg 2 only
#       (USD 0.400000, tokens of leg 2) and the note token says the baseline.
#   R2  DRIVEN: bin/agent-call.sh with a stub claude that times out twice and
#       then succeeds. The ladder resumes the session twice. The 3 cost rows
#       add up to the session total that bin/transcript-cost.sh reads.
#   R3  the baseline read failed on a resumed leg: the row keeps the whole
#       session number and says resumed:base=unread.
#   R4  no resume: no baseline, the row is the same as before.
#   R5  context_meter on a resumed session (base 950,000, total 960,000, cap
#       1,000,000, pct 90, 15 s): no rule=ceiling stop.
#   R6  same with base 0 (not resumed): rule=ceiling, as before; and 10 s with
#       min 20 is never rule=time.
#
# No network: stub claude/curl on PATH, stub transcript readers.
set -uo pipefail
. "$(dirname "$0")/lib/scratch.sh" || exit 1
DIR=$(cd "$(dirname "$0")/.." && pwd)
SRC="$DIR/bin/agent-call.sh"
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); }
bad() { FAIL=$((FAIL+1)); echo "FAIL: $1"; }
mkdir -p "$T/bin/lib" "$T/logs" "$T/locks" "$T/flags" "$T/state" "$T/fakebin"

# =============================================================================
# R1, R3, R4: cost_row_source, extracted, against a stub transcript reader.
# =============================================================================
# scratch-closure-allow: cost-row.sh is sourced into the test shell beside the extracted cost_row_source (the tests/transcript-cost-test.sh shape); no script is run from $T
cp "$DIR/bin/lib/cost-row.sh" "$T/bin/lib/"
awk '/^# >>> cost_row_source/{f=1;next} /^# <<< cost_row_source/{exit} f' "$SRC" > "$T/bin/fn.sh"
[ -s "$T/bin/fn.sh" ] || { echo "FAIL: cannot extract cost_row_source"; exit 1; }
# stub_tc <line> <rc> — the session total transcript-cost.sh would print.
stub_tc() {
  { printf '#!/bin/bash\n'
    [ -n "$1" ] && printf 'printf "%%s\\n" %q\n' "$1"
    printf 'exit %s\n' "$2"
  } > "$T/bin/transcript-cost.sh"
  chmod +x "$T/bin/transcript-cost.sh"
}
# src_run <session-id> ; RESUME_BASE_LINE from the env. Prints the row fields
# and the note token the writer adds.
src_run() {
  HARNESS="$T" PROJECT=demo STAGE=execute LIBDIR="$DIR/bin/lib" \
  bash -c '
    . "$0"
    . "'"$T"'/bin/lib/cost-row.sh"
    [ -r "$LIBDIR/resume-baseline.sh" ] && . "$LIBDIR/resume-baseline.sh"
    STAMP() { echo 2026-11-30T20:00:00Z; }
    IN=""; OUTT=""; CR=""; CW=""; USD=""; ROW_SRC=none; rmodel=asked-for; SUB_USD_SEEN=""; RESUME_NOTE=""
    cost_row_source claude "$1" /work
    printf "%s|%s|%s|%s|%s|%s|%s|%s\n" "$IN" "$OUTT" "$CR" "$CW" "$USD" "$ROW_SRC" "$SUB_USD_SEEN" "$RESUME_NOTE"
  ' "$T/bin/fn.sh" "$1"
}
# The session after leg 2. Fields: in|out|cr|cw|usd|model|msgs|files|unpriced|price_v|sub_usd
stub_tc "1500|300|90000|2000|1.400000|claude-fable-5-1|12|1||v1|0.140000" 0
LEG1="1000|200|60000|1500|1.000000|claude-fable-5-1|8|1||v1|0.100000"
R=$(RESUME_BASE_LINE="$LEG1" src_run sess-r1)
[ "$R" = "500|100|30000|500|0.400000|transcript|0.040000|resumed:base_usd=1.000000" ] \
  && ok || bad "R1 a resumed leg must write only its own cost: got '$R', want '500|100|30000|500|0.400000|transcript|0.040000|resumed:base_usd=1.000000'"

# R1b: a field that went down (dedup dropped a block) floors at 0, never negative.
R=$(RESUME_BASE_LINE="1600|200|60000|1500|1.000000|claude-fable-5-1|8|1||v1|0.200000" src_run sess-r1b)
case "$R" in 0\|100\|30000\|500\|0.400000\|transcript\|0.000000\|*) ok ;; *) bad "R1b a field below its baseline must floor at 0: got '$R'" ;; esac

# R3: a resumed leg whose baseline could not be read keeps the session number and says so.
R=$(RESUME_BASE_LINE="unread" src_run sess-r3)
[ "$R" = "1500|300|90000|2000|1.400000|transcript|0.140000|resumed:base=unread" ] \
  && ok || bad "R3 an unread baseline must keep the whole-session row and say resumed:base=unread: got '$R'"

# R4: no resume — the row is byte-for-byte the old one, no note token.
R=$(src_run sess-r4)
[ "$R" = "1500|300|90000|2000|1.400000|transcript|0.140000|" ] \
  && ok || bad "R4 a leg that was not resumed must be unchanged: got '$R'"

# R4b: the envelope path (no transcript) ignores a baseline: the CLI's figure is per process.
stub_tc "" 3
R=$(RESUME_BASE_LINE="$LEG1" R_IN=7 R_OUT=8 R_CR=9 R_CW=10 R_USD=0.30 src_run sess-r4b)
[ "$R" = "7|8|9|10|0.30|result||" ] && ok || bad "R4b an envelope row must not take a baseline: got '$R'"

# =============================================================================
# R2: DRIVEN. bin/agent-call.sh, a stub claude that times out twice, then ends.
# =============================================================================
mkdir -p "$T/home/.claude/projects/-work-r2" "$T/r2"
# Each leg appends its own responses (unique message ids) to the session file,
# the way the CLI does on --session-id and on --resume.
cat > "$T/fakebin/claude" <<'EOF'
#!/bin/bash
case " $* " in *" --help "*) printf -- '  --resume <sessionId>\n'; exit 0 ;; esac
sid=""; prev=""; mode=new
for a in "$@"; do
  case "$prev" in --session-id) sid="$a" ;; --resume) sid="$a"; mode=resume ;; esac
  prev="$a"
done
n=$(cat "$T_DIR/legs" 2>/dev/null || echo 0); n=$((n + 1)); echo "$n" > "$T_DIR/legs"
echo "leg $n $mode $sid" >> "$T_DIR/claude-calls.log"
F="$HOME/.claude/projects/-work-r2/$sid.jsonl"
i=0
while [ "$i" -lt 3 ]; do
  i=$((i + 1))
  printf '{"type":"assistant","uuid":"u-%s-%s","timestamp":"2026-11-30T20:0%s:00Z","message":{"id":"msg_%s_%s","model":"claude-fable-5-1","usage":{"input_tokens":%s,"output_tokens":100,"cache_read_input_tokens":%s,"cache_creation_input_tokens":0}}}\n' \
    "$n" "$i" "$n" "$n" "$i" "$((1000 * n))" "$((20000 * n))" >> "$F"
done
if [ "$n" -lt 3 ]; then echo "timed out" >&2; exit 124; fi
printf '{"result":"DONE","usage":{"input_tokens":5,"output_tokens":5,"cache_read_input_tokens":0,"cache_creation_input_tokens":0},"session_id":"%s","total_cost_usd":0.01}\n' "$sid"
EOF
cat > "$T/fakebin/timeout" <<'EOF'
#!/bin/bash
[ "${1:-}" = "--kill-after" ] && shift 2
case "${1:-}" in --kill-after=*) shift ;; esac
shift
exec "$@"
EOF
for v in curl wget grok codex; do
  printf '#!/bin/bash\necho "%s $*" >> "%s/net.log"\nexit 7\n' "$v" "$T" > "$T/fakebin/$v"
done
chmod +x "$T/fakebin/"*
printf '#!/bin/bash\necho subscription\n' > "$T/bin/billing-mode.sh"
printf '#!/bin/bash\nexit 0\n' > "$T/bin/beat.sh"
chmod +x "$T/bin/billing-mode.sh" "$T/bin/beat.sh"
: > "$T/net.log"; : > "$T/claude-calls.log"; : > "$T/logs/cost.csv"
( cd "$T/r2" && mkdir -p /tmp 2>/dev/null
  export PATH="$T/fakebin:$PATH" HARNESS="$T" HOME="$T/home" T_DIR="$T" \
         COST_TRANSCRIPT_ROWS=1 CALL_GUARD=0 LADDER_TIER2_GROK=0 LADDER_BACKOFF_SECS=0 \
         LADDER_SAME_RETRIES=2 AGENT_CALL_RUNNERS=claude JOBS_URL=https://jobs.test
  unset AGENT_CALL_TICKET AGENT_CALL_FP COST_KEY HARNESS_TICKET LADDER_RESUME_SID ACCOUNT_ROUTING JOB_ID
  bash "$SRC" triage r2proj claude-fable-5-1 60 "$T/r2/out.txt" "hello" >/dev/null 2>&1 )
# The claude cwd of the stub is $T/r2, which the CLI maps to -<path>. The stub
# wrote to -work-r2 regardless, so read that directory for the session total.
LEGS=$(cat "$T/claude-calls.log")
[ "$(grep -c '^leg' <<<"$LEGS")" = 3 ] && ok || bad "R2 want 3 legs (2 timeouts, 1 success), got: $(tr '\n' ';' <<<"$LEGS")"
[ "$(grep -c ' resume ' <<<"$LEGS")" = 2 ] && ok || bad "R2 legs 2 and 3 must be --resume of leg 1's session: $(tr '\n' ';' <<<"$LEGS")"
SID=$(awk 'NR==1{print $4}' <<<"$LEGS")
ROWS=$(awk -F, -v s="$SID" '$5=="claude" && $17==s' "$T/logs/cost.csv")
[ "$(grep -c . <<<"$ROWS")" = 3 ] && ok || bad "R2 want 3 claude cost rows for session $SID, got $(grep -c . <<<"$ROWS"): $(cat "$T/logs/cost.csv")"
# The session total, read the way the rows are read (cwd -work-r2 in the stub's HOME).
TOT=$(HOME="$T/home" HARNESS="$T" "$DIR/bin/transcript-cost.sh" "$SID" --cwd /work/r2 --price-version --subagent-usd 2>/dev/null | cut -d'|' -f5)
SUM=$(awk -F, '{s+=$13} END{printf "%.6f", s}' <<<"$ROWS")
[ -n "$TOT" ] && awk -v a="$SUM" -v b="$TOT" 'BEGIN{d=a-b; if (d<0) d=-d; exit !(d < 0.000005 && b > 0)}' \
  && ok || bad "R2 the 3 rows must add up to the session total: sum $SUM, session $TOT (rows: $(awk -F, '{print $13}' <<<"$ROWS" | tr '\n' ' '))"
# Leg 1 is not resumed (no token); legs 2 and 3 carry resumed:base_usd=.
[ "$(awk -F, '{print $24}' <<<"$ROWS" | grep -c 'resumed:base_usd=')" = 2 ] \
  && ok || bad "R2 legs 2 and 3 must carry resumed:base_usd= on the note: $(awk -F, '{print $24}' <<<"$ROWS" | tr '\n' ' ')"
[ ! -s "$T/net.log" ] && ok || bad "R2 a network call was made: $(cat "$T/net.log")"

# =============================================================================
# R5, R6: context_meter's no-progress rule on a resumed session.
# =============================================================================
FNS=$(sed -n '/^context_meter()/,/^}/p; /^ctx_over_alert()/,/^}/p' "$SRC")
[ -n "$FNS" ] || { echo "FAIL: cannot extract context_meter"; exit 1; }
cat > "$T/bin/fake-tc" <<'EOF'
#!/bin/bash
n=$(cat "$POLLF" 2>/dev/null || echo 0); echo $((n + 1)) > "$POLLF"
printf '%s\n' "$FAKE_LINE"
EOF
chmod +x "$T/bin/fake-tc"
# meter <total-in> <base> <elapsed_s> <min> <pct> <out> — one poll.
meter() {
  local tin="$1" base="$2" el="$3" min="$4" pct="$5" out="$6"
  rm -f "$T/polls" "$out".* 2>/dev/null
  (
    eval "$FNS"
    . "$DIR/bin/lib/execute-no-progress.sh"
    np_snapshot() { echo "same-fp"; }
    HARNESS="$T"; PROJECT=someproj; STAGE=execute; runner=claude; OUT="$out"
    CONTEXT_KILL_DECLARED=0; CONTEXT_KILL_MODE="${METER_KILL_MODE:-alert}"
    _CTX_TCB="$T/bin/fake-tc"; POLLF="$T/polls"; export POLLF
    FAKE_LINE="$tin|10|0|0|0.100000|claude-fixture|3|1||$tin"; export FAKE_LINE
    STAMP() { printf '2026-11-30T00:00:00Z'; }
    ctx_over_alert() { :; }
    sleep() { :; }
    kill() {
      case "$1" in
        -0) [ "$(cat "$POLLF" 2>/dev/null || echo 0)" -lt 1 ] ;;
        -TERM) echo TERM >> "$out.terms" ;;
      esac
    }
    NP_NOW=$(( 1800000000 + el )); export NP_NOW
    context_meter 4242 sid-np 1000000 "$T/work" same-fp 1800000000 "$min" "$pct" claude-fixture "$base"
  )
}
meter 960000 950000 15 20 90 "$T/r5"
[ ! -f "$T/r5.noprogress" ] && ok || bad "R5 a resumed session 15 s in, 10,000 tokens since the resume, was stopped: $(cat "$T/r5.noprogress")"
[ ! -f "$T/r5.terms" ] && ok || bad "R5 the resumed session got a TERM"
meter 960000 0 15 20 90 "$T/r6"
grep -q 'rule=ceiling' "$T/r6.noprogress" 2>/dev/null && ok || bad "R6 a session that was not resumed at 96% of the ceiling must stop rule=ceiling: '$(cat "$T/r6.noprogress" 2>/dev/null)'"
meter 1000 0 10 20 0 "$T/r6b"
[ ! -f "$T/r6b.noprogress" ] && ok || bad "R6 10 s with min 20 must never stop rule=time: $(cat "$T/r6b.noprogress")"
# R6c: the context kill keeps the whole-session total (out of scope, BH-9536):
# a resumed session over the cap is still killed in kill mode, base or not.
METER_KILL_MODE=kill meter 1200000 1190000 15 20 90 "$T/r6c"
grep -q 'total=1200000' "$T/r6c.ctxkill" 2>/dev/null && ok || bad "R6c the context kill must still read the whole-session total: '$(cat "$T/r6c.ctxkill" 2>/dev/null)'"

# =============================================================================
# R7: DRIVEN. bin/agent-call.sh execute, resumed (LADDER_RESUME_SID, the way
# bin/lib/rb/execute.sh hands it in), on a session that already holds 60,000
# context tokens: over half the 100,000 ceiling before the leg starts. The leg
# adds 10 x 1,000 tokens and writes no file. The ceiling rule counts from the
# resume (10,000), so the leg is not stopped. $OUT is outside the worktree:
# the meter's own files must not read as a file change.
# =============================================================================
mkdir -p "$T/r7home/.claude/projects/-work" "$T/r7" "$T/r7out"
git -C "$T/r7" init -q 2>/dev/null
printf 'base\n' > "$T/r7/README.md"
git -C "$T/r7" add README.md && git -C "$T/r7" -c user.email=t@t -c user.name=t commit -qm base
cat > "$T/r7budgets.json" <<'EOF'
{"_units":"input_toks + cache_read","lanes":[
 {"lane":"r7-exec","stage":"execute","project":"r7proj","ceiling_tokens":200000,"target_tokens":1000,
  "context_kill_tokens":100000,"composition":[],"bounds":["[lane:context_kill] test fixture PENDING"]}]}
EOF
SID7="0b0b0b0b-1111-4222-8333-$(printf '%012d' "$$")"
for i in 1 2 3; do
  printf '{"type":"assistant","uuid":"u0-%s","timestamp":"2026-11-30T19:00:00Z","message":{"id":"msg_r7_0_%s","model":"claude-fable-5-1","usage":{"input_tokens":20000,"output_tokens":10,"cache_read_input_tokens":0,"cache_creation_input_tokens":0}}}\n' "$i" "$i"
done > "$T/r7home/.claude/projects/-work/$SID7.jsonl"
cat > "$T/fakebin/claude" <<'EOF'
#!/bin/bash
case " $* " in *" --help "*) printf -- '  --resume <sessionId>\n'; exit 0 ;; esac
sid=""; prev=""
for a in "$@"; do case "$prev" in --session-id|--resume) sid="$a" ;; esac; prev="$a"; done
echo "claude $*" >> "$T_DIR/r7-calls.log"
n=0
while [ "$n" -lt 10 ]; do
  n=$((n+1))
  printf '{"type":"assistant","uuid":"u1-%s","timestamp":"2026-11-30T20:00:00Z","message":{"id":"msg_r7_1_%s","model":"claude-fable-5-1","usage":{"input_tokens":1000,"output_tokens":10,"cache_read_input_tokens":0,"cache_creation_input_tokens":0}}}\n' "$n" "$n" >> "$HOME/.claude/projects/-work/$sid.jsonl"
  sleep 0.3
done
printf '{"result":"DONE","usage":{"input_tokens":5,"output_tokens":5},"session_id":"%s","total_cost_usd":0.01}\n' "$sid"
EOF
chmod +x "$T/fakebin/claude"; : > "$T/r7-calls.log"
( cd "$T/r7" || exit 99
  export PATH="$T/fakebin:$PATH" HARNESS="$T" HOME="$T/r7home" T_DIR="$T" CONTEXT_BUDGETS="$T/r7budgets.json" \
         CONTEXT_KILL_POLL_S=1 COST_TRANSCRIPT_ROWS=1 CALL_GUARD=0 LADDER_TIER2_GROK=0 AGENT_CALL_RUNNERS=claude \
         EXECUTE_NO_WRITE_STOP_MIN=20 EXECUTE_NO_WRITE_STOP_CEILING_PCT=50 LADDER_RESUME_SID="$SID7" JOBS_URL=https://jobs.test
  unset AGENT_CALL_TICKET AGENT_CALL_FP COST_KEY HARNESS_TICKET NP_NOW JOB_ID ACCOUNT_ROUTING
  bash "$SRC" execute r7proj claude-fable-5-1 60 "$T/r7out/out.txt" "execute" >/dev/null 2>&1 )
RC7=$?
grep -q -- "--resume $SID7" "$T/r7-calls.log" && ok || bad "R7 fixture: the leg was not a --resume of $SID7: $(cat "$T/r7-calls.log")"
[ ! -f "$T/r7out/out.txt.noprogress" ] && ok || bad "R7 a resumed leg with 10,000 tokens since the resume was stopped: $(cat "$T/r7out/out.txt.noprogress")"
[ "$RC7" = 0 ] && ok || bad "R7 want rc 0, got $RC7"
R7N=$(awk -F, '$5=="claude"{n=$24} END{print n}' "$T/logs/cost.csv")
case "$R7N" in *resumed:base_usd=*) ok ;; *) bad "R7 the resumed row note lacks resumed:base_usd=: '$R7N'" ;; esac

echo "resume-leg-cost: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
