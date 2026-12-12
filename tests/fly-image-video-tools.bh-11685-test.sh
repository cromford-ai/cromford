#!/bin/bash
# tests/fly-image-video-tools.bh-11685-test.sh — BH-11685 (slice C1 of #10112):
# the pool image, the boxes and CI carry ffmpeg and a pinned, sha256-checked
# yt-dlp, so the video fallback (bin/lib/video-context.sh) can run.
#
#   D1  fly/Dockerfile has a bake-ffmpeg block, in the final stage
#   D2  bake-ffmpeg installs ffmpeg with apt and prints `ffmpeg -version`
#   D3  bake-ytdlp is in the final stage; its ARG pins equal bin/lib/ytdlp-pin.sh
#   D4  bake-ytdlp checks the sha256 and runs bake_verify yt-dlp
#   D5  the base and warm stages hold no ffmpeg and no YTDLP_ text
#   B1  bin/bootstrap-machine.sh sources lib/ytdlp-pin.sh, runs ytdlp_pin_ensure
#   B2  bootstrap installs ffmpeg behind `command -v ffmpeg`
#   B3  both new install lines end in `|| echo "WARN:` (no line stops bootstrap)
#   M1  both KNOWN_PUBLIC_CHECKSUMS sets (bin/share/mapping.py and the mirror's
#       overlay copy) hold YTDLP_PIN_SHA256, inside the set
#   C1  the rendered workflow's tests-shard job runs "infra: install ffmpeg
#       (apt)" before the traced `bin/test-trace-safety.sh --gate` step
#   C2  that step is guarded by bin/ci-tool-present.sh ffmpeg
#   C3  step body, ffmpeg present                         -> 0 installs
#   C4  step body, shard list names a suite with ffmpeg   -> 1 install
#   C5  step body, shard list with no ffmpeg suite        -> 0 installs
#   C6  step body, no shard list                          -> 1 install
#   P1  ytdlp_pin_ensure, pinned yt-dlp on PATH   -> rc 0, copied, 0 curl calls
#   P2  a nightly 2026.12.06.N on PATH            -> not the pin, 1 curl call
#   P3  asset with a wrong sha                    -> rc 1, nothing installed
#   P4  asset with the right sha at the pin       -> rc 0, <dest>/yt-dlp 0755
#   P5  right sha, wrong --version                -> rc 1, <dest>/yt-dlp removed
#   P6  python3 older than the pin needs          -> rc 1, 0 curl calls
#   P7  no dest dir                               -> rc 1, 0 curl calls
#   N1  an env value cannot move the pin
# No network: the download base is a file:// dir and a curl wrapper on PATH
# refuses every http(s) URL.
# Run from anywhere: tests/fly-image-video-tools.bh-11685-test.sh (exit 0 = all pass)
set -uo pipefail
. "$(dirname "$0")/lib/scratch.sh" || exit 1
DIR=$(cd "$(dirname "$0")/.." && pwd)
PIN_FILE="$DIR/bin/lib/ytdlp-pin.sh"
DOCKERFILE="$DIR/fly/Dockerfile"
WF="$DIR/.github/workflows/harness-ci.yml"
FRAG="$DIR/config/harness-ci/160-tests-shard/157-infra-install-ffmpeg-apt.yml"
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); }
bad() { FAIL=$((FAIL+1)); echo "FAIL: $1"; }
eq()  { if [ "$2" = "$3" ]; then ok; else bad "$1: expected '$3', got '$2'"; fi; }
has() { if grep -qF -- "$3" <<<"$2"; then ok; else bad "$1: '$3' not in: $(head -c 200 <<<"$2")"; fi; }

PIN_V=$(sed -n 's/^YTDLP_PIN_VERSION=//p' "$PIN_FILE" 2>/dev/null)
PIN_S=$(sed -n 's/^YTDLP_PIN_SHA256=//p' "$PIN_FILE" 2>/dev/null)
if [ -n "$PIN_V" ] && [[ "$PIN_S" =~ ^[0-9a-f]{64}$ ]]; then ok; else bad "setup: no pin in bin/lib/ytdlp-pin.sh"; fi

# The stage a line belongs to: the nearest `FROM` above it.
stage_of() { awk -v pat="$1" '/^FROM /{s=$0} index($0,pat)==1{print s; exit}' "$DOCKERFILE"; }
stage_body() { awk -v st="$1" '/^FROM /{f=($0 ~ st)} f{print}' "$DOCKERFILE"; }

