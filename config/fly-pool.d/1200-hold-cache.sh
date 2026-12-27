# THE HOLD VERDICT ACROSS TICKS (BH-6549). pool_hold_check above reads the
# issue and its whole thread for every held row on every tick, and its
# _POOL_HOLD_CACHE dies with the $( ) it runs in. On the loaded hub a thread
# read costs 30-45 s, so 19 held project-6 tickets cost about 12 min of a 30
# min cycle. The three functions below run in the CALLER's shell: one open
# ai-build issue listing per tick gives each issue's "<updated_at>|<comments>",
# and bin/lib/pool-hold-cache.sh answers a held verdict from
# $PDIR/hold-cache/<n>.json while that key, the hold.sh checksum and the TTL
# all still match. It keeps only held verdicts, so it can keep a row held and
# never release one; every other case is the full read above.

# pool_hold_cache_knobs — POOL_HOLD_CACHE_TTL_S and POOL_HOLD_LIST_MAX_PAGES
# (lane knobs, exported by lane_env_apply), read once per process. A value that
# is not a number in range falls back to its default with one line.
pool_hold_cache_knobs() {
  [ -n "$_PHC_TTL" ] && return 0
  _PHC_TTL="${POOL_HOLD_CACHE_TTL_S:-21600}"
  case "$_PHC_TTL" in
    ''|*[!0-9]*) say "POOL_HOLD_CACHE_TTL_S=$_PHC_TTL is not a number of seconds (0-604800) — using 21600"; _PHC_TTL=21600 ;;
    *) [ "$_PHC_TTL" -le 604800 ] || { say "POOL_HOLD_CACHE_TTL_S=$_PHC_TTL is not a number of seconds (0-604800) — using 21600"; _PHC_TTL=21600; } ;;
  esac
  _PHC_PAGES="${POOL_HOLD_LIST_MAX_PAGES:-10}"
  case "$_PHC_PAGES" in
    ''|*[!0-9]*) say "POOL_HOLD_LIST_MAX_PAGES=$_PHC_PAGES is not a number of pages (1-50) — using 10"; _PHC_PAGES=10 ;;
    *) [ "$_PHC_PAGES" -ge 1 ] && [ "$_PHC_PAGES" -le 50 ] \
         || { say "POOL_HOLD_LIST_MAX_PAGES=$_PHC_PAGES is not a number of pages (1-50) — using 10"; _PHC_PAGES=10; } ;;
  esac
  return 0
}

# pool_ai_listing_page <page> — one page of the open ai-build issue listing,
# answered in pool_rest_read's shape into _PAL_OUT (caller's shell, never a
# substitution). A 200 page is kept for the rest of the process, so the unblock
# rank (pur_prime, BH-7874) and the hold cache below share ONE listing per tick
# (tests/fly-pool-decide-all.bh-7706-test.sh A1). A failed page is not kept:
# the next reader asks again, as it did before the share. The listing is a
# hold read whoever reads it first, so it takes the hold read's cut (BH-7942).
declare -A _POOL_AI_LIST_PAGE=()
pool_ai_listing_page() {
  local pg="${1:-1}"
  local POOL_GH_READ_TIMEOUT_S="${POOL_HOLD_READ_TIMEOUT_S:-45}"
  if [ -n "${_POOL_AI_LIST_PAGE[$pg]+x}" ]; then _PAL_OUT="200"$'\n'"${_POOL_AI_LIST_PAGE[$pg]}"; return 0; fi
  _PAL_OUT=$(pool_rest_read "repos/$POOL_SLUG/issues?state=open&labels=ai-build&per_page=100&page=$pg" "${POOL_SLUG_TOK:-}")
  case "$_PAL_OUT" in 200$'\n'*) _POOL_AI_LIST_PAGE[$pg]=${_PAL_OUT#*$'\n'} ;; esac
  return 0
}

