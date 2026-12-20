#!/bin/bash
# tests/video-seams.bh-8844-test.sh — the Deepgram and yt-dlp seams after
# BH-8844 (bin/lib/vendor/deepgram.sh, bin/lib/vendor/ytdlp.sh).
#   S1  real mode through a curl stub on PATH: the `-K -` config asks for
#       model=nova-3, diarize=true, utterances=true, smart_format=true, and the
#       key is in no argv
#   S2  DG_RAW_OUT gets the raw answer body: the seed in fake mode, the curl
#       body in real mode; a failed call leaves no raw file
#   S3  an utterance with a numeric speaker prints `S<n>: ` before its words;
#       the BH-10112 seed (no speaker) prints none
#   S4  the yt-dlp unavailable classifier: every must-match line of the plan's
#       `## Failure modes` gives rc 4, the reason on stderr and in <out>.why;
#       every must-not-match line stays rc 1 with no .why. Through a fake
#       yt-dlp on PATH that prints the line and exits 1. The real call asks
#       for the title file (--no-simulate --print-to-file title <out>.title)
#   S5  fake seed {"fetch":{"unavailable":"<reason>"}}: rc 4 and <out>.why
#   S6  fake seed key title writes <out>.title beside the media
#   S7  the env template render (bin/render-env-example.sh) carries the key
#       line #DEEPGRAM_API_KEY= and names bin/lib/video-context.sh
# No network call: S1 runs a curl stub, S4 a yt-dlp stub, the other cases use
# the seeds.
# Run: HARNESS_TEST_SANDBOX=1 bash tests/video-seams.bh-8844-test.sh
set -uo pipefail
. "$(dirname "$0")/lib/scratch.sh" || exit 1
DIR=$(cd "$(dirname "$0")/.." && pwd)
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); }
bad() { FAIL=$((FAIL+1)); echo "FAIL: $1"; }
eq()  { if [ "$2" = "$3" ]; then ok; else bad "$1: expected '$3', got '$2'"; fi; }
has() { if grep -qF -- "$3" <<<"$2"; then ok; else bad "$1: '$3' not in: $2"; fi; }
hasnt() { if grep -qF -- "$3" <<<"$2"; then bad "$1: '$3' must not be in: $2"; else ok; fi; }
# shellcheck source=../bin/lib/vendor/deepgram.sh
. "$DIR/bin/lib/vendor/deepgram.sh" || exit 1
# shellcheck source=../bin/lib/vendor/ytdlp.sh
. "$DIR/bin/lib/vendor/ytdlp.sh" || exit 1

mkdir -p "$T/bin" "$T/seed" "$T/seed-spk"
printf 'RIFF....WAVEfmt fake audio bytes\n' > "$T/a.wav"
DG_TEST_KEY="dg-secret-$$-key"; export DG_TEST_KEY

# ── S1: the real call's config, through a curl stub ─────────────────────────
cat > "$T/bin/curl" <<'EOF'
#!/bin/bash
# stub curl: keep argv and the -K - config, write the canned body to -o
printf '%s\n' "$@" > "$STUB_DIR/curl.argv"
out=""; prev=""
for a in "$@"; do [ "$prev" = -o ] && out="$a"; prev="$a"; done
cat > "$STUB_DIR/curl.cfg"
[ -n "$out" ] && cp "$STUB_DIR/body.json" "$out"
printf '%s' "${STUB_CODE:-200}"
EOF
chmod +x "$T/bin/curl"
printf '%s\n' '{"metadata":{"request_id":"stub-1","duration":3.5},"results":{"utterances":[{"start":1.25,"transcript":"stub words","speaker":0}]}}' > "$T/body.json"
out=$(PATH="$T/bin:$PATH" STUB_DIR="$T" HARNESS_VENDOR_FAKE=0 DG_RAW_OUT="$T/raw-real.json" \
      deepgram_transcribe DG_TEST_KEY "$T/a.wav" 30 2>"$T/s1.err"); rc=$?
