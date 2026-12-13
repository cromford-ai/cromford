#!/bin/bash
# tests/prequeue-restamp-missing-commit.bh-11723-test.sh — BH-11723: the
# conductor's restamp step (pq_restamp -> _pq_rs_run -> sr_plan) on a hub copy
# (a blob:none partial clone) that lost an ancestor commit its commit-graph
# still names. Before: `sr_plan refused: schema-restamp: no merge-base of ...`,
# the PR held, and an alert that blamed a stale fragment.
#
#   S1  sr_plan on the broken copy: rc 2, the stderr line names the full sha
#   S2  sr_plan on unrelated histories: the old line, byte-equal
#   R1  pq_restamp on a broken copy whose server has the commit: one gitrepair
#       line, one GIT_REPAIR fetched line, answer `none` (not held)
#   R2  a healthy copy: no gitrepair line, no GIT_REPAIR line, answer `none`
#   R3  the server lacks the commit: `held ...` names the sha; exactly one
#       GIT_OBJECT_MISSING alert naming the copy and the sha; no SCHEMA_RESTAMP alert
#   R4  R3 a second tick: no second fetch, no second alert
#   R5  an ambient credential helper in the copy is not called while sr_plan runs
#   R6  MC_GIT_REPAIR_FETCH_SECS=1 and a server that hangs: `failed ... timed out`, alert
#   R7  an sr_plan name collision keeps the old SCHEMA_RESTAMP alert text, byte-equal
#   M1  mutation: with gmc_sha answering no sha, R1 holds (the repair is what passes it)
# Real git over file:// only; the mc_* conductor helpers are stubs.
# Run from anywhere: HARNESS_TEST_SANDBOX=1 bash tests/prequeue-restamp-missing-commit.bh-11723-test.sh
set -uo pipefail
. "$(dirname "$0")/lib/scratch.sh" || exit 1
DIR=$(cd "$(dirname "$0")/.." && pwd)
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); }
bad() { FAIL=$((FAIL+1)); echo "FAIL: $1"; }
command -v python3 >/dev/null || { echo "python3 missing — skipping"; exit 0; }

export GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@example.invalid GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@example.invalid
export GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=/dev/null GIT_TERMINAL_PROMPT=0
# The hub runs git 2.43, where a commit the commit-graph names but the object
# database lacks fails every walk. git 2.44+ turned that check off by default
# (GIT_COMMIT_GRAPH_PARANOIA=0) and walks the graph alone, so the fixture's
# removed commit would not break merge-base on a newer git (the CI runner).
# Pin the 2.43 behaviour so the fixture reproduces the hub on every git version.
export GIT_COMMIT_GRAPH_PARANOIA=1
export SR_NOW_EPOCH
SR_NOW_EPOCH=$(date -u -d '2026-10-15 09:00' +%s)

# shellcheck source=bin/lib/schema-restamp.sh
. "$DIR/bin/lib/schema-restamp.sh" || { echo "FAIL: cannot source bin/lib/schema-restamp.sh"; exit 1; }
# shellcheck source=bin/lib/mc-prequeue.d/restamp.sh
. "$DIR/bin/lib/mc-prequeue.d/restamp.sh" || { echo "FAIL: cannot source bin/lib/mc-prequeue.d/restamp.sh"; exit 1; }

SLUG=o/r; NUM=31; SD=worker/jobs/schema.d
O="$T/origin.git"; O2="$T/lacks.git"; W="$T/work"; CL="$T/repos/proj"
export MC_STATE_DIR="$T/state" MC_REPOS="$T/repos"
ATT="$T/att"; LOG="$T/log"; ALERTS="$T/alerts"

# ── stubs: the conductor helpers the hook reads ──
mc_log() { echo "$*" >> "$LOG"; }
mc_attempt_has() { grep -qxF "$1" "$ATT" 2>/dev/null; }
mc_attempt_put() { echo "$1" >> "$ATT"; }
mc_attempt_lines() { : > "$3"; awk -v ks="$1" -v k="$2" 'BEGIN { n = split(ks, a, "|"); for (i = 1; i <= n; i++) m[a[i]] = 1 } ($1 in m) && $2 == k' "$ATT" > "$3"; [ -s "$3" ] || return 2; }
mc_attempt_clear() { grep -vxF "$1 $2 $3" "$ATT" > "$ATT.tmp"; mv -f "$ATT.tmp" "$ATT"; }
mc_alert() { printf 'key=%s st=%s crit=%s line=%s\n' "$1" "$2" "${4:-}" "$3" >> "$ALERTS"; }
mc_git_locked() { shift; "$@"; }
mc_funnel_repo() { MC_REMOTE="$O"; MC_FUNNEL_WT="$CL"; return 0; }
mc_git_auth_clear() { return 0; }
mc_pool_rebase_enabled() { return 1; }
lane_knob() { return 0; }

