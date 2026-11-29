#!/bin/bash
# tests/cli-update-test.sh — bin/cli-update.sh brings claude/codex to latest
# whatever way they are installed, and its exit code means exactly one thing.
#
# DRIVEN, NOT GREPPED. Every claim here is about behaviour under a specific
# install shape the fleet has actually had, and a grep passes on a version that
# gets each of them wrong:
#   1. npm-only (the hub): npm updates, PATH sees the new version, a CSV row and
#      a DB push carry before/after, no secret reaches stdout/log/CSV.
#   2. a second run is a no-op with ok=1.
#   3. native + npm on one box (project-9's claude): the native launcher gets
#      `install latest`, the npm link in cron's PATH is repointed at the newer
#      native install (old link backed up), and `command -v` agrees afterwards.
#   4. EEXIST (project-9's codex: a hand-made link in npm's bin dir): retried
#      with --force ONCE, the legacy-prefix link relinked to the new install.
#   5. a network failure is NOT retried with --force and is not fatal.
#   6. WORSE afterwards -> exit 1; MISSING afterwards -> exit 1.
#   7. worker down -> the update still runs, exit 0, CSV row written.
#   8. BH-10264 full disk (F1-F4) and the staged install + swap (S1-S4), the
#      section at the end.
# Run from anywhere: tests/cli-update-test.sh   (exit 0 = all pass)
set -uo pipefail
. "$(dirname "$0")/lib/scratch.sh" || exit 1
DIR=$(cd "$(dirname "$0")/.." && pwd)
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); }
bad() { FAIL=$((FAIL+1)); echo "FAIL: $1"; }
command -v jq >/dev/null || { echo "jq missing — skipping"; exit 0; }
BASE="$T"
SECRET="test-secret-DO-NOT-LEAK-9f3a"
# coreutils for the runs, WITHOUT the machine's own claude/codex/npm/curl: the
# hub runs this test with a real claude in /usr/bin, and "missing" must mean
# missing. Built once, shared by every scratch box.
mkdir -p "$BASE/sysbin"
for f in /usr/bin/* /bin/*; do
  n=$(basename "$f"); case "$n" in claude|codex|npm|curl) continue ;; esac
  [ -e "$BASE/sysbin/$n" ] || ln -s "$f" "$BASE/sysbin/$n" 2>/dev/null
done

# --- a scratch box ----------------------------------------------------------
# $T/usr        npm's global prefix (lib/node_modules, bin/) = cron's PATH dir
# $T/usr/local  the legacy prefix + the login PATH dir
# $T/home       HOME, for the native launcher at .local/bin/claude
new_box() {
  local T; T=$(mktemp -d "$BASE/box-XXXXXX")
  mkdir -p "$T/harness/logs" "$T/harness/state" "$T/harness/env" "$T/harness/bin" "$T/harness/flags" \
           "$T/usr/bin" "$T/usr/lib/node_modules" "$T/usr/local/bin" "$T/usr/local/lib/node_modules" \
           "$T/home/.local/bin" "$T/home/.local/share/claude/versions" "$T/fakebin"
  ln -s "$BASE/sysbin" "$T/sysbin"
  cp "$DIR/bin/jobs-client.sh" "$T/harness/bin/jobs-client.sh"
  mkdir -p "$T/harness/bin/lib/jobs" && cp "$DIR"/bin/lib/jobs/*.sh "$T/harness/bin/lib/jobs/"
  echo "HARNESS_SECRET=$SECRET" > "$T/harness/env/global.env"
  echo "testbox" > "$T/harness/state/box-id"
  # fake npm: records calls; installs by writing the package's VERSION and its
  # bin link into the prefix it is told (--prefix, else NPM_PREFIX), per
  # NPM_MODE_<cli>. BH-10264: cli-update installs into a stage prefix first.
  cat > "$T/fakebin/npm" <<'NPM'
#!/bin/bash
echo "$*" >> "$NPM_CALLS"
[ "$1" = prefix ] && { echo "$NPM_PREFIX"; exit 0; }
FORCE=0; PKG=""; P=""; PV=""
for a in "$@"; do [ "$PV" = --prefix ] && P="$a"; PV="$a"; case "$a" in --force) FORCE=1 ;; @*) PKG="${a%@latest}" ;; esac; done
case "$PKG" in *claude-code) CLI=claude; ENTRY=claude.exe ;; *codex) CLI=codex; ENTRY=codex.js ;; *) exit 1 ;; esac
MODE_VAR="NPM_MODE_$CLI"; MODE="${!MODE_VAR:-ok}"
LATEST_VAR="NPM_LATEST_$CLI"; LATEST="${!LATEST_VAR:-9.9.9}"
case "$MODE" in
  down) echo "npm ERR! code ENOTFOUND"; echo "npm ERR! network request to https://registry.npmjs.org failed"; exit 1 ;;
  eexist) if [ "$FORCE" = 0 ]; then echo "npm ERR! code EEXIST"; echo "npm ERR! path $NPM_PREFIX/bin/$CLI"; echo "npm ERR! EEXIST: file already exists"; exit 1; fi ;;
  downgrade) LATEST="0.0.1" ;;
esac
D="${P:-$NPM_PREFIX}/lib/node_modules/$PKG"; mkdir -p "$D/bin" "${P:-$NPM_PREFIX}/bin"
printf '#!/bin/bash\ncase "$1" in --version) echo "$(cat "$(dirname "$(readlink -f "$0")")/../VERSION") (fake $CLI)";; esac\n' > "$D/bin/$ENTRY"
chmod +x "$D/bin/$ENTRY"; echo "$LATEST" > "$D/VERSION"
ln -sfn "$D/bin/$ENTRY" "${P:-$NPM_PREFIX}/bin/$CLI"
echo "changed 1 package"
NPM
  chmod +x "$T/fakebin/npm"
  cat > "$T/fakebin/curl" <<'CURL'
#!/bin/bash
URL="${!#}"; BODY=""; METHOD=GET
while [ $# -gt 0 ]; do
  case "$1" in -X) METHOD="$2"; shift 2;; --data-binary) BODY="$2"; shift 2;; *) shift;; esac
done
case "$BODY" in @*) BODY=$(cat "${BODY#@}") ;; esac
[ -n "${REQ_SINK:-}" ] && printf '%s %s %s\n' "$METHOD" "$URL" "$BODY" >> "$REQ_SINK"
case "${CURL_MODE:-ok}" in down) exit 7 ;; esac
printf '{"accepted":1,"inserted":1}\n200\n'
CURL
  chmod +x "$T/fakebin/curl"
  echo "$T"
}
# npm_pkg <box> <cli> <version> [prefix]  — an installed npm package + bin link
npm_pkg() {
  local T="$1" cli="$2" v="$3" P="${4:-$1/usr}" pkg entry
  case "$cli" in claude) pkg="@anthropic-ai/claude-code"; entry=claude.exe ;; codex) pkg="@openai/codex"; entry=codex.js ;; esac
  mkdir -p "$P/lib/node_modules/$pkg/bin" "$P/bin"
  printf '#!/bin/bash\ncase "$1" in --version) echo "$(cat "$(dirname "$(readlink -f "$0")")/../VERSION") (fake %s)";; esac\n' "$cli" > "$P/lib/node_modules/$pkg/bin/$entry"
  chmod +x "$P/lib/node_modules/$pkg/bin/$entry"; echo "$v" > "$P/lib/node_modules/$pkg/VERSION"
  ln -sfn "$P/lib/node_modules/$pkg/bin/$entry" "$P/bin/$cli"
}
# native_claude <box> <version> — the native launcher shape: ~/.local/bin/claude
# -> ~/.local/share/claude/versions/<v>; `install latest` adds NATIVE_LATEST.
native_claude() {
  local T="$1" v="$2" VD="$1/home/.local/share/claude/versions"
  cat > "$VD/$v" <<'NAT'
#!/bin/bash
ME=$(readlink -f "$0"); VD=$(dirname "$ME")
case "$1" in
  --version) echo "$(basename "$ME") (Claude Code)" ;;
  install) echo "install $2" >> "$NATIVE_CALLS"
           cp "$ME" "$VD/$NATIVE_LATEST"; ln -sfn "$VD/$NATIVE_LATEST" "$VD/../../../bin/claude"; echo "installed $NATIVE_LATEST" ;;
esac
NAT
  chmod +x "$VD/$v"; ln -sfn "$VD/$v" "$T/home/.local/bin/claude"
}
# run <box> [env...] -> OUT, RC; PATH = cron's view ($T/usr/bin) + shims only
run() {
  local T="$1"; shift
  # The seven cases below are claude/codex INSTALL SHAPES built around a fake
  # npm; grok is a native install with no npm package at all and its own suite
  # (tests/cli-update.bh-1494-test.sh). Without this pin every case would also
  # run grok's installer, which does not exist on this scratch box.
  OUT=$(env -i PATH="$T/usr/bin:$T/fakebin:$T/sysbin" HOME="$T/home" "$@" \
        CLI_UPDATE_CLIS="claude codex" \
        HARNESS="$T/harness" CLI_UPDATE_HOME="$T/home" CLI_UPDATE_NPM_PREFIX="$T/usr" \
        CLI_UPDATE_NPM_PREFIXES="$T/usr $T/usr/local" CLI_UPDATE_LINK_DIRS="$T/usr/local/bin $T/usr/bin" \
        NPM_PREFIX="$T/usr" NPM_CALLS="$T/npm.calls" NATIVE_CALLS="$T/native.calls" REQ_SINK="$T/req.log" \
        bash "$DIR/bin/cli-update.sh" 2>"$T/stderr"); RC=$?
}
no_leak() { # no_leak <box> <label>
  local T="$1"
  if grep -rq "$SECRET" "$T/harness/logs" "$T/stderr" 2>/dev/null || grep -q "$SECRET" <<<"$OUT"; then
    bad "$2: the secret leaked into stdout/log/CSV"
  else ok; fi
}

# ===========================================================================
# 1. npm-only (the hub's shape)
# ===========================================================================
T=$(new_box); npm_pkg "$T" claude 1.0.0; npm_pkg "$T" codex 0.150.1
run "$T" NPM_LATEST_claude=1.0.1 NPM_LATEST_codex=0.153.4
[ "$RC" = 0 ] && ok || bad "1: npm-only run rc=$RC ($OUT)"
grep -q '^claude 1.0.0 -> 1.0.1 method=npm ok=1' <<<"$OUT" && ok || bad "1: claude stdout line: $OUT"
grep -q '^codex 0.150.1 -> 0.153.4 method=npm ok=1' <<<"$OUT" && ok || bad "1: codex stdout line: $OUT"
CSV="$T/harness/logs/cli-versions.csv"
[ "$(head -1 "$CSV")" = "at,box,cli,version_before,version_after,method,ok,path,note" ] && ok || bad "1: CSV header: $(head -1 "$CSV")"
grep -q ',testbox,claude,1.0.0,1.0.1,npm,1,' "$CSV" && ok || bad "1: CSV claude row missing: $(cat "$CSV")"
[ "$(grep -c 'POST .*/api/metrics/cli-versions' "$T/req.log")" = 2 ] && ok || bad "1: expected 2 DB pushes: $(cat "$T/req.log")"
grep 'cli-versions' "$T/req.log" | head -1 | sed 's/^POST [^ ]* //' \
  | jq -e '.rows[0] | .box=="testbox" and .cli=="claude" and .version_before=="1.0.0" and .version_after=="1.0.1" and .method=="npm" and .ok=="1" and .source=="update"' >/dev/null \
  && ok || bad "1: DB row shape: $(head -1 "$T/req.log")"
