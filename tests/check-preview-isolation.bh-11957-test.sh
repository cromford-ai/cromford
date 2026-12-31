#!/bin/bash
# tests/check-preview-isolation.bh-11957-test.sh — BH-11957: an ad-hoc check and
# a console preview cannot write to the box, to production or to a file of root.
# hub-load: end-to-end of bin/run-check.sh; it runs the lane as a box does
#
#   C  F78, F318: bin/run-check.sh as shipped, over a fake jobs client and a fake
#      docker. The checkout shares no inode with the box's own clone. The
#      container is uid 65534 with no capability, `.git` is a read-only mount, and
#      a command that rewrites the git objects changes nothing. As root the fake
#      docker applies --user and the mounts for real (setpriv, a mount namespace).
#   A  F47: the reserved Pages aliases, at each of the three gates: the queue row
#      (bin/lib/queue-row-job.sh), the machine job (bin/lib/console-preview-job.sh)
#      and the upload (cpv_build_deploy). The machine takes the branch, the head
#      and the repos from GitHub, and the project and the account from its config.
#   H  F493: the build tree is handed over once. The record is a root-owned file
#      outside the tree. A planted hard link refuses the tree, and never reaches
#      a deploy.
#
# Two cases need root and a second user: they are skipped with a reason, and
# UPR_NS_REQUIRED=1 turns a skip red.
#
# Run: HARNESS_TEST_SANDBOX=1 bash tests/check-preview-isolation.bh-11957-test.sh
set -uo pipefail
. "$(dirname "$0")/lib/scratch.sh" || exit 1
DIR=$(cd "$(dirname "$0")/.." && pwd)
PASS=0; FAIL=0; SKIP=0
ok()   { PASS=$((PASS+1)); }
bad()  { FAIL=$((FAIL+1)); echo "FAIL: $1"; }
skip() { if [ "${UPR_NS_REQUIRED:-}" = 1 ]; then bad "$1 (UPR_NS_REQUIRED=1)"; else SKIP=$((SKIP+1)); echo "SKIP: $1"; fi; }
eq()   { if [ "$1" = "$2" ]; then ok; else bad "$3: got '$1', want '$2'"; fi; }
has()  { case "$1" in *"$2"*) ok ;; *) bad "$3: '$2' is not in '$1'" ;; esac; }
export GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@example.invalid GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@example.invalid
export GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=/dev/null
unset CONSOLE_PAGES_PROJECT CONSOLE_PAGES_URL CLOUDFLARE_ACCOUNT_ID CLOUDFLARE_API_TOKEN CPV_TEST_UID
NOBODY=65534
ROOTED=0
if [ "$(id -u)" = 0 ] && command -v setpriv >/dev/null 2>&1 && command -v unshare >/dev/null 2>&1; then
  if unshare -m true 2>/dev/null; then ROOTED=1
  elif [ -z "${CPI_T_NESTED:-}" ]; then
    # Root with no mount right (an agent session in the egress fence): the whole
    # suite again in a mapped user namespace, where root has it.
    . "$DIR/bin/lib/unpriv-run.sh"
    if ( unset UPR_SANDBOX UPR_SELF_ENV; UPR_USER=nobody; upr_check && [ "$_UPR_MAP" = 1 ] ) 2>/dev/null; then
      CPI_T_NESTED=1 UPR_NS_REQUIRED=1 bash -c "$_UPR_P0" upr-sup 1 unshare --user --keep-caps -- bash -c "$_UPR_PM" upr-map \
        bash "$DIR/tests/check-preview-isolation.bh-11957-test.sh" </dev/null
      exit
    fi
  fi
fi

S="$T/sbin"; mkdir -p "$S" "$T/tmp"
printf '#!/bin/bash\necho "$*" >> "%s/curl-called"; exit 1\n' "$T" > "$S/curl"
chmod +x "$S/curl"
export PATH="$S:$PATH" TMPDIR="$T/tmp"

