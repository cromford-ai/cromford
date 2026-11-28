#!/bin/bash
# tests/lib/flow-agent-suite.bh-9924.sh — the shared setup of the flow-agent
# suites of BH-9924.2-.7 (#9957): the trigger, gates, triage, archived,
# blockers and slices suites. Sourced AFTER tests/lib/scratch.sh and
# tests/lib/fake-flow-world.bh-9924.sh, never run.
#
#   fas_setup          the scratch harness $H0 (the closure of bin/flow-agent.sh,
#                      a fake lane-alert.sh and launch-fastpath.sh), the REAL
#                      jobs worker, the fake gh, the net guard, the fake board
#                      (read/write) and the model-call recorders. Exits 0 with
#                      SKIP when node:sqlite or a tool is missing.
#   proj <p>           a GitHub-issues project (key prefix FX), no issue yet
#   inapp <p>          an in-app board project on the fake read/write board (/x)
#   issues <p> <n...>  the open ai-build issues of <p>, updated 60 min ago
#   run_lane <h> ...   bin/flow-agent.sh in harness <h>
#   lib <h> <code>     a shell with the lane's libs loaded, running <code>
#   clone <name>       a copy of $H0
#   SQL / setrow / actions_of / actline / summary / iso_ago   as the tracer
#   fas_end            the B1 checks (no network, no model call) and the tally
# Every suite uses its own project names, so no case reads another's rows.
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); echo "  ok   $1"; }
bad() { FAIL=$((FAIL+1)); echo "  FAIL $1"; }
eq()  { if [ "$2" = "$3" ]; then ok "$1"; else bad "$1: expected '$3', got '$2'"; fi; }
has() { if grep -qE -- "$2" <<<"$3"; then ok "$1"; else bad "$1: no /$2/ in [$3]"; fi; }
hasnt() { if grep -qE -- "$2" <<<"$3"; then bad "$1: /$2/ found in [$3]"; else ok "$1"; fi; }

