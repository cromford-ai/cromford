#!/bin/bash
# tests/tmp-sweep.bh-9055-test.sh — BH-9055: on 2026-11-04 /tmp on an project-3 box
# filled with 1,431 fr<n>-template-* dirs that no TMP_SWEEP_PATTERNS glob
# matched, and the sweep reported "removed 0" for 14 hours. The default
# pattern list now holds fr[0-9]*-template-* (same age, mount, held and claim
# checks as every glob). An entry that matches no glob is never deleted: it
# is counted (summary `unmatched=<n>`) and, when /tmp is still over
# TMP_ALERT_PCT, its name-prefix group is named in the log (`unmatched top:`)
# and in the tmp-high-<host> warn ("Largest unmatched (not swept): ...").
#
# The shipped bin/tmp-sweep.sh runs from a scratch harness against a fixture
# /tmp (TMP_SWEEP_ROOT), a fixed clock (TMP_SWEEP_NOW), a fixture /proc
# (TMP_SWEEP_PROC: each fd is a symlink, the shape the real /proc has), a fake
# df and a lane-alert stub that records its argv. Cases:
#   M1  an old unheld fr631-template-aB3 is removed (red before BH-9055);
#   M2  an old fr632-template-x with an open fd in /proc is kept, skipped_held;
#   M3  a fresh fr633-template-y is kept, skipped_fresh;
#   M4  script default == registry default, and both hold fr[0-9]*-template-*;
#   N1  near-miss names (fr-template-x, frx1-template-a, fr631-templates,
#       myfr631-template-a), old and unheld, are kept;
#   L1  a symlink fr9-template-l -> a dir is kept, its target untouched;
#   U1  old unheld leak42-cache-a and leak43-cache-b are kept;
#   U2  df at 86%: the warn names `leak#-cache- 2 entries` and the log has
#       `unmatched top: leak#-cache- 2 entries` (red before BH-9055);
#   U3  df at 40%: no `unmatched top:` line, no warn suffix;
#   U4  TMP_SWEEP_UNMATCHED_TOP=1 names only the larger group;
#   U5  TMP_SWEEP_UNMATCHED_TOP=abc is logged invalid and 3 groups are named;
#   U6  the summary unmatched= equals the number of unmatched fixtures;
#   U7  the unmatched_group table.
#   U8  a /tmp name with a newline, a tab and `HOME[$(touch PWNED)]` (the lead
#       review's repro) runs nothing at df 86%: no PWNED file, the warn is
#       still sent, and the group is logged with `?` for each control char.
# Run from anywhere: HARNESS_TEST_SANDBOX=1 bash tests/tmp-sweep.bh-9055-test.sh
set -uo pipefail
. "$(dirname "$0")/lib/scratch.sh" || exit 1
SRC=$(cd "$(dirname "$0")/.." && pwd)
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); }
bad() { FAIL=$((FAIL+1)); echo "FAIL: $1"; }
command -v jq >/dev/null || { echo "jq missing — skipping"; exit 0; }
unset MIN_AGE_MIN TMP_ALERT_PCT TMP_SWEEP_SCAN_TIMEOUT_S TMP_SWEEP_RUN_DEADLINE_S TMP_SWEEP_PATTERNS \
      TMP_SWEEP_ROOT TMP_SWEEP_PROC TMP_SWEEP_NOW TMP_SWEEP_STOPGAP_FILE TMP_SWEEP_CLAIMS \
      TMP_SWEEP_UNMATCHED_TOP 2>/dev/null || true

scratch_install_closure bin/tmp-sweep.sh "$T/h" >/dev/null || { echo "FAIL: cannot install bin/tmp-sweep.sh's closure"; exit 1; }
mkdir -p "$T/h/logs" "$T/h/flags" "$T/h/state" "$T/h/env" "$T/fx/cron.d" "$T/fakebin"
cat > "$T/h/bin/lane-alert.sh" <<EOF
#!/bin/bash
printf '%s\n' "\$*" >> "$T/alerts"
exit 0
EOF
chmod +x "$T/h/bin/lane-alert.sh"
# df: Use% from $T/pct (default 48).
cat > "$T/fakebin/df" <<EOF
#!/bin/bash
p=\$(cat "$T/pct" 2>/dev/null || echo 48)
printf 'Filesystem     1024-blocks     Used Available Capacity Mounted on\ntmpfs 4194304 2000000 2097152 %s%% /tmp\n' "\$p"
EOF
chmod +x "$T/fakebin/df"

NOW=1790000000
H7=$((NOW - 7 * 3600))
FX="$T/fx/tmp"
FP="$T/fx/proc"
LOG="$T/h/logs/tmp-sweep.log"

