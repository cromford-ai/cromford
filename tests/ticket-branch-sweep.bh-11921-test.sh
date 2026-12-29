#!/bin/bash
# tests/ticket-branch-sweep.bh-11921-test.sh: bin/ticket-branch-sweep.sh deletes
# a finished ticket/<key>-rN branch and nothing else (BH-11921, T5).
#
#   B1  a closed ticket's branch with no PR goes; the run line and the sha log
#   B2  the head and the base of an open PR stay
#   B3  an open ticket, an unreadable ticket and every other name stay
#   B4  merged 13 days ago stays, merged 15 days ago goes, closed unmerged goes
#   B5  a branch that moved after the list stays
#   B6  dry-run (also the seeded default) changes no ref
#   B7  a settings outage is dry-run; a full PR list, a full page or an HTML
#       answer deletes nothing; a rate limit stops the reads
#   B8  with a small read cap, consecutive days read every ticket
#   B9  the git credential is in no log and no argv
#
# The remote is a local bare repo (TICKET_BRANCH_SWEEP_REMOTE_DIR). GitHub REST
# is a fake bin/lib/gh-rest.sh under the real gh-rest-list.sh; a path it does
# not know is rc 97. Ticket states come from the seam of bin/lib/ticket-state.sh.
# hub-load: the lane reads its projects through bin/fleet-conf.sh; bin/jobs-client.sh is a stub that answers setting_get.
# Run: HARNESS_TEST_SANDBOX=1 bash tests/ticket-branch-sweep.bh-11921-test.sh
set -uo pipefail
. "$(dirname "$0")/lib/scratch.sh" || exit 1
DIR=$(cd "$(dirname "$0")/.." && pwd)
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); }
bad() { FAIL=$((FAIL+1)); echo "FAIL: $1"; }
eq()  { if [ "$2" = "$3" ]; then ok; else bad "$1: want [$3] got [$2]"; fi; }
for f in "$DIR/bin/ticket-branch-sweep.sh" "$DIR/bin/lib/ticket-branch-sweep.sh"; do
  [ -f "$f" ] || { echo "FAIL: $f is missing"; echo "ticket-branch-sweep: 0 passed, 1 failed"; exit 1; }
done

R="$T/root"; FX="$T/fx"; mkdir -p "$R/bin/lib" "$R/env" "$R/logs" "$R/prompts" "$FX/heads" "$T/fake" "$T/remotes/o"
export FX TBS_REAL_GIT; TBS_REAL_GIT=$(command -v git)
# ── the fakes ────────────────────────────────────────────────────────────────
cat > "$R/bin/lib/gh-rest.sh" <<'SH'
GH_REST_LIB=1
_gh_rest_args_ok() { return 0; }
_gh_rest_bad_args() { return 75; }
gh_rest() {
  local m="$1" p="$2" page=1 a b
  shift 2; for a in "$@"; do case "$a" in page=*) page="${a#page=}" ;; esac; done
  echo "$m $p page=$page" >> "$FX/rest"
  GH_REST_STATUS=200; GH_REST_REASON=
  case "$m $p" in
    "GET repos/o/bh/pulls") if [ "$page" = 1 ]; then cat "$FX/open.json"; elif [ -f "$FX/full" ]; then cat "$FX/open.json"; else echo '[]'; fi ;;
    "GET repos/o/bh/pulls?state=all&head=o:"*"&per_page=100")
      b="${p#*head=o:}"; b="${b%%&*}"; b="${b//\//_}"
      [ -f "$FX/limited" ] && { GH_REST_STATUS=403; return 75; }
      [ -f "$FX/move-$b" ] && "$TBS_REAL_GIT" --git-dir="$TICKET_BRANCH_SWEEP_REMOTE_DIR/o/bh.git" update-ref "refs/heads/${b/_//}" "$(cat "$FX/move-$b")"
      if [ -f "$FX/heads/$b" ]; then cat "$FX/heads/$b"; else echo '[]'; fi ;;
    *) echo "unknown $m $p" >> "$FX/unknown"; return 97 ;;
  esac
}
SH
cat > "$R/bin/jobs-client.sh" <<'SH'
setting_get() {
  [ -f "$FX/settings-down" ] && return 1
  local v; v=$(sed -n "s/^$1=//p" "$FX/settings" 2>/dev/null)
  [ -n "$v" ] || return 2
  printf '%s' "$v"
}
SH
printf '#!/bin/bash\necho tok-fixture-1\n' > "$R/bin/gh-token.sh"
cat > "$T/fake/git" <<'SH'
#!/bin/bash
printf 'auth=%s argv=%s\n' "$([ -n "${GIT_CONFIG_VALUE_0:-}" ] && echo yes || echo no)" "$*" >> "$FX/git-argv"
exec "$TBS_REAL_GIT" "$@"
SH
chmod +x "$R/bin/gh-token.sh" "$T/fake/git"
for s in bin/ticket-branch-sweep.sh bin/fleet-conf.sh bin/fleet-projects-or-alert.sh; do
  scratch_install_closure "$s" "$R" > "$T/closure.log" || bad "setup: the closure of $s"
