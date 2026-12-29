# shellcheck shell=bash
# bin/lib/video-ledger.sh — the fleet dedup ledger and the paid-result store
# for a ticket's video context (BH-8844). Sourced only, by
# bin/lib/video-context.sh; docs/VIDEO-CONTEXT.md has the format.
#
# WHY. The box cache (state/video-cache/, BH-10112) is local, and a Fly pool
# machine starts with an empty one, so each build paid for the same download
# and the same Deepgram call again. This lib checks and claims the media key in
# the fleet once-ledger BEFORE any spend, and replays a paid result on any box.
#
# TWO STORES, one subject (the media key, vl_key_ok below: a provider and its
# id, or att:<sha256 of the bytes>; never a URL):
#   ledgers (kind video_media, PK (kind, key)) — the state: working (claimed),
#     retry (failed, attempts < video.max_attempts), and the terminals ok,
#     empty, failed, unavailable. Detail:
#     attempts=<n>;reason=<r>;by=<deepgram|local|mixed|none>;stored=<0|1>
#   video_contexts (PK media_key, GET/PUT /api/video-contexts) — the paid
#     result: the timed lines, title, duration and, when complete, the points
#     and the still times. The ledger detail is cut at 4,000 characters, so the
#     text cannot live there.
#   ledgers kind video_media_ask — the one ask per media key (terminal asked).
#   ledgers kind video_media_alias (BH-8846) — key <project>/upload:<attachment
#     id>, status linked, detail to=att:<sha256>: which bytes a board attachment
#     has, so a box does not download it to find its key. It allows no spend.
#
# MODES. vl_mode is `fleet` when the jobs client is loaded (job_ledger_claim)
# and JOBS_URL and HARNESS_SECRET are set; else `none`, and every function
# here is a no-op: the BH-10112 box-local behaviour.
#
# WRITES ONLY WITH THE CLAIM. vl_finish and vl_transcript_done write the
# ledger only when this process holds the claim (VL_STATE=claimed). `ok` and
# `empty` are written only after transcript.json is on disk AND a store PUT of
# the record answered 2xx, so `ok` always means "any box can replay it".
#
# A FAILED STORE PUT (the refute review of BH-8844). The paid transcript stays
# in the local cache and the claim holds; vl_context_done tries the store again.
# If no PUT of the run succeeded, vl_settle writes `retry` (reason store) and
# raises a `store` alert, and <cache>/store-pending stays. The next run on this
# box re-PUTs from the cache with no Deepgram spend: vl_repair on the cache-hit
# path, or vl_transcript_done when only transcript.json is there. A box with no
# cache claims the retry and pays again, bounded by video.max_attempts.
#
# The jobs client functions (job_ledger_row, job_ledger_claim, job_ledger_put,
# _jobs_req) come from bin/jobs-client.sh, which bin/ticket-video-context.sh
# loads. The knobs come from vc_knob (bin/lib/video-context.sh).

# shellcheck source=cost-row.sh
command -v cost_append >/dev/null 2>&1 || . "${BASH_SOURCE[0]%/*}/cost-row.sh" 2>/dev/null || true

VL_KIND=video_media
VL_ASK_KIND=video_media_ask
VL_ALIAS_KIND=video_media_alias
VL_TERMINAL=ok,empty,failed,unavailable
# The stale_s range that the worker's POST /api/ledger/claim accepts
# (worker/jobs/src/routes/ledger.js). Not a knob: a value outside it is a 400.
# The knob video.claim_stale_s is clamped into it by _vl_stale_s.
VL_STALE_MIN_S=30
VL_STALE_MAX_S=86400

# _vl_stale_s <project> — video.claim_stale_s, clamped to the worker's range.
_vl_stale_s() {
  local s
  s=$(vc_knob claim_stale_s "${1:-}"); s="${s%%.*}"
  [[ $s =~ ^[0-9]+$ ]] || s="$VL_STALE_MIN_S"
  [ "$s" -lt "$VL_STALE_MIN_S" ] && s="$VL_STALE_MIN_S"
  [ "$s" -gt "$VL_STALE_MAX_S" ] && s="$VL_STALE_MAX_S"
  printf '%s' "$s"
}

