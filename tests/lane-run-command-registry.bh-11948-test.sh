#!/bin/bash
# tests/lane-run-command-registry.bh-11948-test.sh — BH-11964 (finding F11 of
# BH-11948): a lane run starts only the command that
# catalog/lane-run-commands.d/<lane>.json names.
#
#   R1-R16  the decision table, on the real lrcmd_check
#   W1-W8   the real bin/lane-run-worker.sh --once. The jobs client is a stub
#           that serves claim answers from files and records each request, so
#           there is no network call; a curl on PATH records any other one.
#   D1-D4   drift: every argv that a call site under bin/ or config/ enqueues
#           passes the committed registry, and a call site this suite does not
#           know fails it
#
# Files under test: "$DIR/bin/lib/lane-run-commands.sh",
# "$DIR/bin/lane-run-worker.sh", catalog/lane-run-commands.d/.
# hub-load: the worker sources bin/jobs-client.sh and alerts through bin/lane-alert.sh; both are stubs here
# Run from anywhere (exit 0 = pass).
set -uo pipefail
# shellcheck source=tests/lib/scratch.sh
. "$(dirname "$0")/lib/scratch.sh" || exit 1
# shellcheck source=tests/lib/lane-run-registry.sh
. "$(dirname "$0")/lib/lane-run-registry.sh" || exit 1
DIR=$(cd "$(dirname "$0")/.." && pwd)
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); echo "  ok   $1"; }
bad() { FAIL=$((FAIL+1)); echo "  FAIL $1"; }
command -v jq >/dev/null 2>&1 && command -v python3 >/dev/null 2>&1 || { echo "SKIP: jq or python3 missing"; exit 0; }
HEAD40=0123456789abcdef0123456789abcdef01234567

# ══ R: the decision table ════════════════════════════════════════════════════
if [ -r "$DIR/bin/lib/lane-run-commands.sh" ]; then
  # shellcheck source=bin/lib/lane-run-commands.sh
  . "$DIR/bin/lib/lane-run-commands.sh" || exit 1
else
  bad "R bin/lib/lane-run-commands.sh is missing"
  lrcmd_check() { LRCMD_CMD="(no loader)"; LRCMD_WHY="(no loader)"; return 9; }
fi
RR="$T/r"; mkdir -p "$RR"; lrcf_real "$RR" || bad "setup: registry copy"
# runs <case> <lane> <argv...> — accepted, and LRCMD_CMD is argv[0].
runs() {
  local c="$1" rc; shift
  HARNESS="$RR" lrcmd_check "$@"; rc=$?
  [ "$rc" = 0 ] && [ "$LRCMD_CMD" = "$2" ] && [ -z "$LRCMD_WHY" ] && ok "$c" || bad "$c: rc=$rc cmd='$LRCMD_CMD' why='$LRCMD_WHY'"
}
# refuses <case> <why> <lane> <argv...> — rc 1, no command, that word.
refuses() {
  local c="$1" w="$2" rc; shift 2
  HARNESS="$RR" lrcmd_check "$@"; rc=$?
  [ "$rc" = 1 ] && [ -z "$LRCMD_CMD" ] && [ "$LRCMD_WHY" = "$w" ] && ok "$c -> $w" || bad "$c: rc=$rc cmd='$LRCMD_CMD' why='$LRCMD_WHY' (want 1, '', $w)"
}
raw() { printf '%s' "$2" > "$RR/catalog/lane-run-commands.d/$1.json"; }

echo "R: the decision table"
runs "R1 stuck-work, no argument" stuck-work bin/stuck-work.sh
runs "R2 pipeline-health --project" pipeline-health bin/pipeline-health.sh --project
runs "R3 fly-pool with no argument (batch)" fly-pool bin/fly-pool-project.sh
runs "R3 fly-pool with one project (single)" fly-pool bin/fly-pool-project.sh project-6-os
refuses "R3 fly-pool with two arguments" arg-count fly-pool bin/fly-pool-project.sh p1 p2
runs "R4 web-task with an empty job id" web-task bin/web-task.sh 123 BH-1 ""
runs "R5 mr-red payload with spaces, quotes and UTF-8" mr-red bin/staff/mr-red.sh work \
  '{"note":"é \"q\" 日本 x","lever":"culprit","action_key":"k"}'
