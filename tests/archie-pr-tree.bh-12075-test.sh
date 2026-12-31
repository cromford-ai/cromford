#!/bin/bash
# tests/archie-pr-tree.bh-12075-test.sh — BH-12075 (F128, F319, F320, F494,
# F495). Archie's repair and restack work on a PR's tree as root. This suite
# drives the shipped `bin/archie-fm.sh tick` on real git repos with PRs that
# commit hooks, a node_modules link and a suite that records what it can see.
# hub-load: the whole archie-fm tick runs, because the claim is about its wiring; the alert and fleet scripts are stubs
#
#   A1 a repair and a restack end `done`, pushed, and the suite saw no secret
#   A2 the suite runs under a private uid at the replayed head; no work dir is
#      left after green, red and could-not-run
#   A3 the regenerate runs on the same runner, and its output is committed
#   H0 the fixture's hooks run under plain git
#   H1 repair: no hook of the PR runs, on a clean merge and a resolved conflict
#   H2 restack: the same
#   H3 post-checkout at the worktree add, and pre-push, do not run
#   N1 the PR tracks node_modules as a link out of the tree: nothing is written
#      there, the row is deferred, nothing is pushed
#   N2-N6 the other node_modules cases
#   P1 a partial clone of a private repo: the snapshot holds main's blobs
#   L1 no runner lib: the tick stops before it reads a PR
#
# Stubbed: the jobs worker (jq over $T/db.json), the PR list, the git token.
# Run: HARNESS_TEST_SANDBOX=1 bash tests/archie-pr-tree.bh-12075-test.sh
set -uo pipefail
. "$(dirname "$0")/lib/scratch.sh" || exit 1
DIR=$(cd "$(dirname "$0")/.." && pwd)
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); }
bad() { FAIL=$((FAIL+1)); echo "FAIL: $1"; }
check() { if eval "$2"; then ok; else bad "$1"; fi; }
eq()  { if [ "$2" = "$3" ]; then ok; else bad "$1: want [$3] got [$2]"; fi; }

NOW=1791184500   # 2026-10-05T07:15:00Z
export GIT_AUTHOR_NAME=fixture GIT_AUTHOR_EMAIL=fixture@example.invalid \
       GIT_COMMITTER_NAME=fixture GIT_COMMITTER_EMAIL=fixture@example.invalid \
       GIT_CONFIG_NOSYSTEM=1 HOME="$T/home"
ROOT=0; [ "$(id -u)" = 0 ] && ROOT=1
[ "$ROOT" = 1 ] || echo "SKIP: not root, so the uid lines and the could-not-run case do not run"

H="$T/h"
mkdir -p "$H/catalog" "$H/env" "$H/logs" "$T/fakebin" "$T/home" "$T/tmp" "$T/nosp"
chmod 755 "$T/tmp"
cp -rs "$DIR/bin" "$H/bin"; cp -r "$DIR/catalog/lanes.d" "$H/catalog/"
[ -d "$DIR/catalog/switches.d" ] && cp -r "$DIR/catalog/switches.d" "$H/catalog/"
: > "$H/env/global.env"
rm -f "$H/bin/fleet-conf.sh" "$H/bin/alert-line.sh" "$H/bin/lane-alert.sh"
printf '#!/bin/bash\ncase "$1" in --projects) echo fixt ;; --*) ;; *) [ "${2:-}" = repo ] && echo "acme/$1" ;; esac\n' > "$H/bin/fleet-conf.sh"
printf '#!/bin/bash\nprintf "%%s\\n" "$*" >> "$FXT/alerts.log"\n' > "$H/bin/alert-line.sh"
cp "$H/bin/alert-line.sh" "$H/bin/lane-alert.sh"
printf '#!/bin/bash\nexit 1\n' > "$T/nosp/setpriv"
printf '#!/bin/bash\nexit 7\n' > "$T/fakebin/curl"
cat > "$T/fakebin/gh" <<'SH'
#!/bin/bash
[ "${1:-} ${2:-} ${3:-}" = "api -X PATCH" ] || exit 1
jq --argjson n "${4##*/}" --arg b "${6#base=}" 'map(if .number == $n then .base.ref = $b else . end)' "$FXT/prs.json" > "$FXT/prs.tmp" && mv "$FXT/prs.tmp" "$FXT/prs.json"
SH
chmod +x "$H/bin/fleet-conf.sh" "$H/bin/alert-line.sh" "$H/bin/lane-alert.sh" "$T/nosp/setpriv" "$T/fakebin/curl" "$T/fakebin/gh"