done
printf 'bh o/bh - - 2 hub\nboardy o/boardy https://b.example.invalid /api/board 2 hub\n' > "$R/fleet.conf"
echo 'run-build.sh bh <issue-number> BH-<issue-number>' > "$R/prompts/bh.md"

# ── the remote: one bare repo, reset for each case ───────────────────────────
G="$T/remotes/o/bh.git"
git init -q --bare "$G"
TREE=$(git --git-dir="$G" hash-object -t tree -w /dev/null)
commit() { GIT_AUTHOR_NAME=f GIT_AUTHOR_EMAIL=f@example.invalid GIT_COMMITTER_NAME=f GIT_COMMITTER_EMAIL=f@example.invalid \
  GIT_AUTHOR_DATE='2026-01-01T00:00:00Z' GIT_COMMITTER_DATE='2026-01-01T00:00:00Z' git --git-dir="$G" commit-tree "$TREE" -m "$1"; }
C1=$(commit one); C2=$(commit two)
NOW=1798416000   # 2026-12-28T00:00:00Z
iso() { date -u -d "@$((NOW - $1 * 86400))" +%FT%TZ; }
reset() { # reset <branch>...: exactly these refs at C1, and clean fakes
  local r b
  git --git-dir="$G" for-each-ref --format='%(refname)' | while IFS= read -r r; do git --git-dir="$G" update-ref -d "$r"; done
  git --git-dir="$G" update-ref refs/heads/main "$C1"
  for b in "$@"; do git --git-dir="$G" update-ref "refs/heads/$b" "$C1"; done
  scratch_rm "$FX"; mkdir -p "$FX/heads"
  echo '[]' > "$FX/open.json"; : > "$FX/rest"; : > "$FX/state"
  echo 'ticket_branch_sweep.dry_run=0' > "$FX/settings"
  : > "$R/logs/ticket-branch-sweep.log"
}
state() { printf 'bh\t%s\t%s\n' "$1" "$2" >> "$FX/state"; }
sweep() { # sweep [args]: one run of the real lane
  HARNESS="$R" FLEET_CONF="$R/fleet.conf" LANE_GATE_DISABLE=1 PATH="$T/fake:$PATH" TICKET_BRANCH_SWEEP_NOW="${DAYNOW:-$NOW}" \
    TICKET_BRANCH_SWEEP_REMOTE_DIR="$T/remotes" BUILDS_RETENTION_TICKET_STATE_FILE="$FX/state" \
    bash "$R/bin/ticket-branch-sweep.sh" "$@" > "$T/stdout" 2> "$T/stderr"
}
refs() { git --git-dir="$G" for-each-ref --format='%(objectname) %(refname:short)' | sort; }
left() { git --git-dir="$G" for-each-ref --format='%(refname:short)' refs/heads/ticket | sort | paste -sd' ' -; }
runline() { grep ' run dry=' "$R/logs/ticket-branch-sweep.log" | tail -1; }
field() { runline | tr ' ' '\n' | sed -n "s/^$1=//p"; }
pr() { jq -nc --arg s "$1" --arg m "${2:-}" --arg h "${3:-x}" --arg b "${4:-main}" '{state:$s, merged_at:(if $m=="" then null else $m end), head:{ref:$h}, base:{ref:$b}}'; }

# ── B1 to B4: the rule table, one run ────────────────────────────────────────
reset ticket/bh-100-r2 ticket/bh-101-r3 ticket/bh-101-r4 ticket/bh-102-r2 ticket/bh-103-r2 ticket/bh-104-r2 ticket/bh-105-r2 \
  ticket/bh-106-r2 ticket/bh-100 ticket/bh-100-r2-mac ticket/bh-100-r ticket/bh-100-v2 ticket/TK-12-r2 other/bh-100-r2
