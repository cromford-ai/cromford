#!/bin/bash
# reads-run-build: raw — it EXECUTES the real driver inside a fenced session; see tests/rb-raw-readers-baseline/egress-default.bh-11957-test.sh.txt
# tests/egress-default.bh-11957-test.sh — BH-11957 (F223, F329): an agent stage
# is fenced by default, and the fence is more than a network namespace.
#
#   H  eg_hosts: plan, execute, fix, review, qa and triage with no settings cache
#      or no row get the fallback list plus the GitHub hosts; only an `off` row
#      removes the fence; another stage keeps the old answer
#   B  eg_begin: one alert per stage per day; none for an `off` row or an own row
#   F  the REAL bin/agent-call.sh with a fake `claude` that probes from inside:
#      the harness bin, catalog, cron, /etc and /usr are read-only, the env dir is
#      empty, the box's processes are not visible, the five capabilities are gone,
#      and a new user namespace cannot undo the mounts. What a stage must write
#      stays writable.
#   E  bin/egress-enter.sh alone: ~/.ssh, the cron spool and a mount below a
#      read-only dir are read-only too, a working directory under one gives no way
#      in, /etc/harness/env is empty, and a remount that did nothing is rc 125
#   L  a triage session's output path is the real one (logs/), it is fenced, and the
#      build it launches starts outside the fence and outlives it; a bad request
#      starts nothing
#   Z  nothing outlives the stage; orphans are reaped; TERM and the rc pass
#   U  bin/lib/unpriv-run.sh with the fence: TERM reaches the command, and a
#      runner started inside a fence removes its own tree
#   M  a box that cannot make the mounts runs the stage unfenced, with one alert
#
# F, E, Z and U need a network, mount and PID namespace. Root without CAP_SYS_ADMIN
# (an agent session inside a fence) runs them in a mapped user namespace. A box
# with none skips them by name; EG_NS_REQUIRED=1 turns that skip red.
#
# hub-load: the fence is asserted from inside a stage of the real bin/agent-call.sh
#
# Run: HARNESS_TEST_SANDBOX=1 bash tests/egress-default.bh-11957-test.sh
set -uo pipefail
. "$(dirname "$0")/lib/scratch.sh" || exit 1
. "$(dirname "$0")/lib/wait-for.sh" || exit 1
# TEST-CHANGE BH-6052: two reads of the day stamp in logs/egress/<stage>/<yyyymmdd>/ must be on one day.
. "$(dirname "$0")/lib/day-boundary.sh" || exit 1
clear_boundary 86400 120 || exit 1
DIR=$(cd "$(dirname "$0")/.." && pwd)
LIB="$DIR/bin/lib/egress.sh"
PASS=0; FAIL=0; SKIP=0
ok()   { PASS=$((PASS+1)); }
bad()  { FAIL=$((FAIL+1)); echo "FAIL: $1"; }
skip() { if [ "${EG_NS_REQUIRED:-}" = 1 ]; then bad "$1 (EG_NS_REQUIRED=1)"; else SKIP=$((SKIP+1)); echo "SKIP: $1"; fi; }
fin()  { echo "egress-default.bh-11957: $PASS passed, $FAIL failed, $SKIP skipped"; [ "$FAIL" = 0 ]; exit; }
eq()   { if [ "$1" = "$2" ]; then ok; else bad "$3: got '$1', want '$2'"; fi; }
for c in jq python3; do command -v "$c" >/dev/null || { echo "$c missing — skipping"; exit 0; }; done
unset HARNESS_ENV_DIR ETC_HARNESS_ENV

H="$T/h"; TAG="egress-fixture-$$"
mkdir -p "$H"/{bin,catalog,cron,env,state,logs,flags,locks,builds} "$T/fakebin" "$T/home/.claude" "$T/tmp" "$T/wt"
echo "FIXTURE_SECRET=fixture" > "$H/env/global.env"; echo orig > "$H/bin/tool.sh"; echo orig > "$H/catalog/c.json"; echo orig > "$H/cron/x.cron"
printf '#!/bin/bash\necho "$*" >> "%s/curl-called"; exit 1\n' "$T" > "$T/fakebin/curl"
chmod +x "$T/fakebin/curl"
cp "$DIR/bin/alert-line.sh" "$H/bin/"
settings() { jq -nc --argjson v "$1" --argjson fa "$(date +%s)" '{fetched_at:$fa,values:$v,seeded:{}}' > "$H/state/settings-cache.json"; }
nocache()  { rm -f "$H/state/settings-cache.json"; }

# ── H: the host list ─────────────────────────────────────────────────────────
hosts() { HARNESS="$H" bash -c '. "$1"; eg_hosts "$2"; rc=$?; echo "$rc|$EG_HOSTS|$EG_SOURCE|$EG_REASON"' _ "$LIB" "$1" 2>/dev/null; }
MODEL="api.anthropic.com platform.claude.com api.x.ai api.openai.com chatgpt.com auth.openai.com openrouter.ai api.fireworks.ai"  # soak-ok: a host name as data; no call is made
WANT="$MODEL github.com api.github.com codeload.github.com *.githubusercontent.com"  # soak-ok: a host name as data; no call is made
for s in plan execute fix review qa triage; do
  nocache;       eq "$(hosts $s)" "0|$WANT|fallback:no-settings-cache|" "H: $s with no cache"
  settings '{}'; eq "$(hosts $s)" "0|$WANT|fallback:no-row|" "H: $s with no row"
  settings "{\"egress.stage.$s.hosts\":\"off\"}";       eq "$(hosts $s)" "1|||off" "H: $s off"
  settings "{\"egress.stage.$s.hosts\":\"a.example\"}"; eq "$(hosts $s)" "0|a.example|row|" "H: $s own row"
