#!/bin/bash
# tests/cli-update-pin.bh-9977-test.sh — BH-9977 item 4: with
# claude_cli.pin.enabled=1, a failed read of claude_cli.pinned_version (a
# worker outage on that one row) holds the claude install: bin/cli-update.sh
# runs PIN_MODE=unknown and installs nothing. Only "no row" keeps the
# documented fallback 2.1.330 (BH-7945). Driven, not grepped: the real script
# runs on a scratch box with a fake npm, a fake native launcher and a fake
# worker (curl stub) that serves the settings rows.
#
#   H1  pin on, the claude_cli.pinned_version GET answers 503 -> no
#       @anthropic-ai/claude-code npm install, no native install, the log
#       says "no target version resolved", claude note pin-unknown, rc 0,
#       codex still updates
#   H1n near miss: pin on, no pinned_version row (404) -> installs the
#       fallback 2.1.330, npm and native
# Zero network: the fake curl never opens a socket. Its 503 seam is a file
# <settings>/<key>.503, so the fault hits one key and no other.
# Run: HARNESS_TEST_SANDBOX=1 bash tests/cli-update-pin.bh-9977-test.sh
set -uo pipefail
. "$(dirname "$0")/lib/scratch.sh" || exit 1
DIR=$(cd "$(dirname "$0")/.." && pwd)
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); }
bad() { FAIL=$((FAIL+1)); echo "FAIL: $1"; }
command -v jq >/dev/null || { echo "FAIL: jq missing"; exit 1; }
BASE="$T"
mkdir -p "$BASE/sysbin"
for f in /usr/bin/* /bin/*; do
  n=$(basename "$f"); case "$n" in claude|codex|npm|curl) continue ;; esac
  [ -e "$BASE/sysbin/$n" ] || ln -s "$f" "$BASE/sysbin/$n" 2>/dev/null
done

new_box() { # new_box <box-id> -> path
  local B; B=$(mktemp -d "$BASE/box-XXXXXX")
  mkdir -p "$B/harness/logs" "$B/harness/state" "$B/harness/env" "$B/harness/flags" "$B/settings" \
           "$B/usr/bin" "$B/usr/lib/node_modules" "$B/usr/local/bin" "$B/home/.local/bin" \
           "$B/home/.local/share/claude/versions" "$B/fakebin"
  ln -s "$BASE/sysbin" "$B/sysbin"
  scratch_install_closure bin/jobs-client.sh "$B/harness" >/dev/null
  echo "HARNESS_SECRET=tok-fixture-bh9977" > "$B/harness/env/global.env"
  echo "$1" > "$B/harness/state/box-id"
  # fake npm: `install -g [--force] [--prefix <p>] <pkg>@<ver>`; latest = NPM_LATEST_<cli>.
  cat > "$B/fakebin/npm" <<'NPM'
#!/bin/bash
echo "$*" >> "$NPM_CALLS"
[ "$1" = prefix ] && { echo "$NPM_PREFIX"; exit 0; }
SPEC=""; P=""; PV=""; for a in "$@"; do [ "$PV" = --prefix ] && P="$a"; PV="$a"; case "$a" in @*) SPEC="$a" ;; esac; done
PKG="${SPEC%@*}"; VER="${SPEC##*@}"
case "$PKG" in *claude-code) CLI=claude; ENTRY=claude.exe ;; *codex) CLI=codex; ENTRY=codex.js ;; *) exit 1 ;; esac
if [ "$VER" = latest ]; then L="NPM_LATEST_$CLI"; VER="${!L:-9.9.9}"; fi
D="${P:-$NPM_PREFIX}/lib/node_modules/$PKG"; mkdir -p "$D/bin" "${P:-$NPM_PREFIX}/bin"
printf '#!/bin/bash\ncase "$1" in --version) echo "$(cat "$(dirname "$(readlink -f "$0")")/../VERSION") (fake)";; esac\n' > "$D/bin/$ENTRY"
chmod +x "$D/bin/$ENTRY"; echo "$VER" > "$D/VERSION"
ln -sfn "$D/bin/$ENTRY" "${P:-$NPM_PREFIX}/bin/$CLI"
NPM
  # fake worker: settings rows from $SETTINGS_DIR/<key>; <key>.503 answers 503
  # for that key only; no file answers 404 (no row); everything else 200.
  cat > "$B/fakebin/curl" <<'CURL'
#!/bin/bash
URL="${!#}"
echo "$URL" >> "$REQ_SINK"
case "$URL" in
  */api/settings/*) k="${URL##*/api/settings/}"
    if [ -e "$SETTINGS_DIR/$k.503" ]; then printf '{"error":"unavailable"}\n503\n'
    elif [ -f "$SETTINGS_DIR/$k" ]; then printf '{"setting":{"value":"%s"}}\n200\n' "$(cat "$SETTINGS_DIR/$k")"
    else printf '{}\n404\n'; fi ;;
  *) printf '{"accepted":1,"inserted":1}\n200\n' ;;