# vl_mode — prints fleet or none.
vl_mode() {
  if command -v job_ledger_claim >/dev/null 2>&1 && command -v job_ledger_row >/dev/null 2>&1 \
     && [ -n "${JOBS_URL:-}" ] && [ -n "${HARNESS_SECRET:-}" ]; then
    printf 'fleet'
  else
    printf 'none'
  fi
}

# vl_key_ok <key> — rc 0 for a media key the store accepts: the KEY_RE of
# worker/jobs/src/routes/video-contexts.js and video-frames.js. upload is the
# attachment key from before BH-8846; paid rows still have it.
vl_key_ok() {
  [[ "${1:-}" =~ ^(loom|youtube|upload|ghasset|gdrive|zoom|fathom|vimeo|att):[A-Za-z0-9_-]{1,128}$ ]]
}

# vl_att_ok <key> — rc 0 for the content key of an attachment.
vl_att_ok() { [[ "${1:-}" =~ ^att:[0-9a-f]{64}$ ]]; }

# vl_alias_get <project>/upload:<id> — prints att:<sha256>. rc 0 found, 2 no
#   alias (also a value that is not a content key, and mode none), 1 the ledger
#   did not answer.
vl_alias_get() {
  local row rc=0 to
  [ "$(vl_mode)" = fleet ] || return 2
  row=$(job_ledger_row "$VL_ALIAS_KIND" "${1:-}") || rc=$?
  case "$rc" in 0) ;; 2) return 2 ;; *) return 1 ;; esac
  [ "$(jq -r '.status // empty' <<<"$row" 2>/dev/null)" = linked ] || return 2
  to=$(_vl_field "$(jq -r '.detail // empty' <<<"$row" 2>/dev/null)" to)
  vl_att_ok "$to" || return 2
  printf '%s' "$to"
}

# vl_alias_put <project>/upload:<id> <att:sha256> — rc 0 written, or mode none
#   (there is no fleet to tell); rc 1 not written.
vl_alias_put() {
  vl_att_ok "${2:-}" || return 1
  [ "$(vl_mode)" = fleet ] || return 0
  job_ledger_put "$VL_ALIAS_KIND" "${1:-}" linked "to=$2" >/dev/null && { vc_log "alias $1 $2"; return 0; }
  vc_log "alias $1 not written"
  return 1
}

# _vl_field <detail> <name> — one field of the detail string.
_vl_field() {
  local d=";${1:-}" n="${2:-}" v
  case "$d" in *";$n="*) ;; *) return 0 ;; esac
  v=${d#*;"$n"=}; v=${v%%;*}
  printf '%s' "$v"
}

# _vl_clean <text> — a reason that cannot break the detail format.
_vl_clean() {
  printf '%s' "${1:-}" | tr '\r\n;=' '  ,:' | cut -c1-200
}

# _vl_detail <attempts> <reason> <by> <stored>
_vl_detail() {
  printf 'attempts=%s;reason=%s;by=%s;stored=%s' "${1:-0}" "$(_vl_clean "${2:-}")" "${3:-none}" "${4:-0}"
}

# _vl_put <status> — the ledger row for the current key, from the VL_* state.
_vl_put() {
  local st="$1" rc=0
  job_ledger_put "$VL_KIND" "$VL_KEY" "$st" "$(_vl_detail "$VL_ATTEMPTS" "$VL_REASON" "$VL_BY" "$VL_STORED")" || rc=$?
  if [ "$rc" = 0 ]; then
    vc_log "ledger $VL_KEY $st"
  else
    vc_log "ledger $VL_KEY $st not written (rc $rc)"
  fi
  return "$rc"
}

