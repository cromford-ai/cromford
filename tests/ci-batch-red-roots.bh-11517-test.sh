#!/bin/bash
# tests/ci-batch-red-roots.bh-11517-test.sh — red-batch root grouping and the
# pre-queue result (BH-11517, slice C1 of BH-11255), driven against a scratch
# harness through bin/ci-batch-red-report.sh --causes (the production entry
# point) and the lib functions it sources.
#
# The jobs worker is a stub bin/jobs-client.sh whose _jobs_req serves fixture
# JSON and logs each call. A fake `gh` on PATH logs each argv and fails on any
# call (--causes makes none). A PATH `claude` and `agent-call.sh` write a
# marker. 0 network calls. Time is pinned with NOW. Each case resets its own
# fixture tree and uses its own run ids.
#
# CASES (plan "Acceptance tests"):
#   W1-W7   the wrapper rows and the root grouping
#   Q1-Q10  the pq_run_id section (fast_lint, head, gate)
#   I4      the inputs line fastlint_lines= wrappers=
#   S1      --causes rc 0, no write; no harness root = rc 1
#   G1, G2  no gawk builtin scalar used as an array; W1 under gawk when present
#   N1, N3  no model call, no gh call; one GET /api/ci-batches
set -uo pipefail
. "$(dirname "$0")/lib/scratch.sh" || exit 1
REPO_DIR=$(cd "$(dirname "$0")/.." && pwd)
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); }
bad() { FAIL=$((FAIL+1)); echo "FAIL: $1"; }
command -v jq >/dev/null || { echo "jq missing — skipping"; exit 0; }
NOW=1791000000
REPO=example-org/cromford
TAB=$(printf '\t')
LR=tests/lanes-registry-test.sh
W_A=tests/lanes-registry.bh-2205-test.sh
W_B=tests/mc-prequeue-seed.bh-9756-test.sh
W_C=tests/prequeue-fast-lints-runner.bh-8473-test.sh
W_D=tests/prequeue-invariants-real.bh-5429-test.sh

HH="$T/h"
mkdir -p "$HH/bin/lib" "$HH/logs" "$T/path"
cat > "$HH/bin/lib/lane-gate.sh" <<'SH'
lane_gate_or_exit() { :; }
lane_env_apply() { :; }
lane_knob() { printf '%s' "${!2:-}"; }
SH
cat > "$HH/bin/lib/gh-budget.sh" <<'SH'
gh_budget_low() { return 1; }
SH
cat > "$HH/bin/lib/gh-repo-token.sh" <<'SH'
gh_repo_use_token() { return 0; }
SH
cat > "$HH/bin/jobs-client.sh" <<'SH'
jobs_configured() { [ -n "${JOBS_URL:-}" ]; }
_jobs_req() { echo "$1 $2" >> "$HARNESS/jobs-calls.txt"; echo '{"rows":[],"truncated":false}'; }
SH
printf '#!/bin/bash\necho "$*" >> "$HARNESS/../gh-unknown.txt"\nexit 1\n' > "$T/path/gh"
for m in claude agent-call.sh; do
  printf '#!/bin/bash\necho "%s $*" >> "$HARNESS/../model-called"\nexit 1\n' "$m" > "$T/path/$m"
done
chmod +x "$T/path/gh" "$T/path/claude" "$T/path/agent-call.sh"
scratch_install_closure bin/ci-batch-red-report.sh "$HH" >/dev/null \
  || { echo "FAIL: cannot install the lane closure (bin/ci-batch-red-report.sh)"; echo "ci-batch-red-roots-bh11517: 0 passed, 1 failed"; exit 1; }
LIBF="$HH/bin/lib/ci-batch-red-causes.sh"
REC="$HH/state/ci-batch-red/runs"
MCLOG="$HH/logs/merge-conductor.log"
C0=$(( NOW - 3600 ))

