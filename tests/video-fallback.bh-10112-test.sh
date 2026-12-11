#!/bin/bash
# tests/video-fallback.bh-10112-test.sh — the fallback that makes a video's
# context on the box when the board has no video fields (BH-10112 T3, T11).
# Drives the real bin/ticket-video-context.sh with HARNESS_VENDOR_FAKE=1: the
# yt-dlp and Deepgram seams answer from seed files, bin/agent-call.sh and
# bin/transcribe.sh are scratch stubs, ffmpeg is the real binary.
#   F1  the link scanner: every match case and every no-match case
#   F2  a 4-segment mp4 with 3 hard cuts gives 4 stills, each within 0.5 s of
#       its cut, a transcript (Deepgram path, key set) and points V1-P<k>
#   F3  a second run: 0 downloads, 0 transcript calls, 0 model calls (cache)
#   F4  no key: the local transcript path, no alert
#   F5  a 2-step transcript keeps the text of both steps; 2 point steps merge
#       and renumber
#   F6  a cost over video.cost_alert_usd alerts and the points are still written
#   F7  a static video with a time floor gets a still per floor gap
#   F8  each code fallback equals its seed row
#   F9  ffmpeg missing: status problem, reason tool-missing:ffmpeg
#   F10 the cache prune removes a dir older than the retention window
#   F11 two cuts 1 s apart with video.min_gap_s 2: the second cut gets no still
#   F12 an ffmpeg that reads stdin when it gets no -nostdin (as ffmpeg does when
#       it polls for keys) still gives all 4 stills: the still loop is safe
#   F13 a long span with no cut before a cut gets floor stills before the cut
# Run: HARNESS_TEST_SANDBOX=1 HARNESS_VENDOR_FAKE=1 bash tests/video-fallback.bh-10112-test.sh
set -uo pipefail
. "$(dirname "$0")/lib/scratch.sh" || exit 1
DIR=$(cd "$(dirname "$0")/.." && pwd)
FIX="$DIR/tests/fixtures/video/bh-10112"
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); }
bad() { FAIL=$((FAIL+1)); echo "FAIL: $1"; }
eq()  { if [ "$2" = "$3" ]; then ok; else bad "$1: expected '$3', got '$2'"; fi; }
has() { if grep -qF -- "$3" <<<"$2"; then ok; else bad "$1: '$3' not in: $2"; fi; }
cnt() { local n=0; [ -f "$2" ] && n=$(grep -c -- "$1" "$2"); echo "$n"; }
command -v ffmpeg >/dev/null 2>&1 || { echo "video-fallback: SKIP ffmpeg is not installed on this box"; exit 0; }
export HARNESS_VENDOR_FAKE=1

H="$T/h"
mkdir -p "$H/bin" "$H/env" "$H/logs" "$H/state" "$H/flags" "$T/fake" "$T/stub"
# Stubs first: scratch_install_closure never overwrites a file that exists.
cat > "$H/bin/agent-call.sh" <<'EOF'
#!/bin/bash
# stub: agent-call.sh <stage> <project> <model> <timeout> <outfile> <prompt>
echo "$1 $2 $3" >> "$HARNESS/agent-calls.log"
echo "notools=${AGENT_CALL_NO_TOOLS:-0}" >> "$HARNESS/agent-env.log"
p="$6"; case "$p" in @*) p=$(cat "${p#@}") ;; esac
n=$(grep -c '^STEP-LINE' <<<"$p")
printf '%s\n' "$p" > "$HARNESS/last-prompt.txt"
printf '[{"atSec": 1, "text": "Point one of this step.", "kind": "look"}, {"atSec": 4, "text": "Point two of this step.", "kind": "behavior"}]\n' > "$5"
printf '2026-11-25T00:00:00Z,box,%s,%s,claude,%s,0,1,10,10,0,0,%s,metered,fp,acct\n' "$2" "$1" "$3" "${STUB_COST:-0.01}" >> "$HARNESS/logs/cost.csv"
: "$n"
exit 0
EOF
cat > "$H/bin/transcribe.sh" <<'EOF'
#!/bin/bash
echo "$*" >> "$HARNESS/transcribe-calls.log"
[ "${1:-}" = --segments ] || exit 1
printf '0.5\tlocal words one\n2.0\tlocal words two\n'
EOF
cat > "$H/bin/beat.sh" <<'EOF'
#!/bin/bash
exit 0
EOF
chmod +x "$H/bin/agent-call.sh" "$H/bin/transcribe.sh" "$H/bin/beat.sh"
scratch_install_closure bin/ticket-video-context.sh "$H" >/dev/null || bad "install closure"
scratch_install_closure bin/lane-alert.sh "$H" >/dev/null || bad "install lane-alert closure"
mkdir -p "$H/prompts" && cp "$DIR/prompts/video-points.md" "$H/prompts/" || bad "install the points prompt"
: > "$T/alerts.conf"; export ALERTS_CONF="$T/alerts.conf"
printf '#!/bin/bash\necho "" \n' > "$H/bin/fleet-conf.sh"; chmod +x "$H/bin/fleet-conf.sh"
# No network: any curl is recorded and refused.
printf '#!/bin/bash\necho "curl $*" >> "%s/curl-calls.log"\nexit 7\n' "$T" > "$T/stub/curl"; chmod +x "$T/stub/curl"

