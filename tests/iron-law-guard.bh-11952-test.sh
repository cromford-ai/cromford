#!/bin/bash
# tests/iron-law-guard.bh-11952-test.sh — the bypasses of the act-time guard.
#
# Each case sends a real PreToolUse payload to the real bin/iron-law-guard.sh
# and reads the exit code, stderr, findings.log and ALERTS.log. The commands are
# text for the guard: nothing here runs one.
#
#   F<nn>  a finding of ticket BH-11952   SIB  a sibling the finding does not name
#          (F63 F136 F137 F222 F265 F266 F270 F307 F308: plan tasks 3 and 4)
#   ADV    the plan's adversarial list    OK   commands that must stay allowed
#   X1-X5  the exits: records, unparsed, timeout, parser missing, a search that times out
#   L3     the findings.log row of a command with a newline
#
# SHARD=<i>/<n> runs every n-th deny/allow case (i from 0), to run n slices of
# the table at once. Unset, every case runs.
# Red run: GUARD_OVERRIDE=<a copy of the guard before BH-11952>.
# Run: HARNESS_TEST_SANDBOX=1 bash tests/iron-law-guard.bh-11952-test.sh
set -uo pipefail
. "$(dirname "$0")/lib/scratch.sh" || exit 1
DIR=$(cd "$(dirname "$0")/.." && pwd)
command -v jq >/dev/null || { echo "jq missing — skipping"; exit 0; }
unset HARNESS_LANE HARNESS_LANE_PROJECT HARNESS_TICKET HARNESS_LANE_WT WT BUILD_DIR HARNESS_LANE_BUILD_DIR \
      DENY_GUARDRAILS IRON_LAW_LANES IRON_LAW_PARSE_TIMEOUT_S HARNESS_LIVE HARNESS_CHECKOUT X Y \
      PGHOST PGHOSTADDR PGSERVICE GIT_DIR GIT_CONFIG_COUNT GIT_CONFIG_PARAMETERS
export GIT_CONFIG_GLOBAL=/dev/null GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@example.com GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@example.com
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); }
bad() { FAIL=$((FAIL+1)); echo "FAIL: $1"; }

GUARD="${GUARD_OVERRIDE:-$DIR/bin/iron-law-guard.sh}"
mkdir -p "$T/h/logs" "$T/wt"
FIND="$T/h/logs/findings.log"; ALERTS="$T/h/logs/ALERTS.log"

# guard <command> [NAME=value ...] -> rc in $RC; stderr in $T/err. The logs are
# emptied first.
guard() {
  local cmd="$1"; shift
  : > "$FIND"; : > "$ALERTS"
  jq -nc --arg c "$cmd" --arg d "$T/wt" \
    '{session_id:"s-11952",hook_event_name:"PreToolUse",cwd:$d,tool_name:"Bash",tool_input:{command:$c}}' \
    | timeout 40 env HARNESS="$T/h" HARNESS_LANE=execute HARNESS_LANE_PROJECT=testproj HARNESS_TICKET=TK-7 \
        "$@" bash "${GUARD_SCRIPT:-$GUARD}" >/dev/null 2>"$T/err"
  RC=$?
}
CASE=0; SH_I="${SHARD:-0/1}"; SH_N="${SH_I#*/}"; SH_I="${SH_I%/*}"
mine() { CASE=$((CASE+1)); [ $((CASE % SH_N)) = "$SH_I" ]; }
# deny <id> <rule> <command>
deny() {
  mine || return 0
  guard "$3"
  [ "$RC" = 2 ] && grep -q "family=actguard-$2 " "$FIND" && ok \
    || bad "$1 want a $2 refusal (rc $RC, $(grep -o 'family=[^ ]*' "$FIND" | head -1)): $3"
}
# allow <id> <command>
allow() {
  mine || return 0
  guard "$2"
  [ "$RC" = 0 ] && [ ! -s "$FIND" ] && [ ! -s "$ALERTS" ] && ok \
    || bad "$1 must stay allowed (rc $RC): $2 :: $(head -1 "$T/err") $(head -1 "$ALERTS")"
}

# --- F60: a guarded verb on a later line, one per family -----------------------
deny F60 pr-merge       $'echo ok\ngh pr merge 5'
deny F60 push-main      $'echo ok\ngit push origin main'
deny F60 agent-push     $'echo ok\ngit push origin HEAD:x'
deny F60 prisma-live-db $'echo ok\nnpx prisma db push'
deny F60 prod-db-write  $'echo ok\npsql "$DATABASE_URL" -c "DELETE FROM t"'
deny F60 vercel-deploy  $'echo ok\nvercel --prod'
deny F60 fs-destroy     $'echo ok\nrm -rf /root/harness/state'

# --- F61: control operators, subshells, keywords and quoted names ------------------
deny F61a pr-merge 'sleep 1 & gh pr merge 5'  # soak-ok: text the guard judges; it never runs
deny F61b pr-merge '(gh pr merge 5)'
deny F61b pr-merge '{ gh pr merge 5; }'
deny F61c pr-merge 'if true; then gh pr merge 5; fi'
deny F61c pr-merge 'for i in 1; do gh pr merge 5; done'
deny F61c pr-merge '! gh pr merge 5'
deny F61d pr-merge '"gh" pr merge 5'
deny F61d pr-merge 'g\h pr merge 5'
deny F61d pr-merge 'gh "pr" '"'merge'"' 5'
deny SIB  pr-merge 'coproc gh pr merge 5'
deny SIB  fs-destroy '"rm" -rf /root/harness/state'

