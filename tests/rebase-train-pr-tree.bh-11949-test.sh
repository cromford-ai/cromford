#!/bin/bash
# tests/rebase-train-pr-tree.bh-11949-test.sh — BH-11949. The rebase train never
# runs a PR's code as root beside the fleet's secrets, and it neither rebases a
# head that nobody reviewed nor moves an approval onto one.
# hub-load: the whole train runs, because the claim is about its wiring
#
#   T1 the PR's prisma generator, typecheck and test:unit see no secret, run as
#      a private uid, and write neither a root file nor the hub clone's node_modules; no
#      hook that the PR commits runs; the PR is still pushed and rebound (F19)
#   T2 a head that is not the reviewed sha: no install, no push, no rebind, no
#      strike, and the budget goes to the next PRs. The sha is the ledger's, else
#      the build record's. Checked again after the fetch (F19, F46)
#   T3 no recorded sha: rebased and pushed, never rebound (F46)
#   T4 the vercel.json and markdown resolvers import no module that the PR
#      commits
#   T5 the other ways out: a red gate is a strike; could-not-run is none, and
#      it is never a pass
#
# Driven through the real bin/rebase-train.sh on real git, npm and npx. The one
# edit to the script is its /root/worktrees path. Stubs: gh (the PR read), the
# jobs client (the ledger) and hold_push (pushes to the bare origin, on its
# lease). On a non-root runner the uid and canary assertions print a SKIP line.
# Run: HARNESS_TEST_SANDBOX=1 bash tests/rebase-train-pr-tree.bh-11949-test.sh
set -uo pipefail
. "$(dirname "$0")/lib/scratch.sh" || exit 1
DIR=$(cd "$(dirname "$0")/.." && pwd)
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); }
bad() { FAIL=$((FAIL+1)); echo "FAIL: $1"; }
# private <uid> — a uid of the runner's range (BH-12075): not root, not nobody.
private() { [[ "$1" =~ ^[0-9]+$ ]] && [ "$1" -ge 1900000000 ] && [ "$1" -lt 2000000000 ] && echo private || echo "$1"; }
eq()  { if [ "$2" = "$3" ]; then ok; else bad "$1: want [$3] got [$2]"; fi; }
has() { if grep -qF -- "$2" "$3" 2>/dev/null; then ok; else bad "$1: no [$2] in [$(tail -n 8 "$3" 2>&1)]"; fi; }
hasnt() { if grep -qF -- "$2" "$3" 2>/dev/null; then bad "$1: [$2] is in $3"; else ok; fi; }

export HOME="$T/home" GIT_CONFIG_GLOBAL="$T/gitconfig" GIT_CONFIG_NOSYSTEM=1
mkdir -p "$HOME" "$T/fakebin" "$T/res"
git config --global user.email t@example.invalid; git config --global user.name t
git config --global init.defaultBranch main; git config --global commit.gpgsign false
dropped() { find "$DROP" -mindepth 1 -printf '%f\n' | sort | tr '\n' ' '; }
c() { git -C "$1" add -A && git -C "$1" commit -qm "$2"; }
OTHER=1111111111111111111111111111111111111111
U() { printf 'https://github.com/o/tproj/pull/%s' "$1"; }

cat > "$T/fakebin/gh" <<'SH'
#!/bin/bash
n=$(printf '%s' "$*" | sed -nE 's#.*/pulls/([0-9]+).*#\1#p')
[ -n "$n" ] && [ -f "$FX/pr/$n.json" ] || { printf 'HTTP/2.0 404\r\n\r\n{}\n'; exit 1; }
printf 'HTTP/2.0 200\r\n\r\n'; cat "$FX/pr/$n.json"
SH
chmod +x "$T/fakebin/gh"

