#!/bin/bash
# tests/video-lane.bh-10112-test.sh — the build hook writes video-context.json
# BEFORE the plan stage (BH-10112 T5). Drives the REAL `video context` and
# `plan prompt` blocks of bin/lib/rb/plan.sh (extracted by marker) for a
# GitHub-issue project whose issue body links a Loom video. gh_rest and
# trk_gh_issue_number are stub functions, the yt-dlp seam answers from a seed,
# bin/agent-call.sh is a stub, and the stub CC records whether the file existed
# when the plan session was asked for.
#   L1 the file exists at plan time, source fallback, one video, key loom:abc123
#   L2 the plan prompt carries the CLIENT VIDEO note
#   L3 one `video:` line in pipeline.log, and its count equals the file's
#   L4 a resume with the file present does not run the reader again
#   L5 an issue with no video: no file, `video: none`, and the plan prompt
#      has no CLIENT VIDEO note
#   L6 PG_RUN passes PLAN_GATE_VIDEO (the plan gate reads the file)
# Without ffmpeg the video is a `problem` (tool-missing:ffmpeg); the file is
# still written before the plan, so L1-L4 hold on any box.
# Run: HARNESS_TEST_SANDBOX=1 HARNESS_VENDOR_FAKE=1 bash tests/video-lane.bh-10112-test.sh
set -uo pipefail
. "$(dirname "$0")/lib/scratch.sh" || exit 1
DIR=$(cd "$(dirname "$0")/.." && pwd)
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); }
bad() { FAIL=$((FAIL+1)); echo "FAIL: $1"; }
eq()  { if [ "$2" = "$3" ]; then ok; else bad "$1: expected '$3', got '$2'"; fi; }
export HARNESS_VENDOR_FAKE=1

H="$T/h"
mkdir -p "$H/bin/lib" "$H/env" "$H/logs" "$H/state" "$H/prompts" "$T/fake" "$T/gh"
cat > "$H/bin/agent-call.sh" <<'EOF2'
#!/bin/bash
echo "$1 $2 $3" >> "$HARNESS/agent-calls.log"
printf '[{"atSec": 1, "text": "Fixture point.", "kind": "look"}]\n' > "$5"
EOF2
chmod +x "$H/bin/agent-call.sh"
scratch_install_closure bin/ticket-video-context.sh "$H" >/dev/null || bad "install reader closure"
scratch_install_closure bin/lib/rb/video.sh "$H" >/dev/null || bad "install hook closure"
scratch_install_closure bin/lib/video-points-prompt.sh "$H" >/dev/null || bad "install note closure"
cp "$DIR/prompts/video-points.md" "$H/prompts/"
cat > "$H/bin/fleet-conf.sh" <<'EOF2'
#!/bin/bash
case "${2:-}" in prod|board_prefix) echo "-" ;; repo) echo "fixture-org/fixture-repo" ;; *) echo "" ;; esac
EOF2
chmod +x "$H/bin/fleet-conf.sh"
cp "$DIR/tests/fixtures/vendor-fake/ytdlp.json" "$T/fake/"
printf 'not a real video\n' > "$T/fake/ytdlp-sample.mp4"
command -v ffmpeg >/dev/null 2>&1 && ffmpeg -hide_banner -loglevel error -f lavfi -i "color=c=red:s=160x120:d=2:r=10" \
  -f lavfi -i "sine=f=440:d=2" -c:v mpeg4 -c:a aac -shortest -y "$T/fake/ytdlp-sample.mp4"
export HARNESS_VENDOR_FAKE_DIR="$T/fake"
printf '{"title":"Fixture issue","body":"Please watch https://www.loom.com/share/abc123 and fix it.","user":{"login":"client-fixture"}}\n' > "$T/gh/issue-loom.json"
printf '{"title":"Fixture issue","body":"No video here.","user":{"login":"client-fixture"}}\n' > "$T/gh/issue-plain.json"
printf '[{"body":"Any update?","user":{"login":"client-fixture","type":"User"}}]\n' > "$T/gh/comments.json"