fas_setup() {
  local c rc L b
  REPO=$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)
  for c in node jq curl python3 flock sha256sum tac; do
    command -v "$c" >/dev/null 2>&1 || { echo "SKIP: $c missing"; exit 0; }
  done
  HARNESS_TEST_SANDBOX=1 "$REPO/bin/lanes-build.sh" --root "$REPO" --write >/dev/null || { echo "FAIL: cannot write catalog/lanes.json"; exit 1; }
  "$REPO/bin/llm-sites-build.sh" --compose --repo "$REPO" >/dev/null || { echo "FAIL: cannot compose catalog/llm-sites.json"; exit 1; }
  NOW=$(( $(date -u +%s) / 60 * 60 ))  # determinism: ok the single anchor; the worker clock and FLOW_AGENT_NOW are pinned to it
  export FFW_NOW_ISO; FFW_NOW_ISO=$(iso_ago 0)
  H0="$T/h"
  mkdir -p "$H0/env" "$H0/logs" "$H0/locks" "$H0/state" "$H0/flags" "$H0/prompts" "$H0/builds"
  : > "$H0/env/global.env"; : > "$H0/fleet.conf"
  for L in bin/flow-agent.sh bin/jobs-client.sh bin/fleet-conf.sh bin/internal-token-for.sh; do
    ( cd "$REPO" && scratch_install_closure "$L" "$H0" ) >/dev/null || bad "setup: could not install $L"
  done
  chmod +x "$H0/bin/"*.sh 2>/dev/null
  ffw_start "$NOW"; rc=$?
  trap 'ffw_stop; __scratch_exit_trap' EXIT
  if [ -z "${FFW_BASE:-}" ]; then
    [ "$rc" = 3 ] && { echo "SKIP: node:sqlite unavailable"; exit 0; }
    echo "setup: worker did not start: $(cat "$T/ffw-worker.err")"; exit 1
  fi
  ffw_gh; ffw_net_guard; ffw_board_rw
  ffw_fake_lane_alert "$H0"; ffw_fake_fastpath "$H0"
  for b in claude agent-call; do printf '#!/bin/bash\necho "%s $*" >> "%s/ffw-model.log"\nexit 1\n' "$b" "$T" > "$T/ffw-stub/$b"; chmod +x "$T/ffw-stub/$b"; done
  : > "$T/ffw-model.log"
  export HARNESS="$H0" BOX_NAME=fixture-box JOBS_BOX=fixture-box JOBS_RETRIES=0 JOBS_OVERLOAD_RETRIES=0 JOBS_TIMEOUT=10
  export JOBS_SETTINGS_CACHE_S=0 FLOW_AGENT_NOW="$NOW" ETC_HARNESS_ENV="$T/no-etc" GH_ETAG=0
  # bin/fleet-conf.sh reads /root/harness/fleet.conf before its own tree: pin the scratch one.
  export FLEET_CONF="$H0/fleet.conf"
}
iso_ago() { date -u -d "@$((NOW - $1 * 60))" '+%Y-%m-%dT%H:%M:%SZ'; }
SQL() { ffw_sql "$@" | jq -r '.rows'; }
setrow() { ffw_sql "INSERT INTO settings (key,value,note,actor,updated_at) VALUES (?,?,'fixture','fixture',?) ON CONFLICT(key) DO UPDATE SET value=excluded.value" "$1" "$2" "$FFW_NOW_ISO" >/dev/null; }
proj() {
  printf '%s fixture-org/%s - - 0 fixture-box\n' "$1" "$1" >> "$H0/fleet.conf"
  printf 'run-build.sh %s <issue-number> FX-<issue-number>\n' "$1" > "$H0/prompts/$1.md"
  mkdir -p "$T/ffw-gh/$1"; echo '[]' > "$T/ffw-gh/$1/issues.1.json"
}
inapp() {
  local up; up=$(printf '%s' "$1" | tr 'a-z-' 'A-Z_')
  printf '%s fixture-org/%s https://board.example /x 0 fixture-box\n' "$1" "$1" >> "$H0/fleet.conf"
  mkdir -p "$T/ffw-gh/$1"
  printf '%s_API_BASE=%s\n%s_INTERNAL_API_TOKEN=tok-fixture-%s\n' "$up" "$FFW_BRW_BASE" "$up" "$1" > "$H0/env/$1.env"
}
issues() {
  jq -nc --arg at "$(iso_ago 60)" --arg r "$1" '[$ARGS.positional[] | {number: tonumber, title: ("ticket " + .),
      html_url: ("https://github.example/" + $r + "/issues/" + .), state: "open", updated_at: $at, created_at: $at}]' \
    --args "${@:2}" > "$T/ffw-gh/$1/issues.1.json"
}
run_lane() { local h="$1"; shift; HARNESS="$h" bash "$h/bin/flow-agent.sh" "$@"; }
summary() { grep -E " tick $2 mode=" "$1/logs/flow-agent.log" 2>/dev/null | tail -1; }
actline() { grep -E " act $2 $3 " "$1/logs/flow-agent.log" 2>/dev/null | tail -1; }
actions_of() { SQL "SELECT ticket_key, code, action, outcome, detail, after_state, decision_key, episode FROM flow_actions WHERE project=? ORDER BY id" "$1"; }
lib() {
  local h="$1"; shift
  HARNESS="$h" H="$h" bash -c '
    . "$H/bin/jobs-client.sh" >/dev/null 2>&1
    for f in gh-rest gh-rest-list tracker preplan-lib board-creds jobs/flow-agent flow-agent/collect flow-agent/cause flow-agent/trigger flow-agent/gates flow-agent/diagnose flow-agent/act; do
      . "$H/bin/lib/$f.sh" 2>/dev/null
    done
    __c="$1"; shift; eval "$__c"' _ "$@"
}
clone() { cp -a "$H0" "$T/$1" && printf '%s\n' "$T/$1"; }
# causes <h> <p> — "<KEY> <code>" per record of one real flow_collect + flow_cause.
causes() {
  lib "$1" 'flow_collect "$1" > "$HARNESS/causes.$1.jsonl" || echo "collect-rc=$? $FA_COLLECT_WHY"; while IFS= read -r l; do printf "%s %s\n" "$(jq -r .key <<<"$l")" "$(flow_cause <<<"$l")"; done < "$HARNESS/causes.$1.jsonl"' "$2"
}
code_of() { awk -v k="$1" '$1 == k {print $2}' <<<"$2"; }
fas_end() {
  eq "B1 no network call outside 127.0.0.1" "$(cat "$T/ffw-net.log")" ""
  eq "B1 no model call" "$(cat "$T/ffw-model.log")" ""
  eq "B1 the fake gh saw no write (POST/PATCH/PUT/DELETE)" "$(grep -cE -- '-X (POST|PATCH|PUT|DELETE)' "$T/ffw-gh.log")" 0
  echo "$1: $PASS passed, $FAIL failed"
  [ "$FAIL" -eq 0 ]
}
