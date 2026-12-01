#!/bin/bash
# tests/suite-fold-lane.bh-10686-test.sh — BH-10686: THE DAILY HUB LANE FOLDS
# THE PER-TICKET SUITES THAT MERGED PRs ADDED.
#
#   R1-R10  bin/suite-fold-lane.sh record: which added suites are in the record.
#   T-*     one tick of the real lane per exit path (the plan's acceptance list).
#
# HOW IT DRIVES (D2): every T case runs the real lane script against a real
# bare origin, a real checkout and a real git worktree. Only the hub check and
# the GitHub calls (gh_rest, gh_rest_var, gh_default_auth_for_slug, hold_push,
# pr_trailers_apply) are recorders in a fixture file, sourced through the
# sandbox-only SUITE_FOLD_LANE_FIXTURE seam. hold_push's recorder really pushes
# to the local bare origin. A fake `gh` on PATH records any call of the binary.
# bin/suite-fold.sh in the fixture tree is a fake that prints the documented
# report lines (FOLD/SKIP/TEST-CHANGE/summary) and edits the tree; T-REAL runs
# the real tool when this tree has it.
#
# Each case builds its own origin, checkout and harness dir under $T/<case>:
# no shared data, no order dependence. No network, no secrets.
set -uo pipefail
# shellcheck source=lib/scratch.sh
. "$(dirname "$0")/lib/scratch.sh" || exit 1
DIR=$(cd "$(dirname "$0")/.." && pwd)

PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); }
bad() { FAIL=$((FAIL+1)); echo "FAIL: $1"; }

command -v git >/dev/null || { echo "suite-fold-lane: git is required"; exit 2; }
command -v jq >/dev/null || { echo "suite-fold-lane: jq is required"; exit 2; }

export GIT_AUTHOR_NAME=fixture GIT_AUTHOR_EMAIL=fixture@example.com
export GIT_COMMITTER_NAME=fixture GIT_COMMITTER_EMAIL=fixture@example.com
SLUG=example/fixture-repo
NOW=$(date -u -d '2026-10-15T00:00:00Z' +%s)
day() { date -u -d "@$((NOW - $1 * 86400))" '+%Y-%m-%dT%H:%M:%SZ'; }  # day <days ago>
LANE_SRC="$DIR/bin/suite-fold-lane.sh"
[ -f "$LANE_SRC" ] || echo "FAIL: $LANE_SRC is missing (every case below runs anyway)"

# ── the fake fold tool (the fixture tree's bin/suite-fold.sh) ─────────────
# Its mode per topic comes from $SFL_F/mode.<topic> (default fold).
cat > "$T/fake-tool.sh" <<'SH'
#!/bin/bash
# fake bin/suite-fold.sh: fold <topic> --write --repo DIR ... (BH-10685 interface)
F="${SFL_F:?}"
topic="$2"; repo=""; quar=""
shift 2
while [ $# -gt 0 ]; do
  case "$1" in --repo) repo="$2"; shift 2 ;; --quarantine) quar="$2"; shift 2 ;; --project|--prs) shift 2 ;; *) shift ;; esac
done
echo "tool $topic quar=$(cat "$quar" 2>/dev/null)" >> "$F/toolcalls"
mode=$(cat "$F/mode.$topic" 2>/dev/null || echo fold)
cd "$repo" || exit 2
nf=0; ns=0; i=0
for m in tests/"$topic".bh-*-test.sh; do
  [ -f "$m" ] || continue
  i=$((i + 1)); k="${m#tests/$topic.bh-}"; k="${k%-test.sh}"
  if [ "$mode" = fold ] || [ "$mode" = dirty ] || { [ "$mode" = partial ] && [ "$i" = 1 ]; }; then
    echo "FOLD $m $k"; nf=$((nf + 1))
    git rm -q "$m"
    printf 'echo %s\n' "$k" >> "tests/$topic-test.sh"
    echo "TEST-CHANGE: $m — folded into tests/$topic-test.sh; case bh-$k"
  elif [ "$mode" = hold ] || [ "$mode" = partial ]; then
    echo "SKIP $m $k open-pr #77"; ns=$((ns + 1))
  fi
