#!/bin/bash
# tests/security-audit-clone-auth.bh-8841-test.sh — BH-8841: bin/security-audit.sh
# clones the target with a fresh credential, never the token embedded in the
# live checkout's origin url, and git never prompts.
#
#   C1  origin holds an expired embedded token; the token stub prints a fresh
#       one: the run passes step 1 (summary sha = the target sha), git saw the
#       url https://github.com/acme/target.git with no `@`, the fresh token's
#       Authorization header and GIT_TERMINAL_PROMPT=0; the token stub was
#       called once with --read acme/target
#   C2  no fixture token is in logs/security-audit.log, the launch log, any
#       summary.json or latest-summary.json, or the process list git saw; the
#       same holds when bin/security-audit-launch.sh starts the run
#   C3  no token: rc 4, failed_reason `no credential for acme/target`, stopped
#       failed, 0 claude calls, 0 target clones, the reason in the log;
#       --status reads the summary back
#   C4  a non-github url with userinfo: no token call, no `u:p@` in git's argv,
#       rc 4 `clone of <project> main failed`, 0 claude calls; a local path
#       clones as before with no token call
#   C5  sa_url_strip and sa_github_slug case tables
#   C6  sa_git_auth leaves the caller's GIT_CONFIG_* as it was; an inherited
#       GIT_CONFIG_COUNT=1 keeps index 0, the header goes to index 1
#
# 0 network calls: the stub git never forwards a remote clone, and every
# forwarded call runs with GIT_ALLOW_PROTOCOL=file.
# Run from anywhere: HARNESS_TEST_SANDBOX=1 bash tests/security-audit-clone-auth.bh-8841-test.sh
set -uo pipefail
. "$(dirname "$0")/lib/scratch.sh" || exit 1
. "$(dirname "$0")/lib/security-audit-fixture.sh" || exit 1
. "$(dirname "$0")/../bin/lib/security-audit.sh" || exit 1
REPO_DIR=$(cd "$(dirname "$0")/.." && pwd)
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); }
bad() { FAIL=$((FAIL+1)); echo "FAIL: $1"; }
for c in jq git base64 flock setsid timeout ps; do command -v "$c" >/dev/null 2>&1 || { echo "$c missing — skipping"; exit 0; }; done
exec </dev/null
REAL_GIT=$(command -v git)
ROOT="$T"
RID=$(od -An -N6 -tx1 /dev/urandom | tr -d ' \n')
EXPIRED="EXPIREDTOKEN-fixture-$RID"
FRESH="FRESHTOKEN-fixture-$RID"
SLUG=acme/target
ORIGIN="https://x-access-token:$EXPIRED@github.com/$SLUG.git"
WANT_HDR="Authorization: Basic $(printf 'x-access-token:%s' "$FRESH" | base64 -w 0)"
PJ="fixture-proj-$RID"

# Every process this suite started carries SA_T=<case dir> in its env: kill
# them before the scratch tree goes, a detached runner included.
kill_ours() {
  local p
  for p in /proc/[0-9]*; do
    [ "${p#/proc/}" = "$$" ] && continue
    { tr '\0' '\n' < "$p/environ"; } 2>/dev/null | grep -q "^SA_T=$ROOT/" && kill -KILL "${p#/proc/}" 2>/dev/null
  done
  return 0
}
trap 'kill_ours; __scratch_exit_trap' EXIT

# ── C5: the pure helpers ─────────────────────────────────────────────────────
us() { local got; got=$(sa_url_strip "$1" 2>/dev/null); [ "$got" = "$2" ] && ok || bad "C5 sa_url_strip '$1' -> '$got', want '$2'"; }
us "https://x-access-token:T@github.com/o/r.git" "https://github.com/o/r.git"
us "https://T@github.com/o/r" "https://github.com/o/r"
us "HTTP://u:p@host/x" "HTTP://host/x"
us "https://a@b:c@github.com/o/r" "https://github.com/o/r"
for u in https://github.com/o/r git@github.com:o/r.git /root/repos/x 'file:///tmp/a@b/r' https://github.com/o/r@v1; do
  us "$u" "$u"