grep -q 'Bearer' "$T/req.log" && bad "1: request log carries the bearer (curl stub should not see it in body)" || ok
no_leak "$T" "1"
[ "$(grep -c '@anthropic-ai/claude-code@latest' "$T/npm.calls")" = 1 ] && ok || bad "1: npm called $(cat "$T/npm.calls")"
grep -q -- '--force' "$T/npm.calls" && bad "1: --force used without an EEXIST" || ok

# 2. second run: nothing moves, still ok
run "$T" NPM_LATEST_claude=1.0.1 NPM_LATEST_codex=0.153.4
[ "$RC" = 0 ] && grep -q '^claude 1.0.1 -> 1.0.1 method=npm ok=1' <<<"$OUT" && ok || bad "2: idempotent run rc=$RC: $OUT"
grep -q 'relink' <<<"$OUT" && bad "2: a no-op run relinked something: $OUT" || ok

# ===========================================================================
# 3. native + npm on one box (project-9's claude, 2026-09-02..05)
#    login PATH:  /usr/local/bin/claude -> ~/.local/bin/claude (native 2.1.258)
#    cron PATH:   /usr/bin/claude -> npm 2.1.261
# ===========================================================================
T=$(new_box); npm_pkg "$T" claude 2.1.261; native_claude "$T" 2.1.258
ln -sfn "$T/home/.local/bin/claude" "$T/usr/local/bin/claude"
npm_pkg "$T" codex 0.153.4
run "$T" NPM_LATEST_claude=2.1.261 NPM_LATEST_codex=0.153.4 NATIVE_LATEST=2.1.262
[ "$RC" = 0 ] && ok || bad "3: rc=$RC ($OUT)"
grep -q 'install latest' "$T/native.calls" 2>/dev/null && ok || bad "3: native launcher never got 'install latest'"
[ "$(readlink -f "$T/home/.local/bin/claude")" = "$T/home/.local/share/claude/versions/2.1.262" ] && ok || bad "3: native not updated"
grep -q '^claude 2.1.261 -> 2.1.262 method=native+npm ok=1' <<<"$OUT" && ok || bad "3: stdout: $OUT"
# cron's link now follows the native launcher (so future native updates flow), old link backed up
[ "$(readlink "$T/usr/bin/claude")" = "$T/home/.local/bin/claude" ] && ok || bad "3: /usr/bin/claude not repointed: $(readlink "$T/usr/bin/claude")"
ls "$T/usr/bin"/claude.bak-* >/dev/null 2>&1 && ok || bad "3: no backup of the old /usr/bin/claude link"
grep -q 'relinked' <<<"$OUT" && ok || bad "3: relink not reported: $OUT"
# the login-view link was already on the native launcher: untouched
[ "$(readlink "$T/usr/local/bin/claude")" = "$T/home/.local/bin/claude" ] && ok || bad "3: /usr/local/bin/claude changed"
ls "$T/usr/local/bin"/claude.bak-* >/dev/null 2>&1 && bad "3: a link that was already right was backed up" || ok

