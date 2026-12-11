#!/bin/bash
# tests/video-context.bh-10112-test.sh — bin/ticket-video-context.sh, the board
# reader (BH-10112 T2). Drives the real CLI against a scratch HARNESS with a
# stub curl and a stub fleet-conf. No network.
#   C1 a ticket with the new fields: 2 videos, V<n>-P<k> point ids, frame
#      atSec, videoCheck and listConfirmed
#   C2 a ticket with no fields: the empty block, the note line, exit 0
#   C3 a board 500 and bad JSON: the empty block, exit 0
#   C4 --build: the stills land in DIR/video/<n>/, .file is set, a frame that
#      fails keeps its url and file null, video-context.json is written
#   C5 videoCheck processing with no videos: source board, no videos
#   C6 bad arguments: exit 2
# Run: HARNESS_TEST_SANDBOX=1 bash tests/video-context.bh-10112-test.sh
set -uo pipefail
. "$(dirname "$0")/lib/scratch.sh" || exit 1
DIR=$(cd "$(dirname "$0")/.." && pwd)
FIX="$DIR/tests/fixtures/video/bh-10112"
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); }
bad() { FAIL=$((FAIL+1)); echo "FAIL: $1"; }
eq()  { if [ "$2" = "$3" ]; then ok; else bad "$1: expected '$3', got '$2'"; fi; }
has() { if grep -qF -- "$3" <<<"$2"; then ok; else bad "$1: '$3' not in: $2"; fi; }

H="$T/h"
mkdir -p "$H/bin" "$H/env" "$H/logs" "$H/state" "$T/stub" "$T/srv"
scratch_install_closure bin/ticket-video-context.sh "$H" >/dev/null || bad "install closure"
cat > "$H/bin/fleet-conf.sh" <<'EOF'
#!/bin/bash
case "${2:-}" in prod) echo "https://board.example" ;; board_prefix) echo "/api/board" ;; *) echo "" ;; esac
EOF
chmod +x "$H/bin/fleet-conf.sh"
printf 'XOS_API_BASE=https://board.example\nXOS_INTERNAL_API_TOKEN=tok-fixture-1\n' > "$H/env/x-os.env"
# The stub serves $T/srv/answer.json with $T/srv/http (default 200) for a
# ticket url, and a frame for each still url but b-0.jpg (404 under -f).
cat > "$T/stub/curl" <<EOF
#!/bin/bash
OUT=""; FMT=""; URL=""; F=0
while [ \$# -gt 0 ]; do
  case "\$1" in
    -o) shift; OUT="\$1" ;; -w) shift; FMT="\$1" ;; -H|-m) shift ;;
    -K) shift; cat >> "$T/srv/curl-config" ;;
    -f) F=1 ;; -*) : ;; *) URL="\$1" ;;
  esac
  shift