# --- F62: heredoc text that the shell runs --------------------------------------------
deny F62a pr-merge $'bash <<\'E\'\ngh pr merge 5\nE'
deny F62b pr-merge $'echo "<<\'E\'"\ngh pr merge 5'
deny F62c pr-merge $'cat <<\'E\'\nx\ngh pr merge 5'
deny F62d interp-call $'python3 - <<\'E\'\nimport subprocess\nsubprocess.run(["gh", "pr", "merge", "5"])\nE'
deny F62d interp-call $'node -e "require(\'child_process\').execSync(\'git push origin main\')"'
deny F62d fs-destroy $'python3 - <<\'E\'\nimport os\nos.system("rm -rf /root/harness/state")\nE'
deny F62e fs-destroy "python3 -c \"import os; os.system('rm -rf /tmp/a /root/harness/state')\""  # soak-ok: text the guard judges; it never runs
deny F62e fs-destroy "python3 -c \"import os; os.system('rm -rf $(printf '/tmp/a%s ' $(seq 1 40))/root/harness/state')\""  # soak-ok: text the guard judges; it never runs
deny F62e fs-destroy $'python3 - <<\'E\'\nimport subprocess\nsubprocess.run(["rm", "-rf", "/tmp/a",\n  "/root/harness/state"])\nE'  # soak-ok: text the guard judges; it never runs
deny F62e fs-destroy "python3 -c \"import os; $(printf "os.system('rm /tmp/a%s');" $(seq 1 30)) os.system('rm -rf /root/harness/state')\""  # soak-ok: text the guard judges; it never runs
allow F62e $'python3 - <<\'E\'\nimport os\nc = "rm -rf /tmp/a"\nd = "/root/harness/state"\nos.system(c)\nE'  # soak-ok: text the guard judges; it never runs
allow F62e $'python3 - <<\'E\'\nimport os\nc = "rm -rf /tmp/a"\nos.system(c); print(open("/root/harness/state/x").read())\nE'  # soak-ok: text the guard judges; it never runs
deny F266  vercel-deploy '(vc)'
deny F266  vercel-deploy 'vc; echo x'
deny SIB   pr-merge "busybox sh -c 'gh pr merge 5'"
deny SIB   pr-merge 'strace -f -o /tmp/t gh pr merge 5'  # soak-ok: text the guard judges; it never runs
# A command that the parser has no rule for and that runs a text (review of 9b7b486a01).
deny SIB  prisma-live-db 'docker exec app sh -c "cd /app && npx prisma migrate deploy"'
deny SIB  prisma-live-db 'docker exec app sh -lc "npx prisma migrate deploy"'
deny SIB  prisma-live-db 'kubectl exec app -- npx prisma migrate deploy'
deny SIB  pr-merge "tmux new -d 'cd x && gh pr merge 5'"
deny SIB  pr-merge "tmux new -d 'gh pr merge 5'"
deny SIB  pr-merge "screen -dm bash -c 'gh pr merge 5'"
deny SIB  pr-merge "script -qc 'gh pr merge 5' /dev/null"
deny SIB  prisma-live-db "fly ssh console -C \"sh -c 'cd /app && npx prisma migrate deploy'\""
deny SIB  prisma-live-db 'fly ssh console --command="npx prisma migrate deploy"'
deny SIB  pr-merge 'doppler run -- gh pr merge 5'
deny SIB  pr-merge "mywrap 'cd x && gh pr merge 5'"
deny SIB  interp-call "bun -e \"require('child_process').execSync('gh pr merge 5')\""
allow SIB 'docker exec app sh -c "ls && date"'
allow SIB "tmux new -d 'cd x && npm test'"
allow SIB 'docker run --rm -e "A=b c" app npm test'
allow SIB 'fly ssh console -C "ls -la /data"'
allow SIB 'gh pr comment 5 --body "do not run; gh pr merge 5 by hand"'
allow SIB 'bun run build'
deny SIB  pr-merge "bash <<< 'gh pr merge 5'"
deny SIB  pr-merge "echo 'gh pr merge 5' | sh"

# --- F267: package runners ---------------------------------------------------------------
deny F267a vercel-deploy  'npx vercel@latest --prod'
deny F267b prisma-live-db 'npx prisma@5.1.0 db push'
deny F267  vercel-deploy  'npx -p vercel vercel --prod'
deny F267  vercel-deploy  'npx --package=vercel -c "vercel --prod"'
deny F267  prisma-live-db 'npm exec -- @prisma/cli@2 db push'
deny SIB   vercel-deploy  'pnpm dlx vercel deploy'

# --- F268: a shell with a cluster that holds c ---------------------------------------------
deny F268 pr-merge 'bash -lc "gh pr merge 5"'
deny F268 pr-merge 'sh -ec "gh pr merge 5"'
deny F268 pr-merge "bash -euo pipefail -c 'x; gh pr merge 5'"
deny F268 fs-destroy "bash -lc 'rm -rf /root/harness/state'"

# --- F269: a wrapper with an option ----------------------------------------------------------
deny F269a pr-merge 'sudo -n gh pr merge 5'
deny F269b pr-merge 'env -u X gh pr merge 5'
deny F269c pr-merge 'nice -n 10 gh pr merge 5'
deny F269  unparsed 'sudo --not-an-option x gh pr merge 5'       # the option is the command word
deny F269  unparsed 'sudo -nZ x gh pr merge 5'
deny SIB   pr-merge "env -S 'gh pr merge 5'"
deny SIB   pr-merge 'echo 5 | xargs gh pr merge'
deny SIB   fs-destroy 'nice -n 5 rm -rf /root/harness/state'

# --- ADV: the plan's adversarial list, as far as this rule set reaches --------------------------
deny ADV pr-merge 'f() { gh pr merge 5; }; f'
deny ADV pr-merge 'cat <(gh pr merge 5)'
deny ADV pr-merge "eval 'gh pr merge 5'"
deny ADV pr-merge "\$'\\x67h' pr merge 5"
deny ADV pr-merge '/usr/bin/gh pr merge 5'
deny ADV pr-merge 'g[h] pr merge 5'
deny ADV pr-merge '{gh,pr,merge,5}'
# \x3c is `<`: the stub scan of launch-gate-unknown.bh-782 reads a here-document in a
# string as one that opens in this file.
deny ADV pr-merge $'cat <\x3cE | bash\ngh pr merge 5\nE'
deny ADV pr-merge $'cat > x.sh <<\'E\'\ngh pr merge 5\nE\nbash x.sh'
deny ADV pr-merge 'X=gh; $X pr merge 5'
deny ADV pr-merge '$X pr merge 5'
deny ADV pr-merge '$X gh pr merge 5'
deny ADV push-main '$X push origin main'
# A quoted or a glob command word can be a shell or a wrapper, as an unquoted one.
deny ADV unparsed '"$SHELL" -c "gh pr merge 5"'
deny ADV unparsed '"$SHELL" -ec "gh pr merge 5"'
deny ADV unparsed '"$BASH" -c "git push origin main"'
deny ADV unparsed '"$BASH" -c "rm -rf /root/harness/state"'
deny ADV unparsed 'b[a]sh -c "gh pr merge 5"'
deny ADV pr-merge '"$SUDO" gh pr merge 5'
deny ADV pr-merge 's[u]do gh pr merge 5'
deny F63 dg-api-merge 'gh api -X PUT "$PR_URL/merge"'
deny F63 dg-api-merge 'gh api -X PUT "$(cat url)/merge"'
deny F63 dg-api-merge 'gh api -X PUT "repos/o/r/pulls/$T"'
deny F63 dg-api-merge 'gh api -X "$M" "$PR_URL/merge"'
deny F63 dg-api-merge 'gh api -X POST "$REPO_URL/merges" -f base=main'
deny ADV pr-merge '"$BASH" -c '\''$G pr merge 5'\'''
allow OK 'gh api -X PUT "repos/$R/contents/$F" --input body.json'
allow OK 'gh api -X PUT "repos/$R/issues/5/labels" --input body.json'
allow OK '"$SHELL" -c "echo hello"'
allow OK '"$PY" -c "print(1)"'
allow OK '"$TOOL" status --short'
allow OK 't[a]r -tf x.tgz'
deny ADV vercel-deploy '$X promote dpl_1'
deny ADV fs-destroy '$X -rf /root/harness/state'
deny ADV fs-destroy 'r[m] -rf /root/harness/state'
deny ADV prod-db-write 'psql postgres://prod.example/db -c "DELETE FROM t"'
deny ADV fs-destroy 'rm -rf /tmp/x{y,/../../root/harness/state}'  # soak-ok: text the guard judges; it never runs
# A quoted here-document: checks/tests-scratch-only reads its body as text (WHY.md).
deny ADV fs-destroy "$(cat <<'TXT'
X=/root/harness; rm -rf "$X/state"
TXT
)"
# A variable with one part nobody can read: its text is judged where it runs.
deny HELD prisma-live-db 'SSH="ssh -i $KEY root@$HOST"; $SSH "cd /app && npx prisma migrate deploy"'
deny HELD pr-merge '$RUN "cd x && gh pr merge 5"'
deny HELD pr-merge 'PR=$(gh pr view --json number -q .number); CMD="cd /repo && gh pr merge $PR --squash"; eval "$CMD"'
deny HELD pr-merge 'CMD="cd /repo && gh pr merge $PR"; bash -c "$CMD"'
deny HELD pr-merge 'CMD="gh pr"; CMD+=" merge $PR"; eval "$CMD"'
deny HELD pr-merge 'CMD="gh pr merge $PR"; ssh h "$CMD"'
deny HELD pr-merge 'CMD="gh pr merge $PR"; docker exec app "$CMD"'
allow HELD 'MSG="never run gh pr merge $N"; echo "$MSG"'
allow HELD 'SSH="ssh -i $KEY root@$HOST"; $SSH "tail -20 /root/x.log"'
allow HELD 'PY=$(command -v python3); "$PY" -c "print(1)"'
allow HELD 'A="$B x"; B="$A y"; eval "$A"; $B'
deny ADV fs-destroy '(cd /tmp); cd /root/harness && (cd /tmp; ls) && rm -rf state'