# reset — a fresh fixture tree, with the COMMITTED catalogs at the default path
# (next to the script), so the default lookup is what runs.
reset() {
  local p; for p in state logs catalog builds jobs-calls.txt; do scratch_rm "$HH/$p"; done
  mkdir -p "$HH/logs" "$HH/catalog/ci-batch-red-wrappers.d"
  cp "$REPO_DIR/catalog/ci-batch-red-wrappers.d/"*.tsv "$HH/catalog/ci-batch-red-wrappers.d/" 2>/dev/null
  cp "$REPO_DIR/catalog/prequeue-fast-lints.tsv" "$HH/catalog/" 2>/dev/null
}
recw() { # recw <id> <created> <prs> — a red record; body lines on stdin
  mkdir -p "$REC"; { echo "run $1 attempt 1 created $2 concl red tree t$1 prs $3"; cat; } > "$REC/$1"
}
F() { local s; for s in "$@"; do printf 'fail\t%s\t1\n' "$s"; done; }
G() { printf 'gate\t%s\t%s\t%s\n' "$1" "$2" "$3"; }   # G <pr> <verdict|?> <csv|->
stamp() { date -u -d "@$1" '+%Y-%m-%d %H:%M:%SZ'; }
fl() { # fl <epoch> <pr> <word> <fields...> — one conductor PREQUEUE_FAST_LINT line
  local e="$1" pr="$2"; shift 2
  echo "$(stamp "$e") $REPO#$pr PREQUEUE_FAST_LINT $*" >> "${FLF:-$MCLOG}"
}
drive() { # drive [ENV=val...] [-- args...]
  local envs=()
  while [ $# -gt 0 ] && [ "$1" != -- ]; do envs+=("$1"); shift; done
  [ "${1:-}" = -- ] && shift
  rm -f "$HH/jobs-calls.txt"
  ( export HARNESS="$HH" NOW PATH="$T/path:$PATH" CI_BATCH_RED_REPO="$REPO" JOBS_URL=http://jobs.invalid HARNESS_SECRET=x
    [ ${#envs[@]} -gt 0 ] && export "${envs[@]}"
    bash "$HH/bin/ci-batch-red-report.sh" "$@" ) >"$T/out.txt" 2>"$T/err.txt"
  RC=$?
}
sect() { # sect <header first word> — the rows of that section of --causes
  awk -F'\t' -v h="$1" '$1 == h { on = 1; next } on && ($1 == "root" || $1 == "pq_run_id" || $1 == "cause") { on = 0 } on' "$T/out.txt"
}
runrow() { awk -F'\t' -v r="$1" '$1 == "run_id" { on = 1; next } $1 == "cause" { on = 0 } on && $1 == r' "$T/out.txt"; }
cause_of() { runrow "$1" | cut -f4; }
pqrow() { sect pq_run_id | awk -F'\t' -v r="$1" -v p="$2" '$1 == r && $2 == p'; }

# ── W1: one batch, the root + 3 wrappers fail, committed catalog ────────────
reset
F "$LR" "$W_A" "$W_B" "$W_C" | recw 5101 "$C0" -
drive -- --causes
want="$LR${TAB}1${TAB}$W_A,$W_B,$W_C"
[ "$RC" = 0 ] && [ "$(sect root)" = "$want" ] && ok || bad "W1: root section: '$(sect root)' (rc $RC)"
[ "$(runrow 5101 | cut -f5)" = "$LR,$W_A,$W_B,$W_C" ] && ok || bad "W1: suites column: '$(runrow 5101)'"
[ ! -s "$T/err.txt" ] && ok || bad "W1: stderr: $(cat "$T/err.txt")"

# ── W2: a wrapper fails, its root passes: no root section, the wrapper is a root
reset
HW=2222222222222222222222222222222222222222
F "$W_A" | recw 5201 "$C0" 52
# A legacy gate line that ran the wrapper: rule 6 (gate-green-batch-red) reads it.
G 52 pass "$W_A" >> "$REC/5201"
drive -- --causes
[ -z "$(sect root)" ] && ! grep -q '^root	' "$T/out.txt" && ok || bad "W2: a root section with no wrapped suite: '$(sect root)'"
[ "$(cause_of 5201)" = gate-green-batch-red ] && ok || bad "W2: the wrapper is not read by the rule: cause '$(cause_of 5201)'"

# ── W3, W4: bad rows are dropped with one stderr line each; a # row is silent
reset
printf '# a comment row\n../x.sh\t%s\tbad path\n%s\t%s\tself\n%s\t%s\tgood\n' "$LR" "$LR" "$LR" "tests/w3-test.sh" "$LR" \
  > "$HH/catalog/ci-batch-red-wrappers.d/w3.tsv"
F "$LR" tests/w3-test.sh | recw 5301 "$C0" -
drive -- --causes
n=$(grep -c 'bad wrapper row' "$T/err.txt")
[ "$RC" = 0 ] && [ "$n" -ge 2 ] && [ "$(grep -c 'w3.tsv' "$T/err.txt")" = 2 ] && ok \
  || bad "W3: want one stderr line per bad row (2), rc 0: rc $RC, $(cat "$T/err.txt")"
! grep -q 'comment' "$T/err.txt" && ok || bad "W4: a # row wrote stderr"
[ "$(sect root)" = "$LR${TAB}1${TAB}tests/w3-test.sh" ] && ok || bad "W4: the good row does not group: '$(sect root)'"

# ── W5: the cause reads roots ───────────────────────────────────────────────
reset
BL="$HH/state/selection-gate/baseline/aaaaaaaa"
mkdir -p "$BL"; echo red > "$BL/tests_lanes-registry-test.sh"; touch -d "@$(( C0 - 60 ))" "$BL"
F "$W_A" "$LR" | recw 5501 "$C0" -
drive -- --causes
[ "$(cause_of 5501)" = main-red ] && ok || bad "W5: root red on main: cause '$(cause_of 5501)'"
# A wrapper red on main while its root is in the batch: the rule reads the root only.
reset
BL="$HH/state/selection-gate/baseline/bbbbbbbb"
mkdir -p "$BL"; echo red > "$BL/tests_lanes-registry.bh-2205-test.sh"; touch -d "@$(( C0 - 60 ))" "$BL"
F "$LR" "$W_A" | recw 5502 "$C0" 55
G 55 pass "$LR" >> "$REC/5502"
drive -- --causes
[ "$(cause_of 5502)" = gate-green-batch-red ] && ok || bad "W5: a wrapped suite decided the cause: '$(cause_of 5502)'"
# The same batch with no wrapper row: the wrapper is a root, so main-red holds.
drive CBR_WRAPPER_DIR="$T/none" -- --causes
[ "$(cause_of 5502)" = main-red ] && ok || bad "W5: control (no wrapper row): cause '$(cause_of 5502)'"

# ── W6: two batches, the same root; W6b: two rows that name the final root ─
reset
F "$LR" "$W_A" | recw 5601 "$C0" -
F "$LR" "$W_D" | recw 5602 "$(( C0 + 60 ))" -
F tests/z-test.sh tests/y-test.sh | recw 5603 "$(( C0 + 120 ))" -
printf 'tests/y-test.sh\ttests/z-test.sh\tw6b\ntests/x-test.sh\ttests/z-test.sh\tw6b\n' > "$HH/catalog/ci-batch-red-wrappers.d/w6.tsv"
F tests/z-test.sh tests/x-test.sh tests/y-test.sh | recw 5604 "$(( C0 + 180 ))" -
drive -- --causes
want=$(printf '%s\t2\t%s\n%s\t2\t%s' "$LR" "$W_A,$W_D" tests/z-test.sh tests/x-test.sh,tests/y-test.sh)
[ "$(sect root)" = "$want" ] && ok || bad "W6: want '$want', got '$(sect root)'"
# W6b: a two-hop row (A -> B) with B not failing leaves A a root.
reset
printf 'tests/a-test.sh\ttests/b-test.sh\thop\ntests/b-test.sh\ttests/r-test.sh\thop\n' > "$HH/catalog/ci-batch-red-wrappers.d/w6b.tsv"
F tests/a-test.sh tests/r-test.sh | recw 5605 "$C0" -
drive -- --causes
[ "$(sect root)" = "" ] && ok || bad "W6b: A wraps B (not failing): A must stay a root: '$(sect root)'"

# ── W7: the wrapper list is the catalog, not a literal in the script ────────
hits=$(grep -n 'tests/prequeue-invariants-real\|tests/mc-prequeue-seed\|tests/lanes-registry\.bh-2205\|tests/prequeue-fast-lints-runner' \
  "$REPO_DIR/bin/ci-batch-red-report.sh" "$REPO_DIR/bin/lib/ci-batch-red-causes.sh")
[ -z "$hits" ] && ok || bad "W7: a wrapper literal in bin/: $hits"
rows=$(cat "$REPO_DIR/catalog/ci-batch-red-wrappers.d/"*.tsv 2>/dev/null | grep -v '^#' | grep -c .)
[ "$rows" = 4 ] && ok || bad "W7: the committed catalog has $rows rows, want 4"
miss=""; for w in $(cat "$REPO_DIR/catalog/ci-batch-red-wrappers.d/"*.tsv 2>/dev/null | grep -v '^#' | cut -f1,2 | tr '\t' ' '); do
  [ -f "$REPO_DIR/$w" ] || miss="$miss $w"; done
[ -z "$miss" ] && ok || bad "W7: missing files:$miss"

# ── Q1-Q9: the pre-queue result ─────────────────────────────────────────────
H12=abcdef012345
pqcase() { # pqcase <name> <run> <pr> <want fast_lint> <want head> <want gate>
  local got; got=$(pqrow "$2" "$3")
  [ "$got" = "$2$TAB$3${TAB}lanes-registry$TAB$4$TAB$5$TAB$6" ] && ok || bad "$1: want '$4 $5 $6', got '$got' (rc $RC; $(head -c 300 "$T/err.txt"))"
}
reset
# Q1: the newest line before the batch: red=lanes-registry
F "$LR" | recw 6101 "$C0" 811
fl $(( C0 - 300 )) 811 red head=$H12 main=000000000000 s=40 red=lanes-registry unfinished=none preexisting=none could-not-run=none reason=red on the merged tree, green on main
# Q2: an older green line + a newer red line
F "$LR" | recw 6201 "$(( C0 + 10 ))" 812
fl $(( C0 - 900 )) 812 green head=111111111111 main=000000000000 s=40 red=none unfinished=none preexisting=none could-not-run=none reason=no item red
fl $(( C0 - 100 )) 812 red head=222222222222 main=000000000000 s=40 red=rules-pack,lanes-registry unfinished=none preexisting=none could-not-run=none reason=red
# Q3: red=lanes-registry-x is not lanes-registry
F "$LR" | recw 6301 "$(( C0 + 20 ))" 813
fl $(( C0 - 100 )) 813 red head=333333333333 main=000000000000 s=40 red=lanes-registry-x unfinished=none preexisting=none could-not-run=none reason=red
# Q4: word none
F "$LR" | recw 6401 "$(( C0 + 30 ))" 814
fl $(( C0 - 100 )) 814 none head=444444444444 main=000000000000 s=0 red=none unfinished=none preexisting=none could-not-run=none reason=conflict bin/x.sh
# Q5: no line
F "$LR" | recw 6501 "$(( C0 + 40 ))" 815
# Q6: a line for PR 8160 only
F "$LR" | recw 6601 "$(( C0 + 50 ))" 816
fl $(( C0 - 100 )) 8160 red head=666666666666 main=000000000000 s=40 red=lanes-registry unfinished=none preexisting=none could-not-run=none reason=red
# Q7: a line stamped after the batch
F "$LR" | recw 6701 "$(( C0 + 60 ))" 817
fl $(( C0 + 600 )) 817 red head=777777777777 main=000000000000 s=40 red=lanes-registry unfinished=none preexisting=none could-not-run=none reason=red
# Q9: only a PREQUEUE_FAST_LINT_REAP line
F "$LR" | recw 6901 "$(( C0 + 70 ))" 819
echo "$(stamp $(( C0 - 100 ))) $REPO#819 PREQUEUE_FAST_LINT_REAP red head=999999999999 red=lanes-registry reason=x" >> "$MCLOG"
# Q (unfinished / preexisting / could-not-run lists), in .log.1
F "$LR" | recw 6951 "$(( C0 + 80 ))" 820,821,822
FLF="$MCLOG.1" fl $(( C0 - 100 )) 820 green head=aaaaaaaaaaaa main=0 s=1 red=none unfinished=lanes-registry preexisting=none could-not-run=none reason=x
FLF="$MCLOG.1" fl $(( C0 - 100 )) 821 green head=bbbbbbbbbbbb main=0 s=1 red=none unfinished=none preexisting=lanes-registry could-not-run=none reason=x
FLF="$MCLOG.1" fl $(( C0 - 100 )) 822 green head=cccccccccccc main=0 s=1 red=none unfinished=none preexisting=none could-not-run=trace,lanes-registry reason=x
drive -- --causes
pqcase Q1 6101 811 red "$H12" -
pqcase Q2 6201 812 red 222222222222 -
pqcase Q3 6301 813 green 333333333333 -
pqcase Q4 6401 814 "not run (conflict)" 444444444444 -
pqcase Q5 6501 815 "not run" - -
pqcase Q6 6601 816 "not run" - -
pqcase Q7 6701 817 "not run" - -
pqcase Q9 6901 819 "not run" - -
pqcase Qu 6951 820 unfinished aaaaaaaaaaaa -
pqcase Qp 6951 821 preexisting bbbbbbbbbbbb -
pqcase Qc 6951 822 could-not-run cccccccccccc -
# Oldest batch first.
[ "$(sect pq_run_id | cut -f1 | uniq | tr '\n' ' ')" = "6101 6201 6301 6401 6501 6601 6701 6901 6951 " ] && ok \
  || bad "Q: order: '$(sect pq_run_id | cut -f1 | uniq | tr '\n' ' ')'"
# Rows only for a fast-lint root: a batch whose root is no catalog suite has none.
grep -q "^pq_run_id${TAB}pr${TAB}row${TAB}fast_lint${TAB}head${TAB}gate$" "$T/out.txt" && ok || bad "Q: no pq header"

# Q9 (inputs): only REAP lines count 0
reset
F "$LR" | recw 6902 "$C0" 819
echo "$(stamp $(( C0 - 100 ))) $REPO#819 PREQUEUE_FAST_LINT_REAP red head=9 reason=x" >> "$MCLOG"
drive -- --causes
sed -n 2p "$T/out.txt" | grep -q ' fastlint_lines=0 wrappers=4$' && ok || bad "Q9: inputs: '$(sed -n 2p "$T/out.txt")'"

# ── Q8: the gate column; Q8b ran through a wrapper ──────────────────────────
reset
F "$LR" | recw 6801 "$C0" 831,832,833,834,835
{ G 831 pass "tests/a-test.sh,$LR"; G 832 pass tests/a-test.sh; G 833 '?' -; G 835 pass "$W_C"; } >> "$REC/6801"
drive -- --causes
pqcase Q8-ran 6801 831 "not run" - pass:ran
pqcase Q8-not-ran 6801 832 "not run" - pass:not-ran
pqcase Q8-unread 6801 833 "not run" - '?'
pqcase Q8-none 6801 834 "not run" - -
pqcase Q8b 6801 835 "not run" - pass:ran
# A batch with no member PR has no pq row.
F "$LR" | recw 6802 "$(( C0 + 10 ))" -
drive -- --causes
[ -z "$(sect pq_run_id | awk -F'\t' '$1 == 6802')" ] && ok || bad "Q8: a batch with members '-' has a pq row"

# ── Q10: the real writer's line shape round-trips ──────────────────────────
reset
F "$LR" | recw 7001 "$C0" 841
(
  export MC_LOG="$MCLOG"
  # The real mc_log and mc_stamp, with the stamp's clock pinned (date -d @epoch).
  eval "$(grep -E '^mc_log\(\) ' "$REPO_DIR/bin/lib/mc/log.sh")"
  eval "$(grep -E '^mc_stamp\(\) ' "$REPO_DIR/bin/lib/mc/log.sh" | sed "s/date -u /date -u -d @$(( C0 - 120 )) /")"
  command -v mc_log >/dev/null && [ "$(mc_stamp)" = "$(stamp $(( C0 - 120 )))" ] \
    || { echo "no mc_log, or mc_stamp is not the pinned stamp: '$(mc_stamp 2>&1)'"; exit 1; }
  # shellcheck source=/dev/null
  . "$REPO_DIR/bin/lib/mc-prequeue.d/fast-lints.sh" || exit 1
  command -v _pq_fl_line >/dev/null || { echo "no _pq_fl_line"; exit 1; }
  KEY="$REPO#841"; _PQ_FL_RED=lanes-registry; _PQ_FL_UNF=""; _PQ_FL_PRE=""; _PQ_FL_CNR=""
  _pq_fl_line red 0123456789abcdef0123 fedcba9876543210 12 "red on the merged tree, green on main"
) > "$T/q10.err" 2>&1 || bad "Q10: the writer did not run: $(cat "$T/q10.err")"
drive -- --causes
pqcase Q10 7001 841 red 0123456789ab -

# ── I4: the inputs line counts the fast-lint lines and the wrapper rows ─────
reset
fl $(( C0 - 300 )) 901 green head=1 main=0 s=1 red=none unfinished=none preexisting=none could-not-run=none reason=x
fl $(( C0 - 200 )) 902 green head=1 main=0 s=1 red=none unfinished=none preexisting=none could-not-run=none reason=x
FLF="$MCLOG.1" fl $(( C0 - 900 )) 903 green head=1 main=0 s=1 red=none unfinished=none preexisting=none could-not-run=none reason=x
echo "$(stamp $(( C0 - 100 ))) $REPO#904 PREQUEUE_FAST_LINT_REAP x" >> "$MCLOG"
drive -- --causes
sed -n 2p "$T/out.txt" | grep -q '^ci-batch-red-causes-inputs: .* prime_red=0 fastlint_lines=3 wrappers=4$' && ok \
  || bad "I4: inputs: '$(sed -n 2p "$T/out.txt")'"

# ── S1: --causes writes nothing; no harness root = rc 1 ────────────────────
reset
F "$LR" "$W_A" | recw 7101 "$C0" 851
fl $(( C0 - 100 )) 851 red head=$H12 main=0 s=1 red=lanes-registry unfinished=none preexisting=none could-not-run=none reason=x
snap() { (cd "$HH" && find state logs -print0 2>/dev/null | LC_ALL=C sort -z | xargs -0 -r stat -c '%n %s %Y'; \
          find state logs -type f -print0 2>/dev/null | LC_ALL=C sort -z | xargs -0 -r md5sum); }
snap > "$T/snap1"; drive -- --causes; snap > "$T/snap2"
[ "$RC" = 0 ] && cmp -s "$T/snap1" "$T/snap2" && [ -n "$(sect root)" ] && [ -n "$(sect pq_run_id)" ] && ok \
  || bad "S1: --causes rc $RC or changed state/logs: $(diff "$T/snap1" "$T/snap2")"
( unset H; HARNESS="" CBR_WRAPPER_DIR="$HH/catalog/ci-batch-red-wrappers.d"; . "$LIBF" && cbr_roots "$REC" 0 ) >/dev/null 2>&1
rc=$?; [ "$rc" = 1 ] && ok || bad "S1: cbr_roots with no harness root: rc $rc, want 1"
( unset H; HARNESS=""; . "$LIBF" && cbr_prequeue "$REC" 0 ) >/dev/null 2>&1
rc=$?; [ "$rc" = 1 ] && ok || bad "S1: cbr_prequeue with no harness root: rc $rc, want 1"
# The tick's causes= counts roots too (cbr_classify): the same batch through the lib.
got=$( ( export HARNESS="$HH" CBR_REPO="$REPO" CBR_WRAPPER_DIR="$HH/catalog/ci-batch-red-wrappers.d"; . "$LIBF" && cbr_classify "$REC" 0 | cut -f5 ) 2>&1)
[ "$got" = "$LR,$W_A" ] && ok || bad "S1: cbr_classify suites column: '$got'"

# ── G1, G2: the awk programs run under gawk too (CI's awk) ──────────────────
# gawk reserves these names as builtin scalars; a program that uses one as an
# array dies at parse time ("attempt to use scalar RT as an array"), so every
# mode of the rule prints nothing. mawk accepts it, so a mawk box alone never
# sees it (round 1 of BH-11517, and 4c64f945c before it).
hits=$(grep -nE '(^|[^A-Za-z0-9_])(RT|ERRNO|FPAT|FIELDWIDTHS|IGNORECASE|BINMODE|LINT|TEXTDOMAIN|ARGIND|PREC|ROUNDMODE)\[' \
  "$REPO_DIR/bin/lib/ci-batch-red-causes.sh" "$REPO_DIR/bin/ci-batch-red-report.sh")
[ -z "$hits" ] && ok || bad "G1: a gawk builtin scalar used as an array: $hits"
# G2: where gawk exists (CI), W1 through --causes with awk = gawk.
if command -v gawk >/dev/null 2>&1; then
  mkdir -p "$T/gawkpath"; ln -sf "$(command -v gawk)" "$T/gawkpath/awk"
  reset
  F "$LR" "$W_A" "$W_B" "$W_C" | recw 5901 "$C0" -
  drive PATH="$T/gawkpath:$T/path:$PATH" -- --causes
  [ "$RC" = 0 ] && [ "$(sect root)" = "$LR${TAB}1${TAB}$W_A,$W_B,$W_C" ] && [ ! -s "$T/err.txt" ] && ok \
    || bad "G2: W1 under gawk: root '$(sect root)' rc $RC stderr: $(cat "$T/err.txt")"
else
  echo "G2: gawk not on PATH — skipped here (G1 still checks the names)"
fi

# ── N1, N3 ──────────────────────────────────────────────────────────────────
[ ! -e "$T/model-called" ] && ok || bad "N1: a model stub was called: $(cat "$T/model-called")"
[ ! -e "$T/gh-unknown.txt" ] && ok || bad "N3: gh was called: $(cat "$T/gh-unknown.txt")"
[ "$(grep -c . "$HH/jobs-calls.txt" 2>/dev/null)" = 1 ] && grep -q '^GET /api/ci-batches?' "$HH/jobs-calls.txt" && ok \
  || bad "N3: jobs calls of the last --causes: $(cat "$HH/jobs-calls.txt" 2>&1)"

echo "ci-batch-red-roots-bh11517: $PASS passed, $FAIL failed"
[ "$FAIL" = 0 ]