done
gs() { local got; got=$(sa_github_slug "$1" 2>/dev/null); [ "$got" = "$2" ] && ok || bad "C5 sa_github_slug '$1' -> '$got', want '$2'"; }
gs https://github.com/o/r o/r
gs https://github.com/o/r.git o/r
gs https://GitHub.com/o/r/ o/r
gs https://github.com/my.org/r-1.git my.org/r-1
for u in https://github.com/o https://github.com/o/r/tree/main https://github.com.evil.io/o/r https://gitlab.com/o/r \
         git@github.com:o/r.git /root/repos/x https://github.com/o/.git http://github.com/o/r; do
  if sa_github_slug "$u" >/dev/null 2>&1; then bad "C5 sa_github_slug '$u' matched, want rc 1"; else ok; fi
done

# ── C6: sa_git_auth and the caller's env ─────────────────────────────────────
mkdir -p "$ROOT/envgit"
printf '#!/bin/bash\nenv | grep "^GIT_" | sort\necho "argv: $*"\n' > "$ROOT/envgit/git"
chmod +x "$ROOT/envgit/git"
unset GIT_CONFIG_COUNT GIT_CONFIG_KEY_0 GIT_CONFIG_VALUE_0 GIT_CONFIG_KEY_1 GIT_CONFIG_VALUE_1
E=$(PATH="$ROOT/envgit:$PATH" sa_git_auth "$FRESH" ls-remote x 2>/dev/null)
grep -qxF "GIT_CONFIG_KEY_0=http.extraHeader" <<<"$E" && grep -qxF "GIT_CONFIG_VALUE_0=$WANT_HDR" <<<"$E" \
  && grep -qxF GIT_CONFIG_COUNT=1 <<<"$E" && ok || bad "C6 the header is not GIT_CONFIG_*_0: $E"
grep -qxF GIT_TERMINAL_PROMPT=0 <<<"$E" && ok || bad "C6 no GIT_TERMINAL_PROMPT=0: $E"
grep -qxF 'argv: -c credential.helper= ls-remote x' <<<"$E" && ok || bad "C6 argv: $E"
grep -q "$FRESH" <<<"$(grep '^argv:' <<<"$E")" && bad "C6 the token is in argv" || ok
[ -z "${GIT_CONFIG_COUNT+x}${GIT_CONFIG_KEY_0+x}${GIT_CONFIG_VALUE_0+x}${GIT_TERMINAL_PROMPT+x}" ] && ok \
  || bad "C6 sa_git_auth changed the caller's env"
export GIT_CONFIG_COUNT=1 GIT_CONFIG_KEY_0=x.inherited GIT_CONFIG_VALUE_0=yes
E=$(PATH="$ROOT/envgit:$PATH" sa_git_auth "$FRESH" ls-remote x 2>/dev/null)
grep -qxF GIT_CONFIG_KEY_0=x.inherited <<<"$E" && grep -qxF GIT_CONFIG_KEY_1=http.extraHeader <<<"$E" \
  && grep -qxF "GIT_CONFIG_VALUE_1=$WANT_HDR" <<<"$E" && grep -qxF GIT_CONFIG_COUNT=2 <<<"$E" && ok \
  || bad "C6 inherited GIT_CONFIG_COUNT=1: $E"
[ "$GIT_CONFIG_COUNT" = 1 ] && [ -z "${GIT_CONFIG_KEY_1+x}" ] && ok || bad "C6 the caller's GIT_CONFIG_COUNT is now $GIT_CONFIG_COUNT"
E=$(PATH="$ROOT/envgit:$PATH" sa_git_auth "" ls-remote x 2>/dev/null)
grep -q http.extraHeader <<<"$E" && bad "C6 an empty token added a header: $E" || ok
unset GIT_CONFIG_COUNT GIT_CONFIG_KEY_0 GIT_CONFIG_VALUE_0