# pool_hold_issue_read <n> — one issue, in pool_rest_read's shape, with the hold
# read's cut (BH-7942). The knob it sets is lane-only (BH-7436, BH-11903), so a
# lib that needs this read (bin/lib/pool-closed-ticket.sh) calls this function.
pool_hold_issue_read() {
  local POOL_GH_READ_TIMEOUT_S="${POOL_HOLD_READ_TIMEOUT_S:-45}"
  pool_rest_read "repos/$POOL_SLUG/issues/$1" "${POOL_SLUG_TOK:-}"
}

# pool_hold_list_prime — the open ai-build issue listing, once per process,
# into _POOL_HOLD_LKEY[<n>]. _POOL_HOLD_LIST says how it went: ok, truncated
# (the page cap was reached on a full page; later issues miss) or
# unreadable(<code>) (every row misses: the table is emptied).
pool_hold_list_prime() {
  [ -n "$_POOL_HOLD_LIST" ] && return 0
  local page=1 _out _code _body _rows _len n u c j
  # BH-7942: the listing is a hold read, so it takes the hold read's cut.
  local POOL_GH_READ_TIMEOUT_S="${POOL_HOLD_READ_TIMEOUT_S:-45}"
  _POOL_HOLD_LIB=$(cksum < "$HARNESS/bin/lib/hold.sh" 2>/dev/null | awk '{print $1 "-" $2}')
  while [ "$page" -le "$_PHC_PAGES" ]; do
    pool_ai_listing_page "$page"; _out=$_PAL_OUT
    _code=$(head -n 1 <<<"$_out"); _body=$(tail -n +2 <<<"$_out")
    # BH-7942: one page that did not answer is read once more in this tick.
    [ "$_code" != 200 ] && [ "$_PHC_LIST_RETRIED" = 0 ] && { _PHC_LIST_RETRIED=1; continue; }
    if [ "$_code" != 200 ]; then
      _POOL_HOLD_LKEY=(); _POOL_HOLD_IJ=(); _POOL_HOLD_LIST="unreadable(${_code:-none})"; return 0
    fi
    if ! _rows=$(phc_listing_keys "$_body"); then
      _POOL_HOLD_LKEY=(); _POOL_HOLD_IJ=(); _POOL_HOLD_LIST="unreadable(body)"; return 0
    fi
    while IFS=$'\t' read -r n u c; do
      [ -n "$n" ] && [ -n "$c" ] && _POOL_HOLD_LKEY[$n]="$u|$c"
    done <<<"$_rows"
    # BH-7942: each complete listed issue, so its row reads only its comments.
    if command -v phc_listing_issues >/dev/null 2>&1; then
      while IFS=$'\t' read -r n j; do
        [ -n "$n" ] && [ -n "$j" ] && _POOL_HOLD_IJ[$n]="$j"
      done < <(phc_listing_issues "$_body")
    fi
    _len=$(jq 'length' <<<"$_body" 2>/dev/null)
    case "$_len" in ''|*[!0-9]*) _len=0 ;; esac
    [ "$_len" -ge 100 ] || { _POOL_HOLD_LIST=ok; return 0; }
    page=$((page + 1))
  done
  _POOL_HOLD_LIST=truncated
  return 0
}

# pool_hold_cache_lookup <ticket> — rc 0 hit (the verdict is in _PHC_V), rc 1
# miss: read the thread. A board ticket (not a number) is never looked up.
pool_hold_cache_lookup() {
  local t="${1:-}" key rc
  _PHC_V=""
  case "$t" in ''|*[!0-9]*) return 1 ;; esac
  command -v phc_get >/dev/null 2>&1 && command -v hold_check >/dev/null 2>&1 || return 1
  pool_hold_cache_knobs
  _PHC_GATED=1
  if [ "$_PHC_TTL" = 0 ]; then _POOL_HOLD_LIST=off; return 1; fi
  pool_hold_list_prime
  key="${_POOL_HOLD_LKEY[$t]:-}"
  _PHC_V=$(phc_get "$PDIR/hold-cache" "$t" "$key" "$_POOL_HOLD_LIB" "$_PHC_TTL" "$(date +%s)"); rc=$?
  if [ "$rc" = 0 ] && [ -n "$_PHC_V" ]; then _PHC_HITS=$((_PHC_HITS + 1)); return 0; fi
  _PHC_V=""; _PHC_MISSES=$((_PHC_MISSES + 1))
  [ "$rc" = 3 ] && _PHC_BAD=$((_PHC_BAD + 1))
  return 1
}