refuses "R5 mr-red payload with no lever" arg-2 mr-red bin/staff/mr-red.sh work '{"action_key":"k"}'
refuses "R6 F11's payload" "command" stuck-work bin/project-lane-run.sh a b 0 /bin/bash -c "touch $T/x"
refuses "R7 one extra argument" arg-count stuck-work bin/stuck-work.sh x
refuses "R7 an extra empty argument" arg-count stuck-work bin/stuck-work.sh ""
refuses "R8 a missing required argument" arg-count pipeline-health bin/pipeline-health.sh
refuses "R8 no command at all" "command" stuck-work
refuses "R9 the right command under another lane" "command" stuck-work bin/prr-sweep.sh project
refuses "R10 an unknown lane" no-entry no-such-lane bin/stuck-work.sh
refuses "R10 a lane named .." no-entry .. bin/stuck-work.sh
refuses "R10 a lane with a slash" no-entry x/../stuck-work bin/stuck-work.sh
refuses "R10 an empty lane" no-entry "" bin/stuck-work.sh
refuses "R11 a project with a second line" arg-1 merge-conductor bin/merge-conductor-project.sh $'p1\nx'
refuses "R11 a trailing newline" arg-1 merge-conductor bin/merge-conductor-project.sh $'p1\n'
refuses "R11 a project that starts with a dot" arg-1 merge-conductor bin/merge-conductor-project.sh ..
refuses "R11 a ticket that only contains a number" arg-1 web-task bin/web-task.sh "12;x" BH-1 ""
refuses "R11 the second argument is the bad one" arg-2 web-task bin/web-task.sh 12 "BH-1 x" ""
runs "R11 a full merge-conductor-pr argv" merge-conductor-pr bin/merge-conductor-pr.sh p1 "o/r#12" "$HEAD40"
refuses "R11 a short head sha" arg-3 merge-conductor-pr bin/merge-conductor-pr.sh p1 "o/r#12" "${HEAD40:0:12}"
for V in bin/./stuck-work.sh bin//stuck-work.sh bin/stuck-work bin/stuck-work.sh.x /bin/stuck-work.sh "$RR/bin/stuck-work.sh" ""; do
  refuses "R12 args[0] '$V'" "command" stuck-work "$V"
done
for V in bin/project-lane-run.sh bin//project-lane-run.sh bin/x/../project-lane-run.sh bin/./project-lane-run.sh; do
  lrcf_add "$RR" wrap "$V" '.*'; refuses "R13 an entry whose command is $V" bad-entry wrap "$V" x
done
for V in stuck-work.sh /bin/bash bin/../x.sh bin/ "bin/a b.sh"; do
  lrcf_add "$RR" wrap "$V"; refuses "R13 an entry whose command is '$V'" bad-entry wrap "$V"
done
while IFS='~' read -r N J; do
  raw odd "$J"; refuses "R14 $N" bad-entry odd bin/x.sh
