#!/bin/bash
# tests/lib/mr-red-fix.bh-9541.sh — the scratch harness of the 7 suites
# tests/staff-mr-red-fix*.bh-9541-test.sh (BH-9541). Sourced after
# tests/lib/scratch.sh, with REPO_DIR (the checkout), LANE_FILES (the scripts to
# install), FIX_PROMPT, FX0, PDBFX and FRAG set. Never executed.
#
# TEST-CHANGE (BH-9541): this setup was the first part of one suite file. It moved
# here when that file was split. Each suite sources it and so has its own scratch
# tree, server, database and origin: the suites share nothing and can run at the
# same time.
#
# What a case runs. bin/staff/mr-red.sh tick over real curl against one local
# server (tests/lib/mr-red-world.bh-9532.mjs: the REAL jobs worker on the composed
# schema); a dispatched row then runs its lane_runs row's own argv through the
# real bin/project-lane-run.sh, as a lane machine does (so every case carries the
# project that script appends). GitHub is a fake `gh` on PATH that
# answers from per-case fixture files and records every call, every write
# body, and `gh secret` argv and stdin apart. The pool agent is a fake
# $H/bin/agent-call.sh that runs a per-case edit script in its cwd and writes
# a report. Git is a local bare repo as `origin` of $REPOS_ROOT/cromford
# (a file path, 0 network). A curl wrapper records every URL; no case reaches
# a non-local host.
#
#   RESET <case>     an empty action table and the fixture dir of one case
#   pr, run, runs, joblog, branch, agent   the fixtures of one PR
#   tick, work_all   one hub tick; then the lane rows it made, each run once
#   row, rows, claims, nagent, pushes, writes   what came of it
#   cf_case, mech_case, red_pr   a whole case setup in one line
#   suite_end '<outcomes>'   the last line of each suite: exit-paths, net-budget,
#                    the lane rows' rc, the summary line and the exit code
SUITE=$(basename "$0" -test.sh)
# The jobs worker imports the git-ignored catalogs (BH-6452, BH-6540).
. "$REPO_DIR/tests/lib/worker-catalogs.sh" || exit 1
worker_catalogs "$REPO_DIR" || exit 1
SRV="$REPO_DIR/tests/lib/mr-red-world.bh-9532.mjs"
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); echo "  ok   $1"; }
bad() { FAIL=$((FAIL+1)); echo "  FAIL $1"; }
eq()  { [ "$2" = "$3" ] && ok "$1" || bad "$1: got '$2' want '$3'"; }
has() { grep -qF -- "$2" <<<"$3" && ok "$1" || bad "$1: no '$2' in: $3"; }
hasnt() { grep -qF -- "$2" <<<"$3" && bad "$1: '$2' found" || ok "$1"; }
command -v node >/dev/null 2>&1 && command -v jq >/dev/null 2>&1 && command -v curl >/dev/null 2>&1 \
  && command -v sha256sum >/dev/null 2>&1 && command -v flock >/dev/null 2>&1 && command -v git >/dev/null 2>&1 \
  || { echo "SKIP: node, jq, curl, sha256sum, flock or git missing"; exit 0; }
SLUG=example-org/cromford