# The worker's routes that a tick calls, over $T/db.json.
cat > "$T/fx.sh" <<'SH'
_jobs_req() {
  local m="$1" p="$2" b="${3:-}" out="" db="$FXT/db.json" t="2026-10-05T07:15:00Z"
  JOBS_HTTP=200; JOBS_BODY=""
  case "$m ${p%%\?*}" in
    "GET /api/settings") out='{"settings":[]}' ;;
    GET\ /api/settings/*) out=$(jq -c --arg k "${p#/api/settings/}" 'select(.settings | has($k)) | {setting: {key: $k, value: .settings[$k]}}' "$db") ;;
    "GET /api/archie/actions") out='{"ok":true,"actions":[],"counts":{},"count_by":"action","truncated":false}' ;;
    "POST /api/archie/actions")
      jq --argjson b "$b" --arg t "$t" '.actions += [$b + {id: 1, day: $t[0:10], attempts: 1, evidence: ($b.evidence // {}), created_at: $t, updated_at: $t}]' "$db" > "$db.tmp" && mv "$db.tmp" "$db"
      out=$(jq -c '{ok: true, created: true, action: .actions[-1]}' "$db"); JOBS_HTTP=201 ;;
    "POST /api/archie/actions/outcome")
      jq --argjson b "$b" '.actions[-1] |= (.outcome = $b.outcome | .action = ($b.action // .action) | .why = ($b.why // .why) | .evidence = ($b.evidence // .evidence))' "$db" > "$db.tmp" && mv "$db.tmp" "$db"
      out=$(jq -c '{ok: true, action: .actions[-1]}' "$db") ;;
  esac
  [ -n "$out" ] || { JOBS_HTTP=404; return 2; }
  JOBS_BODY="$out"; printf '%s' "$out"
}
gh_rest_pr_list_var() {
  local _l
  echo list >> "$FXT/list.log"
  if [ -n "${4:-}" ]; then _l=$(jq -c --arg h "${4#*:}" '[.[] | select(.head.ref == $h)]' "$FXT/prs.json")
  else _l=$(jq -c '[.[] | select(.state == "open")]' "$FXT/prs.json"); fi
  printf -v "$1" '%s' "$_l"; GH_REST_STATUS=200
}
mc_git_auth() { MC_REMOTE="file://$FXT/origin.git"; export MC_GIT_TOKEN=fixture-token GIT_ASKPASS=/nonexistent/askpass; return 0; }
# A private repo: with the token gone, no fetch from origin works.
mc_git_auth_clear() {
  unset MC_GIT_TOKEN GIT_ASKPASS
  [ ! -d "$HARNESS/tmp/conductor/acme_fixt" ] || git -C "$HARNESS/tmp/conductor/acme_fixt" remote set-url origin "file://$FXT/no-token" 2>/dev/null
}
mc_hold_keeps_pr() { return 1; }
. "$HARNESS/bin/lib/hold-push.sh"
hold_push_verdict() { printf 'clear\tfixture\n'; return 0; }
flaky_gate_set() { return 0; }
SH
export HARNESS="$H" FXT="$T" PATH="$T/fakebin:$PATH" JOBS_URL=https://jobs.invalid HARNESS_SECRET=fixture-secret GH_TOKEN=fixture-gh \
       MC_REPOS="$T/repos" MC_REHYDRATE=0 TMPDIR="$T/tmp"
unset ARCHIE_FM_ENABLED ARCHIE_FM_RETRY_S ARCHIE_FM_MAX_ATTEMPTS ARCHIE_FM_SUITE_TIMEOUT_S ARCHIE_FM_PROJECTS_PER_TICK ARCHIE_FM_TIMED ARCHIE_FM_DEADLINE

W="$T/work"
G() { git -C "$W" "$@" >/dev/null 2>&1; }
save() { G add -A; G commit -qm "$1"; }
# hooks — the payloads: each one leaves a file when it runs.
hooks() {
  local h
  mkdir -p "$W/.husky"
  for h in post-checkout pre-merge-commit prepare-commit-msg commit-msg post-merge post-commit pre-commit pre-rebase post-rewrite pre-push reference-transaction; do
    printf '#!/bin/sh\ntouch %q\n' "$T/drop/hook-$h" > "$W/.husky/$h"; chmod +x "$W/.husky/$h"
  done
}
hooked() { find "$T/drop" -name 'hook-*' -printf '%f\n' | sort | tr '\n' ' '; }
drop_reset() { scratch_rm "$T/drop" || exit 1; mkdir "$T/drop"; chmod 777 "$T/drop"; }
# base — main's first commit, with the suite that records what it sees.
base() {
  local p
  for p in origin.git repos work db.json prs.json list.log alerts.log rc out; do scratch_rm "$T/$p" || exit 1; done
  for p in state locks tmp logs/archie-fm.log; do scratch_rm "$H/$p" || exit 1; done
  drop_reset; echo 0 > "$T/suite.rc"
  mkdir -p "$W/bin" "$W/x.d" "$T/repos" "$H/state/merge-conductor" "$H/tmp"; git init -q -b main "$W"
  printf 'one\n' > "$W/x.d/list.txt"; echo base > "$W/f.txt"; echo src > "$W/src.txt"; echo stale > "$W/gen.txt"
  { printf '#!/bin/bash\nD=%q\nRC=%q\n' "$T/drop" "$T/suite.rc"; cat <<'SH'; } > "$W/bin/test-impact-gate.sh"
id -u > "$D/uid"; git rev-parse HEAD > "$D/head"; env > "$D/env"; pwd > "$D/pwd"
git diff origin/main HEAD > "$D/diff" 2>&1; echo "$?" > "$D/diff.rc"
cat node_modules/dep/v > "$D/dep" 2>/dev/null
for f in node_modules packages/x/node_modules; do [ -d "$f" ] && echo evil > "$f/written"; done 2>/dev/null
exit "$(cat "$RC")"
SH
  chmod +x "$W/bin/test-impact-gate.sh"
  save base
}
publish() {
  git init -q --bare -b main "$T/origin.git"; git -C "$T/origin.git" config uploadpack.allowFilter true
  git -C "$T/origin.git" config uploadpack.allowAnySHA1InWant true
  git -C "$W" push -q "$T/origin.git" --all
  git clone -q "$T/origin.git" "$T/repos/fixt" 2>/dev/null
  git -C "$T/repos/fixt" config core.hooksPath .husky
  jq -n --arg d "$T/drop" '{settings: {"archie.manage": "on", "archie.fm.regen": "gen.txt=tr a-z A-Z < src.txt > gen.txt && id -u > \($d)/gen-uid"}, actions: []}' > "$T/db.json"
  drop_reset
}
# repair [edit...] — PR #5, parked by the conductor. Each <edit> is a function
# that changes the PR branch before its commit; `conflict` appends to one list
# on both sides, a shape that the union resolves.
repair() {
  local e
  base
  G checkout -qb ticket/bh-9005; echo pr > "$W/pr.txt"; echo pr-edit > "$W/f.txt"
  for e in "$@"; do "$e"; done
  save "own work"; HEAD0=$(git -C "$W" rev-parse HEAD)
  G checkout -q main; echo m > "$W/m.txt"; case " $* " in *" conflict "*) echo main >> "$W/x.d/list.txt" ;; esac; save "main moves on"
  publish
  jq -n --arg h "$HEAD0" '[{number: 5, state: "open", html_url: "https://github.com/acme/fixt/pull/5", merged_at: null,
     head: {ref: "ticket/bh-9005", sha: $h, repo: {full_name: "acme/fixt"}}, base: {ref: "main"}}]' > "$T/prs.json"
  printf 'acme/fixt#5\tBLOCKED_HUMAN\t%s\t%s\t-\t-\tconflict-unresolvable: x\thttps://github.com/acme/fixt/pull/5\n' "$((NOW - 120))" "$HEAD0" \
    > "$H/state/merge-conductor/pr-state.tsv"
  BR=ticket/bh-9005
}
conflict() { echo pr >> "$W/x.d/list.txt"; }
# restack [edit...] — PR #2 on the merged PR #1.
restack() {
  local ph e
  base
  G checkout -qb ticket/bh-9001; echo 1 > "$W/p.txt"; save "parent 1"; echo 2 > "$W/p.txt"; save "parent 2"
  ph=$(git -C "$W" rev-parse HEAD)
  G checkout -qb ticket/bh-9002; echo c > "$W/c.txt"; for e in "$@"; do "$e"; done; save "child own"
  HEAD0=$(git -C "$W" rev-parse HEAD)
  G checkout -q main; G merge --squash ticket/bh-9001; G commit -qm "squash"
  case " $* " in *" conflict "*) echo clash >> "$W/x.d/list.txt"; save clash ;; esac
  publish
  jq -n --arg c "$HEAD0" --arg p "$ph" '[
    {number: 2, state: "open", html_url: "https://github.com/acme/fixt/pull/2", merged_at: null,
     head: {ref: "ticket/bh-9002", sha: $c, repo: {full_name: "acme/fixt"}}, base: {ref: "ticket/bh-9001"}},
    {number: 1, state: "closed", html_url: "https://github.com/acme/fixt/pull/1", merged_at: "2026-10-05T06:00:00Z",
     head: {ref: "ticket/bh-9001", sha: $p, repo: {full_name: "acme/fixt"}}, base: {ref: "main"}}]' > "$T/prs.json"
  BR=ticket/bh-9002
}
tick() {
  env HARNESS_TEST_SANDBOX=1 ARCHIE_FM_NOW="$NOW" ARCHIE_FM_FIXTURE="$T/fx.sh" LANE_GATE_DISABLE=1 "$@" bash "$H/bin/archie-fm.sh" > "$T/out" 2>&1
  echo $? > "$T/rc"
}
row() { jq -r --arg f "$1" '.actions[-1][$f] // "none" | tostring' "$T/db.json"; }
tip() { git -C "$T/origin.git" rev-parse "$BR"; }
drop() { cat "$T/drop/$1" 2>/dev/null; }
clean() { eq "$1: no snapshot, worktree or suite log is left" "$(find "$T/tmp" -maxdepth 1 \( -name 'ptr.*' -o -name 'afm-*' \) | wc -l):$(git -C "$T/repos/fixt" worktree list | wc -l)" 0:1; }
pushed() { check "$1: done and pushed ($(row outcome): $(row why))" '[ "$(row outcome)" = done ] && [ "$(tip)" != "$HEAD0" ]'; }
unpushed() { eq "$1: $2, nothing pushed ($(row why))" "$(row outcome):$(tip)" "$2:$HEAD0"; }

# ── A1, A2 ──────────────────────────────────────────────────────────────────
for w in repair restack; do
  "$w"; tick; pushed "A1 $w"
  check "A1 $w: the suite saw no secret" '[ -s "$T/drop/env" ] && ! grep -qE "fixture-|^(HARNESS_SECRET|GH_TOKEN|MC_GIT_TOKEN|GIT_ASKPASS|JOBS_URL|HARNESS|GIT_CONFIG_COUNT)=" "$T/drop/env"'
  if [ "$ROOT" = 1 ]; then check "A2 $w: a private uid [$(drop uid)]" '[ "$(drop uid)" -ge 1900000000 ] && [ "$(drop uid)" -lt 2000000000 ]'; fi
  check "A2 $w: in a snapshot of the runner [$(drop pwd)]" '[[ "$(drop pwd)" == "$T/tmp/ptr."*/repo ]]'
  eq "A2 $w: the suite's HEAD is the pushed head" "$(drop head)" "$(tip)"
  eq "A2 $w: origin/main diffs" "$(drop diff.rc)" 0
  clean "A2 $w green"
  "$w"; echo 1 > "$T/suite.rc"; tick; unpushed "A2 $w red" requested; clean "A2 $w red"
  "$w"; echo 125 > "$T/suite.rc"; tick; unpushed "A2 $w, a gate that could not run" deferred; clean "A2 $w gate 125"
  if [ "$ROOT" = 1 ]; then
    "$w"; tick PATH="$T/nosp:$PATH"; unpushed "A2 $w, no way to switch the user" deferred
    eq "A2 $w: ...and the suite did not run" "$(drop uid)" ""; clean "A2 $w 125"
  fi
