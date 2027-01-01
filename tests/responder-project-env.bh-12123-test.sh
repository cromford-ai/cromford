#!/bin/bash
# tests/responder-project-env.bh-12123-test.sh — BH-12123: the watchdog responder's
# two tooled sessions (the act call, and the legacy call behind
# flags/responder-prefetch-off) get the project's board variables from
# env/<project>.env. The decision call has no tools and does not get them.
# hub-load: drives the real responder; bin/agent-call.sh is a stub that records its environment
#
# Runs the real bin/watchdog-responder.sh for one project. Stubs: agent-call.sh
# (the paid session), gh-token.sh (the App token mint), gh and curl (no network).
# A failure line prints variable NAMES, never values.
#
#   A1-A3  act call: own token, no other project's token, App GH_TOKEN, lane
#          settings intact although the project file sets them
#   L1-L2  the same for the legacy call
#   D1     the decision call has no project token
#   P1-P2  all three tooled prompts say the variables are set and name no env file
#   N      the decision table: which name is given and which is not
#   X1-X4  no file, a file that exits, an unset name in the file, rc passthrough
#   S1     the log line has names and no value
#
# Run from anywhere: HARNESS_TEST_SANDBOX=1 bash tests/responder-project-env.bh-12123-test.sh
set -uo pipefail
# shellcheck source=tests/lib/scratch.sh
. "$(dirname "$0")/lib/scratch.sh" || exit 1
SRC=$(cd "$(dirname "$0")/.." && pwd)
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); }
bad() { FAIL=$((FAIL+1)); echo "FAIL: $1"; }
command -v flock >/dev/null || { echo "flock missing — skipping"; exit 0; }
command -v jq >/dev/null || { echo "jq missing — skipping"; exit 0; }

# Nothing the box itself has loaded may answer for the fixture.
unset HARNESS_ENV_DIR ETC_HARNESS_ENV RUNNER_TRIAGE CLAUDE_CODE_OAUTH_TOKEN MIGRATION_TOKEN QA_CLERK_SECRET_KEY \
  JIRA_BASE JIRA_SITE JIRA_EMAIL JIRA_API_TOKEN CONFLUENCE_BASE CONFLUENCE_API_TOKEN PROJECT_2_DATABASE_URL \
  BOARD_SELF_ACTORS GH_APP_API_BASE LOCKS_ADMIN_TOKEN

H="$T/h"
mkdir -p "$H/bin" "$H/logs" "$H/locks" "$H/state/responder" "$H/state/watchdog-responder/projfix-a" \
  "$H/env" "$H/flags" "$T/tmp" "$T/stub" "$T/rec"
for L in bin/watchdog-responder.sh bin/fleet-conf.sh; do
  ( cd "$SRC" && scratch_install_closure "$L" "$H" ) >/dev/null || { echo "setup: could not install $L"; exit 1; }
done
. "$SRC/tests/lib/model-route-stub.sh" || exit 1; model_routes_fixture "$H" || exit 1
export HARNESS="$H" FLEET_CONF="$H/fleet.conf" TMPDIR="$T/tmp" JOBS_URL="" GH_TOKEN="tok-fixture-default"
# A MISSING item goes to the model, not to the scripted remedy.
export RESPONDER_FIX_EVIDENCE_MISSING=model
cat > "$H/fleet.conf" <<'EOF'
projfix-a o/projfix-a - - 2 box-a 192.0.2.1
projfix-b o/projfix-b - - 2 box-b 192.0.2.2
EOF
printf '# fixture: no real App key\n' > "$H/env/github-app.env"
printf '#!/bin/bash\nprintf "ghs_fixture_%%s" "$(printf "%%s" "$1" | tr / _)"\n' > "$H/bin/gh-token.sh"
printf '#!/bin/bash\nexit 1\n' > "$T/stub/gh"
printf '#!/bin/bash\nexit 7\n' > "$T/stub/curl"
# args: triage responder <model> <timeout> <out> <prompt>
cat > "$H/bin/agent-call.sh" <<'EOF'
#!/bin/bash
case "$5" in *responder-decide.*) kind=decide ;; *) kind=run ;; esac
env -0 > "$RECDIR/$kind.env"
printf '%s' "$6" > "$RECDIR/$kind.prompt"
if [ "$kind" = decide ]; then printf '%s\n' "${STUB_DECISION:-}" > "$5"; exit 0; fi
: > "$5"
exit "${STUB_AC_RC:-0}"
EOF
chmod +x "$H/bin/"*.sh "$T/stub/"*
export PATH="$T/stub:$PATH"