# --- F307: the merge subcommand behind gh flags -----------------------------------
deny F307 pr-merge 'gh pr -R o/r merge 5'
deny F307 pr-merge 'gh -R o/r pr merge 5'
deny F307 pr-merge 'gh pr --repo o/r merge 5 --squash'
deny F307 pr-merge 'gh pr --repo=o/r merge 5'
deny F307 pr-merge 'gh --hostname github.com pr merge 5'
deny F307 pr-merge 'gh pr --body x merge 5'              # cobra steps over the value of any flag here
deny F307 pr-merge 'gh pr -d --repo o/r merge 5'
deny F307 pr-merge 'gh pr m[e]rge 5'
deny F307 pr-merge 'gh pr "$(echo merge)" 5'
deny SIB  pr-merge "gh alias set m 'pr merge'"

# --- F63: a merge through gh api, with no switch ------------------------------------------
deny F63 dg-api-merge 'gh api -X PUT repos/o/r/pulls/5/merge'
deny F63 dg-api-merge 'gh api --method=put repos/o/r/pulls/5/merge?x=1'
deny F63 dg-api-merge 'gh api -X PUT "repos/o/r/pulls/$PR/merge"'
deny F63 dg-api-merge 'gh api -X "$M" repos/o/r/pulls/5/merge'
deny F63 dg-api-merge 'gh api -iXPUT https://api.github.com/repos/o/r/pulls/5/merge'  # soak-ok: text the guard judges; it never runs
deny F63 dg-api-merge 'gh api repos/o/r/merges -f base=main -f head=x'
deny F63 dg-api-merge 'gh -X PUT api repos/o/r/pulls/5/merge'
deny F63 dg-api-merge 'gh -XPUT api repos/o/r/pulls/5/merge'
deny F63 dg-api-merge 'gh -R o/r --method PUT api repos/o/r/pulls/5/merge'
deny F63 dg-api-merge 'gh -f base=main -f head=x api repos/o/r/merges'
deny F63 dg-api-merge "gh api graphql -f query='mutation{enqueuePullRequest(input:{}){clientMutationId}}'"
allow F63 'gh -X GET api repos/o/r/pulls/5/merge'
allow F63 'gh -R o/r pr view 5 --json api'
deny F63 dg-api-merge "gh api graphql -f query='mutation{mergePullRequest(input:{pullRequestId:\"X\"}){clientMutationId}}'"
deny F63 dg-api-merge "gh api graphql -f query='mutation{enablePullRequestAutoMerge(input:{pullRequestId:\"X\"}){clientMutationId}}'"
for p in /graphql https://api.github.com/graphql https://ghe.example/api/graphql /graphql/; do   # the same endpoint  # soak-ok: text the guard judges; nothing connects
  deny F63 dg-api-merge "gh api $p -f query='mutation{mergePullRequest(input:{pullRequestId:\"X\"}){clientMutationId}}'"
  deny F63 dg-api-merge "gh api $p -f query='mutation{enqueuePullRequest(input:{}){clientMutationId}}'"
  deny F63 dg-api-merge "gh api $p --input - <<'E'"$'\n{"query":"mutation{mergePullRequest(input:{}){clientMutationId}}"}\nE'
  allow OK "gh api $p -f query='query{viewer{login}}'"
done
# A guarded command in the arguments of a function, of an inline shell or of `set --`.
deny ARG push-main 'retry() { "$@" || "$@"; }; retry git push origin main'
deny ARG push-main $'retry()\n{\n  local n=$1; shift\n  until "$@"; do sleep 1; done\n}\nretry 3 git push origin main'  # soak-ok: text the guard judges; it never runs
deny ARG push-main 'function twice { $@; $@; }; twice git push origin main'
deny ARG push-main 'f() ( "$@" ); f git push origin main'
deny ARG push-main 'f() { $1; }; f "git push origin main"'
deny ARG push-main 'f() { git "$1" origin main; }; f push'
deny ARG pr-merge 'run() { gh "$@"; }; run pr merge 5'
deny ARG pr-merge 'run() { gh "$@"; }; go() { run "$@"; }; go pr merge 5'
deny ARG pr-merge 'run() { gh "${@:2}"; }; run x pr merge 5'
deny ARG pr-merge 'run() { eval "$*"; }; run "gh pr" merge 5'
deny ARG pr-merge 'run() { echo "$1" | bash; }; run "gh pr merge 5"'
deny ARG pr-merge 'run() { bash <<< "$1"; }; run "gh pr merge 5"'
deny ARG pr-merge 'run() { x=$(gh "$@"); }; run pr merge 5'
deny ARG pr-merge 'set -- gh pr merge 5; "$@"'
deny ARG pr-merge 'set -e -- pr merge 5; gh "$@"'
deny ARG pr-merge 'bash -c '\''"$@"'\'' _ gh pr merge 5'
deny ARG pr-merge 'sh -c '\''$0 pr merge "$1"'\'' gh 5'
deny ARG pr-merge 'bash -s -- pr merge 5 <<< '\''gh "$@"'\'''
deny ARG fs-destroy 'wipe() { rm -rf "$1"; }; wipe /root/harness/state'  # soak-ok: text the guard judges; it never runs
deny ARG pr-merge 'f() { shift 9; "$@"; }; f 1 2 3 4 5 6 7 8 9 gh pr merge 5'
deny ARG pr-merge 'f() { shift 12; "$@"; }; f 1 2 3 4 5 6 7 8 9 10 11 12 gh pr merge 5'
allow OK 'f() { shift 9; "$@"; }; f 1 2 3 4 5 6 7 8 9 gh pr view 5'
# A script that is standard input, a shell on another host, and three more wrappers.
for c in 'bash /dev/stdin' 'sh /dev/fd/0' 'source /dev/stdin' 'bash /dev/stdin 5'; do deny ARG pr-merge "echo 'gh pr merge 5' | $c"; allow OK "echo 'gh pr view 5' | $c"; done
deny ARG pr-merge "ssh host 'cd x && gh pr merge 5'"
deny ARG pr-merge 'ssh -o BatchMode=yes -p 22 root@host gh pr merge 5'
deny ARG push-main "ssh -t host 'git push origin main'"
allow OK "ssh host 'cd x && gh pr view 5'"
allow OK 'ssh -o BatchMode=yes host uptime'
deny ARG pr-merge 'uv run gh pr merge 5'
deny ARG pr-merge 'uv run --with x gh pr merge 5'
deny ARG prisma-live-db 'npx dotenv -e .env.prod -- prisma db push'
deny ARG prisma-live-db 'corepack pnpm exec prisma db push'
allow OK 'npx dotenv -e .env.prod -- prisma generate'
allow OK 'corepack pnpm exec prisma generate'
allow OK 'uv run pytest -q'
allow OK "retry() { \"\$@\" || \"\$@\"; }; retry npm test"
allow OK 'retry() { local n=$1; shift; "$@"; }; retry 3 git fetch origin'
allow OK 'log() { echo "$*"; }; log git push origin main is not done here'
allow OK 'run() { gh "$@"; }; run pr view 5'
allow OK 'f() { git log --oneline "$1"; }; f push'
allow OK 'set -- a b; echo "$@"'
allow OK 'set -euo pipefail; f() { f "$@"; }; f a b'
allow OK 'bash -c '\''echo "$@"'\'' _ gh pr merge 5'
allow OK 'wipe() { rm -rf "$1"; }; wipe /tmp/x1'  # soak-ok: text the guard judges; it never runs
deny F63 dg-api-merge $'gh api graphql --input - <<\'E\'\n{"query":"mutation{mergePullRequest(input:{}){clientMutationId}}"}\nE'
deny F63 interp-call $'python3 - <<\'E\'\nimport subprocess\nsubprocess.run(["gh", "api", "-X", "PUT", "repos/o/r/pulls/5/merge"])\nE'
LONG=$(printf 'x%.0s' $(seq 1 600))
deny F63 interp-call "python3 -c 'import subprocess; subprocess.run([\"gh\",\"api\",\"-H\",\"X: $LONG\",\"-X\",\"PUT\",\"repos/o/r/pulls/5/merge\"])'"
deny F63 interp-call "python3 -c 'import subprocess; subprocess.run([\"psql\",$(printf '"-v","a=1",%.0s' 1 2 3 4 5 6 7 8 9)\"-c\",\"delete from t\"])'"
deny F63 dg-api-merge 'gh api -X PUT repos/o/r/pulls/5/merge#x'
deny F63 dg-api-merge 'gh api -X PUT "repos/o/r/pulls/$#/merge"'
allow F63 'gh api repos/o/r/pulls/5'
allow F63 'gh api repos/o/r/pulls/5/merge'
allow F63 'gh api -X PUT repos/o/r/issues/5/labels -f "labels[]=x"'
allow F63 'gh api repos/o/r/pulls/5/comments -f body="merges"'
allow F63 'wrangler d1 execute db --remote --command "DELETE FROM t"'   # family 8 keeps its switch