done
case "$mode" in
  refuse) echo "suite-fold: $topic refused: target exists and is not a fold target"; exit 1 ;;
  usage)  echo "usage: suite-fold.sh fold <topic> ..." >&2; exit 2 ;;
  dirty)  echo "# touched" >> bin/x.sh ;;
esac
echo "suite-fold: $topic folded $nf, skipped $ns, files changed $((nf + (nf > 0 ? 1 : 0)))"
exit 0
SH

# ── the scratch harness skeleton ────────────────────────────────────────────
H0="$T/h0"
mkdir -p "$H0/bin" "$H0/env"
: > "$H0/env/global.env"
printf '#!/bin/bash\n[ "${BASH_SOURCE[0]}" = "$0" ] || return 0\nexit 0\n' > "$H0/bin/jobs-client.sh"
printf '#!/bin/bash\nprintf "%%s\\n" "$*" >> "$SFL_F/alerts"\n' > "$H0/bin/lane-alert.sh"
chmod +x "$H0/bin/jobs-client.sh" "$H0/bin/lane-alert.sh"
scratch_install_closure bin/suite-fold-lane.sh "$H0" >/dev/null 2>&1
mkdir -p "$T/fakebin"
printf '#!/bin/bash\necho "gh-binary $*" >> "$SFL_F/calls"\nexit 1\n' > "$T/fakebin/gh"
chmod +x "$T/fakebin/gh"

cat > "$T/fx.sh" <<'SH'
F="${SFL_F:?}"
is_hub_box() { [ ! -e "$F/nothub" ]; }
local_box_name() { echo hub; }
gh_default_auth_for_slug() { echo "auth $*" >> "$F/calls"; return 0; }
pr_trailers_apply() { echo "trailers $2 $3" >> "$F/calls"; printf '\nHarness-Job: %s\n' "$2" >> "$1"; }
hold_push() {
  echo "hold_push $*" >> "$F/calls"
  [ -e "$F/push.fail" ] && return 1
  git -C "$3" push -q "$4" "$5:refs/heads/$6"
}
gh_rest_var() {
  echo "gh_rest_var $2 $3 token=${GH_TOKEN:+set}" >> "$F/calls"
  GH_REST_STATUS=$(cat "$F/quar.status" 2>/dev/null || echo 200)
  if [ -e "$F/quar.fail" ]; then printf -v "$1" '%s' ""; return 75; fi
  printf -v "$1" '%s' '{"name":"CI_QUARANTINE","value":"tests/flaky.sh"}'
}
gh_rest() {
  echo "gh_rest $1 $2" >> "$F/calls"
  if [ "$1" = POST ] && [ "$3" = --input ]; then cp "$4" "$F/post.json"; fi
  GH_REST_STATUS=$(cat "$F/post.status" 2>/dev/null || echo 201)
  if [ "${GH_REST_STATUS#2}" != "$GH_REST_STATUS" ]; then
    cat "$F/post.body" 2>/dev/null || echo '{"number":901,"html_url":"https://github.example/example/fixture-repo/pull/901"}'
    return 0
  fi
  echo '{"message":"Validation Failed"}'; return 1
}
SH