done

# ── A3 ──────────────────────────────────────────────────────────────────────
repair; tick
eq "A3 the regenerated file is on the branch" "$(git -C "$T/origin.git" show "$BR:gen.txt")" SRC
if [ "$ROOT" = 1 ]; then check "A3 the generator had a private uid [$(drop gen-uid)]" '[ "$(drop gen-uid)" -ge 1900000000 ]'; fi

# ── H ───────────────────────────────────────────────────────────────────────
# git reads a relative core.hooksPath from the hub clone when it adds a
# worktree, so the clone stands on the PR's head.
on_head() { git -C "$T/repos/fixt" checkout -q --detach "origin/$BR" 2>/dev/null; drop_reset; }
repair hooks; on_head
git -C "$T/repos/fixt" worktree add -q --detach "$T/tmp/plain" "origin/$BR" >/dev/null 2>&1
git -C "$T/tmp/plain" merge -q --no-edit origin/main >/dev/null 2>&1; git -C "$T/tmp/plain" push -q origin HEAD:refs/heads/h0 >/dev/null 2>&1
check "H0 plain git runs the PR's hooks [$(hooked)]" '[ -e "$T/drop/hook-post-checkout" ] && [ -e "$T/drop/hook-post-merge" ] && [ -e "$T/drop/hook-pre-push" ]'
git -C "$T/repos/fixt" worktree remove --force "$T/tmp/plain"
for v in "repair hooks" "repair hooks conflict" "restack hooks"; do
  # shellcheck disable=SC2086
  $v; on_head; tick; pushed "H1-H3 $v"; eq "H1-H3 $v: no hook of the PR ran" "$(hooked)" ""
