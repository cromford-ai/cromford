#!/bin/bash
# tests/soak-static.bh-11760-test.sh — BH-11760: the static check of the
# new-test soak gate, soak_static_check in bin/lib/soak-static.sh.
#
# THE FEATURE UNDER TEST: `soak_static_check <file> <base>` reads only the
# ADDED lines of <file> in <base>...HEAD and prints one
# `soak: static: <class> <file>:<line>` per hit (classes sleep, fixed-id,
# vendor). rc 0 clean, 1 any hit, 2 diff unreadable.
#
# The flagged and near-miss texts live in tests/fixtures/soak-static/ (see its
# README.txt), so this file holds none of them and passes its own check.
#
#   S-SLEEP / S-SLEEP-NOT      sleep.txt
#   S-FIXED / S-FIXED-NOT      fixed-id.txt
#   S-SNAPSHOT                 snapshot.txt: an interpolated $WF_HOLD under the
#                              suite-reach /tmp snapshot is fixed-id; the
#                              unexpanded variable is clean
#   S-VENDOR / S-VENDOR-NOT    vendor.txt, ghfake, ghfunc, a tests/fixtures/ path
#   S-ESCAPE                   escape.txt
#   S-JS                       js.txt, as tests/x.test.js
#   S-ADDED-ONLY               a sleep on an unchanged context line, or a removed one: rc 0
#   S-FORMAT                   an added sleep on new line 3: exactly one line, rc 1
#   S-MULTI                    one line per (line, class)
#   S-UNREADABLE               a bad base: rc 2, `soak: static: could-not-read <file>`
#   S-GATE                     the real bin/soak-gate.sh --base base on a PR that
#                              adds tests/new-x.sh: rc 1, the sleep and fixed-id
#                              lines, the file never runs, 0 vendor calls
#
# Each case builds its own scratch repo under $T/<case>. 0 network calls: fake
# gh, curl and wget first on PATH record any call, and the log must stay empty.
# Run: HARNESS_TEST_SANDBOX=1 bash tests/soak-static.bh-11760-test.sh  (exit 0 = all pass)
set -uo pipefail
. "$(dirname "$0")/lib/scratch.sh" || exit 1
DIR=$(cd "$(dirname "$0")/.." && pwd)
SEAM="$DIR/bin/lib/soak-static.sh"
GATE="$DIR/bin/soak-gate.sh"
FX="$DIR/tests/fixtures/soak-static"
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); }
bad() { FAIL=$((FAIL+1)); echo "FAIL: $1"; }

VCALLS="$T/vendor.calls"
: > "$VCALLS"
mkdir -p "$T/fakebin"
for v in gh curl wget; do
  printf '#!/bin/bash\necho "%s $*" >> "%s"\nexit 1\n' "$v" "$VCALLS" > "$T/fakebin/$v"
  chmod +x "$T/fakebin/$v"
done
export PATH="$T/fakebin:$PATH"

g() { local r="$1"; shift; git -C "$r" -c user.name=t -c user.email=t@t -c init.defaultBranch=base "$@" >/dev/null 2>&1; }
# mkrepo — a new scratch repo on branch `base` with one commit; prints its path.
mkrepo() {
  local r; r=$(mktemp -d "$T/repo.XXXXXX") || return 1
  g "$r" init -q -b base
  printf 'base\n' > "$r/README.txt"
  g "$r" add -A; g "$r" commit -q -m base
  echo "$r"
}
commit() { g "$1" add -A; g "$1" commit -q -m "$2"; }
# run_seam <repo> <path> [<base>] — the seam from inside the repo; $OUT, $RC.
run_seam() {
  OUT=$(cd "$1" && bash -c '. "$1" && soak_static_check "$2" "$3"' _ "$SEAM" "$2" "${3:-base}" 2>&1); RC=$?
}
# chk_files <path> <base-file|""> <pr-file> — the base commit holds <base-file>
# at <path> (none when empty), the pr branch writes <pr-file> there.
chk_files() {
  local r; r=$(mkrepo)
  mkdir -p "$(dirname "$r/$1")"
  if [ -n "$2" ]; then cp "$2" "$r/$1"; commit "$r" seed; fi
  g "$r" checkout -q -b pr
  cp "$3" "$r/$1"; commit "$r" pr
  run_seam "$r" "$1"
}
# chk_line <path> <header> <added line> — a new file of 2 lines.
chk_line() {
  local r; r=$(mkrepo)
  mkdir -p "$(dirname "$r/$1")"
  g "$r" checkout -q -b pr
  printf '%s\n%s\n' "$2" "$3" > "$r/$1"; commit "$r" pr
  run_seam "$r" "$1"
}
is()    { [ "$OUT" = "$2" ] && ok || bad "$1: output [$OUT], want [$2]"; }
rc_is() { [ "$RC" = "$2" ] && ok || bad "$1: rc $RC, want $2 (out: $OUT)"; }