# vl_prepare <project> <ticket> <key> <cache-dir> [replay-only]
#   Sets VL_STATE, VL_REASON, VL_ATTEMPTS (and VL_KEY, VL_PROJECT, VL_TICKET,
#   VL_BY, VL_STORED for the later calls of the same video). Always rc 0.
#   VL_STATE:
#     none             vl_mode none: run the BH-10112 path
#     replayed         ok/empty + a complete stored record: <cache>/context.json
#     replayed-partial ok/empty + a partial record: <cache>/transcript.json and
#                      <cache>/meta.json; the stills and points still run, no
#                      transcript spend
#     stored-missing   ok/empty and no stored record: no spend
#     terminal         failed or unavailable; VL_REASON from the detail
#     unread           replay-only, and nothing to replay
#     claimed          this process holds the claim: spend is allowed
#     busy             another box holds a live claim: no spend, no alert
#     down             the ledger did not answer: no Deepgram (fail closed on
#                      spend), the download and the free local transcriber run
vl_prepare() {
  local p="${1:-}" t="${2:-}" key="${3:-}" c="${4:-}" ro="${5:-}"
  local row rc st detail n stale held try
  VL_PROJECT="$p"; VL_TICKET="$t"; VL_KEY="$key"; VL_CACHE="$c"
  VL_STATE=none; VL_REASON=""; VL_ATTEMPTS=0; VL_BY=none; VL_STORED=0; VL_PRIOR=""; VL_DONE_STATUS=""; VL_PENDING_STATUS=""
  [ "$(vl_mode)" = fleet ] || return 0
  for try in 1 2; do
    rc=0; row=$(job_ledger_row "$VL_KIND" "$key") || rc=$?
    st=""; detail=""
    case "$rc" in
      0) st=$(jq -r '.status // empty' <<<"$row" 2>/dev/null)
         detail=$(jq -r '.detail // empty' <<<"$row" 2>/dev/null) ;;
      2) ;;
      *) _vl_down "$ro" "read rc $rc"; return 0 ;;
    esac
    VL_PRIOR="$st"
    n=$(_vl_field "$detail" attempts); [[ $n =~ ^[0-9]+$ ]] || n=0
    VL_ATTEMPTS="$n"
    case "$st" in
      ok|empty)
        VL_BY=$(_vl_field "$detail" by); VL_BY=${VL_BY:-none}
        VL_STORED=$(_vl_field "$detail" stored); VL_STORED=${VL_STORED:-0}
        _vl_replay "$key" "$c"; return 0 ;;
      failed|unavailable)
        VL_STATE=terminal
        VL_REASON=$(_vl_field "$detail" reason); VL_REASON=${VL_REASON:-$st}
        [ "$st" = unavailable ] && VL_REASON="unavailable: ${VL_REASON#unavailable: }"
        vc_log "ledger $key $st"
        return 0 ;;
    esac
    if [ -n "$ro" ]; then
      VL_STATE=unread; VL_REASON=not-read-yet
      vc_log "ledger $key unread"
      return 0
    fi
    # absent, retry, or working: the claim decides (the worker's clock judges
    # a stale working row, so two boxes never both win).
    stale=$(_vl_stale_s "$p")
    n=$((n + 1))
    rc=0; held=$(job_ledger_claim "$VL_KIND" "$key" working "$stale" "$VL_TERMINAL" "$(_vl_detail "$n" "" none 0)") || rc=$?
    case "$rc" in
      0) VL_STATE=claimed; VL_ATTEMPTS="$n"; vc_log "ledger $key claimed attempt $n"; return 0 ;;
      3) case "$held" in
           ok|empty|failed|unavailable) continue ;;   # finished between the read and the claim: read again
         esac
         VL_STATE=busy; VL_REASON=in-progress-elsewhere
         vc_log "ledger $key busy"
         return 0 ;;
      *) _vl_down "$ro" "claim rc $rc"; return 0 ;;
    esac
  done
  VL_STATE=busy; VL_REASON=in-progress-elsewhere
  vc_log "ledger $key busy"
  return 0
}

# _vl_down <replay-only> <why> — the ledger did not answer.
_vl_down() {
  if [ -n "${1:-}" ]; then
    VL_STATE=unread; VL_REASON=ledger-down
    vc_log "ledger $VL_KEY unread (down: $2)"
    return 0
  fi
  VL_STATE=down; VL_REASON=ledger-down
  vc_log "ledger $VL_KEY down ($2)"
  vc_alert "$VL_PROJECT" "$VL_TICKET" "$VL_KEY" ledger "$2; Deepgram is blocked for this video, the local transcriber runs"
}