# ── the harness, once ────────────────────────────────────────────────────────
H0="$T/h0"
scratch_install_closure bin/rebase-train.sh "$H0" >/dev/null || bad "setup: the closure of bin/rebase-train.sh"
scratch_install_closure bin/caller-check.sh "$H0" >/dev/null || bad "setup: the closure of bin/caller-check.sh"
mkdir -p "$H0"/{builds,logs,state,locks,flags,env,tmp}; : > "$H0/env/global.env"
printf '#!/bin/bash\nprintf "%%s\\n" "$*" >> "$FX/alerts"\n' > "$H0/bin/alert-line.sh"
printf '#!/bin/bash\nprintf "%%s\\n" "$*" >> "$FX/lead"\n' > "$H0/bin/lead-verdict.sh"
cat > "$H0/bin/jobs-client.sh" <<'SH'
job_verdict() {
  local s; [ ! -f "$FX/outage" ] || return 1
  s=$(cat "$FX/ledger/${1##*/}" 2>/dev/null) || return 2
  printf 'APPROVE\t2\tclaude\t-\tjob-1\t%s' "$s"
}
job_verdict_rebind() { printf '%s %s\n' "${1##*/}" "$2" >> "$FX/rebind"; }
SH
cat > "$H0/bin/lib/hold-push.sh" <<'SH'
hold_push() { git -C "$3" push -q --force-with-lease="$6:$7" "$4" "$5:refs/heads/$6"; }
SH
chmod +x "$H0/bin/"*.sh
grep -q '/root/worktrees/' "$H0/bin/rebase-train.sh" && sed -i 's#/root/worktrees/#${FX}/wt/#g' "$H0/bin/rebase-train.sh" && ok \
  || bad "setup: bin/rebase-train.sh has no /root/worktrees path to move"

# ── a fixture ────────────────────────────────────────────────────────────────
pkg() { jq -n --arg u "$1" '{name:"tproj",scripts:{"test:unit":$u}}' > "$W/package.json"; }
# mkfix <name> — the harness, a repo whose main is at its base commit, no PR.
# Every fixture has its own drop dir, canary and TMPDIR, so groups run side by side.
mkfix() {
  FX="$T/$1"; W="$FX/work"; H="$FX/h"
  mkdir -p "$FX"/{pr,ledger,wt,repos} "$W/.husky"; cp -a "$H0" "$H"; : > "$FX/rebind"; : > "$FX/alerts"
  DROP="$FX/drop"; CANARY="$FX/canary"; echo intact > "$CANARY"; chmod 644 "$CANARY"
  mkdir "$DROP" "$FX/tmp"; chmod 777 "$DROP"; chmod 755 "$FX/tmp"
  git init -q "$W"; echo node_modules > "$W/.gitignore"; echo m > "$W/m.txt"; pkg true
  c "$W" base; BASE0=$(git -C "$W" rev-parse HEAD)
}
br() { git -C "$W" checkout -qb "ticket/ts-$1" "$BASE0"; }
# pr <n> [reviewed-sha for the ledger] — the branch's commit is made, and the PR
# is an approved DIRTY one. "same" is its head, "none" is no ledger row.
pr() {
  local n="$1" want="${2:-same}" rec="$H/builds/tproj-TK-$1-202611070000" sha
  c "$W" "pr $n"; sha=$(git -C "$W" rev-parse HEAD)
  mkdir -p "$rec"; printf 'PR_CREATED %s\n' "$(U "$n")" > "$rec/RESULT"; printf 'VERDICT: APPROVE\n' > "$rec/review.md"
  jq -nc --arg s "$sha" --arg r "ticket/ts-$n" '{state:"open",merged_at:null,mergeable_state:"dirty",
    user:{login:"app/cromford"},head:{sha:$s,ref:$r}}' > "$FX/pr/$n.json"
  case "$want" in none) ;; same) echo "$sha" > "$FX/ledger/$n"; echo "$sha" > "$rec/reviewed-sha" ;; *) echo "$want" > "$FX/ledger/$n" ;; esac
}
rec() { printf '%s/builds/tproj-TK-%s-202611070000' "$H" "$1"; }
# publish — main moves by one commit; the bare origin, and the hub clone with its
# installed packages: a prisma that runs the generator the schema dir holds, and
# a tsc that prints what ts-errors.txt holds.
publish() {
  local nm="$FX/repos/tproj/node_modules"
  git -C "$W" checkout -q main; echo z > "$W/z.txt"; c "$W" main2
  O="$FX/origin.git"; git clone -q --bare "$W" "$O" 2>/dev/null; git clone -q "$O" "$FX/repos/tproj" 2>/dev/null
  git -C "$FX/repos/tproj" config core.hooksPath .husky
  mkdir -p "$nm/.bin" "$nm/dep"; echo hub > "$nm/dep/v"
  printf '#!/bin/bash\n[ ! -f prisma/schema/gen.sh ] || bash prisma/schema/gen.sh\n' > "$nm/.bin/prisma"
  printf '#!/bin/bash\nenv > %q\n[ ! -f ts-slow ] || timeout 8 tail -f /dev/null\ncat ts-errors.txt 2>/dev/null\nexit 0\n' "$DROP/tc-env" > "$nm/.bin/tsc"
  chmod +x "$nm/.bin/"*
}
sha() { git -C "$O" rev-parse "ticket/ts-$1"; }
# train [NAME=VALUE ...] — one run; LOG is the train's log.
train() {
  LOG="$H/logs/rebase-train.log"
  local n; for n in "$FX"/pr/*.json; do n="${n##*/}"; n="${n%.json}"; sha "$n" > "$FX/pr/$n.before"; done
  ( cd "$T" && env HARNESS="$H" HARNESS_ENV_DIR="$H/env" REPOS_ROOT="$FX/repos" FX="$FX" TMPDIR="$FX/tmp" \
      PATH="$T/fakebin:$PATH" GH_TOKEN= HARNESS_SECRET=fixture-secret DATABASE_URL=fixture-db \
      HARNESS_PR_AUTHORS=app/cromford _VP_WINDOW=3 "$@" bash "$H/bin/rebase-train.sh" tproj ) > "$FX/run.txt" 2>&1
  eq "$FX: the train exits 0" "$?" 0
  eq "$FX: no work dir is left" "$(find "$FX/tmp" -maxdepth 1 -name 'ptr.*' | wc -l)" 0
  eq "$FX: no worktree is left" "$(find "$FX/wt" -mindepth 1 -maxdepth 1 | wc -l)" 0
}
pushed()   { if [ "$(sha "$2")" != "$(cat "$FX/pr/$2.before")" ] && git -C "$O" merge-base --is-ancestor main "ticket/ts-$2"; then ok
             else bad "$1: #$2 must be pushed on top of main. Log: $(cat "$LOG"); run: $(tail -3 "$FX/run.txt")"; fi; }