# ── the end-to-end fixture: a live checkout whose origin holds an expired token
setup_case() { # setup_case <name> <token the stub prints, "" for none>
  T="$ROOT/$1"; mkdir -p "$T"
  sa_fixture_setup "$PJ" || { echo "FAIL: fixture setup $1"; exit 1; }
  "$REAL_GIT" init -q -b main "$T/repos/$PJ" && "$REAL_GIT" -C "$T/repos/$PJ" remote add origin "$ORIGIN"
  printf '%s' "$2" > "$T/fresh-token"
  printf '#!/bin/bash\necho "$*" >> "$SA_T/token-calls"\ncat "$SA_T/fresh-token"\n' > "$T/gh-token"
  # git: a remote clone is logged and never reaches the network. A github clone
  # is refused unless the url has no `@` and git's config holds the fresh
  # token's header; then it clones the local target. Any other remote fails.
  mkdir -p "$T/gitbin"
  cat > "$T/gitbin/git" <<SH
#!/bin/bash
export GIT_ALLOW_PROTOCOL=file
args=("\$@"); i=0
while [ "\${args[i]:-}" = -c ]; do i=\$((i+2)); done
if [ "\${args[i]:-}" = clone ]; then
  url=""
  for a in "\$@"; do case "\$a" in *github.com*|*example.invalid*) url="\$a" ;; esac; done
  if [ -n "\$url" ]; then
    hdr=\$("$REAL_GIT" config --get-all http.extraHeader 2>/dev/null)
    h=\$("$REAL_GIT" "\${args[@]:0:i}" config --get credential.helper 2>/dev/null); hrc=\$?
    echo "argv: \$* prompt=\${GIT_TERMINAL_PROMPT:-unset} helper=[\$h]rc\$hrc" >> "\$SA_T/git-argv.log"
    printf '%s\n' "\$hdr" >> "\$SA_T/git-hdr.log"
    ps -eo args > "\$SA_T/ps-snapshot.txt" 2>/dev/null
    case "\$url" in *@*) echo "Authentication failed" >&2; exit 128 ;; esac
    case "\$url" in *github.com*) ;; *) echo "could not resolve host" >&2; exit 128 ;; esac
    grep -qxF "$WANT_HDR" <<<"\$hdr" || { echo "Authentication failed" >&2; exit 128; }
    exec "$REAL_GIT" clone -q --no-tags "$T/target" "\${@: -1}"
  fi
fi
exec "$REAL_GIT" "\$@"
SH
  chmod +x "$T/gh-token" "$T/gitbin/git"
}

run_case() { # run_case [SA_REPO_URL] — prints the runner's rc; output in the launch log
  ( export PATH="$T/gitbin:$T/fakebin:$PATH" HARNESS="$T" HOME="$T" SA_T="$T" SA_FIX="$SA_FIX" \
           SA_PROJECT="$PJ" SA_CONF="$T/sa.conf" SA_REPO_URL="${1:-}" SA_REPOS_DIR="$T/repos" \
           SA_GH_TOKEN_CMD="$T/gh-token" SA_POLL_S=1 SA_KILL_GRACE_S=5 \
           HARNESS_ENV_DIR="$T/env" ACCOUNT_ROUTING=0
    unset AGENT_CALL_TICKET AGENT_CALL_FP COST_KEY HARNESS_TICKET CLAUDE_CONFIG_DIR ACCOUNTS_DIR ACCOUNT_OWN_PROJECTS BUILD
    timeout 300 bash "$SA_REPO_DIR/bin/security-audit.sh" "$PJ" --out "$T/out" >> "$T/logs/security-audit-launch.log" 2>&1 )
  echo $?
}
nclones() { local n; n=$(grep -c '^argv:' "$T/git-argv.log" 2>/dev/null); echo "${n:-0}"; }
leaks() { # every file of the case that names a fixture token
  grep -rlE "$EXPIRED|$FRESH" "$T/logs" "$T/ps-snapshot.txt" 2>/dev/null
  find "$T/out" -name '*summary.json' -exec grep -lE "$EXPIRED|$FRESH" {} + 2>/dev/null
}

# ── C1/C2: an expired embedded token, a fresh token from the seam ───────────
setup_case c1 "$FRESH"
RC=$(run_case)
L="$T/out/$PJ/latest-summary.json"
[ "$RC" = 0 ] && ok || bad "C1 rc $RC, want 0: $(jq -r .failed_reason "$L" 2>/dev/null)"
[ "$(jq -r .sha "$L" 2>/dev/null)" = "$SA_TARGET_SHA" ] && ok \
  || bad "C1 summary sha '$(jq -r .sha "$L" 2>/dev/null)', want $SA_TARGET_SHA"