# seed <pr-fragment...> [-- broken] — origin: c0, base (adds 202610140000),
#   the PR branch `pr` adds <pr-fragment>s, main then gains 202610150259. The
#   copy $CL is a blob:none clone with its commit-graph written; with `broken`
#   every pack is unpacked to loose objects and the base commit (the merge-base)
#   is deleted. $O2 is a server with the same refs that lacks that commit.
seed() {
  local broken=0 f p; local -a frags=()
  for f in "$@"; do [ "$f" = broken ] && broken=1 || frags+=("$f"); done
  for p in "$O" "$O2" "$W" "$CL" "$T/packs" "$MC_STATE_DIR"; do scratch_rm "$p" 2>/dev/null; done
  : > "$ATT"; : > "$LOG"; : > "$ALERTS"; rm -f "$T/helper.hit" "$T/uploadpack.n"
  unset MC_GIT_REPAIR_FETCH_SECS
  mkdir -p "$W/$SD"; git -C "$W" init -q -b main
  echo r > "$W/README"; git -C "$W" add -A; git -C "$W" commit -qm c0
  printf 'CREATE TABLE z (id INTEGER);\n' > "$W/$SD/202610140000-bh-0-z.sql"
  git -C "$W" add -A; git -C "$W" commit -qm base; BASESHA=$(git -C "$W" rev-parse HEAD)
  git -C "$W" checkout -qb pr
  for f in "${frags[@]}"; do printf 'CREATE TABLE t (id INTEGER);\n' > "$W/$SD/$f"; done
  git -C "$W" add -A; git -C "$W" commit -qm pr; HEADSHA=$(git -C "$W" rev-parse HEAD)
  git -C "$W" checkout -q main
  printf 'CREATE TABLE a (id INTEGER);\n' > "$W/$SD/202610150259-bh-1-a.sql"
  git -C "$W" add -A; git -C "$W" commit -qm main-a; MAINSHA=$(git -C "$W" rev-parse main)
  git init -q --bare -b main "$O"; git -C "$W" push -q "$O" main pr
  git -C "$O" config uploadpack.allowFilter true; git -C "$O" config uploadpack.allowAnySHA1InWant true
  mkdir -p "$MC_REPOS"; git clone -q --filter=blob:none "file://$O" "$CL"
  git -C "$CL" fetch -q origin pr:refs/remotes/origin/pr
  git -C "$CL" commit-graph write --reachable
  if [ "$broken" = 1 ]; then
    mkdir -p "$T/packs"; mv "$CL/.git/objects/pack/"* "$T/packs/"
    for p in "$T/packs/"*.pack; do git -C "$CL" unpack-objects -q < "$p"; done
    rm -f "$CL/.git/objects/${BASESHA:0:2}/${BASESHA:2}"
  fi
  # $O2: the same refs, every object but the base commit.
  git clone -q --bare --no-local "file://$O" "$O2"; git -C "$O2" config uploadpack.allowFilter true; git -C "$O2" config uploadpack.allowAnySHA1InWant true
  scratch_rm "$T/packs2" 2>/dev/null; mkdir -p "$T/packs2"; mv "$O2/objects/pack/"* "$T/packs2/"
  for p in "$T/packs2/"*.pack; do git -C "$O2" unpack-objects -q < "$p"; done
  rm -f "$O2/objects/${BASESHA:0:2}/${BASESHA:2}"
  export ACTIONS=1 P=proj BR=pr KEY="$SLUG#$NUM"
}
restamp() { WORD=$(pq_restamp "$SLUG" "$NUM" "$HEADSHA" "$MAINSHA"); }
present() { GIT_NO_LAZY_FETCH=1 git -C "$CL" -c core.commitGraph=false cat-file -e "$1^{commit}" 2>/dev/null; }

# ── S1: sr_plan names the missing commit ──
seed 202610151000-bh-2-b.sql broken
rc=0; sr_plan "$CL" "$MAINSHA" "$HEADSHA" >/dev/null 2>"$T/s1.err" || rc=$?
[ "$rc" = 2 ] && ok || bad "S1 want rc 2 on the broken copy, got $rc"
grep -qx "schema-restamp: no merge-base of ${MAINSHA:0:12} and ${HEADSHA:0:12}: commit $BASESHA is missing from the object database" "$T/s1.err" \
  && ok || bad "S1 the refusal must name the missing commit: $(cat "$T/s1.err")"
present "$BASESHA" && bad "S1 sr_plan must not fetch (no network in sr_plan)" || ok

