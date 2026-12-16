# shellcheck shell=bash
# bin/lib/vendor/deepgram.sh — the Deepgram speech-to-text seam (BH-10112).
# Sourced only. The call takes the NAME of the env variable that holds the API
# key, never the key (like resend.sh): curl reads the url and the header from
# stdin (`-K -`), so the key is in no argv and no log. The audio file goes as
# the request body.
# In fake mode (HARNESS_VENDOR_FAKE=1) the answer is the seed
# tests/fixtures/vendor-fake/deepgram.json `.transcribe`; a seed that holds
# {"http": <code>} with a code of 400 or more is a failed call (rc 1). No
# network call. Contract suite: tests/contract/deepgram.bh-10112.contract-test.sh.
# BH-8844: the call asks for model=nova-3 with diarize=true; when DG_RAW_OUT
# names a file, the answer body (real or fake) goes there (temp file, then a
# rename) before the lines are read, so the raw JSON is kept beside the media.
# shellcheck source=seam.sh
. "${BASH_SOURCE[0]%/*}/seam.sh" || return 1

# deepgram_transcribe <key_var_name> <audio-file> [timeout-s] — one POST
# /v1/listen (nova-3, diarize, utterances, smart_format). Prints
# `atSec<TAB>text` lines, one per utterance (none for silence); the text is
# `S<speaker>: <words>` when the utterance has a numeric speaker. Env
# DG_RAW_OUT: write the answer body there (only for an answered call). rc 0 answered; rc 1 the call failed or
# the answer does not read; rc 2 bad variable name, bad file or an unknown fake
# switch; rc 3 the key is not set; rc 70 an unseeded fake.
deepgram_transcribe() {
  local name="${1:-}" audio="${2:-}" tmo="${3:-900}" key mode body code tmp   # 900: settings row video.transcript_timeout_s
  [[ "$name" =~ ^[A-Z_][A-Z0-9_]*$ ]] || { echo "deepgram: '$name' is not a variable name" >&2; return 2; }
  key="${!name:-}"
  [ -n "$key" ] || { echo "deepgram: $name is not set" >&2; return 3; }
  [ -s "$audio" ] || { echo "deepgram: no audio file" >&2; return 2; }
  [[ $tmo =~ ^[0-9]+$ ]] && [ "$tmo" -ge 1 ] || tmo=900
  mode=$(vendor_mode) || return 2
  if [ "$mode" = fake ]; then
    body=$(vendor_fake deepgram transcribe) || return 70
    code=$(jq -r '.http // 200' <<<"$body" 2>/dev/null)
    [ "${code:-200}" -lt 400 ] 2>/dev/null || { echo "deepgram: fake answered http $code" >&2; return 1; }
  else
    vendor_call_log deepgram transcribe
    tmp=$(mktemp "${TMPDIR:-/tmp}/dg.XXXXXX") || return 1
    code=$(printf 'url = "%s"\nheader = "Authorization: Token %s"\nheader = "Content-Type: audio/wav"\n' \
             "https://api.deepgram.com/v1/listen?model=nova-3&diarize=true&utterances=true&punctuate=true&smart_format=true" "$key" \
           | curl -sS -m "$tmo" -K - --data-binary "@$audio" -o "$tmp" -w '%{http_code}' 2>/dev/null) || code=000
    body=$(cat "$tmp" 2>/dev/null); rm -f "$tmp"
    case "$code" in 2*) ;; *) echo "deepgram: answered http $code" >&2; return 1 ;; esac
  fi
  _dg_raw_out "$body"
  jq -er '(.results.utterances // []) | .[]
          | [(.start // 0),
             ((if (.speaker | type) == "number" then "S\(.speaker): " else "" end)
              + ((.transcript // "") | gsub("[\t\n]"; " ")))] | @tsv' \
    <<<"$body" 2>/dev/null || jq -e '.results' <<<"$body" >/dev/null 2>&1 || { echo "deepgram: the answer does not read" >&2; return 1; }
}

# _dg_raw_out <body> — when DG_RAW_OUT is set, write <body> there through a
# temp file in the same dir and a rename (a reader never sees half a file).
# A write failure is a stderr line, never a failed call: the lines still print.
_dg_raw_out() {
  local f="${DG_RAW_OUT:-}" tmp
  [ -n "$f" ] || return 0
  tmp=$(mktemp "$f.XXXXXX" 2>/dev/null) \
    && printf '%s\n' "$1" > "$tmp" && mv -f "$tmp" "$f" \
    || { rm -f "${tmp:-}"; echo "deepgram: could not write DG_RAW_OUT $f" >&2; }
  return 0
}