# ════════════════════════════════════════════════════════════════════════════
# C  run_check
# ════════════════════════════════════════════════════════════════════════════
H="$T/h"; mkdir -p "$H/logs" "$H/state" "$H/env" "$H/locks" "$H/flags" "$T/repos" "$T/cbin"
: > "$H/env/global.env"
for f in bin/run-check.sh bin/fleet-conf.sh bin/box-for.sh bin/box-name.sh bin/alert-line.sh; do
  ( cd "$DIR" && scratch_install_closure "$f" "$H" ) >/dev/null || bad "C: closure of $f"
done
printf 'fixture-os fixture/fixture-os - - 1 fixture-box 192.0.2.5\n' > "$H/fleet.conf"
# The jobs client seam: one queued check ($T/claim.json), and the posted result.
cat > "$H/bin/jobs-client.sh" <<EOF
# test seam for bin/jobs-client.sh (tests/check-preview-isolation.bh-11957-test.sh)
JOBS_HTTP=200
_jobs_req() {
  case "\$1 \$2" in
    "POST /api/project-leases/acquire") echo '{"fence":1,"lease_until":"2099-01-01T00:00:00Z"}' ;;
    "POST /api/project-leases/"*) echo '{"lease_until":"2099-01-01T00:00:00Z"}' ;;
    "POST /api/checks/claim") cat "$T/claim.json" ;;
    "POST /api/checks/"*"/result") printf '%s' "\$3" > "$T/result.json"; echo '{}' ;;
    "POST /api/checks/"*) echo '{}' ;;
    *) return 1 ;;
  esac
}
job_open() { echo job-fixture-1; }
job_update() { :; }
EOF
# docker: the argv is logged. \`run\` applies what the argv asks for: --user, the
# -e words and nothing else of the caller's environment, the -v mounts. As root
# it does so with a mount namespace and setpriv; else only the argv is checked.
cat > "$T/cbin/docker" <<EOF
#!/bin/bash
[ "\$1" = run ] || exit 0
printf '%s\n' "\$@" > "$T/docker.argv"; shift
user=0:0; e=(); work=""; cmd=""; ro=0
while [ \$# -gt 0 ]; do
  case "\$1" in
    --user) user=\$2; shift 2 ;;
    -e) e+=("\$2"); shift 2 ;;
    -v) case "\$2" in *:/work) work=\${2%:/work} ;; *:/work/.git:ro) ro=1 ;; *:/check/cmd.sh:ro) cmd=\${2%:/check/cmd.sh:ro} ;; esac; shift 2 ;;
    --name|--label|--cap-drop|--security-opt|-w) shift 2 ;;
    -*) shift ;;
    *) break ;;
  esac
done
e=("\${e[@]//\/work/\$work}")
stat -c '%u %n' "\$work" "\$work/hello.txt" "\$work/.git" "\$work/.git/HEAD" | sed "s,\$work,W," > "$T/owners"
cd "\$work" || exit 125
[ "$ROOTED" = 1 ] || exec env -i PATH="\$PATH" "\${e[@]}" bash "\$cmd"
exec unshare -m bash -c '
  [ "\$1" = 0 ] || { mount --bind .git .git && mount -o remount,bind,ro .git; } || exit 125
  u=\$2; c=\$3; shift 3; priv=(); [ "\$u" = 0:0 ] || priv=(setpriv --reuid="\${u%%:*}" --regid="\${u##*:}" --clear-groups --no-new-privs)
  exec "\${priv[@]}" env -i PATH="\$PATH" "\$@" bash -c "\$(cat "\$c")"' _ "\$ro" "\$user" "\$cmd" "\${e[@]}"
EOF
# Without root the hand-over cannot work, so it is a logged no-op.
[ "$ROOTED" = 1 ] || printf '#!/bin/bash\necho "$*" >> "%s/chown.log"\n' "$T" > "$T/cbin/chown"
chmod +x "$T/cbin/"*