# ===========================================================================
# 4. EEXIST (project-9's codex): package under the legacy /usr/local prefix,
#    hand-made /usr/bin/codex -> /usr/local/bin/codex in npm's own bin dir.
# ===========================================================================
T=$(new_box); npm_pkg "$T" claude 1.0.1; npm_pkg "$T" codex 0.150.1 "$T/usr/local"
ln -sfn "$T/usr/local/bin/codex" "$T/usr/bin/codex"
run "$T" NPM_LATEST_claude=1.0.1 NPM_LATEST_codex=0.153.4 NPM_MODE_codex=eexist
[ "$RC" = 0 ] && ok || bad "4: rc=$RC ($OUT)"
[ "$(grep -c 'codex@latest' "$T/npm.calls")" = 2 ] && ok || bad "4: expected exactly one retry: $(cat "$T/npm.calls")"
grep 'codex@latest' "$T/npm.calls" | tail -1 | grep -q -- '--force' && ok || bad "4: retry was not --force"
grep -q -- '--force' <<<"$(grep 'codex@latest' "$T/npm.calls" | head -1)" && bad "4: first attempt already forced" || ok
grep -q '^codex 0.150.1 -> 0.153.4 method=npm ok=1' <<<"$OUT" && ok || bad "4: stdout: $OUT"
grep -q 'npm-forced' <<<"$OUT" && ok || bad "4: forced retry not in the note: $OUT"
# the legacy login-PATH link followed the new install too
[ "$(readlink -f "$T/usr/local/bin/codex")" = "$T/usr/lib/node_modules/@openai/codex/bin/codex.js" ] && ok || bad "4: legacy /usr/local/bin/codex still -> $(readlink -f "$T/usr/local/bin/codex")"
grep -q "relinked $T/usr/local/bin/codex" "$T/harness/logs/cli-update.log" && ok || bad "4: relink of the legacy link not logged"
no_leak "$T" "4"

