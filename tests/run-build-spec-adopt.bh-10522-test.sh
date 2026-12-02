#!/bin/bash
# tests/run-build-spec-adopt.bh-10522-test.sh — BH-10522 (item 6 of #9406):
# "a branch with only a spec commit is adopted and its plan is reused".
#
# D1-D18 drive bin/lib/spec-adopt.sh's sa_find on real git repos with a bare
# origin over file:// and a gh stub. A1-A9 drive the PRODUCTION wiring: the
# flattened text of bin/lib/rb/gates.sh from the TAKEN line through the F4
# checkout, with the real bin/lane-checkpoint.sh, the real gates.d fragment
# and the real lib. No network, no LLM, no box file.
set -uo pipefail
. "$(dirname "$0")/lib/scratch.sh" || exit 1
DIR=$(cd "$(dirname "$0")/.." && pwd)
. "$DIR/tests/lib/rb-all.sh" || exit 1
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); }
bad() { FAIL=$((FAIL+1)); echo "FAIL: $1"; }

export HOME="$T/home"; mkdir -p "$HOME"
git config --global user.email harness@localhost >/dev/null 2>&1
git config --global user.name  harness           >/dev/null 2>&1
git config --global init.defaultBranch main      >/dev/null 2>&1
git config --global protocol.file.allow always   >/dev/null 2>&1
# Pinned dates: the fork-point ISO the lib reports is read off these.
export GIT_COMMITTER_DATE="2026-11-09T10:00:00Z" GIT_AUTHOR_DATE="2026-11-09T10:00:00Z"
FORK_ISO=2026-11-09T10:00:00Z

# A HARNESS with flags/ and the closure of the fragment, lib and checkpoint script.
export HARNESS="$T/h"
mkdir -p "$HARNESS/flags" "$HARNESS/logs"
scratch_install_closure bin/lib/rb/gates.d/spec-adopt.sh "$HARNESS" >/dev/null || bad "could not install the fragment closure"
scratch_install_closure bin/lib/spec-adopt.sh "$HARNESS" >/dev/null || bad "could not install the lib closure"
scratch_install_closure bin/lane-checkpoint.sh "$HARNESS" >/dev/null || bad "could not install the lane-checkpoint closure"
[ -r "$HARNESS/bin/lib/spec-adopt.sh" ] && ok || bad "bin/lib/spec-adopt.sh is not in the scratch harness"
# shellcheck source=bin/lib/plan-thread.sh
. "$DIR/bin/lib/plan-thread.sh" || exit 1

# gh stub: the REST read `gh api repos/<slug>/pulls?head=<owner>:<b>&state=all
# ... --jq length` answers GH_PR_ALL (count), `--state open` answers
# GH_PR_OPEN (a number or nothing); GH_FAIL=1 makes every call exit 1.
# The origins here are file://, so the slug comes from GH_AUTH_SLUG.
GHBIN="$T/ghbin"; mkdir -p "$GHBIN"
cat > "$GHBIN/gh" <<'EOF'
#!/bin/bash
[ "${GH_FAIL:-}" = 1 ] && exit 1
case " $* " in
  *" api repos/example-org/demo-os/pulls?head=example-org:"*"&state=all&per_page=1 --jq length "*) echo "${GH_PR_ALL:-0}" ;;
  *" --state open "*) [ -n "${GH_PR_OPEN:-}" ] && echo "$GH_PR_OPEN" ;;
esac
exit 0
EOF
chmod +x "$GHBIN/gh"
export PATH="$GHBIN:$PATH" GH_AUTH_SLUG=example-org/demo-os