# --- the scratch harness ---------------------------------------------------------
H="$T/h"
mkdir -p "$H/logs" "$H/locks" "$H/state" "$H/env" "$H/flags" "$H/prompts/staff" "$T/bin" "$T/tmp" "$T/fx" "$T/agents"
# LANE_FILES is each suite's list. bin/fleet-conf.sh is in it because hold_push reads the
# repo through it; without it every rewrite is refused.
for f in "${LANE_FILES[@]}"; do
  rel=${f#"$REPO_DIR"/}
  ( cd "$REPO_DIR" && scratch_install_closure "$rel" "$H" ) >/dev/null 2>&1 || bad "setup: could not install $rel"
done
chmod +x "$H"/bin/staff/*.sh "$H"/bin/staff/mr-red-collect.d/*.sh 2>/dev/null
[ -x "$H/bin/staff/mr-red.sh" ] && [ -s "$H/bin/lib/plan-diff-bind.sh" ] \
  || { echo "setup: the lane is not installed"; echo "$SUITE: $PASS passed, $((FAIL+1)) failed"; exit 1; }
[ -s "$H/bin/lib/mr-red-fix.sh" ] && ok "setup: bin/lib/mr-red-fix.sh is in the lane's closure" || bad "setup: bin/lib/mr-red-fix.sh is not in the lane's closure"
cp "$FIX_PROMPT" "$H/prompts/staff/mr-red-fix.md" 2>/dev/null || bad "setup: no prompts/staff/mr-red-fix.md"
printf 'cromford %s https://board.example /api/board 2 hub\n' "$SLUG" > "$H/fleet.conf"
printf '#!/bin/bash\nprintf "%%s\\n" "$*" >> "%s/alerts.txt"\nexit 0\n' "$T" > "$H/bin/lane-alert.sh"; chmod +x "$H/bin/lane-alert.sh"
printf '#!/bin/bash\nexit 0\n' > "$H/bin/beat.sh"; chmod +x "$H/bin/beat.sh"
printf 'FX_TOKEN=fixture-secret-value-9541\n' > "$H/env/fx.env"

# The fake gh. `api rate_limit` answers $GH_FX/rate_limit.json (else a healthy
# bucket). `api -i -X <M> <path>` (gh_rest) answers $GH_FX/<key>.status (a
# failure) or $GH_FX/<key>.json (200), else a GET is 404 and a write is 200
# with a default body (a new PR is #7001, a new issue #7002). <key> is the path
# with every non-alphanumeric byte as `_`, and `<METHOD>_` before it for a
# write. `api <path>` without -i (a job log) prints $GH_FX/<key>.txt or exits 1.
# Every write appends `<METHOD> <path><TAB><body>` to $GH_WRITES.
# `secret ...` appends argv to $GH_SECRET_ARGV and stdin to $GH_SECRET_STDIN.
cat > "$T/bin/gh" <<'STUB'
#!/bin/bash
printf '%s\n' "$*" >> "$GH_CALLS"
case "$1" in auth) echo tok-fixture-gh; exit 0 ;; esac
if [ "$1" = secret ]; then printf '%s\n' "${GH_TOKEN:-}" >> "$GH_SECRET_TOK"; printf '%s\n' "$*" >> "$GH_SECRET_ARGV"; cat >> "$GH_SECRET_STDIN"; printf '\n' >> "$GH_SECRET_STDIN"; exit 0; fi
if [ "$1 ${2:-}" = "api rate_limit" ]; then
  if [ -f "$GH_FX/rate_limit.json" ]; then cat "$GH_FX/rate_limit.json"
  else echo '{"resources":{"core":{"limit":5000,"remaining":4900,"reset":1893456000},"graphql":{"limit":5000,"remaining":4900,"reset":1893456000}}}'; fi
  exit 0
fi
inc=0; m=GET; p=""; input=""; fields=""
args=("$@")
for ((i = 0; i < ${#args[@]}; i++)); do
  case "${args[$i]}" in
    -i) inc=1 ;;
    -X) m=${args[$((i + 1))]} ;;
    --input) input=${args[$((i + 1))]} ;;
    -f|-F) v=${args[$((i + 1))]}
           case "$v" in *=@*) fields+="${v%%=@*}=$(tr '\n' ' ' < "${v#*=@}") " ;; *) fields+="$v " ;; esac ;;
    repos/*|search/*) p=${args[$i]} ;;
  esac
done
k=$(printf '%s' "$p" | tr -c 'A-Za-z0-9' '_')
[ "$m" = GET ] || k="${m}_$k"
if [ "$m" != GET ]; then
  { printf '%s %s\t' "$m" "$p"; if [ -n "$input" ]; then jq -c . "$input" 2>/dev/null || tr '\n' ' ' < "$input"; else printf '%s' "$fields"; fi; printf '\n'; } >> "$GH_WRITES"
fi
if [ "$inc" = 0 ]; then
  [ -f "$GH_FX/$k.txt" ] && { cat "$GH_FX/$k.txt"; exit 0; }
  echo "gh: Not Found (HTTP 404)" >&2; exit 1
fi
if [ -f "$GH_FX/$k.status" ]; then printf 'HTTP/1.1 %s Fixture\r\n\r\n{"message":"fixture failure"}' "$(cat "$GH_FX/$k.status")"; exit 1; fi
if [ -f "$GH_FX/$k.json" ]; then printf 'HTTP/1.1 200 OK\r\n\r\n'; cat "$GH_FX/$k.json"; exit 0; fi
if [ "$m" = GET ]; then printf 'HTTP/1.1 404 Not Found\r\n\r\n{"message":"Not Found"}'; exit 1; fi
r=${p#repos/}; r=${r%%/pulls*}; r=${r%%/issues*}
case "$m $p" in
  "POST "*/pulls) printf 'HTTP/1.1 201 Created\r\n\r\n{"number":7001,"html_url":"https://github.com/%s/pull/7001"}' "$r" ;;
  "POST "*/issues) printf 'HTTP/1.1 201 Created\r\n\r\n{"number":7002,"html_url":"https://github.com/%s/issues/7002"}' "$r" ;;
  *) printf 'HTTP/1.1 200 OK\r\n\r\n{"ok":true}' ;;