# ===========================================================================
# 5. a network failure: no --force, not fatal, old binary kept
# ===========================================================================
T=$(new_box); npm_pkg "$T" claude 1.0.0; npm_pkg "$T" codex 0.150.1
run "$T" NPM_MODE_claude=down NPM_LATEST_codex=0.153.4
[ "$RC" = 0 ] && ok || bad "5: a failed update with the old binary intact must not fail the tick (rc=$RC)"
grep -q '^claude 1.0.0 -> 1.0.0 method=npm ok=1.*npm-failed' <<<"$OUT" && ok || bad "5: stdout: $OUT"
grep -q -- '--force' "$T/npm.calls" && bad "5: --force after a network error" || ok
grep -q 'npm update FAILED' "$T/harness/logs/cli-update.log" && ok || bad "5: failure not logged"

# ===========================================================================
# 6. WORSE -> exit 1; MISSING -> exit 1
# ===========================================================================
T=$(new_box); npm_pkg "$T" claude 1.0.0; npm_pkg "$T" codex 0.150.1
run "$T" NPM_MODE_claude=downgrade NPM_LATEST_codex=0.153.4
[ "$RC" = 1 ] && ok || bad "6a: a downgrade must exit 1 (rc=$RC): $OUT"
grep -q '^claude 1.0.0 -> 0.0.1 method=npm ok=0' <<<"$OUT" && ok || bad "6a: stdout: $OUT"
grep -q '^codex 0.150.1 -> 0.153.4 method=npm ok=1' <<<"$OUT" && ok || bad "6a: the other CLI still updated: $OUT"
grep -q ',claude,1.0.0,0.0.1,npm,0,' "$T/harness/logs/cli-versions.csv" && ok || bad "6a: CSV ok=0 row missing"
T=$(new_box)   # nothing installed at all, npm down: bootstrap attempted, still missing
run "$T" NPM_MODE_claude=down NPM_MODE_codex=down
[ "$RC" = 1 ] && ok || bad "6b: missing CLIs must exit 1 (rc=$RC): $OUT"
grep -q '^claude missing -> missing method=npm ok=0' <<<"$OUT" && ok || bad "6b: stdout: $OUT"
grep -q 'bootstrapping through npm' "$T/harness/logs/cli-update.log" && ok || bad "6b: bootstrap path not taken"

# ===========================================================================
# 7. worker down: the update is not the DB's hostage
# ===========================================================================
T=$(new_box); npm_pkg "$T" claude 1.0.0; npm_pkg "$T" codex 0.150.1
run "$T" NPM_LATEST_claude=1.0.1 NPM_LATEST_codex=0.153.4 CURL_MODE=down
[ "$RC" = 0 ] && grep -q '^claude 1.0.0 -> 1.0.1 method=npm ok=1' <<<"$OUT" && ok || bad "7: rc=$RC: $OUT"
grep -q ',claude,1.0.0,1.0.1,npm,1,' "$T/harness/logs/cli-versions.csv" && ok || bad "7: CSV row missing with the worker down"
grep -q 'DB push skipped/failed' "$T/harness/logs/cli-update.log" && ok || bad "7: worker outage not logged"

# --- the shared version lib, the matrix the plan asked for ---------------------
# shellcheck source=bin/lib/cli-version.sh
. "$DIR/bin/lib/cli-version.sh"
cli_version_ge 2.1.259 2.1.250 && ok || bad "lib: 2.1.259 >= 2.1.250"
cli_version_ge 2.10.0 2.9.9   && ok || bad "lib: 2.10.0 >= 2.9.9"
cli_version_ge 3.0 2.99.99    && ok || bad "lib: 3.0 >= 2.99.99"
cli_version_ge 2.1 2.1.0      && ok || bad "lib: 2.1 == 2.1.0"
cli_version_ge 2.1.250 2.1.251 && bad "lib: 2.1.250 >= 2.1.251 must fail" || ok
cli_version_ge missing 1.0     && bad "lib: missing must compare older" || ok
cli_version_gt 2.1.261 2.1.261 && bad "lib: equal is not gt" || ok
[ "$(cli_version_parse 'codex-cli 0.153.4')" = 0.153.4 ] && ok || bad "lib: parse codex"
[ "$(cli_version_parse '2.1.261 (Claude Code)')" = 2.1.261 ] && ok || bad "lib: parse claude"
[ "$(cli_min_for_model "$DIR/catalog/cli-min-versions.json" claude-fable-5-1)" = "claude 2.1.251" ] && ok || bad "lib: catalog floor for fable"
cli_min_for_model "$DIR/catalog/cli-min-versions.json" no-such-model >/dev/null && bad "lib: unknown model must yield nothing" || ok