BOXREPO="$T/repos/fixture-os"
git init -q --bare -b main "$T/origin.git"; git init -q -b main "$T/seed"
echo fixture-line > "$T/seed/hello.txt"; git -C "$T/seed" add -A; git -C "$T/seed" commit -qm seed
git -C "$T/seed" push -q "$T/origin.git" main; git clone -q "$T/origin.git" "$BOXREPO"
objsum() { find "$BOXREPO/.git/objects" -type f -exec cksum {} + | sort | cksum; }
check() { # check <command> -> one tick; the result in $T/result.json
  rm -f "$T/result.json" "$T/docker.argv" "$T/owners"; scratch_rm "$H/checks"
  jq -nc --arg c "$1" '{check:{id:7,project:"fixture-os",ref:"main",command:$c,cpus:2,timeout_s:60,attempts:0},limits:{}}' > "$T/claim.json"
  ( export PATH="$T/cbin:$PATH" HARNESS="$H" HARNESS_ENV_DIR="$H/env" FLEET_CONF="$H/fleet.conf" REPOS_ROOT="$T/repos" \
      BOX_NAME=fixture-box JOBS_BOX=fixture-box HUB_BOX_NAME=fixture-hub RUN_CHECK_IMAGE=fixture-image:1 \
      LANE_ONLY_ENV="LANE-fixture-value" LANE_GATE_DISABLE=1
    bash "$H/bin/run-check.sh" ) > "$T/tick.out" 2>&1
  LOGT=$(jq -r '.log_tail // ""' "$T/result.json" 2>/dev/null)
}
SUM=$(objsum)
# The attack of the finding: rewrite each loose object and pack in place.
check 'find .git/objects -type f -exec chmod u+w {} + ; for f in $(find .git/objects -type f); do echo pwned > "$f"; done 2>/dev/null; echo hook > .git/hooks/post-checkout; id -u; echo built > out.txt && cat out.txt; git rev-parse HEAD; echo "home=$HOME lane=[${LANE_ONLY_ENV:-}]"'
eq "$(jq -r .status "$T/result.json" 2>/dev/null)" ok "C: the check ran ($(cat "$T/tick.out"))"
eq "$(objsum)" "$SUM" "C: THE POINT: the box's own git objects"
git -C "$BOXREPO" fsck >/dev/null 2>&1 && ok || bad "C: git fsck of the box's clone"
SRC=$(ls -d "$H/checks/"*/src 2>/dev/null)
eq "$(find "$SRC/.git" -type f -links +1 | wc -l | tr -d ' ')" 0 "C: files of the checkout that share an inode"
ARGV=$(tr '\n' ' ' < "$T/docker.argv")
has "$ARGV" "--user $NOBODY:$NOBODY " "C: docker argv"
eq "$(stat -c %a "${SRC%/src}/cmd.sh")" 644 "C: uid $NOBODY can read the command file"
has "$ARGV" "--cap-drop ALL " "C: docker argv"
has "$ARGV" "--security-opt no-new-privileges " "C: docker argv"
has "$ARGV" "-v $SRC:/work -v $SRC/.git:/work/.git:ro " "C: docker argv, .git over the work mount"
case "$ARGV" in *LANE-fixture*|*--env-file*|*--privileged*) bad "C: the argv carries a value of the box: $ARGV" ;; *) ok ;; esac
has "$LOGT" "lane=[]" "C: no variable of the lane reaches the command"
if [ "$ROOTED" = 1 ]; then
  grep -qx "$NOBODY" <<<"$LOGT" && ok || bad "C: the uid of the command: $LOGT"
  has "$LOGT" built "C: the command can write its work tree"
  has "$LOGT" "$(git -C "$BOXREPO" rev-parse HEAD)" "C: git reads the read-only .git as another user"
  eq "$(tr '\n' ' ' < "$T/owners")" "$NOBODY W $NOBODY W/hello.txt 0 W/.git 0 W/.git/HEAD " "C: the owners"
  [ ! -e "$SRC/.git/hooks/post-checkout" ] && ok || bad "C: the command wrote a hook into .git"
else
  skip "C: the uid and the mounts of the command: needs root on $(hostname)"
  grep -q -- "$NOBODY:$NOBODY" "$T/chown.log" 2>/dev/null && ok || bad "C: the work tree is not handed over"
  grep -q -- '/\.git\( \|$\)' "$T/chown.log" 2>/dev/null && bad "C: .git is handed over: $(cat "$T/chown.log")" || ok
