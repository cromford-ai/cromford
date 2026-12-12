#!/bin/bash
# tests/bootstrap-locale.bh-11717-test.sh — the CI fallback locale (BH-11717).
# bootstrap-machine.sh installs the locale bin/lib/ci-env.sh names, and the
# hourly box check (box-self-report.sh -> locale-ensure.sh --check) reports a
# box that lacks it. Stubs only: no apt, no locale-gen, no network, no write
# outside the scratch tree.
DIR="$(cd "$(dirname "$0")/.." && pwd)"
# shellcheck source=tests/lib/scratch.sh
. "$(dirname "$0")/lib/scratch.sh" || exit 1
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); }
bad() { FAIL=$((FAIL+1)); echo "FAIL: $1"; }

LOC=$(bash -c '. "$1/bin/lib/ci-env.sh"; printf %s "$CE_FALLBACK_LOCALE"' _ "$DIR")
[ -n "$LOC" ] && ok || bad "ci-env.sh gave no CE_FALLBACK_LOCALE"
# TEST-CHANGE BH-6052: the day stamp below is read by the code and again here; never straddle 00:00Z.
. "$(dirname "$0")/lib/day-boundary.sh" || exit 1
clear_boundary 86400 120 || exit 1
DAY=$(date -u +%F)

CN=0
# new_case -> C: a scratch box. bin/ holds the real locale-ensure.sh and ci-env.sh,
# stub/ holds locale, apt-get, locale-gen, hostname, alert-line.sh. The stub
# `locale -a` prints $C/locales; the stub locale-gen appends LOCALE_GEN_ADDS to it.
# scratch-closure-allow: the closure brings bin/lib/lane-gate.sh, whose gate and lane_env_apply would read a worker; T5 runs the box lane with no lane gate (it fails open) and locale-ensure.sh needs only bin/lib/ci-env.sh
new_case() {
  CN=$((CN+1)); C="$T/c$CN"
  mkdir -p "$C/bin/lib" "$C/stub" "$C/h/bin" "$C/h/logs"
  cp "$DIR/bin/locale-ensure.sh" "$C/bin/"; cp "$DIR/bin/lib/ci-env.sh" "$C/bin/lib/"
  printf '%s\n' "$@" > "$C/locales"
  : > "$C/apt.log"; : > "$C/gen.log"; : > "$C/alert.log"
  printf '# This file lists locales.\n# en_GB.UTF-8 UTF-8\n# %s UTF-8\n' "$LOC" > "$C/locale.gen"
  cat > "$C/stub/locale" <<EOF
#!/bin/bash
[ "\$1" = -a ] && cat "$C/locales"
EOF
  cat > "$C/stub/apt-get" <<EOF
#!/bin/bash
echo "\$*" >> "$C/apt.log"
EOF
  cat > "$C/stub/locale-gen" <<EOF
#!/bin/bash
echo "\$*" >> "$C/gen.log"
[ -n "\${LOCALE_GEN_ADDS:-}" ] && echo "\$LOCALE_GEN_ADDS" >> "$C/locales"
exit 0
EOF
  printf '#!/bin/bash\necho box-%s\n' "$CN" > "$C/stub/hostname"
  cat > "$C/h/bin/alert-line.sh" <<EOF
#!/bin/bash
echo "\$*" >> "$C/alert.log"
EOF
  chmod +x "$C/stub/"* "$C/h/bin/alert-line.sh" "$C/bin/locale-ensure.sh"
}
# le [args] -> runs the real locale-ensure.sh against the case; OUT, RC
le() { OUT=$(env PATH="$C/stub:$PATH" HARNESS="$C/h" LOCALE_ENSURE_GEN_FILE="$C/locale.gen" \
  "$C/bin/locale-ensure.sh" "$@" 2>&1); RC=$?; }
n() { grep -c . "$1"; }