done <<'EOF'
lane differs from the file name~{"lane":"other","command":"bin/x.sh","args":[]}
an unknown key~{"lane":"odd","command":"bin/x.sh","args":[],"note":"x"}
two documents~{"lane":"odd","command":"bin/x.sh","args":[]} {"lane":"odd","command":"bin/x.sh","args":[]}
broken JSON~{"lane":"odd","command":"bin/x.sh","args":[]
an array~["bin/x.sh"]
no args~{"lane":"odd","command":"bin/x.sh"}
args with a number~{"lane":"odd","command":"bin/x.sh","args":[1]}
a NUL in an ERE~{"lane":"odd","command":"bin/x.sh","args":["a\u0000b"]}
a command that is no string~{"lane":"odd","command":["bin/x.sh"],"args":[]}
optional over the length~{"lane":"odd","command":"bin/x.sh","args":[],"optional":1}
optional below 0~{"lane":"odd","command":"bin/x.sh","args":["a"],"optional":-1}
optional no whole number~{"lane":"odd","command":"bin/x.sh","args":["a"],"optional":0.5}
optional a string~{"lane":"odd","command":"bin/x.sh","args":["a"],"optional":"1"}
EOF
raw odd ''; refuses "R14 an empty file" bad-entry odd bin/x.sh
raw odd '{"lane":"odd","command":"bin/x.sh","args":[]}'; runs "R14 control: the same entry, valid" odd bin/x.sh
lrcf_add "$RR" ere bin/x.sh 'a('; refuses "R15 an ERE that does not compile" arg-1 ere bin/x.sh 'a('
lrcf_add "$RR" ere bin/x.sh 'a)|(.*'; refuses "R15 an ERE that closes a group" arg-1 ere bin/x.sh zzz
lrcf_add "$RR" ere bin/x.sh 'a|b'; refuses "R15 an alternation is still whole-value" arg-1 ere bin/x.sh ab
runs "R15 control: the alternation accepts b" ere bin/x.sh b
mkdir -p "$T/empty"
( HARNESS="$T/empty" lrcmd_check stuck-work bin/stuck-work.sh; [ "$?:$LRCMD_WHY" = 1:no-entry ] ) && ok "R16 no registry folder -> no-entry" || bad "R16 no folder"
( unset H; HARNESS="" lrcmd_check stuck-work bin/stuck-work.sh; [ "$?:$LRCMD_WHY" = 1:no-entry ] ) && ok "R16 no root -> no-entry" || bad "R16 no root"

# ══ W: the real worker ═══════════════════════════════════════════════════════
H="$T/h"; QD="$T/q"; REQ="$T/req.txt"
mkdir -p "$H/bin" "$H/logs" "$H/state" "$H/locks" "$H/env" "$H/flags" "$H/catalog" "$QD" "$T/pbin"
echo '{"lanes":[],"libs":[]}' > "$H/catalog/lanes.json"
for L in bin/lane-run-worker.sh bin/project-lane-run.sh bin/fleet-conf.sh bin/lib/gh-app-auth.sh; do
  ( cd "$DIR" && scratch_install_closure "$L" "$H" ) >/dev/null 2>&1 || bad "setup: could not install $L"
done
lrcf_real "$H" || bad "setup: registry copy"
printf 'p1 o/p1 - - 2 box-p1 192.0.2.1\n' > "$H/fleet.conf"
# The jobs client: claims come from $QD/*.json in name order, then 204. Each
# request is one line `<METHOD> <path> <body>` in $REQ.
cat > "$H/bin/jobs-client.sh" <<EOF
_jobs_box_name() { echo fixture-box; }
setting_get() { echo "\$1" >> "$T/settings.txt"; return 2; }
_jobs_req() {
  local f
  JOBS_HTTP=200; JOBS_BODY=""
  printf '%s %s %s\n' "\$1" "\$2" "\${3:-}" >> "$REQ"
  case "\$2" in */claim)
    for f in "$QD"/*.json; do [ -f "\$f" ] || { JOBS_HTTP=204; return 0; }; cat "\$f"; rm -f "\$f"; return 0; done ;;
  esac
}
EOF
printf '#!/bin/bash\nprintf "%%s\\n" "$*" >> "%s/alerts.txt"\n' "$T" > "$H/bin/lane-alert.sh"
printf '#!/bin/bash\necho "$*" >> "%s/curl.txt"\nexit 7\n' "$T" > "$T/pbin/curl"
for S in stuck-work pipeline-health archie-fm; do
  printf '#!/bin/bash\n{ printf "%s|%%s|%%s" "$PL_LANE" "$PL_PROJECT"; printf "|%%s" "$@"; echo; } >> "%s/ran.txt"\necho "PROF %s ok"\n' "$S" "$T" "$S" > "$H/bin/$S.sh"
done
chmod +x "$H/bin/"*.sh "$T/pbin/curl"
NOW0=1791000000; QN=100
# row <id> <lane> <project> <args JSON> — the next claim answer.
row() { QN=$((QN+1)); jq -nc --argjson i "$1" --arg l "$2" --arg p "$3" --argjson a "$4" '{id:$i,lane:$l,project:$p,args:$a,attempts:1}' > "$QD/$QN.json"; }
clean() { : > "$REQ"; : > "$T/alerts.txt"; : > "$T/ran.txt"; : > "$T/curl.txt"; : > "$T/settings.txt"; }
fresh() { clean; rm -f "$H/state/lane-run-worker/"command-*.at "$H/logs/lane-run-worker.log"; }
work() { env PATH="$T/pbin:$PATH" HARNESS="$H" FLEET_CONF="$H/fleet.conf" ETC_HARNESS_ENV="$T/none" REPOS_ROOT="$T/norepos" \
  GH_TOKEN=tok-fixture LANE_RUN_NOW="$NOW0" "$@" timeout 60 bash "$H/bin/lane-run-worker.sh" --once --machine m1 > "$T/work.out" 2>&1; WRC=$?; }
# rep <id> — the reports of one row, `<rc> <prof>` per line.
rep() { sed -n "s|^POST /api/lane-runs/$1/report ||p" "$REQ" | jq -r '"\(.rc) \(.prof // "")"'; }
refused() { [ "$(rep "$2")" = "127 PROF lane-run rc=127 reason=command-refused err=$3 harness unknown" ] && ok "$1 one report, rc 127 command-refused $3" || bad "$1 report: '$(rep "$2")' (want $3)"; }

echo "W1-W2: F11's row, then a legal row of the same loop"
fresh
row 1 stuck-work p1 "$(jq -nc --arg m "$T/marker" '["bin/project-lane-run.sh","a","b","0","/bin/bash","-c","touch " + $m]')"
row 2 archie-fm p1 '["bin/archie-fm.sh","tick","--project"]'
work
[ "$WRC" = 0 ] && ok "W1 the loop exits 0" || bad "W1 rc=$WRC $(cat "$T/work.out")"
[ ! -e "$T/marker" ] && ok "W1 F11's command did not run" || bad "W1 F11's command RAN: the marker exists"
refused W1 1 "command"
grep -q 'run 1 stuck-work/p1: command refused (command); not run' "$H/logs/lane-run-worker.log" && ok "W1 one log line names the reason" || bad "W1 log: $(cat "$H/logs/lane-run-worker.log" 2>&1)"
! grep -qF "$T/marker" "$H/logs/lane-run-worker.log" "$T/alerts.txt" && ok "W1 the payload text is not in the log or the alert" || bad "W1 the payload text leaked"
[ "$(cat "$T/ran.txt")" = "archie-fm|archie-fm|p1|tick|--project|p1" ] && ok "W2 the legal run got its lane, project and arguments" || bad "W2 ran: $(cat "$T/ran.txt")"
[ "$(rep 2)" = "0 PROF archie-fm ok" ] && ok "W2 the legal run is reported rc 0" || bad "W2 report: '$(rep 2)'"

echo "W3-W4: other mismatches, and the alerts of one loop"
fresh
row 11 stuck-work p1 '["bin/stuck-work.sh","x"]'
row 12 stuck-work p1 '["bin/archie-fm.sh","tick","--project"]'
row 13 pipeline-health p1 '["bin/pipeline-health.sh"]'
row 14 nolane p1 '["bin/stuck-work.sh"]'
work
[ ! -s "$T/ran.txt" ] && ok "W3 nothing ran" || bad "W3 ran: $(cat "$T/ran.txt")"
refused "W3 an extra argument:" 11 arg-count
refused "W3 another lane's command:" 12 "command"
refused "W3 a missing argument:" 13 arg-count
refused "W3 an unknown lane:" 14 no-entry
nal() { grep -c -- "^--severity warn --id lane-run-command-refused-$1 " "$T/alerts.txt"; }
[ "$(nal stuck-work)" = 1 ] && ok "W4 two refused runs of one lane send one warn alert" || bad "W4 alerts: $(cat "$T/alerts.txt")"
[ "$(nal pipeline-health)" = 1 ] && [ "$(grep -c . "$T/alerts.txt")" = 3 ] && ok "W4 a second lane sends its own" || bad "W4 alerts: $(cat "$T/alerts.txt")"

echo "W6: invented lane names share one alert; the window holds across processes"
fresh
for I in 1 2 3 4 5; do row "2$I" "fake$I" p1 '["bin/stuck-work.sh"]'; done
work
[ "$(nal unregistered)" = 1 ] && [ "$(grep -c . "$T/alerts.txt")" = 1 ] && ok "W6 5 invented lanes, one alert" || bad "W6 alerts: $(cat "$T/alerts.txt")"
[ "$(grep -c '/report ' "$REQ")" = 5 ] && ok "W6 each of the 5 is reported" || bad "W6 reports: $(cat "$REQ")"
clean; row 31 fake9 p1 '["bin/stuck-work.sh"]'; work LANE_RUN_NOW=$((NOW0 + 3599))
[ ! -s "$T/alerts.txt" ] && [ -n "$(rep 31)" ] && ok "W6 a second process inside the window sends none, and reports" || bad "W6 second process: $(cat "$T/alerts.txt")"
clean; row 32 fake9 p1 '["bin/stuck-work.sh"]'; work LANE_RUN_NOW=$((NOW0 + 3600))
[ "$(nal unregistered)" = 1 ] && ok "W6 at the end of the window it alerts again" || bad "W6 after the window: $(cat "$T/alerts.txt")"

echo "W7: args the shell cannot hold, and a row with no safe name"
fresh
row 41 pipeline-health p1 '["bin/pipeline-health.sh\u0000--project"]'
row 42 stuck-work p1 '[]'
row 43 stuck-work p1 '"bin/stuck-work.sh"'
row 44 ../x p1 '["bin/stuck-work.sh"]'
row 45 stuck-work 'p 1' '["bin/stuck-work.sh"]'
work
refused "W7 a NUL that splits into a legal argv:" 41 arg-count
refused "W7 empty args:" 42 "command"
refused "W7 args that are a string:" 43 "command"
[ -z "$(rep 44)$(rep 45)" ] && [ "$(grep -c 'bad lane or project; not run, not reported' "$H/logs/lane-run-worker.log")" = 2 ] && ok "W7 a bad lane or project name is not reported, as before" || bad "W7 names: $(rep 44) $(rep 45)"
[ ! -s "$T/ran.txt" ] && ok "W7 nothing ran" || bad "W7 ran: $(cat "$T/ran.txt")"

echo "W5: a refused row costs its report and nothing else"
cp -r "$DIR/catalog/lane-run-inputs.d" "$H/catalog/" || bad "setup: manifests"
fresh; row 51 stuck-work p1 '["bin/stuck-work.sh","x"]'; work
[ "$(cut -d' ' -f1,2 "$REQ" | sort | uniq -c | tr -s ' ' | tr '\n' ';')" = " 1 POST /api/lane-runs/51/report; 2 POST /api/lane-runs/claim;" ] \
  && ok "W5 requests: 2 claims and 1 report (no fetch, no release)" || bad "W5 requests: $(cat "$REQ")"
! grep -qxF lane_run.prerun_beat_max_s "$T/settings.txt" && ok "W5 no heartbeat was started" || bad "W5 the heartbeat was started"
[ ! -s "$T/curl.txt" ] && ok "W5 no curl" || bad "W5 curl: $(cat "$T/curl.txt")"
fresh; row 52 stuck-work p1 '["bin/stuck-work.sh"]'; work
[[ $(rep 52) == "66 PROF lri_fetch "* ]] && grep -qxF lane_run.prerun_beat_max_s "$T/settings.txt" \
  && ok "W5 control: a legal row of that lane starts the heartbeat and the input fetch" || bad "W5 control: $(cat "$REQ")"
scratch_rm "$H/catalog/lane-run-inputs.d"

echo "W8: no registry folder is not an off switch"
fresh; row 61 archie-fm p1 '["bin/archie-fm.sh","tick","--project"]'
mv "$H/catalog/lane-run-commands.d" "$T/away"; work; mv "$T/away" "$H/catalog/lane-run-commands.d"
refused W8 61 no-entry
[ ! -s "$T/ran.txt" ] && ok "W8 the legal command did not run" || bad "W8 ran: $(cat "$T/ran.txt")"
[ ! -s "$T/curl.txt" ] && ok "W8 0 network calls" || bad "W8 curl: $(cat "$T/curl.txt")"

# ══ D: drift ═════════════════════════════════════════════════════════════════
# census <tree> — every enqueue or dispatch call under bin/ and config/, one
# TAB-separated line each:
#   SITE <file:line> <lane> <command> [args...]    a literal call
#   OTHER <file>#<function> <file:line> <text>     any other shape; it must be
#                                                  in COMPUTED and driven in D2
# A mention is a call unless it is a definition, a `command -v`, a message
# prefix `"<name>: ` or an rc in a message. So an unknown shape is OTHER, and
# is never lost.
census() {
  python3 - "$1" <<'PY'
import os, re, sys
root = sys.argv[1]
NAMES = r'(?:lp_enqueue_batch|lp_enqueue|pl_lane_dispatch|pl_dispatch|mrr_dispatch|llp_dispatch|llp_enter)'
WORD = re.compile(r'(?<![\w-])' + NAMES + r'(?![\w-])')
NOT_CALL = re.compile(r'command -v ' + NAMES + r'(?![\w-])|(?<![\w-])' + NAMES + r'\(\)|"' + NAMES + r': |\(' + NAMES + r' rc ')
SITE = re.compile(r'(?<![\w-])pl_(?:lane_)?dispatch +([a-z][\w.-]*) +(?:\d+|"\$\w+") +"\$(?:H|HARNESS)/(bin/[\w./-]+)"((?: +-{0,2}[a-z][\w-]*)*) *(?=\)|\|\||;|2>|$)')
LLP = re.compile(r'(?<![\w-])llp_(?:dispatch|enter) +([a-z][\w.-]*)(?: |$)')
# Lints: their mentions are patterns and messages.
TEXT = {'bin/project-loop-lint.sh', 'bin/lane-sheds-lint.sh'}
for top in ('bin', 'config'):
    for d, dirs, files in sorted(os.walk(os.path.join(root, top))):
        dirs[:] = sorted(x for x in dirs if x not in ('node_modules', '__pycache__'))
        for name in sorted(files):
            path = os.path.join(d, name); rel = os.path.relpath(path, root)
            if rel in TEXT or not os.path.isfile(path): continue
            try: text = open(path, encoding='utf-8').read()
            except UnicodeDecodeError: continue
            if not WORD.search(text): continue
            fn = '-'; buf = ''; start = 0
            for n, line in enumerate(text.split('\n'), 1):
                if not buf:
                    start = n
                    if re.match(r'\s*#', line): continue
                    m = re.match(r'(\w+)\(\) *[{(]', line)
                    if m: fn = m.group(1)
                    elif line.startswith('}'): fn = '-'
                if line.endswith('\\'): buf += line[:-1]; continue
                line = buf + line; buf = ''
                m = re.search(r'\s#', line)
                if m and line[:m.start()].count('"') % 2 == 0 and line[:m.start()].count("'") % 2 == 0: line = line[:m.start()]
                line = NOT_CALL.sub(' ', line)
                calls = len(WORD.findall(line))
                if not calls: continue
                at = '%s:%d' % (rel, start)
                sites = [(m.group(1), m.group(2), m.group(3).split()) for m in SITE.finditer(line)]
                sites += [(m.group(1), rel, []) for m in LLP.finditer(line)]
                for lane, cmd, args in sites: print('\t'.join(['SITE', at, lane, cmd] + args))
                if calls == len(sites): continue
                print('\t'.join(['OTHER', rel + '#' + fn, at, line.strip()]))
PY
}
# The computed call sites, each driven in D2 below.
COMPUTED="bin/lib/llm-lane-project.sh#llp_dispatch
bin/lib/llm-lane-project.sh#llp_enter
bin/lib/mc/fly-workers.sh#mc_fly_enqueue
bin/lib/mc/project-placement.sh#_mc_proj_enqueue
bin/lib/mr-red-fix.sh#_mrf_send
bin/lib/mr-red.sh#mrr_dispatch
bin/lib/pool-placement.sh#_pp_enqueue
bin/lib/pool-tick-batch.sh#ptb_split
bin/lib/project-lanes.sh#pl_dispatch
bin/lib/project-lanes.sh#pl_lane_dispatch
bin/lib/web-task/route.sh#wt_route
bin/staff/mr-red.d/10-culprit.sh#mrr_culprit_act
bin/ticket-status-comment.sh#-"
# drift <tree> — one line per call site with no passing entry or no driver.
drift() {
  local at lane cmd; local -a a
  census "$1" > "$T/census.tsv" || { echo "the census failed"; return 1; }
  while IFS=$'\t' read -r -a a; do
    at="${a[1]}"
    if [ "${a[0]}" = SITE ]; then
      lane="${a[2]}"; cmd="${a[3]}"
      HARNESS="$1" lrcmd_check "$lane" "$cmd" "${a[@]:4}" || echo "$at: lane $lane, '$cmd ${a[*]:4}': $LRCMD_WHY. Add or fix catalog/lane-run-commands.d/$lane.json"
    elif ! grep -qxF -- "$at" <<<"$COMPUTED"; then
      echo "${a[2]}: an enqueue this suite cannot read (${a[3]}). Name it in COMPUTED and drive it in D2"
    fi
  done < "$T/census.tsv"
}

echo "D1, D3: each literal call site passes; no call site is unknown"
OUT=$(drift "$DIR")
[ -z "$OUT" ] && ok "D1 D3 no drift" || bad "D1 D3 drift:
$OUT"
NS=$(grep -c '^SITE' "$T/census.tsv"); cp "$T/census.tsv" "$T/census-real.tsv"
[ "$NS" -ge 20 ] && ok "D1 the census read $NS literal call sites" || bad "D1 only $NS literal call sites: the reader is broken"
OUT=$(comm -23 <(sort <<<"$COMPUTED") <(grep '^OTHER' "$T/census-real.tsv" | cut -f2 | sort -u))
[ -z "$OUT" ] && ok "D3 each COMPUTED site is still there" || bad "D3 stale COMPUTED: $OUT"
# The self-check: a tree with 3 call sites nobody registered.
FX="$T/fx"; mkdir -p "$FX/bin/lib"; lrcf_real "$FX" || bad "setup: registry copy"
cat > "$FX/bin/newlane.sh" <<'EOF'
# pl_dispatch comment-lane 0 "$H/bin/comment.sh"
line=$(pl_dispatch newlane 0 "$H/bin/newlane.sh") || rc=$?
pl_lane_dispatch stuck-work 300 \
  "$H/bin/stuck-work.sh" --new-flag
x() {
  lp_enqueue "$LANE" "$p" "$root/bin/other.sh"
}
pl_dispatch stuck-work 0 "$H/bin/stuck-work.sh"
EOF
OUT=$(drift "$FX")
[ "$(grep -c . <<<"$OUT")" = 3 ] && [[ $OUT == *"newlane.sh:2: lane newlane, "*no-entry* ]] && [[ $OUT == *"newlane.sh:3: lane stuck-work, "*arg-count* ]] \
  && [[ $OUT == *"newlane.sh:6: an enqueue this suite cannot read"* ]] && ok "D3 self-check: 3 unregistered call sites are named, the legal one is not" || bad "D3 self-check: $OUT"
# Rows also enter the table by SQL, and by the enqueue route.
OUT=$(cd "$DIR" && grep -rhoE 'INTO +lane_runs|^// worker/[^ ]*' worker/jobs/src bin config 2>/dev/null | grep -c INTO)
SQLF=$(cd "$DIR" && grep -rlE 'INTO +lane_runs' worker/*/src bin config 2>/dev/null | sort | tr '\n' ' ')
[ "$OUT" = 3 ] && [ "$SQLF" = "worker/jobs/src/routes/lane-runs-batch.js worker/jobs/src/routes/lane-runs.js worker/jobs/src/routes/web-task-human.js " ] \
  && ok "D3 the 3 known INSERTs into lane_runs (2 routes; the web-task resume copies an older row's args)" || bad "D3 INSERT INTO lane_runs: $OUT in $SQLF"