eq "S1 rc" "$rc" 0
cfg=$(cat "$T/curl.cfg" 2>/dev/null); argv=$(cat "$T/curl.argv" 2>/dev/null)
url=$(sed -n 's/^url = "\(.*\)"$/\1/p' <<<"$cfg")
has "S1 host" "$url" "https://api.deepgram.com/v1/listen?"
for p in model=nova-3 diarize=true utterances=true smart_format=true punctuate=true; do
  if tr '?&' '\n\n' <<<"$url" | grep -qx -- "$p"; then ok; else bad "S1 url param $p missing: $url"; fi
done
has "S1 key in config" "$cfg" "Authorization: Token $DG_TEST_KEY"
hasnt "S1 key not in argv" "$argv" "$DG_TEST_KEY"
has "S1 config read from stdin" "$argv" "-K"
eq "S1 line" "$out" "$(printf '1.25\tS0: stub words')"
# S2 (real mode half): the raw file is the curl body, byte for byte
if cmp -s "$T/body.json" "$T/raw-real.json"; then ok; else bad "S2 real: DG_RAW_OUT differs from the curl body"; fi
# a failed real call writes no raw file
rm -f "$T/raw-fail.json"
PATH="$T/bin:$PATH" STUB_DIR="$T" STUB_CODE=500 HARNESS_VENDOR_FAKE=0 DG_RAW_OUT="$T/raw-fail.json" \
  deepgram_transcribe DG_TEST_KEY "$T/a.wav" 30 >/dev/null 2>&1; rc=$?
eq "S2 failed call rc" "$rc" 1
if [ -e "$T/raw-fail.json" ]; then bad "S2 a failed call left a raw file"; else ok; fi

# ── S2: fake mode, the raw file equals the seed body ────────────────────────
cp "$DIR/tests/fixtures/vendor-fake/deepgram.json" "$T/seed/deepgram.json"
out=$(HARNESS_VENDOR_FAKE=1 HARNESS_VENDOR_FAKE_DIR="$T/seed" DG_RAW_OUT="$T/raw-fake.json" \
      deepgram_transcribe DG_TEST_KEY "$T/a.wav" 2>"$T/s2.err"); rc=$?
eq "S2 fake rc" "$rc" 0
# TEST-CHANGE (BH-11826): compare the 2 seed keys (metadata, results) with their full nested values, not the whole document.
want=$(jq -cS '.transcribe | {metadata, results}' "$T/seed/deepgram.json")
got=$(jq -cS '{metadata, results}' "$T/raw-fake.json" 2>/dev/null)
eq "S2 raw = seed" "$got" "$want"
# no DG_RAW_OUT: no stray file in the work dir
ls "$T"/raw-* > "$T/raw-list.txt" 2>/dev/null
eq "S2 raw files" "$(wc -l < "$T/raw-list.txt" | tr -d ' ')" 2

# ── S3: speaker prefix ──────────────────────────────────────────────────────
# the BH-10112 seed has no speaker: the lines do not change
eq "S3 no speaker" "$out" "$(printf '0.5\tThis screen is the members list.\n4.0\tMake the total match the rows.')"
cat > "$T/seed-spk/deepgram.json" <<'EOF'
{"transcribe": {"metadata": {"duration": 9.0}, "results": {"utterances": [
  {"start": 0.5, "transcript": "Hello from one.", "speaker": 1},
  {"start": 3.0, "transcript": "Hello from zero.", "speaker": 0},
  {"start": 6.0, "transcript": "No speaker here."},
  {"start": 7.0, "transcript": "Odd speaker value.", "speaker": "x"}
]}}}
EOF
out=$(HARNESS_VENDOR_FAKE=1 HARNESS_VENDOR_FAKE_DIR="$T/seed-spk" deepgram_transcribe DG_TEST_KEY "$T/a.wav" 2>&1); rc=$?
eq "S3 rc" "$rc" 0
eq "S3 lines" "$out" "$(printf '0.5\tS1: Hello from one.\n3.0\tS0: Hello from zero.\n6.0\tNo speaker here.\n7.0\tOdd speaker value.')"