# D1-D2 — bake-ffmpeg
FF=$(awk '/^# >>> bake-ffmpeg/{f=1} f{print} /^# <<< bake-ffmpeg/{exit}' "$DOCKERFILE")
[ -n "$FF" ] && ok || bad "D1: fly/Dockerfile has no bake-ffmpeg block"
eq "D1 stage of bake-ffmpeg" "$(stage_of '# >>> bake-ffmpeg')" "FROM base AS final"
has "D2 apt install" "$FF" "apt-get install -y --no-install-recommends ffmpeg"
grep -qE 'ffmpeg .*-version' <<<"$FF" && ok || bad "D2: bake-ffmpeg must print ffmpeg -version"

# D3-D4 — bake-ytdlp
YB=$(awk '/^# >>> bake-ytdlp/{f=1} f{print} /^# <<< bake-ytdlp/{exit}' "$DOCKERFILE")
[ -n "$YB" ] && ok || bad "D3: fly/Dockerfile has no bake-ytdlp block"
eq "D3 stage of bake-ytdlp" "$(stage_of '# >>> bake-ytdlp')" "FROM base AS final"
eq "D3 ARG YTDLP_VERSION" "$(sed -n 's/^ARG YTDLP_VERSION=//p' <<<"$YB")" "$PIN_V"
eq "D3 ARG YTDLP_SHA256" "$(sed -n 's/^ARG YTDLP_SHA256=//p' <<<"$YB")" "$PIN_S"
has "D4 sha check" "$YB" 'sha256sum -c'
has "D4 bake_verify" "$YB" 'bake_verify yt-dlp "$YTDLP_VERSION" yt-dlp --version'
# The sha check must come before the install line in the RUN body.
L_SHA=$(grep -n 'sha256sum -c' <<<"$YB" | head -1 | cut -d: -f1)
L_INS=$(grep -n 'install -m 755 /tmp/yt-dlp' <<<"$YB" | head -1 | cut -d: -f1)
if [ -n "$L_SHA" ] && [ -n "$L_INS" ] && [ "$L_SHA" -lt "$L_INS" ]; then ok; else bad "D4: sha256sum -c must run before the install"; fi

# D5 — negative: base and warm are not touched (a base change rebakes warm)
BASE_W=$(stage_body '^FROM ubuntu:'; stage_body '^FROM base AS warm')
[ -n "$BASE_W" ] && ok || bad "D5: could not read the base and warm stages"
if grep -qE 'ffmpeg|YTDLP_' <<<"$BASE_W"; then bad "D5: base or warm stage names ffmpeg or YTDLP_"; else ok; fi

# B1-B3 — bin/bootstrap-machine.sh installs both on the boxes
BOOT="$DIR/bin/bootstrap-machine.sh"
has "B1 sources the pin lib" "$(cat "$BOOT")" '. "$HERE/lib/ytdlp-pin.sh"'
Y_LINE=$(grep -E '^[[:space:]]*ytdlp_pin_ensure /usr/local/bin' "$BOOT")
eq "B1 ytdlp_pin_ensure lines" "$(grep -c . <<<"$Y_LINE")" 1
F_LINE=$(grep -E 'apt-get install .*ffmpeg' "$BOOT")
eq "B2 ffmpeg install lines" "$(grep -c . <<<"$F_LINE")" 1
has "B2 guard" "$F_LINE" 'command -v ffmpeg >/dev/null ||'
for l in "$Y_LINE" "$F_LINE"; do
  if grep -qE '\|\| echo "WARN:[^"]*"$' <<<"$l"; then ok; else bad "B3: install line must end in || echo \"WARN: ...\": $l"; fi
done
has "B3 ffmpeg reason" "$F_LINE" 'tool-missing:ffmpeg'
has "B3 yt-dlp reason" "$Y_LINE" 'tool-missing:yt-dlp'

# M1 — the pin sha is a known public checksum in both copies of the set.
# Only the lines between `KNOWN_PUBLIC_CHECKSUMS = {` and its closing `}` count.
kpc_set() { awk '/^KNOWN_PUBLIC_CHECKSUMS = \{/{f=1; next} f && /^\}/{exit} f{print}' "$1"; }
for m in "$DIR/bin/share/mapping.py" "$DIR/bin/share/overlay/tests/no-client-identifiers-test.sh"; do
  SET=$(kpc_set "$m")
  if [ -n "$SET" ]; then ok; else bad "M1: no KNOWN_PUBLIC_CHECKSUMS set in ${m#"$DIR"/}"; fi
  if [ -n "$PIN_S" ] && grep -qE "^[[:space:]]*[\"']${PIN_S}[\"'],?[[:space:]]*$" <<<"$SET"; then ok; else bad "M1: ${m#"$DIR"/} KNOWN_PUBLIC_CHECKSUMS lacks the yt-dlp pin sha"; fi
done