age() { find "$1" -exec touch -h -d "@$2" {} + 2>/dev/null; }
reset_fx() { scratch_rm "$FX"; scratch_rm "$FP"; mkdir -p "$FX" "$FP"; rm -f "$LOG" "$T/alerts" "$T/pct"; }
mkold() { mkdir -p "$FX/$1/d"; echo x > "$FX/$1/d/f"; age "$FX/$1" "${2:-$H7}"; }
# mkbig <name> — the largest fixture on any fs: du of a fresh file reads 4 KB on
# some overlays and a dir reads 0 on tmpfs, so it holds both 600 dirs and 2 MB
# of urandom (zeros compress).
mkbig() { mkdir -p "$FX/$1"; (cd "$FX/$1" && mkdir d{1..600}); head -c 2097152 /dev/urandom > "$FX/$1/blob"; age "$FX/$1" "$H7"; }
run() {
  timeout 120 env PATH="$T/fakebin:$PATH" HARNESS_ROOT="$T/h" HARNESS="$T/h" HOME="$T" \
    TMP_SWEEP_ROOT="$FX" TMP_SWEEP_PROC="$FP" TMP_SWEEP_NOW="$NOW" TMP_SWEEP_CLAIMS="$T/claims" \
    TMP_SWEEP_STOPGAP_FILE="$T/fx/cron.d/tmp-sweep" "$@" bash "$T/h/bin/tmp-sweep.sh" >/dev/null 2>&1
}
field() { grep -E ' tmp-sweep removed=' "$LOG" 2>/dev/null | tail -1 | grep -oE "(^| )$1=[^ ]*" | cut -d= -f2; }
alerts() { cat "$T/alerts" 2>/dev/null; }
logt() { cat "$LOG" 2>/dev/null; }

# ══ M1-M3 the project-3 template glob ════════════════════════════════════════════
reset_fx
mkold fr631-template-aB3
mkold fr632-template-x
mkdir -p "$FP/4243/fd"; ln -s "$FX/fr632-template-x/d/f" "$FP/4243/fd/7"
mkold fr633-template-y $((NOW - 10 * 60))
run
[ ! -e "$FX/fr631-template-aB3" ] && ok || bad "M1 the 7 h old unheld fr631-template-aB3 is removed ($(logt))"
grep -q "removed $FX/fr631-template-aB3 " "$LOG" 2>/dev/null && ok || bad "M1 log names the removal ($(logt))"
[ -d "$FX/fr632-template-x" ] && ok || bad "M2 fr632-template-x with an open fd is kept"
[ "$(field skipped_held)" = 1 ] && ok || bad "M2 skipped_held=1 ($(logt))"
[ -d "$FX/fr633-template-y" ] && ok || bad "M3 the 10 min old fr633-template-y is kept"
[ "$(field skipped_fresh)" = 1 ] && ok || bad "M3 skipped_fresh=1 ($(logt))"

# ══ M4 the default list, script and registry ════════════════════════════════
def=$(sed -n 's/^PATTERNS="\${TMP_SWEEP_PATTERNS:-\(.*\)}"$/\1/p' "$SRC/bin/tmp-sweep.sh")
reg=$(jq -r '.knobs[]|select(.env=="TMP_SWEEP_PATTERNS").default' "$SRC/catalog/lanes.d/tmp-sweep.json")
[[ " $def " == *" fr[0-9]*-template-* "* ]] && ok || bad "M4 the script default holds fr[0-9]*-template-* ('$def')"
[[ " $reg " == *" fr[0-9]*-template-* "* ]] && ok || bad "M4 the registry default holds fr[0-9]*-template-* ('$reg')"
[ -n "$def" ] && [ "$def" = "$reg" ] && ok || bad "M4 the script and registry defaults are the same list"

# ══ N1 near misses and L1 a symlink ═════════════════════════════════════════
reset_fx
NEAR="fr-template-x frx1-template-a fr631-templates myfr631-template-a"
for n in $NEAR; do mkold "$n"; done
mkdir -p "$T/fx/target"; echo t > "$T/fx/target/f"; age "$T/fx/target" "$H7"
ln -s "$T/fx/target" "$FX/fr9-template-l"; touch -h -d "@$H7" "$FX/fr9-template-l"
run
for n in $NEAR; do
  [ -d "$FX/$n" ] && ok || bad "N1 the near-miss $n is kept ($(logt))"
done
[ -L "$FX/fr9-template-l" ] && ok || bad "L1 the symlink fr9-template-l is kept"
[ -f "$T/fx/target/f" ] && ok || bad "L1 the symlink target is untouched"
[ "$(field removed)" = 0 ] && ok || bad "N1 removed=0 ($(logt))"
# U6: the four near misses match no glob; fr9-template-l matches and is kept as a symlink
[ "$(field unmatched)" = 4 ] && ok || bad "U6 unmatched=4 for the 4 near misses (the symlink matches its glob) ($(logt))"