# The mp4: 4 segments of 3 s (red, blue, green, white), cuts at 3, 6 and 9 s.
ffmpeg -hide_banner -loglevel error \
  -f lavfi -i "color=c=red:s=160x120:d=3:r=10" -f lavfi -i "color=c=blue:s=160x120:d=3:r=10" \
  -f lavfi -i "color=c=green:s=160x120:d=3:r=10" -f lavfi -i "color=c=white:s=160x120:d=3:r=10" \
  -f lavfi -i "sine=f=440:d=12" -filter_complex "[0][1][2][3]concat=n=4:v=1:a=0[v]" \
  -map "[v]" -map 4 -c:v mpeg4 -c:a aac -shortest -y "$T/fake/ytdlp-sample.mp4" || bad "could not build the mp4"
ffmpeg -hide_banner -loglevel error -f lavfi -i "color=c=gray:s=160x120:d=12:r=10" -f lavfi -i "sine=f=300:d=12" \
  -c:v mpeg4 -c:a aac -shortest -y "$T/static.mp4" || bad "could not build the static mp4"
cp "$DIR/tests/fixtures/vendor-fake/ytdlp.json" "$DIR/tests/fixtures/vendor-fake/deepgram.json" "$T/fake/"
export HARNESS_VENDOR_FAKE_DIR="$T/fake"

run() { PATH="$T/stub:$PATH" HARNESS="$H" VIDEO_POINTS_MODEL=fixture-model bash "$H/bin/ticket-video-context.sh" "$@"; }
reset_logs() { rm -f "$H/agent-calls.log" "$H/transcribe-calls.log" "$H/logs/video-context.log"; }

# F1 — the link scanner, sourced (the one pure seam in this suite).
cat > "$T/scan.json" <<'EOF'
{"title": "scan", "body": "see https://www.loom.com/share/abc123 and https://loom.com/embed/def456?t=4 and https://youtu.be/dQw4w9WgXcQ\nalso https://www.youtube.com/watch?v=aaaaaaaaaaa&t=10s and youtube.com/shorts/bbbbbbbbbbb\nnot https://loom.com/pricing nor https://www.youtube.com/channel/UCx nor youtube.com/results?search_query=x nor https://notloom.com/share/x\nthe word walk.mp4 in prose\n```\nhttps://www.loom.com/share/infence\n```\n",
 "attachments": [{"name": "a.png", "type": "image/png", "id": "img1", "url": "https://x.example/a.png"},
                 {"name": "clip.webm", "type": "video/webm", "id": "up1", "url": "https://x.example/up1"}],
 "comments": [{"body": "old note", "user": {"login": "client-fixture", "type": "User"}},
   {"body": "https://www.loom.com/share/frombot", "user": {"login": "harness-app[bot]", "type": "Bot"}},
   {"body": "file", "attachments": [{"name": "walk.MOV", "id": "up2", "url": "https://x.example/up2"}]},
   {"body": "https://github.com/user-attachments/assets/11111111-1111-1111-1111-111111111111 here"}]}
EOF
keys=$(HARNESS="$H" bash -c '. "$1/bin/lib/video-context.sh" && vc_scan_links "$2" | cut -f1' _ "$H" "$T/scan.json")
for k in loom:abc123 loom:def456 youtube:dQw4w9WgXcQ youtube:aaaaaaaaaaa youtube:bbbbbbbbbbb upload:up1 upload:up2 ghasset:11111111-1111-1111-1111-111111111111; do
  has "F1 match $k" "$keys" "$k"
done
for k in pricing UCx search_query notloom loom:x infence frombot img1; do
  grep -qF -- "$k" <<<"$keys" && bad "F1 must not match $k: $keys" || ok