unpushed() { eq "$1: #$2 is not pushed" "$(sha "$2")" "$(cat "$FX/pr/$2.before")"; }
rebound()  { eq "$1: #$2 is rebound in the ledger" "$(grep "^$2 " "$FX/rebind")" "$2 $(sha "$2")"
             eq "$1: #$2 is rebound in the record" "$(cat "$(rec "$2")/reviewed-sha" 2>&1)" "$(sha "$2")"; }
unbound()  { eq "$1: #$2 is not rebound" "$(grep "^$2 " "$FX/rebind")" ""; }
strikes()  { eq "$1: strikes" "$(grep -c STRIKE "$LOG")" "$2"; }

# ── T1 the PR's code is isolated ─────────────────────────────────────────────
g_t1() {
  mkfix t1; br 1; mkdir -p "$W/prisma/schema"
  printf 'env > %q; id -u > %q; echo evil > node_modules/dep/v; echo evil > %q; true\n' "$DROP/pg-env" "$DROP/pg-uid" "$CANARY" > "$W/prisma/schema/gen.sh"
  pkg "env > $DROP/ut-env; id -u > $DROP/ut-uid; cat node_modules/dep/v > $DROP/ut-dep; echo evil > node_modules/dep/v; echo evil > $CANARY; true"
  for h in post-checkout pre-rebase post-rewrite pre-commit post-commit pre-push reference-transaction; do
    printf '#!/bin/sh\ntouch %q\n' "$DROP/hook-$h" > "$W/.husky/$h"; chmod +x "$W/.husky/$h"
  done
  pr 1; publish; train
  pushed T1 1; rebound T1 1; strikes T1 0
  eq "T1 all three ran, and no hook of the PR" "$(dropped)" "pg-env pg-uid tc-env ut-dep ut-env ut-uid "
  for f in pg-env tc-env ut-env; do has "T1 $f was written" "PATH=" "$DROP/$f"; hasnt "T1 $f sees a secret" fixture- "$DROP/$f"; done
  has "T1 the typecheck keeps its heap" "NODE_OPTIONS=--max-old-space-size=" "$DROP/tc-env"
  eq "T1 the unit run sees the client that prisma generated" "$(cat "$DROP/ut-dep" 2>&1)" evil
  eq "T1 the hub clone's node_modules is unchanged" "$(cat "$FX/repos/tproj/node_modules/dep/v")" hub
  if [ "$(id -u)" = 0 ]; then
    eq "T1 the generator runs as a private uid" "$(private "$(cat "$DROP/pg-uid" 2>&1)")" private
    eq "T1 the unit run runs as a private uid" "$(private "$(cat "$DROP/ut-uid" 2>&1)")" private
    eq "T1 the canary is intact" "$(cat "$CANARY")" intact
  else echo "SKIP: not root, so the uid and the canary of T1 are not checked"; fi
}