esac
exit 0
STUB
# The fake agent-call: one line per call (stage, project, model, fp, cwd, cost lane);
# $FXAGENT (a script) runs in the cwd with the outfile as $1; rc $FXAGENT_RC.
cat > "$H/bin/agent-call.sh" <<'STUB'
#!/bin/bash
printf '%s\t%s\t%s\t%s\t%s\t%s\n' "$1" "$2" "$3" "${AGENT_CALL_FP:-}" "$PWD" "${AGENT_CALL_LANE:-}" >> "$AGENT_CALLS"
cp "${6#@}" "$AGENT_PROMPT_COPY" 2>/dev/null
if [ -n "${FXAGENT:-}" ]; then bash "$FXAGENT" "$5"; fi
exit "${FXAGENT_RC:-0}"
STUB
# The curl wrapper: every URL to $CURL_LOG, every non-local one to $NET_LOG.
# FX_LOOPGET_FAIL=1 sends the loop check's read (?repo=&target=&lever=) to a
# path the worker does not have, so that read fails (404) and nothing else does.
# FX_HISTGET_FAIL=1 (or the file $T/hist-fail) does the same to the reads of one
# item's rows, FX_TICKGET_FAIL=1 to the main-ticket lookup, FX_STALEGET_FAIL=1 to
# the reads by state (the stale rule), FX_ROUNDS_FAIL=1 to the resolver's fix rounds.
REAL_CURL=$(command -v curl)
cat > "$T/bin/curl" <<STUB
#!/bin/bash
a=()
for x in "\$@"; do
  case "\$x" in
    http://127.0.0.1:*/api/mr-red/actions\?repo=*\&target=*\&lever=*)
      printf '%s\n' "\$x" >> "\$CURL_LOG"
      [ "\${FX_LOOPGET_FAIL:-0}" = 1 ] && x="\${x%%/api/*}/api/mr-red/fixture-no-such-route" ;;
    http://127.0.0.1:*/api/mr-red/actions\?*)
      printf '%s\n' "\$x" >> "\$CURL_LOG"; no=0
      case "\$x" in
        *\?fingerprint=*\&target=*) { [ "\${FX_HISTGET_FAIL:-0}" = 1 ] || [ -e "$T/hist-fail" ]; } && no=1 ;;
        *\?lever=codefix\&state=done*) [ "\${FX_TICKGET_FAIL:-0}" = 1 ] && no=1 ;;
        *\?state=dispatched*|*\?state=started*) [ "\${FX_STALEGET_FAIL:-0}" = 1 ] && no=1 ;;
      esac
      [ "\$no" = 1 ] && x="\${x%%/api/*}/api/mr-red/fixture-no-such-route" ;;
    http://127.0.0.1:*/api/fix-rounds\?*)
      printf '%s\n' "\$x" >> "\$CURL_LOG"
      [ "\${FX_ROUNDS_FAIL:-0}" = 1 ] && x="\${x%%/api/*}/api/mr-red/fixture-no-such-route" ;;
    http://127.0.0.1:*) printf '%s\n' "\$x" >> "\$CURL_LOG" ;;
    http://*|https://*) printf '%s\n' "\$x" >> "\$CURL_LOG"; printf '%s\n' "\$x" >> "\$NET_LOG" ;;
  esac
  a+=("\$x")
done
exec "$REAL_CURL" "\${a[@]}"
STUB
chmod +x "$T/bin/gh" "$T/bin/curl" "$H/bin/agent-call.sh"
: > "$T/net.log"

export HARNESS="$H" FLEET_CONF="$H/fleet.conf" HARNESS_TEST_SANDBOX=1 HARNESS_SECRET=fixture-harness-secret
export JOBS_SETTINGS_CACHE_S=0 JOBS_RETRIES=0 JOBS_OVERLOAD_RETRIES=0 JOBS_ALERT=0 BOX_NAME=hub JOBS_BOX=hub
export LANE_GATE_DISABLE=1 GH_ETAG=0 TMPDIR="$T/tmp" PATH="$T/bin:$PATH" REPOS_ROOT="$T/repos"
export GH_CALLS="$T/gh-calls.txt" GH_WRITES="$T/gh-writes.txt" GH_SECRET_ARGV="$T/gh-secret-argv.txt" GH_SECRET_STDIN="$T/gh-secret-stdin.txt" GH_SECRET_TOK="$T/gh-secret-tok.txt"
export CURL_LOG="$T/curl.log" NET_LOG="$T/net.log" AGENT_CALLS="$T/agent-calls.txt" AGENT_PROMPT_COPY="$T/agent-prompt.md"
export GIT_AUTHOR_NAME=fixture GIT_AUTHOR_EMAIL=fixture@example.invalid GIT_COMMITTER_NAME=fixture GIT_COMMITTER_EMAIL=fixture@example.invalid
# After a commit git starts a detached `maintenance run --auto`, which makes
# .git/objects/maintenance.lock. That can be in the middle of the scratch_rm of the
# same clone, and the next branch() then has no clone. So it is off in every clone here.
printf '[include]\n\tpath = %s\n[gc]\n\tauto = 0\n[maintenance]\n\tauto = false\n' "${GIT_CONFIG_GLOBAL:-${HOME:-/root}/.gitconfig}" > "$T/gitconfig"
export GIT_CONFIG_GLOBAL="$T/gitconfig"
unset STAFF_ENABLED MRR_TICK MRR_NOW GH_TOKEN FXAGENT FXAGENT_RC FX_LOOPGET_FAIL