xb() { awk -v n="$1" 'index($0, "# >>> " n)==1 {f=1;next} index($0, "# <<< " n)==1 {exit} f' "$DIR/bin/lib/rb/plan.sh" > "$2"; }
xb 'video context' "$T/video-block.sh"
xb 'plan prompt' "$T/plan-block.sh"
[ -s "$T/video-block.sh" ] && [ -s "$T/plan-block.sh" ] && ok || bad "could not extract the blocks"
grep -q 'PLAN_GATE_VIDEO="\$BUILD/video-context.json"' "$DIR/bin/lib/rb/plan.sh" && ok || bad "L6 PG_RUN must pass PLAN_GATE_VIDEO"

# drive <issue-file> <build> — the video block, then the plan prompt block.
drive() {
  mkdir -p "$2"
  ( cd "$T" && env HARNESS="$H" BUILD="$2" KEY=FX-12 TICKET=12 PROJECT=x-os PLAN_MODEL=m ISSUE="$1" GHD="$T/gh" \
        VIDEO_POINTS_MODEL=fixture-model PLAN_AMBIGUITY_RULE= KIND_HINT_LINE= CARRIED_NOTE_LINE= \
        SPLIB="$DIR/bin/lib/stage-prompt.sh" VB="$T/video-block.sh" \
    bash -c 'set -uo pipefail
             STAMP() { date -u "+%Y-%m-%d %H:%M:%SZ"; }; RESULT() { :; }
             trk_gh_issue_number() { echo 12; }
             gh_rest() { case "$2" in *comments*) cat "$GHD/comments.json" ;; *) cat "$ISSUE" ;; esac; }
             CC() { if [ -s "$BUILD/video-context.json" ]; then echo yes; else echo no; fi > "$BUILD/file-at-plan"; printf "%s" "$5" > "$BUILD/plan-prompt.txt"; }
             CC_ARTIFACT_KIND=; CC_ARTIFACT_FILE=
             . "$SPLIB"
             . "$VB"
             . "$0"' "$T/plan-block.sh" ) > "$2/drive.out" 2>&1
}

# L1-L3
B="$T/b1"; drive "$T/gh/issue-loom.json" "$B"
eq "L1 file at plan time" "$(cat "$B/file-at-plan" 2>/dev/null)" yes
eq "L1 source" "$(jq -r .source "$B/video-context.json" 2>/dev/null)" fallback
eq "L1 one video" "$(jq '.videos|length' "$B/video-context.json" 2>/dev/null)" 1
eq "L1 key" "$(jq -r '.videos[0].id' "$B/video-context.json" 2>/dev/null)" "loom:abc123"
grep -qF 'CLIENT VIDEO (BH-10112)' "$B/plan-prompt.txt" 2>/dev/null && ok || bad "L2 the plan prompt must carry the video note"
grep -qF 'PLAN ONLY - do not modify' "$B/plan-prompt.txt" 2>/dev/null && ok || bad "L2 the plan text must follow the note"
eq "L3 one video line" "$(grep -c '\] video: ' "$B/pipeline.log" 2>/dev/null)" 1
n_log=$(sed -n 's/.*\] video: [a-z]* \(fallback \)\{0,1\}\([0-9]*\) videos.*/\2/p' "$B/pipeline.log" | head -1)
eq "L3 the log count is the file's count" "$n_log" "$(jq '.videos|length' "$B/video-context.json")"

# L4 resume: the file is there, the reader does not run.
rm -f "$H/agent-calls.log"; mv "$H/bin/ticket-video-context.sh" "$H/bin/ticket-video-context.sh.off"
drive "$T/gh/issue-loom.json" "$B"
mv "$H/bin/ticket-video-context.sh.off" "$H/bin/ticket-video-context.sh"
grep -q '\] video: reused fallback 1 videos' "$B/pipeline.log" && ok || bad "L4 a resume must reuse the file: $(tail -1 "$B/pipeline.log")"

# L5 no video.
B="$T/b5"; drive "$T/gh/issue-plain.json" "$B"
[ ! -e "$B/video-context.json" ] && ok || bad "L5 no file for an issue with no video"
grep -q '\] video: none$' "$B/pipeline.log" && ok || bad "L5 video: none: $(cat "$B/pipeline.log" 2>/dev/null)"
grep -qF 'CLIENT VIDEO' "$B/plan-prompt.txt" && bad "L5 no video note with no video" || ok
eq "L5 plan still asked" "$(cat "$B/file-at-plan" 2>/dev/null)" no

echo "video-lane: $PASS passed, $FAIL failed"
[ "$FAIL" = 0 ]
