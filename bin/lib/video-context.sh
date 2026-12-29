# shellcheck shell=bash
# bin/lib/video-context.sh — a ticket's video context (BH-10112). Sourced only.
# docs/VIDEO-CONTEXT.md has the format, the knobs and the alerts.
#
# One format, one writer. vc_normalize turns a board's ticket answer into the
# block below; vc_fallback makes the same block on this box when the board has
# no video fields and the ticket links or attaches a video or audio file.
#
#   {source: "board"|"fallback"|"none", videoCheck, listConfirmed, note,
#    videos: [{n, id, status, statusReason, transcript, lines: [{atSec, text}],
#              frames: [{file, url, atSec}], points: [{id, boardId, atSec, text, kind}],
#              framesOmitted: [{atSec, why: "cap"|"duplicate", cap}] (fallback only, BH-8845),
#              listVersion, confirmed, corrections: []}]}
#
# Point ids are always V<n>-P<k> (video n, point k), so a plan maps one id to
# one point however the board numbers its own points (boardId keeps that).
# The root is ${HARNESS:-${H:-}} and nothing else (D43): an empty root refuses.

# vc_knob <name> [project] — one knob: env VIDEO_<NAME> (the project env file is
# sourced by every caller), then settings row video.<name>.<project>, then
# video.<name>, then the code fallback below. Each fallback equals its seed row
# in worker/jobs/schema.d/202612110736-bh-10112-video-knobs.sql.
vc_knob() {
  local name="${1:-}" p="${2:-}" envn v k rc def
  case "$name" in
    scene_threshold)          def=0.30 ;;  # settings row video.scene_threshold
    min_gap_s)                def=2 ;;     # settings row video.min_gap_s
    time_floor_s)             def=30 ;;    # settings row video.time_floor_s
    step_s)                   def=600 ;;   # settings row video.step_s
    points_step_chars)        def=40000 ;; # settings row video.points_step_chars
    download_timeout_s)       def=900 ;;   # settings row video.download_timeout_s
    transcript_timeout_s)     def=900 ;;   # settings row video.transcript_timeout_s
    points_timeout_s)         def=600 ;;   # settings row video.points_timeout_s
    context_window_s)         def=15 ;;    # settings row video.context_window_s
    cache_retention_days)     def=30 ;;    # settings row video.cache_retention_days
    board_timeout_s)          def=30 ;;    # settings row video.board_timeout_s
    cost_alert_usd)           def=5 ;;     # settings row video.cost_alert_usd
    needs_confirmation_blocks) def=0 ;;    # settings row video.needs_confirmation_blocks.<project> (no seed row: none reads 0)
    # BH-8844: seeds in worker/jobs/schema.d/*-bh-8844-video-contexts.sql
    max_attempts)             def=3 ;;     # settings row video.max_attempts
    claim_stale_s)            def=7200 ;;  # settings row video.claim_stale_s
    deepgram_cap_s)           def=3600 ;;  # settings row video.deepgram_cap_s (0 = no cap)
    deepgram_usd_per_min)     def=0.0063 ;; # settings row video.deepgram_usd_per_min
    block_budget_pct)         def=25 ;;    # settings row video.block_budget_pct
    # BH-8845: seeds in worker/jobs/schema.d/*-bh-8845-video-frames.sql
    frames_per_video)         def=12 ;;    # settings row video.frames_per_video
    frames_per_ticket)        def=20 ;;    # settings row video.frames_per_ticket
    frames_ticket_max_bytes)  def=6000000 ;; # settings row video.frames_ticket_max_bytes
    frame_max_width)          def=1280 ;;  # settings row video.frame_max_width
    frame_dedupe_max_diff)    def=16 ;;    # settings row video.frame_dedupe_max_diff
    *) return 1 ;;
  esac
  envn="VIDEO_$(printf '%s' "$name" | tr '[:lower:]' '[:upper:]')"
  v="${!envn:-}"
  if [ -z "$v" ] && command -v setting_get >/dev/null 2>&1; then
    for k in ${p:+"video.$name.$p"} "video.$name"; do
      [ "${#k}" -le 64 ] || continue
      rc=0; v=$(setting_get "$k" 2>/dev/null) || rc=$?
      [ "$rc" = 0 ] && [ -n "$v" ] && break
      v=""
      [ "$rc" = 2 ] || break
    done
  fi
  [[ "$v" =~ ^[0-9]+(\.[0-9]+)?$ ]] || v="$def"
  printf '%s' "$v"
}

# The fleet ledger and the paid-result store (BH-8844).
# shellcheck source=video-ledger.sh
. "${BASH_SOURCE[0]%/*}/video-ledger.sh" || return 1
# The source kinds and the content key of an attachment (BH-8846).
# shellcheck source=video-sources.sh
. "${BASH_SOURCE[0]%/*}/video-sources.sh" || return 1
# The choice of stills, their fleet store and the `## Video frames` block (BH-8845).
# shellcheck source=video-frames.sh
. "${BASH_SOURCE[0]%/*}/video-frames.sh" || return 1

# vc_empty [note] — the block for a ticket with no video data.
vc_empty() {
  jq -nc --arg n "${1:-no video data from this board}" \
    '{source:"none", videoCheck:"none", listConfirmed:false, note:$n, videos:[]}'
}