# pool_hold_cache_store <ticket> <verdict> — after a full read. The key is the
# one the listing gave BEFORE the read, so a comment that lands between the two
# costs one extra read next tick, never a stale hit.
pool_hold_cache_store() {
  local t="${1:-}"
  case "$t" in ''|*[!0-9]*) return 0 ;; esac
  command -v phc_put >/dev/null 2>&1 || return 0
  [ -n "$_PHC_TTL" ] && [ "$_PHC_TTL" != 0 ] || return 0
  phc_put "$PDIR/hold-cache" "$t" "${_POOL_HOLD_LKEY[$t]:-}" "$_POOL_HOLD_LIB" "$(date +%s)" "${2:-}" || true
  return 0
}

# A RE-ARM IS AN INSTRUCTION, NOT A HEARTBEAT (review round 1, Important-4).
# The first spelling of this took the newest comment whose `user.type` was not
# "Bot" — and every comment this harness posts with the PAT is `type: "User"`:
# the blocked-resolver's adjudication (bin/blocked-resolver.sh), the decompose
# close-out, the open-PR note this very file writes. Any of them would have
# re-armed a terminal the pool had just decided not to spend another machine on,
# which is bin/lib/hold.sh's own incident ("the harness's own PAT-posted comment
# would have lifted the operator's hold") — here it costs a build rather than a rebuild.
# So the same answer hold.sh gives: a SHORT, EXPLICIT, CAPITALISED vocabulary,
# and a negation or condition in front of the verb is not an instruction. Lower
# case is harness prose ("Rebuilt this ticket fresh against current main") and
# never re-arms.
POOL_REARM_RE='(?<![A-Za-z])(RETRY|REBUILD|RESUME|UNHOLD)(?![A-Za-z])'
POOL_REARM_NEG_RE='(?i:(?<![A-Za-z])(not|never|don\x27?t|do\s+not|until|unless|before|once|if|when)(\W+\w+){0,3}\W+(retry|rebuild|resum|unhold))'
# Newest EXPLICIT human re-arm timestamp (ISO 8601), or empty. Caches per tick.
pool_newest_rearm_at() {
  local ticket="${1:-}" t cj ts
  [ -n "$ticket" ] && [ -n "$POOL_SLUG" ] || return 1
  ts="${_POOL_COMMENT_CACHE[$ticket]:-}"
  [ -n "$ts" ] && { printf '%s\n' "$ts"; return 0; }
  # The ladder's token, for the reason pool_slug_token_arm gives: on a repo the
  # box PAT cannot see this read 404s, the answer is empty, and "no human ever
  # said RETRY" is then indistinguishable from "nobody could ask" — a terminal
  # row no operator can lift. `--paginate` is why this is not pool_rest_read.
  # The read is pool_rearm_gh, through the issue record (BH-11117).
  t=$(mktemp "${TMPDIR:-/tmp}/pool-rearm.XXXXXX" 2>/dev/null) || { printf '\n'; return 0; }
  if ! pool_irr_comments pool_rearm_gh "$POOL_SLUG" "$ticket" "$t"; then rm -f "$t"; printf '\n'; return 0; fi
  cj=$(jq -c '.comments // empty' "$t" 2>/dev/null) || cj=""
  rm -f "$t"
  if [ -n "$cj" ]; then
    ts=$(printf '%s' "$cj" | jq -r --arg re "$POOL_REARM_RE" --arg neg "$POOL_REARM_NEG_RE" '
      [ .[] | select(type=="object")
            | select(((((.user // {}).type // "") | tostring) | ascii_downcase) != "bot")
            | select((((.body // "") | tostring) | test($re)))
            | select(((((.body // "") | tostring) | test($neg))) | not)
            | .created_at // "" ] | max // empty' 2>/dev/null)
  fi
  [ -n "$ts" ] && _POOL_COMMENT_CACHE[$ticket]="$ts"
  printf '%s\n' "$ts"
}