# --- fixtures ------------------------------------------------------------------
N=0
new_origin() { # sets ORIGIN, SRC; main with 2 commits pushed
  N=$((N+1)); ORIGIN="$T/origin$N.git"; SRC="$T/src$N"
  git init --bare -q "$ORIGIN"; git init -q "$SRC"
  ( cd "$SRC" && git remote add origin "$ORIGIN"
    echo a > a.txt && git add -A && git commit -qm c1
    echo b > b.txt && git add -A && git commit -qm c2
    git push -q origin main ) >/dev/null 2>&1
}
# spec_commit <key> [plan-text] [extra-file] [subject-key] — on the current branch of $SRC
spec_commit() {
  local key="$1" text="${2:-# Plan — $1
body}" extra="${3:-}" skey="${4:-$1}" id
  id=$(printf '%s' "$key" | tr -c 'A-Za-z0-9._-' '-' | sed 's/^[.-]*//' | cut -c1-64)
  ( cd "$SRC" && mkdir -p ".harness/specs/$id"
    printf '%s\n' "$text" > ".harness/specs/$id/plan.md"
    [ -n "$extra" ] && printf 'req\n' > ".harness/specs/$id/$extra"
    git add -f -A && git commit -qm "spec($skey): the plan this build was executed from" ) >/dev/null 2>&1
}
code_commit() { ( cd "$SRC" && echo "$1" > "code-$1.ts" && git add -A && git commit -qm "${2:-feat: code $1}" ) >/dev/null 2>&1; }
branch() { git -C "$SRC" checkout -q -B "$1" main >/dev/null 2>&1; }
push() { git -C "$SRC" push -q -f origin "$@" >/dev/null 2>&1; git -C "$SRC" checkout -q main >/dev/null 2>&1; }
clone() { WT="$T/wt$N"; BUILD="$T/build$N"; mkdir -p "$BUILD"; git clone -q "file://$ORIGIN" "$WT" >/dev/null 2>&1; }

# SA <stem> <key> -> "rc|stdout"
. "$DIR/bin/lib/spec-adopt.sh" 2>/dev/null || bad "bin/lib/spec-adopt.sh does not source"
SA() { local out rc; out=$(sa_find "$WT" "$1" "$2" main); rc=$?; printf '%s|%s' "$rc" "$out"; }
first() { local o="${1#*|}"; printf '%s' "${o%%[[:space:]]*}"; }

# ══ D1-D18: the decision ═══════════════════════════════════════════════════
# D1 one spec commit -> adopt, four fields
new_origin; branch ticket/TK-3686; spec_commit TK-3686; push ticket/TK-3686; clone
r=$(SA ticket/TK-3686 TK-3686)
[ "${r%%|*}" = 0 ] && ok || bad "D1 one spec commit must adopt rc 0 (got $r)"
IFS=$'\t' read -r f1 f2 f3 f4 <<<"${r#*|}"
[ "$f1" = ticket/TK-3686 ] && ok || bad "D1 field 1 must be the branch (got '$f1')"
[[ "$f2" =~ ^[0-9a-f]{40}$ ]] && [ "$f2" = "$(git -C "$SRC" rev-parse ticket/TK-3686)" ] && ok || bad "D1 field 2 must be the 40-hex tip sha (got '$f2')"
[ "$f3" = .harness/specs/TK-3686 ] && ok || bad "D1 field 3 must be .harness/specs/TK-3686 (got '$f3')"
[ "$f4" = "$FORK_ISO" ] && ok || bad "D1 field 4 must be the fork ISO $FORK_ISO (got '$f4')"

# D2 newest attempt -r2 is spec-only (two spec commits); the plain name has code
new_origin; branch ticket/TK-3686; code_commit x; push ticket/TK-3686
branch ticket/TK-3686-r2; spec_commit TK-3686; spec_commit TK-3686 "# Plan v2"; push ticket/TK-3686-r2; clone
r=$(SA ticket/TK-3686 TK-3686)
[ "${r%%|*}" = 0 ] && [ "$(first "$r")" = ticket/TK-3686-r2 ] && ok || bad "D2 newest spec-only -r2 must adopt (got $r)"

# D3 plan.md + requirements.md
new_origin; branch ticket/TK-3686; spec_commit TK-3686 "# Plan" requirements.md; push ticket/TK-3686; clone
r=$(SA ticket/TK-3686 TK-3686)
[ "${r%%|*}" = 0 ] && ok || bad "D3 spec with requirements.md must adopt (got $r)"