# ══ U1-U3 unmatched entries stay; reported only over TMP_ALERT_PCT ══════════
reset_fx
mkold leak42-cache-a; mkold leak43-cache-b; mkold rv77
run
[ -d "$FX/leak42-cache-a" ] && [ -d "$FX/leak43-cache-b" ] && ok || bad "U1 the unmatched leak dirs stay on disk"
[ ! -e "$FX/rv77" ] && ok || bad "U1 the matching rv77 beside them is removed"
[ "$(field unmatched)" = 2 ] && ok || bad "U6 unmatched=2 ($(logt))"
q=$(logt); [[ $q != *"unmatched top:"* ]] && ok || bad "U3 df 48%: no unmatched top line ($q)"
q=$(alerts); [[ $q != *"Largest unmatched"* ]] && ok || bad "U3 df 48%: no warn suffix ($q)"

echo 86 > "$T/pct"
run
q=$(alerts)
[[ $q == *"--id tmp-high-"*"Largest unmatched (not swept): leak#-cache- 2 entries"* ]] && ok \
  || bad "U2 the tmp-high warn names the unmatched group ($q)"
grep -q 'unmatched top: leak#-cache- 2 entries' "$LOG" && ok || bad "U2 log has the unmatched top line ($(logt))"
[ -d "$FX/leak42-cache-a" ] && [ -d "$FX/leak43-cache-b" ] && ok || bad "U2 a reported group is still not deleted"

# ══ U4 the top-N knob ═══════════════════════════════════════════════════════
reset_fx; echo 86 > "$T/pct"
mkold leak42-cache-a; mkold leak43-cache-b; mkbig big7-blob-a
run TMP_SWEEP_UNMATCHED_TOP=1
q=$(grep 'unmatched top:' "$LOG")
[[ $q == *"unmatched top: big#-blob- 1 entry "* ]] && ok || bad "U4 the larger group is named ($q)"
[[ $q != *"leak#-cache-"* ]] && ok || bad "U4 only one group with TMP_SWEEP_UNMATCHED_TOP=1 ($q)"

# ══ U5 an invalid knob ══════════════════════════════════════════════════════
reset_fx; echo 86 > "$T/pct"
mkold leak42-cache-a; mkbig big7-blob-a; mkold keepme-old; mkold zz9
run TMP_SWEEP_UNMATCHED_TOP=abc
grep -q 'TMP_SWEEP_UNMATCHED_TOP invalid (abc) - using 3' "$LOG" && ok || bad "U5 invalid knob is logged ($(logt))"
q=$(grep 'unmatched top:' "$LOG")
[ "$(grep -o ' entr' <<<"$q" | wc -l)" = 3 ] && ok || bad "U5 3 groups named with the fallback ($q)"
[[ $q == *"unmatched top: big#-blob- "* ]] && ok \
  || bad "U5 the largest group is first ($q)"

# ══ U7 the grouping rule ════════════════════════════════════════════════════
fn=$(sed -n '/^unmatched_group() {/,/^}/p' "$SRC/bin/tmp-sweep.sh")
if [ -z "$fn" ]; then
  bad "U7 unmatched_group() not found in bin/tmp-sweep.sh"
else
  # shellcheck disable=SC1090
  . <(printf '%s\n' "$fn")
  while read -r in want; do
    got=$(unmatched_group "$in")
    [ "$got" = "$want" ] && ok || bad "U7 unmatched_group $in = '$got' (want '$want')"
  done <<'TABLE'
fr631-template-aB3 fr#-template-
keepme-old keepme-
mysql.sock.d mysql.sock.
foo foo
fr1-template- fr#-template-
.hidden .hidden
12345 #
TABLE
fi

# ══ U8 a hostile /tmp name runs nothing ═════════════════════════════════════
reset_fx; echo 86 > "$T/pct"
PW="$T/fx/PWNED"; rm -f "$PW"
# No `/` in a file name: the command reads its target from PWF in the env.
mkold "x"$'\n''HOME[$(touch $PWF)]'$'\t'"q"
mkold leak42-cache-a
run PWF="$PW"
[ ! -e "$PW" ] && ok || bad "U8 a hostile /tmp name ran a command (PWNED exists)"
q=$(alerts)
[[ $q == *"--id tmp-high-"*"Largest unmatched (not swept): "* ]] && ok || bad "U8 the warn keeps its suffix ($q)"
grep -qF 'x?HOME[$(touch $PWF)]?q' "$LOG" && ok || bad "U8 the control chars are logged as ? ($(logt))"
[ "$(grep -c 'unmatched top:' "$LOG")" = 1 ] && ok || bad "U8 one unmatched top line ($(logt))"
if [ -n "$fn" ]; then
  [ "$(unmatched_group $'a\tb\nc')" = 'a?b?c' ] && ok || bad "U8 unmatched_group maps tab and newline to ?"
fi

echo "tmp-sweep.bh-9055: $PASS passed, $FAIL failed"
[ "$FAIL" = 0 ]
