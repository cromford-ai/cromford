#!/bin/bash
# bin/ticket-video-context.sh <project> <ticket> [--build DIR] [--json-in FILE] [--no-fallback] [--replay-only] [--prompt-block triage|plan] [--ask-claim KEY]
#
# A ticket's video context as ONE normalized JSON block on stdout (BH-10112).
# docs/VIDEO-CONTEXT.md has the format.
#
#   1. The ticket answer: --json-in FILE, else one GET <prod><board_prefix>/tickets/<ticket>
#      with the board token (bin/fleet-conf.sh and bin/lib/board-creds.sh, the
#      same resolver as TICKET_FP in bin/lib/rb/plan.sh).
#   2. The board's own video fields (videoCheck, videos[]) normalize to
#      source "board". With --build each still is downloaded to
#      DIR/video/<n>/still-<atSec>.jpg.
#   3. No video fields: with --build (and no --no-fallback) the fallback in
#      bin/lib/video-context.sh looks in the ticket for a video link or a
#      video or audio attachment (docs/VIDEO-CONTEXT.md has the sources) and
#      makes the context on this box (source "fallback").
#   4. Nothing: the empty block and the line "no video data from this board" on
#      stderr.
#   With --build, a block whose source is not "none" is also written to
#   DIR/video-context.json.
#
# BH-8844 (the triage read):
#   --replay-only   VC_REPLAY_ONLY=1: read the fleet ledger and the paid-result
#                   store only. Never claim, download or transcribe. A video
#                   with no stored result is `unread`. Runs the fallback scan
#                   without --build (stills go to a temp dir, or with
#                   --prompt-block to the kept dir below).
#   --prompt-block triage|plan
#                   print the `## Video context` block (vb_render,
#                   bin/lib/video-block.sh) instead of the JSON. With no --build
#                   the block's JSON is kept in
#                   state/video-cache/ticket-<project>-<ticket>/video-context.json
#                   (vc_prune deletes it by age) so the cut marker names a file
#                   that exists, and the stills are kept beside it. Then the
#                   `## Video frames` block (vf_render, bin/lib/video-frames.sh,
#                   BH-8845) when a video has a frame. Then, in fleet mode, one line
#                   `ASK: <this script> <project> <ticket> --ask-claim <key>`
#                   per unavailable video whose ask is still open. No ASK for a
#                   source that is not a video: to share it publicly does not help.
#   --ask-claim KEY the one ask per media key (vl_ask_claim): prints CLAIMED
#                   rc 0 the first time only, ALREADY rc 3 after, DOWN rc 1
#                   when the ledger does not answer; rc 2 for a bad key.
#
# Exit 0 on every board answer (no fields, a 404, a 500, bad JSON).
# Exit 2 on bad arguments only (and a bad --prompt-block lane).
set -uo pipefail
HARNESS="${HARNESS:-/root/harness}"
SELF="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
usage() { sed -n '2p' "$0" >&2; exit 2; }
PROJECT="${1:-}"; TICKET="${2:-}"
[ -n "$PROJECT" ] && [ -n "$TICKET" ] || usage
case "$PROJECT$TICKET" in *[!A-Za-z0-9._-]*) echo "ticket-video-context: bad project or ticket" >&2; exit 2 ;; esac
shift 2
BUILD=""; JSON_IN=""; FALLBACK=1; REPLAY_ONLY=0; BLOCK_LANE=""; ASK_KEY=""
while [ $# -gt 0 ]; do
  case "$1" in
    --build)       BUILD="${2:-}"; [ -n "$BUILD" ] || usage; shift 2 ;;
    --json-in)     JSON_IN="${2:-}"; [ -n "$JSON_IN" ] || usage; shift 2 ;;
    --no-fallback) FALLBACK=0; shift ;;
    --replay-only) REPLAY_ONLY=1; shift ;;
    --prompt-block) BLOCK_LANE="${2:-}"; case "$BLOCK_LANE" in triage|plan) ;; *) usage ;; esac; shift 2 ;;
    --ask-claim)   ASK_KEY="${2:-}"; [ -n "$ASK_KEY" ] || usage; shift 2 ;;
    *) usage ;;
  esac