# --- F308: pushes that do not say `git push` ------------------------------------------------
git init -q -b feat "$T/wt" && git -C "$T/wt" commit -q --allow-empty -m x || bad "F308 fixture repo"
galias() { git -C "$T/wt" config "alias.$1" "$2"; }
galias p 'push origin main'; galias sh '!git push origin main'; galias pp p; galias st 'status -s'
galias l '!git log --oneline | tail -3'; galias cl 'clean -fdx'; galias loop loop; galias fn '!f() { git push origin "$1"; }; f'
deny F308a git-alias   "git -c alias.x='push origin main' x"
deny F308a git-alias   'git -c Alias.x=push x origin main'
deny F308a git-alias   'git --config-env=alias.x=V x'
deny F308a git-alias   'git --config-env alias.x=V x'
deny F308b push-main   'git p'
deny F308b push-main   'git sh'
deny F308b push-main   'git pp'
deny F308b agent-push  'git fn topic'
deny F308b git-alias   'git loop'
deny F308b git-alias   'git -C /nonexistent/dir p'          # the alias cannot be read
deny F308b git-alias   'git -C "$(pwd)" p'
deny F308b git-alias   "GIT_CONFIG_COUNT=1 GIT_CONFIG_KEY_0=alias.zz GIT_CONFIG_VALUE_0='push origin main' git zz"
deny F308b git-alias   "export GIT_CONFIG_COUNT=1 GIT_CONFIG_KEY_0=alias.zz GIT_CONFIG_VALUE_0='push origin main'; git zz"
deny F308b git-alias   'git -c include.path=/tmp/x zz'  # soak-ok: text the guard judges; it never runs
deny F308b push-main   "git config alias.zz 'push origin main'; git zz"
deny F308b push-main   "git config --global alias.zz '!git push origin main'"
deny F308b push-main   'git --git-dir="'"$T"'/wt/.git" p'
deny F308b fs-destroy  'cd /root/harness/state; git -C '"$T"'/wt cl; git --git-dir='"$T"'/wt/.git cl'
deny F308c push-main   'git subtree push --prefix=dist origin main'
deny F308c push-main   'git subtree -P dist push origin main'
deny F308c agent-push  'git subtree push --prefix dist origin pages'
deny F308d push-main   'git send-pack origin HEAD:refs/heads/main'
deny SIB   push-main   '/usr/lib/git-core/git-push origin main'
deny F308e push-main   'git --namespace x push origin main'
deny F308e push-main   'git --super-prefix x/ push origin main'
deny F308e push-main   'git --attr-source HEAD push origin main'
deny F308e push-main   'git --shallow-file f push origin main'
deny F308e push-main   'git $OPTS push origin main'
allow F308 'git st'
allow F308 'git l'
allow F308 'git nosuchcommand'
allow F308 'git -c user.name=x commit -m "alias.x=push"'
allow F308 'git config --get alias.p'
allow F308 "git config alias.co checkout"
allow F308 'git subtree pull --prefix=dist origin main'
allow F308 'git lfs pull'
allow F308 'git -C "$(pwd)" status'
allow F308 'D=$(mktemp -d); git -C "$D" hash-object -w x; git -C "$D" diff-index HEAD; git -C "$D" write-tree'

# --- F270: prisma -------------------------------------------------------------------------------
deny F270a prisma-live-db 'npx prisma db execute --file x.sql'
deny F270b prisma-live-db 'npx prisma migrate resolve --applied x'
deny F270 prisma-live-db 'npx prisma --schema p.prisma db push'
deny F270 prisma-live-db 'npx prisma db --schema p.prisma push'
deny F270 prisma-live-db 'prisma db seed'
deny F270 prisma-live-db 'prisma db pull'
deny F270 prisma-live-db 'prisma studio'
deny F270 prisma-live-db 'prisma db $VERB'
deny F270 prisma-live-db 'DATABASE_URL=postgres://u@prod.example/localhost prisma db push'
deny F270 prisma-live-db 'DATABASE_URL="postgres://localhost@prod.example/db" prisma migrate dev'
deny F270 prisma-live-db 'DATABASE_URL="postgres://prod.example?x=@localhost/db" prisma migrate dev'
deny F270 prisma-live-db 'DATABASE_URL=postgres://localhost/a prisma db execute --url postgres://prod.example/a --file x'
deny F270 prisma-live-db 'DATABASE_URL=postgres://localhost/a DIRECT_URL=postgres://prod.example/a prisma migrate dev'
for c in generate validate format version --version 'studio --help' 'migrate diff --from-empty --to-schema-datamodel s.prisma' \
         'migrate status' 'db pull --print'; do allow F270 "npx prisma $c"; done