ACT='DECISION: projfix-a:PFA-1 :: c :: act :: turn is ours'
SNAP='{"projfix-a":{"tickets":[{"key":"PFA-1","status":"todo","waitingOn":"team","hours":30,"title":"alpha stuck"}]}}'
printf '%s\n' "$SNAP" > "$H/state/stale-owed.json"
printf 'PFB_INTERNAL_API_TOKEN=tok-fixture-b\nPFB_API_BASE=https://b.fixture.invalid\n' > "$H/env/projfix-b.env"
printf 'JOBS_URL=\nGH_TOKEN=tok-fixture-env\n' > "$H/env/global.env"

# go <record> [VAR=VAL ...] — one projfix-a pass, recorded under $T/rec/<record>.
go() {
  local r="$1"; shift
  mkdir -p "$T/rec/$r"
  jq -nc --argjson s "$SNAP" '{ts:0, snap:$s}' > "$H/state/watchdog-responder/projfix-a/stale-history.json"
  echo '{}' > "$H/state/responder/handled.json"
  : > "$H/logs/responder.log"
  env RECDIR="$T/rec/$r" "$@" bash "$H/bin/watchdog-responder.sh" projfix-a > "$T/rec/$r/stdout" 2>&1
  RC=$?
  cp "$H/logs/responder.log" "$T/rec/$r/log"
}
# val <record> <kind> <NAME> — prints the recorded value; rc 1 = the name is absent.
val() {
  local kv
  while IFS= read -r -d '' kv; do
    [ "${kv%%=*}" = "$3" ] && { printf '%s' "${kv#*=}"; return 0; }
  done < "$T/rec/$1/$2.env" 2>/dev/null
  return 1
}
is()   { local v; v=$(val "$2" "$3" "$4") && [ "$v" = "$5" ] && ok || bad "$1: $4 is absent or has another value in the $3 call"; }
# A record that does not exist is a failure, never "absent".
gone() { [ -s "$T/rec/$2/$3.env" ] || { bad "$1: the $3 call did not run"; return; }
         val "$2" "$3" "$4" >/dev/null && bad "$1: $4 must not be in the $3 call" || ok; }
stamped() { jq -r 'keys | join(",")' "$H/state/responder/handled.json"; }
given() { grep 'board variables given to the tooled session: ' "$T/rec/$1/log"; }

# ---------- the project file with every row of the decision table -------------
cat > "$H/env/projfix-a.env" <<'EOF'
# board access
export PFA_INTERNAL_API_TOKEN="tok fixture a="
PFA_INTERNAL_API_TOKEN_OLD=tok-fixture-old
PFA_API_BASE=https://a.fixture.invalid
PFA_APP_BASE=https://app-a.fixture.invalid
#PFX_INTERNAL_API_TOKEN=tok-fixture-commented
PFE_INTERNAL_API_TOKEN=
JIRA_BASE=https://jira.fixture.invalid
JIRA_SITE=https://site.fixture.invalid
JIRA_EMAIL=fixture@example.com
JIRA_API_TOKEN=tok-fixture-jira
CONFLUENCE_BASE=https://wiki.fixture.invalid
CONFLUENCE_API_TOKEN=tok-fixture-wiki
PROJECT_2_DATABASE_URL=postgres://fixture.invalid/db?x=1
BOARD_SELF_ACTORS='Build Fixture'
LOCKS_URL=https://locks.fixture.invalid
LOCKS_TOKEN=tok-fixture-locks
LOCKS_ADMIN_TOKEN=tok-fixture-locks-admin
GH_TOKEN=tok-fixture-project-gh
GH_APP_API_BASE=https://gh.fixture.invalid
CLAUDE_CODE_OAUTH_TOKEN=tok-fixture-oauth
AGENT_CALL_LANE=fixture-lane
RUNNER_TRIAGE=fixture-runner
MIGRATION_TOKEN=tok-fixture-migration
QA_CLERK_SECRET_KEY=tok-fixture-clerk
HARNESS=/nonexistent/fixture
H=/nonexistent/fixture
LOG=/nonexistent/fixture.log
PATH=/nonexistent/fixture
EOF

