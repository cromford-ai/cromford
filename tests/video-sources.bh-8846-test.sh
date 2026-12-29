#!/bin/bash
# hub-load: writes local stubs of bin/jobs-client.sh, bin/agent-call.sh, bin/fleet-conf.sh and bin/beat.sh into the scratch tree and installs the bin/lane-alert.sh closure there; it tests bin/lib/video-sources.sh and its callers, no hub logic
# tests/video-sources.bh-8846-test.sh — every video source on every board
# (BH-8846): Drive, Zoom, Fathom, Vimeo, and board attachments keyed by content.
# Drives the REAL bin/ticket-video-context.sh with real ffmpeg on small files.
# The jobs client is a file-backed stub, curl serves files from $T/srv and logs
# each call, the yt-dlp and Deepgram seams answer from seeds (S2 puts a yt-dlp
# stub on PATH). No network call. Each case uses its own random ids.
#   S1  links and attachments: exact key and URL; each key passes the shell
#       rule and the KEY_RE of both worker routes
#   S2  a Zoom passcode reaches yt-dlp on stdin, decoded, and is in no argv, log,
#       alert, context, cache, store, ledger or prompt block; the Vimeo hash
#       reaches yt-dlp and is not in `source`
#   S3  a Drive folder: a stub entry, no download, no ledger call, no alert, no ASK
#   S4  attachments: key = sha256 of the bytes, a second id or box pays nothing
#   S5  --replay-only never downloads an attachment
#   S6  sources that cannot be fetched: unavailable or problem, with the reason
#   S7  audio with no picture (cover art does not count) is ready with no frames
#   S8  the four boards and the Issues lane (rbv_prepare), with no new switch
# Run: HARNESS_TEST_SANDBOX=1 HARNESS_VENDOR_FAKE=1 bash tests/video-sources.bh-8846-test.sh
set -uo pipefail
exec </dev/null
. "$(dirname "$0")/lib/scratch.sh" || exit 1
DIR=$(cd "$(dirname "$0")/.." && pwd)
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); }
bad() { FAIL=$((FAIL+1)); echo "FAIL: $1"; }
eq()  { if [ "$2" = "$3" ]; then ok; else bad "$1: expected '$3', got '$2'"; fi; }
has() { if grep -qF -- "$3" <<<"$2"; then ok; else bad "$1: '$3' not in: $2"; fi; }
hasnt() { if grep -qF -- "$3" <<<"$2"; then bad "$1: '$3' must not be in: $2"; else ok; fi; }
export HARNESS_VENDOR_FAKE=1
bash -n "$DIR/bin/lib/video-sources.sh" && ok || bad "bin/lib/video-sources.sh is absent or does not parse"

H="$T/h"
mkdir -p "$H/bin" "$H/logs" "$H/state" "$H/env" "$H/prompts" "$T/store" "$T/stub" "$T/srv/tickets" "$T/fake"
# ── stubs, before the closure (it never overwrites a file that exists) ──────
cat > "$H/bin/jobs-client.sh" <<'STUB'
_stub_f() { printf '%s/%s/%s.json' "$STUB_STORE" "$1" "$(printf '%s' "$2" | sha256sum | cut -c1-16)"; }
_stub_down() { [ -e "$STUB_STORE/down" ]; }
job_ledger_row() {
  echo "row $1 $2" >> "$STUB_STORE/calls.log"; _stub_down && return 1
  local f; f=$(_stub_f "$1" "$2"); [ -s "$f" ] || return 2
  jq -c '{status, detail}' "$f"
}
job_ledger_put() {
  echo "put $1 $2 $3 $4" >> "$STUB_STORE/calls.log"; _stub_down && return 1
  [ "$1" = video_media_alias ] && [ -e "$STUB_STORE/alias-down" ] && return 1
  local f; f=$(_stub_f "$1" "$2"); mkdir -p "${f%/*}"
  jq -nc --arg s "$3" --arg d "${4:-}" '{status: $s, detail: $d}' > "$f"
}
job_ledger_claim() {
  echo "claim $1 $2 $3" >> "$STUB_STORE/calls.log"; _stub_down && return 1
  local f st; f=$(_stub_f "$1" "$2"); mkdir -p "${f%/*}"
  if [ -s "$f" ]; then
    st=$(jq -r .status "$f")
    if [[ ",$5," == *",$st,"* ]] || [ "$st" = "$3" ]; then printf '%s' "$st"; return 3; fi
  fi
  jq -nc --arg s "$3" --arg d "${6:-}" '{status: $s, detail: $d}' > "$f"
  printf '%s' "$3"
}
_jobs_req() {
  echo "req $1 $2" >> "$STUB_STORE/calls.log"; _stub_down && return 1
  local k f
  case "$1 $2" in
    "GET /api/video-contexts?key="*)
      k=${2#*key=}; k=${k//%3A/:}; f=$(_stub_f ctx "$k"); [ -s "$f" ] || return 2
      cat "$f" ;;
    "PUT /api/video-contexts")
      k=$(jq -r .key <<<"$3"); f=$(_stub_f ctx "$k"); mkdir -p "${f%/*}"
      jq -c '{key, complete, context}' <<<"$3" > "$f"; printf '{"stored":true}' ;;
    "GET /api/video-frames"*) printf '{"frames":[]}' ;;
    "PUT /api/video-frames") printf '{"stored":true}' ;;
    *) return 1 ;;
  esac
}
STUB
cat > "$H/bin/agent-call.sh" <<'EOF'
#!/bin/bash
echo "$1 $2" >> "$HARNESS/agent-calls.log"
printf '[{"atSec": 1, "text": "Point one.", "kind": "look"}]\n' > "$5"
EOF
printf '#!/bin/bash\nprintf "0.5\\tlocal words\\n"\n' > "$H/bin/transcribe.sh"
printf '#!/bin/bash\nexit 0\n' > "$H/bin/beat.sh"
cat > "$H/bin/fleet-conf.sh" <<'EOF'
#!/bin/bash
case "$1 ${2:-}" in
  "issues-fix prod"|"issues-fix board_prefix") echo - ;;
  *" repo") echo fixture-org/fixture-repo ;;
  *" prod") echo "https://$1.fixture.invalid" ;;
  "project-3 board_prefix") echo /api/feature-board ;;
  "project-4 board_prefix") echo /api/accounting/requests-board ;;
  *" board_prefix") echo /api/board ;;