# ---- T1: install, missing -> apt-get locales, locale-gen <LOC>, rc 0 ----------
new_case C C.utf8 POSIX
LOCALE_GEN_ADDS=en_US.utf8 le; RC1=$RC
[ "$RC1" = 0 ] && ok || bad "T1 rc=$RC1 out=$OUT"
[ "$(cat "$C/apt.log")" = "install -y -q locales" ] && ok || bad "T1 apt-get calls: $(cat "$C/apt.log")"
[ "$(cat "$C/gen.log")" = "$LOC" ] && ok || bad "T1 locale-gen args: $(cat "$C/gen.log") (want $LOC)"
[ "$(grep -cxF "$LOC UTF-8" "$C/locale.gen")" = 1 ] && ok || bad "T1 locale.gen lacks the enabled line: $(cat "$C/locale.gen")"
grep -qxF "# en_GB.UTF-8 UTF-8" "$C/locale.gen" && ok || bad "T1 another locale.gen line changed"
grep -qxF "locale-ensure: $LOC installed" <<<"$OUT" && ok || bad "T1 out: $OUT"
# T1b: locale-gen that generates nothing -> rc 1, "still not installed", never "installed"
new_case C C.utf8 POSIX
le
[ "$RC" = 1 ] && ok || bad "T1b rc=$RC"
grep -qxF "locale-ensure: $LOC still not installed after locale-gen" <<<"$OUT" && ok || bad "T1b out: $OUT"
grep -qxF "locale-ensure: $LOC installed" <<<"$OUT" && bad "T1b claimed installed" || ok
# T1c: apt-get install fails once -> one update, then a second install
new_case C C.utf8 POSIX
cat > "$C/stub/apt-get" <<EOF
#!/bin/bash
echo "\$*" >> "$C/apt.log"
[ "\$1" = install ] && [ ! -f "$C/updated" ] && exit 100
[ "\$1" = update ] && : > "$C/updated"
exit 0
EOF
LOCALE_GEN_ADDS=en_US.utf8 le
[ "$RC" = 0 ] && ok || bad "T1c rc=$RC"
[ "$(tr '\n' '|' < "$C/apt.log")" = "install -y -q locales|update -q|install -y -q locales|" ] && ok || bad "T1c apt calls: $(cat "$C/apt.log")"

# ---- T2: decision table, both modes --------------------------------------------
# installed: apt-get not called, --check silent rc 0
for case in "en_US.utf8" "en_US.UTF-8" "C|C.utf8|POSIX|en_US.utf8"; do
  new_case
  printf '%s\n' "$case" | tr '|' '\n' > "$C/locales"
  le
  [ "$RC" = 0 ] && [ "$(n "$C/apt.log")" = 0 ] && [ "$(n "$C/gen.log")" = 0 ] && ok || bad "T2 installed [$case]: install rc=$RC apt=$(n "$C/apt.log")"
  le --check
  [ "$RC" = 0 ] && [ -z "$OUT" ] && [ "$(n "$C/alert.log")" = 0 ] && ok || bad "T2 installed [$case]: check rc=$RC out=$OUT"
done
# missing: apt-get called, --check one BOX FAULT line rc 1
for case in "C|C.utf8|POSIX" "en_US" "en_GB.utf8" "en_US.iso88591" ""; do
  new_case
  printf '%s\n' "$case" | tr '|' '\n' > "$C/locales"
  le --check
  LINES=$(printf '%s\n' "$OUT" | grep -c .)
  [ "$RC" = 1 ] && [ "$LINES" = 1 ] && [[ "$OUT" == "BOX FAULT on box-$CN: "* ]] && ok || bad "T2 missing [$case]: check rc=$RC out=$OUT"
  le
  [ "$(n "$C/apt.log")" -ge 1 ] && [ "$(cat "$C/gen.log")" = "$LOC" ] && [ "$RC" = 1 ] && ok || bad "T2 missing [$case]: install rc=$RC apt=$(n "$C/apt.log") gen=$(cat "$C/gen.log")"