# ===========================================================================
# BH-10264: on a full disk cli-update never replaces a working CLI with a
# partial install. Folded in from the BH-10264 full-disk suite
# (one suite for bin/cli-update.sh keeps the test-impact selection small).
# The incident (project-3-2, 2026-11-26): the root disk was at 100%. cli-update ran
# `npm install -g` straight into the live prefix; /usr/bin/claude became a
# 500-byte stub (rc=126) and codex lost @openai/codex-linux-x64.
#   F1  free 0 MB, min 3072: rc 0, npm never called, claude still 1.0.0, note
#       refused-low-disk;
#   F2  free exactly 3072 MB: the install runs;
#   F3  knob "abc": read as 3072, with a log line;
#   F4  no knob on a scratch box: the gate is off; the prod default 3072 is the
#       knob fragment's default;
#   S1  normal update: npm gets --prefix <prefix>/lib/.cli-update-stage-claude-*,
#       live is 1.0.1 after, no stage or .prev-* dir is left;
#   S2  the staged install is a 500-byte stub (rc 126) / codex has no native
#       module: the live CLI keeps its version, note stage-no-version, rc 0;
#   S3  the staged bin answers but the live one does not after the swap: the
#       old dir is moved back, note swap-rolled-back;
#   S4  TERM between the two renames: the EXIT trap puts the old dir back.
# Its own fd_* box helpers: a smaller box and an npm fake with the stub,
# nomodule, slow and break-live modes. $BASE/sysbin is the one built above.
# ===========================================================================
# A scratch box: $T/usr = npm's global prefix, $T/home = HOME.
fd_new_box() {
  local T; T=$(mktemp -d "$BASE/box-XXXXXX")
  mkdir -p "$T/harness/logs" "$T/harness/state" "$T/harness/env" "$T/usr/bin" "$T/usr/lib/node_modules" \
           "$T/home/.local/bin" "$T/fakebin"
  : > "$T/harness/env/global.env"; echo testbox > "$T/harness/state/box-id"; : > "$T/npm.calls"
  # fake npm, honors --prefix like the real one. Modes per NPM_MODE_<cli>:
  #   ok        a working package whose bin answers --version (with relative
  #             bin links, as npm writes them);
  #   stub      npm says success, but the bin is 500 bytes of zeros (rc 126);
  #   nomodule  npm says success, the bin dies "Cannot find module", rc 1;
  #   down      npm fails (network);
  #   slow      as ok, after NPM_SLOW_S seconds.
  # An ok bin that does NOT run from a stage dir exits 1 when
  # CLI_UPDATE_TEST_BREAK_LIVE=1: the post-swap check must fail.
  cat > "$T/fakebin/npm" <<'NPM'
#!/bin/bash
echo "$*" >> "$NPM_CALLS"
[ "$1" = prefix ] && { echo "$NPM_PREFIX"; exit 0; }
PKG=""; P=""; PV=""
for a in "$@"; do [ "$PV" = --prefix ] && P="$a"; PV="$a"; case "$a" in @*) PKG="${a%@*}" ;; esac; done
PFX="${P:-$NPM_PREFIX}"
case "$PKG" in *claude-code) CLI=claude; ENTRY=cli.js ;; *codex) CLI=codex; ENTRY=codex.js ;; *) exit 1 ;; esac
MODE_VAR="NPM_MODE_$CLI"; MODE="${!MODE_VAR:-ok}"
LATEST_VAR="NPM_LATEST_$CLI"; LATEST="${!LATEST_VAR:-9.9.9}"
[ "$MODE" = down ] && { echo "npm ERR! code ENOTFOUND"; exit 1; }
[ "$MODE" = slow ] && sleep "${NPM_SLOW_S:-1}"
D="$PFX/lib/node_modules/$PKG"; mkdir -p "$D/bin" "$PFX/bin"
case "$MODE" in
  stub) head -c 500 /dev/zero > "$D/bin/$ENTRY" ;;
  nomodule) printf '#!/bin/bash\necho "Error: Cannot find module '"'"'@openai/codex-linux-x64'"'"'" >&2\nexit 1\n' > "$D/bin/$ENTRY" ;;
  *) cat > "$D/bin/$ENTRY" <<'BIN'
#!/bin/bash
ME=$(readlink -f "$0")
case "$ME" in *.cli-update-stage-*) ;; *) [ "${CLI_UPDATE_TEST_BREAK_LIVE:-}" = 1 ] && exit 1 ;; esac
case "$1" in --version) echo "$(cat "$(dirname "$ME")/../VERSION") (fake)";; esac
BIN
  ;;