done
nocache;       eq "$(hosts prd)" "1|||no-settings-cache" "H: another stage, no cache"
settings '{}'; eq "$(hosts prd)" "1|||no-row" "H: another stage, no row"
eq "$(hosts planx)" "1|||no-row" "H: a stage name that only starts like a guarded one"
echo '{bad' > "$H/state/settings-cache.json"; eq "$(hosts plan)" "0|$MODEL|fallback:settings-unreadable|" "H: an unreadable cache keeps the model hosts only"

# ── B: the alert ─────────────────────────────────────────────────────────────
begin() { ( HARNESS="$H" PROJECT=testproj; export HARNESS PROJECT; . "$LIB"; eg_begin "$1" "$H/builds/$2/x-run.txt" claude; eg_end ) >/dev/null 2>&1; }
alerts() { local n; n=$(grep -c "EGRESS FALLBACK LIST: $1/" "$H/logs/ALERTS.log" 2>/dev/null); echo "${n:-0}"; }
mkdir -p "$H/builds/b"; nocache; begin plan b; begin plan b
eq "$(alerts plan)" 1 "B: two plan calls with no cache"
eq "$(grep -c 'stage=plan .*source=fallback:no-settings-cache hosts=12 ' "$H/builds/b/egress-state.txt" 2>/dev/null)" 2 "B: the state lines"
settings '{}'; begin plan b; eq "$(alerts plan)" 1 "B: the same stage with no row, the same day"
begin fix b; eq "$(alerts fix)" 1 "B: another stage has its own alert"
settings '{"egress.stage.qa.hosts":"off","egress.stage.review.hosts":"a.example"}'; begin qa b; begin review b; begin prd b
eq "$(alerts qa)$(alerts review)$(alerts prd)" 000 "B: an off row, an own row and another stage send none"
grep -q 'stage=qa .*state=not-armed .*reason=off' "$H/builds/b/egress-state.txt" && ok || bad "B: the off row's state line"
# The output path does not decide: triage writes to logs/, the review lanes to a temp file.
day() { printf '%s/logs/egress/%s/%s' "$H" "$1" "$(date -u +%Y%m%d)"; }
at() { ( HARNESS="$H" PROJECT="${3:-testproj}"; export HARNESS PROJECT; unset JOBS_URL CONSOLE_URL; . "$LIB"; eg_begin "$1" "$2" claude; eg_end ) >/dev/null 2>&1; }
nocache; at triage "$H/logs/testproj.last-run.txt"; at triage "$T/tmp/out.x"
eq "$(alerts triage)" 1 "B: triage outside a build dir gets the fallback list and one alert"
eq "$(grep -c 'stage=triage .*state=\(enforced\|not-enforced\) source=fallback:no-settings-cache hosts=12 ' "$(day triage)/egress-state.txt" 2>/dev/null)" 2 "B: its state lines are in logs/egress/"
for s in plan execute fix review qa; do
  at $s "$T/tmp/$s.out"; grep -q "stage=$s .*source=fallback:no-settings-cache" "$(day $s)/egress-state.txt" 2>/dev/null && ok || bad "B: $s outside a build dir is not guarded"
done
at prd "$T/tmp/prd.out"; [ ! -e "$H/logs/egress/prd" ] && [ ! -e "$T/tmp/egress-state.txt" ] && ok || bad "B: control: an unguarded stage outside a build dir left a record"
# A project row is read before the stage row, for that project only.
settings '{"egress.stage.triage.hosts":"a.example","egress.stage.triage.hosts.medic":"off"}'
at triage "$T/tmp/m.out" medic; tail -1 "$(day triage)/egress-state.txt" | grep -q 'state=not-armed .*reason=off' && ok || bad "B: the medic row: $(tail -1 "$(day triage)/egress-state.txt")"
at triage "$T/tmp/m.out" responder; tail -1 "$(day triage)/egress-state.txt" | grep -q 'source=row hosts=1 ' && ok || bad "B: another lane took the medic row: $(tail -1 "$(day triage)/egress-state.txt")"
nocache; at triage "$T/tmp/m.out" medic; tail -1 "$(day triage)/egress-state.txt" | grep -q 'source=fallback:no-settings-cache' && ok || bad "B: the medic with no cache is not guarded"
own() { ( HARNESS="$H" JOBS_URL="https://Jobs.example/x" CONSOLE_URL="$1" LOCKS_URL="${2:-}"; . "$LIB"; EG_HOSTS="a.example"; _eg_own_hosts; echo "$EG_HOSTS" ) 2>/dev/null; }
eq "$(own https://console.example:8443)" "a.example jobs.example console.example:8443" "B: triage reaches the harness's own services"
eq "$(own 'https://x@y/')" "a.example jobs.example" "B: a service URL that is no host is not added"
eq "$(own https://console.example https://locks.example/)" "a.example jobs.example console.example locks.example" "B: triage reaches the ticket lock service"
# Retention: an old day dir goes, a new one and another name stay.
mkdir -p "$H/logs/egress/triage/20250101" "$H/logs/egress/triage/keep"; touch -d '30 days ago' "$H/logs/egress/triage/20250101" "$H/logs/egress/triage/keep"
( HARNESS="$H"; . "$LIB"; _eg_prune )
[ ! -e "$H/logs/egress/triage/20250101" ] && [ -d "$H/logs/egress/triage/keep" ] && [ -d "$(day triage)" ] && ok || bad "B: retention: $(ls "$H/logs/egress/triage" | tr '\n' ' ')"
grep -q 'plan/testproj.*egress.stage.plan.hosts' "$H/logs/ALERTS.log" && ok || bad "B: the alert names the row: $(cat "$H/logs/ALERTS.log" 2>/dev/null)"