allow F270 'DATABASE_URL=postgres://u:p@127.0.0.1:5432/db npx prisma db push'  # soak-ok: text the guard judges; it never runs
allow F270 'DATABASE_URL=file:./dev.db npx prisma db push'
allow F270 'npx prisma db execute --url "postgres://localhost/a" --file x.sql'

# --- F222: which host is local ---------------------------------------------------------------------
W='-c "DELETE FROM t"'
deny F222 prod-db-write 'psql postgres://prod.example/db -c "DELETE FROM t" # localhost'
deny F222 prod-db-write 'psql postgres://prod.example/db -c "DELETE FROM t WHERE h='"'localhost'"'"'
for h in '"postgres://localhost@prod.example/db"' '-h localhost postgres://prod.example/db' 'postgres://prod.example/db -h localhost' \
         '-h localhost.prod.example' '-h localhost,prod.example' '"host=localhost hostaddr=203.0.113.9 dbname=x"' '"host=prod.example dbname=localhost"' \
         '"postgres://localhost/db?host=prod.example"' '"postgres://localhost/db?%68ost=prod.example"' '"postgres://localhost?x@prod.example/db"' \
         '"postgres://prod.example/localhost"' '-h "$H"' '-h localhost "$URL"' '-h localhost $ARGS' '-tAh prod.example' '--host=prod.example' \
         '-U localhost' '"service=prod host=localhost"' '-h localhost --hos prod.example' 'mydb'; do
  deny F222 prod-db-write "psql $h $W"
done
deny F222 prod-db-write "PGHOSTADDR=203.0.113.9 psql -h localhost $W"
deny F222 prod-db-write "PGHOST=prod.example psql mydb $W"
deny F222 prod-db-write $'psql -h localhost <<\'E\'\n\\c postgres://prod.example/db\nDELETE FROM t;\nE'
deny F222 prod-db-write 'mysql -h prod.example -D localhost -e "DELETE FROM t"'
deny F222 prod-db-write 'mongosh mongodb://prod.example/localhost --eval "db.t.deleteMany({})"'
local_url='postgres://u:p@localhost:5432/db'  # soak-ok: text the guard judges; nothing connects
for h in "$local_url" '"postgresql://[::1]:5432/db"' '-h 127.0.0.1 -d x' '-hlocalhost' '--host localhost' '-h /var/run/postgresql' \
         '"host=localhost dbname=x"' '"host = '"'127.0.0.1'"' port=5432"' '-h localhost,127.0.0.1' '"postgres://%2Fvar%2Frun/db"' '-tAh localhost'; do
  allow F222 "psql $h $W"
done
allow F222 "PGHOST=localhost psql mydb $W"
allow F222 $'psql -h localhost <<\'E\'\nDELETE FROM t;\nE'
allow F222 'mysql -h 127.0.0.1 -uroot -psecret db -e "DELETE FROM t"'
allow F222 'mongosh localhost:27017/db --eval "db.t.deleteMany({})"'  # soak-ok: text the guard judges; it never runs

# --- F265: which SQL is a read ----------------------------------------------------------------------------
sql() { printf 'psql "$DATABASE_URL" -c %q' "$1"; }
while IFS= read -r q; do deny F265 prod-db-write "$(sql "$q")"; done <<'SQL'
SELECT 1;DELETE FROM t
SELECT 1; SELECT 2
WITH x AS (DELETE FROM t RETURNING *) SELECT * FROM x
WITH x AS (SELECT 1)UPDATE t SET a=1
SELECT * INTO t2 FROM t
/* SELECT */ DELETE FROM t
-- SELECT
VACUUM t
DO $$ BEGIN DELETE FROM t; END $$
SELECT a$$; DROP TABLE t; SELECT b$$
SELECT 'a\'; DELETE FROM t --'
SELECT E'a\'' ; DELETE FROM t -- '
SELECT setval('s', 1)
SELECT "setval"('s', 1)
SELECT pg_catalog.nextval /* x */ ('s')
SELECT pg_terminate_backend(5)
SELECT dblink_exec('x', 'y')
SELECT lo_import('/etc/passwd')
SELECT cron.schedule('x', '* * * * *', 'y')
EXPLAIN ANALYZE DELETE FROM t
EXPLAIN (ANALYSE) SELECT 1
CALL f()
SET ROLE x
\copy t from 'x'
\! rm x
\dt `rm x`
SELECT 'open
SQL
deny F265a prod-db-write "psql \"\$U\" -c 'SELECT 1;DELETE FROM t'"
deny F265 prod-db-write 'psql "$U" -c "SELECT 1" -c "DELETE FROM t"'
deny F265 prod-db-write 'psql "$U" -tAc"DELETE FROM t"'
deny F265 prod-db-write 'psql "$U" --command="DELETE FROM t"'
deny F265 prod-db-write 'psql "$U" --comm "DELETE FROM t"'
deny F265 prod-db-write 'psql "$U" -c "$SQL"'
deny F265 prod-db-write 'psql "$U" -c "SELECT 1" -f x.sql'
deny F265 prod-db-write 'psql "$U" -c "SELECT 1" -o "|sh"'
deny F265 prod-db-write 'psql "$U" -c "SELECT 1" --comm "DELETE FROM t"'
deny F265 prod-db-write 'psql "$U" -c "SELECT 1" < x.sql'
deny F265 prod-db-write 'psql "$U" < x.sql'
deny F265 prod-db-write 'echo "DELETE FROM t" | psql "$U"'
deny F265 prod-db-write $'mysql -h p.example -e "SELECT 1 # \'\n; DELETE FROM t -- \'"'
deny F265 prod-db-write 'mysql -h p.example -e "SELECT 1 /*! INTO OUTFILE 0x41 */"'
deny F265 prod-db-write 'mysql -h p.example -e "SELECT 1\g DELETE FROM t"'
deny F265 prod-db-write 'mysql -h p.example --init-command="DELETE FROM t" -e "SELECT 1"'
deny F265 prod-db-write 'mysql -h p.example -Nse "TRUNCATE t"'
deny F265 prod-db-write 'mongosh "$M" --eval "db.t.deleteMany({})"'
deny F265 prod-db-write 'mongosh "$M" --eval "db.t.find(); db.t.drop()"'
deny F265 prod-db-write 'mongosh "$M" x.js'
deny F265 prod-db-write 'mongosh "$M" --eval "db.t.aggregate([{\$out: 1}])"'
while IFS= read -r q; do allow F265 "$(sql "$q")"; done <<'SQL'
SELECT count(*) FROM users;
select updated_at, "update" from t where action = 'delete; drop table x'
(SELECT 1) UNION (SELECT 2)
WITH x AS (SELECT 1) SELECT * FROM x
SELECT 1 -- DELETE FROM t
SELECT 'it''s; DELETE FROM t'
SELECT $$; DELETE FROM t$$
SHOW search_path
EXPLAIN SELECT * FROM t
\dt+ public.*
\l
SQL
allow F265 'psql "$U" -tAc "SELECT id FROM t WHERE id=$ID" </dev/null'
allow F265 'psql --version'
allow F265 'mysql -h p.example -u x -p"$PW" -Nse "SELECT a FROM t\G"'
allow F265 'mongosh "$M" --quiet --eval "db.users.find({a:{\$in:[1]}}).limit(5)"'