# ============================ the act call ====================================
go act STUB_DECISION="$ACT"
[ "$RC" = 0 ] && ok || bad "A1: the pass exits 0 (rc=$RC)"
is   A1 act run PFA_INTERNAL_API_TOKEN 'tok fixture a='
gone A1 act run PFB_INTERNAL_API_TOKEN
gone A1 act run PFB_API_BASE
is   A2 act run GH_TOKEN ghs_fixture_o_projfix-a
is   A3 act run AGENT_CALL_LANE watchdog-responder
is   A3 act run HARNESS "$H"
is   A3 act run PATH "$PATH"
gone A3 act run CLAUDE_CODE_OAUTH_TOKEN
grep -q 'responder act session rc=0' "$T/rec/act/log" && ok || bad "A3: the line after the call still goes to logs/responder.log"

# D1
gone D1 act decide PFA_INTERNAL_API_TOKEN
gone D1 act decide PFA_API_BASE
gone D1 act decide JIRA_API_TOKEN

# N — the decision table, on the act call.
while IFS='|' read -r n v; do is N act run "$n" "$v"; done <<'EOF'
PFA_API_BASE|https://a.fixture.invalid
PFA_APP_BASE|https://app-a.fixture.invalid
JIRA_BASE|https://jira.fixture.invalid
JIRA_SITE|https://site.fixture.invalid
JIRA_EMAIL|fixture@example.com
JIRA_API_TOKEN|tok-fixture-jira
CONFLUENCE_BASE|https://wiki.fixture.invalid
CONFLUENCE_API_TOKEN|tok-fixture-wiki
PROJECT_2_DATABASE_URL|postgres://fixture.invalid/db?x=1
BOARD_SELF_ACTORS|Build Fixture
LOCKS_URL|https://locks.fixture.invalid
LOCKS_TOKEN|tok-fixture-locks
EOF
for n in GH_APP_API_BASE RUNNER_TRIAGE MIGRATION_TOKEN QA_CLERK_SECRET_KEY LOCKS_ADMIN_TOKEN \
         PFA_INTERNAL_API_TOKEN_OLD PFX_INTERNAL_API_TOKEN PFE_INTERNAL_API_TOKEN; do
  gone N act run "$n"
done

# S1 — one line, the exact names, no value (every fixture value has "fixture" in it).
L=$(given act)
WANT='BOARD_SELF_ACTORS CONFLUENCE_API_TOKEN CONFLUENCE_BASE JIRA_API_TOKEN JIRA_BASE JIRA_EMAIL JIRA_SITE LOCKS_TOKEN LOCKS_URL PFA_API_BASE PFA_APP_BASE PFA_INTERNAL_API_TOKEN PROJECT_2_DATABASE_URL'
[ "${L#* responder project=projfix-a: board variables given to the tooled session: }" = "$WANT" ] && ok || bad "S1: the log line lists the given names"
[ -s "$T/rec/act/log" ] && ! grep -qi fixture "$T/rec/act/log" && ok || bad "S1: a fixture value is in logs/responder.log"