done
[ -z "$JSON_IN" ] || [ -r "$JSON_IN" ] || { echo "ticket-video-context: cannot read $JSON_IN" >&2; exit 2; }
[ -z "$BUILD" ] || mkdir -p "$BUILD" || { echo "ticket-video-context: cannot make $BUILD" >&2; exit 2; }
command -v jq >/dev/null 2>&1 || { echo "ticket-video-context: jq missing" >&2; printf '{"source":"none","videoCheck":"none","listConfirmed":false,"note":"jq missing","videos":[]}\n'; exit 0; }

# shellcheck source=lib/video-context.sh
. "$SELF/lib/video-context.sh" || exit 2
. "$SELF/lib/env-path.sh" 2>/dev/null || harness_env_dir() { printf '%s\n' "${1:-$HARNESS}/env"; }
HENV=$(harness_env_dir "$HARNESS")
# The project env: DEEPGRAM_API_KEY and VIDEO_* knob overrides live there.
# shellcheck source=/dev/null
[ -r "$HENV/$PROJECT.env" ] && { set -a; . "$HENV/$PROJECT.env" 2>/dev/null; set +a; }
# The settings rows of the video.* knobs (vc_knob reads setting_get when it is
# defined). A box with no jobs client, or no credential, uses each documented
# code fallback.
# shellcheck disable=SC2034  # read by bin/lib/jobs/req.sh, sourced below
JOBS_ALERT=0
# shellcheck source=jobs-client.sh
[ -r "$SELF/jobs-client.sh" ] && { . "$SELF/jobs-client.sh" >/dev/null 2>&1 || true; }

# --ask-claim: the one ask per media key, and nothing else (rc 0/3/1/2).
if [ -n "$ASK_KEY" ]; then
  vl_ask_claim "$ASK_KEY"
  exit $?
fi
if [ "$REPLAY_ONLY" = 1 ]; then
  export VC_REPLAY_ONLY=1
fi

WORK=$(mktemp -d "${TMPDIR:-/tmp}/tvc.XXXXXX") || exit 0
trap 'rm -rf "$WORK"' EXIT
BASE=""; TOK=""
if [ -n "$JSON_IN" ]; then
  cp "$JSON_IN" "$WORK/answer.json"
else
  BASE=$("$SELF/fleet-conf.sh" "$PROJECT" prod 2>/dev/null)
  # shellcheck source=bin/lib/tracker.sh
  command -v tracker_board_prefix >/dev/null 2>&1 || . "$SELF/lib/tracker.sh" 2>/dev/null || true
  PREFIX=$(tracker_board_prefix "$PROJECT" 2>/dev/null) || PREFIX=""
  if [ -n "$BASE" ] && [ "$BASE" != "-" ] && [ -n "$PREFIX" ] && [ "$PREFIX" != "-" ]; then
    . "$SELF/lib/board-creds.sh" 2>/dev/null
    if command -v board_token_var >/dev/null 2>&1 && TV=$(board_token_var "$PROJECT" "$HENV/$PROJECT.env" ticket-video-context 2>/dev/null); then
      TOK=$(board_env_value "$TV" "$HENV/$PROJECT.env")
    fi
    if [ -n "$TOK" ]; then
      HTTP=$(printf 'header = "Authorization: Bearer %s"\n' "$TOK" \
        | curl -sS -m "$(vc_knob board_timeout_s "$PROJECT")" -K - -H "User-Agent: curl/8" -o "$WORK/answer.json" -w '%{http_code}' \
            "$BASE$PREFIX/tickets/$TICKET" 2>/dev/null) || HTTP=000
      case "$HTTP" in 2*) ;; *) echo "ticket-video-context: board answered HTTP $HTTP" >&2; : > "$WORK/answer.json" ;; esac
    fi
  else
    BASE=""
  fi