esac
chmod +x "$D/bin/$ENTRY"; echo "$LATEST" > "$D/VERSION"
ln -sfn "../lib/node_modules/$PKG/bin/$ENTRY" "$PFX/bin/$CLI"
echo "added 1 package"
NPM
  chmod +x "$T/fakebin/npm"
  echo "$T"
}
# fd_npm_pkg <box> <cli> <version> — an installed, working npm package + bin link
fd_npm_pkg() {
  local T="$1" cli="$2" v="$3" P="$1/usr" pkg entry
  case "$cli" in claude) pkg="@anthropic-ai/claude-code"; entry=cli.js ;; codex) pkg="@openai/codex"; entry=codex.js ;; esac
  mkdir -p "$P/lib/node_modules/$pkg/bin" "$P/bin"
  printf '#!/bin/bash\ncase "$1" in --version) echo "$(cat "$(dirname "$(readlink -f "$0")")/../VERSION") (fake)";; esac\n' > "$P/lib/node_modules/$pkg/bin/$entry"
  chmod +x "$P/lib/node_modules/$pkg/bin/$entry"; echo "$v" > "$P/lib/node_modules/$pkg/VERSION"
  echo "keep-me" > "$P/lib/node_modules/$pkg/OLD-MARKER"
  ln -sfn "$P/lib/node_modules/$pkg/bin/$entry" "$P/bin/$cli"
}
fd_run() { # run <box> [env...] -> OUT, RC
  local T="$1"; shift
  OUT=$(env -i PATH="$T/usr/bin:$T/fakebin:$BASE/sysbin" HOME="$T/home" \
        CLI_UPDATE_CLIS="claude codex" HARNESS="$T/harness" CLI_UPDATE_HOME="$T/home" \
        CLI_UPDATE_NPM_PREFIX="$T/usr" CLI_UPDATE_NPM_PREFIXES="$T/usr" CLI_UPDATE_LINK_DIRS="$T/usr/bin" \
        NPM_PREFIX="$T/usr" NPM_CALLS="$T/npm.calls" "$@" \
        bash "$DIR/bin/cli-update.sh" 2>"$T/stderr"); RC=$?
}
fd_live_v() { "$1/usr/bin/$2" --version 2>/dev/null | head -1 | grep -oE '[0-9]+(\.[0-9]+)+'; }
fd_leftovers() { find "$1/usr/lib" -maxdepth 3 \( -name '.cli-update-stage-*' -o -name '.*.prev-*' \) 2>/dev/null; }

# ── F1: free 0 MB -> refuse, keep everything ─────────────────────────────────
T=$(fd_new_box); fd_npm_pkg "$T" claude 1.0.0; fd_npm_pkg "$T" codex 0.150.1
fd_run "$T" CLI_UPDATE_FREE_KB=0 CLI_UPDATE_MIN_FREE_MB=3072 NPM_LATEST_claude=1.0.1
[ "$RC" = 0 ] && ok || bad "F1 rc=$RC ($OUT)"
grep -q install "$T/npm.calls" && bad "F1 npm install ran on a full disk: $(cat "$T/npm.calls")" || ok
[ "$(fd_live_v "$T" claude)" = 1.0.0 ] && ok || bad "F1 claude must still answer 1.0.0 (got $(fd_live_v "$T" claude))"
grep -q '^claude 1.0.0 -> 1.0.0 method=none ok=1 .*note=refused-low-disk free=0MB min=3072MB' <<<"$OUT" && ok || bad "F1 stdout: $OUT"
grep -q '^codex 0.150.1 -> 0.150.1 method=none ok=1 .*note=refused-low-disk' <<<"$OUT" && ok || bad "F1 codex stdout: $OUT"
grep -q ',claude,1.0.0,1.0.0,none,1,.*refused-low-disk free=0MB min=3072MB$' "$T/harness/logs/cli-versions.csv" && ok || bad "F1 CSV row: $(tail -2 "$T/harness/logs/cli-versions.csv")"
[ -z "$(fd_leftovers "$T")" ] && ok || bad "F1 a refusal never creates a stage: $(fd_leftovers "$T")"
# 2900 MB is still below 3072
T=$(fd_new_box); fd_npm_pkg "$T" claude 1.0.0
fd_run "$T" CLI_UPDATE_CLIS=claude CLI_UPDATE_FREE_KB=$((2900 * 1024)) CLI_UPDATE_MIN_FREE_MB=3072 NPM_LATEST_claude=1.0.1
grep -q 'note=refused-low-disk free=2900MB min=3072MB' <<<"$OUT" && [ "$(fd_live_v "$T" claude)" = 1.0.0 ] && ok || bad "F1 2900 MB refuses: $OUT"
# MISSING stays an honest rc 1 under a refusal
T=$(fd_new_box)
fd_run "$T" CLI_UPDATE_CLIS=claude CLI_UPDATE_FREE_KB=0 CLI_UPDATE_MIN_FREE_MB=3072
[ "$RC" = 1 ] && grep -q '^claude missing -> missing method=none ok=0' <<<"$OUT" && ok || bad "F1 refused + missing = rc 1 (rc=$RC $OUT)"