esac
EOF
chmod +x "$H/bin/"*.sh
scratch_install_closure bin/lane-alert.sh "$H" >/dev/null || bad "install lane-alert closure"
scratch_install_closure bin/ticket-video-context.sh "$H" >/dev/null || bad "install reader closure"
scratch_install_closure bin/lib/video-points-prompt.sh "$H" >/dev/null || bad "install prompt closure"
scratch_install_closure bin/lib/rb/video.sh "$H" >/dev/null || bad "install hook closure"
[ -f "$H/bin/lib/video-sources.sh" ] && ok || bad "the closure has no bin/lib/video-sources.sh"
cp "$DIR/prompts/video-points.md" "$H/prompts/" || bad "install the points prompt"
: > "$T/alerts.conf"; export ALERTS_CONF="$T/alerts.conf"
export STUB_STORE="$T/store" JOBS_BOX=box-a HARNESS="$H" SRV="$T/srv"
export JOBS_URL="https://jobs.fixture.invalid" HARNESS_SECRET="secret-fixture-1"

# curl: a ticket url answers $SRV/tickets/<id>.json; any other url answers the
# file named by its last path part; absent = the -f failure. Each call is one
# line in the same log as the ledger calls, so their order can be read.
cat > "$T/stub/curl" <<'EOF'
#!/bin/bash
OUT=""; FMT=""; URL=""
while [ $# -gt 0 ]; do
  case "$1" in -o) shift; OUT="$1" ;; -w) shift; FMT="$1" ;; -H|-m) shift ;; -K) shift; cat >> "$SRV/config.log" ;; -*) : ;; *) URL="$1" ;; esac
  shift