fi
[ -f "$WORK/answer.json" ] || : > "$WORK/answer.json"

vc_normalize "$WORK/answer.json" "$BASE" > "$WORK/block.json"
SRC=$(jq -r '.source' "$WORK/block.json" 2>/dev/null)
if [ "$SRC" = board ] && [ -n "$BUILD" ]; then
  vc_fetch_stills "$WORK/block.json" "$BUILD" "$TOK"
fi
# --replay-only scans for links without --build: its stills go to a temp dir,
# or, when a prompt block will list them, to a dir that stays after this script
# (made by the first video that has a context; vc_prune deletes it by age).
KEEP=""
[ -n "$(_vc_root)" ] && KEEP="$(_vc_root)/state/video-cache/ticket-$PROJECT-$TICKET"
FB_BUILD="$BUILD"
if [ -z "$FB_BUILD" ] && [ "$REPLAY_ONLY" = 1 ]; then
  if [ -n "$BLOCK_LANE" ] && [ -n "$KEEP" ]; then
    FB_BUILD="$KEEP"
  else
    FB_BUILD="$WORK/build"; mkdir -p "$FB_BUILD"
  fi
fi
if [ "$SRC" = none ] && [ -n "$FB_BUILD" ] && [ "$FALLBACK" = 1 ] && [ -s "$WORK/answer.json" ]; then
  # An uploaded video is fetched with the board token and its pathname is
  # resolved against the board base (bin/lib/video-context.sh _vc_download).
  if VC_BOARD_TOKEN="$TOK" VC_BOARD_BASE="$BASE" vc_fallback "$PROJECT" "$TICKET" "$WORK/answer.json" "$FB_BUILD" > "$WORK/fb.json" 2>>"$WORK/fb.err" && [ -s "$WORK/fb.json" ]; then
    cp "$WORK/fb.json" "$WORK/block.json"
  fi
  [ -s "$WORK/fb.err" ] && cat "$WORK/fb.err" >&2
  SRC=$(jq -r '.source' "$WORK/block.json" 2>/dev/null)
fi
if [ "$SRC" = none ]; then
  jq -r '.note' "$WORK/block.json" >&2
elif [ -n "$BUILD" ]; then
  cp "$WORK/block.json" "$BUILD/video-context.json.$$" && mv -f "$BUILD/video-context.json.$$" "$BUILD/video-context.json"
fi
[ -n "$BLOCK_LANE" ] || { cat "$WORK/block.json"; exit 0; }

# --prompt-block: the block the model reads, then the ASK lines.
# shellcheck source=lib/video-block.sh
. "$SELF/lib/video-block.sh" || exit 0
CTX="$WORK/block.json"
if [ -n "$BUILD" ] && [ -s "$BUILD/video-context.json" ]; then
  CTX="$BUILD/video-context.json"
elif [ "$SRC" != none ] && [ -n "$KEEP" ]; then
  if mkdir -p "$KEEP" && cp "$WORK/block.json" "$KEEP/video-context.json.$$" \
     && mv -f "$KEEP/video-context.json.$$" "$KEEP/video-context.json"; then
    CTX="$KEEP/video-context.json"
  fi
fi
vb_render "$CTX" "$BLOCK_LANE" "$PROJECT"
vf_render "$CTX" "$PROJECT"
if [ "$(vl_mode)" = fleet ]; then
  while IFS= read -r k; do
    vl_key_ok "$k" || continue
    [ "$(vl_ask_state "$k")" = open ] || continue
    printf 'ASK: %s/ticket-video-context.sh %s %s --ask-claim %s\n' "$SELF" "$PROJECT" "$TICKET" "$k"
  done < <(jq -r '.videos[]? | select(.status == "unavailable" and ((.statusReason // "") | contains("not a video") | not)) | .id // empty' "$CTX" 2>/dev/null)
fi
exit 0