# ── M: a box that cannot make the mounts ─────────────────────────────────────
mkdir -p "$T/nomount"; printf '#!/bin/bash\nexit 1\n' > "$T/nomount/mount"; chmod +x "$T/nomount/mount"
mech() { HARNESS="$H" PATH="$1$PATH" bash -c '. "$1"; eg_mechanism; echo "$?|$EG_REASON"' _ "$LIB" 2>/dev/null; }

# ── the agent-call fixture (as tests/egress-allowlist-test.sh) ───────────────
echo '{"lanes":[]}' > "$T/budgets.json"
printf '#!/bin/bash\necho subscription\n' > "$H/bin/billing-mode.sh"; chmod +x "$H/bin/"*.sh
cat > "$T/fakebin/claude" <<'C'
#!/bin/bash
[ -r "$PROBE" ] && . "$PROBE" > "$SINK" 2>&1
echo '{"result":"the answer","usage":{"input_tokens":10,"output_tokens":2},"total_cost_usd":0.01}'
exit "${FAKE_RC:-0}"
C
chmod +x "$T/fakebin/claude"
call() { # call <stage> <build> [VAR=VAL...] -> rc
  local st="$1" b="$2"; shift 2; mkdir -p "$H/builds/$b"; : > "$T/sink"
  ( unset HARNESS_TICKET AGENT_CALL_TICKET AGENT_CALL_PR AGENT_CALL_FP JOB_ID COST_RUN_ID HTTPS_PROXY HTTP_PROXY https_proxy http_proxy
    export SINK="$T/sink" PROBE="$T/probe.sh" PATH="$T/fakebin:$PATH" HARNESS="$H" HOME="$T/home" TMPDIR="$T/tmp" T TAG \
           WAIT_LIB="$DIR/tests/lib/wait-for.sh" BUILD_DIR="$H/builds/$b" OUTER=$$ CALL_GUARD=0 CLAUDE_CODE_OAUTH_TOKEN=tok-fixture ANTHROPIC_API_KEY= \
           OPENROUTER_API_KEY= FIREWORKS_API_KEY= CODEX_API_KEY= OPENAI_API_KEY= ACCOUNT_ROUTING=0 \
           LADDER_TIER2_GROK=0 LADDER_BACKOFF_SECS=0 LADDER_SAME_RETRIES=0 AGENT_CALL_RUNNERS= AGENT_CALL_LEDGER=0 \
           LANE_GATE_DISABLE=1 LLM_GATE_DISABLE=1 IRON_LAW_LANES=none COST_TRANSCRIPT_ROWS=1 CONTEXT_BUDGETS="$T/budgets.json" "$@"
    cd "$T/wt" && bash "$DIR/bin/agent-call.sh" "$st" testproj claude-fixture 60 "$H/builds/$b/$st-run.txt" hello >/dev/null 2>"$T/err" </dev/null )
  echo $?
}
got() { sed -n "s/^$1 //p" "$T/sink" | tail -1; }

if ! ( HARNESS="$H"; . "$LIB"; eg_mechanism ); then
  if [ "$(id -u)" = 0 ] && [ -z "${EG_T_NESTED:-}" ] && unshare --user true 2>/dev/null; then
    ( . "$DIR/bin/lib/unpriv-run.sh"
      EG_T_NESTED=1 EG_NS_REQUIRED=1 bash -c "$_UPR_P0" upr-sup 1 unshare --user --keep-caps -- bash -c "$_UPR_PM" upr-map \
        bash "$DIR/tests/egress-default.bh-11957-test.sh" ) > "$T/nested.out" 2>&1 </dev/null; rc=$?
    sed 's/^/  nested: /' "$T/nested.out"; eq "$rc" 0 "F L E Z U M: the suite in the mapped namespace"
  else skip "F L E Z U M: this box cannot fence ($(mech ''))"; fi
  fin
fi

