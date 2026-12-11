# shellcheck shell=bash
# bin/lib/vendor/ytdlp.sh — the yt-dlp download seam (BH-10112). Sourced only.
# One function, ytdlp_fetch <url> <out-file> [timeout-s]: download one Loom or
# YouTube video (audio and video, no cookies, no account sign-in) to <out-file>.
# rc 0 the file is there and not empty; rc 1 the download failed; rc 2 bad
# arguments or an unknown fake switch; rc 3 yt-dlp is not installed; rc 70 an
# unseeded fake. In fake mode (HARNESS_VENDOR_FAKE=1) the seed
# tests/fixtures/vendor-fake/ytdlp.json {"fetch":{"path":"<file>"}} names a file
# in the seed directory, which is copied to <out-file>; no network call.
# The timeout is the caller's knob (video.download_timeout_s); 900 is that
# row's documented fallback.
# shellcheck source=seam.sh
. "${BASH_SOURCE[0]%/*}/seam.sh" || return 1

ytdlp_fetch() {
  local url="${1:-}" out="${2:-}" tmo="${3:-900}" mode seed src dir   # 900: settings row video.download_timeout_s
  [ -n "$url" ] && [ -n "$out" ] || { echo "ytdlp: url and out file must be set" >&2; return 2; }
  case "$url" in https://*) ;; *) echo "ytdlp: only https urls" >&2; return 2 ;; esac
  [[ $tmo =~ ^[0-9]+$ ]] && [ "$tmo" -ge 1 ] || tmo=900
  mode=$(vendor_mode) || return 2
  if [ "$mode" = fake ]; then
    seed=$(vendor_fake ytdlp fetch) || return 70
    src=$(jq -r '.path // empty' <<<"$seed" 2>/dev/null)
    dir="${HARNESS_VENDOR_FAKE_DIR:-${BASH_SOURCE[0]%/*}/../../../tests/fixtures/vendor-fake}"
    case "$src" in ''|/*|*..*) echo "ytdlp: the fake seed path is not a plain file name" >&2; return 70 ;; esac
    [ -s "$dir/$src" ] || { echo "ytdlp: the fake seed file $src is missing" >&2; return 1; }
    cp "$dir/$src" "$out.part" && mv -f "$out.part" "$out"
    return $?
  fi
  command -v yt-dlp >/dev/null 2>&1 || { echo "ytdlp: yt-dlp is not installed" >&2; return 3; }
  vendor_call_log ytdlp fetch
  rm -f "$out.part"
  timeout "$tmo" yt-dlp --no-playlist --no-progress --quiet --no-warnings \
    -f 'bv*+ba/b' --merge-output-format mp4 -o "$out.part" -- "$url" >&2 || { rm -f "$out.part"; return 1; }
  # yt-dlp may append the container extension to the name it was given.
  [ -s "$out.part" ] || { [ -s "$out.part.mp4" ] && mv -f "$out.part.mp4" "$out.part"; }
  [ -s "$out.part" ] && mv -f "$out.part" "$out"
}