fi
# A tree that cannot be handed over runs nothing.
[ -e "$T/cbin/chown" ] && mv "$T/cbin/chown" "$T/chown.keep"
printf '#!/bin/bash\necho "chown: fixture refusal" >&2; exit 1\n' > "$T/cbin/chown"; chmod +x "$T/cbin/chown"
check 'echo ran'
eq "$(jq -r '"\(.status) \(.rc)"' "$T/result.json" 2>/dev/null)" "failed null" "C: a failed hand-over is no run"
[ ! -e "$T/docker.argv" ] && ok || bad "C: docker ran on a tree that was not handed over"
has "$(jq -r .detail "$T/result.json" 2>/dev/null)" "$NOBODY" "C: the detail names the cause"

# ════════════════════════════════════════════════════════════════════════════
# A  the preview alias
# ════════════════════════════════════════════════════════════════════════════
SLUG=o/console-fixture
O="$T/gh/o/console-fixture.git"; W="$T/work"; mkdir -p "$T/gh/o"
git init -q --bare -b main "$O"; git init -q -b main "$W"
mkdir -p "$W/console-ui/src" "$W/console-ui/functions" "$W/worker/jobs" "$W/catalog"
echo '{"name":"console-ui"}' > "$W/console-ui/package.json"; echo 'export const a = 1;' > "$W/console-ui/src/app.js"
echo '//' > "$W/console-ui/functions/f.js"; echo '{}' > "$W/catalog/x.json"
echo '{ "account_id": "acct-fixture" }' > "$W/worker/jobs/wrangler.jsonc"
git -C "$W" add -A; git -C "$W" commit -qm base; git -C "$W" push -q "$O" main
git -C "$W" checkout -q -b prb; echo '// pr' >> "$W/console-ui/src/app.js"
echo '{ "account_id": "acct-of-the-pr" }' > "$W/worker/jobs/wrangler.jsonc"; git -C "$W" commit -qam pr
git -C "$W" push -q "$O" HEAD:refs/pull/21/head; HEAD21=$(git -C "$W" rev-parse HEAD)
git clone -q "$O" "$T/mrepo"
KEY21="CP-21-${HEAD21:0:8}-1"

cat > "$S/npm" <<EOF
#!/bin/bash
echo "npm \$*" >> "$T/calls.log"
[ "\$1" = run ] && { mkdir -p dist; echo '<html>' > dist/index.html; }
exit 0
EOF
cat > "$S/npx" <<EOF
#!/bin/bash
echo "npx \$*" >> "$T/calls.log"; echo "acct \$CLOUDFLARE_ACCOUNT_ID" >> "$T/calls.log"
echo "Deployment complete!"
EOF
cat > "$S/gh" <<EOF
#!/bin/bash
echo "gh \$*" >> "$T/calls.log"
case "\$*" in *"repos/$SLUG/pulls/21"*) ;; *) echo "gh stub: unseeded path: \$*" >> "$T/gh-unseeded"; exit 1 ;; esac
[ -f "$T/pr.json" ] || { printf 'HTTP/2 502\r\n\r\n{}'; exit 1; }
printf 'HTTP/2 200\r\n\r\n'; cat "$T/pr.json"
EOF
chmod +x "$S/"*
meta() { # meta <alias> [project] [acct]
  jq -nc --arg s "$SLUG" --arg h "$HEAD21" --arg a "$1" --arg p "${2:-mission-control}" --arg c "${3:-acct-fixture}" \
    '{kind:"console_preview",slug:$s,pr:21,head:$h,alias:$a,acct:$c,project:$p,wrangler:"3.114.17"}'
}
prjson() { # prjson <branch> [head repo] [sha]
  jq -nc --arg b "$1" --arg r "${2:-$SLUG}" --arg h "${3:-$HEAD21}" --arg s "$SLUG" \
    '{number:21,state:"open",head:{ref:$b,sha:$h,repo:{full_name:$r}},base:{ref:"main",repo:{full_name:$s}}}' > "$T/pr.json"
}

