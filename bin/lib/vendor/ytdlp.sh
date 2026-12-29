# shellcheck shell=bash
# bin/lib/vendor/ytdlp.sh — the yt-dlp download seam (BH-10112). Sourced only.
# ytdlp_fetch <url> <out-file> [timeout-s]: download one video that yt-dlp has
# an extractor for (audio and video, no cookies, no account sign-in) to <out-file>.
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
# A Zoom link with pwd= (BH-8846): yt-dlp does not read pwd=, only
# --video-password. The decoded passcode and the URL go in on stdin
# (--config-locations -), so they are in no argv, and yt-dlp's output is
# redacted before it is written, printed or classified.
# The timeout is the caller's knob (video.download_timeout_s); 900 is that
# row's documented fallback.
# shellcheck source=seam.sh
. "${BASH_SOURCE[0]%/*}/seam.sh" || return 1

# ytdlp_unavailable_reason <err-file> — rc 0 and a short reason when an ERROR:
# line of yt-dlp's stderr says the video is private, password or passcode
# protected, removed, missing or a 404. rc 1 for every other answer (a 403, a 429, a bot
# check, a timeout, a network error are failures to retry, not a client fact:
# BH-8844 A8). WARNING: and info lines are never read.
ytdlp_unavailable_reason() {
  local f="${1:-}" line low
  [ -r "$f" ] || return 1
  while IFS= read -r line; do
    case "$line" in ERROR:*) ;; *) continue ;; esac
    low=$(printf '%s' "$line" | tr '[:upper:]' '[:lower:]')
    low=${low//'[passcode]'/}   # the redaction mark is not a word of yt-dlp
    case "$low" in
      *'private video'*|*'this video is private'*|*password*|*passcode*|*'video unavailable'*|\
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

# _ytdlp_has_passcode <url> — rc 0 for a zoom.us link with a pwd= value.
_ytdlp_has_passcode() {
  [[ "$1" =~ ^https://([A-Za-z0-9-]+\.)*zoom\.us/[^?]*\?([^#]*\&)?pwd=[^\&#] ]]
}

# _ytdlp_passcode_config — the URL on stdin; yt-dlp config lines on stdout. A
# passcode with a control character is not sent.
_ytdlp_passcode_config() {
  python3 -I -c '
import re, shlex, sys, urllib.parse as u
url = sys.stdin.read()
raw = re.search(r"[?&]pwd=([^&#]*)", url).group(1)
code = u.unquote(raw)
if code.isprintable():
    print("--video-password", shlex.quote(code))
print(shlex.quote(url))'
}

# _ytdlp_redact — line 1 of stdin is the URL, the rest is yt-dlp output; the
# output with the passcode replaced, in every form it can have, on stdout. The
# ERROR: or WARNING: head stays, because the classifier reads it.
_ytdlp_redact() {
  python3 -I -c '
import re, sys, urllib.parse as u
url, _, text = sys.stdin.read().partition("\n")
raw = re.search(r"[?&]pwd=([^&#]*)", url).group(1)
code = u.unquote(raw)
forms = sorted({f for f in (raw, code, u.quote(code), u.quote(code, safe=""), u.quote_plus(code)) if f}, key=len, reverse=True)
for line in text.splitlines():
    m = re.match(r"(?:ERROR|WARNING): ", line)
    head, rest = (m.group(0), line[m.end():]) if m else ("", line)
    rest = re.sub(r"pwd=[^&\s\"\x27<>)]+", "pwd=\0", rest)
    for f in forms:
        rest = rest.replace(f, "\0")
    print(head + rest.replace("\0", "[passcode]"))'
}

# _ytdlp_run <url> <out-file> <timeout-s> — the yt-dlp call; its output is in
# <out-file>.err, its rc is returned.
_ytdlp_run() {
  local url="$1" out="$2" tmo="$3" cfg text rc=0
  local -a cmd=(timeout "$tmo" yt-dlp --no-playlist --no-progress --quiet --no-warnings
    --no-simulate --print-to-file title "$out.title"
    -f 'bv*+ba/b' --merge-output-format mp4 -o "$out.part")
  if ! _ytdlp_has_passcode "$url"; then
    "${cmd[@]}" -- "$url" 2>"$out.err" >&2
    return
  fi
  cfg=$(printf '%s' "$url" | _ytdlp_passcode_config) || { echo "ytdlp: could not read the passcode of the link" > "$out.err"; return 1; }
  # The raw output stays in memory: only the redacted text is ever on disk.
  text=$(printf '%s\n' "$cfg" | "${cmd[@]}" --config-locations - 2>&1) || rc=$?
  printf '%s\n%s\n' "$url" "$text" | _ytdlp_redact > "$out.err" || echo "ytdlp: the output is left out: it could not be redacted" > "$out.err"
  return "$rc"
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
  if ! _ytdlp_run "$url" "$out" "$tmo"; then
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