PIDS=()
stop_all() { local p; for p in "${PIDS[@]}"; do kill "$p" 2>/dev/null; done; }
trap 'stop_all; __scratch_exit_trap' EXIT
# srv_start — a fresh jobs worker on a fresh database, one per file. The server exits
# by itself after 900 s, the most the merge queue gives a file.
srv_start() {
  : > "$T/w.log"; : > "$T/w.port"
  node "$SRV" "$T/w.log" > "$T/w.port" 2> "$T/w.err" &
  SPID=$!; PIDS+=("$SPID")
  for _ in $(seq 1 200); do [ -s "$T/w.port" ] && break; kill -0 "$SPID" 2>/dev/null || break; sleep 0.05; done # soak-ok: a poll that stops when the port file is written
  PORT=$(head -1 "$T/w.port")
  if [ -z "$PORT" ]; then
    wait "$SPID"; [ "$?" = 3 ] && { echo "SKIP: node:sqlite unavailable in this runtime"; exit 0; }
    echo "setup: server did not start: $(cat "$T/w.err")"; exit 1
  fi
  export JOBS_URL="http://127.0.0.1:$PORT"
}
srv_start
jsql() { "$REAL_CURL" -sS -X POST "$JOBS_URL/__sql" --data-binary "$1" >/dev/null; }
jget() { "$REAL_CURL" -sS -X POST "$JOBS_URL/__get" --data-binary "$1"; }
setk() { jsql "INSERT OR REPLACE INTO settings (key,value,note,actor,updated_at) VALUES ('$1','$2','t','test','2026-11-28T00:00:00Z')"; }
NOW0=$(date -u -d 2026-11-28T12:00:00Z +%s)
iso() { date -u -d "@$1" +%FT%TZ; }
fxkey() { printf '%s' "$1" | tr -c 'A-Za-z0-9' '_'; }

# --- the fixture origin ---------------------------------------------------------------
GITO="$T/origin.git"
git init -q --bare "$GITO" && git -C "$GITO" symbolic-ref HEAD refs/heads/main
git clone -q "$GITO" "$T/seed" 2>/dev/null
(
  cd "$T/seed" && git checkout -q -b main
  mkdir -p bin tests catalog/state-paths.d catalog/ci-batch-escalate.d catalog/lanes.d rules/topics
  printf '#!/bin/bash\necho hello\n' > bin/fx.sh
  printf '#!/bin/bash\nD=$(cd "$(dirname "$0")/.." && pwd)\nout=$(bash "$D/bin/fx.sh")\n[ "$out" = "hello" ] || { echo "FAIL tests/fx.sh: got $out"; exit 1; } # eq greeting\necho "ok fx"\n' > tests/fx.sh
  printf '#!/bin/bash\necho bad\n' > bin/fxm.sh
  printf '#!/bin/bash\nD=$(cd "$(dirname "$0")/.." && pwd)\n[ "$(bash "$D/bin/fxm.sh")" = ok ] || { echo "FAIL tests/fxmain.sh"; exit 1; }\n' > tests/fxmain.sh
  printf '#!/bin/bash\n[ "${HARNESS_TEST_SANDBOX:-}" = 1 ] || { echo "scratch.sh: refusing to run as root next to live harness /fixture (set HARNESS_TEST_SANDBOX=1 to override)" >&2; exit 1; }\necho "ok inner"\n' > tests/fxinner.sh
  printf '#!/bin/bash\ngrep -q "FX_VAR.*# lint-ok: var" bin/fxv.sh || { echo "FAIL tests/fxlint.sh"; exit 1; }\n' > tests/fxlint.sh
  # Stand-ins named like the four real lint suites: each passes once its row exists.
  printf '#!/bin/bash\ngrep -qs %s catalog/state-paths.d/*.json || { echo "UNCLASSIFIED state/fx-cache (bin/fx.sh)"; exit 1; }\n' "'\"path\":\"fx-cache\"'" > tests/pool-state-paths.bh-7431-test.sh
  printf '#!/bin/bash\ngrep -qsP "^docs/fx\\\\.md\\\\tspa\\\\t" catalog/ci-batch-escalate.d/*.tsv || exit 1\n' > tests/ci-plan-spa-worker.bh-4969-test.sh
  printf '#!/bin/bash\njq -e %s catalog/prompt-markers.json >/dev/null || exit 1\n' "'.rules | index(\"## Fx heading (BH-9541)\") != null'" > tests/rules-fewest-tickets.bh-8739-test.sh
  printf '#!/bin/bash\njq -e %s catalog/lanes.d/fx-lane.knobs.d/FX_KNOB.json >/dev/null 2>&1 || exit 1\n' "'.default == 7 and .type == \"int\" and .read_in == \"bin/fx-lane.sh\"'" > tests/lanes-registry-test.sh
  printf '{\n  "rules": [\n    "## Iron guardrails (this machine)",\n    "## CodeGraph"\n  ],\n  "plan": [\n    "## Files to touch"\n  ]\n}\n' > catalog/prompt-markers.json
  printf '{"id": "fx-lane", "script": "bin/fx-lane.sh"}\n' > catalog/lanes.d/fx-lane.json
  printf '#!/bin/bash\nN=${FX_KNOB:-7}\necho "$N"\n' > bin/fx-lane.sh
  printf '[\n    {"path": "logs", "class": "box-local", "authority": "fixture", "note": "fixture"}\n]\n' > catalog/state-paths.d/0001-fixture.json
  printf '# Topic\n\n## Iron guardrails (this machine)\n' > rules/topics/01-fixture.md
  git add -A && git commit -q -m "fixture main" && git push -q origin main
) || { echo "setup: fixture origin"; exit 1; }
# The same origin as a lane machine sees it: <url base>/<slug>.git, with partial
# clones on. With LANE_RUN_WARM_URL_BASE set no GitHub token is read.
git -C "$GITO" config uploadpack.allowFilter true; git -C "$GITO" config uploadpack.allowAnySHA1InWant true
mkdir -p "$T/gh/${SLUG%/*}" && ln -s "$GITO" "$T/gh/$SLUG.git"
export LANE_RUN_WARM_URL_BASE="file://$T/gh"
mkdir -p "$REPOS_ROOT" && git clone -q "$GITO" "$REPOS_ROOT/cromford" 2>/dev/null || { echo "setup: clone"; exit 1; }