# _vl_replay <key> <cache> — ok/empty: read the stored record into the cache.
_vl_replay() {
  local key="$1" c="$2" rec rc complete
  rc=0; rec=$(vl_store_get "$key") || rc=$?
  if [ "$rc" = 2 ]; then
    VL_STATE=stored-missing; VL_REASON=stored-context-missing
    vc_log "ledger $key stored-missing"
    return 0
  fi
  if [ "$rc" != 0 ] || ! jq -e '.context | type == "object"' <<<"$rec" >/dev/null 2>&1; then
    # Paid, but the store did not answer: no spend, the video is not read here.
    VL_STATE=stored-missing; VL_REASON=stored-context-unreadable
    vc_log "ledger $key stored-unreadable (rc $rc)"
    return 0
  fi
  mkdir -p "$c" || return 0
  complete=$(jq -r '.complete // 0' <<<"$rec")
  if [ "$complete" = 1 ] || [ "$complete" = true ]; then
    jq -c '.context' <<<"$rec" > "$c/context.json.tmp.$$" && mv -f "$c/context.json.tmp.$$" "$c/context.json"
    VL_STATE=replayed
  else
    jq -c '.context.lines // []' <<<"$rec" > "$c/transcript.json.tmp.$$" && mv -f "$c/transcript.json.tmp.$$" "$c/transcript.json"
    jq -c '.context | del(.lines)' <<<"$rec" > "$c/meta.json.tmp.$$" && mv -f "$c/meta.json.tmp.$$" "$c/meta.json"
    VL_STATE=replayed-partial
  fi
  vc_log "ledger $key $VL_STATE"
}

# vl_finish <key> <unavailable|fail> <reason> — a failure of the claimed run.
#   unavailable -> terminal unavailable (a client fact: no retry).
#   fail -> retry while attempts < video.max_attempts, else terminal failed.
vl_finish() {
  local key="${1:-}" out="${2:-}" reason="${3:-}" max
  [ "${VL_STATE:-}" = claimed ] && [ "$key" = "${VL_KEY:-}" ] || return 0
  VL_REASON="$reason"
  case "$out" in
    unavailable) VL_STATE=finished; _vl_put unavailable ;;
    fail)
      max=$(vc_knob max_attempts "${VL_PROJECT:-}"); max="${max%%.*}"
      [[ $max =~ ^[0-9]+$ ]] && [ "$max" -ge 1 ] || max=3
      VL_STATE=finished
      if [ "${VL_ATTEMPTS:-0}" -lt "$max" ]; then _vl_put retry; else _vl_put failed; fi ;;
    *) return 2 ;;
  esac
}

# vl_transcript_done <key> <cache> [by] — after <cache>/transcript.json exists:
#   store the partial record (lines + <cache>/meta.json), then write ok (1 line
#   or more) or empty (0 lines). Refuses (rc 1) when transcript.json is absent:
#   the ledger never says ok for a transcript that is not on disk. When the
#   store PUT fails, the ledger is NOT written: VL_PENDING_STATUS holds ok or
#   empty, <cache>/store-pending is written, and vl_context_done or vl_settle
#   ends it.
vl_transcript_done() {
  local key="${1:-}" c="${2:-}" by="${3:-}" nl rec st
  [ "${VL_STATE:-}" = claimed ] && [ "$key" = "${VL_KEY:-}" ] || return 0
  if [ ! -f "$c/transcript.json" ] || ! nl=$(jq -e 'length' "$c/transcript.json" 2>/dev/null); then
    vc_log "ledger $key ok refused: no transcript.json"
    return 1
  fi
  [ -n "$by" ] && VL_BY="$by"
  st=empty; [ "$nl" -gt 0 ] && st=ok
  rec=$(_vl_partial "$c") || rec=""
  VL_STORED=0
  if [ -n "$rec" ] && vl_store_put "$key" 0 "$rec"; then
    VL_STORED=1; VL_REASON=""; VL_PENDING_STATUS=""
    _vl_put "$st"
    VL_DONE_STATUS="$st"
    rm -f "$c/store-pending"
  else
    VL_PENDING_STATUS="$st"
    : > "$c/store-pending"
    vc_log "ledger $key $st held: the store PUT failed"
  fi
  return 0
}

# _vl_partial <cache> — the partial record: meta.json fields plus the lines.
_vl_partial() {
  local c="$1"
  if [ -s "$c/meta.json" ]; then
    jq -c --slurpfile l "$c/transcript.json" '. + {lines: $l[0]}' "$c/meta.json" 2>/dev/null
  else
    jq -c '{lines: .}' "$c/transcript.json" 2>/dev/null
  fi
}