done
eq "F1 count" "$(grep -c . <<<"$keys")" 8
eq "F1 no duplicate" "$(sort <<<"$keys" | uniq -d | grep -c .)" 0

# F2 — the Deepgram path with the key set.
printf 'DEEPGRAM_API_KEY=dg-fixture-key\n' > "$H/env/x-os.env"
B="$T/b2"; reset_logs
out=$(run x-os FX-2 --json-in "$FIX/gh-issue-loom.json" --build "$B" 2>"$T/err2"); rc=$?
eq "F2 rc" "$rc" 0
eq "F2 source" "$(jq -r .source <<<"$out")" fallback
eq "F2 listConfirmed" "$(jq -r .listConfirmed <<<"$out")" false
eq "F2 file written" "$(jq -r .source "$B/video-context.json" 2>/dev/null)" fallback
eq "F2 status" "$(jq -r '.videos[0].status' <<<"$out")" ready
eq "F2 4 stills" "$(jq '.videos[0].frames|length' <<<"$out")" 4
i=0
for cut in 0 3 6 9; do
  at=$(jq -r ".videos[0].frames[$i].atSec" <<<"$out")
  awk -v a="$at" -v c="$cut" 'BEGIN{d=a-c; if (d<0) d=-d; exit !(d<=0.5)}' && ok || bad "F2 still $i at $at, want $cut +-0.5"
  f=$(jq -r ".videos[0].frames[$i].file" <<<"$out")
  [ -s "$f" ] && case "$f" in "$B/video/1/still-"*.jpg) true ;; *) false ;; esac && ok || bad "F2 still file $i: $f"
  i=$((i+1))
done
has "F2 transcript from Deepgram" "$(jq -r '.videos[0].transcript' <<<"$out")" "members list"
eq "F2 points renumbered" "$(jq -r '[.videos[0].points[].id]|join(",")' <<<"$out")" "V1-P1,V1-P2"
eq "F2 one model call" "$(cnt . "$H/agent-calls.log")" 1
has "F2 model from the knob" "$(cat "$H/agent-calls.log")" "video-points x-os fixture-model"
eq "F2 the points call has no tools" "$(sort -u "$H/agent-env.log")" "notools=1"
eq "F2 one download" "$(cnt '^download ' "$H/logs/video-context.log")" 1
eq "F2 no local transcript" "$(cnt . "$H/transcribe-calls.log")" 0
has "F2 transcript in an untrusted block" "$(cat "$H/last-prompt.txt")" "UNTRUSTED"
eq "F2 0 vendor calls" "$(cnt . "${VENDOR_CALL_LOG:-/dev/null}")" 0
eq "F2 no curl" "$(cnt . "$T/curl-calls.log")" 0

# F3 — the rerun is a cache hit.
B="$T/b3"; reset_logs
out=$(run x-os FX-2 --json-in "$FIX/gh-issue-loom.json" --build "$B" 2>/dev/null)
eq "F3 0 model calls" "$(cnt . "$H/agent-calls.log")" 0
eq "F3 0 downloads" "$(cnt '^download ' "$H/logs/video-context.log")" 0
eq "F3 0 transcripts" "$(cnt '^transcript ' "$H/logs/video-context.log")" 0
eq "F3 cache hit logged" "$(cnt '^cache-hit ' "$H/logs/video-context.log")" 1
eq "F3 same points" "$(jq -r '[.videos[0].points[].id]|join(",")' <<<"$out")" "V1-P1,V1-P2"
f=$(jq -r '.videos[0].frames[2].file' <<<"$out")
[ -s "$f" ] && case "$f" in "$B/"*) true ;; *) false ;; esac && ok || bad "F3 stills copied to the new build dir: $f"

# F4 — no key: the local path, no alert.
: > "$H/env/x-os.env"; scratch_rm "$H/state/video-cache"; B="$T/b4"; reset_logs; : > "$H/logs/ALERTS.log"
out=$(run x-os FX-4 --json-in "$FIX/gh-issue-loom.json" --build "$B" 2>/dev/null)
eq "F4 local transcript ran" "$(cnt 'segments' "$H/transcribe-calls.log")" 1
has "F4 local text" "$(jq -r '.videos[0].transcript' <<<"$out")" "local words one"
eq "F4 no alert" "$(cnt . "$H/logs/ALERTS.log")" 0

