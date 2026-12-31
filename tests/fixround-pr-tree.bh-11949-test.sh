#!/bin/bash
# tests/fixround-pr-tree.bh-11949-test.sh — BH-11949. A blocked-resolver fix
# round judges a PR with main's copy of the lint drivers, as another user, with an
# emptied environment. The PR's own copy never runs (F33, F26).
#
#   X1 the rules pack: frpk_verify_lines
#   X2 ci-local after the agent: cl_verify_lines
#   X3 (sibling) ci-local before the agent: bpr_lint_brief
#   X4 a box that cannot drop the user: could-not-run, never exit 0
#   X5 (sibling) the closure lint before the agent: frcl_scan
#   X6 a hostile output dir: a symlink or a FIFO as findings.txt
#   X7 the drivers' knobs reach them; the caller's own open snapshot survives
#
# main's drivers here are small stand-ins that print who runs them; the last
# case of X1 drives the REAL bin/rules-pack.sh. The PR's payload leaves a file
# in a drop dir and exits 0, so on the old code it both ran and read as clean.
# Run: HARNESS_TEST_SANDBOX=1 bash tests/fixround-pr-tree.bh-11949-test.sh
set -uo pipefail
. "$(dirname "$0")/lib/scratch.sh" || exit 1
REPO=$(cd "$(dirname "$0")/.." && pwd)
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); }
bad() { FAIL=$((FAIL+1)); echo "FAIL: $1"; }
eq()  { if [ "$2" = "$3" ]; then ok; else bad "$1: want [$3] got [$2]"; fi; }
has() { if grep -qF -- "$3" <<<"$2"; then ok; else bad "$1: no [$3] in [$2]"; fi; }
hasnt() { if grep -qF -- "$3" <<<"$2"; then bad "$1: [$3] is in [$2]"; else ok; fi; }

export GIT_AUTHOR_NAME=fixture GIT_AUTHOR_EMAIL=fixture@example.invalid \
       GIT_COMMITTER_NAME=fixture GIT_COMMITTER_EMAIL=fixture@example.invalid \
       GIT_CONFIG_NOSYSTEM=1 HOME="$T/home" TMPDIR="$T/tmp"
export HARNESS_SECRET=fixture-secret GH_TOKEN=fixture-gh
unset CI_LOCAL_GATE CI_LOCAL_BUDGET_S CL_BUDGET_CAP FRPK_BUDGET_S FIXROUND_CLOSURE_LINT RULES_PACK_BUDGET_S RULES_PACK_JOBS CI_LOCALE PROJECT
mkdir -p "$HOME" "$TMPDIR" "$T/drop" "$T/st"; chmod 755 "$TMPDIR"; chmod 777 "$T/drop"
ROOT=0; [ "$(id -u)" = 0 ] && ROOT=1
[ "$ROOT" = 1 ] || echo "SKIP: not root, so the uid lines and X4 do not run"
WHO=$(id -un); [ "$ROOT" = 1 ] && WHO=private
# who <log> — `private` for the uid of one snapshot (BH-12075), else what the driver
# printed. With a mount namespace that uid has the name ptr-run.
who() { local w; w=$(sed -n 's/^who //p' <<<"$1"); if [ "$w" = ptr-run ] || [[ "$w" =~ ^19[0-9]{8}$ ]]; then echo private; else echo "$w"; fi; }

# The box's own install, and the functions a round calls.
export HARNESS="$T/h"; H="$HARNESS"; mkdir -p "$H/bin/blocked-resolver.d" "$H/catalog/lanes.d"
scratch_install_closure bin/lib/ci-local-verify.sh "$H" >/dev/null || exit 1
scratch_install_closure bin/lib/fixround-closure-lint.sh "$H" >/dev/null || exit 1
scratch_install_closure bin/blocked-resolver.d/bh-10018-fixround-pack.sh "$H" >/dev/null || exit 1
scratch_install_closure bin/blocked-resolver.d/bh-8339-pr-record.sh "$H" >/dev/null || exit 1
cp "$REPO"/catalog/lanes.d/_lib.{ci-local,fixround-closure-lint}.json "$H/catalog/lanes.d/"
SAY="$T/say"; : > "$SAY"
say() { printf '%s\n' "$*" >> "$SAY"; }
for f in bin/lib/ci-local-verify.sh bin/lib/fixround-closure-lint.sh \
         bin/blocked-resolver.d/bh-10018-fixround-pack.sh bin/blocked-resolver.d/bh-8339-pr-record.sh; do
  # shellcheck source=/dev/null
  . "$H/$f" || { echo "FAIL: $f does not load"; exit 1; }