no_case() { # no_case <id> <want-rc> <want-word> <want-substr> <r>
  local r="$5"
  [ "${r%%|*}" = "$2" ] && [ "$(first "$r")" = "$3" ] && [[ "${r#*|}" == *"$4"* ]] && ok \
    || bad "$1 must be rc $2 '$3 …$4…' (got $r)"
}
# D4 spec + code
new_origin; branch ticket/TK-3686; spec_commit TK-3686; code_commit y; push ticket/TK-3686; clone
no_case D4 1 none "non-spec commit" "$(SA ticket/TK-3686 TK-3686)"
# D5 spec + wip
new_origin; branch ticket/TK-3686; spec_commit TK-3686; code_commit w "wip: checkpoint execute 2026-11-09 10:00:00Z"; push ticket/TK-3686; clone
no_case D5 1 none "wip commits" "$(SA ticket/TK-3686 TK-3686)"
# D6 longer key in the subject
new_origin; branch ticket/TK-3686; spec_commit TK-3686 "# P" "" TK-36860; push ticket/TK-3686; clone
no_case D6 1 none "non-spec commit" "$(SA ticket/TK-3686 TK-3686)"
# D7 child key in the subject
new_origin; branch ticket/TK-3686; spec_commit TK-3686 "# P" "" TK-3686.1; push ticket/TK-3686; clone
no_case D7 1 none "non-spec commit" "$(SA ticket/TK-3686 TK-3686)"
# D8 case
new_origin; branch ticket/TK-3686; spec_commit TK-3686
( cd "$SRC" && echo z >> .harness/specs/TK-3686/plan.md && git add -A && git commit -qm "Spec(TK-3686): the plan" ) >/dev/null 2>&1
push ticket/TK-3686; clone
no_case D8 1 none "non-spec commit" "$(SA ticket/TK-3686 TK-3686)"
# D9 spec subject, other ticket's path
new_origin; branch ticket/TK-3686; spec_commit TK-9999 "# P" "" TK-3686; push ticket/TK-3686; clone
no_case D9 1 none "non-spec path .harness/specs/TK-9999/plan.md" "$(SA ticket/TK-3686 TK-3686)"
# D10 a merge of main into the spec branch
new_origin; branch ticket/TK-3686; spec_commit TK-3686
( cd "$SRC" && git checkout -q main && echo m > m.txt && git add -A && git commit -qm c3 && git push -q origin main \
  && git checkout -q ticket/TK-3686 && git merge -q --no-ff --no-edit main ) >/dev/null 2>&1
push ticket/TK-3686; clone
no_case D10 1 none "merge commit" "$(SA ticket/TK-3686 TK-3686)"
# D11 empty plan
new_origin; branch ticket/TK-3686; spec_commit TK-3686 ""
( cd "$SRC" && : > .harness/specs/TK-3686/plan.md && git add -A && git commit -qm "spec(TK-3686): the plan this build was executed from" ) >/dev/null 2>&1
push ticket/TK-3686; clone
no_case D11 1 none "no plan" "$(SA ticket/TK-3686 TK-3686)"
# D12 blocked plan; D12b near miss
new_origin; branch ticket/TK-3686; spec_commit TK-3686 "BLOCKED: already done on main"; push ticket/TK-3686; clone
no_case D12 1 none "blocked plan" "$(SA ticket/TK-3686 TK-3686)"
new_origin; branch ticket/TK-3686; spec_commit TK-3686 "# Plan — not BLOCKED by anything"; push ticket/TK-3686; clone
r=$(SA ticket/TK-3686 TK-3686)
[ "${r%%|*}" = 0 ] && ok || bad "D12b a plan whose line 1 only contains BLOCKED must adopt (got $r)"
# D13 open PR, D14 closed PR, D15 gh fails
new_origin; branch ticket/TK-3686; spec_commit TK-3686; push ticket/TK-3686; clone
no_case D13 1 none "PR exists" "$(GH_PR_ALL=1 GH_PR_OPEN=7 SA ticket/TK-3686 TK-3686)"
no_case D14 1 none "PR exists" "$(GH_PR_ALL=1 SA ticket/TK-3686 TK-3686)"
no_case D15 2 unknown "pr-read" "$(GH_FAIL=1 SA ticket/TK-3686 TK-3686)"
# D16 newest -r3 has code, -r2 spec-only
new_origin; branch ticket/TK-3686-r2; spec_commit TK-3686; push ticket/TK-3686-r2
branch ticket/TK-3686-r3; spec_commit TK-3686; code_commit q; push ticket/TK-3686-r3; clone
no_case D16 1 none "non-spec commit" "$(SA ticket/TK-3686 TK-3686)"
# D17 child key; D18 no branch
new_origin; branch ticket/TK-3686.2; spec_commit TK-3686.2; push ticket/TK-3686.2; clone
no_case D17 1 none "child key" "$(SA ticket/TK-3686.2 TK-3686.2)"
new_origin; clone
no_case D18 1 none "no branch" "$(SA ticket/TK-3686 TK-3686)"