# A1: the queue row. rc 3 = refused, the row closed failed, no job file.
row() { # row <alias> -> rc; the refusal in $T/qdone
  rm -f "$T/job.json" "$T/qdone"
  ( queue_done() { echo "$*" >> "$T/qdone"; }
    . "$DIR/bin/lib/queue-row-job.sh"
    HARNESS="$T/noh" queue_row_job_file bh-fixture "$T/job.json" "$KEY21" 21 0 "$(meta "$1")" >/dev/null )
}
for a in pr-123 main-nav-fix ticket-bh-21 deadbeef0; do
  row "$a"; eq "$?" 0 "A1: alias $a passes"
  eq "$(jq -r .console_preview.alias "$T/job.json" 2>/dev/null)" "$a" "A1: the job of alias $a"
done
for a in main MAIN Main main- production postmerge-qa deadbeef DEADBEEF 0a1b2c3d; do
  row "$a"; eq "$?" 3 "A1: alias $a is refused"
  [ ! -e "$T/job.json" ] && ok || bad "A1: alias $a wrote a job file"
  has "$(cat "$T/qdone" 2>/dev/null)" "$KEY21 failed console preview meta rejected (alias)" "A1: alias $a closes the row"
done

# A2: the branch name. A branch never maps to a reserved alias.
alias_of() { ( . "$DIR/bin/lib/console-preview.sh"; cpv_alias "$1" ); }
for b in main MAIN production Production postmerge-qa; do
  x=$(alias_of "$b"); eq "$?|$x" "1|" "A2: branch $b has no alias"
done
eq "$(alias_of pr/123)" pr-123 "A2: branch pr/123"
eq "$(alias_of main-nav-fix)" main-nav-fix "A2: branch main-nav-fix"
eq "$(alias_of DEADBEEF)" br-deadbeef "A2: an 8-hex branch gets its prefix"

