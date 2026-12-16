# shellcheck shell=bash
# bin/lib/vendor/ytdlp.sh — the yt-dlp download seam (BH-10112). Sourced only.
# ytdlp_fetch <url> <out-file> [timeout-s]: download one Loom or
# YouTube video (audio and video, no cookies, no account sign-in) to <out-file>.
# rc 0 the file is there and not empty; rc 1 the download failed; rc 2 bad
# arguments or an unknown fake switch; rc 3 yt-dlp is not installed; rc 4 the
# video is unavailable to us (private, password, removed, missing: BH-8844),
# the reason is on stderr and in <out-file>.why; rc 70 an unseeded fake.
# The video title, when yt-dlp knows it, goes to <out-file>.title (BH-8844).
# yt-dlp's stderr is kept in <out-file>.err. In fake mode
# (HARNESS_VENDOR_FAKE=1) the seed tests/fixtures/vendor-fake/ytdlp.json
# {"fetch":{"path":"<file>","title":"<t>"}} names a file in the seed
# directory, which is copied to <out-file> (title optional);
# {"fetch":{"unavailable":"<reason>"}} answers rc 4. No network call.
# The timeout is the caller's knob (video.download_timeout_s); 900 is that
# row's documented fallback.
# shellcheck source=seam.sh
. "${BASH_SOURCE[0]%/*}/seam.sh" || return 1

# ytdlp_unavailable_reason <err-file> — rc 0 and a short reason when an ERROR:
# line of yt-dlp's stderr says the video is private, password protected,
# removed, missing or a 404. rc 1 for every other answer (a 403, a 429, a bot
# check, a timeout, a network error are failures to retry, not a client fact:
# BH-8844 A8). WARNING: and info lines are never read.
ytdlp_unavailable_reason() {
  local f="${1:-}" line low
  [ -r "$f" ] || return 1
  while IFS= read -r line; do
    case "$line" in ERROR:*) ;; *) continue ;; esac
    low=$(printf '%s' "$line" | tr '[:upper:]' '[:lower:]')
    case "$low" in
      *'private video'*|*'this video is private'*|*password*|*'video unavailable'*|\
      *'this video is unavailable'*|*'has been removed'*|*'does not exist'*|*'http error 404'*)
        line=${line#ERROR: }
        # drop the "[extractor] id: " head yt-dlp puts before its message
        [[ $line =~ ^\[[^]]*\]\ [^:]*:\ (.*)$ ]] && line=${BASH_REMATCH[1]}
        printf '%s\n' "${line:0:200}"
        return 0 ;;
    esac
  done < "$f"
  return 1
}

ytdlp_fetch() {
  local url="${1:-}" out="${2:-}" tmo="${3:-900}" mode seed src dir why title   # 900: settings row video.download_timeout_s
  [ -n "$url" ] && [ -n "$out" ] || { echo "ytdlp: url and out file must be set" >&2; return 2; }
  case "$url" in https://*) ;; *) echo "ytdlp: only https urls" >&2; return 2 ;; esac
  [[ $tmo =~ ^[0-9]+$ ]] && [ "$tmo" -ge 1 ] || tmo=900
  mode=$(vendor_mode) || return 2
  rm -f "$out.why" "$out.title"
  if [ "$mode" = fake ]; then
    seed=$(vendor_fake ytdlp fetch) || return 70
    why=$(jq -r '.unavailable // empty' <<<"$seed" 2>/dev/null)
    if [ -n "$why" ]; then
      printf '%s\n' "$why" > "$out.why"
      echo "ytdlp: unavailable: $why" >&2
      return 4
    fi
    title=$(jq -r '.title // empty' <<<"$seed" 2>/dev/null)
    src=$(jq -r '.path // empty' <<<"$seed" 2>/dev/null)
    dir="${HARNESS_VENDOR_FAKE_DIR:-${BASH_SOURCE[0]%/*}/../../../tests/fixtures/vendor-fake}"
    case "$src" in ''|/*|*..*) echo "ytdlp: the fake seed path is not a plain file name" >&2; return 70 ;; esac
    [ -s "$dir/$src" ] || { echo "ytdlp: the fake seed file $src is missing" >&2; return 1; }
    cp "$dir/$src" "$out.part" && mv -f "$out.part" "$out" || return 1
    [ -z "$title" ] || printf '%s\n' "$title" > "$out.title"
    return 0
  fi
  command -v yt-dlp >/dev/null 2>&1 || { echo "ytdlp: yt-dlp is not installed" >&2; return 3; }
  vendor_call_log ytdlp fetch
  rm -f "$out.part" "$out.err"
  if ! timeout "$tmo" yt-dlp --no-playlist --no-progress --quiet --no-warnings \
    --no-simulate --print-to-file title "$out.title" \
    -f 'bv*+ba/b' --merge-output-format mp4 -o "$out.part" -- "$url" 2>"$out.err" >&2; then
    rm -f "$out.part" "$out.title"
    cat "$out.err" >&2 2>/dev/null
    if why=$(ytdlp_unavailable_reason "$out.err"); then
      printf '%s\n' "$why" > "$out.why"
      echo "ytdlp: unavailable: $why" >&2
      return 4
    fi
    return 1
  fi
  cat "$out.err" >&2 2>/dev/null
  # yt-dlp may append the container extension to the name it was given.
  [ -s "$out.part" ] || { [ -s "$out.part.mp4" ] && mv -f "$out.part.mp4" "$out.part"; }
  [ -s "$out.part" ] && mv -f "$out.part" "$out"
}