# group <fixture> <path> <header> — every case line of the group file.
group() {
  local fx="$1" path="$2" hdr="$3" id want text n=0
  [ -s "$FX/$fx" ] || { bad "$fx: fixture missing"; return; }
  while IFS=$'\t' read -r id want text; do
    case "$id" in ''|';'*) continue ;; esac
    n=$((n+1))
    chk_line "$path" "$hdr" "$text"
    if [ "$want" = - ]; then
      is "$fx $id (clean)" ""; rc_is "$fx $id" 0
    else
      is "$fx $id" "soak: static: $want $path:2"; rc_is "$fx $id" 1
    fi
  done < "$FX/$fx"
  [ "$n" -gt 0 ] && ok || bad "$fx: no cases read"
}

F=tests/t.sh
# ---- S-SLEEP, S-SLEEP-NOT ----
group sleep.txt $F '#!/bin/bash'
# ---- S-FIXED, S-FIXED-NOT ----
group fixed-id.txt $F '#!/bin/bash'
# ---- S-SNAPSHOT: the suite-reach snapshot path is a literal /tmp path ----
group snapshot.txt $F '#!/bin/bash'
# ---- S-VENDOR, S-VENDOR-NOT ----
group vendor.txt $F '#!/bin/bash'
chk_files $F "" "$FX/ghfake.pr.txt";  is "S-VENDOR-NOT gh api with a gh fake file" ""; rc_is "S-VENDOR-NOT ghfake" 0
chk_files $F "" "$FX/ghfunc.pr.txt";  is "S-VENDOR-NOT gh api with gh()" ""; rc_is "S-VENDOR-NOT ghfunc" 0
chk_files tests/fixtures/f.sh "" "$FX/multi.pr.txt"; is "S-VENDOR-NOT tests/fixtures/ path" ""; rc_is "S-VENDOR-NOT fixtures" 0
# ---- S-ESCAPE ----
group escape.txt $F '#!/bin/bash'
# ---- S-JS ----
group js.txt tests/x.test.js 'const t = 1;'

# ---- S-ADDED-ONLY: a context line and a removed line are never read ----
chk_files $F "$FX/added-only.base.txt" "$FX/added-only.pr.txt"
is "S-ADDED-ONLY context line" ""; rc_is "S-ADDED-ONLY context line" 0
chk_files $F "$FX/added-only.base.txt" "$FX/added-only-rm.pr.txt"
is "S-ADDED-ONLY removed line" ""; rc_is "S-ADDED-ONLY removed line" 0

# ---- S-FORMAT: the line number comes from the hunk header ----
chk_files $F "$FX/format.base.txt" "$FX/format.pr.txt"
is "S-FORMAT" "soak: static: sleep $F:3"; rc_is "S-FORMAT" 1

# ---- S-MULTI: one line per (line, class) ----
chk_files $F "" "$FX/multi.pr.txt"
want=$(printf 'soak: static: sleep %s:2\nsoak: static: sleep %s:3\nsoak: static: fixed-id %s:3' $F $F $F)
[ "$(sort <<<"$OUT")" = "$(sort <<<"$want")" ] && ok || bad "S-MULTI: [$OUT] want [$want]"
rc_is "S-MULTI" 1

# ---- S-UNREADABLE: fail closed with a named reason ----
r=$(mkrepo)
run_seam "$r" tests/t.sh nosuchref
is "S-UNREADABLE line" "soak: static: could-not-read tests/t.sh"
rc_is "S-UNREADABLE" 2

# ---- S-GATE: the parent acceptance, through the real gate ----
r=$(mkrepo); g "$r" checkout -q -b pr
mkdir -p "$r/tests"
cp "$FX/new-x.pr.txt" "$r/tests/new-x.sh"
commit "$r" parent
OUT=$(cd "$r" && HARNESS_TEST_SANDBOX=1 SOAK_GATE_JOBS_CLIENT="" bash "$GATE" --base base 2>&1); RC=$?
rc_is "S-GATE rc" 1
grep -qxF 'soak: static: sleep tests/new-x.sh:3' <<<"$OUT" && ok || bad "S-GATE sleep line missing: $OUT"
grep -qxF 'soak: static: fixed-id tests/new-x.sh:4' <<<"$OUT" && ok || bad "S-GATE fixed-id line missing: $OUT"
grep -qF 'soak: static check failed tests/new-x.sh' <<<"$OUT" && ok || bad "S-GATE gate line missing: $OUT"
grep -q 'passed' <<<"$OUT" && bad "S-GATE: the flagged file ran: $OUT" || ok

# ---- 0 vendor calls in the whole suite ----
[ ! -s "$VCALLS" ] && ok || bad "vendor calls: $(cat "$VCALLS")"

echo "soak-static.bh-11760: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