# ══ A1-A9: the production wiring ═══════════════════════════════════════════
RB_ALL=$(rb_all "$DIR" "$T/run-build.all.sh") || bad "rb_all failed"
awk 'index($0,"TAKEN=$(git ls-remote --heads origin")==1{f=1} f{print} f && /# F4$/{exit}' "$RB_ALL" > "$T/wiring.sh"
grep -q '^# >>> checkpoint adopt' "$T/wiring.sh" && grep -q '# F4$' "$T/wiring.sh" && ok || bad "could not cut TAKEN..F4 from the flatten"
bash -n "$T/wiring.sh" 2>/dev/null && ok || bad "the cut wiring does not parse"

WIRE() { # WIRE [pre-eval] -> prints "<branch>|<start-point>|<adopted>"
  ( set -uo pipefail
    PROJECT=project-5; KEY=TK-3686; BASE=main; BRANCH="${ABR:-ticket/TK-3686}"
    ALERTS="$BUILD/ALERTS.log"
    STAMP() { echo TS; }
    RESULT() { echo "$*" > "$BUILD/RESULT"; }
    printf '{"project":"project-5","ticket_id":"7","key":"TK-3686"}\n' > "$BUILD/job.json"
    cd "$WT" || exit 9
    eval "${1:-}"
    # shellcheck disable=SC1090
    . "$T/wiring.sh"
    echo "$BRANCH|$CKPT_START_POINT|${SA_ADOPTED:-}" )
}
plog() { cat "$BUILD/pipeline.log" 2>/dev/null; }

# A1 adopt
new_origin; branch ticket/TK-3686; spec_commit TK-3686 "# Plan — A1
the reused plan" requirements.md; push ticket/TK-3686; clone
SPEC_SHA=$(git -C "$SRC" rev-parse ticket/TK-3686)
out=$(WIRE)
[ "${out%%|*}" = ticket/TK-3686 ] && ok || bad "A1 BRANCH must stay ticket/TK-3686, no -r2 (got $out; $(plog))"
[ "$(git -C "$WT" rev-parse --abbrev-ref HEAD)" = ticket/TK-3686 ] && ok || bad "A1 the checked-out branch must be ticket/TK-3686"
[ "$(git -C "$WT" rev-parse HEAD)" = "$(git -C "$WT" rev-parse origin/main)" ] && ok || bad "A1 the branch must be re-cut at main"
cmp -s "$BUILD/plan.md" <(git -C "$SRC" show ticket/TK-3686:.harness/specs/TK-3686/plan.md) && ok || bad "A1 plan.md must equal the spec bytes"
[ -s "$BUILD/requirements.md" ] && ok || bad "A1 requirements.md must be seeded"
[ "$(git -C "$WT" rev-parse -q --verify refs/remotes/origin/ticket/TK-3686)" = "$SPEC_SHA" ] && ok || bad "A1 the lease ref must hold the spec sha"
[[ "$(head -1 "$BUILD/preplan-outcome" 2>/dev/null)" == "MISS plan seeded"* ]] && ok || bad "A1 preplan-outcome must start 'MISS plan seeded'"
[ "$(grep -c 'SPEC ADOPT: ' <<<"$(plog)")" = 1 ] && ok || bad "A1 one 'SPEC ADOPT:' line (log: $(plog))"
grep -q 'branch name taken' <<<"$(plog)" && bad "A1 must not cut a -rN name" || ok
[ "$(cut -f1 "$BUILD/spec-adopt" 2>/dev/null)" = ticket/TK-3686 ] && ok || bad "A1 spec-adopt record must name the branch"
# A4 the thread stamp round-trips through the real reader
[ "$(ptg_since "$BUILD")" = "$FORK_ISO	stamp" ] && ok || bad "A4 ptg_since must print the fork ISO + stamp (got '$(ptg_since "$BUILD")')"
# A5 the PLAN checkpoint arm's predicates on the adopt's output
cut_fn=$(awk 'index($0,"PLAN_IS_BLOCKED() {")==1{f=1} f{print} f && /^}/{exit}' "$RB_ALL")
( eval "$cut_fn"; [ -s "$BUILD/plan.md" ] && ! PLAN_IS_BLOCKED "$BUILD/plan.md" ) && ok || bad "A5 the seeded plan must be non-empty and not BLOCKED"
git -C "$WT" diff --quiet main...HEAD && ok || bad "A5 the adopted branch must have an empty diff over main"
# A8 a comment by a person after the fork refuses; before it passes
mkc() { printf '[{"id":91,"user":{"login":"fixture-person","type":"User"},"created_at":"%s","body":"change it"}]' "$1"; }
ptg_classify "$BUILD/plan.md" "$FORK_ISO" "$(mkc 2026-11-10T00:00:00Z)" '[]' >/dev/null; rc=$?
[ "$rc" = 1 ] && ok || bad "A8 a newer person comment must refuse the seeded plan (rc $rc)"
ptg_classify "$BUILD/plan.md" "$FORK_ISO" "$(mkc 2026-11-08T00:00:00Z)" '[]' >/dev/null; rc=$?
[ "$rc" = 0 ] && ok || bad "A8 an older comment must pass (rc $rc)"