# branch <name> <cmd...> — a branch from origin/${FX_FROM:-main} with <cmd> run in it; prints its sha.
branch() {
  local b=$1; shift
  scratch_rm "$T/w"
  git clone -q "$GITO" "$T/w" 2>/dev/null || return 1
  ( export FX_FIXTURE_PUSH=1; cd "$T/w" && git checkout -q -b "$b" "origin/${FX_FROM:-main}" && "$@" && git add -A \
    && { git diff --cached --quiet || git commit -q -m "fixture $b"; } \
    && { [ "$(git rev-parse HEAD)" != "$(git rev-parse "origin/${FX_FROM:-main}")" ] || git commit -q --allow-empty -m "fixture $b"; } \
    && git push -q origin "$b" ) >/dev/null 2>&1 || return 1
  git -C "$T/w" rev-parse HEAD
}
otip() { git --git-dir="$GITO" rev-parse "refs/heads/$1" 2>/dev/null; }
pushes() { grep -c . "$T/pushes.log"; }
# Every push the origin takes, one line, and an optional reject list.
mkdir -p "$GITO/hooks"
cat > "$GITO/hooks/pre-receive" <<STUB
#!/bin/bash
while read -r old new ref; do
  [ "\${FX_FIXTURE_PUSH:-}" = 1 ] && continue
  if [ -f "$T/reject-refs" ] && grep -qxF "\$ref" "$T/reject-refs"; then echo "fixture: \$ref is protected" >&2; exit 1; fi
  printf '%s %s %s\n' "\$old" "\$new" "\$ref" >> "$T/pushes.log"
done
STUB
chmod +x "$GITO/hooks/pre-receive"

# --- fixtures for one PR -----------------------------------------------------------------
SRCH="search/issues?q=repo:$SLUG+is:pr+is:open+review:approved&per_page=100&page="
fxw() { printf '%s' "$2" > "$GH_FX/$(fxkey "$1").json"; }
# no_children <branch> — the stacked-children read answers "none". A failed read
# makes hold_push refuse every rewrite, which would hide a wrong lease.
no_children() { fxw "repos/$SLUG/pulls?state=open&base=$(jq -rn --arg b "$1" '$b|@uri')&per_page=100" '[]'; }
# pr <n> <branch> <sha> [jq edit] — pulls/<n> and its line on search page 1
pr() {
  local n=$1 b=$2 sha=$3 ed=${4:-.}
  fxw "repos/$SLUG/pulls/$n" "$(jq -c --argjson n "$n" --arg b "$b" --arg s "$sha" \
    ".number = \$n | .head.sha = \$s | .head.ref = \$b | .html_url = \"https://github.com/$SLUG/pull/\(\$n)\" | $ed" "$FX0/pull.json")"
  printf '%s\n' "$n" >> "$GH_FX/.nums"
  fxw "${SRCH}1" "$(jq -Rsc 'split("\n") | map(select(. != "") | {number: tonumber, pull_request: {}}) | {total_count: length, items: .}' "$GH_FX/.nums")"
}
# run <job id> <name> [conclusion] [status] [started_at] — one check run JSON
run() {
  jq -c --argjson id "$1" --arg n "$2" --arg c "${3:-failure}" --arg s "${4:-completed}" --arg st "${5:-2026-11-28T11:00:00Z}" '
    .id = $id | .name = $n | .status = $s | .conclusion = (if $s == "completed" then $c else null end) | .started_at = $st
    | .details_url = "https://github.com/example-org/cromford/actions/runs/\($id + 500000)/job/\($id)" | .html_url = .details_url' "$FX0/check-run.json"
}
runs() { fxw "repos/$SLUG/commits/$1/check-runs?filter=latest&per_page=100&page=1" "$(jq -sc '{total_count: length, check_runs: .}' <<<"$2")"; }
joblog() { printf '%s\n' "$2" | sed 's/^/2026-11-28T11:00:00.0000000Z /' > "$GH_FX/$(fxkey "repos/$SLUG/actions/jobs/$1/logs").txt"; }
agent() { printf '%s\n' "$2" > "$T/agents/$1.sh"; export FXAGENT="$T/agents/$1.sh"; }