# vl_context_done <key> <cache> — after <cache>/context.json exists: store the
#   complete record. For the claimed run whose partial store failed, this
#   store success writes the held ok or empty (stored=1). rc 1 when the PUT
#   failed.
vl_context_done() {
  local key="${1:-}" c="${2:-}"
  case "${VL_STATE:-}" in claimed|replayed-partial) ;; *) return 0 ;; esac
  [ "$key" = "${VL_KEY:-}" ] && [ -s "$c/context.json" ] || return 0
  vl_store_put "$key" 1 "$(cat "$c/context.json")" || { vc_log "ledger $key complete store PUT failed"; return 1; }
  rm -f "$c/store-pending"
  if [ "$VL_STATE" = claimed ] && [ -n "${VL_PENDING_STATUS:-}" ]; then
    VL_STORED=1; VL_REASON=""
    _vl_put "$VL_PENDING_STATUS"
    VL_DONE_STATUS="$VL_PENDING_STATUS"; VL_PENDING_STATUS=""
  fi
  return 0
}

# vl_settle <key> — the end of a claimed run. When the transcript was paid but
#   no store PUT succeeded: one `store` alert, and the ledger goes to retry
#   (failed at video.max_attempts), never to working and never to ok.
vl_settle() {
  local key="${1:-}"
  [ "${VL_STATE:-}" = claimed ] && [ "$key" = "${VL_KEY:-}" ] && [ -n "${VL_PENDING_STATUS:-}" ] || return 0
  VL_PENDING_STATUS=""
  vc_alert "${VL_PROJECT:-}" "${VL_TICKET:-}" "$key" store "the transcript is paid and not in the fleet store; the box cache keeps it"
  vl_finish "$key" fail store
}

# vl_repair <project> <ticket> <key> <cache> — the cache-hit path with
#   <cache>/store-pending: claim, PUT the local context.json, and write ok or
#   empty. No download and no Deepgram call. Another box's record clears it.
vl_repair() {
  local p="${1:-}" t="${2:-}" key="${3:-}" c="${4:-}" nl
  [ -f "$c/store-pending" ] && [ -s "$c/context.json" ] || return 0
  vl_prepare "$p" "$t" "$key" "$c"
  case "$VL_STATE" in
    claimed)
      nl=$(jq -r '.lines | length' "$c/context.json" 2>/dev/null); [[ $nl =~ ^[0-9]+$ ]] || nl=0
      VL_PENDING_STATUS=empty; [ "$nl" -gt 0 ] && VL_PENDING_STATUS=ok
      VL_BY=$(jq -r '.transcriber // "none"' "$c/context.json" 2>/dev/null); VL_BY=${VL_BY:-none}
      vc_log "ledger $key repair: PUT from the box cache"
      vl_context_done "$key" "$c" && vc_alert_resolve "$p" "$t" "$key"
      vl_settle "$key" ;;
    replayed-partial) vl_context_done "$key" "$c" ;;
    replayed) rm -f "$c/store-pending" ;;
  esac
  return 0
}

# vl_store_get <key> — GET /api/video-contexts?key=. rc 0 and the JSON
#   {key, complete, context, updated_at}; rc 2 no record; rc 1 not reachable.
vl_store_get() {
  local key="${1:-}" q
  vl_key_ok "$key" || return 1
  [ "$(vl_mode)" = fleet ] || return 1
  q=$(jq -nr --arg v "$key" '$v|@uri') || return 1
  _jobs_req GET "/api/video-contexts?key=$q"
}

# vl_store_put <key> <complete 0|1> <context-json> — PUT /api/video-contexts
#   with exactly {key, complete, context, project, ticket}. A body over 64 KB
#   rides in a file (bin/lib/jobs/req.sh). rc 0 on a 2xx (a partial that does
#   not replace a complete record answers stored:false, still rc 0).
vl_store_put() {
  local key="${1:-}" comp="${2:-0}" ctx="${3:-}" body
  vl_key_ok "$key" || return 1
  [ "$(vl_mode)" = fleet ] || return 1
  case "$comp" in 1|true) comp=1 ;; *) comp=0 ;; esac
  body=$(jq -c --arg k "$key" --argjson cp "$comp" --arg p "${VL_PROJECT:-}" --arg t "${VL_TICKET:-}" \
    '{key: $k, complete: $cp, context: ., project: $p, ticket: $t}' <<<"$ctx" 2>/dev/null) || return 1
  [ -n "$body" ] || return 1
  _jobs_req PUT /api/video-contexts "$body" >/dev/null
}