OUT=$(cd "$DIR" && grep -rnE 'POST "?/api/lane-runs(/batch)?"? ' bin config 2>/dev/null | grep -vE '^[^:]+:[0-9]+: *#' | cut -d: -f1 | sort -u)
[ "$OUT" = bin/lib/lane-placement.sh ] && ok "D3 only bin/lib/lane-placement.sh posts to the enqueue routes" || bad "D3 enqueue posts: $OUT"

echo "D2: each computed call site, through its real function"
# The harness root of the drivers: bin/ is this checkout's, all state is scratch.
S="$T/s"; mkdir -p "$S/logs" "$S/state" "$S/flags" "$S/env" "$S/locks"; ln -s "$DIR/bin" "$S/bin"; lrcf_real "$S" || bad "setup: registry copy"
printf 'p1 o/p1 - - 2 box-p1 192.0.2.1\np2 o/p2 - - 2 box-p2 192.0.2.2\n' > "$S/fleet.conf"
# The jobs client of the drivers: every lane is placed fly; a POST to an
# enqueue route is one line of $POSTS. With $T/post400 the first POST answers 400.
POSTS="$T/posts.txt"; : > "$POSTS"
cat > "$T/client.sh" <<EOF
_jobs_box_name() { echo fixture-box; }
setting_get() { case "\$1" in lane_placement.*.hub_only|lane_placement.default) return 2 ;; lane_placement.*) echo fly ;; *) return 2 ;; esac; }
_jobs_req() {
  JOBS_HTTP=200; JOBS_BODY='{}'
  case "\$1 \$2" in
    "POST /api/lane-runs"|"POST /api/lane-runs/batch")
      printf '%s\n' "\$3" >> "$POSTS"
      if [ -e "$T/post400" ]; then rm -f "$T/post400"; JOBS_HTTP=400; return 4; fi
      JOBS_BODY=\$(jq -c '{rows: [.rows[]? | {project, status: "enqueued", id: 1}]}' <<<"\$3") ;;
    "GET /api/lane-runs/by-prefix"*) JOBS_BODY='{"rows":[],"truncated":false}' ;;
  esac
  printf '%s\n' "\$JOBS_BODY"
}
_setting_key_ok() { case "\${1:-}" in ''|*[!a-z0-9_.-]*) return 1 ;; esac; }
lane_paused() { return 1; }; factory_stopped() { return 1; }
EOF
# drive <case> <lane> <rows wanted> <script> [args...] — run the script with
# the client loaded; each posted argv must pass the loader under <lane>.
DRIVEN=""
drive() {
  local c="$1" lane="$2" want="$3" l i k n=0 e=""; local -a v; shift 3
  : > "$POSTS"
  env PATH="$T/pbin:$PATH" HARNESS="$S" H="$S" FLEET_CONF="$S/fleet.conf" ETC_HARNESS_ENV="$T/none" CLIENT="$T/client.sh" \
    timeout 60 bash -c '. "$CLIENT"; '"$1" "${@:2}" > "$T/drive.out" 2>&1
  while IFS= read -r l; do
    k=$(jq 'if has("rows") then (.rows | length) else 1 end' <<<"$l")
    [ "$(jq -r .lane <<<"$l")" = "$lane" ] || e+=" lane=$(jq -r .lane <<<"$l")"
    for ((i = 0; i < k; i++)); do
      n=$((n + 1))
      mapfile -d '' -t v < <(jq -j --argjson i "$i" '(if has("rows") then .rows[$i] else . end).args[] | ., "\u0000"' <<<"$l")
      HARNESS="$S" lrcmd_check "$lane" "${v[@]}" || e+=" [${v[*]}]:$LRCMD_WHY"
    done
  done < "$POSTS"
  [ "$n" = "$want" ] && [ -z "$e" ] && ok "D2 $c" || bad "D2 $c: $n row(s), want $want;$e $(tail -n 3 "$T/drive.out")"
  DRIVEN+="$lane"$'\n'
}
# shellcheck disable=SC2016
{
drive "fly-pool, single (_pp_enqueue)" fly-pool 1 '. "$H/bin/lib/lane-placement.sh"; . "$H/bin/lib/pool-placement.sh"; pp_publish() { :; }; _pp_say() { :; }; _pp_enqueue p1'
drive "fly-pool, batch (ptb_split)" fly-pool 2 '. "$H/bin/lib/pool-placement.sh"; pp_none_fly() { return 1; }; pp_publish() { :; }; . "$H/bin/lib/pool-tick-batch.sh"; ptb_split p1 p2'
drive "merge-conductor (_mc_proj_enqueue)" merge-conductor 1 '. "$H/bin/lib/lane-placement.sh"; . "$H/bin/lib/mc/project-placement.sh"; mc_proj_publish() { :; }; _mc_proj_enqueue p1'
drive "merge-conductor-pr (mc_fly_enqueue)" merge-conductor-pr 1 '. "$H/bin/lib/mc/fly-workers.sh"; mc_fly_enqueue p1 o/my.repo 12 "$1"' _ "$HEAD40"
WT='. "$H/bin/lib/web-task/route.sh"; wt_issue_project() { :; }; wt_route p1 77 BH-12 "$1" web-task label=web-task; echo "$WT_LINE"'
drive "web-task with a job id (wt_route)" web-task 1 "$WT" _ 4211
drive "web-task with no job id" web-task 1 "$WT" _ ""
MR='. "$H/bin/lib/lane-placement.sh"; . "$H/bin/lib/mr-red.sh"; '
IT='{"project":"p1","repo":"o/p1","target":"12","head":"'$HEAD40'","checks":["a \"b\" é"],"fingerprint":"f"}'
drive "mr-red, the culprit lever (mrr_culprit_act)" mr-red 1 "$MR"'. "$H/bin/staff/mr-red.d/10-culprit.sh"; . "$CLIENT"; mrr_culprit_act "$1" "{\"approach\":\"proof:1\",\"action_key\":\"k\"}"' _ "$IT"
PAY='{"lever":"queue_fix","action_key":"k","project":"p1","repo":"o/p1","target":"12","target_kind":"pr","fingerprint":"f","failed_runs":[{"id":1,"conclusion":"failure"}],"log":"line {x}\nline 2"}'
MRF="$MR"'. "$H/bin/lib/mr-red-fix.sh"; mrf_patch() { :; }; _mrf_send queue_fix "$1"'
drive "mr-red, a full payload (_mrf_send, mrr_dispatch)" mr-red 1 "$MRF" _ "$PAY"
: > "$T/post400"
drive "mr-red, a payload over the size limit, then payload_in_row" mr-red 2 "$MRF" _ "$PAY"
grep -q 'payload_in_row' "$POSTS" && ok "D2 the second mr-red post is the payload_in_row form" || bad "D2 mr-red posts: $(cat "$POSTS")"
drive "a literal lane through pl_lane_dispatch and pl_dispatch" stuck-work 2 'lp_has_publisher() { :; }; . "$H/bin/lib/project-lanes.sh"; pl_lane_dispatch stuck-work 0 "$H/bin/stuck-work.sh"'
drive "ticket-status-comment --dispatch (its computed lane)" ticket-status-comment 2 'export HARNESS_TEST_SANDBOX=1 TICKET_STATUS_COMMENT_FIXTURE="$CLIENT"; bash "$H/bin/ticket-status-comment.sh" --dispatch'
}
# The LLM lanes dispatch `bash <self>`, which is not under bin/, so they post
# nothing and start on the hub. Their entry is for the day that changes.
LH="$T/l"; mkdir -p "$LH/bin/lib" "$LH/logs" "$LH/state"
( cd "$DIR" && scratch_install_closure bin/lib/llm-lane-project.sh "$LH" && scratch_install_closure bin/fleet-conf.sh "$LH" ) >/dev/null 2>&1 || bad "setup: closure of llm-lane-project.sh"
printf '#!/bin/bash\necho "$*" >> "%s/llp.txt"\n' "$T" > "$LH/bin/project-lane-run.sh"; chmod +x "$LH/bin/project-lane-run.sh"
: > "$POSTS"; : > "$T/llp.txt"
# shellcheck disable=SC2016
env HARNESS="$LH" H="$LH" FLEET_CONF="$S/fleet.conf" CLIENT="$T/client.sh" bash -c '. "$CLIENT"; . "$H/bin/lib/project-lanes.sh"; . "$H/bin/lib/llm-lane-project.sh"
  (llp_enter alert-triage x "")' "$LH/bin/alert-triage.sh" > "$T/drive.out" 2>&1