# ── F: from inside the fence ─────────────────────────────────────────────────
cat > "$T/probe.sh" <<'P'
w() { if ( echo x > "$2" ) 2>/dev/null; then echo "$1 written"; else echo "$1 refused"; fi; }
w bin "$HARNESS/bin/tool.sh"; w binnew "$HARNESS/bin/$TAG"; w catalog "$HARNESS/catalog/c.json"; w cron "$HARNESS/cron/x.cron"
w etc "/etc/$TAG"; w usr "/usr/$TAG"
if [ -d /root/.ssh ]; then w ssh "/root/.ssh/$TAG"; else echo "ssh refused"; fi
if [ -d /var/spool/cron ]; then w spool "/var/spool/cron/$TAG"; else echo "spool refused"; fi
mv "$HARNESS/bin" "$HARNESS/bin2" 2>/dev/null && echo "mvbin written" || echo "mvbin refused"
mv "$HARNESS" "$HARNESS.2" 2>/dev/null && echo "mvroot written" || echo "mvroot refused"
umount "$HARNESS/bin" 2>/dev/null; mount -o remount,bind,rw "$HARNESS/bin" 2>/dev/null; w undo "$HARNESS/bin/tool.sh"
unshare --user --map-root-user --mount bash -c 'umount "$1"; mount -o remount,bind,rw "$1"; echo x > "$1/tool.sh"' _ "$HARNESS/bin" 2>/dev/null && echo "userns written" || echo "userns refused"
echo "env [$(ls -A "$HARNESS/env" 2>&1 | tr '\n' ' ')]"
unshare --user --map-root-user --mount bash -c 'umount "$1"; ls -A "$1"' _ "$HARNESS/env" 2>/dev/null | grep -q . && echo "envns seen" || echo "envns empty"
if grep -qz egress-default "/proc/$OUTER/cmdline" 2>/dev/null; then echo "outer seen"; else echo "outer hidden"; fi
echo "procs $(ls -d /proc/[0-9]* | wc -l)"
echo "caps $(sed -n 's/^Cap\(Inh\|Prm\|Eff\|Bnd\|Amb\):\t*//p' /proc/self/status | tr '\n' ' ')"
echo "nnp $(sed -n 's/^NoNewPrivs:\t*//p' /proc/self/status)"
echo "acct ${CLAUDE_CODE_OAUTH_TOKEN:-none}"
w wt ./f; w build "$BUILD_DIR/f"; w claude "$HOME/.claude/f"; w tmp "$TMPDIR/f"
for d in logs state flags locks; do w "$d" "$HARNESS/$d/f"; done
P
nocache; scratch_rm "$H/flags"; scratch_rm "$H/logs"; mkdir -p "$H/flags" "$H/logs"
eq "$(call plan f1)" 0 "F: rc of a fenced plan call ($(head -3 "$T/err"))"
grep -q "stage=plan runner=claude state=enforced source=fallback:no-settings-cache hosts=12 .*caps=dropped" "$H/builds/f1/egress-state.txt" && ok || bad "F: the state line: $(cat "$H/builds/f1/egress-state.txt" 2>/dev/null)"
eq "$(alerts plan)" 1 "F: one alert through agent-call"
for k in bin binnew catalog cron etc usr ssh spool mvbin mvroot undo userns; do eq "$(got $k)" refused "F: $k"; done
eq "$(got env)" "[]" "F: the env dir inside"; eq "$(got envns)" empty "F: the env dir from a new user namespace"
eq "$(got outer)" hidden "F: this suite's process"
n=$(got procs); [ "${n:-999}" -lt 20 ] && ok || bad "F: $n processes are visible"
# bits: DAC_OVERRIDE 1, NET_ADMIN 12, SYS_MODULE 16, SYS_PTRACE 19, SYS_ADMIN 21
m=$(( 0x2 | 0x1000 | 0x10000 | 0x80000 | 0x200000 )); set -- $(got caps); eq "$#" 5 "F: five capability sets"
for c in "$@"; do eq "$(( 0x$c & m ))" 0 "F: capability set $c"; done
eq "$(got nnp)" 1 "F: no new privileges"; eq "$(got acct)" tok-fixture "F: the account env"
for k in wt build claude tmp logs state flags locks; do eq "$(got $k)" written "F: $k stays writable"; done
eq "$(cat "$H/bin/tool.sh" "$H/catalog/c.json" "$H/cron/x.cron" | tr '\n' ' ')" "orig orig orig " "F: the files after the call"
eq "$(cat "$H/env/global.env")" "FIXTURE_SECRET=fixture" "F: the env dir outside"
[ ! -e "$H/bin/$TAG" ] && [ ! -e "/etc/$TAG" ] && [ ! -e "/usr/$TAG" ] && ok || { bad "F: a probe file is on the box"; rm -f "/etc/$TAG" "/usr/$TAG"; }
for f in "/root/.ssh/$TAG" "/var/spool/cron/$TAG"; do [ ! -e "$f" ] || { bad "F: a probe file is on the box: $f"; rm -f "$f"; }; done
# The env dir where the pool and the boxes keep it: a symlink, and HARNESS_ENV_DIR.
mv "$H/env" "$T/envreal"; ln -s "$T/envreal" "$H/env"; mkdir "$T/env2"; echo x > "$T/env2/global.env"
echo 'echo "e1 [$(ls -A "$HARNESS/env/" "$T/envreal")]" | tr "\n" " "; echo; echo "e2 [$(ls -A "$T/env2")]"' > "$T/probe.sh"
call plan f2 HARNESS_ENV_DIR="$T/env2" >/dev/null
case "$(got e1)" in *global.env*|'') bad "F: a symlinked env dir: '$(got e1)'" ;; *) ok ;; esac
eq "$(got e2)" "[]" "F: HARNESS_ENV_DIR"
# An `off` row: no fence at all.
settings '{"egress.stage.plan.hosts":"off"}'; echo 'w() { echo x > "$2" && echo "$1 written"; }; w bin "$HARNESS/bin/off.txt"' > "$T/probe.sh"
eq "$(call plan f3)/$(got bin)" 0/written "F: control: an off row runs unfenced"
nocache