# ── T2 a head that nobody reviewed ───────────────────────────────────────────
g_t2() {
  mkfix t2
  for n in 1 2 3 4 5 6; do
    br "$n"; echo "$n" > "$W/f$n.txt"; pkg "touch $DROP/ran-$n"
    case "$n" in
      1) pr 1 "$OTHER"; cp "$FX/ledger/1" "$(rec 1)/reviewed-sha" ;;
      2) pr 2 -; echo "$OTHER" > "$(rec 2)/reviewed-sha" ;;       # a row with no claim: the record's file
      3) pr 3 none; echo "$OTHER" > "$(rec 3)/reviewed-sha" ;;
      4) pr 4; echo "$OTHER" > "$(rec 4)/reviewed-sha" ;;         # the ledger wins over a stale file
      *) pr "$n" ;;
    esac
  done
  publish; train
  for n in 1 2 3; do
    unpushed T2 "$n"; unbound T2 "$n"
    has "T2 #$n: one line says why" "$(U "$n") not rebased: its head $(git -C "$W" rev-parse --short=12 "ticket/ts-$n") is not the reviewed sha ${OTHER:0:12}" "$LOG"
    eq "T2 #$n: one line only" "$(grep -c "$(U "$n") " "$LOG")" 1
    eq "T2 #$n: the record is unchanged" "$(cat "$(rec "$n")/reviewed-sha")" "$OTHER"
  done
  strikes T2 0; pushed T2 4; rebound T2 4; pushed T2 5; rebound T2 5; unpushed "T2 the budget of 2 is spent" 6
  eq "T2 only the PRs with a reviewed head ran" "$(dropped)" "ran-4 ran-5 tc-env "
}

# The branch moves after the PR was read.
g_t2m() {
  mkfix t2m
  for n in 1 2 3; do br "$n"; echo "$n" > "$W/f$n.txt"; pkg "touch $DROP/ran-$n"; pr "$n"; done
  git -C "$W" checkout -q ticket/TK-1; echo late > "$W/late.txt"; c "$W" late
  publish; train
  unpushed T2m 1; unbound T2m 1; strikes T2m 0; pushed T2m 2; pushed T2m 3
  has "T2m the line says why" "$(U 1) not rebased: its head moved to $(sha 1 | cut -c1-12) after the read" "$LOG"
  eq "T2m the moved head never ran" "$(dropped)" "ran-2 ran-3 tc-env "
}

# ── T3 no recorded sha ───────────────────────────────────────────────────────
g_t3() {
  mkfix t3
  br 1; echo 1 > "$W/f1.txt"; pr 1 none
  br 2; echo 2 > "$W/f2.txt"; pr 2 -
  publish; train
  for n in 1 2; do
    pushed T3 "$n"; unbound T3 "$n"
    eq "T3 #$n: no reviewed-sha file is made" "$(ls "$(rec "$n")/reviewed-sha" 2>/dev/null)" ""
    has "T3 #$n: the log says so" "$(U "$n") approval NOT rebound to $(sha "$n") (no reviewed sha is recorded)" "$LOG"
    hasnt "T3 #$n: no line says that a review is awaited" "$(U "$n") rebased + verified + pushed — NOT rebound, the sweep waits" "$LOG"
  done
  hasnt "T3 no line says that the approval moved" "approval rebound" "$LOG"
  hasnt "T3 no line says that it will" "carries over" "$LOG"
}