done
echo "curl $URL" >> "$STUB_STORE/calls.log"
p=${URL%%\?*}; b=${p##*/}
case "$URL" in */tickets/*) f="$SRV/tickets/$b.json" ;; *) f="$SRV/$b" ;; esac
[ -s "$f" ] || exit 22
cp "$f" "$OUT"
[ -n "$FMT" ] && printf 200
exit 0
EOF
printf '#!/bin/bash\n[ "$1 $2" = "auth token" ] && echo tok-fixture-gh\n' > "$T/stub/gh"
chmod +x "$T/stub/"*

# shellcheck source=/dev/null
. "$H/bin/jobs-client.sh" || exit 1
. "$H/bin/lib/video-context.sh" || { echo "FAIL: cannot source video-context.sh"; exit 1; }
sha() { printf '%s' "$1" | sha256sum | cut -c1-64; }
rid() { head -c 14 /dev/urandom | od -An -tx1 | tr -d ' \n'; }   # 28 hex characters: a Drive id's length
vcache() { printf '%s/state/video-cache/%s' "$H" "$(sha "$1")"; }
row() { local f; f=$(_stub_f "$1" "$2"); [ -s "$f" ] && jq -r '.status + " " + .detail' "$f"; }
nth() { local n=0; [ -f "$2" ] && n=$(grep -cF -- "$1" "$2"); echo "$n"; }
CALLS="$STUB_STORE/calls.log"; VL="$H/logs/video-context.log"; COSTS="$H/logs/cost.csv"; ALERTS="$H/logs/ALERTS.log"
reset() { rm -f "$CALLS" "$VL" "$H/agent-calls.log" "$ALERTS"; touch "$CALLS" "$VL" "$H/agent-calls.log" "$ALERTS"; }
newbox() { scratch_rm "$H/state/video-cache"; reset; }
reset

# ═══ S1: the table ═════════════════════════════════════════════════════════
scan() { vc_scan_links "$1"; }
text() { jq -nc --arg b "$1" '{title: "t", body: $b, comments: []}' > "$T/s1.json"; scan "$T/s1.json"; }
D=$(rid); ZP="$(rid)"; ZD="$ZP.$(rid)"; F=$(rid); V=739142608
VH=ab12cd34ef; GV="https://drive.google.com/file/d/$D/view"; ZH=$(sha "$ZD")
KEYS=""
s1() { # s1 <name> <key or -> <url> <text>
  local out; out=$(text "$4")
  if [ "$2" = - ]; then eq "S1 $1" "$out" ""; return; fi
  eq "S1 $1 key" "$(cut -f1 <<<"$out")" "$2"
  eq "S1 $1 url" "$(cut -f3 <<<"$out")" "$3"
  KEYS+="$2"$'\n'
}
s1 "drive view" "gdrive:$D" "$GV" "see https://drive.google.com/file/d/$D/view?usp=sharing."
s1 "drive /u/1 edit" "gdrive:$D" "$GV" "https://drive.google.com/file/u/1/d/$D/edit"
s1 "docs host" "gdrive:$D" "$GV" "docs.google.com/file/d/$D"
s1 "drive uc" "gdrive:$D" "$GV" "https://drive.google.com/uc?export=download&amp;id=$D"
s1 "drive forms, one key" "gdrive:$D" "$GV" "https://drive.google.com/file/d/$D/view https://drive.google.com/uc?id=$D"
s1 "drive folder" "gdrive-folder:$D" "https://drive.google.com/drive/folders/$D" "https://drive.google.com/drive/folders/$D?usp=sharing"
s1 "drive folder /u/0" "gdrive-folder:$D" "https://drive.google.com/drive/folders/$D" "https://drive.google.com/drive/u/0/folders/$D"
s1 "zoom plain id" "zoom:$ZP" "https://zoom.us/rec/share/$ZP" "https://zoom.us/rec/share/$ZP"
s1 "zoom dotted id is hashed" "zoom:$ZH" "https://us02web.zoom.us/rec/play/$ZD" "https://us02web.zoom.us/rec/play/$ZD?startTime=17000"
s1 "zoom sentence dot" "zoom:$ZH" "https://us02web.zoom.us/rec/share/$ZD" "Look at https://us02web.zoom.us/rec/share/$ZD."
s1 "zoom &amp;pwd=" "zoom:$ZH" "https://us02web.zoom.us/rec/share/$ZD?pwd=Ab%23c.1" "(https://us02web.zoom.us/rec/share/$ZD?startTime=1&amp;pwd=Ab%23c.1&amp;x=2)"
s1 "zoom later link has the passcode" "zoom:$ZH" "https://us02web.zoom.us/rec/share/$ZD?pwd=late1" "https://us02web.zoom.us/rec/share/$ZD then https://us02web.zoom.us/rec/share/$ZD?pwd=late1."
s1 "zoom first passcode stays" "zoom:$ZH" "https://us02web.zoom.us/rec/share/$ZD?pwd=one1" "https://us02web.zoom.us/rec/share/$ZD?pwd=one1 https://us02web.zoom.us/rec/share/$ZD?pwd=two2"
s1 "fathom" "fathom:$F" "https://fathom.video/share/$F" "https://fathom.video/share/$F?tab=summary"
s1 "vimeo" "vimeo:$V" "https://vimeo.com/$V" "https://vimeo.com/$V?share=copy"
s1 "vimeo unlisted" "vimeo:$V" "https://vimeo.com/$V/$VH" "https://vimeo.com/$V/$VH?share=copy"
s1 "vimeo player" "vimeo:$V" "https://vimeo.com/$V/$VH" "https://player.vimeo.com/video/$V?autoplay=1&amp;h=$VH"
s1 "vimeo channel" "vimeo:$V" "https://vimeo.com/$V" "https://vimeo.com/channels/staffpicks/$V"
s1 "vimeo manage" "vimeo:$V" "https://vimeo.com/$V/$VH" "https://vimeo.com/manage/videos/$V/$VH"
s1 "vimeo later link has the hash" "vimeo:$V" "https://vimeo.com/$V/$VH" "https://vimeo.com/$V and https://vimeo.com/$V/$VH"
for no in "https://docs.google.com/document/d/$D/edit" "https://drive.google.com/drive/my-drive" "https://drive.google.com/open?id=$D" \
          "https://zoom.us/j/93511122233?pwd=x" "https://notzoom.us/rec/share/$ZP" "https://zoom.us.evil.example/rec/share/$ZP" \
          "https://fathom.video/pricing" "https://vimeo.com/about" "https://vimeo.com/2024" "https://notvimeo.com/123456789" \
          "https://vimeo.com/123456789abc" $'```\n'"https://fathom.video/share/$F"$'\n```'; do
  s1 "is not a video: $no" - "" "$no"
done
jq -nc --arg u "https://fathom.video/share/$F" '{title: "t", body: "", comments: [{body: $u, user: {login: "x[bot]", type: "Bot"}}]}' > "$T/s1.json"
eq "S1 a bot comment" "$(scan "$T/s1.json")" ""
text "https://vimeo.com/$V and https://fathom.video/share/$F and https://www.loom.com/share/abc123 and https://vimeo.com/$V/$VH" | cut -f1 > "$T/order"
eq "S1 the first position is kept" "$(paste -sd' ' "$T/order")" "vimeo:$V fathom:$F loom:abc123"
jq -nc '{title: "t", attachments: [
  {id: "a1", type: "audio/mpeg", name: "x", url: "https://f.invalid/1"}, {id: "a2", name: "memo.M4A", url: "https://f.invalid/2"},
  {id: "a3", type: "video/webm", name: "y", url: "https://f.invalid/3"}, {id: "a4", name: "call.opus", url: "https://f.invalid/4"},
  {id: "n1", type: "image/png", name: "a.png", url: "https://f.invalid/5"}, {id: "n2", name: "song.mp3.txt", url: "https://f.invalid/6"},
  {id: "n3", type: "application/pdf", name: "a.pdf", url: "https://f.invalid/7"}]}' > "$T/s1.json"
eq "S1 attachments" "$(scan "$T/s1.json" | cut -f1 | paste -sd' ')" "upload:a1 upload:a2 upload:a3 upload:a4"
KEYS=$(printf '%satt:%s\n' "$KEYS" "$(sha x)" | sort -u)
for js in video-contexts video-frames; do
  re=$(sed -n 's|^const KEY_RE = /\(.*\)/;$|\1|p' "$DIR/worker/jobs/src/routes/$js.js")
  [ -n "$re" ] && ok || { bad "S1 no KEY_RE in $js.js"; continue; }
  while IFS= read -r k; do
    want=1; case "$k" in gdrive-folder:*) want=0 ;; esac
    grep -qE -- "$re" <<<"$k" && got=1 || got=0
    eq "S1 $js.js on $k" "$got" "$want"
    vl_key_ok "$k" && got=1 || got=0
    eq "S1 vl_key_ok on $k" "$got" "$want"
  done <<<"$KEYS"
done

command -v ffmpeg >/dev/null 2>&1 || { echo "video-sources: SKIP S2-S8: ffmpeg is not installed on this box ($PASS passed, $FAIL failed)"; [ "$FAIL" = 0 ]; exit; }
ff() { ffmpeg -nostdin -hide_banner -loglevel error "$@" || bad "could not build a fixture: $*"; }
M="$T/media"; mkdir -p "$M"
ff -f lavfi -i "color=c=red:s=160x120:d=2:r=10" -f lavfi -i "color=c=blue:s=160x120:d=2:r=10" -f lavfi -i "sine=f=440:d=4" \
  -filter_complex "[0][1]concat=n=2:v=1:a=0[v]" -map "[v]" -map 2 -c:v mpeg4 -c:a aac -shortest -y "$M/v.mp4"
ff -f lavfi -i "sine=f=300:d=3" -y "$M/a.mp3"
ff -f lavfi -i "sine=f=320:d=3" -c:a aac -y "$M/a.m4a"
ff -f lavfi -i "color=c=green:s=64x64" -frames:v 1 -y "$M/cover.jpg"
ff -i "$M/a.mp3" -i "$M/cover.jpg" -map 0 -map 1 -c copy -id3v2_version 3 -disposition:v attached_pic -y "$M/c.mp3"
ff -i "$M/a.m4a" -i "$M/cover.jpg" -map 0 -map 1 -c copy -disposition:v attached_pic -y "$M/c.m4a"
printf '%%PDF-1.4\n1 0 obj << /Type /Catalog >> endobj\ntrailer << /Root 1 0 R >>\n%%%%EOF\n' > "$M/doc.pdf"
# uniq <src> <name> — $SRV/<name>: the same media with its own bytes (new sha).
uniq_media() { ff -i "$M/$1" -map 0 -c copy -metadata comment="$(rid)" -y "$SRV/$2"; }
printf '%s\n' '{"transcribe":{"metadata":{"duration":3},"results":{"utterances":[{"start":0.5,"transcript":"Hello from the call.","speaker":0}]}}}' > "$T/fake/deepgram.json"
cp "$M/v.mp4" "$M/doc.pdf" "$T/fake/"
seed() { printf '{"fetch":%s}\n' "$1" > "$T/fake/ytdlp.json"; }
seed '{"path":"v.mp4","title":"Call"}'

# cli <project> <json> [env...] -- [args...]
cli() {
  local p="$1" j="$2"; shift 2; local -a ev=()
  while [ $# -gt 0 ] && [ "$1" != -- ]; do ev+=("$1"); shift; done; shift
  env PATH="$T/stub:$PATH" HARNESS_VENDOR_FAKE_DIR="$T/fake" VIDEO_POINTS_MODEL=fixture-model DEEPGRAM_API_KEY=dg-fixture-key \
    "${ev[@]}" bash "$H/bin/ticket-video-context.sh" "$p" TK-1 --json-in "$j" "$@" 2>>"$T/cli.err"
}
link() { local f="$T/in-$(rid).json"; jq -nc --arg b "$1" '{title: "t", body: $b, comments: []}' > "$f"; echo "$f"; }
att() { # att <id> <file> [<id> <file>...] — a ticket with these attachments
  local f="$T/in-$(rid).json" a='[]'
  while [ $# -gt 0 ]; do a=$(jq -c --arg i "$1" --arg n "$2" '. + [{id: $i, name: $n, url: ("https://files.fixture.invalid/" + $n + "?sig=signed-fixture")}]' <<<"$a"); shift 2; done
  jq -nc --argjson a "$a" '{title: "t", body: "see the file", attachments: $a}' > "$f"; echo "$f"
}
st() { jq -r '.videos[0] | .status + "|" + .statusReason'; }
fsha() { sha256sum "$1" | cut -c1-64; }
paid() { nth "media=$1 " "$COSTS"; }

# ═══ S2: the Zoom passcode ═════════════════════════════════════════════════
mkdir -p "$T/zbin"
cat > "$T/zbin/yt-dlp" <<'EOF'
#!/bin/bash
printf '%s\n' "$*" >> "$ZLOG/argv"
out=""; prev=""; cfg=0
for a in "$@"; do [ "$prev" = -o ] && out="$a"; [ "$prev" = --config-locations ] && cfg=1; prev="$a"; done
[ "$cfg" = 1 ] && cat > "$ZLOG/stdin"
[ -n "${ZERR:-}" ] && printf '%s\n' "$ZERR" >&2
[ "${ZRC:-0}" = 0 ] && cp "$ZMEDIA" "$out"
exit "${ZRC:-0}"
EOF
# jq, python3 and curl also log their argv: a passcode must be in none of them.
for b in jq python3; do printf '#!/bin/bash\nprintf "%%s\\n" "$*" >> "$ZLOG/argv"\nexec %s "$@"\n' "$(command -v $b)" > "$T/zbin/$b"; done
chmod +x "$T/zbin/"*
export ZLOG="$T/z" ZMEDIA="$M/v.mp4"; mkdir -p "$ZLOG"
zcli() { local j="$1"; shift; cli proj "$j" PATH="$T/zbin:$T/stub:$PATH" HARNESS_VENDOR_FAKE=0 DEEPGRAM_API_KEY= "$@"; }
leaks() { grep -rlF -e 'Se%23cret77' -e 'Se#cret77' "$@" 2>/dev/null; }
Z="https://acme.zoom.us/rec/share/$(rid).$(rid)"; ZK="zoom:$(sha "${Z##*/}")"; J=$(link "Watch $Z?pwd=Se%23cret77 please"); newbox
out=$(zcli "$J" ZERR="[zoom] note about $Z?pwd=Se%23cret77 and Se#cret77" -- --build "$T/s2")
eq "S2 ready" "$(st <<<"$out")" "ready|"
eq "S2 key" "$(jq -r '.videos[0].id' <<<"$out")" "$ZK"
eq "S2 source has no query" "$(jq -r '.videos[0].source' <<<"$out")" "$Z"
has "S2 the decoded passcode is on stdin" "$(cat "$ZLOG/stdin" 2>/dev/null)" "--video-password 'Se#cret77'"
has "S2 the full URL is on stdin" "$(cat "$ZLOG/stdin" 2>/dev/null)" "$Z?pwd=Se%23cret77"
has "S2 argv was logged" "$(cat "$ZLOG/argv")" "--config-locations -"
eq "S2 success: no passcode anywhere" "$(leaks "$ZLOG/argv" "$T/s2" "$H/logs" "$H/state" "$T/store" "$T/cli.err")" ""
for blk in triage plan; do hasnt "S2 $blk block" "$(zcli "$J" -- --replay-only --prompt-block $blk)" "cret77"; done
# shellcheck disable=SC2016
pr=$(bash -c '. "$1/bin/lib/video-points-prompt.sh"; for s in plan review pr; do vpp_render $s "$2"; done' _ "$H" "$T/s2/video-context.json" 2>&1)
has "S2 the stage notes were made" "$pr" "V1-P1"; hasnt "S2 the plan, review and PR notes" "$pr" "cret77"
zfail() { # zfail <stderr> — a new recording that fails with this text
  Z="https://acme.zoom.us/rec/share/$(rid).$(rid)"; J=$(link "$Z?pwd=Se%23cret77"); newbox
  zcli "$J" ZRC=1 ZERR="${1//URL/$Z?pwd=Se%23cret77}" -- --build "$T/s2-$2"
}
out=$(zfail "ERROR: [zoom] abc: Wrong passcode Se#cret77 (caused by URL)" bad)
has "S2 a wrong passcode is unavailable" "$(st <<<"$out")" "unavailable|unavailable: Wrong passcode [passcode]"
eq "S2 wrong passcode: 0 alerts" "$(grep -c . "$ALERTS")" 0
eq "S2 wrong passcode: no leak" "$(leaks "$ZLOG/argv" "$T/s2-bad" "$H/logs" "$H/state" "$T/store" "$T/cli.err")" ""
out=$(zfail "ERROR: [zoom] abc: Unable to download webpage URL: HTTP Error 403: Forbidden" 403)
eq "S2 a 403 that quotes the URL is retried, not unavailable" "$(st <<<"$out")" "problem|download"
eq "S2 403: one alert" "$(grep -c . "$ALERTS")" 1
eq "S2 403: no leak" "$(leaks "$ZLOG/argv" "$T/s2-403" "$H/logs" "$H/state" "$T/store" "$T/cli.err")" ""
# A value with a control character is not sent as a passcode.
J=$(link "https://acme.zoom.us/rec/share/$(rid)?pwd=a%0A--exec%20id"); newbox; rm -f "$ZLOG/stdin"
out=$(zcli "$J" -- --build "$T/s2c")
hasnt "S2 a control character drops the passcode" "$(cat "$ZLOG/stdin")" "--video-password"
eq "S2 stdin has one line" "$(grep -c . "$ZLOG/stdin")" 1
# No passcode: argv as before.
Z="https://acme.zoom.us/rec/share/$(rid)"; rm -f "$ZLOG/stdin" "$ZLOG/argv"
out=$(zcli "$(link "$Z")" -- --build "$T/s2n")
has "S2 no passcode: the URL is in argv" "$(cat "$ZLOG/argv")" "-- $Z"
[ ! -e "$ZLOG/stdin" ] && ok || bad "S2 no passcode: stdin was used"
VI=9$(( $(date +%s%N) % 100000000 + 100000000 )); rm -f "$ZLOG/argv"   # determinism: ok an id that only has to be new
out=$(zcli "$(link "https://vimeo.com/$VI/$VH")" -- --build "$T/s2v")
has "S2 the Vimeo hash reaches the download" "$(cat "$ZLOG/argv")" "-- https://vimeo.com/$VI/$VH"
eq "S2 the Vimeo source has no hash" "$(jq -r '.videos[0].source' <<<"$out")" "https://vimeo.com/$VI"

# ═══ S3: a Drive folder ════════════════════════════════════════════════════
J=$(link "All here: https://drive.google.com/drive/folders/$(rid)")
for mode in "--build $T/s3" --replay-only; do
  newbox
  # shellcheck disable=SC2086
  out=$(cli proj "$J" -- $mode)
  eq "S3 $mode status" "$(st <<<"$out")" "unavailable|folder, not a video"
  eq "S3 $mode one entry" "$(jq '.videos | length' <<<"$out")" 1
  eq "S3 $mode 0 downloads, 0 ledger calls" "$(grep -c . "$CALLS")" 0
  eq "S3 $mode 0 alerts" "$(grep -c . "$ALERTS")" 0
  eq "S3 $mode no cache dir" "$(find "$H/state/video-cache" -mindepth 1 -maxdepth 1 2>/dev/null | wc -l)" 0
done
pb=$(cli proj "$J" -- --replay-only --prompt-block triage)
has "S3 the block says so" "$pb" "folder, not a video"; hasnt "S3 no ASK line" "$pb" "ASK:"

# ═══ S4: attachments by content ════════════════════════════════════════════
uniq_media v.mp4 s4.mp4; A1=$(rid); A2=$(rid); K="att:$(fsha "$SRV/s4.mp4")"; newbox
out=$(cli proj "$(att "$A1" s4.mp4)" -- --build "$T/s4a")
eq "S4 A ready" "$(st <<<"$out")" "ready|"
eq "S4 A key is the hash of the bytes" "$(jq -r '.videos[0].id' <<<"$out")" "$K"
eq "S4 A source has no signature" "$(jq -r '.videos[0].source' <<<"$out")" "https://files.fixture.invalid/s4.mp4"
eq "S4 A one Deepgram row" "$(paid "$K")" 1
eq "S4 A alias" "$(row video_media_alias "proj/upload:$A1")" "linked to=$K"
eq "S4 A one download" "$(nth 'curl https://files' "$CALLS")" 1
eq "S4 A download, then alias, then claim" "$(grep -oE '^(curl|put video_media_alias|claim video_media) ' "$CALLS" | awk '!s[$0]++' | paste -sd,)" "curl ,put video_media_alias ,claim video_media "
eq "S4 A no claim on the upload id" "$(nth "claim video_media upload:" "$CALLS")" 0
reset; out=$(cli proj "$(att "$A1" s4.mp4)" -- --build "$T/s4a2")
eq "S4 A again: 0 downloads" "$(st <<<"$out") $(nth curl "$CALLS")" "ready| 0"
newbox; out=$(cli proj "$(att "$A2" s4.mp4)" JOBS_BOX=box-b -- --build "$T/s4b")
eq "S4 B second id" "$(st <<<"$out") $(jq -r '.videos[0].id' <<<"$out")" "ready| $K"
eq "S4 B 0 new Deepgram rows, 0 model calls" "$(paid "$K") $(grep -c . "$H/agent-calls.log")" "1 0"
has "S4 B transcript" "$(jq -r '.videos[0].transcript' <<<"$out")" "Hello from the call."
newbox; out=$(cli proj "$(att "$A1" s4.mp4)" JOBS_BOX=box-c -- --build "$T/s4c")
eq "S4 C alias: 0 downloads" "$(st <<<"$out") $(nth curl "$CALLS")" "ready| 0"
newbox; out=$(cli proj "$(att "$(rid)" s4.mp4 "$(rid)" s4.mp4)" -- --build "$T/s4t")
eq "S4 the same bytes twice in one ticket: one entry" "$(jq -c '[.videos[].n]' <<<"$out")" "[1]"
uniq_media v.mp4 s4o.mp4; newbox; out=$(cli other "$(att "$A1" s4o.mp4)" -- --build "$T/s4o")
eq "S4 the same id on another board" "$(jq -r '.videos[0].id' <<<"$out")" "att:$(fsha "$SRV/s4o.mp4")"
# A result paid before BH-8846 under upload:<id> is used again.
old() { # old <id> <url in the stored context>
  job_ledger_put video_media "upload:$1" ok "attempts=1;reason=;by=deepgram;stored=1"
  _jobs_req PUT /api/video-contexts "$(jq -nc --arg k "upload:$1" --arg u "$2" '{key: $k, complete: 1, context: {key: $k, kind: "upload", url: $u,
    durationSec: 3, lines: [{atSec: 0, text: "paid before"}], frames: [], points: []}}')" >/dev/null
}
for mode in "--build $T/s4p" --replay-only; do
  I=$(rid); old "$I" "https://files.fixture.invalid/s4.mp4?sig=older"; newbox
  # shellcheck disable=SC2086
  out=$(cli proj "$(att "$I" s4.mp4)" -- $mode)
  eq "S4 paid upload row $mode" "$(st <<<"$out") $(jq -r '.videos[0].id + " " + .videos[0].transcript' <<<"$out") $(nth curl "$CALLS")" "ready| upload:$I paid before 0"
  hasnt "S4 paid upload row $mode: no signature in source" "$(jq -r '.videos[0].source' <<<"$out")" "sig="