# C1-C2 — the rendered workflow
JOB=$(awk '/^  tests-shard:$/{f=1; print; next} f && /^  [A-Za-z0-9_-]+:$/{exit} f{print}' "$WF")
L_FF=$(grep -n 'name: "infra: install ffmpeg (apt)"' <<<"$JOB" | head -1 | cut -d: -f1)
L_TR=$(grep -n 'bin/test-trace-safety.sh --gate' <<<"$JOB" | head -1 | cut -d: -f1)
if [ -n "$L_FF" ] && [ -n "$L_TR" ] && [ "$L_FF" -lt "$L_TR" ]; then ok; else bad "C1: tests-shard must run the ffmpeg step before the --gate suite step (ffmpeg=${L_FF:-none} gate=${L_TR:-none})"; fi
STEP=$(awk '/name: "infra: install ffmpeg \(apt\)"/{f=1; print; next} f && /^      - name:/{exit} f{print}' <<<"$JOB")
has "C2 guard" "$STEP" 'if bin/ci-tool-present.sh ffmpeg; then exit 0; fi'

# C3-C6 — the step body from the fragment, run under stubs on a scratch tree
BODY=$(awk '/^        run: \|/{f=1; next} f{sub(/^          /, ""); print}' "$FRAG" 2>/dev/null)
[ -n "$BODY" ] && ok || bad "C3: no run body in $FRAG"
R="$T/ci"; mkdir -p "$R/bin" "$R/tests" "$R/stub" "$R/rt"
cat > "$R/bin/ci-tool-present.sh" <<'EOF'
#!/bin/bash
[ -f "$CI_STATE/ffmpeg-present" ]
EOF
cat > "$R/bin/ci-apt-update.sh" <<'EOF'
#!/bin/bash
echo update >> "$CI_STATE/apt.log"
EOF
cat > "$R/stub/sudo" <<'EOF'
#!/bin/bash
echo "$*" >> "$CI_STATE/apt.log"
case "$*" in *install*ffmpeg*) : > "$CI_STATE/ffmpeg-present" ;; esac
EOF
chmod +x "$R/bin/"*.sh "$R/stub/sudo"
cp "$DIR/tests/video-fallback.bh-10112-test.sh" "$DIR/tests/gitleaks-images.bh-5789-test.sh" "$R/tests/"
run_step() {  # <case> <ffmpeg present 0|1> <list content, or -none->
  local st="$T/ci-st-$1"; mkdir -p "$st"; rm -f "$R/rt/shard-list.txt"
  [ "$2" = 1 ] && : > "$st/ffmpeg-present"
  [ "$3" = "-none-" ] || printf '%s\n' "$3" > "$R/rt/shard-list.txt"
  [ -n "$BODY" ] || { echo 98; return; }
  ( cd "$R" && CI_STATE="$st" RUNNER_TEMP="$R/rt" PATH="$R/stub:$PATH" bash -c "$BODY" ) >"$st/out" 2>&1
  echo "$?"
}
installs() { local n=0; [ -f "$T/ci-st-$1/apt.log" ] && n=$(grep -c 'apt-get install' "$T/ci-st-$1/apt.log"); echo "$n"; }
eq "C3 rc" "$(run_step c3 1 tests/video-fallback.bh-10112-test.sh)" 0
eq "C3 installs" "$(installs c3)" 0
eq "C4 rc" "$(run_step c4 0 "$(printf 'tests/gitleaks-images.bh-5789-test.sh\ntests/video-fallback.bh-10112-test.sh')")" 0
eq "C4 installs" "$(installs c4)" 1
has "C4 apt update before install" "$(head -1 "$T/ci-st-c4/apt.log" 2>/dev/null)" "update"
eq "C5 rc" "$(run_step c5 0 tests/gitleaks-images.bh-5789-test.sh)" 0
eq "C5 installs" "$(installs c5)" 0
has "C5 says why" "$(cat "$T/ci-st-c5/out" 2>/dev/null)" "ffmpeg: no suite of this shard needs it"
eq "C6 rc" "$(run_step c6 0 -none-)" 0
eq "C6 installs" "$(installs c6)" 1