# vl_billed_s <raw-deepgram.json> <fallback-s> — the seconds Deepgram bills:
#   .metadata.duration of the raw answer, else the step's length.
vl_billed_s() {
  local v=""
  [ -s "${1:-}" ] && v=$(jq -r '.metadata.duration // empty' "$1" 2>/dev/null)
  [[ $v =~ ^[0-9]+(\.[0-9]+)?$ ]] || v="${2:-0}"
  printf '%s' "$v"
}

# vl_cost_row <project> <ticket> <key> <step> <billed_s> <rc> — one 26-column
#   row in logs/cost.csv per Deepgram call: stage video-transcript, runner
#   deepgram, model nova-3, cost = billed_s / 60 x video.deepgram_usd_per_min
#   (0 and row_source unbilled when the call failed). Written in every mode.
vl_cost_row() {
  local p="${1:-}" t="${2:-}" key="${3:-}" step="${4:-0}" bs="${5:-0}" rc="${6:-0}" r rate usd src row
  r=$(_vc_root); [ -n "$r" ] || return 0
  command -v cost_append >/dev/null 2>&1 && command -v cost_csv_field >/dev/null 2>&1 || return 0
  [[ $bs =~ ^[0-9]+(\.[0-9]+)?$ ]] || bs=0
  [[ $rc =~ ^[0-9]+$ ]] || rc=1
  rate=$(vc_knob deepgram_usd_per_min "$p")
  if [ "$rc" = 0 ]; then
    usd=$(awk -v s="$bs" -v m="$rate" 'BEGIN { printf "%.6f", s / 60 * m }'); src=vendor
  else
    usd=0; src=unbilled
  fi
  row="$(_vc_now),$(cost_csv_field "$(hostname 2>/dev/null)"),$(cost_csv_field "$p"),video-transcript,deepgram,nova-3,$rc,$bs,0,0,0,0,$usd,metered,none,deepgram,,$src,,$(cost_csv_field "$t"),,,,$(cost_csv_field "media=$key step=$step billed_s=$bs"),video-context,"
  (
    # shellcheck disable=SC2034  # cost_append reads both
    HARNESS="$r"; COST="$r/logs/cost.csv"
    mkdir -p "$r/logs" "$r/locks" 2>/dev/null
    [ -f "$COST" ] || printf '%s\n' "${COST_ROW_HDR:-}" > "$COST" 2>/dev/null
    cost_append "$row"
  )
  vc_log "cost $key step $step $usd"
  return 0
}

# vl_ask_state <key> — prints asked, open or down (kind video_media_ask).
vl_ask_state() {
  local key="${1:-}" row rc
  [ "$(vl_mode)" = fleet ] || { printf 'down'; return 0; }
  rc=0; row=$(job_ledger_row "$VL_ASK_KIND" "$key") || rc=$?
  case "$rc" in
    0) if [ "$(jq -r '.status // empty' <<<"$row" 2>/dev/null)" = asked ]; then printf 'asked'; else printf 'open'; fi ;;
    2) printf 'open' ;;
    *) printf 'down' ;;
  esac
}

# vl_ask_claim <key> — the one ask per media key. Prints CLAIMED (rc 0) the
#   first time only, ALREADY (rc 3) after, DOWN (rc 1) when the ledger does not
#   answer, nothing and rc 2 for a bad key. The claim is taken BEFORE the
#   comment is posted, so a failed post never makes a second ask.
vl_ask_claim() {
  local key="${1:-}" rc
  vl_key_ok "$key" || return 2
  [ "$(vl_mode)" = fleet ] || { printf 'DOWN\n'; return 1; }
  # `asked` is terminal, so stale_s has no effect; it must still be in the
  # worker's range, or the claim is a 400 and reads as DOWN.
  rc=0; job_ledger_claim "$VL_ASK_KIND" "$key" asked "$(_vl_stale_s "")" asked "by=${JOBS_BOX:-$(hostname 2>/dev/null)}" >/dev/null || rc=$?
  case "$rc" in
    0) printf 'CLAIMED\n'; vc_log "ask $key claimed"; return 0 ;;
    3) printf 'ALREADY\n'; return 3 ;;
    *) printf 'DOWN\n'; return 1 ;;
  esac
}