for i in 100 101 102 103 105; do state "$i" closed; done
state 104 open; state 106 unreadable; state 12 closed
{ pr open '' ticket/bh-103-r2; pr open '' ticket/bh-200 ticket/bh-105-r2; } | jq -s . > "$FX/open.json"
pr closed "$(iso 15)" | jq -s . > "$FX/heads/ticket_bh-101-r3"
pr closed "$(iso 13)" | jq -s . > "$FX/heads/ticket_bh-101-r4"
pr closed '' | jq -s . > "$FX/heads/ticket_bh-102-r2"
sweep; eq "B1 the run exits 0 ($(head -2 "$T/stderr"))" "$?" 0
eq "B1-B4 the branches that stay" "$(left)" "ticket/bh-100 ticket/bh-100-r ticket/bh-100-r2-mac ticket/bh-100-v2 ticket/bh-101-r4 ticket/bh-103-r2 ticket/bh-104-r2 ticket/bh-105-r2 ticket/bh-106-r2 ticket/TK-12-r2"
refs | grep -q ' other/bh-100-r2$' && ok || bad "B3 a ref outside ticket/ stays"
eq "B1 the run line" "$(runline | cut -d' ' -f2-)" \
  "run dry=0 read=13 deleted=3 would_delete=0 kept_open_pr=2 kept_open_ticket=1 kept_recent_merge=1 kept_unreadable=1 other_name=5 skipped_projects=1 capped=0 errors=0"
eq "B1 one line per run" "$(grep -c ' run dry=' "$R/logs/ticket-branch-sweep.log")" 1
grep -q " deleted o/bh ticket/bh-100-r2 $C1\$" "$R/logs/ticket-branch-sweep.log" && ok || bad "B1 the log keeps the sha of a deleted branch: $(cat "$R/logs/ticket-branch-sweep.log")"
eq "B1 no unknown REST path" "$(cat "$FX/unknown" 2>/dev/null)" ""
# B9, on the run that deleted.
grep -q 'auth=yes argv=.*push' "$FX/git-argv" && ok || bad "B9 the push carries the credential in its environment: $(grep push "$FX/git-argv" | head -2)"
B64=$(printf 'x-access-token:tok-fixture-1' | base64 -w 0)
if grep -rqE "tok-fixture-1|$B64" "$R/logs" "$FX/git-argv" "$T/stdout" "$T/stderr"; then bad "B9 the token is in a log or an argv"; else ok; fi

# ── B5 ───────────────────────────────────────────────────────────────────────
reset ticket/bh-100-r2 ticket/bh-101-r2; state 100 closed; state 101 closed
echo "$C2" > "$FX/move-ticket_bh-100-r2"
sweep
eq "B5 the moved branch stays, the other goes" "$(left)" "ticket/bh-100-r2"
eq "B5 errors=1 deleted=1" "$(field errors) $(field deleted)" "1 1"

