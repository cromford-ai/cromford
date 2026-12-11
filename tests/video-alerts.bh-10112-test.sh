#!/bin/bash
# tests/video-alerts.bh-10112-test.sh — one console alert per video and reason,
# keyed so it does not repeat, and closed by a later success (BH-10112 T10).
# Drives the real bin/ticket-video-context.sh and the real bin/lane-alert.sh
# (scratch closure, ALERTS_CONF empty) with HARNESS_VENDOR_FAKE=1.
#   A1 ffmpeg missing, two runs: one state row video.x-os.<sha12>.tool-missing-ffmpeg,
#      one ALERTS.log line, count 2 in the row
#   A2 (needs ffmpeg) Deepgram answers 500 and bin/transcribe.sh fails, two
#      runs: one open row for `transcript`, one ALERTS line for it, and one for
#      `transcript-deepgram` (the vendor failure is never silent)
#   A3 (needs ffmpeg) both work again: the run resolves the open rows
# Run: HARNESS_TEST_SANDBOX=1 HARNESS_VENDOR_FAKE=1 bash tests/video-alerts.bh-10112-test.sh
set -uo pipefail
. "$(dirname "$0")/lib/scratch.sh" || exit 1
DIR=$(cd "$(dirname "$0")/.." && pwd)
FIX="$DIR/tests/fixtures/video/bh-10112"
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); }
bad() { FAIL=$((FAIL+1)); echo "FAIL: $1"; }
eq()  { if [ "$2" = "$3" ]; then ok; else bad "$1: expected '$3', got '$2'"; fi; }
export HARNESS_VENDOR_FAKE=1

H="$T/h"
mkdir -p "$H/bin" "$H/env" "$H/logs" "$H/state" "$H/flags" "$H/prompts" "$T/fake" "$T/stub"
cat > "$H/bin/agent-call.sh" <<'EOF2'
#!/bin/bash
printf '[{"atSec": 1, "text": "Fixture point.", "kind": "look"}]\n' > "$5"
EOF2
printf '#!/bin/bash\nexit 0\n' > "$H/bin/beat.sh"
printf '#!/bin/bash\n[ -f "$HARNESS/transcribe-ok" ] || exit 1\nprintf "0.5\\tlocal words\\n"\n' > "$H/bin/transcribe.sh"
chmod +x "$H/bin/agent-call.sh" "$H/bin/beat.sh" "$H/bin/transcribe.sh"
scratch_install_closure bin/ticket-video-context.sh "$H" >/dev/null || bad "install reader closure"
scratch_install_closure bin/lane-alert.sh "$H" >/dev/null || bad "install lane-alert closure"
cp "$DIR/prompts/video-points.md" "$H/prompts/"
printf '#!/bin/bash\necho ""\n' > "$H/bin/fleet-conf.sh"; chmod +x "$H/bin/fleet-conf.sh"
: > "$T/alerts.conf"; export ALERTS_CONF="$T/alerts.conf"
printf '#!/bin/bash\nexit 7\n' > "$T/stub/curl"; chmod +x "$T/stub/curl"
cp "$DIR/tests/fixtures/vendor-fake/ytdlp.json" "$T/fake/"
export HARNESS_VENDOR_FAKE_DIR="$T/fake"
SHA12=$(printf '%s' "loom:abc123" | sha256sum | cut -c1-12)
run() { PATH="$T/stub:$PATH" HARNESS="$H" VIDEO_POINTS_MODEL=fixture-model bash "$H/bin/ticket-video-context.sh" x-os FX-1 --json-in "$FIX/gh-issue-loom.json" --build "$T/b$1" "${@:2}" >/dev/null 2>&1; }
alines() { grep -c -- "$1" "$H/logs/ALERTS.log" 2>/dev/null || true; }

# A1 — tool-missing:ffmpeg, twice.
printf 'x\n' > "$T/fake/ytdlp-sample.mp4"
: > "$H/logs/ALERTS.log"
VC_FFMPEG=/nonexistent/ffmpeg run 1
VC_FFMPEG=/nonexistent/ffmpeg run 2
ROW="$H/state/alerts/video.x-os.$SHA12.tool-missing-ffmpeg.json"
[ -f "$ROW" ] && ok || bad "A1 the state row $ROW must exist: $(ls "$H/state/alerts" 2>/dev/null | tr '\n' ' ')"
eq "A1 one row for the reason" "$(ls "$H/state/alerts" 2>/dev/null | grep -c "^video\.x-os\.$SHA12\.tool-missing-ffmpeg\.json$")" 1
eq "A1 one ALERTS line" "$(alines 'tool-missing:ffmpeg for loom:abc123')" 1
eq "A1 the repeat is counted" "$(jq -r '.count' "$ROW" 2>/dev/null)" 2

if ! command -v ffmpeg >/dev/null 2>&1; then
  echo "video-alerts: A2-A3 SKIP ffmpeg is not installed on this box"
else
  ffmpeg -hide_banner -loglevel error -f lavfi -i "color=c=red:s=160x120:d=2:r=10" -f lavfi -i "sine=f=440:d=2" \
    -c:v mpeg4 -c:a aac -shortest -y "$T/fake/ytdlp-sample.mp4" || bad "could not build the mp4"
  # A2 — Deepgram 500 and a broken local transcript, twice.
  printf '{"transcribe": {"http": 500}}\n' > "$T/fake/deepgram.json"
  printf 'DEEPGRAM_API_KEY=dg-fixture-key\n' > "$H/env/x-os.env"
  scratch_rm "$H/state/video-cache" "$H/state/alerts"; : > "$H/logs/ALERTS.log"
  run 3; run 4
  ROW="$H/state/alerts/video.x-os.$SHA12.transcript.json"
  [ -f "$ROW" ] && ok || bad "A2 the transcript row must exist"
  eq "A2 one transcript row" "$(ls "$H/state/alerts" | grep -c "^video\.x-os\.$SHA12\.transcript\.json$")" 1
  eq "A2 one transcript line" "$(alines 'transcript for loom:abc123')" 1
  eq "A2 one deepgram line" "$(alines 'transcript-deepgram for loom:abc123')" 1
  eq "A2 the row is open" "$(jq -r '.resolved_at // "open"' "$ROW")" open
  eq "A2 status problem" "$(jq -r '.videos[0].statusReason' "$T/b4/video-context.json")" transcript
  # A3 — both work again: resolved.
  cp "$DIR/tests/fixtures/vendor-fake/deepgram.json" "$T/fake/deepgram.json"; touch "$H/transcribe-ok"
  run 5
  eq "A3 ready" "$(jq -r '.videos[0].status' "$T/b5/video-context.json")" ready
  [ "$(jq -r '.resolved_at // "open"' "$ROW")" != open ] && ok || bad "A3 the transcript row must be resolved: $(cat "$ROW")"
fi

echo "video-alerts: $PASS passed, $FAIL failed"
[ "$FAIL" = 0 ]