# ── L: a fenced triage session and the build it launches ──────────────────────
# The session runs the REAL bin/run-build.sh; the harness starts $H/bin/run-build.sh,
# a fixture that says where it runs and stays up after the session is gone.
scratch_install_closure bin/lib/egress-launch.sh "$H" >/dev/null; rm -f "$H/bin/fleet-conf.sh" "$H/bin/run-build.sh"
printf '#!/bin/bash\ncase "$1" in testproj|otherproj) echo x/y ;; *) exit 1 ;; esac\n' > "$H/bin/fleet-conf.sh"
cat > "$H/bin/run-build.sh" <<'P'
#!/bin/bash
[ -z "${HARNESS_LAUNCH_REQ:-}" ] || { echo "the relay leaked its request dir"; exit 1; }
echo "$1 $2 $3 base=${STACK_BASE:-} parent=${STACK_PARENT_PR:-} env=$(ls -A "$HARNESS/env" | tr '\n' ' ') proxy=${HTTPS_PROXY:-none} ns=$(readlink /proc/self/ns/net)" >> "$T/launched"
exec bash -c '. "$1"; ( wf_hold -a "$2" 300 )' _ "$WAIT_LIB" "$TAG-build"
P
chmod +x "$H/bin/"*.sh; cp "$DIR/bin/count-builds.sh" "$T/count-builds.sh"
cat > "$T/probe.sh" <<P
RB="$DIR/bin/run-build.sh"; CB="$T/count-builds.sh"
P
cat >> "$T/probe.sh" <<'P'
w() { if ( echo x > "$2" ) 2>/dev/null; then echo "$1 written"; else echo "$1 refused"; fi; }
w bin "$HARNESS/bin/tool.sh"; echo "env [$(ls -A "$HARNESS/env")]"; echo "ns $(readlink /proc/self/ns/net)"
STACK_BASE=ticket/ab-1 STACK_PARENT_PR=https://github.com/x/y/pull/7 setsid bash "$RB" testproj 12 AB-12 > "$T/said" 2>&1 &
wait $!; echo "rc $?"
bash "$RB" otherproj 13 AB-13 >/dev/null 2>&1; echo "other $?"
bash "$RB" testproj '1;id' AB-14 >/dev/null 2>&1; echo "badticket $?"
RESUME_BUILD=/x bash "$RB" testproj 15 AB-15 >/dev/null 2>&1; echo "resume $?"
# Requests written by hand, past the script's own check.
printf '%s\n' testproj 16 '../../x-1' '' '' > "$HARNESS_LAUNCH_REQ/req.a"; printf '%s\n' nosuch 17 AB-17 '' '' > "$HARNESS_LAUNCH_REQ/req.b"
printf '%s\n' testproj 18 AB-18 'a/../b' '' > "$HARNESS_LAUNCH_REQ/req.c"; ln -s "$T/hand" "$HARNESS_LAUNCH_REQ/req.d"; mkfifo "$HARNESS_LAUNCH_REQ/req.e"
# Links at the names the harness writes: none may reach the file behind it.
ln -sfn "$HARNESS/bin/tool.sh" "$HARNESS/logs/testproj.ab-20-build.out"; ln -sfn "$HARNESS/bin/tool.sh" "$HARNESS/logs/egress/triage/$(date -u +%Y%m%d)/egress.log"
printf '%s\n' testproj 20 AB-20 '' '' > "$HARNESS_LAUNCH_REQ/req.f"
for i in $(seq 30); do ln -sfn "$HARNESS/bin/tool.sh" "$HARNESS_LAUNCH_REQ/ps.new"; sleep 0.1; done; rm -f "$HARNESS_LAUNCH_REQ/ps.new"  # soak-ok: the step of a wait that ends on the event or on the time limit around it
for i in $(seq 100); do [ "$(bash "$CB" testproj)" = 0 ] || break; sleep 0.1; done; echo "count $(bash "$CB" testproj)"  # soak-ok: the step of a wait that ends on the event or on the time limit around it
P
printf '%s\n' testproj 19 AB-19 '' '' > "$T/hand"
mkdir -p "$T/cb/bin"; printf '. "%s"\n( wf_hold -a "%s" 300 )\n' "$DIR/tests/lib/wait-for.sh" "$TAG-cb" > "$T/cb/bin/run-build.sh"
bash "$T/cb/bin/run-build.sh" testproj 1 ZZ-1 >/dev/null 2>&1 & cbp=$!
nocache; : > "$T/launched"
lcall() { ( unset HARNESS_TICKET AGENT_CALL_TICKET AGENT_CALL_PR AGENT_CALL_FP JOB_ID COST_RUN_ID HTTPS_PROXY HTTP_PROXY https_proxy http_proxy STACK_BASE STACK_PARENT_PR RESUME_BUILD
    export SINK="$T/sink" PROBE="$T/probe.sh" PATH="$T/fakebin:$PATH" HARNESS="$H" HOME="$T/home" TMPDIR="$T/tmp" T TAG WAIT_LIB="$DIR/tests/lib/wait-for.sh" \
           CALL_GUARD=0 CLAUDE_CODE_OAUTH_TOKEN=tok-fixture ANTHROPIC_API_KEY= OPENROUTER_API_KEY= FIREWORKS_API_KEY= CODEX_API_KEY= OPENAI_API_KEY= ACCOUNT_ROUTING=0 \
           LADDER_TIER2_GROK=0 LADDER_BACKOFF_SECS=0 LADDER_SAME_RETRIES=0 AGENT_CALL_RUNNERS= AGENT_CALL_LEDGER=0 LANE_GATE_DISABLE=1 LLM_GATE_DISABLE=1 IRON_LAW_LANES=none CONTEXT_BUDGETS="$T/budgets.json"
    cd "$T/wt" && bash "$DIR/bin/agent-call.sh" triage "$1" claude-fixture 60 "$2" hello >/dev/null 2>"$T/err" </dev/null ); echo $?; }