# ── S2: an ordinary no-merge-base keeps the old line ──
git init -q -b main "$T/u"; echo 1 > "$T/u/a"; git -C "$T/u" add -A; git -C "$T/u" commit -qm a; U1=$(git -C "$T/u" rev-parse HEAD)
git -C "$T/u" checkout -q --orphan o2; echo 2 > "$T/u/b"; git -C "$T/u" add -A; git -C "$T/u" commit -qm b; U2=$(git -C "$T/u" rev-parse HEAD)
rc=0; sr_plan "$T/u" "$U1" "$U2" >/dev/null 2>"$T/s2.err" || rc=$?
[ "$rc" = 2 ] && [ "$(cat "$T/s2.err")" = "schema-restamp: no merge-base of ${U1:0:12} and ${U2:0:12}" ] && ok || bad "S2 the old line, byte-equal: rc $rc '$(cat "$T/s2.err")'"

# ── R1: one fetch, then the plan answers ──
seed 202610151000-bh-2-b.sql broken
restamp
[ "$WORD" = none ] && ok || bad "R1 want none after the repair, got '$WORD' ($(cat "$LOG"))"
[ "$(grep -c "^gitrepair $KEY $HEADSHA $BASESHA$" "$ATT")" = 1 ] && ok || bad "R1 want one gitrepair line: $(cat "$ATT")"
[ "$(grep -c "^$KEY GIT_REPAIR fetched repo=$CL commit=${BASESHA:0:12} reason=" "$LOG")" = 1 ] && ok || bad "R1 want one GIT_REPAIR fetched line: $(cat "$LOG")"
present "$BASESHA" && ok || bad "R1 the commit is not local after the repair"
[ ! -s "$ALERTS" ] && ok || bad "R1 a repaired copy must not alert: $(cat "$ALERTS")"
grep -q '^restampfail ' "$ATT" && bad "R1 a repaired copy must not write restampfail" || ok

# ── R2: a healthy copy runs no repair ──
seed 202610151000-bh-2-b.sql
restamp
[ "$WORD" = none ] && ok || bad "R2 want none, got '$WORD'"
grep -q '^gitrepair ' "$ATT" && bad "R2 a healthy copy must write no gitrepair line: $(cat "$ATT")" || ok
grep -q 'GIT_REPAIR' "$LOG" && bad "R2 a healthy copy must log no GIT_REPAIR: $(cat "$LOG")" || ok

# ── R3: the server lacks it: held names the sha, one named alert ──
seed 202610151000-bh-2-b.sql broken
git -C "$CL" remote set-url origin "file://$O2"
mc_funnel_repo() { MC_REMOTE="$O2"; MC_FUNNEL_WT="$CL"; return 0; }
restamp
case "$WORD" in "held "*"$BASESHA"*) ok ;; *) bad "R3 the held answer must name $BASESHA, got '$WORD'" ;; esac
[ "$(grep -c "^$KEY GIT_REPAIR failed repo=$CL commit=${BASESHA:0:12} reason=." "$LOG")" = 1 ] && ok || bad "R3 want one GIT_REPAIR failed line: $(cat "$LOG")"
[ "$(grep -c 'st=GIT_OBJECT_MISSING' "$ALERTS")" = 1 ] && ok || bad "R3 want one GIT_OBJECT_MISSING alert: $(cat "$ALERTS")"
grep -qF "the git copy $CL lacks commit ${BASESHA:0:12}" <<<"$(grep 'st=GIT_OBJECT_MISSING' "$ALERTS")" && ok || bad "R3 the alert must name the copy and the commit: $(cat "$ALERTS")"
grep -q 'st=SCHEMA_RESTAMP' "$ALERTS" && bad "R3 no stale-fragment alert for a missing commit: $(cat "$ALERTS")" || ok
grep -q "^restampfailwhy $KEY $HEADSHA .*$BASESHA" "$ATT" && ok || bad "R3 restampfailwhy must name the sha: $(cat "$ATT")"

# ── R4: a second tick: no second fetch, no second alert ──
restamp
case "$WORD" in "held "*"$BASESHA"*) ok ;; *) bad "R4 the second tick must still hold naming the sha, got '$WORD'" ;; esac
[ "$(grep -c 'GIT_REPAIR' "$LOG")" = 1 ] && ok || bad "R4 want no second fetch: $(grep GIT_REPAIR "$LOG")"
[ "$(grep -c . "$ALERTS")" = 1 ] && ok || bad "R4 want no second alert: $(cat "$ALERTS")"
mc_funnel_repo() { MC_REMOTE="$O"; MC_FUNNEL_WT="$CL"; return 0; }