esac
CURL
  chmod +x "$B/fakebin/npm" "$B/fakebin/curl"
  echo "$B"
}
npm_pkg() { # npm_pkg <box> <cli> <version>
  local B="$1" cli="$2" v="$3" P="$1/usr" pkg entry
  case "$cli" in claude) pkg="@anthropic-ai/claude-code"; entry=claude.exe ;; codex) pkg="@openai/codex"; entry=codex.js ;; esac
  mkdir -p "$P/lib/node_modules/$pkg/bin" "$P/bin"
  printf '#!/bin/bash\ncase "$1" in --version) echo "$(cat "$(dirname "$(readlink -f "$0")")/../VERSION") (fake)";; esac\n' > "$P/lib/node_modules/$pkg/bin/$entry"
  chmod +x "$P/lib/node_modules/$pkg/bin/$entry"; echo "$v" > "$P/lib/node_modules/$pkg/VERSION"
  ln -sfn "$P/lib/node_modules/$pkg/bin/$entry" "$P/bin/$cli"
}
native_claude() { # native_claude <box> <version>; `install <v>` is recorded and adds <v>
  local B="$1" v="$2" VD="$1/home/.local/share/claude/versions"
  cat > "$VD/$v" <<'NAT'
#!/bin/bash
ME=$(readlink -f "$0"); VD=$(dirname "$ME")
case "$1" in
  --version) echo "$(basename "$ME") (Claude Code)" ;;
  install) echo "install $2" >> "$NATIVE_CALLS"
           V="$2"; [ "$V" = latest ] && V="$NATIVE_LATEST"
           cp "$ME" "$VD/$V"; ln -sfn "$VD/$V" "$VD/../../../bin/claude" ;;
esac
NAT
  chmod +x "$VD/$v"; ln -sfn "$VD/$v" "$B/home/.local/bin/claude"
}
set_row() { printf '%s' "$3" > "$1/settings/$2"; }
run() { # run <box> [env...] -> OUT, RC
  local B="$1"; shift
  : > "$B/npm.calls"; : > "$B/native.calls"
  OUT=$(env -i PATH="$B/usr/bin:$B/fakebin:$B/sysbin" HOME="$B/home" "$@" \
        CLI_UPDATE_CLIS="claude codex" HARNESS="$B/harness" CLI_UPDATE_HOME="$B/home" CLI_UPDATE_NPM_PREFIX="$B/usr" \
        CLI_UPDATE_NPM_PREFIXES="$B/usr" CLI_UPDATE_LINK_DIRS="$B/usr/local/bin $B/usr/bin" JOBS_URL=https://jobs.test \
        JOBS_RETRY_SLEEP=0 JOBS_OVERLOAD_RETRIES=0 JOBS_SETTINGS_CACHE_S=0 \
        NPM_PREFIX="$B/usr" NPM_CALLS="$B/npm.calls" NATIVE_CALLS="$B/native.calls" REQ_SINK="$B/req.log" SETTINGS_DIR="$B/settings" \
        bash "$DIR/bin/cli-update.sh" 2>"$B/stderr"); RC=$?
}

# H1: pin on, the pinned row read fails (503) -> hold.
B=$(new_box project-4); set_row "$B" claude_cli.pin.enabled 1; : > "$B/settings/claude_cli.pinned_version.503"
npm_pkg "$B" claude 2.1.300; npm_pkg "$B" codex 0.150.1; native_claude "$B" 2.1.300
ln -sfn "$B/home/.local/bin/claude" "$B/usr/local/bin/claude"
run "$B" NPM_LATEST_claude=2.1.399 NPM_LATEST_codex=0.153.4 NATIVE_LATEST=2.1.399
grep -q 'claude_cli.pinned_version' "$B/req.log" && ok || bad "H1 the pinned row was never read: $(cat "$B/req.log")"
grep -q '@anthropic-ai/claude-code' "$B/npm.calls" && bad "H1 npm installed claude after a failed pinned read: $(cat "$B/npm.calls")" || ok
[ -s "$B/native.calls" ] && bad "H1 the native launcher installed claude after a failed pinned read: $(cat "$B/native.calls")" || ok
grep -q 'no target version resolved' "$B/harness/logs/cli-update.log" && ok \
  || bad "H1 the log does not say 'no target version resolved': $(cat "$B/harness/logs/cli-update.log")"
grep -q '^claude 2.1.300 -> 2.1.300 method=none ok=1 .*note=pin-unknown' <<<"$OUT" && ok || bad "H1 claude stdout: $OUT"
grep -q '^codex 0.150.1 -> 0.153.4 method=npm ok=1' <<<"$OUT" && ok || bad "H1 codex not updated: $OUT"
[ "$RC" = 0 ] && ok || bad "H1 rc $RC"
echo "H1 done"

# H1n near miss: no pinned row -> the documented fallback 2.1.330 installs.
B=$(new_box project-4); set_row "$B" claude_cli.pin.enabled 1
npm_pkg "$B" claude 2.1.300; npm_pkg "$B" codex 0.153.4; native_claude "$B" 2.1.300
ln -sfn "$B/home/.local/bin/claude" "$B/usr/local/bin/claude"
run "$B" NPM_LATEST_claude=2.1.399 NPM_LATEST_codex=0.153.4 NATIVE_LATEST=2.1.399
grep -q '@anthropic-ai/claude-code@2.1.330' "$B/npm.calls" && ok || bad "H1n npm not asked for the fallback @2.1.330: $(cat "$B/npm.calls")"
grep -qx 'install 2.1.330' "$B/native.calls" && ok || bad "H1n native launcher not asked for 2.1.330: $(cat "$B/native.calls")"
grep -q 'pin on, target 2.1.330' "$B/harness/logs/cli-update.log" && ok || bad "H1n log: $(cat "$B/harness/logs/cli-update.log")"
echo "H1n done"

echo "cli-update-pin.bh-9977-test: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