done
# `locale` absent from PATH entirely -> missing
new_case C; rm "$C/stub/locale"; mkdir -p "$C/tools"
for b in dirname date tr mkdir; do ln -s "$(command -v "$b")" "$C/tools/$b"; done
OUT=$(env PATH="$C/stub:$C/tools" HARNESS="$C/h" /bin/bash "$C/bin/locale-ensure.sh" --check 2>&1); RC=$?
[ "$RC" = 1 ] && grep -q "^BOX FAULT on " <<<"$OUT" && ok || bad "T2 no locale binary: rc=$RC out=$OUT"

# ---- T3: install, present -> no apt-get, no locale-gen, rc 0 -------------------
new_case C C.utf8 POSIX en_US.utf8
cp "$C/locale.gen" "$C/locale.gen.before"
le
[ "$RC" = 0 ] && ok || bad "T3 rc=$RC"
[ "$(n "$C/apt.log")" = 0 ] && [ "$(n "$C/gen.log")" = 0 ] && ok || bad "T3 apt=$(cat "$C/apt.log") gen=$(cat "$C/gen.log")"
cmp -s "$C/locale.gen" "$C/locale.gen.before" && ok || bad "T3 locale.gen changed"
[ "$OUT" = "locale-ensure: $LOC already installed" ] && ok || bad "T3 out: $OUT"

# ---- T4: --check, missing -> BOX FAULT + one alert per box per day -------------
new_case C C.utf8 POSIX
le --check
[ "$RC" = 1 ] && ok || bad "T4 rc=$RC"
case "$OUT" in "BOX FAULT on box-$CN: CI fallback locale $LOC not installed"*) ok ;; *) bad "T4 out: $OUT" ;; esac
[ "$(n "$C/alert.log")" = 1 ] && ok || bad "T4 alert calls: $(n "$C/alert.log")"
grep -qF -- "--id box-fault-locale-box-$CN-$DAY --project fleet" "$C/alert.log" && ok || bad "T4 alert args: $(cat "$C/alert.log")"
grep -qF "$LOC" "$C/alert.log" && ok || bad "T4 alert text lacks $LOC"
[ "$(n "$C/apt.log")" = 0 ] && [ "$(n "$C/gen.log")" = 0 ] && ok || bad "T4 --check installed something"
le --check   # second run, same UTC day: the line again, no second alert
[ "$RC" = 1 ] && grep -q "^BOX FAULT on " <<<"$OUT" && ok || bad "T4 second check rc=$RC"
[ "$(n "$C/alert.log")" = 1 ] && ok || bad "T4 second check sent a second alert"

# ---- T5: box-self-report.sh end to end ----------------------------------------
# bsr <locales...> -> a scratch harness with the real box lane, locale-ensure.sh
# and ci-env.sh, no jobs client (the report child fails rc 3, logged as before).
bsr() {
  new_case "$@"
  cp "$DIR/bin/box-self-report.sh" "$C/h/bin/"
  cp "$C/bin/locale-ensure.sh" "$C/h/bin/"; mkdir -p "$C/h/bin/lib"; cp "$C/bin/lib/ci-env.sh" "$C/h/bin/lib/"
  env PATH="$C/stub:$PATH" HARNESS="$C/h" "$C/h/bin/box-self-report.sh" >/dev/null 2>&1; RC=$?
}
bsr C C.utf8 POSIX
[ "$RC" = 0 ] && ok || bad "T5 missing rc=$RC"
[ "$(grep -c "^BOX FAULT on box-$CN: CI fallback locale $LOC" "$C/h/logs/box-self-report.log")" = 1 ] && ok || bad "T5 missing log: $(cat "$C/h/logs/box-self-report.log")"
[ "$(n "$C/alert.log")" = 1 ] && ok || bad "T5 missing alert calls: $(n "$C/alert.log")"
grep -q "box-self-report: failed rc=3" "$C/h/logs/box-self-report.log" && ok || bad "T5 the report run did not run after the check"
bsr C C.utf8 POSIX en_US.utf8
[ "$RC" = 0 ] && ok || bad "T5 present rc=$RC"
grep -q "BOX FAULT" "$C/h/logs/box-self-report.log" && bad "T5 present logged a fault" || ok
[ "$(n "$C/alert.log")" = 0 ] && ok || bad "T5 present sent an alert"
[ "$(n "$C/h/logs/box-self-report.log")" = 1 ] && ok || bad "T5 present log lines: $(cat "$C/h/logs/box-self-report.log")"