[ "$(nclones)" = 1 ] && ok || bad "C1 the stub git logged $(nclones) github clones, want 1"
grep -q "^argv: .* https://github.com/$SLUG.git " "$T/git-argv.log" 2>/dev/null && ok \
  || bad "C1 git did not see the stripped url: $(cat "$T/git-argv.log" 2>/dev/null)"
grep -q '@' <<<"$(grep '^argv:' "$T/git-argv.log" 2>/dev/null)" && bad "C1 git saw a url with userinfo: $(cat "$T/git-argv.log")" || ok
grep -qxF "$WANT_HDR" "$T/git-hdr.log" 2>/dev/null && ok || bad "C1 git did not see the fresh token's header"
grep -q ' prompt=0 ' "$T/git-argv.log" 2>/dev/null && ok || bad "C1 GIT_TERMINAL_PROMPT not 0: $(cat "$T/git-argv.log" 2>/dev/null)"
grep -q ' helper=\[\]rc0$' "$T/git-argv.log" 2>/dev/null && ok || bad "C1 credential.helper not empty: $(cat "$T/git-argv.log" 2>/dev/null)"
[ "$(cat "$T/token-calls" 2>/dev/null)" = "--read $SLUG" ] && ok || bad "C1 token calls '$(cat "$T/token-calls" 2>/dev/null)', want one '--read $SLUG'"
[ -s "$T/ps-snapshot.txt" ] && ok || bad "C2 positive control: no process snapshot"
LEAK=$(leaks); [ -z "$LEAK" ] && ok || bad "C2 a fixture token is in: $LEAK"

# C2 through the launcher: a real bin/security-audit-launch.sh start
setup_case c2 "$FRESH"
for s in bin/security-audit-launch.sh bin/security-audit.sh bin/security-audit-sandbox.sh bin/agent-call.sh \
         bin/transcript-cost.sh bin/jobs-client.sh bin/fleet-conf.sh bin/gh-token.sh; do
  scratch_install_closure "$s" "$T" >/dev/null 2>&1 || bad "C2 install $s"
done
mkdir -p "$T/prompts"; cp "$REPO_DIR/prompts/security-audit.md" "$T/prompts/"
printf '# fixture\n%s acme/target - - 1 hub\n' "$PJ" > "$T/fleet.conf"
LOUT=$(env -u AGENT_CALL_TICKET -u AGENT_CALL_FP -u COST_KEY -u HARNESS_TICKET -u CLAUDE_CONFIG_DIR \
      -u ACCOUNTS_DIR -u ACCOUNT_OWN_PROJECTS -u SA_REPO_URL \
      PATH="$T/gitbin:$T/fakebin:$PATH" HARNESS="$T" HOME="$T" SA_T="$T" SA_FIX="$SA_FIX" SA_PROJECT="$PJ" \
      SA_CONF="$T/sa.conf" SA_POLL_S=1 SA_KILL_GRACE_S=2 SA_GH_TOKEN_CMD="$T/gh-token" \
      HARNESS_ENV_DIR="$T/env" ACCOUNT_ROUTING=0 FLEET_CONF="$T/fleet.conf" SA_REPOS_DIR="$T/repos" \
      bash "$T/bin/security-audit-launch.sh" "$PJ" 2>&1)
[ "$(jq -r .result <<<"$LOUT" 2>/dev/null)" = started ] && ok || bad "C2 launcher: $LOUT"
L="$T/state/security-audit/$PJ/latest-summary.json"
i=0; while [ ! -f "$L" ] && [ "$i" -lt 300 ]; do sleep 1; i=$((i + 1)); done
i=0; while ! flock -n "$T/state/security-audit/.$PJ.lock" true 2>/dev/null && [ "$i" -lt 300 ]; do sleep 1; i=$((i + 1)); done
[ "$(jq -r .sha "$L" 2>/dev/null)" = "$SA_TARGET_SHA" ] && ok \
  || bad "C2 launched run sha '$(jq -r .sha "$L" 2>/dev/null)' ($(jq -r .failed_reason "$L" 2>/dev/null))"