# ── R5: an ambient credential helper is not called while sr_plan runs ──
seed 202610151000-bh-2-b.sql
printf '#!/bin/sh\necho hit >> "%s"\nexit 1\n' "$T/helper.hit" > "$T/helper.sh"; chmod +x "$T/helper.sh"
printf '#!/bin/sh\necho conductor-token\n' > "$T/askpass.sh"; chmod +x "$T/askpass.sh"
git -C "$CL" config credential.helper "!$T/helper.sh"
eval "$(declare -f sr_plan | sed '1s/^sr_plan/_r5_real_sr_plan/')"
sr_plan() {
  printf 'protocol=https\nhost=example.invalid\nusername=x-access-token\n\n' \
    | GIT_ASKPASS="$T/askpass.sh" git -C "$1" credential fill > "$T/r5.cred" 2>/dev/null
  _r5_real_sr_plan "$@"
}
restamp
[ "$WORD" = none ] && ok || bad "R5 want none, got '$WORD'"
[ ! -e "$T/helper.hit" ] && ok || bad "R5 the ambient credential helper was called inside sr_plan"
grep -qx 'password=conductor-token' "$T/r5.cred" && ok || bad "R5 the askpass must answer: $(cat "$T/r5.cred")"
eval "$(declare -f _r5_real_sr_plan | sed '1s/^_r5_real_sr_plan/sr_plan/')"

# ── R6: a fetch that hangs is bounded by MC_GIT_REPAIR_FETCH_SECS ──
seed 202610151000-bh-2-b.sql broken
# The first upload-pack (the hook's fetch of main and the head) answers; every
# later one (the repair's on-demand fetch) hangs on a FIFO no one writes.
cat > "$T/uploadpack.sh" <<EOF
#!/bin/sh
n=\$(cat "$T/uploadpack.n" 2>/dev/null || echo 0); n=\$((n + 1)); echo \$n > "$T/uploadpack.n"
[ "\$n" -ge 2 ] && read -r _ < "$T/hang.fifo"
exec git-upload-pack "\$@"
EOF
chmod +x "$T/uploadpack.sh"; rm -f "$T/hang.fifo"; mkfifo "$T/hang.fifo"   # no writer ever opens it: the read hangs
git -C "$CL" config remote.origin.uploadpack "$T/uploadpack.sh"
export MC_GIT_REPAIR_FETCH_SECS=1
s0=$(date +%s); restamp; s1=$(date +%s)
[ $((s1 - s0)) -lt 20 ] && ok || bad "R6 the repair fetch must stop after about 1 s, took $((s1 - s0)) s"
grep -q "^$KEY GIT_REPAIR failed repo=$CL commit=${BASESHA:0:12} reason=.*timed out after 1s" "$LOG" && ok || bad "R6 want failed ... timed out: $(cat "$LOG")"
[ "$(grep -c 'st=GIT_OBJECT_MISSING' "$ALERTS")" = 1 ] && ok || bad "R6 want one GIT_OBJECT_MISSING alert: $(cat "$ALERTS")"
unset MC_GIT_REPAIR_FETCH_SECS

# ── R7: a name collision keeps the old alert text, byte-equal ──
seed 202610142106-bh-2-b.sql 202610150900-bh-2-b.sql
restamp
WHY7="sr_plan refused: schema-restamp: $SD/202610142106-bh-2-b.sql: the new name 202610150900-bh-2-b.sql is another of this PR's fragments; rename by hand"
[ "$WORD" = "held $WHY7" ] && ok || bad "R7 the held answer: '$WORD'"
[ "$(cat "$ALERTS")" = "key=$KEY st=SCHEMA_RESTAMP crit= line=head ${HEADSHA:0:12} has a schema fragment stamped before main's newest (202610150259) and the conductor could not restamp it: $WHY7. It is held out of the queue. Rename the fragment to the current UTC minute (git mv) and push, or set MC_SCHEMA_RESTAMP=0 to queue it as it is." ] \
  && ok || bad "R7 the SCHEMA_RESTAMP alert text changed: $(cat "$ALERTS")"
grep -q '^gitrepair ' "$ATT" && bad "R7 a collision is not a missing commit: $(cat "$ATT")" || ok

# ── M1: without the decision rule, R1 holds ──
(
  gmc_sha() { return 1; }
  seed 202610151000-bh-2-b.sql broken
  restamp; echo "word=$WORD"
) > "$T/m1.out" 2>&1
grep -q '^word=held ' "$T/m1.out" && ok || bad "M1 with gmc_sha answering no sha R1 must hold (R1 would go red), got: $(cat "$T/m1.out")"

echo "prequeue-restamp-missing-commit: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