# The lane's own LOCKS_* stay; for a board name set in both, the project file wins.
printf 'JOBS_URL=\nGH_TOKEN=tok-fixture-env\nLOCKS_TOKEN=tok-fixture-lane-locks\nLOCKS_URL=https://lane-locks.fixture.invalid\nJIRA_API_TOKEN=tok-fixture-lane-jira\n' > "$H/env/global.env"
go lanelocks STUB_DECISION="$ACT"
is N lanelocks run LOCKS_TOKEN tok-fixture-lane-locks
is N lanelocks run LOCKS_URL https://lane-locks.fixture.invalid
is N lanelocks run JIRA_API_TOKEN tok-fixture-jira
printf 'JOBS_URL=\nGH_TOKEN=tok-fixture-env\n' > "$H/env/global.env"

# ============================ the legacy call =================================
: > "$H/flags/responder-prefetch-off"
go legacy
[ ! -e "$T/rec/legacy/decide.env" ] && ok || bad "L1: the legacy path makes no decision call"
is   L1 legacy run PFA_INTERNAL_API_TOKEN 'tok fixture a='
is   L1 legacy run PFA_API_BASE https://a.fixture.invalid
gone L1 legacy run PFB_INTERNAL_API_TOKEN
is   L2 legacy run GH_TOKEN ghs_fixture_o_projfix-a
is   L2 legacy run AGENT_CALL_LANE watchdog-responder
go legacy76 STUB_AC_RC=76
[ "$(stamped)" = "" ] && ok || bad "X4: a refused legacy call (rc 76) stamps nothing"
scratch_rm "$H/flags/responder-prefetch-off" || exit 1

# ============================ the prompts =====================================
go open          # the decision call answers nothing: the fail-open act prompt
grep -q 'there are no DECISION lines below' "$T/rec/open/run.prompt" && ok || bad "P2 setup: the fail-open act prompt ran"
is P2 open run PFA_INTERNAL_API_TOKEN 'tok fixture a='
for r in act open legacy; do
  P="$T/rec/$r/run.prompt"
  grep -qF 'already in your environment' "$P" && ok || bad "P1: the $r prompt says that the variables are set"
  grep -qF '/root/harness/prompts/<project>.md' "$P" && ok || bad "P1: the $r prompt names the access method file"
  [ -s "$P" ] && ! grep -qE '/env/[^ ]*\.env' "$P" && ok || bad "P2: the $r prompt names an env file"
done
grep -qF 'already in your environment' "$T/rec/act/decide.prompt" && bad "P1: the decision prompt must not say that it has variables" || ok

# ============================ exit paths ======================================
go rc76 STUB_DECISION="$ACT" STUB_AC_RC=76
[ "$(stamped)" = "" ] && ok || bad "X4: a refused act call (rc 76) stamps nothing"
go rc1 STUB_DECISION="$ACT" STUB_AC_RC=1
[ "$(stamped)" = projfix-a:PFA-1 ] && ok || bad "X4: a failed act call (rc 1) stamps the key"

printf 'PFA_INTERNAL_API_TOKEN=tok-fixture-a\nPFA_X="$FIXTURE_NEVER_SET/x"\nPFA_API_BASE=https://a.fixture.invalid\n' > "$H/env/projfix-a.env"
go unset STUB_DECISION="$ACT"
is X3 unset run PFA_INTERNAL_API_TOKEN tok-fixture-a
is X3 unset run PFA_API_BASE https://a.fixture.invalid

none() { # none <case> <record>
  gone "$1" "$2" run PFA_INTERNAL_API_TOKEN
  local l; l=$(given "$2")
  [ "${l##*: }" = none ] && ok || bad "$1: the log line says none"
  grep -q 'responder act session rc=0' "$T/rec/$2/log" && ok || bad "$1: the act call still runs"
}
printf 'PFA_INTERNAL_API_TOKEN=tok-fixture-a\nexit 3\n' > "$H/env/projfix-a.env"
go exits STUB_DECISION="$ACT"; none X2 exits
printf 'MIGRATION_TOKEN=tok-fixture-migration\n' > "$H/env/projfix-a.env"
go noboard STUB_DECISION="$ACT"; none X2 noboard
scratch_rm "$H/env/projfix-a.env" || exit 1
go nofile STUB_DECISION="$ACT"; none X1 nofile

echo "responder-project-env.bh-12123: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