done
# ... but never for another board's attachment that has the same id.
I=$(rid); old "$I" "https://other-board.fixture.invalid/x.mp4"; newbox
out=$(cli proj "$(att "$I" s4.mp4)" -- --build "$T/s4x")
eq "S4 another board's old row is not used" "$(jq -r '.videos[0].id' <<<"$out")" "$K"
# The alias write fails: the video still finishes, and no local alias stays.
uniq_media v.mp4 s4w.mp4; I=$(rid); newbox; : > "$STUB_STORE/alias-down"
out=$(cli proj "$(att "$I" s4w.mp4)" -- --build "$T/s4w"); rm -f "$STUB_STORE/alias-down"
eq "S4 a failed alias write" "$(st <<<"$out") $(find "$H/state/video-cache" -name att | wc -l)" "ready| 0"
# The ledger is down: downloaded, transcribed locally, no Deepgram call.
uniq_media v.mp4 s4d.mp4; newbox; : > "$STUB_STORE/down"
out=$(cli proj "$(att "$(rid)" s4d.mp4)" -- --build "$T/s4d"); rm -f "$STUB_STORE/down"
eq "S4 ledger down" "$(st <<<"$out") $(paid "att:$(fsha "$SRV/s4d.mp4")") $(jq -r '.videos[0].transcriber' <<<"$out")" "ready| 0 local"
# No jobs client: the local alias alone.
uniq_media v.mp4 s4n.mp4; I=$(rid); newbox
cli proj "$(att "$I" s4n.mp4)" JOBS_URL= -- --build "$T/s4n" >/dev/null; reset
out=$(cli proj "$(att "$I" s4n.mp4)" JOBS_URL= -- --build "$T/s4n2")
eq "S4 mode none: the second run downloads nothing" "$(st <<<"$out") $(grep -c . "$CALLS")" "ready| 0"
# An alias and no paid result: this box downloads, and the bytes must match.
uniq_media v.mp4 s4m.mp4; I=$(rid); MK="att:$(sha "$I")"; newbox
job_ledger_put video_media_alias "proj/upload:$I" linked "to=$MK"
out=$(cli proj "$(att "$I" s4m.mp4)" -- --build "$T/s4m")
eq "S4 other bytes than the alias" "$(st <<<"$out")" "problem|download"
has "S4 other bytes: ledger reason" "$(row video_media "$MK")" "retry attempts=1;reason=download: the bytes differ from the key;"
eq "S4 other bytes: nothing paid, no media kept" "$(paid "$MK") $(ls "$(vcache "$MK")/media" 2>/dev/null)" "0 "
newbox; job_ledger_put video_media_alias "proj/upload:$I" linked "to=https://evil.example"
out=$(cli proj "$(att "$I" s4m.mp4)" -- --build "$T/s4m2")
eq "S4 a bad alias value is not used" "$(jq -r '.videos[0].id' <<<"$out")" "att:$(fsha "$SRV/s4m.mp4")"

