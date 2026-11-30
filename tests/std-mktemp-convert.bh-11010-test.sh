#!/bin/bash
# tests/std-mktemp-convert.bh-11010-test.sh — BH-11010 (the rest of BH-10700):
# the files that waves 1 and 2 of #10664 changed use std_mktemp where they had a
# bare mktemp and no trap. Only bin/cli-version-check.sh qualified.
#
#   F1 a fixture script: std_mktemp, then exit 1 -> rc 1, the temp file is gone.
#   F2 the same with std_mktemp -d and a file inside -> rc 1, TMPDIR empty.
#   F3 control: a bare mktemp, then exit 1 -> the file is still there (F1 can see a leak).
#   C1 bin/cli-version-check.sh, the push stub runs `exit 3` -> rc 3, the stub
#      saw {rows:[...]}, no cli-versions.* left in TMPDIR.
#   C2 the push stub returns 0 -> rc 0 (clean one-box fleet), rows pushed, TMPDIR clean.
#   C3 TMPDIR does not exist -> no push, log "DB push skipped: no temp file", rc as C2.
#   N1 the count pipeline over the wave-1/wave-2 shell files -> 0 files.
#
# No network: curl and ssh are local stubs, jobs-client.sh is a stub.
# Each case uses its own dirs under $T. Run from anywhere; exit 0 = all pass.
. "$(dirname "$0")/lib/scratch.sh" || exit 1
set -uo pipefail
export JOBS_URL=https://jobs.invalid
DIR=$(cd "$(dirname "$0")/.." && pwd)
CHECK="$DIR/bin/cli-version-check.sh"
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); echo "ok: $1"; }
bad() { FAIL=$((FAIL+1)); echo "FAIL: $1"; }
command -v jq >/dev/null || { echo "jq missing — skipping"; exit 0; }

# --- F1-F3: fixture scripts ----------------------------------------------------
fixture() { # fixture <case> <body...> -> writes $T/<case>/fixture.sh
  local c="$1"; shift
  mkdir -p "$T/$c/tmp"
  { echo '#!/bin/bash'; echo ". \"$DIR/bin/lib/std/tmp.sh\""; printf '%s\n' "$@"; } > "$T/$c/fixture.sh"
}
fixture f1 'std_mktemp f || exit 7' "echo \"\$f\" > \"$T/f1/path\"" 'exit 1'
TMPDIR="$T/f1/tmp" bash "$T/f1/fixture.sh"; RC=$?
P=$(cat "$T/f1/path" 2>/dev/null)
[ "$RC" = 1 ] && ok "F1 rc 1" || bad "F1 rc must be 1, got $RC"
case "$P" in "$T/f1/tmp/"?*) ok "F1 path under TMPDIR" ;; *) bad "F1 path not under TMPDIR: '$P'" ;; esac
[ -n "$P" ] && [ ! -e "$P" ] && ok "F1 file removed" || bad "F1 file left: $P"
[ -z "$(ls -A "$T/f1/tmp")" ] && ok "F1 TMPDIR empty" || bad "F1 TMPDIR not empty: $(ls -A "$T/f1/tmp")"

fixture f2 'std_mktemp d -d || exit 7' 'echo x > "$d/inside"' "echo \"\$d\" > \"$T/f2/path\"" 'exit 1'
TMPDIR="$T/f2/tmp" bash "$T/f2/fixture.sh"; RC=$?
P=$(cat "$T/f2/path" 2>/dev/null)
[ "$RC" = 1 ] && ok "F2 rc 1" || bad "F2 rc must be 1, got $RC"
case "$P" in "$T/f2/tmp/"?*) ok "F2 dir under TMPDIR" ;; *) bad "F2 dir not under TMPDIR: '$P'" ;; esac
[ -z "$(ls -A "$T/f2/tmp")" ] && ok "F2 TMPDIR empty" || bad "F2 TMPDIR not empty: $(ls -A "$T/f2/tmp")"

fixture f3 'f=$(mktemp) || exit 7' "echo \"\$f\" > \"$T/f3/path\"" 'exit 1'
TMPDIR="$T/f3/tmp" bash "$T/f3/fixture.sh"; RC=$?
P=$(cat "$T/f3/path" 2>/dev/null)
[ "$RC" = 1 ] && ok "F3 rc 1" || bad "F3 rc must be 1, got $RC"
[ -n "$P" ] && [ -e "$P" ] && ok "F3 control: bare mktemp leaks" || bad "F3 control: bare mktemp file not seen: '$P'"

