#!/bin/bash
# bin/lib/ytdlp-pin.sh — the yt-dlp the video fallback (bin/lib/video-context.sh,
# through bin/lib/vendor/ytdlp.sh) runs: pinned, and checked against a sha256
# literal before it is installed. Sourced, never executed; sourcing it only
# sets the pins and defines one function.
#
#   ytdlp_pin_ensure <dest-dir>   put an executable yt-dlp at exactly the pin
#                                 in <dest-dir>. rc 0, or rc 1 with a one-line
#                                 `ytdlp-pin: <reason>` on stderr.
#
# THE PIN HAS THREE COPIES: this file, fly/Dockerfile's bake-ytdlp layer, and
# the sha in bin/share/mapping.py KNOWN_PUBLIC_CHECKSUMS. The Dockerfile build
# context is fly/ and cannot read this file, so the copies stay literal, and
# tests/fly-image-video-tools.bh-11685-test.sh (D3, M1) fails when they differ.
# A version bump moves all three together. The asset is the release's
# platform-independent zipapp `yt-dlp` (python3, x86_64 and aarch64), and the
# sha is checked against the release's own SHA2-256SUMS when the pin moves.
#
# They are assigned, not defaulted, so no environment variable can move the pin.
YTDLP_PIN_VERSION=2026.12.06
YTDLP_PIN_SHA256=72dc239eb5d7706361f166198753981d5353ef2d44672d0a5034a57ce595b26d
YTDLP_PIN_ASSET=yt-dlp
# The oldest python3 the pinned zipapp runs on (PyPI requires_python of the
# release). A fact of the pinned asset, so it moves with the pin.
YTDLP_PIN_PYTHON_MIN=3.11

# In order: the pinned yt-dlp already on PATH (no network); otherwise download
# the release asset, check its sha256, install it and check its --version. The
# download lands in a pid-named temp file in <dest-dir> and is renamed into
# place, so two calls never read each other's partial file. There is no cache:
# the asset is about 3 MB and this runs at install time only.
#
# Environment:
#   YTDLP_PIN_BASE       release download base (test seam: a file:// dir). The
#                        sha check binds the bytes whatever the base.
#   YTDLP_PIN_TIMEOUT_S  download timeout, whole seconds. Fallback 120: twice
#                        the gitleaks-pin bound for an asset a third its size.
#                        An env knob, not a settings row: bootstrap runs before
#                        the box can read settings.
ytdlp_pin_ensure() {
  local dest="${1:-}" v="$YTDLP_PIN_VERSION" present pyv base tmo tmp
  [ -n "$dest" ] && [ -d "$dest" ] || { echo "ytdlp-pin: no dest dir ('$dest')" >&2; return 1; }
  present="$(dirname "${BASH_SOURCE[0]}")/../ci-tool-present.sh"
  if bash "$present" yt-dlp "$v" >/dev/null 2>&1; then
    [ "$(command -v yt-dlp)" = "$dest/yt-dlp" ] && return 0
    cp "$(command -v yt-dlp)" "$dest/yt-dlp" && chmod 0755 "$dest/yt-dlp" && return 0
    echo "ytdlp-pin: could not copy the yt-dlp on PATH into $dest" >&2; return 1
  fi
  pyv=$(python3 -c 'import sys; print("%d.%d" % sys.version_info[:2])' 2>/dev/null) || pyv=""
  if ! [[ "$pyv" =~ ^([0-9]+)\.([0-9]+)$ ]] \
     || (( BASH_REMATCH[1] * 1000 + BASH_REMATCH[2] < ${YTDLP_PIN_PYTHON_MIN%%.*} * 1000 + ${YTDLP_PIN_PYTHON_MIN#*.} )); then
    echo "ytdlp-pin: yt-dlp $v needs python3 >= $YTDLP_PIN_PYTHON_MIN (found: ${pyv:-none})" >&2; return 1
  fi
  base="${YTDLP_PIN_BASE:-https://github.com/yt-dlp/yt-dlp/releases/download}"
  tmo="${YTDLP_PIN_TIMEOUT_S:-120}"
  [[ "$tmo" =~ ^[1-9][0-9]*$ ]] || { echo "ytdlp-pin: YTDLP_PIN_TIMEOUT_S '$tmo' is not a whole number of seconds" >&2; return 1; }
  tmp="$dest/.yt-dlp.$$.tmp"
  curl -sSfL --max-time "$tmo" "$base/$v/$YTDLP_PIN_ASSET" -o "$tmp" \
    || { rm -f "$tmp"; echo "ytdlp-pin: could not download $YTDLP_PIN_ASSET $v" >&2; return 1; }
  if ! echo "$YTDLP_PIN_SHA256  $tmp" | sha256sum -c - >/dev/null 2>&1; then
    rm -f "$tmp"
    echo "ytdlp-pin: sha256 mismatch on $YTDLP_PIN_ASSET $v — deleted, not installed" >&2; return 1
  fi
  chmod 0755 "$tmp" && mv -f "$tmp" "$dest/yt-dlp" \
    || { rm -f "$tmp"; echo "ytdlp-pin: could not install yt-dlp into $dest" >&2; return 1; }
  PATH="$dest:$PATH" bash "$present" yt-dlp "$v" >/dev/null 2>&1 \
    || { rm -f "$dest/yt-dlp"; echo "ytdlp-pin: the installed yt-dlp does not report $v" >&2; return 1; }
}