# F5 — 2 transcript steps of 7 s, and 2 point steps. The real mp4 is 12.02 s
# (the AAC tail), so steps of 6 s would make a third step for its last 0.02 s.
printf 'DEEPGRAM_API_KEY=dg-fixture-key\nVIDEO_STEP_S=7\nVIDEO_POINTS_STEP_CHARS=70\n' > "$H/env/x-os.env"
scratch_rm "$H/state/video-cache"; B="$T/b5"; reset_logs
out=$(run x-os FX-5 --json-in "$FIX/gh-issue-loom.json" --build "$B" 2>/dev/null)
eq "F5 4 lines from 2 steps" "$(jq '.videos[0].lines|length' <<<"$out")" 4
eq "F5 the second step is offset" "$(jq -r '[.videos[0].lines[].atSec]|map(tostring)|join(",")' <<<"$out")" "0.5,4,7.5,11"
eq "F5 two point steps" "$(cnt . "$H/agent-calls.log")" 2
eq "F5 merged and renumbered" "$(jq -r '[.videos[0].points[].id]|join(",")' <<<"$out")" "V1-P1,V1-P2,V1-P3,V1-P4"

# F6 — the cost alert never stops the run.
printf 'DEEPGRAM_API_KEY=dg-fixture-key\n' > "$H/env/x-os.env"
scratch_rm "$H/state/video-cache"; B="$T/b6"; reset_logs; : > "$H/logs/ALERTS.log"
out=$(STUB_COST=9 run x-os FX-6 --json-in "$FIX/gh-issue-loom.json" --build "$B" 2>/dev/null)
has "F6 cost alert" "$(cat "$H/logs/ALERTS.log")" "points cost"
eq "F6 points still written" "$(jq '.videos[0].points|length' <<<"$out")" 2

# F7 — a static video, time floor 5 s: stills at 0, 5 and 10.
printf '{"fetch": {"path": "static.mp4"}}\n' > "$T/fake/ytdlp.json"; cp "$T/static.mp4" "$T/fake/static.mp4"
printf 'DEEPGRAM_API_KEY=dg-fixture-key\nVIDEO_TIME_FLOOR_S=5\n' > "$H/env/x-os.env"
scratch_rm "$H/state/video-cache"; B="$T/b7"
out=$(run x-os FX-7 --json-in "$FIX/gh-issue-loom.json" --build "$B" 2>/dev/null)
eq "F7 floor stills" "$(jq -r '[.videos[0].frames[].atSec|floor]|map(tostring)|join(",")' <<<"$out")" "0,5,10"
cp "$DIR/tests/fixtures/vendor-fake/ytdlp.json" "$T/fake/ytdlp.json"

# F8 — every code fallback equals its seed row.
SQL="$DIR/worker/jobs/schema.d/202612110736-bh-10112-video-knobs.sql"
for k in scene_threshold min_gap_s time_floor_s step_s points_step_chars download_timeout_s \
         transcript_timeout_s points_timeout_s context_window_s cache_retention_days board_timeout_s cost_alert_usd; do
  seed=$(sed -n "s/^ *('video\.$k', *'\([^']*\)'.*/\1/p" "$SQL" | head -n 1)
  code=$(env -i PATH="$PATH" HARNESS="$H" bash -c '. "$1/bin/lib/video-context.sh" && vc_knob "$2"' _ "$H" "$k")
  [ -n "$seed" ] && [ "$seed" = "$code" ] && ok || bad "F8 $k: seed '$seed' vs code '$code'"
done

# F9 — ffmpeg missing.
scratch_rm "$H/state/video-cache"; B="$T/b9"; : > "$H/logs/ALERTS.log"
out=$(VC_FFMPEG=/nonexistent/ffmpeg run x-os FX-9 --json-in "$FIX/gh-issue-loom.json" --build "$B" 2>/dev/null); rc=$?
eq "F9 rc" "$rc" 0
eq "F9 status" "$(jq -r '.videos[0].status' <<<"$out")" problem
has "F9 reason" "$(jq -r '.videos[0].statusReason' <<<"$out")" "tool-missing:ffmpeg"
eq "F9 videoCheck" "$(jq -r .videoCheck <<<"$out")" problem
has "F9 alert" "$(cat "$H/logs/ALERTS.log")" "tool-missing:ffmpeg"

# F10 — prune.
mkdir -p "$H/state/video-cache/oldfixturedir" && touch -d '2026-01-01' "$H/state/video-cache/oldfixturedir"
B="$T/b10"; run x-os FX-10 --json-in "$FIX/gh-issue-loom.json" --build "$B" >/dev/null 2>&1
[ ! -e "$H/state/video-cache/oldfixturedir" ] && ok || bad "F10 the old cache dir must be pruned"
has "F10 prune line" "$(cat "$H/logs/video-context.log")" "video-cache: pruned"