# ── fixture repos ───────────────────────────────────────────────────────────
# mkrepo <dir> [notool] — main with one base commit 60 days old.
mkrepo() {
  local s="$1"
  mkdir -p "$s/bin" "$s/tests" "$s/config"
  printf '#!/bin/bash\necho x\n' > "$s/bin/x.sh"
  printf 'catalog/suite-registry.txt\tfixture\n' > "$s/config/suite-fold.registries.tsv"
  printf '# suites\n' > "$s/tests/README.md"
  if [ "${2:-}" != notool ]; then cp "$T/fake-tool.sh" "$s/bin/suite-fold.sh"; chmod +x "$s/bin/suite-fold.sh"; fi
  git -C "$s" init -q -b main
  git -C "$s" add -A
  GIT_AUTHOR_DATE=$(day 60) GIT_COMMITTER_DATE=$(day 60) git -C "$s" commit -qm base
}
_write() { local s="$1" f; shift; for f in "$@"; do mkdir -p "$s/$(dirname "$f")"; printf 'echo %s\n' "$f" >> "$s/$f"; done; }
# add_merge <dir> <days ago> <file>... — a PR branch that adds the files, merged --no-ff.
PRN=0
add_merge() {
  local s="$1" at; at=$(day "$2"); shift 2
  PRN=$((PRN + 1))
  git -C "$s" checkout -q -b "pr-$PRN" main
  _write "$s" "$@"; git -C "$s" add -A
  GIT_AUTHOR_DATE=$at GIT_COMMITTER_DATE=$at git -C "$s" commit -qm "pr adds $*"
  git -C "$s" checkout -q main
  GIT_AUTHOR_DATE=$at GIT_COMMITTER_DATE=$at git -C "$s" merge -q --no-ff -m "Merge pr ($*)" - >/dev/null
}
# direct <dir> <days ago> <msg> — commit what is in the tree (a squash merge on main).
direct() {
  local s="$1" at; at=$(day "$2")
  git -C "$s" add -A
  GIT_AUTHOR_DATE=$at GIT_COMMITTER_DATE=$at git -C "$s" commit -qm "$3"
}
# publish <case dir> — origin.git and repos/fixture-repo from <case>/src.
publish() {
  git init -q --bare -b main "$1/origin.git"
  git -C "$1/src" push -q "$1/origin.git" main:main
  mkdir -p "$1/repos"
  git clone -q --no-local "$1/origin.git" "$1/repos/fixture-repo"
}
# newcase <name> [notool] — a fresh case dir with src, harness and fixture answers.
newcase() {
  C="$T/$1"; F="$C/f"
  mkdir -p "$C/tmp" "$F"
  cp -a "$H0" "$C/h"
  mkdir -p "$C/h/state/overlap-guard"
  printf '[]\n' > "$C/h/state/overlap-guard/fixture-repo-prs.json"
  : > "$F/calls"; : > "$F/toolcalls"
  mkrepo "$C/src" "${2:-}"
}
# run <case> [VAR=value ...] — one tick of the real lane; rc in $RC, stdout in $OUT.
# After every tick: one worktree line, no temp dir left.
run() {
  local c="$1"; shift
  env -i PATH="$T/fakebin:$PATH" HOME="$C" HARNESS="$C/h" HARNESS_TEST_SANDBOX=1 SFL_F="$F" \
    SUITE_FOLD_LANE_FIXTURE="$T/fx.sh" SUITE_FOLD_LANE_NOW="$NOW" REPOS_ROOT="$C/repos" \
    HARNESS_REPO="$SLUG" GH_ADMIN_TOKEN=fixture-admin TMPDIR="$C/tmp" "$@" \
    bash "$C/h/bin/suite-fold-lane.sh" > "$C/out" 2> "$C/err"; RC=$?
  OUT=$(cat "$C/out")
  [ "$(git -C "$C/repos/fixture-repo" worktree list 2>/dev/null | grep -c .)" = 1 ] && ok \
    || bad "$c: a worktree was left: $(git -C "$C/repos/fixture-repo" worktree list 2>&1)"
  [ -z "$(ls "$C/tmp" 2>/dev/null | grep '^suite-fold-lane\.')" ] && ok || bad "$c: a temp dir was left: $(ls "$C/tmp")"
}
lastlog() { tail -1 "$C/h/logs/suite-fold-lane.log" 2>/dev/null; }
nlog() { grep -c . "$C/h/logs/suite-fold-lane.log" 2>/dev/null || echo 0; }
ncalls() { grep -c . "$F/calls"; }
posts() { grep -c "^gh_rest POST repos/$SLUG/pulls\$" "$F/calls"; }
pushes() { grep -c '^hold_push ' "$F/calls"; }
nalerts() { cat "$F/alerts" 2>/dev/null | grep -c .; }
# one_warn <case> <id> — exactly one alert, with that id and --severity warn.
one_warn() {
  [ "$(nalerts)" = 1 ] && grep -q -- "^--severity warn --id $2 suite-fold-lane " "$F/alerts" && ok \
    || bad "$1: want exactly 1 warn $2, got: $(cat "$F/alerts" 2>/dev/null)"
}
no_alert() { [ "$(nalerts)" = 0 ] && ok || bad "$1: an alert was sent: $(cat "$F/alerts")"; }
# two_topics — alpha and beta, each added by its own merge commit in the window.
two_topics() {
  add_merge "$C/src" 3 tests/alpha.bh-1-test.sh
  add_merge "$C/src" 2 tests/beta.bh-2-test.sh
}