# ── F2: exactly the minimum is enough ────────────────────────────────────────
T=$(fd_new_box); fd_npm_pkg "$T" claude 1.0.0
fd_run "$T" CLI_UPDATE_CLIS=claude CLI_UPDATE_FREE_KB=$((3072 * 1024)) CLI_UPDATE_MIN_FREE_MB=3072 NPM_LATEST_claude=1.0.1
grep -q '^claude 1.0.0 -> 1.0.1 method=npm ok=1' <<<"$OUT" && ok || bad "F2 free == min must install: $OUT"
T=$(fd_new_box); fd_npm_pkg "$T" claude 1.0.0
fd_run "$T" CLI_UPDATE_CLIS=claude CLI_UPDATE_FREE_KB=$((3073 * 1024)) CLI_UPDATE_MIN_FREE_MB=3072 NPM_LATEST_claude=1.0.1
grep -q '^claude 1.0.0 -> 1.0.1 method=npm ok=1' <<<"$OUT" && ok || bad "F2 free 3073 must install: $OUT"

# ── F3: a bad knob is 3072, logged ───────────────────────────────────────────
T=$(fd_new_box); fd_npm_pkg "$T" claude 1.0.0
fd_run "$T" CLI_UPDATE_CLIS=claude CLI_UPDATE_FREE_KB=$((3000 * 1024)) CLI_UPDATE_MIN_FREE_MB=abc NPM_LATEST_claude=1.0.1
grep -q 'note=refused-low-disk free=3000MB min=3072MB' <<<"$OUT" && ok || bad "F3 knob abc reads as 3072: $OUT"
grep -q "CLI_UPDATE_MIN_FREE_MB is not a whole number (abc)" "$T/harness/logs/cli-update.log" && ok || bad "F3 log line for the bad knob"
# knob 0 = off
T=$(fd_new_box); fd_npm_pkg "$T" claude 1.0.0
fd_run "$T" CLI_UPDATE_CLIS=claude CLI_UPDATE_FREE_KB=0 CLI_UPDATE_MIN_FREE_MB=0 NPM_LATEST_claude=1.0.1
grep -q '^claude 1.0.0 -> 1.0.1 method=npm ok=1' <<<"$OUT" && ok || bad "F3 knob 0 turns the gate off: $OUT"

# ── F4: scratch-box default is off; the prod default is the fragment's ───────
T=$(fd_new_box); fd_npm_pkg "$T" claude 1.0.0
fd_run "$T" CLI_UPDATE_CLIS=claude CLI_UPDATE_FREE_KB=0 NPM_LATEST_claude=1.0.1
grep -q '^claude 1.0.0 -> 1.0.1 method=npm ok=1' <<<"$OUT" && ok || bad "F4 no knob on a scratch box: gate off: $OUT"
FR="$DIR/catalog/lanes.d/update-runners.knobs.d/CLI_UPDATE_MIN_FREE_MB.json"
[ "$(jq -r .default "$FR" 2>/dev/null)" = 3072 ] && grep -q 'CLI_UPDATE_MIN_FREE_MB:-3072' "$DIR/bin/cli-update.sh" && ok \
  || bad "F4 the prod fallback 3072 matches the knob fragment default"

# ── S1: staged install, then the swap ────────────────────────────────────────
T=$(fd_new_box); fd_npm_pkg "$T" claude 1.0.0; fd_npm_pkg "$T" codex 0.150.1
fd_run "$T" NPM_LATEST_claude=1.0.1 NPM_LATEST_codex=0.153.4
[ "$RC" = 0 ] && ok || bad "S1 rc=$RC ($OUT)"
grep -q "install -g --prefix $T/usr/lib/.cli-update-stage-claude-[0-9]* @anthropic-ai/claude-code@latest" "$T/npm.calls" && ok \
  || bad "S1 npm must install into the stage prefix: $(cat "$T/npm.calls")"
grep -q "install -g @anthropic" "$T/npm.calls" && bad "S1 npm wrote straight into the live prefix" || ok
[ "$(fd_live_v "$T" claude)" = 1.0.1 ] && [ "$(fd_live_v "$T" codex)" = 0.153.4 ] && ok || bad "S1 live after: claude $(fd_live_v "$T" claude) codex $(fd_live_v "$T" codex)"
grep -q '^claude 1.0.0 -> 1.0.1 method=npm ok=1' <<<"$OUT" && ok || bad "S1 stdout: $OUT"
[ -z "$(fd_leftovers "$T")" ] && ok || bad "S1 no stage or aside dir left: $(fd_leftovers "$T")"
[ -e "$T/usr/lib/node_modules/@anthropic-ai/claude-code/OLD-MARKER" ] && bad "S1 the live dir must be the NEW package" || ok
case "$(readlink -f "$T/usr/bin/claude")" in "$T/usr/lib/node_modules/@anthropic-ai/claude-code/"*) ok ;; *) bad "S1 the live bin link must point into the live dir: $(readlink -f "$T/usr/bin/claude")" ;; esac