# The path of bin/run-triage.sh: $HARNESS/logs/$PROJECT.last-run.txt.
grep -q '^OUT="$HARNESS/logs/$PROJECT.last-run.txt"' "$DIR/bin/run-triage.sh" && ok || bad "L: bin/run-triage.sh writes somewhere else now"
eq "$(lcall testproj "$H/logs/testproj.last-run.txt")" 0 "L: rc of a triage call ($(head -3 "$T/err"))"
kill "$cbp" 2>/dev/null; pkill -f "^$TAG-cb"; wait "$cbp" 2>/dev/null
eq "$(got bin)/$(got env)" "refused/[]" "L: triage is fenced on its real output path"
[ -n "$(got ns)" ] && [ "$(got ns)" != "$(readlink /proc/self/ns/net)" ] && ok || bad "L: triage ran in the outer network namespace"
eq "$(got rc)/$(cut -d: -f1 "$T/said")" "0/BUILD_LAUNCH_REQUESTED AB-12" "L: the session's launch command"
eq "$(cat "$H/bin/tool.sh")" orig "L: a link at a name the harness writes"; rm -f "$H/logs/testproj.ab-20-build.out" "$(day triage)/egress.log"
eq "$(grep -c '^testproj 20 AB-20 ' "$T/launched")" 1 "L: a link at the output file does not stop the build"
eq "$(grep -v '^testproj 20 ' "$T/launched")" "testproj 12 AB-12 base=ticket/ab-1 parent=https://github.com/x/y/pull/7 env=global.env  proxy=none ns=$(readlink /proc/self/ns/net)" "L: one build, outside the fence, with its env dir"
pgrep -f "^$TAG-build" >/dev/null && ok || bad "L: the build did not outlive the session"; pkill -f "^$TAG-build"
eq "$(got badticket)/$(got resume)" 2/2 "L: a bad ticket id and a resume are refused in the session"
[ -e "$H/logs/testproj.ab-12-build.out" ] && ok || bad "L: the build has no output file"
eq "$(grep -c 'FENCED-LAUNCH refused: ' "$H/logs/testproj.log")" 6 "L: other project, key, unknown project, base, symlink and fifo: $(grep FENCED "$H/logs/testproj.log")"
# A request that cannot be read in time stays for the next pass. On the last one it is logged as lost.
slow() ( . "$DIR/bin/lib/egress-launch.sh"; HARNESS="$H" PROJECT=slowp; mkdir -p "$T/slow"; cd "$T/slow" || exit 1
  timeout() { echo "$1" >> "$T/slow.s"; return 124; }; EGRESS_LAUNCH_READ_S=7 egl_drain "$T" "$@"; ls req.* 2>/dev/null )
mkdir -p "$T/slow"; printf '%s\n' testproj 21 AB-21 '' '' > "$T/slow/req.s"
eq "$(slow)/$(cat "$T/slow.s")/$(cat "$H/logs/slowp.log" 2>/dev/null)" "req.s/7/" "L: a slow read keeps the request, with the limit of the row"
eq "$(slow last)/$(grep -c 'FENCED-LAUNCH lost: ' "$H/logs/slowp.log")" "/1" "L: the last pass logs a lost request"
# The log itself can be a link: the harness must not write through it.
( . "$DIR/bin/lib/egress-launch.sh"; HARNESS="$H" PROJECT=lnk; ln -sfn "$H/bin/tool.sh" "$H/logs/lnk.log"; _egl_log refused; rm -f "$H/logs/lnk.log"; _egl_log one; _egl_log two )
eq "$(cat "$H/bin/tool.sh")/$(grep -c FENCED-LAUNCH "$H/logs/lnk.log")" "orig/2" "L: a link at the project log is not followed, and a plain log gets each line"
for k in other-project bad-key unknown-project bad-stack-base; do grep -q "FENCED-LAUNCH refused: $k" "$H/logs/testproj.log" && ok || bad "L: no refusal $k"; done
eq "$(got count)" 1 "L: count-builds sees the box's builds from inside"
# The path of a hub lane: a temp file. The ssh lanes have an off row; responder has none.
echo 'echo "env [$(ls -A "$HARNESS/env")]"' > "$T/probe.sh"
settings '{"egress.stage.triage.hosts":"a.example","egress.stage.triage.hosts.medic":"off"}'
lcall responder "$T/tmp/r.out" >/dev/null; eq "$(got env)" "[]" "L: the responder is fenced"
lcall medic "$T/tmp/m.out" >/dev/null; eq "$(got env)" "[global.env]" "L: control: the medic's off row"
nocache