# F11 — cuts at 3 s and 4 s (red 3 s, blue 1 s, green 3 s), min gap 2 s: stills 0 and 3 only.
ffmpeg -hide_banner -loglevel error \
  -f lavfi -i "color=c=red:s=160x120:d=3:r=10" -f lavfi -i "color=c=blue:s=160x120:d=1:r=10" \
  -f lavfi -i "color=c=green:s=160x120:d=3:r=10" -f lavfi -i "sine=f=440:d=7" \
  -filter_complex "[0][1][2]concat=n=3:v=1:a=0[v]" -map "[v]" -map 3 -c:v mpeg4 -c:a aac -shortest -y "$T/fake/close.mp4" \
  || bad "could not build the close-cuts mp4"
printf '{"fetch": {"path": "close.mp4"}}\n' > "$T/fake/ytdlp.json"
printf 'DEEPGRAM_API_KEY=dg-fixture-key\n' > "$H/env/x-os.env"
scratch_rm "$H/state/video-cache"; B="$T/b11"
out=$(run x-os FX-11 --json-in "$FIX/gh-issue-loom.json" --build "$B" 2>/dev/null)
eq "F11 the close cut is dropped" "$(jq -r '[.videos[0].frames[].atSec|floor]|map(tostring)|join(",")' <<<"$out")" "0,3"
cp "$DIR/tests/fixtures/vendor-fake/ytdlp.json" "$T/fake/ytdlp.json"

# F12 — real ffmpeg reads stdin unless -nostdin, but a fast call may not poll
# in time, so F2 alone does not catch a missing -nostdin. This wrapper always
# reads stdin without -nostdin, as ffmpeg did when it ate the loop's still
# times on the first real-video run (2026-11-25).
cat > "$T/stub/ffmpeg-reads-stdin" <<EOF
#!/bin/bash
case " \$* " in *" -nostdin "*) ;; *) timeout 2 cat >/dev/null 2>&1 ;; esac
exec $(command -v ffmpeg) "\$@"
EOF
chmod +x "$T/stub/ffmpeg-reads-stdin"
scratch_rm "$H/state/video-cache"; B="$T/b12"
out=$(VC_FFMPEG="$T/stub/ffmpeg-reads-stdin" run x-os FX-12 --json-in "$FIX/gh-issue-loom.json" --build "$B" 2>/dev/null </dev/null)
eq "F12 status" "$(jq -r '.videos[0].status' <<<"$out")" ready
eq "F12 4 stills" "$(jq -r '[.videos[0].frames[].atSec|floor]|map(tostring)|join(",")' <<<"$out")" "0,3,6,9"

# F13 — 9 s with no cut, then one cut at 9 s, time floor 4 s: the floor stills
# at 4 and 8 come BEFORE the cut still at 9. F7 covers only the floor after the
# last still; this covers the floor between two stills.
ffmpeg -hide_banner -loglevel error \
  -f lavfi -i "color=c=gray:s=160x120:d=9:r=10" -f lavfi -i "color=c=white:s=160x120:d=3:r=10" \
  -f lavfi -i "sine=f=440:d=12" -filter_complex "[0][1]concat=n=2:v=1:a=0[v]" \
  -map "[v]" -map 2 -c:v mpeg4 -c:a aac -shortest -y "$T/fake/latecut.mp4" \
  || bad "could not build the late-cut mp4"
printf '{"fetch": {"path": "latecut.mp4"}}\n' > "$T/fake/ytdlp.json"
printf 'DEEPGRAM_API_KEY=dg-fixture-key\nVIDEO_TIME_FLOOR_S=4\n' > "$H/env/x-os.env"
scratch_rm "$H/state/video-cache"; B="$T/b13"
out=$(run x-os FX-13 --json-in "$FIX/gh-issue-loom.json" --build "$B" 2>/dev/null)
eq "F13 floor stills before the cut" "$(jq -r '[.videos[0].frames[].atSec|floor]|map(tostring)|join(",")' <<<"$out")" "0,4,8,9"
cp "$DIR/tests/fixtures/vendor-fake/ytdlp.json" "$T/fake/ytdlp.json"
printf 'DEEPGRAM_API_KEY=dg-fixture-key\n' > "$H/env/x-os.env"

echo "video-fallback: $PASS passed, $FAIL failed"
[ "$FAIL" = 0 ]