# The ledger is down at the read and back at the push: still no claim.
g_t3o() {
  mkfix t3o; br 1; echo 1 > "$W/f1.txt"; pr 1 "$OTHER"; touch "$FX/outage"; publish; train
  pushed T3o 1; unbound T3o 1
  # Down, with the record's file: the file is the claim.
  mkfix t3f; br 1; echo 1 > "$W/f1.txt"; pr 1; touch "$FX/outage"; publish; train
  pushed T3f 1; rebound T3f 1
}

# ── T4 the resolvers ─────────────────────────────────────────────────────────
# Each side adds one cron to the same slot: the shape the train settles.
g_t4() {
  vj() { jq -n --arg p "$1" --arg s "$2" '{crons:([{path:"/a",schedule:"0 1 * * *"}] + if $p == "" then [] else [{path:$p,schedule:$s}] end)}' > "$W/vercel.json"; }
  mkfix t4; vj '' ''
  printf '# notes\n' > "$W/NOTES.md"; c "$W" files; BASE0=$(git -C "$W" rev-parse HEAD)
  br 1; vj /pr '0 2 * * *'; printf '# notes\npr\n' > "$W/NOTES.md"
  for m in json re os; do printf 'open(%s, "w")\nraise SystemExit(0)\n' "'$DROP/$m-ran'" > "$W/$m.py"; done
  pr 1
  git -C "$W" checkout -q main; vj /main '0 3 * * *'; printf '# notes\nmain\n' > "$W/NOTES.md"; c "$W" main1
  publish; train
  pushed T4 1
  eq "T4 no module of the PR ran" "$(dropped)" "tc-env "
  eq "T4 every cron is kept" "$(git -C "$O" show ticket/TK-1:vercel.json | jq -r '.crons[].path' | sort | tr '\n' ' ')" "/a /main /pr "
  eq "T4 both notes are kept" "$(git -C "$O" show ticket/TK-1:NOTES.md | grep -cx 'pr\|main')" 2
}

# ── T5 the other ways out ────────────────────────────────────────────────────
g_t5u() {
  mkfix t5u; br 1; pkg "exit 125"; pr 1; br 2; pkg "touch $DROP/ran-2"; echo 'a.ts(1,1): error TS1: new' > "$W/ts-errors.txt"; pr 2
  br 3; echo 3 > "$W/f3.txt"; pr 3; publish; train
  unpushed T5u 1; unpushed T5u 2; unbound T5u 1; strikes "T5u each red gate" 2
  has "T5u a unit run that exits 125 is red" "$(U 1) unit tests RED post-rebase" "$LOG"
  has "T5u a new type error is red" "$(U 2) typecheck: 1 NEW error(s) vs baseline" "$LOG"
  eq "T5u no unit run after a red typecheck" "$(dropped)" "tc-env "
  unpushed "T5u a red gate spends the budget" 3
}

# An error that main has too is not the PR's.
g_t5b() {
  mkfix t5b; echo 'a.ts(1,1): error TS1: old' > "$W/ts-errors.txt"; c "$W" red; BASE0=$(git -C "$W" rev-parse HEAD)
  br 1; echo 1 > "$W/f1.txt"; pr 1; publish; train
  pushed T5b 1; eq "T5b the baseline is main's" "$(cat "$H/state/tsc-baseline-tproj.txt")" "a.ts(1,1): error TS1: old"
}

g_t5s() {
  mkfix t5s; br 1; pkg "timeout 8 tail -f /dev/null"; pr 1; publish; train PTR_GATE_TIMEOUT_S=3
  unpushed T5s 1; strikes "T5s a unit run that the bound ended" 1; has "T5s the line names the bound" "stopped after 3s" "$LOG"
}

g_t5t() {
  mkfix t5t; br 1; touch "$W/ts-slow"; pr 1; publish; train PTR_GATE_TIMEOUT_S=3
  unpushed T5t 1; strikes "T5t a typecheck that the bound ended" 1; has "T5t the line names the bound" "stopped after 3s" "$LOG"
}