for _ in $(seq 1 50); do [ "$(grep -c . "$T/llp.txt")" -ge 2 ] && break; sleep 0.1; done # soak-ok: a bounded wait for 2 detached stub runs
[ ! -s "$POSTS" ] && [ "$(grep -cE "^alert-triage p[12] [0-9]+ bash $LH/bin/alert-triage.sh\$" "$T/llp.txt")" = 2 ] \
  && ok "D2 an LLM lane posts no row and starts on the hub (llp_enter, llp_dispatch)" || bad "D2 LLM: posts $(cat "$POSTS") runs $(cat "$T/llp.txt") $(cat "$T/drive.out")"

echo "D4: each committed entry loads, names a real script and has a call site"
E=""; N=0
REACHED=$(printf '%s\n%s' "$DRIVEN" "$(grep '^SITE' "$T/census-real.tsv" | cut -f3)")
for F in "$DIR"/catalog/lane-run-commands.d/*; do
  N=$((N+1)); L=${F##*/}; L=${L%.json}; C=$(jq -r .command "$F")
  # One `x` per argument: the check passes, or only an ERE refuses. Either way
  # the entry itself loaded.
  mapfile -t V < <(jq -r '.args[] | "x"' "$F")
  HARNESS="$DIR" lrcmd_check "$L" "$C" "${V[@]}" || [[ $LRCMD_WHY == arg-[0-9]* ]] || E+=" $L:$LRCMD_WHY"
  # bin/harness-sync.sh sets the execute bit of bin/*.sh on a box.
  [ -f "$DIR/$C" ] && { [ -x "$DIR/$C" ] || [[ $C =~ ^bin/[^/]+\.sh$ ]]; } || E+=" $L:no-script($C)"
  grep -qxF -- "$L" <<<"$REACHED" || E+=" $L:no-call-site"
done
[ "$N" -ge 1 ] && [ -z "$E" ] && ok "D4 all $N entries" || bad "D4 $N entries:$E"

echo "lane-run-command-registry.bh-11948: $PASS passed, $FAIL failed"
[ "$FAIL" = 0 ]