RESET() {
  export GH_FX="$T/fx/$1" GH_TOKEN="tok-fixture-$1"
  mkdir -p "$GH_FX"; : > "$GH_FX/.nums"
  jsql "DELETE FROM mr_red_actions; DELETE FROM staff_findings WHERE agent='mr-red'; DELETE FROM staff_finding_seen WHERE agent='mr-red';
        DELETE FROM lane_runs; DELETE FROM fix_round_jobs; UPDATE staff_agents SET status='active' WHERE name='mr-red';
        DELETE FROM settings WHERE key IN ('staff.mr-red.lint_exempt_markers','staff.mr-red.authority.secrets','staff.mr-red.authority.force_push','staff.mr-red.secret_sources')"
  # The seeded list names this repo's real checks; the fixtures have their own.
  setk staff.mr-red.required_checks '{}'
  setk staff.mr-red.level act; setk staff.mr-red.max_items_tick 50; setk staff.mr-red.tick_timeout_s 240
  rm -f "$H"/flags/* "$T/reject-refs" 2>/dev/null
  scratch_rm "$H/state/mr-red"
  # The drafts source reads no draft (another slice's class).
  printf '[]' > "$GH_FX/$(fxkey "repos/$SLUG/pulls?state=closed&sort=updated&direction=desc&per_page=100&page=1").json"
  : > "$H/logs/staff-mr-red.log"; : > "$GH_CALLS"; : > "$GH_WRITES"; : > "$CURL_LOG"; : > "$AGENT_CALLS"; : > "$T/pushes.log"
  : > "$T/w.log"; : > "$GH_SECRET_ARGV"; : > "$GH_SECRET_STDIN"; : > "$GH_SECRET_TOK"
  unset FXAGENT FXAGENT_RC FX_LOOPGET_FAIL
}
tick() { MRR_NOW="${TNOW:-$NOW0}" "$H/bin/staff/mr-red.sh" tick > "$T/run.out" 2>&1; RC=$?; }
# work_all — run every lane_runs row of lane mr-red not run yet, in id order, as
# bin/lane-run-worker.sh does: the row's own argv through project-lane-run.sh.
# WRC is the rc of the last one.
work_all() {
  local id p args a s0
  s0=$(states)
  while IFS=$'\t' read -r id p args; do
    [ -n "$id" ] || continue
    grep -qx "$id" "$T/ran.$GH_TOKEN" 2>/dev/null && continue
    printf '%s\n' "$id" >> "$T/ran.$GH_TOKEN"
    mapfile -t a < <(jq -r '.[]' <<<"$args")
    LANE_RUN_ID="$id" "$H/bin/project-lane-run.sh" mr-red "$p" 0 "$H/${a[0]}" "${a[@]:1}" >> "$T/work.out" 2>&1 </dev/null; WRC=$?
    [ "$WRC" = 0 ] || printf '%s rc=%s\n' "$GH_TOKEN" "$WRC" >> "$T/work-rc.txt"
    jsql "UPDATE lane_runs SET status='done' WHERE id=$id"
  done < <(jget "SELECT id, project, args_json FROM lane_runs WHERE lane='mr-red' ORDER BY id" | jq -r '.[] | "\(.id)\t\(.project)\t\(.args_json)"')
  jq -rn --argjson a "$s0" --argjson b "$(states)" '($a | map({(.k): .s}) | add // {}) as $o | $b[] | select($o[.k] != .s)
    | (if $o[.k] == null and .p == 1 then "dispatched" else empty end), .s' >> "$T/outcomes.txt"
}
# states — each action row but the spend claims: key, state, and whether it has a payload.
# work_all writes each state that a work run gave to a row to $T/outcomes.txt. A new row
# with a payload is a lever that the work itself dispatched. suite_end reads the file.
states() { jget "SELECT action_key AS k, state AS s, (json_extract(evidence_json, '\$.payload') IS NOT NULL) AS p FROM mr_red_actions WHERE approach NOT LIKE 'spend:%' ORDER BY id"; }
last() { tail -1 "$H/logs/staff-mr-red.log"; }
rows() { jget "SELECT action_key, fingerprint, repo, target, lever, approach, state, dry_run, red_check, evidence_json, verified_red_at, verified_green_at FROM mr_red_actions ORDER BY id"; }
# row <lever> [approach] — its newest row; a spend claim row only by its approach.
row() { rows | jq -c --arg l "$1" --arg a "${2:-}" '[.[] | select(.lever == $l and ($a != "" or (.approach | startswith("spend:") | not)) and ($a == "" or .approach == $a))] | last // {} | .evidence = ((.evidence_json // "{}") | fromjson)'; }
nrows() { jget "SELECT count(*) AS n FROM mr_red_actions" | jq -r '.[0].n'; }
# claims — the spend claim rows, oldest first, one `<approach> <state> <outcome> <rc>` line each.
claims() { rows | jq -r '.[] | select(.approach | startswith("spend:")) | (.evidence_json | fromjson) as $e | "\(.approach) \(.state) \($e.outcome // "-") \($e.rc // "-")"'; }
nagent() { grep -c . "$AGENT_CALLS"; }
writes() { grep -c -- "$1" "$GH_WRITES"; }
CHK='harness-ci / tests (shard 1)'
# A case branch is ticket/bh-<n>-r<RK> (the rebuild-ladder grammar of
# bin/lib/ticket-branch.sh), so its item carries ticket BH-<n>; RK keeps two
# cases on one <n> on two branches of the shared origin.
RK=1

# --- setups and case runners that more than one file uses -------------------------------------

# at4_setup — a plan that does not name bin/x.sh, which the branch adds.
at4_setup() {
  mkdir -p .harness/specs/BH-9901
  cp "$PDBFX/backtick-create.md" .harness/specs/BH-9901/plan.md
  printf '#!/bin/bash\necho y\n' > bin/y.sh; printf '#!/bin/bash\nbash bin/y.sh\n' > tests/y.sh; printf '#!/bin/bash\necho x\n' > bin/x.sh
}
# mech <case> <n> <branch-setup> <log> <want approach> [checks edit]
mech_case() {
  local c=$1 n=$2 setup=$3 log=$4 want=$5
  RESET "mech-$c"
  RK=$((RK + 1)); B="ticket/bh-$n-r$RK"; S=$(branch "$B" "$setup")
  pr "$n" "$B" "$S"; runs "$S" "$(run "${n}1" "$CHK")"; joblog "${n}1" "$log"
  tick
  eq "mechanical $c: approach" "$(row mechanical | jq -r .approach)" "$want"
  work_all
  M=$(row mechanical); NT=$(otip "$B")
}
noop() { :; }
sp_setup() { printf '#!/bin/bash\nmkdir -p state/fx-cache\n' > bin/fxc.sh; }
lv_setup() { printf '#!/bin/bash\necho "$FX_VAR"\n' > bin/fxv.sh; }
bug_setup() { printf '#!/bin/bash\necho helo\n' > bin/fx.sh; }
FIXER='printf "#!/bin/bash\necho hello\n" > bin/fx.sh
printf "Fixed.\n\n\`\`\`mr-red-report\n{\"kind\":\"product\",\"diagnosis\":\"bin/fx.sh misspelt the greeting.\",\"ran\":[\"tests/fx.sh\"],\"test_changes\":[]}\n\`\`\`\n" > "$1"'
cf_case() { # cf_case <case> <n> <setup> [jq edit of the PR]
  RESET "$1"
  RK=$((RK + 1)); B="ticket/bh-$2-r$RK"; S=$(branch "$B" "$3")
  pr "$2" "$B" "$S" "${4:-.}"; runs "$S" "$(run "${2}1" "$CHK")"; joblog "${2}1" "FAIL tests/fx.sh: got helo"
}
hi_setup() { printf '#!/bin/bash\necho hi\n' > bin/fx.sh; }
TESTER='sed -i "s/= \"hello\" ]/= \"hi\" ]/; 1a # TEST-CHANGE (BH-9905): the ticket asks for hi" tests/fx.sh
printf "\`\`\`mr-red-report\n{\"kind\":\"test-pins-ticket\",\"ticket_line\":\"greeting becomes '"'"'hi'"'"'\",\"diagnosis\":\"The test pins the old greeting.\",\"test_changes\":[{\"file\":\"tests/fx.sh\",\"before\":\"expects hello\",\"after\":\"expects hi\",\"why\":\"the ticket asks for hi\",\"loosened\":false}]}\n\`\`\`\n" > "$1"'
# $T/cw — a tree for the check runner; fixlib <cmd...> runs in a shell with the fix lib.
mkdir -p "$T/cw/tests"
printf '#!/bin/bash\nexit 1\n' > "$T/cw/tests/b.sh"
fixlib() { ( . "$H/bin/lib/mr-red-fix.sh"; "$@" ) }
# main_adds <file>... — main gets each file with its own text. The cases share one
# origin, so each case names its own files: a file main already has is no new
# commit and no conflict, and that is a failed setup, not a quiet no-op.
main_adds() { ( export FX_FIXTURE_PUSH=1; cd "$T/w" && git checkout -q main && git pull -q origin main && for f in "$@"; do echo main-side > "$f"; done && git add -A && git commit -q -m "main adds $*" && git push -q origin main ) >/dev/null 2>&1 || bad "setup: main did not get $*"; }
# lane_pay — the payload of the case's first lane row.
lane_pay() { jget "SELECT args_json FROM lane_runs WHERE lane='mr-red' ORDER BY id LIMIT 1" | jq -r '.[0].args_json | fromjson | .[2]'; }
# on_branch <branch> <cmd...> — one more commit on origin's <branch> (made from main when it is new).
on_branch() {
  local b=$1; shift
  scratch_rm "$T/wb"; git clone -q "$GITO" "$T/wb" 2>/dev/null || return 1
  ( export FX_FIXTURE_PUSH=1; cd "$T/wb" && { git checkout -q "$b" 2>/dev/null || git checkout -q -b "$b"; } && "$@" && git add -A \
    && git commit -q -m "fixture $b moves" && git push -q origin "$b" ) >/dev/null 2>&1 || bad "setup: on_branch $b"
}
put() { mkdir -p "$(dirname "$1")" && printf '%b' "$2" > "$1"; }
# nr_setup — tests/fx.sh cannot start; nr2_setup — it cannot start once bin/fx.sh is right.
nr_setup() { bug_setup; put tests/fx.sh '#!/bin/bash\nexit 127\n'; }
nr2_setup() { bug_setup; put tests/fx.sh '#!/bin/bash\n[ "$(bash bin/fx.sh)" = hello ] && exit 127\nexit 1\n'; }
# lrows <lever> — its rows oldest first, claim rows left out: `<approach> <state> <why>`, comma-joined.
lrows() { rows | jq -r --arg l "$1" '[.[] | select(.lever == $l and (.approach | startswith("spend:") | not)) | "\(.approach) \(.state) \(.evidence_json | fromjson | .why // "-")"] | join(", ")'; }
issues() { grep -c "^POST repos/$SLUG/issues	" "$GH_WRITES"; }
issue_body() { grep "^POST repos/$SLUG/issues	" "$GH_WRITES" | tail -1 | cut -f2 | jq -r .body; }
fpof() { printf '%s' "pr-red|$SLUG|#$1|$2|$3" | sha256sum | cut -d' ' -f1; }   # fpof <n> <check> <head>
keyof() { printf '%s' "$1|$2|$3|$4" | sha256sum | cut -d' ' -f1; }              # keyof <lever> <target> <fp> <approach>
RNOW=$(date -u +%s)   # the age of a row is worker time, so these cases seed against the real clock
# seedr <lever> <approach> <state> <evidence> <n> <fp> [check] [created epoch] [updated epoch] — one row with its real key.
seedr() {
  local c=${8:-$RNOW}
  jsql "INSERT INTO mr_red_actions (action_key, fingerprint, project, repo, target, lever, approach, red_check, state, evidence_json, created_at, updated_at)
        VALUES ('$(keyof "$1" "#$5" "$6" "$2")', '$6', 'cromford', '$SLUG', '#$5', '$1', '$2', '${7:-$CHK}', '$3', '$4', '$(iso "$c")', '$(iso "${9:-$c}")')"
}
# red_pr <case> <n> [log] — a red PR for hub-only cases: no git branch, the head is $S, the fingerprint $FP.
red_pr() {
  RESET "$1"; S=$(printf '%040x' "$2"); FP=$(fpof "$2" "$CHK" "$S")
  pr "$2" "ticket/bh-$2-r1" "$S"; runs "$S" "$(run "${2}1" "$CHK")"; joblog "${2}1" "${3:-FAIL tests/fx.sh: got helo}"
}
L_CF='FAIL tests/fx.sh: got helo'
L_PB='plan-diff-bind: changed-not-planned bin/x.sh .harness/specs/BH-9901/plan.md — x'
L_RR='##[error]The operation was canceled.'
SPN=tests/pool-state-paths.bh-7431-test.sh
mr_setup() { echo branch-side > docs-r1.txt; echo branch-side > docs-r2.txt; }
# add_pr <n> — one more red PR of the case, whose code fix has failed.
add_pr() { local s; s=$(printf '%040x' "$1"); pr "$1" "ticket/bh-$1-r1" "$s"; runs "$s" "$(run "${1}1" "$CHK")"; joblog "${1}1" "$L_CF"; seedr codefix codefix failed '{"why":"still-red"}' "$1" "$(fpof "$1" "$CHK" "$s")"; }
NOFIX='printf "# a comment\n" >> bin/fx.sh; printf "\`\`\`mr-red-report\n{\"kind\":\"product\"}\n\`\`\`\n" > "$1"'

# suite_end <outcomes> — the last line of each suite. <outcomes> is the sorted list of
# the states that the work runs of its cases gave to a row: a case that no longer
# reaches its outcome, or that reaches a new one, is red.
suite_end() {
  eq "exit-paths: the work outcomes of this file's cases" "$(LC_ALL=C sort -u "$T/outcomes.txt" | paste -sd' ')" "$1"
  eq "net-budget: 0 non-local URLs over the suite" "$(grep -c . "$NET_LOG")" 0
  eq "pool-path: every lane row of the suite ran its own argv with rc 0" "$(cat "$T/work-rc.txt" 2>/dev/null)" ""
  echo "$SUITE: $PASS passed, $FAIL failed"
  [ "$FAIL" = 0 ]
}