[ -s "$T/logs/security-audit-launch.log" ] && [ "$(nclones)" -ge 1 ] && ok || bad "C2 positive control: no launch log or no clone"
LEAK=$(leaks; find "$T/state/security-audit" -name '*summary.json' -exec grep -lE "$EXPIRED|$FRESH" {} + 2>/dev/null)
[ -z "$LEAK" ] && ok || bad "C2 launched: a fixture token is in: $LEAK"

# ── C3: no credential, no clone, no spend ───────────────────────────────────
setup_case c3 ""
RC=$(run_case)
L="$T/out/$PJ/latest-summary.json"
[ "$RC" = 4 ] && ok || bad "C3 rc $RC, want 4"
[ "$(jq -r .failed_reason "$L" 2>/dev/null)" = "no credential for $SLUG" ] && ok \
  || bad "C3 failed_reason '$(jq -r .failed_reason "$L" 2>/dev/null)', want 'no credential for $SLUG'"
[ "$(jq -r .stopped "$L" 2>/dev/null)" = failed ] && ok || bad "C3 stopped '$(jq -r .stopped "$L" 2>/dev/null)'"
[ "$(sa_calls claude)" = 0 ] && ok || bad "C3 claude calls $(sa_calls claude), want 0"
[ "$(nclones)" = 0 ] && ok || bad "C3 a target clone ran with no credential: $(cat "$T/git-argv.log")"
grep -qF "no credential for $SLUG" "$T/logs/security-audit.log" 2>/dev/null && ok \
  || bad "C3 log line: $(cat "$T/logs/security-audit.log" 2>/dev/null)"
# --status reads $HARNESS/state/security-audit; point it at this case's --out
mkdir -p "$T/state/security-audit/$PJ"; cp "$L" "$T/state/security-audit/$PJ/latest-summary.json" 2>/dev/null
printf '# fixture\n%s acme/target - - 1 hub\n' "$PJ" > "$T/fleet.conf"
S=$(HARNESS="$T" FLEET_CONF="$T/fleet.conf" bash "$REPO_DIR/bin/security-audit-launch.sh" --status "$PJ" 2>/dev/null); SRC=$?
[ "$SRC" = 0 ] && [ "$(jq -r .stopped <<<"$S" 2>/dev/null)" = failed ] && ok || bad "C3 --status rc $SRC: $S"

# ── C4: a non-github url keeps its own auth, stripped; a local path as before
setup_case c4 "$FRESH"
RC=$(run_case "https://u:p@example.invalid/x.git")
L="$T/out/$PJ/latest-summary.json"
[ "$RC" = 4 ] && ok || bad "C4 rc $RC, want 4"
[ "$(jq -r .failed_reason "$L" 2>/dev/null)" = "clone of $PJ main failed" ] && ok \
  || bad "C4 failed_reason '$(jq -r .failed_reason "$L" 2>/dev/null)'"
[ ! -e "$T/token-calls" ] && ok || bad "C4 the token stub ran for a non-github url"
[ "$(nclones)" = 1 ] && grep -q ' https://example.invalid/x.git ' "$T/git-argv.log" && ok \
  || bad "C4 git did not see the stripped url: $(cat "$T/git-argv.log" 2>/dev/null)"
grep -q 'u:p@' "$T/git-argv.log" 2>/dev/null && bad "C4 git saw u:p@" || ok
[ "$(sa_calls claude)" = 0 ] && ok || bad "C4 claude calls $(sa_calls claude), want 0"
setup_case c4b "$FRESH"
RC=$(run_case "$T/target")
[ "$RC" = 0 ] && [ "$(jq -r .sha "$T/out/$PJ/latest-summary.json" 2>/dev/null)" = "$SA_TARGET_SHA" ] && ok \
  || bad "C4 local path rc $RC: $(jq -r .failed_reason "$T/out/$PJ/latest-summary.json" 2>/dev/null)"
[ ! -e "$T/token-calls" ] && ok || bad "C4 the token stub ran for a local path"

echo "security-audit-clone-auth.bh-8841: $PASS passed, $FAIL failed"
[ "$FAIL" = 0 ]