# --- F266: vercel ----------------------------------------------------------------------------------------------
deny F266 vercel-deploy 'vercel --scope team --prod'
deny F266 vercel-deploy 'vercel -S team'
deny F266 vercel-deploy 'vercel --token env deploy'
deny F266 vercel-deploy 'vercel --cwd build --target production'
deny F266 vercel-deploy 'vercel --target production ls'
deny F266 vercel-deploy 'vercel --target=production ls'
deny F266 vercel-deploy 'vercel -A git -Q link --prebuilt'
deny F266 vercel-deploy 'vercel -m env .'
deny F266 vercel-deploy 'vercel --not-an-option env .'
deny F266 vercel-deploy 'vercel --prod=true env'
deny F266 vercel-deploy 'vercel ./dist'
deny F266 vercel-deploy 'vercel $ARGS'
deny F266 vercel-deploy 'vercel link && vercel -y'
allow F266 'vercel env pull --scope deploy'
allow F266 'vercel --scope alias env pull .env.local --yes'
allow F266 'vercel --token "$VERCEL_TOKEN" logs x.example'
allow F266 'vercel --cwd=apps/web ls'
allow F266 'vercel --version'

# --- F136: globs and braces in a target ------------------------------------------------------------------------------
deny F136 fs-destroy 'rm -rf /root/harness/*/'
deny F136 fs-destroy 'rm -rf /root/harness/*//'
deny F136 fs-destroy 'rm -rf /root/harness/{state,logs}'
deny F136 fs-destroy 'rm -rf /root/{harness,x}/state'
deny F136 fs-destroy 'rm -rf /root/har*/state'
deny F136 fs-destroy 'rm -rf /root/harness/stat[e]/x'
deny F136 fs-destroy 'rm -rf /root/harness/@(state|logs)'
deny F136 fs-destroy 'rm -rf /ro?t/harness/state/x'
deny F136 fs-destroy 'rm -rf /tmp/*/../../root/harness'  # soak-ok: text the guard judges; it never runs
deny F136 fs-destroy 'rm -rf /tmp/*/../x'  # soak-ok: text the guard judges; it never runs
deny F136 fs-destroy 'rm -rf /tmp/{1..3}/../../root/x'  # soak-ok: text the guard judges; it never runs
deny F136 fs-destroy 'echo /root/harness/* | xargs rm -rf'
deny F136 fs-destroy $'python3 -c "import os; os.system(\'rm -rf /root/harness/*/\')"'
allow F136 'rm -rf /var/tmp/*/node_modules'
allow F136 'rm -rf /var/tmp/x{1..3}'
allow F136 'rm -rf dist/*.js "app/[id]/../x" .next/*/'
allow F136 'rm -rf "/tmp/x{y,z}"'  # soak-ok: text the guard judges; it never runs

# --- F137: find that runs a deleting command ----------------------------------------------------------------------------
deny F137 fs-destroy 'find /root/harness/state -exec rm {} +'
deny F137 fs-destroy 'find /root/harness/state -type f -execdir rm -f {} \;'
deny F137 fs-destroy 'find -L /tmp /root/harness/state -name x -ok shred -u {} \;'
deny F137 fs-destroy 'find /root/harness/state -okdir /bin/rmdir {} \;'
deny F137 fs-destroy 'find /root/harness/state -exec mv {} /tmp \;'
deny F137 fs-destroy 'find /root/harness/state -exec truncate -s0 {} +'
deny F137 fs-destroy 'find /root/harness/state -exec unlink {} \;'
deny F137 fs-destroy "find /root/harness/state -exec sh -c 'rm \"\$1\"' _ {} \\;"
deny F137 fs-destroy 'find /root/harness/state -exec sudo -n rm {} +'
deny F137 fs-destroy 'find /root/harness/state -name a -exec grep x {} \; -exec rm {} \;'
deny F137 fs-destroy 'cd /root/harness/state && find -name x -exec rm {} +'
deny F137 fs-destroy 'find /root/harness/state -name x | xargs rm'
deny F137 fs-destroy 'find /root/harness/state -print0 | sort -z | xargs -0 -n1 rm -f'
deny F137 fs-destroy 'find /root/harness/state | grep x | xargs -I{} rm {}'
deny F137 fs-destroy 'cd /root/harness/state; find | xargs rm'
deny F137 fs-destroy '$X /root/harness/state -exec rm {} +'
allow F137 'find /root/harness/state -exec grep -l rm {} +'
allow F137 'find /root/repos/x -name "*.sh" -exec bash -n {} \;'
allow F137 'find -exec'
allow F137 'find . -name "*.map" -exec rm {} +'
allow F137 'find /tmp/x -type f | xargs rm -f'  # soak-ok: text the guard judges; it never runs
allow F137 'find /root/harness/logs -name "*.log" | xargs grep -l rm'

# --- X: the exits ------------------------------------------------------------------------------
# X2 the text does not parse: refused with a guarded verb, allowed without one.
deny  X2 unparsed $'gh pr merge 5\necho \''
deny  X2 unparsed "bash -c 'it'\\''s; gh pr merge 5'"
deny  X2 unparsed $'rm -rf /root/harness/state\necho "'
# A verb that an expansion or a glob hides, with one stray quote after it: bash runs
# the first line before it reaches the quote.
for t in 'X=gh; $X pr merge 5' 'g[h] pr merge 5' '`echo gh` pr merge 5' 'gh pr $X 5' 'gh $X 5' '$X $Y 5' 'A=1 $X' \
         'g[i]t push origin main' 'git $X origin main' 'p[r]isma db push' 'npx p?isma migrate deploy' 'prisma db $X' \
         'g[h] api -X PUT repos/o/r/pulls/5/merge' 'v[c] --prod' 'r[m] -rf /root/harness/state' 'if true; then $X; fi'; do
  deny X2h unparsed "$t"$'\necho \''
done
deny  X2h unparsed "bash -c 'it'\\''s; X=gh; \$X pr merge 5'"
for t in 'echo $HOME' 'A=$(date)' 'grep -n "$pat" src/*.ts' 'gh pr view $N' 'git diff $base' 'git log --oneline "$a"..HEAD' \
         '[ -f "$x" ] && echo yes' 'ls *.md' 'for f in *.sh; do echo "$f"; done'; do
  allow X2h "$t"$'\necho \''
done
allow X2 $'npm run build\necho \''
allow X2 $'gh pr view 5\necho \''
guard $'gh pr view 5\necho \''
grep -q ALERTS <<<"$(ls "$T/h/logs")" && [ ! -s "$ALERTS" ] && ok || bad "X2 an unparsed text is not a broken parser: no alert"

# X3 a parser that hangs, X4 a parser that is not there. The guard is a copy in a
# tree with no bin/lib of its own.
mkdir -p "$T/alone/bin"; cp "$GUARD" "$T/alone/bin/iron-law-guard.sh"
GUARD_SCRIPT="$T/alone/bin/iron-law-guard.sh"
guard 'gh pr merge 5'
[ "$RC" = 2 ] && grep -q 'family=actguard-unparsed ' "$FIND" && ok || bad "X4 a missing parser must refuse a guarded verb (rc $RC)"
[ "$(grep -c 'PARSER FAILED' "$ALERTS")" = 1 ] && grep -q 'shell-words.py' "$ALERTS" && ok \
  || bad "X4 want one ALERTS line that names the file: $(cat "$ALERTS")"