# --- C1-C3: the converted file through its real entry point ---------------------
# setup_case <case> <stub-rc-expr> -> a scratch harness under $T/<case>
setup_case() {
  local c="$T/$1" H="$T/$1/harness"
  mkdir -p "$H/logs" "$H/state" "$H/env" "$H/bin" "$c/fakebin" "$c/hub/cronbin" "$c/hub/loginbin" "$c/hub/shim" "$c/hub/home/.grok/bin"
  : > "$H/env/global.env"
  # The push stub: records the call, copies the body it gets, then runs the case's action.
  printf 'metric_cli_versions() { echo "$1" > "%s/called"; cp "$1" "%s/seen.json"; %s; }\n' "$c" "$c" "$2" > "$H/bin/jobs-client.sh"
  printf '#!/bin/bash\nprintf "{}\\n200\\n"\n' > "$c/fakebin/curl"; chmod +x "$c/fakebin/curl"
  local f
  for f in "$c/hub/cronbin/claude" "$c/hub/loginbin/claude"; do printf '#!/bin/bash\n[ "$1" = --version ] && echo "2.1.261 (Claude Code)"\n' > "$f"; done
  for f in "$c/hub/cronbin/codex" "$c/hub/loginbin/codex"; do printf '#!/bin/bash\n[ "$1" = --version ] && echo "codex-cli 0.155.1"\n' > "$f"; done
  printf '#!/bin/bash\n[ "$1" = --version ] && echo "grok 1.0.40 (x)"\n' > "$c/hub/home/.grok/bin/grok"
  printf '#!/bin/bash\necho "SHELL=/bin/bash"; echo "PATH=%s"\n' "$c/hub/cronbin" > "$c/hub/shim/crontab"
  chmod +x "$c"/hub/cronbin/* "$c"/hub/loginbin/* "$c/hub/home/.grok/bin/grok" "$c/hub/shim/crontab"
  : > "$c/hub/global.env"
}
run_case() { # run_case <case> <tmpdir> -> RC, OUT
  local c="$T/$1"
  OUT=$(PATH="$c/hub/shim:$c/fakebin:$PATH" TMPDIR="$2" \
        HARNESS="$c/harness" HARNESS_CHECKOUT="$DIR" HARNESS_ALERTS="$c/harness/logs/ALERTS.log" \
        CLI_CHECK_BOXES=local CLI_CHECK_SSH=/bin/false \
        CLI_CHECK_ENV_FILE="$c/hub/global.env" CLI_CHECK_LOGIN_PATH="$c/hub/loginbin:$c/hub/cronbin" \
        CLI_CHECK_HOME="$c/hub/home" "$CHECK" 2>&1); RC=$?
}
rows_seen() { jq -e '.rows | length >= 1' "$1" >/dev/null 2>&1; }
no_left() { [ -z "$(find "$1" -maxdepth 1 -name 'cli-versions.*' 2>/dev/null)" ]; }

setup_case c1 'exit 3'; mkdir -p "$T/c1/tmp"; run_case c1 "$T/c1/tmp"
[ "$RC" = 3 ] && ok "C1 rc 3 kept through the EXIT trap" || bad "C1 rc must be 3, got $RC: $OUT"
rows_seen "$T/c1/seen.json" && ok "C1 push saw rows" || bad "C1 push did not see {rows:[...]}: $(cat "$T/c1/seen.json" 2>&1)"
no_left "$T/c1/tmp" && ok "C1 no cli-versions.* left" || bad "C1 temp file left: $(ls -A "$T/c1/tmp")"

setup_case c2 'return 0'; mkdir -p "$T/c2/tmp"; run_case c2 "$T/c2/tmp"; C2RC=$RC
[ "$RC" = 0 ] && ok "C2 rc 0 on a clean fleet" || bad "C2 rc must be 0, got $RC: $OUT"
rows_seen "$T/c2/seen.json" && ok "C2 push saw rows" || bad "C2 push did not see rows"
no_left "$T/c2/tmp" && ok "C2 no cli-versions.* left" || bad "C2 temp file left: $(ls -A "$T/c2/tmp")"

setup_case c3 'return 0'; run_case c3 "$T/c3/missing"
[ ! -e "$T/c3/called" ] && ok "C3 no push on a failed mktemp" || bad "C3 push called with a failed mktemp"
grep -q 'DB push skipped: no temp file' "$T/c3/harness/logs/cli-version-check.log" 2>/dev/null \
  && ok "C3 skip line logged" || bad "C3 skip line missing: $(tail -3 "$T/c3/harness/logs/cli-version-check.log" 2>&1)"
[ "$RC" = "$C2RC" ] && ok "C3 rc same as C2" || bad "C3 rc $RC differs from C2 $C2RC"

# --- N1: the count pipeline over the wave-1/wave-2 shell files -------------------
WAVE_FILES="bin/cli-version-check.sh bin/box-ssh-probe.sh bin/console-preview-deploy.sh bin/gh-ledger-push.sh
bin/grok-envelope-probe.sh bin/pool-tick-summary.sh bin/hub-move.sh tests/lib/scratch.sh bin/cli-update.sh
bin/context-gate.sh bin/fetch-artifact.sh bin/fly-trial-kill.sh bin/remote-results-retention.sh"
# hub-move.sh is out of scope (its own EXIT trap, see the BH-11010 note); it has
# the word trap, so the pipeline drops it anyway.
LEFT=$(cd "$DIR" && grep -l -w mktemp $WAVE_FILES | xargs -r grep -L -w trap | xargs -r grep -L std_mktemp)
[ -z "$LEFT" ] && ok "N1 0 wave files with mktemp, no trap, no std_mktemp" || bad "N1 left: $LEFT"

echo "std-mktemp-convert: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
