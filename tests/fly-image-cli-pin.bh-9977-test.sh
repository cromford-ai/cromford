#!/bin/bash
# tests/fly-image-cli-pin.bh-9977-test.sh — BH-9977 item 4: with
# claude_cli.pin.enabled=1 and the claude_cli.pinned_version read failing (a
# worker outage on that row), bin/fly-image-build.sh refuses the bake: rc 1,
# FATAL, fly deploy never runs. It must not bake the fallback 2.1.330.
#
#   F1  pin on, the pinned GET answers 503 -> rc 1, FATAL, no deploy
#   F1n near miss: pin on, no pinned row (404) -> bakes the fallback 2.1.330
# The real script runs with a stub fly (records the deploy argv) and a stub
# curl that serves the settings rows; <rows>/<key>.503 answers 503 for that
# key only. Zero network, zero vendor calls.
# Run: HARNESS_TEST_SANDBOX=1 bash tests/fly-image-cli-pin.bh-9977-test.sh
set -uo pipefail
. "$(dirname "$0")/lib/scratch.sh" || exit 1
DIR=$(cd "$(dirname "$0")/.." && pwd)
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); }
bad() { FAIL=$((FAIL+1)); echo "FAIL: $1"; }
command -v jq >/dev/null || { echo "FAIL: jq missing"; exit 1; }

FB="$T/fakebin"; mkdir -p "$FB"
cat > "$FB/fly" <<'STUB'
#!/bin/bash
case "$1 ${2:-}" in
  "apps list") echo "[{\"Name\":\"${STUB_APP:-builder-demo}\"}]" ;;
  "apps create") exit 0 ;;
  deploy*) echo "$*" >> "${DEPLOY_ARGS_SINK:-/dev/null}"
           echo "image: registry.fly.io/${STUB_APP:-builder-demo}:deployment-01TEST" ;;
esac
exit 0
STUB
printf '#!/bin/bash\nexit 1\n' > "$FB/gh"
printf '#!/bin/bash\nexit 0\n' > "$FB/npm"
printf '#!/bin/bash\n[ "$1" = --version ] && echo "2.1.200 (Claude Code)"\n' > "$FB/claude"
printf '#!/bin/bash\n[ "$1" = --version ] && echo "codex-cli 0.150.0"\n' > "$FB/codex"
cat > "$FB/curl" <<'CURL'
#!/bin/bash
URL="${!#}"; METHOD=GET
while [ $# -gt 0 ]; do case "$1" in -X) METHOD="$2"; shift 2 ;; *) shift ;; esac; done
case "$METHOD $URL" in
  "GET "*"/api/settings/bake."*) printf '{"setting":{"value":"1.0.0"}}\n200\n' ;;
  "GET "*"/api/settings/"*) k="${URL##*/api/settings/}"
    if [ -e "$ROWS/$k.503" ]; then printf '{"error":"unavailable"}\n503\n'
    elif [ -f "$ROWS/$k" ]; then printf '{"setting":{"value":"%s"}}\n200\n' "$(cat "$ROWS/$k")"
    else printf '{}\n404\n'; fi ;;
  *) printf '{}\n200\n' ;;
esac
CURL
chmod +x "$FB"/*

new_h() {
  H=$(mktemp -d "$T/h-XXXXXX")
  mkdir -p "$H/state/fly" "$H/env" "$H/logs" "$H/flags" "$H/rows"
  printf 'HARNESS_SECRET=tok-fixture-bh9977\nJOBS_URL=https://jobs.test\n' > "$H/env/global.env"
  printf '2.1.280' > "$H/rows/cli.claude_code.version"
  printf '0.153.4' > "$H/rows/cli.codex.version"
}
build_run() { # build_run <project> -> OUT, RC, deploy args in $H/deploy-args
  : > "$H/deploy-args"
  OUT=$(env -i PATH="$FB:/usr/bin:/bin" HOME="$T" HARNESS="$H" WARM_BAKE=0 FLY_ORG=stub-org ROWS="$H/rows" \
        JOBS_RETRY_SLEEP=0 JOBS_OVERLOAD_RETRIES=0 JOBS_SETTINGS_CACHE_S=0 \
        DEPLOY_ARGS_SINK="$H/deploy-args" STUB_APP="builder-$1" bash "$DIR/bin/fly-image-build.sh" "$1" 2>&1); RC=$?
}
arg() { grep -oE -- "--build-arg CLAUDE_CODE_VERSION=[^ ]*" "$H/deploy-args" | head -1 | cut -d= -f2; }

# F1
new_h; printf 1 > "$H/rows/claude_cli.pin.enabled"; : > "$H/rows/claude_cli.pinned_version.503"
build_run f1
[ "$RC" = 1 ] && ok || bad "F1 want rc 1, got rc $RC: $OUT"
grep -q 'FATAL' <<<"$OUT" && ok || bad "F1 no FATAL line: $OUT"
[ -s "$H/deploy-args" ] && bad "F1 fly deploy ran after a failed pinned read: $(cat "$H/deploy-args")" || ok
grep -q '2.1.330' <<<"$OUT" && bad "F1 the fallback 2.1.330 was used after a failed pinned read: $OUT" || ok
echo "F1 done"

# F1n
new_h; printf 1 > "$H/rows/claude_cli.pin.enabled"
build_run f1n
[ "$RC" = 0 ] && [ "$(arg)" = 2.1.330 ] && ok || bad "F1n no row: want the fallback 2.1.330, got '$(arg)' rc $RC: $OUT"
echo "F1n done"

echo "fly-image-cli-pin.bh-9977-test: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
