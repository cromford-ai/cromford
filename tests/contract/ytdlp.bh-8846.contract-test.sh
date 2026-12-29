#!/bin/bash
# contract-test
# tests/contract/ytdlp.bh-8846.contract-test.sh — the pinned yt-dlp and the
# links that vc_scan_links builds (BH-8846; iron law BH-7563 rule 4). Not in the
# PR loop `tests/*.sh tests/mc/*.sh`: .github/workflows/vendor-contract.yml runs
# it on main, nightly, and on a PR that touches bin/lib/vendor/** or
# tests/contract/**.
#   C1  the URL built for each source is claimed by the expected extractor of
#       the pin (the extractor list, no network)
#   C2  `--config-locations -` takes --video-password and the URL from stdin (no
#       network: the proxy is a closed local port)
#   C3  a Vimeo video that does not exist never gives rc 0
#   C4  one VENDOR_CALL_LOG line per real call
# A vendor failure is not a code failure (rule 7): when yt-dlp cannot be
# installed the suite prints `SKIP vendor: <reason>`, writes one
# bin/lane-alert.sh --severity warn line, prints a ::warning:: and exits 0.
# Run: bash tests/contract/ytdlp.bh-8846.contract-test.sh
set -uo pipefail
exec </dev/null
DIR=$(cd "$(dirname "$0")/../.." && pwd)
W=$(mktemp -d "${TMPDIR:-/tmp}/ytdlp-contract.XXXXXX") || exit 1
trap 'rm -rf "$W"' EXIT
export PYTHONDONTWRITEBYTECODE=1
export HARNESS_VENDOR_FAKE=0 HARNESS="$W"
. "$DIR/bin/lib/video-context.sh" || exit 1
. "$DIR/bin/lib/vendor/ytdlp.sh" || exit 1
. "$DIR/bin/lib/ytdlp-pin.sh" || exit 1
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); }
bad() { FAIL=$((FAIL+1)); echo "FAIL: $1"; }
eq()  { if [ "$2" = "$3" ]; then ok; else bad "$1: expected '$3', got '$2'"; fi; }
skip() {
  echo "SKIP vendor: $1"
  HARNESS="$DIR" HARNESS_ENV_DIR="$DIR/env" "$DIR/bin/lane-alert.sh" --severity warn --id vendor-contract-ytdlp \
    vendor-contract "yt-dlp contract suite skipped: $1" >/dev/null 2>&1
  echo "::warning::yt-dlp contract suite skipped: $1"
  exit 0
}
mkdir -p "$W/bin"
why=$(ytdlp_pin_ensure "$W/bin" 2>&1) || skip "$why"
export PATH="$W/bin:$PATH"

# C1 — the scan's own output against the pin's extractors. The ids have the
# shape of real ones; none is fetched.
ZID="hkUk5Zxcga0nkyNGhVCRfzkA2gX_mzgS3LpTxEEWJz9Y_QpIQ4mZFOUx7KZRZDQA.9LGQBdqmDAYgiZ_8"
LID=$(printf '%s' fixture | md5sum | cut -c1-32)
jq -nc --arg z "$ZID" --arg l "$LID" '{title: "t", body: ([("https://www.loom.com/share/" + $l),
  "https://youtu.be/BaW_jenozKc", "https://drive.google.com/file/u/1/d/0ByeS4oOUV-49Zzh4R1J6R09zazQ/edit?pli=1",
  ("https://us02web.zoom.us/rec/share/" + $z + "?pwd=fixture"), "https://fathom.video/share/G9mkjkspnohVVZ_L5nrsoPycyWcB8y7s?tab=summary",
  "https://player.vimeo.com/video/739142608?h=ab12cd34ef"] | join(" and ")), comments: []}' > "$W/t.json"
vc_scan_links "$W/t.json" | cut -f2,3 > "$W/links"
eq "C1 six links" "$(grep -c . "$W/links")" 6
got=$(python3 -I - "$W/bin/yt-dlp" "$W/links" <<'PY'
import sys
sys.path.insert(0, sys.argv[1])
from yt_dlp.extractor import gen_extractor_classes
ies = [ie for ie in gen_extractor_classes()]
for line in open(sys.argv[2], encoding="utf-8"):
    kind, url = line.rstrip("\n").split("\t")
    print(kind, next(ie.__name__ for ie in ies if ie.suitable(url)))
PY
)
eq "C1 extractors" "$got" "$(printf '%s\n' 'loom LoomIE' 'youtube YoutubeIE' 'gdrive GoogleDriveIE' 'zoom ZoomIE' 'fathom FathomIE' 'vimeo VimeoIE')"

# C2 — the config on stdin, made by the seam.
cfg=$(printf '%s' "https://zoom.us/rec/share/$ZID?pwd=Se%23cret" | _ytdlp_passcode_config)
out=$(printf '%s\n' "$cfg" | timeout 60 yt-dlp --ignore-config --simulate --verbose --proxy http://127.0.0.1:9 --retries 0 --extractor-retries 0 --config-locations - 2>&1)
grep -qF "'--video-password', 'PRIVATE'" <<<"$out" && ok || bad "C2 the passcode option was not read from stdin: $out"
grep -qF "[zoom] $ZID" <<<"$out" && ok || bad "C2 the URL was not read from stdin: $out"

# C3, C4 — one real call.
export VENDOR_CALL_LOG="$W/calls.log"; : > "$VENDOR_CALL_LOG"
ytdlp_fetch "https://vimeo.com/999999999999" "$W/none.mp4" 120 2>"$W/err"; rc=$?
case "$rc" in 1|4) ok ;; *) bad "C3 a video that does not exist: rc $rc, $(cat "$W/err")" ;; esac
[ ! -e "$W/none.mp4" ] && ok || bad "C3 a file for a video that does not exist"
eq "C4 one real call logged" "$(grep -c ' ytdlp fetch$' "$VENDOR_CALL_LOG")" 1

echo "ytdlp-contract: $PASS passed, $FAIL failed"
[ "$FAIL" = 0 ]