# ── B6 ───────────────────────────────────────────────────────────────────────
dry_case() { # dry_case <name> [args]
  local n="$1" b; shift
  b=$(refs); sweep "$@"
  eq "B6 $n: every ref is as before" "$(refs)" "$b"
  eq "B6 $n" "$(field dry) $(field would_delete) $(field deleted)" "1 1 0"
  if grep -q push "$FX/git-argv"; then bad "B6 $n: a dry run pushed"; else ok; fi
  grep -q " would-delete o/bh ticket/bh-100-r2 $C1\$" "$R/logs/ticket-branch-sweep.log" && ok || bad "B6 $n: the branch it would delete is in the log"
}
reset ticket/bh-100-r2; state 100 closed; echo 'ticket_branch_sweep.dry_run=1' > "$FX/settings"; dry_case "row = 1"
reset ticket/bh-100-r2; state 100 closed; : > "$FX/settings"; dry_case "no row"
reset ticket/bh-100-r2; state 100 closed; echo 'ticket_branch_sweep.dry_run=no' > "$FX/settings"; dry_case "a bad value"
reset ticket/bh-100-r2; state 100 closed; dry_case "--dry-run over row = 0" --dry-run
# B7
reset ticket/bh-100-r2; state 100 closed; : > "$FX/settings-down"; dry_case "B7 a settings outage"
grep -q "'ticket_branch_sweep.dry_run', '1'" "$DIR"/worker/jobs/schema.d/*bh-11921-ticket-branch-sweep-knobs.sql && ok || bad "B6 the seeded row is dry-run"

# ── B7: answers nobody can act on ────────────────────────────────────────────
reset ticket/bh-100-r2; state 100 closed; : > "$FX/full"
for i in $(seq 1 100); do pr open '' "x-$i"; done | jq -s . > "$FX/open.json"
sweep; eq "B7 a full open-PR list deletes nothing" "$(left) $(field deleted) $(field errors)" "ticket/bh-100-r2 0 1"
reset ticket/bh-100-r2; state 100 closed; echo '<html>busy</html>' > "$FX/open.json"
sweep; eq "B7 an HTML open-PR list deletes nothing" "$(left) $(field deleted) $(field errors)" "ticket/bh-100-r2 0 1"
reset ticket/bh-100-r2; state 100 closed; echo '<html>busy</html>' > "$FX/heads/ticket_bh-100-r2"
sweep; eq "B7 an HTML answer for the branch keeps it" "$(left) $(field kept_unreadable)" "ticket/bh-100-r2 1"
reset ticket/bh-100-r2; state 100 closed; echo '{"message":"x"}' > "$FX/heads/ticket_bh-100-r2"
sweep; eq "B7 an object instead of a list keeps it" "$(left) $(field kept_unreadable)" "ticket/bh-100-r2 1"
reset ticket/bh-100-r2; state 100 closed; for i in $(seq 1 100); do pr closed; done | jq -s . > "$FX/heads/ticket_bh-100-r2"
sweep; eq "B7 a full page for the branch keeps it" "$(left) $(field kept_unreadable)" "ticket/bh-100-r2 1"
reset ticket/bh-100-r2; state 100 closed; pr closed not-a-time | jq -s . > "$FX/heads/ticket_bh-100-r2"
sweep; eq "B7 a merge time nobody can read keeps it" "$(left) $(field kept_unreadable)" "ticket/bh-100-r2 1"
reset ticket/bh-100-r2; state 100 closed; pr open '' ticket/bh-100-r2 | jq -s . > "$FX/heads/ticket_bh-100-r2"
sweep; eq "B7 a PR opened after the list keeps it" "$(left) $(field kept_open_pr)" "ticket/bh-100-r2 1"
reset ticket/bh-100-r2 ticket/bh-101-r2; state 100 closed; state 101 closed; : > "$FX/limited"
sweep; eq "B7 a rate limit on the PR read stops the reads" "$(left) $(grep -c 'state=all' "$FX/rest") $(field capped)" "ticket/bh-100-r2 ticket/bh-101-r2 1 1"
reset ticket/bh-100-r2 ticket/bh-101-r2; state 100 ratelimited; state 101 ratelimited
sweep; eq "B7 a rate limit on the ticket read stops the reads" "$(left) $(field kept_unreadable) $(field capped)" "ticket/bh-100-r2 ticket/bh-101-r2 1 1"
reset ticket/bh-100-r2; state 100 closed; mv "$G" "$G.away"
sweep; eq "B7 an unreadable remote skips the project and still writes the run line" "$? $(field read) $(field errors)" "0 0 1"
mv "$G.away" "$G"

# ── B8: the caps ─────────────────────────────────────────────────────────────
reset ticket/bh-100-r2 ticket/bh-101-r2 ticket/bh-102-r2; for i in 100 101 102; do state "$i" closed; done
printf 'ticket_branch_sweep.dry_run=0\nticket_branch_sweep.reads_max=1\n' > "$FX/settings"
for d in 0 1 2; do DAYNOW=$((NOW + d * 86400)) sweep; eq "B8 day $d deletes 1 and is capped until the last ticket" "$(field deleted)" 1; done
eq "B8 three days read all three tickets" "$(left)" ""
# The same days with nothing deleted: each day reads another ticket.
reset ticket/bh-100-r2 ticket/bh-101-r2 ticket/bh-102-r2; for i in 100 101 102; do state "$i" closed; done
printf 'ticket_branch_sweep.reads_max=1\n' > "$FX/settings"
for d in 0 1 2; do DAYNOW=$((NOW + d * 86400)) sweep; done
eq "B8 three dry days name three branches" "$(grep -o 'would-delete .*-r2' "$R/logs/ticket-branch-sweep.log" | sort -u | wc -l | tr -d ' ')" 3
reset ticket/bh-100-r2 ticket/bh-100-r3 ticket/bh-101-r2; state 100 closed; state 101 closed
printf 'ticket_branch_sweep.dry_run=0\nticket_branch_sweep.deletes_max=1\n' > "$FX/settings"
sweep; eq "B8 deletes_max bounds the run" "$(field deleted) $(field capped)" "1 1"

# ── the lock ─────────────────────────────────────────────────────────────────
reset ticket/bh-100-r2; state 100 closed
mkdir -p "$R/locks"; exec 6>"$R/locks/ticket-branch-sweep.lock"; flock -n 6
sweep; eq "a second run exits 0 and deletes nothing" "$? $(left)" "0 ticket/bh-100-r2"
exec 6>&-
grep -q 'already running' "$R/logs/ticket-branch-sweep.log" && ok || bad "a busy lock has its log line"

echo "ticket-branch-sweep: $PASS passed, $FAIL failed"
[ "$FAIL" = 0 ]