# ── R1-R10: the record ───────────────────────────────────────────────────────
newcase rec
S="$C/src"
_write "$S" tests/old.bh-1-test.sh tests/mod.bh-1-test.sh tests/pre-fix.bh-2-test.sh
direct "$S" 40 "old suites"                                  # R8: before the window
add_merge "$S" 10 tests/foo.bh-1-test.sh                     # R1: a merge commit adds it
add_merge "$S" 9 tests/foo.bh-12.3-test.sh                   # R2: a dotted key
_write "$S" tests/bar-baz.bh-7-test.sh; direct "$S" 8 "squash adds bar-baz"   # R3: a squash commit
_write "$S" tests/mod.bh-1-test.sh; direct "$S" 7 "modify mod"                # R4: modified, not added
add_merge "$S" 6 tests/mc/sub.bh-1-test.sh                   # R5: not top level
add_merge "$S" 5 tests/nokey-test.sh tests/ts.bh-1.test.ts   # R6: no key, other format
add_merge "$S" 4 tests/gone.bh-1-test.sh                     # R7: added, then folded
git -C "$S" rm -q tests/gone.bh-1-test.sh; direct "$S" 3 "fold gone"
add_merge "$S" 3 tests/pre.bh-1-test.sh                      # R9: `pre` vs `pre-fix`
git -C "$S" rm -q tests/pre.bh-1-test.sh; direct "$S" 2 "fold pre"
# R10: a PR branch forked from the base (before the 40-day-old suites), merged
# in the window. Against its second parent the merge "adds" tests/old.bh-1;
# against main (the first parent) it adds only its own file.
git -C "$S" checkout -q -b r10 "$(git -C "$S" rev-list --max-parents=0 HEAD)"
_write "$S" bin/r10.sh; git -C "$S" add -A
GIT_AUTHOR_DATE=$(day 2) GIT_COMMITTER_DATE=$(day 2) git -C "$S" commit -qm "r10"
git -C "$S" checkout -q main
GIT_AUTHOR_DATE=$(day 1) GIT_COMMITTER_DATE=$(day 1) git -C "$S" merge -q --no-ff -m "Merge r10" r10 >/dev/null
env -i PATH="$PATH" SUITE_FOLD_LANE_NOW="$NOW" bash "$LANE_SRC" record --repo "$S" > "$C/rec.out" 2> "$C/rec.err"; RC=$?
[ "$RC" = 0 ] && ok || bad "R: record rc=$RC: $(cat "$C/rec.err")"
want=$(printf 'bar-baz\t7\nfoo\t1\nfoo\t12.3')
got=$(cut -f1,2 "$C/rec.out")
[ "$got" = "$want" ] && ok || bad "R1-R10: record is '$got', want '$want'"
grep -qP '^foo\t1\t[0-9a-f]{12}$' "$C/rec.out" && ok || bad "R1: the line has no sha12: $(cat "$C/rec.out")"
for t in mod sub mc nokey ts gone pre old; do
  grep -qx "$t" <<< "$(cut -f1 "$C/rec.out")" && bad "R: topic $t is in the record" || ok
done
# R8 again, the window knob: --days 50 takes the 40-day-old suites too.
env -i PATH="$PATH" SUITE_FOLD_LANE_NOW="$NOW" bash "$LANE_SRC" record --repo "$S" --days 50 > "$C/rec50.out" 2>&1
cut -f1 "$C/rec50.out" | grep -qx old && cut -f1 "$C/rec50.out" | grep -qx pre-fix && ok \
  || bad "R8: --days 50 does not take the 40-day-old suites: $(cat "$C/rec50.out")"
env -i PATH="$PATH" bash "$LANE_SRC" record --days 0 > /dev/null 2>&1; RC=$?
[ "$RC" = 2 ] && ok || bad "R: --days 0 rc=$RC (want 2)"

# ── T-EMPTY: no member added in the window → none, 0 GitHub calls ─────────
newcase empty
_write "$C/src" tests/old.bh-1-test.sh; direct "$C/src" 30 "old suite"
add_merge "$C/src" 2 bin/y.sh
publish "$C"
run T-EMPTY
[ "$RC" = 0 ] && ok || bad "T-EMPTY: rc=$RC: $(cat "$C/err")"
[[ $(lastlog) == *" none" ]] && ok || bad "T-EMPTY: tick is '$(lastlog)'"
[ "$(ncalls)" = 0 ] && ok || bad "T-EMPTY: GitHub calls happened: $(cat "$F/calls")"
[ ! -s "$F/toolcalls" ] && ok || bad "T-EMPTY: the tool ran: $(cat "$F/toolcalls")"