# A2 not adopted (spec + code)
new_origin; branch ticket/TK-3686; spec_commit TK-3686; code_commit k; push ticket/TK-3686; clone
out=$(WIRE)
[ "${out%%|*}" = ticket/TK-3686-r2 ] && ok || bad "A2 a non-spec branch must cut -r2 (got $out)"
[ ! -e "$BUILD/plan.md" ] && [ ! -e "$BUILD/plan-thread-at" ] && [ ! -e "$BUILD/preplan-outcome" ] && ok || bad "A2 no file may be seeded"
grep -q 'SPEC ADOPT no: none non-spec commit' <<<"$(plog)" && ok || bad "A2 one 'SPEC ADOPT no' line (log: $(plog))"
grep -q 'branch name taken on remote' <<<"$(plog)" && ok || bad "A2 the -rN line must still be written"

# A3 unknown (gh fails)
new_origin; branch ticket/TK-3686; spec_commit TK-3686; push ticket/TK-3686; clone
out=$(GH_FAIL=1 WIRE)
[ "${out%%|*}" = ticket/TK-3686-r2 ] && [ ! -e "$BUILD/plan.md" ] && ok || bad "A3 a failed PR read must not adopt (got $out)"
grep -q 'SPEC ADOPT no: unknown pr-read' <<<"$(plog)" && ok || bad "A3 the log must carry 'unknown pr-read' ($(plog))"

# A6 the switch
new_origin; branch ticket/TK-3686; spec_commit TK-3686; push ticket/TK-3686; clone
touch "$HARNESS/flags/spec-adopt-off"
out=$(WIRE)
rm -f "$HARNESS/flags/spec-adopt-off"
[ "${out%%|*}" = ticket/TK-3686-r2 ] && [ ! -e "$BUILD/plan.md" ] && ok || bad "A6 the switch must stop the adopt (got $out)"
[ "$(grep -c 'SPEC ADOPT off' <<<"$(plog)")" = 1 ] && ok || bad "A6 one 'SPEC ADOPT off' line ($(plog))"

# A7 the seed read fails
new_origin; branch ticket/TK-3686; spec_commit TK-3686; push ticket/TK-3686; clone
out=$(WIRE 'sa_find() { printf "ticket/TK-3686\t0123456789012345678901234567890123456789\t.harness/specs/TK-3686\t2026-11-09T10:00:00Z\n"; }')
[ "${out%%|*}" = ticket/TK-3686-r2 ] && ok || bad "A7 a failed seed must cut -r2 (got $out)"
[ ! -e "$BUILD/plan.md" ] && [ ! -e "$BUILD/plan-thread-at" ] && [ ! -e "$BUILD/plan.md.sa-tmp" ] && ok || bad "A7 no plan, no stamp, no temp file may be left"
[ "$(grep -c 'SPEC ADOPT failed' <<<"$(plog)")" = 1 ] && ok || bad "A7 one 'SPEC ADOPT failed' line ($(plog))"

# A9 spec + wip: the checkpoint adopt wins, the fragment stays silent
new_origin; branch ticket/TK-3686; spec_commit TK-3686; code_commit v "wip: checkpoint execute 2026-11-09 10:00:00Z"; push ticket/TK-3686; clone
out=$(WIRE)
[ "$out" = "ticket/TK-3686|origin/ticket/TK-3686|" ] && ok || bad "A9 the wip adopt must win (got $out)"
grep -q 'CHECKPOINT resume:' <<<"$(plog)" && ok || bad "A9 the CHECKPOINT resume line must be written"
grep -q 'SPEC ADOPT' <<<"$(plog)" && bad "A9 the spec adopt must log nothing ($(plog))" || ok
[ ! -e "$BUILD/plan.md" ] && ok || bad "A9 no plan may be seeded"

echo "run-build-spec-adopt.bh-10522: PASS=$PASS FAIL=$FAIL"
[ "$FAIL" = 0 ]