# ── E: bin/egress-enter.sh alone, in a private copy of the box's directories ───
# /root, /var/spool and /etc are empty tmpfs mounts here, so each path exists on
# every machine and nothing on the box can be written.
mkdir -p "$T/en" "$T/liar"; scratch_install_closure bin/egress-enter.sh "$T/en" >/dev/null
[ -r "$T/en/bin/lib/env-path.sh" ] && ok || bad "E: the copy has no env-path.sh: $(find "$T/en" -type f | tr '\n' ' ')"
printf '#!/bin/bash\ncase "$*" in *remount*) exit 0 ;; esac\nexec "%s" "$@"\n' "$(command -v mount)" > "$T/liar/mount"; chmod +x "$T/liar/mount"
cat > "$T/ebox.sh" <<'P'
set -e
for d in /root /var/spool /etc; do mount -t tmpfs fixture "$d"; done
mkdir -p /root/.ssh /var/spool/cron /etc/harness/env "$1/bin/sub"; echo s > /etc/harness/env/global.env
mount -t tmpfs fixture "$1/bin/sub"; cd "$1/bin"
set +e
"${@:2}"
P
cat > "$T/eprobe.sh" <<'P'
w() { if ( echo x > "$2" ) 2>/dev/null; then echo "$1 written"; else echo "$1 refused"; fi; }
w ssh /root/.ssh/f; w spool /var/spool/cron/f; w sub "$1/bin/sub/f"; w cwd ./cwd-write; w control /root/f
echo "etcenv [$(ls -A /etc/harness/env 2>&1)]"
P
# HARNESS_ENV_DIR names another dir, so /etc/harness/env is hidden for its own sake.
ebox() { ( export HARNESS_ENV_DIR="$T/env2"; . "$LIB"; _eg_ns; "${_EG_NS[@]}" bash "$T/ebox.sh" "$H" "$@" ) > "$T/sink" 2>"$T/err" </dev/null; echo $?; }
eq "$(ebox bash "$T/en/bin/egress-enter.sh" "$H" -- bash "$T/eprobe.sh" "$H")" 0 "E: rc ($(head -3 "$T/err"))"
for k in ssh spool sub cwd; do eq "$(got $k)" refused "E: $k"; done
eq "$(got control)" written "E: control: a path that is not on the list"; eq "$(got etcenv)" "[]" "E: /etc/harness/env"
eq "$(ebox env PATH="$T/liar:$PATH" bash "$T/en/bin/egress-enter.sh" "$H" -- echo ran)/$(cat "$T/sink")" "125/" "E: a remount that did nothing is a failure, and no command runs"
rm -f "$H/bin/cwd-write"; rmdir "$H/bin/sub"

# ── Z: processes ─────────────────────────────────────────────────────────────
# A child in its own session, and 30 orphans that end at once.
cat > "$T/probe.sh" <<'P'
setsid bash -c '. "$1"; ( wf_hold -a "$2" 300 )' _ "$WAIT_LIB" "$TAG-stray" >/dev/null 2>&1 &
for i in $(seq 30); do ( true & ) ; done
for i in $(seq 50); do z=$(grep -ls '^State:.Z' /proc/[0-9]*/status 2>/dev/null | wc -l); [ "$z" = 0 ] && break; sleep 0.1; done  # soak-ok: the step of a wait that ends on the event or on the time limit around it
echo "zombies $z"
P
eq "$(call plan z1)" 0 "Z: rc with a stray child"; eq "$(got zombies)" 0 "Z: orphans are reaped"
gone() { ! pgrep -f "^$TAG-stray" >/dev/null; }
wait_for 5 gone && ok || { bad "Z: a child outlived the stage"; pkill -f "^$TAG-stray"; }
( HARNESS="$H"; . "$LIB"; eg_begin plan "$H/builds/z1/y-run.txt" claude
  "${EG_WRAP[@]}" bash -c 'exit 7'; echo "$?" > "$T/z.rc"
  : > "$T/z.up"; timeout --kill-after=60 60 "${EG_WRAP[@]}" bash -c 'trap "echo term > $1/z.term; exit 9" TERM; echo up > "$1/z.up"; while :; do sleep 0.1; done' _ "$T" & p=$!  # soak-ok: the step of a wait that ends on the event or on the time limit around it
  wait_for 10 test -s "$T/z.up"; kill -TERM "$p"; s=$SECONDS; wait "$p"; echo "$?" > "$T/z.rc2"; echo $((SECONDS - s)) > "$T/z.s"; eg_end ) >/dev/null 2>&1