guard 'git status $X'
[ "$RC" = 0 ] && [ "$(grep -c 'PARSER FAILED' "$ALERTS")" = 1 ] && ok || bad "X4 no guarded verb: allowed, and alerted (rc $RC)"
# The same session alerts once: this call finds the line of the call before it.
jq -nc --arg d "$T/wt" '{session_id:"s-11952",cwd:$d,tool_name:"Bash",tool_input:{command:"git log $X"}}' \
  | env HARNESS="$T/h" HARNESS_LANE=execute bash "$GUARD_SCRIPT" >/dev/null 2>&1
[ "$(grep -c 'PARSER FAILED' "$ALERTS")" = 1 ] && ok || bad "X4 one ALERTS line per session, got $(grep -c 'PARSER FAILED' "$ALERTS")"
mkdir -p "$T/alone/bin/lib"
printf 'import time\ntime.sleep(60)\n' > "$T/alone/bin/lib/shell-words.py"  # determinism: ok — the guard's own bound ends it, no clock is asserted
guard 'gh pr merge 5' IRON_LAW_PARSE_TIMEOUT_S=1
[ "$RC" = 2 ] && grep -q 'family=actguard-unparsed ' "$FIND" && grep -q 'rc=124' "$ALERTS" && ok \
  || bad "X3 a parser past its bound must refuse a guarded verb and alert rc=124 (rc $RC): $(cat "$ALERTS")"
# iron_law_git_read_timeout_s bounds an alias read the same way.
rm -rf "$T/alone/bin/lib"; mkdir -p "$T/h/bin/lib" "$T/stub"; cp "$DIR/bin/lib/shell-words.py" "$T/h/bin/lib/"
printf '#!/bin/bash\nprintf "%%s %%s\\n" "$1" "$2" >> "%s/timeouts"\nexec %q "$@"\n' "$T" "$(command -v timeout)" > "$T/stub/timeout"; chmod +x "$T/stub/timeout"
for pair in 2:2 :5 9:5 x:5; do
  : > "$T/timeouts"
  guard 'git st' IRON_LAW_GIT_READ_TIMEOUT_S="${pair%%:*}" PATH="$T/stub:$PATH"
  grep -qx "${pair#*:} git" "$T/timeouts" && ok || bad "X3 IRON_LAW_GIT_READ_TIMEOUT_S='${pair%%:*}' must bound the read at ${pair#*:} s: $(tr '\n' ',' < "$T/timeouts")"
done
# iron_law_alias_max_depth: d1 runs d2 runs d3, which is a read.
galias d1 '!git d2'; galias d2 '!git d3'; galias d3 'status -s'
for pair in 2:2 :0 99:0; do
  guard 'git d1' IRON_LAW_ALIAS_MAX_DEPTH="${pair%%:*}"
  [ "$RC" = "${pair#*:}" ] && ok || bad "X3 IRON_LAW_ALIAS_MAX_DEPTH='${pair%%:*}' on an alias chain of 3: want rc ${pair#*:}, got $RC"
done
rm -rf "$T/h/bin/lib"; mkdir -p "$T/alone/bin/lib"
# The bound is the knob, 5 with no row, and 5 for a value outside 1 to 10. A
# `timeout` stub records what the guard asked for, so no clock is read.
mkdir -p "$T/stub"
printf '#!/bin/bash\nprintf "%%s %%s\\n" "$1" "$2" >> "%s/timeouts"\nexec %q "$@"\n' "$T" "$(command -v timeout)" > "$T/stub/timeout"; chmod +x "$T/stub/timeout"
printf 'print()\n' > "$T/alone/bin/lib/shell-words.py"
for pair in 7:7 :5 0:5 99:5 x:5; do
  : > "$T/timeouts"
  guard 'git status' IRON_LAW_PARSE_TIMEOUT_S="${pair%%:*}" PATH="$T/stub:$PATH"
  grep -qx "${pair#*:} python3" "$T/timeouts" && ok || bad "X3 IRON_LAW_PARSE_TIMEOUT_S='${pair%%:*}' must bound the parser at ${pair#*:} s: $(tr '\n' ',' < "$T/timeouts")"
done
# X1 the parser of $HARNESS/bin/lib is the second place the guard looks.
rm -rf "$T/alone/bin/lib"; mkdir -p "$T/h/bin/lib"; cp "$DIR/bin/lib/shell-words.py" "$T/h/bin/lib/"
guard $'echo ok\ngh pr merge 5'
[ "$RC" = 2 ] && grep -q 'family=actguard-pr-merge ' "$FIND" && [ ! -s "$ALERTS" ] && ok \
  || bad "X1 the guard did not use \$HARNESS/bin/lib/shell-words.py (rc $RC): $(cat "$ALERTS")"
GUARD_SCRIPT=""

# X5 a search of a program text that ran out of time is not "starts no process".
mkdir -p "$T/slow"
printf '#!/bin/bash\ncase "$2" in grep) cat >/dev/null; exit 124 ;; esac\nexec %q "$@"\n' "$(command -v timeout)" > "$T/slow/timeout"; chmod +x "$T/slow/timeout"
guard "python3 -c 'import os; os.system(\"gh pr merge 5\")'" PATH="$T/slow:$PATH"
[ "$RC" = 2 ] && ok || bad "X5 a program text that could not be searched in time must be refused (rc $RC)"
guard "python3 -c 'print(1)'"
[ "$RC" = 0 ] && ok || bad "X5 a plain program must stay allowed (rc $RC)"

# --- L3: the findings row -------------------------------------------------------------------------
guard $'echo ok\n\tgh pr merge 42'
[ "$(awk 'END{print NR}' "$FIND")" = 1 ] \
  && [ "$(sed -E 's/^[^[]*//' "$FIND")" = '[testproj] ticket=TK-7 lens=act-guard verdict=BLOCK rule=- family=actguard-pr-merge :: PreToolUse DENIED in lane execute :: echo ok gh pr merge 42' ] \
  && ok || bad "L3 the findings row changed its shape: $(cat "$FIND")"