# ═══ S5: triage never downloads ════════════════════════════════════════════
newbox; out=$(cli proj "$(att "$(rid)" s4.mp4)" -- --replay-only)
eq "S5 no alias" "$(st <<<"$out") $(nth curl "$CALLS") $(nth claim "$CALLS") $(nth 'put ' "$CALLS")" "unread|not-read-yet 0 0 0"
newbox; out=$(cli proj "$(att "$A1" s4.mp4)" -- --replay-only)
eq "S5 alias and a paid row" "$(st <<<"$out") $(nth curl "$CALLS")" "ready| 0"
newbox; : > "$STUB_STORE/down"; out=$(cli proj "$(att "$(rid)" s4.mp4)" -- --replay-only); rm -f "$STUB_STORE/down"
eq "S5 ledger down" "$(st <<<"$out") $(nth curl "$CALLS")" "unread|ledger-down 0"

# ═══ S6: sources that cannot be fetched ════════════════════════════════════
newbox; seed '{"unavailable":"This video is private"}'
out=$(cli proj "$(link "https://fathom.video/share/$(rid)")" -- --build "$T/s6a")
eq "S6 unavailable" "$(st <<<"$out")" "unavailable|unavailable: This video is private"
eq "S6 unavailable: 0 alerts" "$(grep -c . "$ALERTS")" 0
newbox; seed '{"path":"absent.mp4"}'
out=$(cli proj "$(link "https://fathom.video/share/$(rid)")" -- --build "$T/s6b")
eq "S6 a failed download" "$(st <<<"$out") $(grep -c . "$ALERTS")" "problem|download 1"
I=$(rid); newbox; out=$(cli proj "$(att "$I" gone.mp4)" -- --build "$T/s6c")
eq "S6 a failed attachment" "$(st <<<"$out") $(grep -c . "$ALERTS") $(nth claim "$CALLS")" "problem|download 1 0"
eq "S6 a failed attachment leaves no file" "$(find "$H/state/video-cache" -type f | wc -l)" 0
uniq_media v.mp4 gone.mp4; out=$(cli proj "$(att "$I" gone.mp4)" -- --build "$T/s6c2")
eq "S6 the next build tries again" "$(st <<<"$out")" "ready|"
eq "S6 ... and its alert is closed" "$(grep -c 'works again' "$ALERTS")" 1
newbox; seed '{"path":"doc.pdf"}'; G=$(rid); J=$(link "https://drive.google.com/file/d/$G/view")
out=$(cli proj "$J" -- --build "$T/s6d")
eq "S6 a Drive PDF" "$(st <<<"$out")" "unavailable|unavailable: not a video or audio file"
has "S6 a Drive PDF is terminal" "$(row video_media "gdrive:$G")" "unavailable attempts=1;reason=not a video or audio file;"
eq "S6 a Drive PDF: 0 alerts" "$(grep -c . "$ALERTS")" 0
pb=$(cli proj "$J" -- --replay-only --prompt-block triage)
has "S6 a Drive PDF in the block" "$pb" "not a video or audio file"; hasnt "S6 a Drive PDF: no ASK" "$pb" "ASK:"
newbox; out=$(cli proj "$(link "https://fathom.video/share/$(rid)")" -- --build "$T/s6e")
eq "S6 another kind keeps problem probe" "$(st <<<"$out")" "problem|probe"
seed '{"path":"v.mp4","title":"Call"}'
. "$H/bin/lib/vendor/ytdlp.sh"
cls() { printf '%s\n' "$1" > "$T/cls.err"; ytdlp_unavailable_reason "$T/cls.err" >/dev/null && echo unavailable || echo retry; }
eq "S6 needs a passcode" "$(cls 'ERROR: [zoom] x: This video is protected by a passcode, use the --video-password option')" unavailable
eq "S6 wrong passcode" "$(cls 'ERROR: [zoom] x: Wrong passcode')" unavailable
for l in 'ERROR: [zoom] x: HTTP Error 403: Forbidden' 'ERROR: HTTP Error 429: Too Many Requests' 'ERROR: Unable to extract file ID' \
         'WARNING: [zoom] x: wrong passcode' 'ERROR: Unable to download https://a.zoom.us/rec/share/x?pwd=[passcode]: timed out'; do
  eq "S6 is retried: $l" "$(cls "$l")" retry
done

# ═══ S7: audio with no picture ═════════════════════════════════════════════
for f in a.mp3 a.m4a c.mp3 c.m4a; do
  n="s7-$f"; uniq_media "$f" "$n"; newbox
  out=$(cli proj "$(att "$(rid)" "$n")" -- --build "$T/s7-$f")
  eq "S7 $f" "$(jq -c '.videos[0] | [.status, (.lines | length), (.points | length), .frames, .framesOmitted]' <<<"$out")" '["ready",1,1,[],[]]'
  eq "S7 $f no stills step, no alert" "$(grep -c '^stills ' "$VL") $(grep -c . "$ALERTS")" "0 0"
done
U="$(rid)"; U="${U:0:8}-${U:8:4}-${U:12:4}-${U:16:4}-${U:20:8}0000"; uniq_media a.m4a "$U"_.m4a; mv "$SRV/$U"_.m4a "$SRV/$U"; newbox
out=$(cli proj "$(link "https://github.com/user-attachments/assets/$U")" -- --build "$T/s7g")
eq "S7 an audio GitHub asset" "$(jq -c '.videos[0] | [.id, .status, .frames]' <<<"$out")" "[\"ghasset:$U\",\"ready\",[]]"
newbox; out=$(cli proj "$(link "https://fathom.video/share/$(rid)")" -- --build "$T/s7v")
eq "S7 a video still gets stills" "$(jq '.videos[0].frames | length' <<<"$out")" 2

# ═══ S8: four boards and the Issues lane ═══════════════════════════════════
for p in project-1 project-2 project-3 project-4; do
  printf 'FX_API_BASE=https://%s.fixture.invalid\nFX_INTERNAL_API_TOKEN=tok-fixture-%s\n' "$p" "$p" > "$H/env/$p.env"
  TK=$(rid); uniq_media a.mp3 "$TK.mp3"
  jq -nc --arg i "$(rid)" --arg n "$TK.mp3" --arg l "https://fathom.video/share/$(rid)" \
    '{ticket: {id: "t", title: "Fix it", description: ("Recording: " + $l)}, comments: [{body: "and a memo", attachments: [{id: $i, name: $n, type: "audio/mpeg", url: ("/files/" + $n)}]}]}' > "$SRV/tickets/$TK.json"
  newbox; : > "$SRV/config.log"
  out=$(env PATH="$T/stub:$PATH" HARNESS_VENDOR_FAKE_DIR="$T/fake" VIDEO_POINTS_MODEL=fixture-model DEEPGRAM_API_KEY=dg-fixture-key \
    bash "$H/bin/ticket-video-context.sh" "$p" "$TK" --build "$T/s8-$p" 2>>"$T/cli.err")
  eq "S8 $p" "$(jq -c '[.videos[] | [(.id | split(":")[0]), .status]]' "$T/s8-$p/video-context.json" 2>/dev/null)" '[["fathom","ready"],["att","ready"]]'
  has "S8 $p the attachment comes from the board with its token" "$(cat "$CALLS" "$SRV/config.log")" "curl https://$p.fixture.invalid/files/$TK.mp3"
  has "S8 $p token" "$(cat "$SRV/config.log")" "Bearer tok-fixture-$p"
done
VI=8$(( $(date +%s%N) % 100000000 + 100000000 )); newbox   # determinism: ok an id that only has to be new
jq -nc --arg u "https://vimeo.com/$VI/$VH" '{title: "Issue", body: ("Watch " + $u), user: {login: "client-fixture"}}' > "$T/issue.json"
mkdir -p "$T/s8-issue"
# shellcheck disable=SC2016
env PATH="$T/stub:$PATH" HARNESS_VENDOR_FAKE_DIR="$T/fake" VIDEO_POINTS_MODEL=fixture-model DEEPGRAM_API_KEY=dg-fixture-key \
  BUILD="$T/s8-issue" PROJECT=issues-fix TICKET=12 KEY=FX-12 ISSUE="$T/issue.json" \
  bash -c 'trk_gh_issue_number() { echo 12; }; gh_rest() { case "$2" in *comments*) echo "[]" ;; *) cat "$ISSUE" ;; esac; }
           . "$HARNESS/bin/lib/rb/video.sh" && rbv_prepare' >>"$T/cli.err" 2>&1
eq "S8 Issues lane" "$(jq -c '[.videos[] | [.id, .status, .source]]' "$T/s8-issue/video-context.json" 2>/dev/null)" "[[\"vimeo:$VI\",\"ready\",\"https://vimeo.com/$VI\"]]"
has "S8 Issues lane log" "$(cat "$T/s8-issue/pipeline.log" 2>/dev/null)" "video: fallback 1 videos"

echo "video-sources.bh-8846: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