# ---- T6: idempotent, no LANG change, no second copy of the name ---------------
new_case C C.utf8 POSIX
LOCALE_GEN_ADDS=en_US.utf8 le
le
[ "$RC" = 0 ] && ok || bad "T6 second run rc=$RC"
[ "$(grep -cE "^[[:space:]]*$LOC UTF-8" "$C/locale.gen")" = 1 ] && ok || bad "T6 enabled lines: $(cat "$C/locale.gen")"
[ "$(n "$C/gen.log")" = 1 ] && ok || bad "T6 locale-gen ran twice"
# a locale.gen with no entry at all gets exactly one appended line
new_case C C.utf8 POSIX; printf '# empty\n' > "$C/locale.gen"
LOCALE_GEN_ADDS=en_US.utf8 le; le
[ "$(grep -cxF "$LOC UTF-8" "$C/locale.gen")" = 1 ] && ok || bad "T6 append: $(cat "$C/locale.gen")"
grep -vE '^[[:space:]]*#' "$DIR/bin/locale-ensure.sh" > "$T/le-code.txt"
grep -qE 'update-locale|/etc/default/locale|LANG=' "$T/le-code.txt" && bad "T6 locale-ensure.sh changes the system default" || ok
grep -q 'en_US' "$T/le-code.txt" && bad "T6 locale-ensure.sh holds a second copy of the locale name" || ok

# ---- T7: the bootstrap block, verbatim ----------------------------------------
BLOCK=$(sed -n '/^# >>> fallback locale/,/^# <<< fallback locale/p' "$DIR/bin/bootstrap-machine.sh")
[ -n "$BLOCK" ] && ok || bad "T7 bootstrap-machine.sh has no fallback locale block"
grep -q 'locale-ensure.sh' <<<"$BLOCK" && ok || bad "T7 block does not call locale-ensure.sh"
boot() { printf '%s\n' "$BLOCK" > "$C/block.sh"
  env PATH="$C/stub:$PATH" HARNESS="$C/h" HERE="$C/bin" LOCALE_ENSURE_GEN_FILE="$C/locale.gen" \
    LOCALE_GEN_ADDS="${LOCALE_GEN_ADDS:-}" bash -c 'set -euo pipefail; . "$1"' _ "$C/block.sh" >/dev/null 2>&1; RC=$?; }
new_case C C.utf8 POSIX
LOCALE_GEN_ADDS=en_US.utf8 boot
[ "$RC" = 0 ] && ok || bad "T7 missing rc=$RC"
grep -qx "install -y -q locales" "$C/apt.log" && ok || bad "T7 missing: apt-get: $(cat "$C/apt.log")"
[ "$(cat "$C/gen.log")" = "$LOC" ] && ok || bad "T7 missing: locale-gen: $(cat "$C/gen.log")"
new_case C C.utf8 POSIX en_US.utf8
boot
[ "$RC" = 0 ] && ok || bad "T7 present rc=$RC"
[ "$(n "$C/apt.log")" = 0 ] && [ "$(n "$C/gen.log")" = 0 ] && ok || bad "T7 present: install calls apt=$(cat "$C/apt.log") gen=$(cat "$C/gen.log")"
# a failed install does not end a set -e bootstrap
new_case C C.utf8 POSIX
boot
[ "$RC" = 0 ] && ok || bad "T7 failed install ended the bootstrap rc=$RC"

echo "bootstrap-locale.bh-11717-test: $PASS passed, $FAIL failed"
[ "$FAIL" = 0 ]