# ── S2: a partial install is never swapped in ────────────────────────────────
T=$(fd_new_box); fd_npm_pkg "$T" claude 1.0.0
fd_run "$T" CLI_UPDATE_CLIS=claude NPM_MODE_claude=stub NPM_LATEST_claude=1.0.1
[ "$RC" = 0 ] && ok || bad "S2 stub: rc=$RC ($OUT)"
[ "$(fd_live_v "$T" claude)" = 1.0.0 ] && ok || bad "S2 stub: the live claude must still answer 1.0.0"
[ -e "$T/usr/lib/node_modules/@anthropic-ai/claude-code/OLD-MARKER" ] && ok || bad "S2 stub: the live dir must be untouched"
grep -q '^claude 1.0.0 -> 1.0.0 method=npm ok=1 .*stage-no-version' <<<"$OUT" && ok || bad "S2 stub: stdout note: $OUT"
[ -z "$(fd_leftovers "$T")" ] && ok || bad "S2 stub: the stage is removed: $(fd_leftovers "$T")"
T=$(fd_new_box); fd_npm_pkg "$T" codex 0.150.1
fd_run "$T" CLI_UPDATE_CLIS=codex NPM_MODE_codex=nomodule NPM_LATEST_codex=0.153.4
[ "$RC" = 0 ] && [ "$(fd_live_v "$T" codex)" = 0.150.1 ] && grep -q 'stage-no-version' <<<"$OUT" && ok || bad "S2 nomodule: rc=$RC codex=$(fd_live_v "$T" codex) $OUT"
T=$(fd_new_box); fd_npm_pkg "$T" claude 1.0.0
fd_run "$T" CLI_UPDATE_CLIS=claude NPM_MODE_claude=down
[ "$RC" = 0 ] && [ "$(fd_live_v "$T" claude)" = 1.0.0 ] && grep -q 'stage-failed' <<<"$OUT" && [ -z "$(fd_leftovers "$T")" ] && ok \
  || bad "S2 down: rc=$RC claude=$(fd_live_v "$T" claude) $OUT $(fd_leftovers "$T")"

# ── S3: the live check fails after the swap -> rolled back ───────────────────
T=$(fd_new_box); fd_npm_pkg "$T" claude 1.0.0
fd_run "$T" CLI_UPDATE_CLIS=claude CLI_UPDATE_TEST_BREAK_LIVE=1 NPM_LATEST_claude=1.0.1
[ "$(fd_live_v "$T" claude)" = 1.0.0 ] && ok || bad "S3 claude must answer 1.0.0 after the rollback (got '$(fd_live_v "$T" claude)')"
[ -e "$T/usr/lib/node_modules/@anthropic-ai/claude-code/OLD-MARKER" ] && ok || bad "S3 the old dir is back"
[ ! -e "$T/usr/lib/node_modules/@anthropic-ai/claude-code/claude-code" ] && ok || bad "S3 the old dir is not nested inside the live dir"
grep -q 'swap-rolled-back' <<<"$OUT" && ok || bad "S3 note swap-rolled-back: $OUT"
[ -z "$(fd_leftovers "$T")" ] && ok || bad "S3 nothing left aside: $(fd_leftovers "$T")"

# ── S4: TERM between the two renames -> the trap restores the old dir ───────
T=$(fd_new_box); fd_npm_pkg "$T" claude 1.0.0
touch -t 202001010000 "$T/usr/lib/node_modules/@anthropic-ai/claude-code"   # an old live dir: a rename keeps this mtime
( exec env -i PATH="$T/usr/bin:$T/fakebin:$BASE/sysbin" HOME="$T/home" \
    CLI_UPDATE_CLIS=claude HARNESS="$T/harness" CLI_UPDATE_HOME="$T/home" \
    CLI_UPDATE_NPM_PREFIX="$T/usr" CLI_UPDATE_NPM_PREFIXES="$T/usr" CLI_UPDATE_LINK_DIRS="$T/usr/bin" \
    NPM_PREFIX="$T/usr" NPM_CALLS="$T/npm.calls" NPM_LATEST_claude=1.0.1 \
    CLI_UPDATE_TEST_PAUSE_SWAP="$T/paused" \
    bash "$DIR/bin/cli-update.sh" >"$T/s4.out" 2>&1 ) &
PID=$!
for _ in $(seq 1 100); do [ -e "$T/paused" ] && break; sleep 0.1; done
[ -e "$T/paused" ] && ok || bad "S4 the swap never reached its pause point"
[ -d "$T/usr/lib/node_modules/@anthropic-ai/claude-code" ] && bad "S4 at the pause the live dir is already aside (test premise)" || ok
# N-a: the aside dir is touched when it is made, so disk-clean-full stage 0 does not see an old mtime
[ -n "$(find "$T/usr/lib/node_modules/@anthropic-ai" -maxdepth 1 -name '.claude-code.prev-*' -mmin -5 2>/dev/null)" ] && ok \
  || bad "S4 the .prev-* aside dir has a fresh mtime ($(ls -ld --time-style=+%F "$T"/usr/lib/node_modules/@anthropic-ai/.claude-code.prev-* 2>&1))"
kill -TERM "$PID" 2>/dev/null; wait "$PID" 2>/dev/null
[ -d "$T/usr/lib/node_modules/@anthropic-ai/claude-code" ] && ok || bad "S4 the live dir must be back after TERM"
[ "$(fd_live_v "$T" claude)" = 1.0.0 ] && ok || bad "S4 claude must answer its old 1.0.0 after TERM (got '$(fd_live_v "$T" claude)')"
[ -z "$(fd_leftovers "$T")" ] && ok || bad "S4 the trap removes the stage: $(fd_leftovers "$T")"

echo "cli-update-test: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