# vc_normalize <answer-file> [base] — the board answer as the block, on stdout.
# Any answer that is not a JSON object with videoCheck or videos is the empty
# block. A pathname frame is resolved against <base>. Always rc 0.
vc_normalize() {
  local f="${1:-}" base="${2:-}" out
  out=$(jq -c --arg base "$base" '
    def kind: (tostring | ascii_downcase) as $k
      | if ($k | IN("look","behavior","data","copy","other")) then $k else "other" end;
    def num: if type == "number" then . elif type == "string" then (tonumber? // 0) else 0 end;
    def lines: if type == "array" then
        [ .[] | if type == "object" then {atSec: ((.atSec // .start // 0) | num), text: ((.text // .transcript // "") | tostring)}
                else {atSec: 0, text: tostring} end ]
      elif type == "string" and . != "" then [{atSec: 0, text: .}]
      else [] end;
    def absurl: if . == null or . == "" then null
      elif test("^https?://") then .
      elif startswith("/") and $base != "" then $base + .
      else . end;
    if type != "object" then null else
    (.ticket // .) as $t
    | if (($t | type) != "object") or (($t.videoCheck // null) == null and (($t.videos // null) | type) != "array") then null
      else
        ($t.videos // [] | if type == "array" then . else [] end) as $v
        | {source: "board",
           videoCheck: (($t.videoCheck // "none") | tostring | ascii_downcase),
           videos: [ $v | to_entries[] | (.key + 1) as $n | .value | select(type == "object") | {
             n: $n,
             id: ((.id // ("video-" + ($n | tostring))) | tostring),
             status: ((.status // "ready") | tostring | ascii_downcase),
             statusReason: ((.statusReason // .reason // .error // "") | tostring),
             lines: ((.transcript // []) | lines),
             frames: [ (.frames // [])[]? | select(type == "object")
                       | {file: null, url: ((.url // .pathname) | absurl), atSec: ((.atSec // 0) | num)} ],
             points: [ (.points // []) | to_entries[] | (.key + 1) as $k | .value | select(type == "object") | {
                       id: ("V\($n)-P\($k)"), boardId: ((.id // $k) | tostring),
                       atSec: ((.atSec // 0) | num), text: ((.text // "") | tostring), kind: ((.kind // "other") | kind)} ],
             listVersion: (.listVersion // null),
             confirmed: (.confirmed == true),
             corrections: ((.corrections // []) | if type == "array" then . else [] end)
           } | .transcript = ([.lines[].text] | join(" ")) ] }
        | .listConfirmed = ((.videos | length) > 0 and all(.videos[]; .confirmed))
        | .note = (if (.videos | length) == 0 then "videoCheck=\(.videoCheck), no videos in the answer" else "" end)
      end
    end' "$f" 2>/dev/null) || out=""
  if [ -z "$out" ] || [ "$out" = null ]; then vc_empty; else printf '%s\n' "$out"; fi
}

# vc_fetch_stills <block-file> <build> [token] — download each frame url to
# <build>/video/<n>/still-<atSec>.jpg and set .file. A frame that fails keeps
# its url and file:null; that is not an error. Rewrites the block file.
vc_fetch_stills() {
  local bf="${1:-}" build="${2:-}" tok="${3:-}" rows n idx url at dst out tmp tmo
  [ -s "$bf" ] && [ -n "$build" ] || return 0
  tmo=$(vc_knob board_timeout_s); tmo="${tmo%%.*}"
  rows=$(jq -r '.videos[] | .n as $n | .frames | to_entries[] | [$n, .key, (.value.url // ""), .value.atSec] | @tsv' "$bf" 2>/dev/null) || return 0
  tmp="$bf.stills.$$"; cp "$bf" "$tmp" || return 0
  while IFS=$'\t' read -r n idx url at; do
    [ -n "$n" ] && [ -n "$url" ] || continue
    case "$url" in http://*|https://*) ;; *) continue ;; esac
    mkdir -p "$build/video/$n" || continue
    dst="$build/video/$n/still-$at.jpg"
    # The token rides in a curl config on stdin, never in argv.
    if { printf 'header = "User-Agent: curl/8"\n'; [ -n "$tok" ] && printf 'header = "Authorization: Bearer %s"\n' "$tok"; } \
         | curl -sS -f -m "$tmo" -K - -o "$dst.part" -- "$url" 2>/dev/null \
       && [ -s "$dst.part" ] && mv -f "$dst.part" "$dst"; then
      out=$(jq -c --argjson n "$n" --argjson i "$idx" --arg f "$dst" \
        '(.videos[] | select(.n == $n) | .frames[$i].file) = $f' "$tmp") && printf '%s\n' "$out" > "$tmp"
    else
      rm -f "$dst.part"
    fi
  done <<<"$rows"
  mv -f "$tmp" "$bf"
}

# ---- the fallback (BH-10112 T3, T10) ----------------------------------------
# The context made on this box when the board gives no video fields. Each step
# writes its own file in state/video-cache/<sha256 of the source key>/ (temp +
# rename), so a rerun resumes at the step that failed and a finished video is
# a cache hit: 0 downloads, 0 transcript calls, 0 model calls.

_vc_root() { printf '%s' "${HARNESS:-${H:-}}"; }
_vc_lib() { printf '%s' "${BASH_SOURCE[0]%/*}"; }
_vc_sha() { printf '%s' "$1" | sha256sum | cut -c1-64; }
_vc_now() { date -u +%Y-%m-%dT%H:%M:%SZ; }

# vc_log <line> — one line in logs/video-context.log. The line starts with its
# verb (download, transcript, stills, points, cache-hit, problem, video-cache:)
# so a reader counts a verb with ^<verb>; the time is the last field.
vc_log() {
  local r; r=$(_vc_root); [ -n "$r" ] || return 0
  mkdir -p "$r/logs" 2>/dev/null
  printf '%s at %s\n' "$*" "$(_vc_now)" >> "$r/logs/video-context.log" 2>/dev/null
  return 0
}

# _vc_alert_id <project> <key> <reason> — video.<project>.<sha12>.<reason>.
_vc_alert_id() {
  printf 'video.%s.%s.%s' "$1" "$(_vc_sha "$2" | cut -c1-12)" "$(printf '%s' "$3" | tr -c 'A-Za-z0-9_.-' '-')"
}

# vc_alert <project> <ticket> <key> <reason> [detail] — one warn alert per video
# and reason. The --id holds the condition open, so a repeat is not sent again.
vc_alert() {
  local p="$1" t="$2" k="$3" reason="$4" detail="${5:-}" r
  r=$(_vc_root)
  vc_log "problem $k $reason${detail:+: $detail}"
  [ -x "$r/bin/lane-alert.sh" ] || return 0
  "$r/bin/lane-alert.sh" --severity warn --id "$(_vc_alert_id "$p" "$k" "$reason")" video \
    "$p $t: $reason for $k${detail:+ ($detail)}" >/dev/null 2>&1 || true
}

# vc_alert_resolve <project> <ticket> <key> — close every video alert of this
# source that is open (a later success). An id with no state file is skipped.
vc_alert_resolve() {
  local p="$1" t="$2" k="$3" r reason id
  r=$(_vc_root)
  [ -x "$r/bin/lane-alert.sh" ] || return 0
  for reason in download ledger store tool-missing:ffmpeg tool-missing:yt-dlp transcript transcript-deepgram stills points no-model prompt-missing; do
    id=$(_vc_alert_id "$p" "$k" "$reason")
    [ -f "$r/state/alerts/$id.json" ] || continue
    "$r/bin/lane-alert.sh" --resolve --id "$id" video "$p $t: $reason for $k works again" >/dev/null 2>&1 || true
  done
}

# vc_scan_links <answer-file> — one `key<TAB>kind<TAB>url` line per video the
# ticket links or attaches, first seen first, no key twice. Read: the title,
# the body, the description, every comment body and every attachment (ticket
# and comment). Skipped: fenced code blocks, and comments by a bot (our own
# comments quote links). Keys: loom:<id>, youtube:<id>, ghasset:<uuid>,
# gdrive:<id>, gdrive-folder:<id> (not a video, see vc_fallback), zoom:<path id,
# or its sha256 when the key rule refuses it>, fathom:<id>, vimeo:<digits>, and
# upload:<attachment id>, which vc_fallback turns into att:<sha256>. The key
# never holds a passcode, a Vimeo hash or a signed URL. The url of a Zoom link
# keeps pwd= and the one of a Vimeo link its hash, because the download needs
# them: write down _vc_source_url of it, never the url. When a key is linked
# twice and only the later link has the passcode or hash, that url is used.
vc_scan_links() {
  python3 -I - "${1:-}" <<'PY'
import json, re, sys, hashlib
try:
    doc = json.load(open(sys.argv[1], encoding="utf-8"))
except Exception:
    sys.exit(0)
if not isinstance(doc, dict):
    sys.exit(0)
t = doc.get("ticket") if isinstance(doc.get("ticket"), dict) else doc
comments = None
for c in (doc.get("comments"), t.get("comments"), (doc.get("data") or {}).get("comments") if isinstance(doc.get("data"), dict) else None):
    if isinstance(c, list):
        comments = c
        break
comments = comments or []
B = r"(?:^|(?<=[^A-Za-z0-9.\-]))"
PATS = [
    ("loom", re.compile(B + r"(?:https?://)?(?:www\.)?loom\.com/(?:share|embed)/([A-Za-z0-9]{3,})")),
    ("youtube", re.compile(B + r"(?:https?://)?(?:www\.|m\.)?youtube\.com/watch\?(?:[^\s#]*&)?v=([A-Za-z0-9_-]{6,})")),
    ("youtube", re.compile(B + r"(?:https?://)?(?:www\.|m\.)?youtube\.com/shorts/([A-Za-z0-9_-]{6,})")),
    ("youtube", re.compile(B + r"(?:https?://)?youtu\.be/([A-Za-z0-9_-]{6,})")),
    ("ghasset", re.compile(B + r"(?:https?://)?github\.com/user-attachments/assets/([0-9a-fA-F-]{36})")),
]
# The kinds of BH-8846. Q is the rest of the link: the query, up to a character
# that ends a link in prose or markdown.
Q = r"(\?[^\s<>\"'`)\]]*)?"
GID = r"([A-Za-z0-9_-]{28,128})(?![A-Za-z0-9_-])"
NUM = r"([0-9]{6,20})(?![A-Za-z0-9])"
VHASH = r"(?:/([0-9a-f]{10})(?![A-Za-z0-9]))?"
H = B + r"(?:https?://)?"
def param(q, name):
    # &amp; is how a link looks in an HTML body. Only the ampersand is decoded:
    # html.unescape would also change a value such as x&copy=1.
    m = re.search(r"[?&]%s=([^&#]*)" % name, re.sub(r"&(?:amp|#0*38|#x0*26);", "&", q or "", flags=re.I))
    return m.group(1) if m else ""
def drive(m):
    return "gdrive:" + m.group(1), "gdrive", "https://drive.google.com/file/d/%s/view" % m.group(1), False
def drive_uc(m):
    v = param(m.group(1), "id")
    return drive(re.match(GID, v)) if re.fullmatch(GID, v) else None
def folder(m):
    return "gdrive-folder:" + m.group(1), "gdrive-folder", "https://drive.google.com/drive/folders/%s" % m.group(1), False
def zoom(m):
    host, how, pid = m.group(1).lower(), m.group(2), m.group(3).rstrip(".")
    if not pid:
        return None
    key = pid if re.fullmatch(r"[A-Za-z0-9_-]{1,128}", pid) else hashlib.sha256(pid.encode()).hexdigest()
    # A link at the end of a sentence: its last dot or comma is not the passcode.
    pwd = param(m.group(4), "pwd").rstrip(".,;:")
    return "zoom:" + key, "zoom", "https://%s/rec/%s/%s%s" % (host, how, pid, "?pwd=" + pwd if pwd else ""), bool(pwd)
def fathom(m):
    return "fathom:" + m.group(1), "fathom", "https://fathom.video/share/" + m.group(1), False
def vimeo(m):
    h = m.group(2) or ""
    return "vimeo:" + m.group(1), "vimeo", "https://vimeo.com/" + m.group(1) + ("/" + h if h else ""), bool(h)
def vimeo_player(m):
    h = param(m.group(2), "h")
    h = h if re.fullmatch(r"[0-9a-f]{10}", h) else ""
    return "vimeo:" + m.group(1), "vimeo", "https://vimeo.com/" + m.group(1) + ("/" + h if h else ""), bool(h)
MORE = [
    (re.compile(H + r"(?:drive|docs)\.google\.com/file/(?:u/[0-9]+/)?d/" + GID), drive),
    (re.compile(H + r"(?:drive|docs)\.google\.com/uc" + Q), drive_uc),
    (re.compile(H + r"drive\.google\.com/drive/(?:u/[0-9]+/)?folders/" + GID), folder),
    (re.compile(H + r"((?:[A-Za-z0-9-]+\.)?zoom\.us)/rec/(share|play)/([\w.-]+)" + Q, re.A), zoom),
    (re.compile(H + r"(?:www\.)?fathom\.video/share/([A-Za-z0-9_-]{6,128})(?![A-Za-z0-9_-])"), fathom),
    (re.compile(H + r"(?:www\.)?vimeo\.com/(?:channels/[A-Za-z0-9_-]+/|manage/videos/)?" + NUM + VHASH), vimeo),
    (re.compile(H + r"player\.vimeo\.com/video/" + NUM + Q), vimeo_player),
]
URLS = {"loom": "https://www.loom.com/share/%s", "youtube": "https://www.youtube.com/watch?v=%s",
        "ghasset": "https://github.com/user-attachments/assets/%s"}
VEXT = re.compile(r"\.(mp4|mov|webm|mkv|m4v|mp3|m4a|wav|ogg|oga|opus|aac|flac|amr)$", re.I)
found = {}   # key -> (kind, url, the url holds a passcode or a hash), in first-seen order
def emit(key, kind, url, secret=False):
    if key not in found or (secret and not found[key][2]):
        found[key] = (kind, url, secret)
def unfence(s):
    out, fence = [], False
    for ln in s.splitlines():
        if re.match(r"^\s*(```|~~~)", ln):
            fence = not fence
            continue
        if not fence:
            out.append(ln)
    return "\n".join(out)
def scan_text(s):
    if not isinstance(s, str) or not s:
        return
    s = unfence(s)
    hits = []
    for kind, rx in PATS:
        for m in rx.finditer(s):
            hits.append((m.start(), "%s:%s" % (kind, m.group(1)), kind, URLS[kind] % m.group(1), False))
    for rx, make in MORE:
        for m in rx.finditer(s):
            hit = make(m)
            if hit:
                hits.append((m.start(),) + hit)
    for h in sorted(hits):
        emit(*h[1:])
def scan_att(atts):
    if not isinstance(atts, list):
        return
    for a in atts:
        if not isinstance(a, dict):
            continue
        typ = str(a.get("type") or a.get("mimeType") or a.get("contentType") or "").lower()
        name = str(a.get("name") or a.get("fileName") or a.get("filename") or "")
        url = a.get("url") or a.get("pathname") or ""
        if not (typ.startswith(("video/", "audio/")) or VEXT.search(name)) or not url:
            continue
        aid = a.get("id") or hashlib.sha256(str(url).split("?")[0].encode()).hexdigest()[:16]
        emit("upload:%s" % aid, "upload", url)
def is_bot(c):
    for u in (c.get("user"), c.get("author")):
        if isinstance(u, dict):
            if str(u.get("type") or "").lower() == "bot" or str(u.get("login") or "").endswith("[bot]"):
                return True
    return False
for f in ("title", "body", "description"):
    scan_text(t.get(f))
scan_att(t.get("attachments"))
if t is not doc:
    scan_att(doc.get("attachments"))
for c in comments:
    if not isinstance(c, dict) or is_bot(c):
        continue
    scan_text(c.get("body"))
    scan_att(c.get("attachments"))
for key, (kind, url, _) in found.items():
    print("%s\t%s\t%s" % (key, kind, url))
PY
}

# vc_prune — remove cache dirs older than video.cache_retention_days; one line.
vc_prune() {
  local r days n=0 d
  r=$(_vc_root); [ -n "$r" ] || return 0
  days=$(vc_knob cache_retention_days)
  days="${days%%.*}"
  if [ -d "$r/state/video-cache" ]; then
    while IFS= read -r d; do
      [ -n "$d" ] || continue
      rm -rf -- "$d" && n=$((n+1))
    done < <(find "$r/state/video-cache" -mindepth 1 -maxdepth 1 -type d -mtime +"$days" 2>/dev/null)
  fi
  vc_log "video-cache: pruned $n dirs older than $days days"
}

# _vc_put <file> — stdin to <file> through a temp file and a rename.
_vc_put() { cat > "$1.tmp.$$" && mv -f "$1.tmp.$$" "$1"; }

# _vc_duration <ffmpeg> <media> — the duration in seconds, from ffmpeg's header.
_vc_duration() {
  "$1" -nostdin -hide_banner -i "$2" 2>&1 | sed -n 's/.*Duration: \([0-9]*\):\([0-9]*\):\([0-9.]*\).*/\1 \2 \3/p' \
    | head -n 1 | awk '{printf "%.2f", $1*3600 + $2*60 + $3}'
}

# _vc_download <kind> <url> <out> <timeout>
_vc_download() {
  local kind="$1" url="$2" out="$3" tmo="$4" tok="" rc
  case "$kind" in
    loom|youtube|gdrive|zoom|fathom|vimeo)
      # shellcheck source=vendor/ytdlp.sh
      . "$(_vc_lib)/vendor/ytdlp.sh" || return 1
      ytdlp_fetch "$url" "$out" "$tmo"; rc=$?
      [ "$rc" = 3 ] && return 3
      return "$rc" ;;
    ghasset)
      command -v gh >/dev/null 2>&1 && tok=$(gh auth token 2>/dev/null)
      [ -n "$tok" ] || return 1
      printf 'header = "Authorization: token %s"\n' "$tok" \
        | curl -sS -f -L -m "$tmo" -K - -o "$out.part" -- "$url" 2>/dev/null && mv -f "$out.part" "$out" ;;
    upload|att)
      case "$url" in /*) url="${VC_BOARD_BASE:-}$url" ;; esac
      case "$url" in https://*|http://*) ;; *) return 1 ;; esac
      if [ -n "${VC_BOARD_TOKEN:-}" ]; then
        printf 'header = "Authorization: Bearer %s"\n' "$VC_BOARD_TOKEN" \
          | curl -sS -f -L -m "$tmo" -K - -o "$out.part" -- "$url" 2>/dev/null && mv -f "$out.part" "$out"
      else
        curl -sS -f -L -m "$tmo" -o "$out.part" -- "$url" 2>/dev/null && mv -f "$out.part" "$out"
      fi ;;
    *) return 1 ;;
  esac
}

# _vc_transcribe_step <wav> <offset> <timeout> [step] [step-len] [deepgram 0|1]
# — `atSec<TAB>text` lines with the offset added. Deepgram when
# DEEPGRAM_API_KEY is set, the caller allows it (arg 6, default 1: the BH-8844
# cap and a down ledger say 0) and VC_DG_FAILED is 0 (set to 1 after one
# failure in this video, so a failed vendor is not asked again per step); else
# bin/transcribe.sh --segments. Each Deepgram call keeps its raw answer in
# $VC_CACHE/dg-<step>.json and writes one cost row (vl_cost_row) for
# $VC_KEY. Sets VC_STEP_BY to deepgram or local. rc 1 when every path failed;
# sets VC_DG_ALERT=1 on a Deepgram failure.
_vc_transcribe_step() {
  local wav="$1" off="$2" tmo="$3" si="${4:-0}" slen="${5:-0}" dgok="${6:-1}" r out rc=1 dgrc raw=""
  r=$(_vc_root)
  VC_STEP_BY=""
  if [ -n "${DEEPGRAM_API_KEY:-}" ] && [ "${VC_DG_FAILED:-0}" = 0 ] && [ "$dgok" = 1 ]; then
    [ -n "${VC_CACHE:-}" ] && raw="$VC_CACHE/dg-$si.json" && rm -f "$raw"
    # shellcheck source=vendor/deepgram.sh
    if . "$(_vc_lib)/vendor/deepgram.sh"; then
      dgrc=0; out=$(DG_RAW_OUT="$raw" deepgram_transcribe DEEPGRAM_API_KEY "$wav" "$tmo" 2>/dev/null) || dgrc=$?
      # rc 3 (no key) and rc 2/70 (no call made) bill nothing: no row.
      case "$dgrc" in 0|1) vl_cost_row "${VC_PROJECT:-}" "${VC_TICKET:-}" "${VC_KEY:-}" "$si" "$(vl_billed_s "$raw" "$slen")" "$dgrc" ;; esac
    else
      dgrc=1
    fi
    if [ "$dgrc" = 0 ]; then
      rc=0; VC_STEP_BY=deepgram
    else
      VC_DG_FAILED=1; VC_DG_ALERT=1
    fi
  fi
  if [ "$rc" != 0 ] && [ -x "$r/bin/transcribe.sh" ]; then
    out=$(timeout "$tmo" "$r/bin/transcribe.sh" --segments "$wav" 2>/dev/null) && { rc=0; VC_STEP_BY=local; }
  fi
  [ "$rc" = 0 ] || return 1
  awk -F'\t' -v o="$off" 'NF >= 2 && $2 != "" { printf "%s\t%s\n", $1 + o, $2 }' <<<"$out"
}

# _vc_stills <ffmpeg> <media> <duration> <dir> — the stills of one video. The
# candidates are 0 and each scene cut at least video.min_gap_s after the last
# one; vf_choose (video-frames.sh) drops near-identical ones, adds the floor
# stills and applies the cap. Writes <dir>/still-<t>.jpg for each kept still and
# prints `t<TAB>file` lines. rc 1 on a failure.
_vc_stills() {
  local ff="$1" media="$2" dur="$3" dir="$4" thr gap cuts
  thr=$(vc_knob scene_threshold "$VC_PROJECT"); gap=$(vc_knob min_gap_s "$VC_PROJECT")
  cuts=$("$ff" -nostdin -hide_banner -nostats -i "$media" -an -vf "select='gt(scene,$thr)',showinfo" -f null - 2>&1 \
         | grep -o 'pts_time:[0-9.]*' | cut -d: -f2) || cuts=""
  # A cut time is rounded UP to 0.1 s: rounded down, the still at 3.0 of a cut
  # at 3.04 shows the screen before the cut.
  printf '%s\n' "$cuts" | awk -v gap="$gap" -v dur="$dur" '
    BEGIN { last = 0; print "0.0" }
    $1 != "" { c = $1 + 0
      if (c - last >= gap && c < dur) {
        up = int(c * 10 + 0.9999) / 10; if (up >= dur) up = int(c * 10) / 10
        printf "%.1f\n", up; last = c
      } }' | awk '!seen[$0]++' | vf_choose "$ff" "$media" "$dur" "$dir"
}

# _vc_points_prompt <key> <step> <of> <lines-file> — the prompt of one call.
_vc_points_prompt() {
  local key="$1" step="$2" of="$3" lf="$4" r
  r=$(_vc_root)
  # shellcheck source=untrusted-input.sh
  . "$(_vc_lib)/untrusted-input.sh" 2>/dev/null || return 1
  cat "$r/prompts/video-points.md" || return 1
  printf '\n\n%s\n\n' "$(ui_notice)"
  printf 'Video: %s. Transcript step %s of %s. Each line is `[<seconds>s] <words>`.\n\n' "$key" "$step" "$of"
  awk -F'\t' '{ printf "[%ss] %s\n", $1, $2 }' "$lf" | ui_wrap ticket-thread
}

# _vc_points <project> <key> <cache> — one model call per transcript step of at
# most video.points_step_chars characters; writes <cache>/points.json (the
# merged list, in order). rc 0 done, 1 a failed call, 3 no model, 4 no prompt.
_vc_points() {
  local p="$1" key="$2" c="$3" r model tmo maxc steps i of rc pf before after cost lim
  r=$(_vc_root)
  [ -s "$c/points.json" ] && return 0
  [ -r "$r/prompts/video-points.md" ] || return 4
  # shellcheck source=lane-model.sh
  . "$(_vc_lib)/lane-model.sh" 2>/dev/null || return 3
  model=$(lane_model VIDEO_POINTS_MODEL video.points "$p" 2>/dev/null) && [ -n "$model" ] || return 3
  tmo=$(vc_knob points_timeout_s "$p"); tmo="${tmo%%.*}"
  maxc=$(vc_knob points_step_chars "$p"); maxc="${maxc%%.*}"
  mkdir -p "$c/psteps" || return 1
  rm -f "$c/psteps/in-"*
  # Pack whole transcript lines into steps of at most maxc characters of text;
  # a line longer than a step goes alone. No line is cut or dropped.
  jq -r '.[] | [.atSec, .text] | @tsv' "$c/transcript.json" | awk -F'\t' -v max="$maxc" -v d="$c/psteps" '
    BEGIN { s = 1; n = 0 }
    { l = length($2) + 1; if (n > 0 && n + l > max) { s++; n = 0 } ; n += l; print > (d "/in-" s) }
    END { if (NR == 0) print "0\t(no speech in this video)" > (d "/in-1") }'
  steps=$(find "$c/psteps" -maxdepth 1 -name 'in-*' | wc -l)
  of="$steps"
  [ -f "$r/logs/cost.csv" ] && before=$(wc -l < "$r/logs/cost.csv") || before=0
  for i in $(seq 1 "$steps"); do
    [ -s "$c/psteps/out-$i.json" ] && continue
    pf="$c/psteps/prompt-$i.txt"
    _vc_points_prompt "$key" "$i" "$of" "$c/psteps/in-$i" > "$pf" || return 4
    vc_log "points $key step $i of $of"
    rc=0
    # No tools: the call reads only the prompt, and the transcript in it is
    # client text (untrusted), so the session must not be able to act.
    AGENT_CALL_LANE=fly-pool AGENT_CALL_NO_TOOLS=1 "$r/bin/agent-call.sh" video-points "$p" "$model" "$tmo" "$c/psteps/raw-$i.txt" "@$pf" >/dev/null 2>&1 || rc=$?
    [ "$rc" = 0 ] || return 1
    python3 -I - "$c/psteps/raw-$i.txt" <<'PY' | _vc_put "$c/psteps/out-$i.json" || return 1
import json, sys
s = open(sys.argv[1], encoding="utf-8", errors="replace").read()
a, b = s.find("["), s.rfind("]")
if a < 0 or b < a:
    sys.exit(1)
pts = json.loads(s[a:b + 1])
if not isinstance(pts, list):
    sys.exit(1)
kinds = {"look", "behavior", "data", "copy", "other"}
out = []
for x in pts:
    if not isinstance(x, dict) or not str(x.get("text") or "").strip():
        continue
    try:
        at = float(x.get("atSec") or 0)
    except (TypeError, ValueError):
        at = 0.0
    k = str(x.get("kind") or "other").lower()
    out.append({"atSec": at, "text": str(x["text"]).strip(), "kind": k if k in kinds else "other"})
print(json.dumps(out))
PY
    [ -s "$c/psteps/out-$i.json" ] || return 1
  done
  # The merge: every step's list in step order.
  for i in $(seq 1 "$steps"); do cat "$c/psteps/out-$i.json"; done | jq -cs 'add // []' | _vc_put "$c/points.json" || return 1
  # The cost alert: alert only, never a stop (video.cost_alert_usd).
  if [ -f "$r/logs/cost.csv" ]; then
    after=$(wc -l < "$r/logs/cost.csv")
    cost=$(tail -n +"$((before + 1))" "$r/logs/cost.csv" | awk -F, -v p="$p" '$3 == p && $4 == "video-points" { s += $13 } END { printf "%.4f", s + 0 }')
    lim=$(vc_knob cost_alert_usd "$p")
    if [ "$after" -gt "$before" ] && awk -v a="$cost" -v b="$lim" 'BEGIN { exit !(a > b) }'; then
      vc_alert "$p" "${VC_TICKET:-?}" "$key" points-cost "points cost \$$cost over \$$lim"
    fi
  fi
  return 0
}

# _vc_one <project> <ticket> <n> <key> <kind> <url> <build> — the context of one
# video, made or read from the cache, as one video object on stdout. Its
# stills are copied to <build>/video/<n>/.
# BH-8844: with no context.json here, the fleet ledger (vl_prepare,
# bin/lib/video-ledger.sh) is read and claimed FIRST, before the tool check
# and the download. A paid result is replayed from the fleet store; a terminal,
# busy or unreadable row runs no step; a down ledger blocks Deepgram only.
# VC_REPLAY_ONLY=1: never claim, download or transcribe (the triage read).
_vc_one() {
  local p="$1" t="$2" n="$3" key="$4" kind="$5" url="$6" build="$7"
  local surl r c ff dur status=ready reason="" tmo step i nsteps rc media hdr
  local cap dgok tsec capped by_dg by_local by start slen why title ro="" lreason="" f
  r=$(_vc_root)
  # $url can hold a passcode: it goes to the download only. $surl is written.
  surl=$(_vc_source_url "$kind" "$url")
  c="$r/state/video-cache/$(_vc_sha "$key")"
  mkdir -p "$c" || return 1
  touch "$c"
  [ "${VC_REPLAY_ONLY:-0}" = 1 ] && ro=replay-only
  VL_STATE=none
  if [ -s "$c/context.json" ]; then
    vc_log "cache-hit $key"
    [ -z "$ro" ] && vl_repair "$p" "$t" "$key" "$c"
    [ -z "$ro" ] && [ -f "$c/frames-pending" ] && vf_push "$key" "$c" "$p" "$t"
  else
    vl_prepare "$p" "$t" "$key" "$c" $ro
    case "$VL_STATE" in
      replayed) ;;
      terminal)
        case "$VL_REASON" in unavailable:*) status=unavailable ;; *) status=problem ;; esac
        reason="$VL_REASON" ;;
      busy|stored-missing) status=problem; reason="$VL_REASON" ;;
      unread) status=unread; reason="$VL_REASON" ;;
      replayed-partial) [ -n "$ro" ] && status=partial ;;
      *) [ -n "$ro" ] && { status=unread; reason=not-read-yet; vc_log "unread $key (replay only)"; } ;;
    esac
  fi
  if [ ! -s "$c/context.json" ] && [ "$status" = ready ]; then
    VC_DG_FAILED=0; VC_DG_ALERT=0; VC_KEY="$key"; VC_CACHE="$c"; VC_TICKET="$t"
    ff="${VC_FFMPEG:-ffmpeg}"
    media="$c/media"
    if ! command -v "$ff" >/dev/null 2>&1; then
      status=problem; reason="tool-missing:ffmpeg"; vc_alert "$p" "$t" "$key" "$reason"
    fi
    # 1. download
    if [ "$status" = ready ] && [ ! -s "$media" ]; then
      tmo=$(vc_knob download_timeout_s "$p"); tmo="${tmo%%.*}"
      vc_log "download $key"
      rc=0; _vc_download "$kind" "$url" "$media" "$tmo" || rc=$?
      if [ "$rc" = 3 ]; then
        status=problem; reason="tool-missing:yt-dlp"; vc_alert "$p" "$t" "$key" "$reason"
      elif [ "$rc" = 4 ]; then
        # A client fact (private, password, removed, missing), not a box
        # fault: terminal at once, no alert (BH-8844 A8).
        why=$(head -n 1 "$media.why" 2>/dev/null); why="${why:-unavailable}"
        status=unavailable; reason="unavailable: $why"
        vc_log "unavailable $key: $why"
        vl_finish "$key" unavailable "$why"
      elif [ "$rc" != 0 ] || [ ! -s "$media" ]; then
        status=problem; reason=download; lreason="download: rc $rc"; vc_alert "$p" "$t" "$key" download "rc $rc"
      elif [ "$kind" = att ] && [ "att:$(sha256sum < "$media" | cut -c1-64)" != "$key" ]; then
        # Another box wrote the alias. Its key must name the bytes this box got.
        rm -f "$media"; why="the bytes differ from the key"
        status=problem; reason=download; lreason="download: $why"; vc_alert "$p" "$t" "$key" download "$why"
      fi
    fi
    if [ "$status" = ready ]; then
      dur=$(_vc_duration "$ff" "$media")
      if [ "$kind" = gdrive ] && ! _vc_has_av "$ff" "$media"; then
        # A Drive link can be any file (a PDF, a sheet): a client fact.
        why="not a video or audio file"
        status=unavailable; reason="unavailable: $why"
        vc_log "unavailable $key: $why"
        vl_finish "$key" unavailable "$why"
      fi
      [ -n "$dur" ] || [ "$status" != ready ] || { status=problem; reason=probe; vc_alert "$p" "$t" "$key" probe "no duration"; }
    fi
    title=$(head -n 1 "$media.title" 2>/dev/null)
    # 2. transcript, in steps of video.step_s; every step, nothing dropped.
    # Deepgram for the steps that start before video.deepgram_cap_s (0 = no
    # cap); the steps past it go to the free local transcriber, and a failed
    # step past the cap stays empty (the context says capped, with the seconds
    # transcribed). A down ledger blocks Deepgram (VC_DG_BLOCKED).
    if [ "$status" = ready ] && [ ! -s "$c/transcript.json" ]; then
      step=$(vc_knob step_s "$p"); step="${step%%.*}"; [ "$step" -ge 1 ] 2>/dev/null || step=600
      tmo=$(vc_knob transcript_timeout_s "$p"); tmo="${tmo%%.*}"
      cap=$(vc_knob deepgram_cap_s "$p"); cap="${cap%%.*}"; [[ $cap =~ ^[0-9]+$ ]] || cap=3600
      VC_DG_BLOCKED=0; [ "$VL_STATE" = down ] && VC_DG_BLOCKED=1
      nsteps=$(awk -v d="$dur" -v s="$step" 'BEGIN { n = int(d / s); if (n * s < d) n++; if (n < 1) n = 1; print n }')
      tsec=0; capped=false; by_dg=0; by_local=0
      # ffmpeg -i with no output exits 1, so read its header into a variable
      # (a pipe into grep fails under the caller's pipefail).
      hdr=$("$ff" -nostdin -hide_banner -i "$media" 2>&1)
      if [[ $hdr != *"Audio:"* ]]; then
        : | _vc_put "$c/tr-all.tsv"
        tsec="$dur"
      else
        for i in $(seq 0 $((nsteps - 1))); do
          start=$((i * step))
          slen=$(awk -v d="$dur" -v s="$step" -v b="$start" 'BEGIN { l = d - b; if (l > s) l = s; if (l < 0) l = 0; printf "%.2f", l }')
          dgok=1
          if [ "$VC_DG_BLOCKED" = 1 ]; then
            dgok=0
          elif [ "$cap" -gt 0 ] && [ "$start" -ge "$cap" ]; then
            dgok=0; [ -n "${DEEPGRAM_API_KEY:-}" ] && capped=true
          fi
          if [ -f "$c/tr-$i.tsv" ]; then
            tsec=$(awk -v a="$tsec" -v b="$slen" 'BEGIN { print a + b }')
            continue
          fi
          vc_log "transcript $key step $((i + 1)) of $nsteps"
          # Not a pipe: _vc_transcribe_step sets VC_DG_FAILED, VC_DG_ALERT and
          # VC_STEP_BY in this shell (a pipe would run it in a subshell).
          if "$ff" -nostdin -hide_banner -loglevel error -ss "$start" -t "$step" -i "$media" -vn -ac 1 -ar 16000 -y "$c/step-$i.wav" 2>/dev/null \
             && _vc_transcribe_step "$c/step-$i.wav" "$start" "$tmo" "$i" "$slen" "$dgok" > "$c/tr-$i.tsv.tmp.$$" \
             && mv -f "$c/tr-$i.tsv.tmp.$$" "$c/tr-$i.tsv"; then
            rm -f "$c/step-$i.wav"
            tsec=$(awk -v a="$tsec" -v b="$slen" 'BEGIN { print a + b }')
            case "${VC_STEP_BY:-}" in deepgram) by_dg=1 ;; local) by_local=1 ;; esac
          elif [ "$capped" = true ] && [ "$dgok" = 0 ] && [ "$VC_DG_BLOCKED" = 0 ]; then
            # Past the Deepgram cap and the local transcriber failed: the step
            # stays empty, and capped plus transcribedSec say so.
            rm -f "$c/tr-$i.tsv.tmp.$$" "$c/step-$i.wav"
            vc_log "transcript $key step $((i + 1)) past the cap: local failed, left empty"
          else
            rm -f "$c/tr-$i.tsv" "$c/tr-$i.tsv.tmp.$$" "$c/step-$i.wav"
            status=problem; reason=transcript
            break
          fi
        done
        [ "${VC_DG_ALERT:-0}" = 1 ] && vc_alert "$p" "$t" "$key" transcript-deepgram
        [ "$status" = ready ] || vc_alert "$p" "$t" "$key" transcript
        [ "$status" = ready ] && for i in $(seq 0 $((nsteps - 1))); do cat "$c/tr-$i.tsv" 2>/dev/null; done | _vc_put "$c/tr-all.tsv"
      fi
      if [ "$status" = ready ]; then
        jq -R -s -c '[split("\n")[] | select(length > 0) | split("\t") | {atSec: (.[0] | tonumber), text: (.[1:] | join(" "))}]' \
          "$c/tr-all.tsv" | _vc_put "$c/transcript.json"
        by=none
        if [ "$by_dg" = 1 ] && [ "$by_local" = 1 ]; then by=mixed
        elif [ "$by_dg" = 1 ]; then by=deepgram
        elif [ "$by_local" = 1 ]; then by=local; fi
        jq -nc --arg title "$title" --arg dur "$dur" --arg ts "$tsec" --argjson capped "$capped" --arg by "$by" \
          '{title: $title, durationSec: ($dur | tonumber), transcribedSec: ($ts | tonumber), capped: $capped, transcriber: $by}' \
          | _vc_put "$c/meta.json"
      fi
    fi
    if [ "$status" = ready ] && [ -s "$c/transcript.json" ]; then
      # A box cache from before BH-8844 has a transcript and no meta.json.
      [ -s "$c/meta.json" ] || jq -nc --arg title "$title" --arg dur "$dur" \
        '{title: $title, durationSec: ($dur | tonumber), transcribedSec: ($dur | tonumber), capped: false, transcriber: "none"}' \
        | _vc_put "$c/meta.json"
      # The plain timed transcript beside the media: [m:ss] text.
      jq -r '.[] | "[\((.atSec | floor) / 60 | floor):\((.atSec | floor) % 60 | tostring | if length < 2 then "0" + . else . end)] \(.text)"' \
        "$c/transcript.json" | _vc_put "$c/transcript.txt"
      vl_transcript_done "$key" "$c" "$(jq -r '.transcriber // empty' "$c/meta.json" 2>/dev/null)"
    fi
    # 3. stills
    if [ "$status" = ready ] && [ ! -s "$c/frames.json" ]; then
      if ! _vc_has_video "$ff" "$media"; then
        # Audio with no picture: no stills to make, and that is not a problem.
        vc_log "no-picture $key"
        printf '[]\n' | _vc_put "$c/frames-omitted.json"
        printf '[]\n' | _vc_put "$c/frames.json"
      elif vc_log "stills $key"; _vc_stills "$ff" "$media" "$dur" "$c/stills" > "$c/frames.tsv"; then
        jq -R -s -c '[split("\n")[] | select(length > 0) | split("\t") | {atSec: (.[0] | tonumber), file: ("stills/" + (.[1] | split("/") | last))}]' \
          "$c/frames.tsv" | _vc_put "$c/frames.json"
      else
        status=problem; reason=stills; vc_alert "$p" "$t" "$key" stills
      fi
    fi
    # 4. points
    if [ "$status" = ready ]; then
      rc=0; VC_TICKET="$t" _vc_points "$p" "$key" "$c" || rc=$?
      case "$rc" in
        0) ;;
        3) status=problem; reason=no-model; vc_alert "$p" "$t" "$key" no-model "no route for video.points" ;;
        4) status=problem; reason=prompt-missing; vc_alert "$p" "$t" "$key" prompt-missing ;;
        *) status=problem; reason=points; vc_alert "$p" "$t" "$key" points ;;
      esac
    fi
    if [ "$status" = ready ]; then
      # A box cache from before BH-8845 has stills and no list of omitted ones.
      [ -s "$c/frames-omitted.json" ] || printf '[]\n' | _vc_put "$c/frames-omitted.json"
      jq -n -c --arg key "$key" --arg kind "$kind" --arg url "$surl" --arg dur "$dur" \
        --slurpfile lines "$c/transcript.json" --slurpfile frames "$c/frames.json" --slurpfile points "$c/points.json" \
        --slurpfile meta "$c/meta.json" --slurpfile omitted "$c/frames-omitted.json" \
        '($meta[0] // {}) as $m
         | {key: $key, kind: $kind, url: $url, durationSec: ($dur | tonumber),
            title: ((if ($m.title // "") != "" then $m.title else null end) // ""),
            transcribedSec: ($m.transcribedSec // ($dur | tonumber)), capped: ($m.capped // false),
            transcriber: ($m.transcriber // "none"),
            lines: $lines[0], frames: $frames[0], framesOmitted: $omitted[0], points: $points[0]}' \
        | _vc_put "$c/context.json"
      # The stills go to the fleet store after the paid transcript, and only from
      # a run that owns the result. A failure is retried by the next cache hit.
      if ! vl_context_done "$key" "$c"; then
        : > "$c/frames-pending"
      else
        case "$VL_STATE" in claimed|replayed-partial) vf_push "$key" "$c" "$p" "$t" ;; esac
      fi
      vc_alert_resolve "$p" "$t" "$key"
    elif [ "$VL_STATE" = claimed ] && [ -z "${VL_DONE_STATUS:-}" ] && [ -z "${VL_PENDING_STATUS:-}" ]; then
      # Every failure before the transcript is paid leaves the ledger at retry
      # or failed, never at working (an unavailable answer already wrote).
      vl_finish "$key" fail "${lreason:-$reason}"
    fi
    # A paid transcript that no store PUT took: retry (reason store) + alert.
    vl_settle "$key"
  fi
  if [ -s "$c/context.json" ]; then
    vf_pull "$key" "$c"
    mkdir -p "$build/video/$n"
    # The dir of a triage read is used again: a still of another video that was
    # number n before must not be taken for a still of this one.
    for f in "$build/video/$n"/still-*.jpg; do
      [ ! -e "$f" ] || [ -e "$c/stills/${f##*/}" ] || rm -f "${f:?}"
    done
    cp -p "$c"/stills/still-*.jpg "$build/video/$n/" 2>/dev/null
    # A replayed still that the fleet store does not hold is file: null.
    jq -c --argjson n "$n" --arg b "$build/video/$n" --arg url "$surl" \
      --argjson have "$(find "$build/video/$n" -maxdepth 1 -name 'still-*.jpg' -printf '%f\n' 2>/dev/null | jq -R -s -c 'split("\n") | map(select(length > 0))')" '
      {n: $n, id: .key, source: $url, status: "ready", statusReason: "",
       title: (.title // ""), durationSec: (.durationSec // null),
       transcribedSec: (.transcribedSec // .durationSec // null), capped: (.capped // false),
       transcriber: (.transcriber // "none"),
       lines: .lines,
       transcript: ([.lines[].text] | join(" ")),
       frames: [.frames[] | (.file | split("/") | last) as $f
                | {file: (if ($have | index($f)) != null then ($b + "/" + $f) else null end), url: null, atSec: .atSec}],
       framesOmitted: (.framesOmitted // []),
       points: [.points | to_entries[] | {id: "V\($n)-P\(.key + 1)", boardId: null, atSec: .value.atSec, text: .value.text, kind: .value.kind}],
       listVersion: null, confirmed: false, corrections: []}' "$c/context.json"
  elif [ "$status" = partial ]; then
    # Replay only, and the fleet holds the transcript but no stills or points.
    jq -c --argjson n "$n" --arg key "$key" --arg url "$surl" --slurpfile meta "$c/meta.json" '
      ($meta[0] // {}) as $m
      | {n: $n, id: $key, source: $url, status: "ready", statusReason: "transcript only: no stills or points yet",
         title: ($m.title // ""), durationSec: ($m.durationSec // null),
         transcribedSec: ($m.transcribedSec // $m.durationSec // null), capped: ($m.capped // false),
         transcriber: ($m.transcriber // "none"),
         lines: ., transcript: ([.[].text] | join(" ")),
         frames: [], points: [], listVersion: null, confirmed: false, corrections: []}' "$c/transcript.json"
  else
    _vc_stub_entry "$n" "$key" "$surl" "$status" "$reason" "$(head -n 1 "$c/media.title" 2>/dev/null)"
  fi
}

# vc_fallback <project> <ticket> <answer-file> <build> — the block for a ticket
# with no board video fields, made on this box. No link: the empty block. A
# Drive folder is a stub entry, an attachment gets its content key first, and a
# key that two links or attachments share gives one entry (BH-8846). Always rc 0 with one block on stdout.
vc_fallback() {
  local p="$1" t="$2" ans="$3" build="$4" links n=0 key kind url vids="" done_keys=$'\n'
  VC_PROJECT="$p"
  [ -n "$(_vc_root)" ] || { vc_empty; return 0; }
  # A replay-only read (triage) deletes nothing.
  [ "${VC_REPLAY_ONLY:-0}" = 1 ] || vc_prune
  links=$(vc_scan_links "$ans")
  [ -n "$links" ] || { vc_empty; return 0; }
  while IFS=$'\t' read -r key kind url; do
    [ -n "$key" ] || continue
    VA_STATUS=""
    if [ "$kind" = upload ]; then
      _vc_att_resolve "$p" "$t" "$key" "$url"
      key="$VA_KEY"; kind="$VA_KIND"
    fi
    case "$done_keys" in *$'\n'"$key"$'\n'*) continue ;; esac
    done_keys+="$key"$'\n'
    n=$((n + 1))
    if [ "$kind" = gdrive-folder ]; then
      vids+="$(_vc_folder_entry "$n" "$key" "$url")"$'\n'; continue
    elif [ -n "$VA_STATUS" ]; then
      vids+="$(_vc_stub_entry "$n" "$key" "$(_vc_source_url "$kind" "$url")" "$VA_STATUS" "$VA_REASON")"$'\n'; continue
    fi
    vids+="$(_vc_one "$p" "$t" "$n" "$key" "$kind" "$url" "$build")"$'\n'
  done <<<"$links"
  # unavailable counts as a problem (BH-8844); unread is named in the note.
  printf '%s' "$vids" | jq -s -c '
    [.[] | select(.status == "problem" or .status == "unavailable")] as $bad
    | [.[] | select(.status == "unread")] as $unread
    | {source: "fallback",
     videoCheck: (if ($bad | length) > 0 then "problem" else "ready" end),
     listConfirmed: false,
     note: (if ($bad | length) > 0
            then "the context of \($bad | length) of \(length) videos has a problem: \([$bad[] | .statusReason] | unique | join(", "))"
            elif ($unread | length) > 0
            then "\($unread | length) of \(length) videos not read yet: nothing in the fleet store, and this read does not download"
            else "list not confirmed: made on this box from the video, no person confirmed it" end),
     videos: .}'
}