# ── S4: the unavailable classifier, through a fake yt-dlp on PATH ───────────
mkdir -p "$T/ybin" "$T/y"
cat > "$T/ybin/yt-dlp" <<'STUB'
#!/bin/bash
# stub yt-dlp: keep argv, print $YT_LINE on stderr, exit $YT_RC; on rc 0 write
# the media to the -o name and the title to the --print-to-file name
printf '%s\n' "$@" > "$STUB_DIR/ytdlp.argv"
out=""; tf=""; prev=""; prev2=""
for a in "$@"; do
  [ "$prev" = -o ] && out="$a"
  [ "$prev2" = --print-to-file ] && [ "$prev" = title ] && tf="$a"
  prev2="$prev"; prev="$a"
done
[ -n "${YT_LINE:-}" ] && printf '%s\n' "$YT_LINE" >&2
if [ "${YT_RC:-1}" = 0 ]; then
  printf 'mp4 bytes\n' > "$out"
  [ -n "$tf" ] && printf 'Stub title\n' >> "$tf"
fi
exit "${YT_RC:-1}"
STUB
chmod +x "$T/ybin/yt-dlp"
yrun() { # yrun <line> <rc> -> sets YRC, YERR; the out file is $T/y/v.mp4
  rm -f "$T/y/"*
  YERR=$(PATH="$T/ybin:$PATH" STUB_DIR="$T" YT_LINE="$1" YT_RC="$2" HARNESS_VENDOR_FAKE=0 \
         ytdlp_fetch "https://www.loom.com/share/abc123" "$T/y/v.mp4" 30 2>&1 >/dev/null); YRC=$?
}
while IFS='|' read -r want line; do
  [ -n "$line" ] || continue
  yrun "$line" 1
  eq "S4 rc for: $line" "$YRC" 4
  has "S4 .why for: $line" "$(cat "$T/y/v.mp4.why" 2>/dev/null)" "$want"
  has "S4 stderr for: $line" "$YERR" "$want"
  if [ -e "$T/y/v.mp4" ]; then bad "S4 a media file for: $line"; else ok; fi
done <<'ROWS'
This video is private|ERROR: [Loom] abc: This video is private
Private video|ERROR: [youtube] x: Private video. Sign in if you've been granted access to this video
password protected|ERROR: [Loom] abc: This video is password protected
Video unavailable|ERROR: [youtube] x: Video unavailable
has been removed|ERROR: [youtube] x: This video has been removed by the uploader
HTTP Error 404|ERROR: Unable to download webpage: HTTP Error 404: Not Found
ROWS
while IFS= read -r line; do
  [ -n "$line" ] || continue
  yrun "$line" 1
  eq "S4 must not match, rc for: $line" "$YRC" 1
  if [ -e "$T/y/v.mp4.why" ]; then bad "S4 must not match, .why for: $line"; else ok; fi
done <<'ROWS'
ERROR: [youtube] x: Sign in to confirm you're not a bot
ERROR: Unable to download webpage: HTTP Error 429: Too Many Requests
ERROR: Unable to download webpage: HTTP Error 403: Forbidden
ERROR: Unable to download webpage: HTTP Error 500
ERROR: unable to extract video url
ERROR: Unable to download webpage: <urlopen error [Errno -3] Temporary failure in name resolution>
WARNING: [Loom] abc: this video is private
[download] Destination: https://example.com/private-notes/video unavailable
ROWS
# the classifier reads ERROR: lines only, case-insensitive, and ignores the rest
printf 'WARNING: Private video\n[info] video unavailable\nERROR: [Loom] abc: THIS VIDEO IS PRIVATE\n' > "$T/cls.err"
eq "S4 classifier case" "$(ytdlp_unavailable_reason "$T/cls.err")" "THIS VIDEO IS PRIVATE"
printf 'WARNING: Private video\n' > "$T/cls2.err"
ytdlp_unavailable_reason "$T/cls2.err" >/dev/null; eq "S4 classifier warning rc" "$?" 1
ytdlp_unavailable_reason "$T/no-such.err" >/dev/null; eq "S4 classifier missing file rc" "$?" 1
# a good download: rc 0, the title file, and the real call asked for it
yrun "" 0
eq "S4 ok rc" "$YRC" 0
eq "S4 ok title" "$(cat "$T/y/v.mp4.title" 2>/dev/null)" "Stub title"
argv=$(cat "$T/ytdlp.argv" 2>/dev/null)
has "S4 argv --no-simulate" "$argv" "--no-simulate"
has "S4 argv --print-to-file" "$argv" "--print-to-file"
has "S4 argv title file" "$argv" "$T/y/v.mp4.title"
if [ -e "$T/y/v.mp4.why" ]; then bad "S4 ok left a .why"; else ok; fi