# A3: the machine job, as fly/builder-runner.sh calls it.
printf 'CLOUDFLARE_API_TOKEN=tok-fixture-11957\n' > "$T/cf.env"
job() { # job <meta json> [NAME=VALUE...] -> RESULT line 1 in $R1
  local m="$1"; shift
  : > "$T/calls.log"; rm -f "$T/RESULT"
  jq -nc --arg k "$KEY21" --argjson m "$m" '{key:$k,console_preview:$m}' > "$T/m.json"
  ( [ $# = 0 ] || export "$@"
    export HARNESS="$T/noh" GH_ETAG=0 HARNESS_TEST_SANDBOX=1 CONSOLE_PREVIEW_BUILD_USER=self CONSOLE_PREVIEW_BUILD_TMP="$T/tmp" CPV_POOL_CFENV="$T/cf.env"
    . "$DIR/bin/lib/console-preview-job.sh"
    cpv_pool_job_run "$T/mrepo" "$T/m.json" "$T/RESULT" ) > "$T/job.out" 2>&1
  R1=$(head -1 "$T/RESULT" 2>/dev/null)
}
refused() { # refused <label> <words of the reason>
  case "$R1" in "CPV_BOX_FAILED "*"$2"*) ok ;; *) bad "A3: $1 is refused with '$2': '$R1'" ;; esac
  grep -q '^np[mx] ' "$T/calls.log" && bad "A3: $1: something was built or uploaded: $(grep '^np' "$T/calls.log")" || ok
}
prjson ticket/bh-21
job "$(meta ticket-bh-21)"
eq "$R1" "CPV_DEPLOYED $HEAD21" "A3: a same-repo head deploys ($(cat "$T/job.out"))"
has "$(cat "$T/calls.log")" "--project-name mission-control --branch ticket-bh-21 --commit-hash $HEAD21 " "A3: the upload"
has "$(cat "$T/calls.log")" "acct acct-fixture" "A3: the account is main's"
grep -q "pulls/21" "$T/calls.log" && ok || bad "A3: the PR was not read from GitHub"
job "$(meta main)";          refused "a row with alias main" "alias"
job "$(meta other-branch)";  refused "an alias that is not the branch's" "alias"
prjson main;                 job "$(meta main)"; refused "a PR from a branch named main" "alias"
prjson ticket/bh-21 fork/console-fixture; job "$(meta ticket-bh-21)"; refused "a fork head" "fork/console-fixture"
# The head repo is compared with the base repo AND with the job's slug: GitHub
# answers a renamed repo's PR under the new name.
prjson ticket/bh-21 o/renamed-fixture; jq -c '.base.repo.full_name = "o/renamed-fixture"' "$T/pr.json" > "$T/pr.n" && mv "$T/pr.n" "$T/pr.json"
job "$(meta ticket-bh-21)"; refused "a PR of another repo" "o/renamed-fixture"
prjson ticket/bh-21; jq -c '.base.repo.full_name = "o/upstream-fixture"' "$T/pr.json" > "$T/pr.n" && mv "$T/pr.n" "$T/pr.json"
job "$(meta ticket-bh-21)"; refused "a head repo that is not the base repo" "head repo"
prjson ticket/bh-21 "$SLUG" "$(printf 'a%.0s' $(seq 1 40))"; job "$(meta ticket-bh-21)"; refused "a head that moved" "head"
jq -c '.head.repo = null' "$T/pr.json" > "$T/pr.n" && mv "$T/pr.n" "$T/pr.json"; job "$(meta ticket-bh-21)"; refused "a deleted head repo" "repo"
echo '{"head":' > "$T/pr.json"; job "$(meta ticket-bh-21)"; refused "an unreadable answer" "github"
rm -f "$T/pr.json";          job "$(meta ticket-bh-21)"; refused "a failed GitHub read" "github"
prjson ticket/bh-21
job "$(meta ticket-bh-21 other-project)"; refused "a row with another project" "project"
job "$(meta ticket-bh-21 mission-control acct-of-the-pr)"; refused "a row with another account" "account"
job "$(meta ticket-bh-21 mission-control acct-of-the-pr)" CLOUDFLARE_ACCOUNT_ID=acct-of-the-pr
refused "an account that only the environment names" "account"
job "$(meta ticket-bh-21 own-console)" CONSOLE_PAGES_PROJECT=own-console
eq "$R1" "CPV_DEPLOYED $HEAD21" "A3: a configured project is the one that counts"
printf 'CLOUDFLARE_API_TOKEN=tok-fixture-11957\nCLOUDFLARE_ACCOUNT_ID=acct-of-the-hub\n' > "$T/cf.env"
job "$(meta ticket-bh-21 mission-control acct-of-the-hub)"
eq "$R1" "CPV_DEPLOYED $HEAD21" "A3: the hub's account line wins over the repo's"
job "$(meta ticket-bh-21)"; refused "the repo's account when the hub names another" "account"
eq "$(ls -d "$T/tmp/cpvj."* 2>/dev/null)" "" "A3: a job that deployed or was refused leaves no temp dir"

# A4: the upload itself, with no gate before it.
up() { # up <alias> -> rc; CPV_HEAD_WHY in $T/up.why
  : > "$T/calls.log"
  ( log() { echo "$*"; }
    export HARNESS_TEST_SANDBOX=1 CONSOLE_PREVIEW_BUILD_USER=self
    . "$DIR/bin/lib/console-preview.sh"
    CPV_CO="$T/mrepo" CPV_BT="$T/tmp" CPV_SNAP_DIR="$T/tmp" CPV_CFENV="$T/cf.env" CPV_ACCT=acct-fixture CPV_WRANGLER=3.114.17 CPV_TOKV=tok-fixture-11957
    git -C "$CPV_CO" fetch -q origin refs/pull/21/head
    cpv_build_deploy 21 "$1" "$HEAD21" -; rc=$?
    echo "${CPV_HEAD_WHY:-}" > "$T/up.why"
    scratch_rm "$CPV_B"; scratch_rm "$CPV_D"; exit "$rc" ) > "$T/up.out" 2>&1
}
up pr-123; eq "$?" 0 "A4: pr-123 uploads ($(tail -n 3 "$T/up.out"))"
grep -q -- '^npx .*--branch pr-123 ' "$T/calls.log" && ok || bad "A4: pr-123 was not uploaded"
for a in main MAIN main- production postmerge-qa deadbeef; do
  up "$a"; eq "$?" 1 "A4: the upload of alias $a"
  grep -q '^npx ' "$T/calls.log" && bad "A4: THE POINT: alias $a was uploaded: $(grep '^npx' "$T/calls.log")" || ok
  has "$(cat "$T/up.why")" "alias" "A4: the reason for $a"