# P1-P7 — ytdlp_pin_ensure, no network
REL="$T/rel"; FB="$T/fakebin"; mkdir -p "$REL/$PIN_V" "$FB"
REAL_CURL=$(command -v curl)
cat > "$FB/curl" <<EOF
#!/bin/bash
echo "curl \$*" >> "\$CURL_LOG"
for a in "\$@"; do case "\$a" in http://*|https://*) echo "test curl: refused \$a" >&2; exit 7 ;; esac; done
exec "$REAL_CURL" "\$@"
EOF
# A yt-dlp that is not there: --version fails, so ci-tool-present reads absent
# even on a box that has a real yt-dlp later on PATH.
printf '#!/bin/sh\nexit 127\n' > "$FB/yt-dlp"
chmod +x "$FB/curl" "$FB/yt-dlp"
fake_asset() { printf '#!/bin/sh\necho %s\n' "$1" > "$2"; }
curls() { local n=0; [ -f "$1" ] && n=$(grep -c '^curl ' "$1"); echo "$n"; }
# <case> <PATH prefix dir> [sha override]; prints rc; dest is $T/dest-<case>
ensure() {
  local c="$1" pre="$2" sha="${3:-}" d="$T/dest-$1"
  [ "$c" = p7 ] || mkdir -p "$d"
  (
    export CURL_LOG="$T/curl-$c.log" YTDLP_PIN_BASE="file://$REL" PATH="$pre:$FB:$PATH"
    # shellcheck source=bin/lib/ytdlp-pin.sh
    . "$PIN_FILE" || exit 99
    [ -z "$sha" ] || YTDLP_PIN_SHA256="$sha"
    ytdlp_pin_ensure "$d"
  ) 2>"$T/err-$c"
  echo "$?"
}
# P1: the pin on PATH
mkdir -p "$T/p1bin"; fake_asset "$PIN_V" "$T/p1bin/yt-dlp"; chmod +x "$T/p1bin/yt-dlp"
eq "P1 rc" "$(ensure p1 "$T/p1bin")" 0
[ -x "$T/dest-p1/yt-dlp" ] && ok || bad "P1: <dest>/yt-dlp not installed"
eq "P1 curls" "$(curls "$T/curl-p1.log")" 0
# P2: a nightly is not the pin; it downloads (the release dir is empty here)
mkdir -p "$T/p2bin"; fake_asset "$PIN_V.123456" "$T/p2bin/yt-dlp"; chmod +x "$T/p2bin/yt-dlp"
eq "P2 rc" "$(ensure p2 "$T/p2bin")" 1
eq "P2 curls" "$(curls "$T/curl-p2.log")" 1
# P3: wrong sha (the real pin's sha against a fake asset)
fake_asset "$PIN_V" "$REL/$PIN_V/yt-dlp"
eq "P3 rc" "$(ensure p3 "$T/none")" 1
has "P3 reason" "$(cat "$T/err-p3")" "sha256 mismatch"
[ ! -e "$T/dest-p3/yt-dlp" ] && ok || bad "P3: <dest>/yt-dlp exists after a sha mismatch"
eq "P3 temp files" "$(find "$T/dest-p3" -name '.yt-dlp.*' | wc -l | tr -d ' ')" 0
# P4: right sha, right version
GOOD=$(sha256sum "$REL/$PIN_V/yt-dlp" | cut -d' ' -f1)
eq "P4 rc" "$(ensure p4 "$T/none" "$GOOD")" 0
eq "P4 mode" "$(stat -c %a "$T/dest-p4/yt-dlp" 2>/dev/null)" 755
eq "P4 version" "$("$T/dest-p4/yt-dlp" --version 2>/dev/null)" "$PIN_V"
eq "P4 curls" "$(curls "$T/curl-p4.log")" 1
# P5: right sha, wrong version
fake_asset 2026.11.01 "$REL/$PIN_V/yt-dlp"
OLD=$(sha256sum "$REL/$PIN_V/yt-dlp" | cut -d' ' -f1)
eq "P5 rc" "$(ensure p5 "$T/none" "$OLD")" 1
[ ! -e "$T/dest-p5/yt-dlp" ] && ok || bad "P5: <dest>/yt-dlp left after a version mismatch"
# P6: python3 too old
mkdir -p "$T/p6bin"; printf '#!/bin/sh\necho 3.9\n' > "$T/p6bin/python3"; chmod +x "$T/p6bin/python3"
eq "P6 rc" "$(ensure p6 "$T/p6bin" "$OLD")" 1
has "P6 reason" "$(cat "$T/err-p6")" "needs python3 >="
eq "P6 curls" "$(curls "$T/curl-p6.log")" 0
# P7: no dest dir
eq "P7 rc" "$(ensure p7 "$T/none")" 1
eq "P7 curls" "$(curls "$T/curl-p7.log")" 0

# N1 — the pin is assigned, not defaulted
eq "N1 version" "$(YTDLP_PIN_VERSION=9.9.9 bash -c '. "$1"; echo "$YTDLP_PIN_VERSION"' _ "$PIN_FILE")" "$PIN_V"
eq "N1 sha" "$(YTDLP_PIN_SHA256=fixture bash -c '. "$1"; echo "$YTDLP_PIN_SHA256"' _ "$PIN_FILE")" "$PIN_S"

echo "fly-image-video-tools: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