# ── T-TWO: alpha folds, beta is held by an open PR ─────────────────────────
newcase two
two_topics
publish "$C"
echo hold > "$F/mode.beta"
run T-TWO
[ "$RC" = 0 ] && ok || bad "T-TWO: rc=$RC: $(cat "$C/err")"
[[ $(lastlog) =~ \ example/fixture-repo\ recorded=2\ folded=1\ held=1\ refused=0\ deferred=0\ members=2\ opened\ \#901$ ]] && ok \
  || bad "T-TWO: tick is '$(lastlog)'"
[ "$(pushes)" = 1 ] && grep -q '^hold_push fixture-repo none .* origin HEAD suite-fold/merged new$' "$F/calls" && ok \
  || bad "T-TWO: want 1 hold_push to suite-fold/merged (lease new): $(cat "$F/calls")"
[ "$(posts)" = 1 ] && ok || bad "T-TWO: POST pulls count $(posts)"
grep -q '^gh_rest_var GET repos/example/fixture-repo/actions/variables/CI_QUARANTINE token=set$' "$F/calls" && ok \
  || bad "T-TWO: the quarantine read is wrong: $(cat "$F/calls")"
grep -q '^tool alpha quar=tests/flaky.sh$' "$F/toolcalls" && ok || bad "T-TWO: the tool did not get the quarantine list: $(cat "$F/toolcalls")"
B=$(jq -r .body "$F/post.json" 2>/dev/null)
[ "$(jq -r .head "$F/post.json" 2>/dev/null)" = suite-fold/merged ] && [ "$(jq -r .base "$F/post.json" 2>/dev/null)" = main ] && ok \
  || bad "T-TWO: the PR head/base is wrong: $(cat "$F/post.json")"
grep -q '^| `alpha` | 1 | 0 | folded |$' <<< "$B" && grep -q '^| `beta` | 0 | 1 | held |$' <<< "$B" && ok \
  || bad "T-TWO: the topic rows are missing: $B"
# Outside the report fence too, so the pre-review self-check reads it.
sed '/^```text$/q' <<< "$B" | grep -q '^TEST-CHANGE: tests/alpha.bh-1-test.sh — folded into tests/alpha-test.sh' && ok \
  || bad "T-TWO: the TEST-CHANGE line is not at column 0 before the report fence: $B"
grep -q '^```text$' <<< "$B" && grep -q '^SKIP tests/beta.bh-2-test.sh 2 open-pr #77$' <<< "$B" \
  && grep -q '^suite-fold: alpha folded 1, skipped 0' <<< "$B" && ok || bad "T-TWO: the fold report is missing: $B"
grep -q '^Harness-Job: lane:suite-fold-lane$' <<< "$B" && ok || bad "T-TWO: no trailer: $B"
[ "$(grep '^gh_rest' "$F/calls" | grep -cE 'labels|merge')" = 0 ] && [ "$(grep -c '^gh-binary' "$F/calls")" = 0 ] && ok \
  || bad "T-TWO: a label, merge or gh-binary call: $(cat "$F/calls")"
no_alert T-TWO
# The pushed branch: alpha's member gone and its target there; beta kept. The
# record of that tree still holds beta and no longer holds alpha.
git clone -q "$C/origin.git" "$C/after" 2>/dev/null && git -C "$C/after" checkout -q suite-fold/merged 2>/dev/null
[ ! -e "$C/after/tests/alpha.bh-1-test.sh" ] && [ -f "$C/after/tests/alpha-test.sh" ] && [ -f "$C/after/tests/beta.bh-2-test.sh" ] && ok \
  || bad "T-TWO: the pushed tree is wrong: $(ls "$C/after/tests" 2>&1)"
env -i PATH="$PATH" SUITE_FOLD_LANE_NOW="$NOW" bash "$LANE_SRC" record --repo "$C/after" > "$C/rec2.out" 2>&1
[ "$(cut -f1 "$C/rec2.out")" = beta ] && ok || bad "T-TWO: the record after the fold is '$(cat "$C/rec2.out")', want beta only"

# ── T-PARTIAL: one topic, 1 FOLD + 1 SKIP → folded ─────────────────────────
newcase partial
add_merge "$C/src" 3 tests/gamma.bh-1-test.sh
add_merge "$C/src" 2 tests/gamma.bh-2-test.sh
publish "$C"
echo partial > "$F/mode.gamma"
run T-PARTIAL
[ "$RC" = 0 ] && [[ $(lastlog) == *" recorded=1 folded=1 held=0 refused=0 deferred=0 members=2 opened #901" ]] && ok \
  || bad "T-PARTIAL: rc=$RC tick '$(lastlog)' $(cat "$C/err")"

# ── T-REFUSE: tool rc 1 → refused, nothing-foldable, 0 POST ────────────────
newcase refuse
add_merge "$C/src" 3 tests/delta.bh-1-test.sh
publish "$C"
echo refuse > "$F/mode.delta"
run T-REFUSE
[ "$RC" = 0 ] && [[ $(lastlog) == *" folded=0 held=0 refused=1 deferred=0 members=1 nothing-foldable" ]] && ok \
  || bad "T-REFUSE: rc=$RC tick '$(lastlog)'"
[ "$(posts)" = 0 ] && [ "$(pushes)" = 0 ] && ok || bad "T-REFUSE: a push or POST: $(cat "$F/calls")"
no_alert T-REFUSE

# ── T-USAGE: tool rc 2 → tool-usage, rc 1, 0 POST ──────────────────────────
newcase usage
add_merge "$C/src" 3 tests/eps.bh-1-test.sh
publish "$C"
echo usage > "$F/mode.eps"
run T-USAGE
[ "$RC" = 1 ] && [[ $(lastlog) == *" tool-usage" ]] && ok || bad "T-USAGE: rc=$RC tick '$(lastlog)'"
[ "$(posts)" = 0 ] && [ "$(pushes)" = 0 ] && ok || bad "T-USAGE: a push or POST: $(cat "$F/calls")"
one_warn T-USAGE suite-fold-usage

# ── T-CAP: MAX_MEMBERS=1, two one-member topics → folded=1 deferred=1 ──────
newcase cap
two_topics
publish "$C"
run T-CAP SUITE_FOLD_LANE_MAX_MEMBERS=1
[ "$RC" = 0 ] && [[ $(lastlog) == *" recorded=2 folded=1 held=0 refused=0 deferred=1 members=1 opened #901" ]] && ok \
  || bad "T-CAP: rc=$RC tick '$(lastlog)'"
[ "$(cut -d' ' -f2 "$F/toolcalls")" = alpha ] && ok || bad "T-CAP: the tool ran on: $(cat "$F/toolcalls")"
jq -r .body "$F/post.json" | grep -q '^| `beta` | - | - | deferred |$' && ok || bad "T-CAP: beta is not listed deferred"

# ── T-DIRTY: the tool also edits bin/x.sh → dirty, 0 push ──────────────────
newcase dirty
add_merge "$C/src" 3 tests/zeta.bh-1-test.sh
publish "$C"
echo dirty > "$F/mode.zeta"
run T-DIRTY
[ "$RC" = 1 ] && [[ $(lastlog) == *" folded=1 "*" dirty" ]] && ok || bad "T-DIRTY: rc=$RC tick '$(lastlog)'"
[ "$(pushes)" = 0 ] && [ "$(posts)" = 0 ] && ok || bad "T-DIRTY: a push or POST: $(cat "$F/calls")"
one_warn T-DIRTY suite-fold-dirty
grep -q "bin/x.sh" "$F/alerts" && ok || bad "T-DIRTY: the warn does not name bin/x.sh"

# ── T-OPEN: the snapshot shows an open PR on suite-fold/merged ─────────────
newcase open
two_topics
publish "$C"
printf '[{"number":12,"headRefName":"ticket/x"},{"number":55,"headRefName":"suite-fold/merged"}]\n' \
  > "$C/h/state/overlap-guard/fixture-repo-prs.json"
run T-OPEN
[ "$RC" = 0 ] && [[ $(lastlog) == *" open #55" ]] && ok || bad "T-OPEN: rc=$RC tick '$(lastlog)'"
[ "$(ncalls)" = 0 ] && [ ! -s "$F/toolcalls" ] && ok || bad "T-OPEN: calls happened: $(cat "$F/calls" "$F/toolcalls")"

# ── T-SNAP: no snapshot → snapshot-unread, 0 calls ─────────────────────────
newcase snap
two_topics
publish "$C"
rm -f "$C/h/state/overlap-guard/fixture-repo-prs.json"
run T-SNAP
[ "$RC" = 0 ] && [[ $(lastlog) == *" snapshot-unread" ]] && ok || bad "T-SNAP: rc=$RC tick '$(lastlog)'"
[ "$(ncalls)" = 0 ] && ok || bad "T-SNAP: calls happened: $(cat "$F/calls")"

# ── T-QUAR: the quarantine read fails → quarantine-unread, rc 1 ────────────
newcase quar
two_topics
publish "$C"
touch "$F/quar.fail"; echo 403 > "$F/quar.status"
run T-QUAR
[ "$RC" = 1 ] && [[ $(lastlog) == *" quarantine-unread" ]] && ok || bad "T-QUAR: rc=$RC tick '$(lastlog)'"
[ "$(pushes)" = 0 ] && [ ! -s "$F/toolcalls" ] && ok || bad "T-QUAR: a push or a fold happened"
one_warn T-QUAR suite-fold-quarantine
# No admin token at all is the same stop, with no read.
newcase quar2
two_topics
publish "$C"
run T-QUAR-notoken GH_ADMIN_TOKEN=
[ "$RC" = 1 ] && [[ $(lastlog) == *" quarantine-unread" ]] && [ "$(ncalls)" = 0 ] && ok \
  || bad "T-QUAR-notoken: rc=$RC tick '$(lastlog)' calls: $(cat "$F/calls")"

# ── T-NOTOOL: the tree has no bin/suite-fold.sh → no-fold-tool, 0 calls ────
newcase notool notool
two_topics
publish "$C"
run T-NOTOOL
[ "$RC" = 0 ] && [[ $(lastlog) == *" no-fold-tool" ]] && ok || bad "T-NOTOOL: rc=$RC tick '$(lastlog)'"
[ "$(ncalls)" = 0 ] && ok || bad "T-NOTOOL: calls happened: $(cat "$F/calls")"

# ── T-DRY: ACT=0 → would-open, 0 push, 0 POST ──────────────────────────────
newcase dry
two_topics
publish "$C"
run T-DRY SUITE_FOLD_LANE_ACT=0
[ "$RC" = 0 ] && [[ $(lastlog) == *" folded=2 "*" would-open" ]] && ok || bad "T-DRY: rc=$RC tick '$(lastlog)'"
grep -q '^would-open folded=2' <<< "$OUT" && grep -q '^FOLD tests/alpha.bh-1-test.sh 1$' <<< "$OUT" && ok \
  || bad "T-DRY: stdout lacks would-open and the report: $OUT"
[ "$(pushes)" = 0 ] && [ "$(posts)" = 0 ] && ok || bad "T-DRY: a push or POST: $(cat "$F/calls")"

# ── T-PUSH: hold_push fails → push-failed, 0 POST ──────────────────────────
newcase push
two_topics
publish "$C"
touch "$F/push.fail"
run T-PUSH
[ "$RC" = 1 ] && [[ $(lastlog) == *" push-failed" ]] && ok || bad "T-PUSH: rc=$RC tick '$(lastlog)'"
[ "$(posts)" = 0 ] && ok || bad "T-PUSH: a POST happened"
one_warn T-PUSH suite-fold-push

# ── T-PRFAIL: POST 422 → pr-failed; 201 with no number → pr-failed ─────────
newcase prfail
two_topics
publish "$C"
echo 422 > "$F/post.status"
run T-PRFAIL
[ "$RC" = 1 ] && [[ $(lastlog) == *" pr-failed" ]] && ok || bad "T-PRFAIL: rc=$RC tick '$(lastlog)'"
grep -q 'opened' "$C/h/logs/suite-fold-lane.log" && bad "T-PRFAIL: the log says opened" || ok
one_warn T-PRFAIL suite-fold-pr
newcase prfail2
two_topics
publish "$C"
echo '{"html_url":"x"}' > "$F/post.body"
run T-PRFAIL-nonum
[ "$RC" = 1 ] && [[ $(lastlog) == *" pr-failed" ]] && ok || bad "T-PRFAIL-nonum: rc=$RC tick '$(lastlog)'"
one_warn T-PRFAIL-nonum suite-fold-pr

# ── T-OFF: the lane switch → exactly 1 log line with off, 0 calls, 0 fetch ─
newcase off
two_topics
publish "$C"
mkdir -p "$C/h/flags"; touch "$C/h/flags/lane-off-suite-fold-lane"
run T-OFF
[ "$RC" = 0 ] && ok || bad "T-OFF: rc=$RC: $(cat "$C/err")"
[ "$(nlog)" = 1 ] && grep -q ' suite-fold-lane off (' "$C/h/logs/suite-fold-lane.log" && ok \
  || bad "T-OFF: the log is: $(cat "$C/h/logs/suite-fold-lane.log" 2>&1)"
[ "$(ncalls)" = 0 ] && [ ! -s "$F/toolcalls" ] && [ ! -e "$C/repos/fixture-repo/.git/FETCH_HEAD" ] && ok \
  || bad "T-OFF: a call or a fetch happened: $(cat "$F/calls")"

# ── T-NOTHUB: not the hub → rc 0, nothing at all ───────────────────────────
newcase nothub
two_topics
publish "$C"
touch "$F/nothub"
run T-NOTHUB
[ "$RC" = 0 ] && [ "$(nlog)" = 0 ] && [ "$(ncalls)" = 0 ] && ok || bad "T-NOTHUB: rc=$RC log '$(lastlog)'"

# ── T-DEFAULTS: no SUITE_FOLD_* env: 14 days, 150 members, ACT=1 ──────────
newcase defaults
# Commit dates relative to the real clock: the lane reads the clock here.
NOW_SAVED=$NOW; NOW=$(date -u +%s)
add_merge "$C/src" 15 tests/d15.bh-1-test.sh
add_merge "$C/src" 13 tests/d13.bh-1-test.sh
NOW=$NOW_SAVED
publish "$C"
env -i PATH="$T/fakebin:$PATH" HOME="$C" HARNESS="$C/h" HARNESS_TEST_SANDBOX=1 SFL_F="$F" \
  SUITE_FOLD_LANE_FIXTURE="$T/fx.sh" REPOS_ROOT="$C/repos" HARNESS_REPO="$SLUG" GH_ADMIN_TOKEN=fixture-admin \
  TMPDIR="$C/tmp" bash "$C/h/bin/suite-fold-lane.sh" > "$C/out" 2> "$C/err"; RC=$?
[ "$RC" = 0 ] && [[ $(lastlog) == *" recorded=1 folded=1 "*" opened #901" ]] && ok \
  || bad "T-DEFAULTS: rc=$RC tick '$(lastlog)' $(cat "$C/err")"
[ "$(cut -d' ' -f2 "$F/toolcalls")" = d13 ] && ok || bad "T-DEFAULTS: the tool ran on: $(cat "$F/toolcalls")"
[ "$(posts)" = 1 ] && ok || bad "T-DEFAULTS: POST count $(posts)"

# ── T-REAL: the tree's real bin/suite-fold.sh, when this tree has it ──────
if [ -f "$DIR/bin/suite-fold.sh" ]; then
  newcase real notool
  scratch_install_closure bin/suite-fold.sh "$C/src" >/dev/null 2>&1
  git -C "$C/src" add -A; direct "$C/src" 50 "real tool"
  two_topics
  publish "$C"
  run T-REAL
  case "$(lastlog)" in
    *" opened #901"|*" nothing-foldable"|*" quarantine-unread"|*" dirty") ok ;;
    *) bad "T-REAL: the real tool gave tick '$(lastlog)' rc=$RC: $(cat "$C/err")" ;;
  esac
  [ "$RC" != 2 ] && ! grep -q ' tool-usage$' "$C/h/logs/suite-fold-lane.log" && ok \
    || bad "T-REAL: the lane's arguments do not match the real tool (tool-usage)"
else
  echo "SKIP T-REAL: bin/suite-fold.sh not in this tree"
fi

echo "suite-fold-lane.bh-10686: $PASS passed, $FAIL failed"
[ "$FAIL" = 0 ]