eq "$(cat "$T/z.rc")" 7 "Z: the command's rc"; eq "$(cat "$T/z.term" 2>/dev/null)" term "Z: TERM reaches the command"
[ "$(cat "$T/z.s")" -lt 20 ] && ok || bad "Z: TERM took $(cat "$T/z.s") s"
# KILL of the namespace's parent alone, as an out-of-memory kill does it.
( HARNESS="$H"; . "$LIB"; eg_begin plan "$H/builds/z1/k-run.txt" claude
  "${EG_WRAP[@]}" bash -c '. "$1"; ( wf_hold -a "$2" 300 ); :' _ "$DIR/tests/lib/wait-for.sh" "$TAG-stray" & p=$!
  wait_for 10 pgrep -f "^$TAG-stray" && echo up > "$T/k.up"; kill -KILL "$p"; wait "$p"; eg_end ) >/dev/null 2>&1
eq "$(cat "$T/k.up" 2>/dev/null)" up "Z: the command of the KILL case started"
wait_for 5 gone && ok || { bad "Z: a command outlived the KILL of its namespace's parent"; pkill -f "^$TAG-stray"; }

# ── U: the unprivileged runner and the fence ─────────────────────────────────
. "$DIR/bin/lib/unpriv-run.sh"
unset UPR_USER UPR_SANDBOX UPR_SELF_ENV
if [ "$(id -u)" = 0 ] && TMPDIR=/tmp upr_check 2>/dev/null; then
  mkdir -p "$T/src"; ( cd "$T/src" && git init -q && echo a > a && git add a && git -c user.name=f -c user.email=f@example.invalid commit -qm one ) >/dev/null 2>&1
  # TERM through the runner with the fence as its wrap: the command's own trap runs.
  ( HARNESS="$H"; . "$LIB"; upr_open "$T/src"; eg_begin execute "$H/builds/z1/suite.txt" suite; UPR_WRAP=("${EG_WRAP[@]}"); UPR_ENV=()
    upr_prep "$UPR_ROOT" "$UPR_TREE" 0 bash -c 'trap "echo term; exit 9" TERM; echo up; while :; do sleep 0.1; done'  # soak-ok: the step of a wait that ends on the event or on the time limit around it
    ( upr_go ) > "$T/u.out" 2>&1 & p=$!; wait_for 15 grep -q up "$T/u.out"; kill -TERM "$p"; wait "$p"; upr_rc $? ; echo "$?" > "$T/u.rc"; eg_end; upr_close ) >/dev/null 2>"$T/u.err"
  eq "$(tr '\n' ' ' < "$T/u.out")/$(cat "$T/u.rc" 2>/dev/null)" "up term /9" "U: TERM reaches a suite in the fence ($(tail -3 "$T/u.err"))"
  # A runner that starts inside a fence: root has no CAP_DAC_OVERRIDE there.
  cat > "$T/inner.sh" <<'P'
. "$1/bin/lib/unpriv-run.sh"; unset UPR_USER UPR_SANDBOX UPR_SELF_ENV
upr_open "$2" || exit 1; u=$UPR_U
upr_cmd 20 bash -c 'mkdir -p d/e; echo x > d/e/f; chmod 555 d/e; id -u'; echo "rc $?"
upr_close; [ -e "$u" ] && { echo "left $(find "$u" | wc -l)"; echo "$u" > "$3"; } || echo "left 0"
P
  ( HARNESS="$H"; . "$LIB"; eg_begin plan "$H/builds/z1/u-run.txt" claude; "${EG_WRAP[@]}" bash "$T/inner.sh" "$DIR" "$T/src" "$T/u.left"; eg_end ) > "$T/u2.out" 2>&1
  eq "$(tr '\n' ' ' < "$T/u2.out")" "$(id -u nobody) rc 0 left 0 " "U: a runner inside a fence"
  [ ! -s "$T/u.left" ] || rm -rf -- "$(cat "$T/u.left")"
else skip "U: this box cannot run the unprivileged runner"; fi

# ── M ────────────────────────────────────────────────────────────────────────
eq "$(mech "$T/nomount:")" "1|mounts-refused" "M: a box that refuses the mounts"
echo 'echo "ns $(readlink /proc/self/ns/net)"' > "$T/probe.sh"
eq "$(call fix m1 PATH="$T/nomount:$T/fakebin:$PATH")" 0 "M: the call still runs"
eq "$(got ns)" "$(readlink /proc/self/ns/net)" "M: it runs unfenced"
grep -q 'stage=fix .*state=not-enforced .*reason=mounts-refused' "$H/builds/m1/egress-state.txt" && ok || bad "M: the state line: $(cat "$H/builds/m1/egress-state.txt")"
eq "$(grep -c 'EGRESS ALLOWLIST NOT ENFORCED: fix/' "$H/logs/ALERTS.log")" 1 "M: the alert"
[ ! -e "$T/curl-called" ] && ok || bad "a curl call was made: $(cat "$T/curl-called")"
fin
