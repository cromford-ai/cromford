# shellcheck shell=bash
# bin/lib/video-sources.sh — what a video source is on this box (BH-8846).
# Sourced only, by bin/lib/video-context.sh; docs/VIDEO-CONTEXT.md has the
# source table, the keys and the passcode rule.
#
#   _vc_source_url <kind> <url>   the URL that may be written down
#   _vc_has_video, _vc_has_av     what ffmpeg sees in a file
#   _vc_folder_entry              the entry of a link that is a folder
#   _vc_stub_entry                an entry for a video with no context
#   _vc_att_resolve               the content key of a board attachment

# _vc_source_url <kind> <url> — the only form of a link that goes into
# `source`, context.json or the store: no Zoom passcode, no signed query of an
# attachment, no hash of an unlisted Vimeo video. Bash only: the full URL must
# be in no process argv.
_vc_source_url() {
  local kind="$1" url="$2"
  case "$kind" in
    zoom|upload|att) url="${url%%[?#]*}" ;;
    vimeo) [[ $url =~ ^(https://vimeo\.com/[0-9]+) ]] && url="${BASH_REMATCH[1]}" ;;
  esac
  printf '%s' "$url"
}

# _vc_streams <ffmpeg> <media> — ffmpeg's `Stream #` lines. ffmpeg -i with no
# output exits 1, so the header goes through a variable, not a pipe (pipefail).
_vc_streams() {
  local hdr
  hdr=$("$1" -nostdin -hide_banner -i "$2" 2>&1)
  grep -E '^ *Stream #[0-9]+:[0-9]+' <<<"$hdr"
}

# _vc_has_video <ffmpeg> <media> — rc 0 when the file has a picture stream.
# Cover art of an audio file (`(attached pic)`) is not one.
_vc_has_video() {
  local s; s=$(_vc_streams "$1" "$2")
  s=$(grep -F ': Video: ' <<<"$s" | grep -vF '(attached pic)')
  [ -n "$s" ]
}

# _vc_has_av <ffmpeg> <media> — rc 0 when the file has any audio or video stream.
_vc_has_av() {
  local s; s=$(_vc_streams "$1" "$2")
  grep -qE ': (Audio|Video): ' <<<"$s"
}

# _vc_stub_entry <n> <key> <safe-url> <status> <reason> [title] — the video
# object of a source with no context.
_vc_stub_entry() {
  jq -n -c --argjson n "$1" --arg key "$2" --arg url "$3" --arg st "$4" --arg reason "$5" --arg title "${6:-}" '
    {n: $n, id: $key, source: $url, status: $st, statusReason: $reason, title: $title, lines: [], transcript: "",
      frames: [], points: [], listVersion: null, confirmed: false, corrections: []}'
}

# _vc_folder_entry <n> <key> <url> — a Drive folder is not one video: nothing is
# downloaded, claimed or alerted.
_vc_folder_entry() { _vc_stub_entry "$1" "$2" "$3" unavailable "folder, not a video"; }

# _vc_att_paid_before <upload-key> <safe-url> — rc 0 when a result is already
# paid under the key that attachments had before BH-8846 (upload:<id>), in the
# box cache or the fleet store. An id is unique only inside one board, so the
# stored context must name the same file: another board's row is not used.
_vc_att_paid_before() {
  local ukey="$1" surl="$2" c row rec u
  c="$(_vc_root)/state/video-cache/$(_vc_sha "$ukey")/context.json"
  if [ -s "$c" ]; then
    u=$(jq -r '.url // empty' "$c" 2>/dev/null)
    [ "$(_vc_source_url upload "$u")" = "$surl" ] && return 0
  fi
  [ "$(vl_mode)" = fleet ] || return 1
  row=$(job_ledger_row "$VL_KIND" "$ukey") || return 1
  case "$(jq -r '.status // empty' <<<"$row" 2>/dev/null)" in ok|empty) ;; *) return 1 ;; esac
  rec=$(vl_store_get "$ukey") || return 1
  u=$(jq -r '.context.url // empty' <<<"$rec" 2>/dev/null)
  [ "$(_vc_source_url upload "$u")" = "$surl" ]
}

# _vc_att_resolve <project> <ticket> <upload-key> <url> — the key of one board
# attachment: att:<sha256 of the bytes>, so the same file under another id is
# never paid twice. Sets VA_KEY, VA_KIND, VA_STATUS (empty = go on with VA_KEY)
# and VA_REASON. No output. In order: the box alias, the fleet alias, a result
# paid under the old key, and then the download (never with VC_REPLAY_ONLY=1).
# The alias spends nothing and takes no claim; _vc_one claims att:<sha> before
# any spend. The alias key starts with the project, because an attachment id is
# unique only inside one board.
_vc_att_resolve() {
  local p="$1" t="$2" ukey="$3" url="$4" r d c akey="" rc=0 arc=2 tmp tmo
  VA_KEY="$ukey"; VA_KIND=upload; VA_STATUS=""; VA_REASON=""
  r=$(_vc_root)
  d="$r/state/video-cache/$(_vc_sha "$p/$ukey")"
  if [ -s "$d/att" ]; then
    akey=$(head -n 1 "$d/att")
    vl_att_ok "$akey" || akey=""
    [ -z "$akey" ] || touch "$d"
  fi
  if [ -z "$akey" ]; then
    arc=0; akey=$(vl_alias_get "$p/$ukey") || arc=$?
    [ "$arc" = 0 ] || akey=""
    if [ -n "$akey" ]; then mkdir -p "$d" && printf '%s\n' "$akey" | _vc_put "$d/att"; fi
  fi
  if [ -n "$akey" ]; then VA_KEY="$akey"; VA_KIND=att; return 0; fi
  _vc_att_paid_before "$ukey" "$(_vc_source_url upload "$url")" && return 0
  if [ "${VC_REPLAY_ONLY:-0}" = 1 ]; then
    VA_STATUS=unread; VA_REASON=not-read-yet; [ "$arc" = 1 ] && VA_REASON=ledger-down
    vc_log "unread $ukey (replay only)"
    return 0
  fi
  # The hash needs the bytes, so an attachment is downloaded before the claim.
  tmp="$d/dl.$$"
  tmo=$(vc_knob download_timeout_s "$p"); tmo="${tmo%%.*}"
  vc_log "download $ukey"
  mkdir -p "$d" && _vc_download upload "$url" "$tmp" "$tmo" || rc=$?
  if [ "$rc" != 0 ] || [ ! -s "$tmp" ]; then
    rm -f "$tmp" "$tmp.part"
    VA_STATUS=problem; VA_REASON=download
    vc_alert "$p" "$t" "$ukey" download "rc $rc"
    return 0
  fi
  vc_alert_resolve "$p" "$t" "$ukey"
  akey="att:$(sha256sum < "$tmp" | cut -c1-64)"
  # The box alias only follows a fleet alias that was written (or no fleet), so
  # a failed write is tried again by the next build.
  vl_alias_put "$p/$ukey" "$akey" && printf '%s\n' "$akey" | _vc_put "$d/att"
  c="$r/state/video-cache/$(_vc_sha "$akey")"
  if mkdir -p "$c" && [ ! -s "$c/media" ] && [ ! -s "$c/context.json" ]; then
    mv -f "$tmp" "$c/media"
  else
    rm -f "$tmp"
  fi
  VA_KEY="$akey"; VA_KIND=att
}