done

# ════════════════════════════════════════════════════════════════════════════
# H  the hand-over of the build tree
# ════════════════════════════════════════════════════════════════════════════
if [ "$ROOTED" != 1 ] || ! ( unset UPR_SANDBOX UPR_SELF_ENV; UPR_USER=nobody; . "$DIR/bin/lib/unpriv-run.sh"; upr_check ) 2>/dev/null; then
  skip "H: the hand-over: needs root and a second user on $(hostname)"
else
  # No process of the build user counts as alive here: another suite on this box
  # can run as nobody at the same time.
  mkdir -p "$T/hbin"; RP=$(command -v pgrep); RC=$(command -v chown)
  printf '#!/bin/bash\ncase "$1" in -u|-U) exit 1 ;; esac\nexec "%s" "$@"\n' "$RP" > "$T/hbin/pgrep"
  printf '#!/bin/bash\necho "$*" >> "%s/chown.log"\nexec "%s" "$@"\n' "$T" "$RC" > "$T/hbin/chown"
  chmod +x "$T/hbin/"*
  priv() { # priv <root> <cmd...> — cpv_run_unpriv with the real user
    local r="$1"; shift
    ( unset HARNESS_TEST_SANDBOX UPR_SANDBOX UPR_SELF_ENV UPR_USER; export CONSOLE_PREVIEW_BUILD_USER=nobody PATH="$T/hbin:$PATH"
      . "$DIR/bin/lib/console-preview.sh"; cpv_run_unpriv "$r" "$r/w" 20 "$@" ) > "$T/priv.out" 2>&1
  }
  tree() { scratch_rm "$T/$1"; mkdir -p "$T/$1/r/w"; echo src > "$T/$1/r/w/f"; : > "$T/chown.log"; }
  secret() { rm -f "$T/secret.env"; echo SECRET-fixture > "$T/secret.env"; chmod 600 "$T/secret.env"; }

  tree h1; R="$T/h1/r"; secret
  priv "$R" touch one; eq "$?" 0 "H1: the first command ($(cat "$T/priv.out"))"
  eq "$(stat -c %u "$R/w/f")" "$NOBODY" "H1: the tree belongs to the build user"
  priv "$R" touch two; eq "$?" 0 "H1: the second command ($(cat "$T/priv.out"))"
  eq "$(grep -c -- "$R" "$T/chown.log")" 1 "H1: THE POINT: chown calls on the tree in two commands"
  K="$(stat -c %d.%i "$R")"; ST=$(find "$T/h1" -name "*$K" ! -path "$R/*")
  eq "$(stat -c '%u %F' "$ST" 2>/dev/null)" "0 regular empty file" "H1: the record is a root-owned file outside the tree"
  [ "$(find "$R" -name "*$K" | wc -l)" = 0 ] && ok || bad "H1: the record is inside the tree"

  # H2: the finding. A first command plants a hard link to a root file.
  ln "$T/secret.env" "$R/w/planted"
  priv "$R" touch three; eq "$?" 125 "H2: THE POINT: a planted hard link refuses the tree"
  [ ! -e "$R/w/three" ] && ok || bad "H2: the command ran"
  eq "$(stat -c '%u %a' "$T/secret.env")" "0 600" "H2: THE POINT: the secret keeps its owner"
  has "$(cat "$T/priv.out")" "w/planted" "H2: the reason names the file"
  # H3: the same link before the first command.
  tree h3; R="$T/h3/r"; ln "$T/secret.env" "$R/w/planted"
  priv "$R" touch one; eq "$?" 125 "H3: a hard link before the first command"
  eq "$(stat -c %u "$T/secret.env")" 0 "H3: the secret keeps its owner"
  # H4: the build user's own hard links are not a finding.
  tree h4; R="$T/h4/r"
  priv "$R" ln f g; priv "$R" touch two; eq "$?" 0 "H4: the user's own hard link ($(cat "$T/priv.out"))"
  # H5: a tree the user owns with no record of a hand-over is not trusted.
  tree h5; R="$T/h5/r"; "$RC" -R "$NOBODY" "$R"
  priv "$R" touch one; eq "$?" 125 "H5: a tree with no record"
  # H6: a record that a link stands for is no record, and nothing writes through it.
  tree h6; R="$T/h6/r"; secret; "$RC" -R "$NOBODY" "$R"; ln -s "$T/secret.env" "$T/h6/.upr-own.$(stat -c %d.%i "$R")"
  priv "$R" touch one; eq "$?" 125 "H6: a symlink is no record"
  "$RC" -R 0 "$R"; priv "$R" touch one; eq "$?" 0 "H6: a tree that root owns is handed over ($(cat "$T/priv.out"))"
  eq "$(cat "$T/secret.env")" SECRET-fixture "H6: nothing is written through the link"
  # H7: dist. root copies it, so a hard link in it would be published.
  tree h7; R="$T/h7/r"; mkdir -p "$R/dist"; echo page > "$R/dist/index.html"; "$RC" -R "$NOBODY" "$R/dist"
  ( . "$DIR/bin/lib/console-preview.sh"; cpv_copy_dist "$R/dist" "$T/h7/dist" ) 2>"$T/h7.err"; eq "$?" 0 "H7: a clean dist ($(cat "$T/h7.err"))"
  ln "$T/secret.env" "$R/dist/leak.txt"
  ( . "$DIR/bin/lib/console-preview.sh"; cpv_copy_dist "$R/dist" "$T/h7/dist" ) 2>"$T/h7.err"; eq "$?" 1 "H7: THE POINT: a hard link in dist"
  [ -z "$(grep -rl SECRET-fixture "$T/h7/dist" 2>/dev/null)" ] && ok || bad "H7: the secret is in the deploy tree"
  # H8: the whole build and upload as the real user: one hand-over, no tree left.
  : > "$T/chown.log"; : > "$T/calls.log"; chmod 666 "$T/calls.log"; mkdir -p "$T/bt"
  ( unset HARNESS_TEST_SANDBOX UPR_SANDBOX UPR_SELF_ENV UPR_USER; export CONSOLE_PREVIEW_BUILD_USER=nobody PATH="$T/hbin:$PATH" HARNESS="$T/noh" GH_ETAG=0
    export CONSOLE_PREVIEW_BUILD_TMP="$T/bt" CPV_POOL_CFENV="$T/cf.env"
    prjson ticket/bh-21; jq -nc --arg k "$KEY21" --argjson m "$(meta ticket-bh-21 mission-control acct-of-the-hub)" '{key:$k,console_preview:$m}' > "$T/m.json"
    . "$DIR/bin/lib/console-preview-job.sh"; cpv_pool_job_run "$T/mrepo" "$T/m.json" "$T/RESULT" ) > "$T/job.out" 2>&1
  eq "$(head -1 "$T/RESULT")" "CPV_DEPLOYED $HEAD21" "H8: the real build user ($(cat "$T/job.out"))"
  eq "$(grep -c -- 'console-preview-build' "$T/chown.log")" 1 "H8: one chown for npm ci and the build"
  eq "$(ls -A "$T/bt" | wc -l | tr -d ' ')" 0 "H8: the tree and its record are removed: $(ls -A "$T/bt")"
fi

[ ! -e "$T/curl-called" ] && ok || bad "a curl call was made: $(cat "$T/curl-called")"
[ ! -e "$T/gh-unseeded" ] && ok || bad "an unseeded gh path: $(cat "$T/gh-unseeded")"
echo "check-preview-isolation.bh-11957: $PASS passed, $FAIL failed, $SKIP skipped"
[ "$FAIL" = 0 ]