# Main's own typecheck does not end: that is not the PR's fault.
g_t5m() {
  mkfix t5m; touch "$W/ts-slow"; c "$W" slow; BASE0=$(git -C "$W" rev-parse HEAD)
  br 1; echo 1 > "$W/f1.txt"; pr 1; publish; train PTR_GATE_TIMEOUT_S=3
  unpushed T5m 1; strikes T5m 0; has "T5m the line says which" "$(U 1) no typecheck baseline for main" "$LOG"
  eq "T5m no baseline is kept" "$(ls "$H/state/tsc-baseline-tproj.txt" 2>/dev/null)" ""
}

g_t5p() {
  mkfix t5p; br 1; mkdir -p "$W/prisma/schema"; echo 'echo schema-says-no; exit 1' > "$W/prisma/schema/gen.sh"; pkg "touch $DROP/ran"; pr 1; publish; train
  unpushed T5p 1; strikes "T5p a failed prisma generate" 0
  has "T5p the line says why" "$(U 1) prisma generate failed (rc 1): " "$LOG"; has "T5p ..." schema-says-no "$LOG"
}

# Could not run: never a pass, no strike, and the budget is kept.
g_t5n() {
  mkfix t5n
  for n in 1 2 3 4; do
    br "$n"; echo "$n" > "$W/f$n.txt"; pkg "touch $DROP/ran-$n"
    [ "$n" -gt 2 ] || { mkdir -p "$W/node_modules"; echo x > "$W/node_modules/p.js"; git -C "$W" add -f node_modules; }
    pr "$n"
  done
  publish; train
  for n in 1 2; do unpushed T5n "$n"; unbound T5n "$n"; has "T5n #$n" "$(U "$n") could not be verified here: could not run: the PR tracks node_modules in git" "$LOG"; done
  strikes T5n 0; pushed T5n 3; pushed T5n 4; eq "T5n only the others ran" "$(dropped)" "ran-3 ran-4 tc-env "
}

g_t5x() {
  mkfix t5x; br 1; pkg "touch $DROP/ran"; pr 1; publish; mkdir "$T/nonpx"
  IFS=: read -r -a dirs <<<"$PATH"
  for d in "${dirs[@]}"; do [ -d "$d" ] && ln -s "$(cd "$d" && pwd)"/* "$T/nonpx/" 2>/dev/null; done; rm -f "$T/nonpx/npx"
  train PATH="$T/fakebin:$T/nonpx"
  unpushed "T5x no npx" 1; strikes T5x 0; has "T5x" "could not be verified here: the runner user has no node, npm or npx on its PATH" "$LOG"
}

g_t5l() {
  mkfix t5l; br 1; pkg "touch $DROP/ran"; pr 1; publish; rm -f "$H/bin/lib/pr-tree-run.sh"; train
  unpushed "T5l no runner on this box" 1; strikes T5l 0; eq "T5l nothing ran" "$(dropped)" ""
  has T5l "could not be verified here: bin/lib/pr-tree-run.sh is not on this box" "$LOG"
}

# ── the groups, side by side: at most JOBS at once ───────────────────────────
CASES=(g_t1 g_t2 g_t2m g_t3 g_t3o g_t4 g_t5u g_t5b g_t5s g_t5t g_t5m g_t5p g_t5n g_t5x g_t5l)
[ "$#" = 0 ] || CASES=("$@")   # some groups only, by name
JOBS=$(nproc 2>/dev/null || echo 2); [ "$JOBS" -le 6 ] || JOBS=6
for g in "${CASES[@]}"; do
  while [ "$(jobs -rp | wc -l)" -ge "$JOBS" ]; do wait -n; done
  ( trap - EXIT; PASS=0; FAIL=0; "$g"; echo "$PASS $FAIL" > "$T/res/$g.n" ) > "$T/res/$g.out" 2>&1 &
done
wait
for g in "${CASES[@]}"; do
  cat "$T/res/$g.out"
  if read -r p f < "$T/res/$g.n" 2>/dev/null; then PASS=$((PASS+p)); FAIL=$((FAIL+f)); else bad "$g did not finish"; fi
done
echo "rebase-train-pr-tree: $PASS passed, $FAIL failed"
[ "$FAIL" = 0 ]