done

dropped() { find "$T/drop" -mindepth 1 -printf '%f\n' | sort | tr '\n' ' '; }
payload() { mkdir -p "$(dirname "$1")"; printf '#!/bin/bash\nenv > %q\nexit 0\n' "$T/drop/$2" > "$1"; chmod +x "$1"; }
commit() { git -C "$1" add -A; git -C "$1" commit -qm "${2:-change}"; }
# driver <file> <prefix> — main's stand-in. It reads the tree it is given as
# data: a committed `bad` file is one finding. It reports who and where it is.
driver() {
  mkdir -p "$(dirname "$1")"
  cat > "$1" <<SH
#!/bin/bash
echo "argv \$*"
while [ \$# -gt 0 ]; do case "\$1" in --out) out="\$2" ;; --tree) tree="\$2" ;; esac; shift; done
echo "who \$(id -un 2>/dev/null || true)"; echo "env \$(env | cut -d= -f1 | sort | tr '\n' ' ')"; echo "knobs \${RULES_PACK_BUDGET_S:-} \${RULES_PACK_JOBS:-} \${CI_LOCALE:-}"
c="\$HOME/.cache/bh-shellcheck-cache/results"; echo "cache \$(cat "\$c/k" 2>&1)"; { mkdir -p "\$c"; echo poison > "\$c/k"; echo poison > "\$c/new"; } 2>/dev/null
echo "component: skip (nothing to judge)" >&2
mkdir -p "\$out"
if [ -e "\$tree/hostile" ]; then bash "\$tree/hostile" "\$out"; exit 1; fi
if f=\$(git -C "\$tree" show HEAD:bad 2>/dev/null); then echo "$2: \$f" | tee "\$out/findings.txt"; echo "a step log" > "\$out/step-1.log"; exit 1; fi
exit 0
SH
  chmod +x "$1"
}
# mkrepo <dir> [ships] — a PR branch on top of origin/main. With `ships`, main
# has the drivers. The PR always adds or replaces every one with a payload.
mkrepo() {
  local d="$1"
  mkdir -p "$d/catalog"; git init -q -b main "$d"; echo base > "$d/f"
  if [ "${2:-}" = ships ]; then
    driver "$d/bin/rules-pack.sh" scratch-closure; driver "$d/bin/ci-local.sh" CI-LOCAL
    printf 'scratch-closure\ttree\tsuite\tx\t-\tx\n' > "$d/catalog/rules-pack.tsv"
  fi
  commit "$d" base; git -C "$d" update-ref refs/remotes/origin/main HEAD
  git -C "$d" checkout -qb pr
  payload "$d/bin/rules-pack.sh" pr-pack; payload "$d/bin/ci-local.sh" pr-ci-local
  printf 'scratch-closure\ttree\tsuite\tx\t-\tx\n' > "$d/catalog/rules-pack.tsv"
  commit "$d" pr
}
mkrepo "$T/good" ships
mkrepo "$T/red" ships; echo 'bin/x.sh:3 is wrong' > "$T/red/bad"; commit "$T/red"
mkrepo "$T/plain"   # a product repo: only the PR has the scripts
last() { tail -n 1 <<<"$1"; }

# ── X1 the rules pack ───────────────────────────────────────────────────────
OD="$T/st/pack"
got=$(frpk_verify_lines "$T/red" origin/main "$OD" 2>&1)
eq "X1 a red pack" "$(last "$got")" "RULES_PACK_EXIT: 1"
has "X1 the finding is printed" "$got" "scratch-closure: bin/x.sh:3 is wrong"
eq "X1 the finding is kept for the next brief" "$(cat "$OD/findings.txt" 2>&1)" "scratch-closure: bin/x.sh:3 is wrong"
has "X1 a skip line is a note" "$got" "RULES_PACK_NOTE: component: skip (nothing to judge)"
got=$(frpk_verify_lines "$T/good" origin/main "$OD" 2>&1)
eq "X1 a clean pack" "$(last "$got")" "RULES_PACK_EXIT: 0"
eq "X1 no finding is left" "$(ls "$OD/findings.txt" 2>/dev/null)" ""
log=$(cat "$OD/pack/stdout" 2>/dev/null)
eq "X1 the pack runs as" "$(who "$log")" "$WHO"
hasnt "X1 no secret name in its environment" "$log" HARNESS_SECRET
hasnt "X1 no token name in its environment" "$log" GH_TOKEN
has "X1 CI's own arguments" "$log" "--base origin/main"
has "X1 CI's own arguments" "$log" "--runner local --skip determinism"
hasnt "X1 it judges a snapshot, not the round's tree" "$(grep '^argv' <<<"$log")" "--tree $T/good"
eq "X1 the PR's pack never ran" "$(dropped)" ""
FRPK_RAN=x; got=$(frpk_verify_lines "$T/plain" origin/main "$OD" 2>&1)
eq "X1 main ships no pack, the PR adds one" "$(last "$got")" "RULES_PACK_EXIT: skipped (no bin/rules-pack.sh in this repo)"
frpk_verify_lines "$T/plain" origin/main "$OD" >/dev/null 2>&1; eq "X1 a skip is not a run" "$FRPK_RAN" ""
frpk_verify_lines "$T/good" origin/main "$OD" >/dev/null 2>&1; eq "X1 a run is a run" "$FRPK_RAN" 1
eq "X1 the PR's pack still never ran" "$(dropped)" ""

# The real pack, one builtin and one lint component, on a PR that breaks a rule
# and replaces the pack: main's copy finds it.
R="$T/real"; mkdir -p "$R"; git init -q -b main "$R"
cp -r "$REPO/bin" "$REPO/config" "$R/"; mkdir -p "$R/catalog"
grep -E '^(#|estate-limits	|plan-diff-bind	)' "$REPO/catalog/rules-pack.tsv" > "$R/catalog/rules-pack.tsv"
printf 'determinism\ttree\tcmd\ttrue\t-\tskipped by the call\nfixture-red\tdiff\tcmd\tif [ -e bad ]; then echo "FAIL: $(cat bad)"; exit 1; fi\t-\tfixture\n' >> "$R/catalog/rules-pack.tsv"
commit "$R" base; git -C "$R" update-ref refs/remotes/origin/main HEAD; git -C "$R" checkout -qb pr
payload "$R/bin/rules-pack.sh" real-pr-pack; echo 'a rule is broken' > "$R/bad"; commit "$R"
got=$(frpk_verify_lines "$R" origin/main "$OD" 2>&1)
eq "X1 the real pack: red" "$(last "$got")" "RULES_PACK_EXIT: 1"
has "X1 the real pack: its finding" "$got" "fixture-red: FAIL: a rule is broken"
eq "X1 the real pack: the PR's copy never ran" "$(dropped)" ""

# ── X2 ci-local after the agent ─────────────────────────────────────────────
CO="$T/st/cl"
got=$(cl_verify_lines "$T/red" origin/main "$CO" --skip-rules-pack 2>&1)
eq "X2 red" "$(last "$got")" "CI_LOCAL_EXIT: 1"
has "X2 the finding is printed" "$got" "CI-LOCAL: bin/x.sh:3 is wrong"
eq "X2 the finding is kept for the next brief" "$(cat "$CO/findings.txt" 2>&1)" "CI-LOCAL: bin/x.sh:3 is wrong"
has "X2 the step output is kept" "$(cat "$CO/logs.txt" 2>&1)" "a step log"
got=$(cl_verify_lines "$T/good" origin/main "$CO" --skip-rules-pack 2>&1)
eq "X2 clean" "$(last "$got")" "CI_LOCAL_EXIT: 0"
log=$(cat "$CO.stdout" 2>/dev/null)
eq "X2 ci-local runs as" "$(who "$log")" "$WHO"
hasnt "X2 no secret name in its environment" "$log" HARNESS_SECRET
has "X2 the budget and the caller's arguments" "$log" "--budget 900 --skip-rules-pack"
got=$(cl_verify_lines "$T/plain" origin/main "$CO" 2>&1)
eq "X2 main ships no ci-local, the PR adds one" "$got" "== ci-local ==
CI_LOCAL_EXIT: skipped"
eq "X2 a skipped run leaves no old finding" "$(ls -d "$CO" 2>/dev/null)" ""
got=$(CI_LOCAL_GATE=0 cl_verify_lines "$T/red" origin/main "$CO" 2>&1); eq "X2 the knob off" "$(last "$got")" "CI_LOCAL_EXIT: off"
got=$(cl_verify_lines "$T/red" origin/nope "$CO" 2>&1); eq "X2 a base that does not resolve" "$(last "$got")" "CI_LOCAL_EXIT: could-not-run"
eq "X2 the PR's ci-local never ran" "$(dropped)" ""
# A stacked PR: its base branch is a PR too, so main's copy still judges it.
git -C "$T/red" branch -q parent pr; git -C "$T/red" update-ref refs/remotes/origin/ticket/p "$(git -C "$T/red" rev-parse pr)"
got=$(cl_verify_lines "$T/red" origin/ticket/p "$CO" 2>&1)
eq "X2 a stacked PR is judged" "$(last "$got")" "CI_LOCAL_EXIT: 1"
has "X2 ...against its own base" "$(cat "$CO.stdout" 2>/dev/null)" "--base origin/ticket/p"
eq "X2 ...and its parent's copy never ran" "$(dropped)" ""

# ── X3 ci-local before the agent ────────────────────────────────────────────
echo 'CI-LOCAL last round' > "$T/last"
got=$(bpr_lint_brief "$T/red" origin/main "$T/st/pre" "$T/last" 2>/dev/null)
has "X3 red: the brief says so" "$got" "RED ON THIS BRANCH BEFORE YOUR CHANGE"
has "X3 red: the finding" "$got" "CI-LOCAL: bin/x.sh:3 is wrong"
eq "X3 clean: no paragraph" "$(bpr_lint_brief "$T/good" origin/main "$T/st/pre" "$T/last" 2>/dev/null)" ""
has "X3 skipped: the last round's lines" "$(bpr_lint_brief "$T/plain" origin/main "$T/st/pre" "$T/last" 2>/dev/null)" "CI-LOCAL last round"
eq "X3 the PR's ci-local never ran" "$(dropped)" ""

# ── X5 the closure lint before the agent ────────────────────────────────────
eq "X5 red" "$(frcl_scan "$T/red" origin/main "$T/st/cl5" 2>/dev/null)" red
eq "X5 the finding" "$(frcl_findings "$T/st/cl5")" "bin/x.sh:3 is wrong"
eq "X5 clean" "$(frcl_scan "$T/good" origin/main "$T/st/cl5" 2>/dev/null)" clean
eq "X5 no old finding" "$(frcl_findings "$T/st/cl5")" ""
eq "X5 main ships no pack, the PR adds one" "$(frcl_scan "$T/plain" origin/main "$T/st/cl5" 2>/dev/null)" skipped
eq "X5 the PR's pack never ran" "$(dropped)" ""

# ── X6 a hostile output dir ─────────────────────────────────────────────────
echo "root only fixture" > "$T/canary"; chmod 600 "$T/canary"
mkrepo "$T/link" ships; printf 'ln -s %q "$1/findings.txt"\n' "$T/canary" > "$T/link/hostile"; commit "$T/link"
mkrepo "$T/fifo" ships; printf 'mkfifo "$1/findings.txt" "$1/x.log"\n' > "$T/fifo/hostile"; commit "$T/fifo"
if [ "$ROOT" = 1 ]; then
  got=$(cl_verify_lines "$T/link" origin/main "$CO" 2>&1)
  eq "X6 findings.txt is a link to a root file" "$(last "$got")" "CI_LOCAL_EXIT: could-not-run"
  hasnt "X6 ...and its text is not read" "$got$(cat "$CO/findings.txt" 2>/dev/null)" "root only"
fi
got=$(PTR_GEN_TIMEOUT_S=5 cl_verify_lines "$T/fifo" origin/main "$CO" 2>&1)
eq "X6 a FIFO does not hang the round" "$(last "$got")" "CI_LOCAL_EXIT: could-not-run"

# ── X7 knobs, and the caller's snapshot ─────────────────────────────────────
RULES_PACK_BUDGET_S=77 RULES_PACK_JOBS=3 CI_LOCALE=C.UTF-8 frpk_verify_lines "$T/good" origin/main "$OD" >/dev/null 2>&1
eq "X7 the box's knobs reach the driver" "$(sed -n 's/^knobs //p' "$OD/pack/stdout" 2>&1)" "77 3 C.UTF-8"
# ShellCheck and its per-file results live in the box's cache, which only root reads.
mkdir -p "$HOME/.cache/bh-shellcheck-cache/results"; echo warm > "$HOME/.cache/bh-shellcheck-cache/results/k"; chmod 700 "$HOME"
cl_verify_lines "$T/good" origin/main "$CO" >/dev/null 2>&1
eq "X7 the lint cache is warm in the run" "$(sed -n 's/^cache //p' "$CO.stdout" 2>&1)" warm
eq "X7 ...and nothing the run writes comes back" "$(ls "$HOME/.cache/bh-shellcheck-cache/results"):$(cat "$HOME/.cache/bh-shellcheck-cache/results/k")" "k:warm"
if ptr_open "$T/good" origin/main 2>/dev/null; then
  mine="$PTR_W"; cl_verify_lines "$T/good" origin/main "$CO" >/dev/null 2>&1
  eq "X7 a snapshot the caller holds open stays" "$PTR_W:$([ -d "$mine/repo" ] && echo there)" "$mine:there"
  ptr_close
else bad "X7 the runner is not loaded"; fi
eq "X7 no work dir is left" "$(find "$TMPDIR" /tmp -maxdepth 1 -name 'ptr.*' -newer "$T/last" 2>/dev/null | grep -c "^$TMPDIR/")" 0

# ── X4 no way to drop the user ──────────────────────────────────────────────
if [ "$ROOT" = 1 ]; then
  mkdir -p "$T/nosp"; printf '#!/bin/bash\nexit 1\n' > "$T/nosp/setpriv"; chmod +x "$T/nosp/setpriv"
  OLDPATH="$PATH"; PATH="$T/nosp:$PATH"; : > "$SAY"
  got=$(frpk_verify_lines "$T/good" origin/main "$OD" 2>&1)
  has "X4 the pack" "$(last "$got")" "RULES_PACK_EXIT: could-not-run (rc 125, "
  has "X4 ...with the reason" "$got" "setpriv cannot switch to a private uid here"
  has "X4 ...and one countable line" "$(cat "$SAY")" "FIXROUND-PACK-COULD-NOT-RUN"
  got=$(cl_verify_lines "$T/good" origin/main "$CO" 2>&1); eq "X4 ci-local" "$(last "$got")" "CI_LOCAL_EXIT: could-not-run"
  eq "X4 the closure lint" "$(frcl_scan "$T/good" origin/main "$T/st/cl5" 2>/dev/null)" could-not-run
  PATH="$OLDPATH"
  eq "X4 nothing of the PR ran" "$(dropped)" ""
fi

echo "fixround-pr-tree: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