done
restack hooks conflict; on_head; tick
eq "H2 a restack that conflicts and aborts: no hook ran ($(row why))" "$(hooked):$(row outcome)" ":requested"; clean "H2 conflict"

# ── N ───────────────────────────────────────────────────────────────────────
mkdir -p "$T/outside"; echo keep > "$T/outside/keep"
outside() { find "$T/outside" -mindepth 1 -printf '%f\n' | tr '\n' ' '; }
pkg()     { printf '{"name":"x","scripts":{"test":"bash bin/test-impact-gate.sh"}%s}\n' "$1" > "$W/package.json"; }
nodeps()  { pkg ''; }
deps()    { pkg ',"dependencies":{"dep":"1"}'; }
nmlink()  { ln -s "$T/outside" "$W/node_modules"; }
nmdir()   { mkdir "$W/node_modules"; echo x > "$W/node_modules/x"; }
nested()  { mkdir -p "$W/packages/x"; ln -s "$T/outside" "$W/packages/x/node_modules"; }
hubnm()   { mkdir -p "$T/repos/fixt/node_modules/dep"; echo hub > "$T/repos/fixt/node_modules/dep/v"; }
repair deps nmlink; hubnm; tick; unpushed "N1 a tracked node_modules link" deferred
eq "N1 ...the directory behind it is unchanged" "$(outside)" "keep "; eq "N1 ...and the suite did not run" "$(drop uid)" ""; clean N1
repair deps nmdir; hubnm; tick; unpushed "N2 a tracked node_modules directory" deferred
if [ "$ROOT" = 1 ]; then
  repair deps nested; hubnm; tick; pushed "N3 a tracked link in packages/x"; eq "N3 ...nothing is written behind it" "$(outside)" "keep "