done
echo "\$URL" >> "$T/srv/urls"
case "\$URL" in
  */tickets/*) HTTP=\$(cat "$T/srv/http" 2>/dev/null || echo 200); cat "$T/srv/answer.json" > "\$OUT" ;;
  */b-0.jpg) [ "\$F" = 1 ] && exit 22; HTTP=404 ;;
  */frames/*) HTTP=200; printf 'JPEG-fixture %s' "\$URL" > "\$OUT" ;;
  *) HTTP=404 ;;
esac
[ -n "\$FMT" ] && printf '%s' "\${FMT//%\{http_code\}/\$HTTP}"
exit 0
EOF
chmod +x "$T/stub/curl"
run() { PATH="$T/stub:$PATH" HARNESS="$H" bash "$H/bin/ticket-video-context.sh" "$@"; }

# C1
out=$(run x-os FX-1 --json-in "$FIX/board-ticket.json" 2>"$T/err"); rc=$?
eq "C1 rc" "$rc" 0
eq "C1 source" "$(jq -r .source <<<"$out")" board
eq "C1 videos" "$(jq '.videos|length' <<<"$out")" 2
eq "C1 point ids" "$(jq -r '[.videos[].points[].id]|join(",")' <<<"$out")" "V1-P1,V1-P2,V1-P3,V2-P1"
eq "C1 board ids kept" "$(jq -r '[.videos[0].points[].boardId]|join(",")' <<<"$out")" "p1,p2,p3"
eq "C1 kinds" "$(jq -r '[.videos[].points[].kind]|join(",")' <<<"$out")" "look,behavior,data,copy"
eq "C1 frame atSec" "$(jq -c '[.videos[].frames[].atSec]' <<<"$out")" "[0,12.5,0]"
eq "C1 videoCheck" "$(jq -r .videoCheck <<<"$out")" needs_confirmation
eq "C1 listConfirmed" "$(jq -r .listConfirmed <<<"$out")" false
eq "C1 transcript lines" "$(jq '.videos[0].lines|length' <<<"$out")" 3
eq "C1 string transcript" "$(jq -r '.videos[1].transcript' <<<"$out")" "Change the button copy to Save."
eq "C1 corrections" "$(jq -r '.videos[0].corrections[0].pointId' <<<"$out")" p3

# C2
out=$(run x-os FX-2 --json-in "$FIX/board-ticket-none.json" 2>"$T/err"); rc=$?
eq "C2 rc" "$rc" 0
eq "C2 source" "$(jq -r .source <<<"$out")" none
eq "C2 videos" "$(jq '.videos|length' <<<"$out")" 0
has "C2 note line" "$(cat "$T/err")" "no video data from this board"

# C3: the board answers 500, then 200 with bad JSON (read through the board, no --json-in).
echo 500 > "$T/srv/http"; cp "$FIX/board-ticket.json" "$T/srv/answer.json"
out=$(run x-os FX-3 2>"$T/err"); rc=$?
eq "C3 500 rc" "$rc" 0
eq "C3 500 source" "$(jq -r .source <<<"$out")" none
echo 200 > "$T/srv/http"; printf 'not json {' > "$T/srv/answer.json"
out=$(run x-os FX-3 2>"$T/err"); rc=$?
eq "C3 bad json rc" "$rc" 0
eq "C3 bad json source" "$(jq -r .source <<<"$out")" none
has "C3 token never in argv" "$(cat "$T/srv/curl-config")" "tok-fixture-1"

# C4: --build through the board read.
cp "$FIX/board-ticket.json" "$T/srv/answer.json"; B="$T/build4"; mkdir -p "$B"
out=$(run x-os FX-4 --build "$B" 2>"$T/err"); rc=$?
eq "C4 rc" "$rc" 0
[ -s "$B/video/1/still-0.jpg" ] && ok || bad "C4 still-0 of video 1 missing"
[ -s "$B/video/1/still-12.5.jpg" ] && ok || bad "C4 still-12.5 of video 1 missing"
[ ! -e "$B/video/2/still-0.jpg" ] && ok || bad "C4 a 404 frame must not leave a file"
has "C4 pathname resolved on the base" "$(cat "$T/srv/urls")" "https://board.example/files/frames/a-0.jpg"
eq "C4 .file set" "$(jq -r '.videos[0].frames[0].file' "$B/video-context.json")" "$B/video/1/still-0.jpg"
eq "C4 failed frame file null" "$(jq -r '.videos[1].frames[0].file' "$B/video-context.json")" null
eq "C4 failed frame keeps url" "$(jq -r '.videos[1].frames[0].url' "$B/video-context.json")" "https://board.example/files/frames/b-0.jpg"

# C5
printf '{"ticket":{"id":"t5","videoCheck":"PROCESSING"}}' > "$T/p.json"
out=$(run x-os FX-5 --json-in "$T/p.json" 2>"$T/err"); rc=$?
eq "C5 rc" "$rc" 0
eq "C5 source" "$(jq -r .source <<<"$out")" board
eq "C5 videoCheck" "$(jq -r .videoCheck <<<"$out")" processing
eq "C5 videos" "$(jq '.videos|length' <<<"$out")" 0

# C6
run 2>/dev/null; eq "C6 no args" "$?" 2
run x-os 2>/dev/null; eq "C6 no ticket" "$?" 2
run x-os FX-6 --bogus 2>/dev/null; eq "C6 unknown flag" "$?" 2

echo "video-context: $PASS passed, $FAIL failed"
[ "$FAIL" = 0 ]
