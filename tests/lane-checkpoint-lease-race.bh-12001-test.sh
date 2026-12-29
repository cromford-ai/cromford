#!/bin/bash
# tests/lane-checkpoint-lease-race.bh-12001-test.sh — a commit that lands while
# bin/lane-checkpoint.sh pushes must not block every later push (BH-12001).
# BH-8922 lost steps 4 to 8 of its build this way.
#
# A real worktree and a real bare origin. The race is made with a gh shim: the
# push helper reads the ticket's hold with gh AFTER the checkpoint read HEAD and
# BEFORE git pushes, so a commit made there is the commit of the incident.
#   L1  that commit does not end up as a stale lease: the next push lands
#   L2  a lease that is stale already heals when origin is an ancestor of HEAD
#   L3  a commit of another writer on origin is never overwritten
#   L4  the branch still has its upstream
set -uo pipefail
. "$(dirname "$0")/lib/scratch.sh" || exit 1
DIR=$(cd "$(dirname "$0")/.." && pwd)
LC="$DIR/bin/lane-checkpoint.sh"; BR=ticket/TK-1156
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); }
bad() { FAIL=$((FAIL+1)); echo "FAIL: lane-checkpoint-lease-race: $1"; }

export HOME="$T/home"; mkdir -p "$HOME" "$T/h/logs" "$T/h/flags" "$T/shim"
git config --global user.email harness@localhost
git config --global user.name harness
git config --global init.defaultBranch main
git config --global protocol.file.allow always
. "$DIR/tests/lib/hold-fixture.sh" || exit 1
hold_fixture_gh "$T/ghbin" || exit 1
cat > "$T/shim/gh" <<EOF
#!/bin/bash
if [ -e "$T/race" ]; then
  wt=\$(cat "$T/race"); rm -f "$T/race"
  git -C "\$wt" commit -q --allow-empty -m "step 3 (landed during the push)" >/dev/null 2>&1
fi
exec "$T/ghbin/gh" "\$@"
EOF
chmod +x "$T/shim/gh"; export PATH="$T/shim:$PATH"
printf 'project-5 example-org/project-5 - - 2 box-ts\n' > "$T/fleet.conf"; export FLEET_CONF="$T/fleet.conf"

N=0
fresh() { # a worktree on $BR with one commit that is on origin
  N=$((N+1)); ORIGIN="$T/origin$N.git"; WT="$T/wt$N"; BUILD="$T/build$N"
  git init --bare -q "$ORIGIN"; git init -q "$WT"; mkdir -p "$BUILD"
  printf '{"project":"project-5","ticket_id":"7","key":"TK-1156"}\n' > "$BUILD/job.json"
  git -C "$WT" commit -q --allow-empty -m base
  git -C "$WT" remote add origin "$ORIGIN"
  git -C "$WT" push -q -u origin main 2>/dev/null
  git -C "$WT" checkout -q -b "$BR"
}
work() { git -C "$WT" commit -q --allow-empty -m "$1"; }
CK() { CHECKPOINTS=1 HARNESS="$T/h" "$LC" "$BUILD" "$WT" "$BR" execute >/dev/null 2>&1; }
head_() { git -C "$WT" rev-parse HEAD; }
far() { git -C "$ORIGIN" rev-parse -q --verify "refs/heads/$BR"; }

# L1
fresh; work "step 2"; printf '%s\n' "$WT" > "$T/race"; CK; rc=$?
[ "$rc" = 0 ] && [ ! -e "$T/race" ] && ok || bad "L1: the raced checkpoint did not run (rc $rc)"
[ "$(git -C "$WT" log -1 --format=%s)" = "step 3 (landed during the push)" ] && ok || bad "L1: the shim made no commit during the push"
[ "$(git -C "$WT" rev-parse "refs/remotes/origin/$BR")" = "$(far)" ] && ok || bad "L1: the recorded origin head is not the head on origin"
work "step 4"; CK; rc=$?
[ "$rc" = 0 ] && [ "$(far)" = "$(head_)" ] && ok || bad "L1: the push after the race did not land (rc $rc): $(tail -1 "$BUILD/pipeline.log")"

# L4
[ "$(git -C "$WT" config "branch.$BR.merge")" = "refs/heads/$BR" ] && [ "$(git -C "$WT" config "branch.$BR.remote")" = origin ] && ok \
  || bad "L4: the branch has no upstream after a checkpoint"

# L2: origin is ahead of the recorded head, and all of it is ours.
fresh; work "step 2"; CK; old=$(head_); work "step 3"; CK; git -C "$WT" update-ref "refs/remotes/origin/$BR" "$old"
work "step 4"; CK; rc=$?
[ "$rc" = 0 ] && [ "$(far)" = "$(head_)" ] && ok || bad "L2: a stale lease on our own commit did not heal (rc $rc)"
[ "$(git -C "$WT" rev-parse "refs/remotes/origin/$BR")" = "$(head_)" ] && ok || bad "L2: the recorded origin head is not HEAD after the heal"

# L2b: origin already holds HEAD, and the record is old.
git -C "$WT" update-ref "refs/remotes/origin/$BR" "$old"; CK; rc=$?
[ "$rc" = 0 ] && [ "$(far)" = "$(head_)" ] && ok || bad "L2b: HEAD is on origin and the checkpoint failed (rc $rc)"

# L3: another writer pushed.
fresh; work "step 2"; CK
git clone -q -b "$BR" "$ORIGIN" "$T/other" 2>/dev/null; git -C "$T/other" commit -q --allow-empty -m "a lead's commit"; git -C "$T/other" push -q origin "$BR" 2>/dev/null
lead=$(far); work "step 3"; CK; rc=$?
[ "$rc" = 1 ] && [ "$(far)" = "$lead" ] && ok || bad "L3: another writer's commit was overwritten or the refusal was not said (rc $rc)"
# The same with the object in our clone: known, and still not an ancestor.
git -C "$WT" fetch -q origin "$BR"; work "step 4"; CK; rc=$?
[ "$rc" = 1 ] && [ "$(far)" = "$lead" ] && ok || bad "L3: with the other commit fetched it was overwritten (rc $rc)"
grep -q 'did NOT land' "$BUILD/pipeline.log" && ok || bad "L3: no line says that the push did not land"

echo "lane-checkpoint-lease-race: $PASS passed, $FAIL failed"
[ "$FAIL" = 0 ]