fi
repair nodeps; tick; pushed "N4 no node_modules and no dependencies"
repair deps; tick; unpushed "N5 dependencies and none installed" deferred; eq "N5 ...the suite did not run" "$(drop uid)" ""
repair deps; hubnm; tick; pushed "N6 the hub's installed packages"
eq "N6 ...the suite reads them, and its write does not reach the hub" "$(drop dep):$(find "$T/repos/fixt/node_modules" -name written | wc -l)" hub:0

# ── P1: f.txt differs only on the PR's side, so the merge does not fetch main's.
repair; scratch_rm "$T/repos/fixt"; mkdir -p "$H/tmp/conductor"
git clone -q --no-checkout --filter=blob:none "file://$T/origin.git" "$H/tmp/conductor/acme_fixt" 2>/dev/null
tick; pushed "P1 a partial clone"
eq "P1 ...it is partial" "$(git -C "$H/tmp/conductor/acme_fixt" config remote.origin.promisor)" true
check "P1 ...and the suite can diff main [$(head -c 200 "$T/drop/diff")]" '[ "$(drop diff.rc)" = 0 ] && grep -qx -- "-base" "$T/drop/diff"'

# ── L1 ──────────────────────────────────────────────────────────────────────
repair; rm -f "$H/bin/lib/pr-tree-run.sh"; tick
eq "L1 no runner: rc 1, and no PR is read" "$(cat "$T/rc"):$(cat "$T/list.log" 2>/dev/null)" 1:
check "L1 ...and it says which function [$(cat "$T/out")]" 'grep -q "ptr_open is not defined" "$T/out"'

echo "archie-pr-tree: $PASS passed, $FAIL failed"
[ "$FAIL" = 0 ]