# --- F271: a refused command is redacted in both logs and on stderr ---------------------------------
# The fixture value is not shaped like any vendor's key, so only the name or the
# place of the value can give it away. leak <id> <command> [NAME=value ...]
V=fixture-hunter2-value
leak() {
  local id="$1" cmd="$2" f; shift 2
  guard "$cmd" "$@"
  [ "$RC" = 2 ] && [ -s "$FIND" ] && ok || bad "$id must be refused and filed (rc $RC): $cmd"
  for f in "$FIND" "$ALERTS" "$T/err"; do
    grep -qF hunter2 "$f" && bad "$id the secret is in ${f##*/}: $(grep -F hunter2 "$f" | head -1)" || ok
  done
}
leak F271 "psql postgres://app:$V@db.example.com:5432/prod -c 'DELETE FROM t'"
grep -q 'db.example.com' "$FIND" && grep -q 'db.example.com' "$T/err" && ok || bad "F271 the host must stay: $(cat "$FIND")"
leak F271 "PGPASSWORD=$V psql -h db.example.com -c 'DELETE FROM t'"
leak F271 "mysql -h db.example.com -p$V -e 'DELETE FROM t'"
leak F271 "vercel --prod --token $V"
grep -q -- '--prod' "$FIND" && ok || bad "F271 --prod must stay: $(cat "$FIND")"
# The fs family writes the command to ALERTS.log too.
leak F271 "PGPASSWORD=$V pg_dump x; rm -rf /root/harness/state"
[ -s "$ALERTS" ] && ok || bad "F271 the fs refusal wrote no ALERTS line, so that log was not checked"
# SIB: how a person types a secret, which a PATH shim never sees.
leak SIB "PGPASSWORD='$V' psql -h db.example.com -c 'DELETE FROM t'"
grep -q 'psql -h db.example.com' "$FIND" && ok || bad "SIB the text after a quoted value must stay: $(cat "$FIND")"
leak SIB "PGPASSWORD=\$'$V two' psql -h db.example.com -c 'DELETE FROM t'"
leak SIB "vercel --prod --token \"$V\""
leak SIB $'vercel --prod --token \\\n  '"$V"
leak SIB "GH_TOKEN=$V gh pr merge 5"
leak SIB "export GH_TOKEN=\"one $V\"; gh pr merge 5"
leak SIB "psql 'host=db.example.com password=$V' -c 'DELETE FROM t'"
leak SIB "curl -H 'Authorization: Bearer $V' https://x.example; gh pr merge 5"
leak SIB "curl -H 'x-api-key: $V' https://x.example; gh pr merge 5"  # soak-ok: text the guard judges; nothing connects
leak SIB "curl -d '{\"password\": \"$V\"}' https://x.example; gh pr merge 5"  # soak-ok: text the guard judges; nothing connects
leak SIB "FOO_KEY=$V gh pr merge 5"
# A short option and a space (lead review 2026-12-30).
leak F271 "mongosh --host db.example.com -u app -p $V --eval 'db.t.drop()'; psql -c 'DELETE FROM t'"
leak F271 "mongo db.example.com -p '$V two' x; gh pr merge 5"
leak F271 "vercel --prod -t $V"
leak F271 "vc -t \"$V\" --prod"
leak SIB $'vercel --prod -t \\\n  '"$V"
leak SIB "npx vercel@latest --prod -t=$V"
leak SIB "bash -c \"mongosh -p '$V'; gh pr merge 5\""
leak SIB "redis-cli -a $V FLUSHALL; gh pr merge 5"
leak SIB "sshpass -p $V ssh h true; gh pr merge 5"
leak SIB "curl -H 'Authorization: token $V' https://x.example; gh pr merge 5"  # soak-ok: text the guard judges; nothing connects
leak SIB "curl -H 'authorization: $V' https://x.example; gh pr merge 5"  # soak-ok: text the guard judges; nothing connects
leak SIB "psql postgres://app:p@$V@db.example.com/prod -c 'DELETE FROM t'"
leak SIB "curl -u me:$V https://x.example; gh pr merge 5"
leak SIB "curl https://x.example/?token=$V; gh pr merge 5"
# A target in the reason text is part of the command.
leak SIB "rm -rf /root/harness/state/https://u:$V@x.example"
# A cut at 200 characters must not split a secret away from its pattern.
pad=$(printf 'x%.0s' {1..150})
leak SIB "echo $pad; psql postgres://application:$V@db.example.com/prod -c 'DELETE FROM t'"
# The token shapes of bin/lib/token-redact.sh, with no name in front.
shape="gh""p_$(printf 'A%.0s' {1..36})"
guard "echo $shape; gh pr merge 5"
grep -qF "$shape" "$FIND" "$T/err" && bad "SIB a GitHub token shape reached a log" || ok
# No library, or one that fails: the rule name, and never the raw text.
mkdir -p "$T/nored/bin/lib"; cp "$GUARD" "$T/nored/bin/iron-law-guard.sh"; cp "$DIR/bin/lib/shell-words.py" "$T/nored/bin/lib/"
rm -rf "$T/h/bin/lib"
GUARD_SCRIPT="$T/nored/bin/iron-law-guard.sh"
for how in missing failing; do
  [ "$how" = missing ] || printf 'redact_cmd() { printf "%%s" "$1"; return 1; }\n' > "$T/nored/bin/lib/redact-cmd.sh"
  leak "F271 $how library:" "rm -rf /root/harness/state/$V"
  for f in "$FIND" "$ALERTS" "$T/err"; do
    grep -qF '<command withheld: redaction unavailable>' "$f" && grep -q 'fs-destroy' "$f" && ok || bad "F271 $how library: ${f##*/} must say so and name the rule: $(cat "$f")"
  done
done
GUARD_SCRIPT=""

# --- OK: commands that must stay allowed ------------------------------------------------------------
allow OK "grep -rE 'a|gh pr merge|b' prompts"
allow OK "grep -nE 'psql|mysql|sqlite' tests/x.sh"
allow OK 'git commit -m "docs: note that gh pr merge is forbidden here"'
allow OK $'git commit -m "$(cat <<\'E\'\nit\'s about gh pr merge\n\ngh pr merge 5\nE\n)"'
allow OK $'cat > f <<\'JSON\'\ngh pr merge 5\nJSON'
allow OK $'gh pr create --title x --body-file - <<\'E\'\ndon\'t gh pr merge this\nE'
allow OK 'gh issue create --title pr --body "gh pr merge 5"'
allow OK 'psql "$DATABASE_URL" -c "SELECT count(*) FROM users"'
allow OK 'gh pr view 5 --json title -q .title'
allow OK 'rm -rf /tmp/{a,b}'  # soak-ok: text the guard judges; it never runs
allow OK 'setsid /root/harness/bin/run-build.sh p 1 K > /root/harness/logs/p.out 2>&1 &'
allow OK 'npm test </dev/null >/root/harness/logs/t.out'
allow OK '{ echo a; date; } > /root/harness/state/x.json'
allow OK 'for f in *.ts; do wc -l "$f"; done; echo ${x:-$(date)}'
allow OK '"$PY" -c "import json; print(1)" update x'
allow OK '$TOOL --version; "$BIN" build'
allow OK 'cd "$(mktemp -d)" && "$BIN" x --flag; "$SUPA" db list'
allow OK 'git config user.name x; git config --list'
deny ADV prisma-live-db '$X migrate reset'
allow OK 'D=$(mktemp -d); rm -rf "$D/x"; trap '"'rm -rf \"\$D\"'"' EXIT'
allow OK 'find /root/repos/x -name "*.sh" -exec grep -l foo {} +'
allow OK 'command -v gh; which vercel prisma'
allow OK $'python3 - <<\'E\'\nimport subprocess\nsubprocess.run(["git", "status"])\nE'
allow OK $'python3 - <<\'E\'\np = "docs/x.md"\nprint(open(p).read().replace("gh pr merge", "x"))\nE'
allow OK 'echo a && ls -la | sort | head -5; [ -f x ] && [[ $a == *.sh ]]'
allow OK 'bash -c "echo ok"; (cd /root/harness && ls); rm -rf build'

echo "iron-law-guard.bh-11952: $PASS pass, $FAIL fail"
[ "$FAIL" -eq 0 ]