# ── S5: fake seed unavailable ───────────────────────────────────────────────
mkdir -p "$T/seed-un" "$T/seed-ti"
printf '%s\n' '{"fetch": {"unavailable": "This video is private"}}' > "$T/seed-un/ytdlp.json"
rm -f "$T/y/"*
err=$(HARNESS_VENDOR_FAKE=1 HARNESS_VENDOR_FAKE_DIR="$T/seed-un" \
      ytdlp_fetch "https://www.loom.com/share/abc123" "$T/y/v.mp4" 2>&1 >/dev/null); rc=$?
eq "S5 rc" "$rc" 4
eq "S5 .why" "$(cat "$T/y/v.mp4.why" 2>/dev/null)" "This video is private"
has "S5 stderr" "$err" "This video is private"
if [ -e "$T/y/v.mp4" ]; then bad "S5 a media file"; else ok; fi

# ── S6: fake seed title ─────────────────────────────────────────────────────
printf 'mp4 bytes\n' > "$T/seed-ti/clip.mp4"
printf '%s\n' '{"fetch": {"path": "clip.mp4", "title": "Members list walk-through"}}' > "$T/seed-ti/ytdlp.json"
rm -f "$T/y/"*
HARNESS_VENDOR_FAKE=1 HARNESS_VENDOR_FAKE_DIR="$T/seed-ti" \
  ytdlp_fetch "https://www.loom.com/share/abc123" "$T/y/v.mp4" 2>"$T/s6.err"; rc=$?
eq "S6 rc" "$rc" 0
eq "S6 title" "$(cat "$T/y/v.mp4.title" 2>/dev/null)" "Members list walk-through"
if [ -s "$T/y/v.mp4" ]; then ok; else bad "S6 no media file"; fi
# the BH-10112 seed has no title: no title file
cp "$DIR/tests/fixtures/vendor-fake/ytdlp.json" "$T/seed-ti/ytdlp.json"
printf 'mp4 bytes\n' > "$T/seed-ti/ytdlp-sample.mp4"
rm -f "$T/y/"*
HARNESS_VENDOR_FAKE=1 HARNESS_VENDOR_FAKE_DIR="$T/seed-ti" \
  ytdlp_fetch "https://www.loom.com/share/abc123" "$T/y/v.mp4" 2>"$T/s6b.err"; rc=$?
eq "S6 no-title rc" "$rc" 0
if [ -e "$T/y/v.mp4.title" ]; then bad "S6 a title file with no title seed"; else ok; fi

# ── S7: the key's env template ──────────────────────────────────────────────
render=$(bash "$DIR/bin/render-env-example.sh" --root "$DIR" 2>"$T/s7.err"); rc=$?
eq "S7 render rc" "$rc" 0
if grep -qx '#DEEPGRAM_API_KEY=' <<<"$render"; then ok; else bad "S7 no '#DEEPGRAM_API_KEY=' line in the env template render"; fi
if grep -qF 'bin/lib/video-context.sh' <<<"$render"; then ok; else bad "S7 the env template render names no bin/lib/video-context.sh"; fi

echo "video-seams.bh-8844: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
