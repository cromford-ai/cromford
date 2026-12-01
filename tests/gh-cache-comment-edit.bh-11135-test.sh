#!/bin/bash
# tests/gh-cache-comment-edit.bh-11135-test.sh — BH-11135 (C1 of #11129): the gh
# shim cache stops replaying an old issue comment list. The fleet's own App
# edits its status comment with PATCH repos/<o>/<r>/issues/comments/<id>. That
# write drops only the repo tag (no issue number in the path), and the webhook
# writes no wake for a self-echo (BH-9934). A fresh prr-sweep stamp then
# vouched for the old issues/<N>/comments entry for hours, because no sweep
# compares a comment body. ghc_sweep_covers (bin/lib/gh-cache-sweep.sh) now
# refuses an issue comment list, so past GH_CACHE_EVENT_MAX_S the shim sends
# one conditional request: a changed list is a 200 with the new body, an
# unchanged one is a 304.
#
# Sections: E1-E3 through the real shim, D1-D9 the decision table on
# ghc_sweep_covers, X1 a comment PATCH on the same box, Z no unstubbed endpoint.
#
# Nothing touches the network. The real `gh` is a counting stub that answers
# repos/o/… from a body whose version (and ETag) the test sets per path; any
# other endpoint logs UNSTUBBED and exits 99. The clock is GH_CACHE_NOW.
#
# Run: HARNESS_TEST_SANDBOX=1 bash tests/gh-cache-comment-edit.bh-11135-test.sh   (exit 0 = pass)
set -uo pipefail
. "$(dirname "$0")/lib/scratch.sh" || exit 1
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); }
bad() { FAIL=$((FAIL+1)); echo "FAIL: $1"; }
command -v jq >/dev/null || { echo "jq missing — skipping"; exit 0; }
command -v flock >/dev/null || { echo "flock missing — skipping"; exit 0; }

scratch_install_closure bin/gh-ledger/gh "$T/inst" >/dev/null || { echo "FAIL: closure install (shim)"; exit 1; }
SHIMDIR="$T/inst/bin/gh-ledger"
LIB="$T/inst/bin/lib/gh-cache.sh"
[ -r "$T/inst/bin/lib/gh-cache-sweep.sh" ] && ok || bad "0: the shim closure must install bin/lib/gh-cache-sweep.sh"

T0=1795996800   # determinism: ok pinned cache clock (2026-11-30T00:00:00Z), a whole minute
export HARNESS="$T/h"
export HARNESS_ENV_DIR="$T/h/env"
mkdir -p "$T/h/logs" "$T/h/state" "$T/h/env" "$T/h/bin/lib/jobs" "$T/tmp" "$T/real" "$T/lane" "$T/ver"
export TMPDIR="$T/tmp"
export GH_STUB_DIR="$T"
export HARNESS_SECRET=fixture-secret-bh11135
unset GH_TOKEN GITHUB_TOKEN GH_DEBUG HARNESS_LANE HARNESS_LANE_PROJECT PROJECT GH_LEDGER_OFF \
  GH_LEDGER_DEPTH GH_LEDGER_BY_CALLER GH_CACHE_TTL_S GH_CACHE_WAKE_GRACE_S GH_CACHE_EVENT_MAX_S \
  GH_CACHE_NOW GH_ETAG PR_RECORD_LIST_MAX_AGE_S LANE_GATE_CACHE_S
LED="$T/h/state/gh-rest-ledger"
ST="$T/h/state"
CACHE="$ST/gh-cache"

# ── the real `gh`: a counting stub. repos/o/… answers {"ep":…,"v":…}. The
# version is $GH_STUB_DIR/ver/<path with / ? = & : + as _> (default v1); the
# ETag carries the path and the version, so an edit changes the ETag. A
# matching If-None-Match is a 304. Anything else is UNSTUBBED, exit 99.
cat > "$T/real/gh" <<'STUB'
#!/bin/bash
S="$GH_STUB_DIR"
[ "$*" = "api rate_limit" ] || printf '%s\n' "$*" >> "$S/real-calls.txt"
inm=""; inc=0; ep=""; prev=""
for a in "$@"; do
  case "$prev" in
    -H|--header) case "$a" in If-None-Match:*) inm="${a#If-None-Match: }" ;; esac ;;
    -X|-f|-F|-q|-t|--jq|--template|--method) ;;
    *) case "$a" in -i|--include) inc=1 ;; -*|api) ;; *) [ -z "$ep" ] && ep="$a" ;; esac ;;
  esac
  prev="$a"
done
[ "$*" = "api rate_limit" ] && ep=rate_limit
case "$ep" in
  rate_limit|repos/o/*) ;;
  *) printf 'UNSTUBBED %s\n' "$*" >> "$S/unstubbed.txt"; exit 99 ;;
esac
k=$(printf '%s' "$ep" | tr '/?=&:+' '______')
v=v1; [ -r "$S/ver/$k" ] && v=$(cat "$S/ver/$k")
etag="\"e-$k-$v\""
st=200; [ "$inm" = "$etag" ] && st=304
txt=OK; [ "$st" = 304 ] && txt="Not Modified"
if [ "${GH_DEBUG:-}" = api ]; then
  {
    printf '* Request at 2026-11-30 00:00:00.100000 +0000 UTC m=+0.020000000\n* Request to https://api.github.com/%s\n> GET /%s HTTP/1.1\n> Host: api.github.com\n' "$ep" "$ep"
    [ -n "$inm" ] && printf '> If-None-Match: %s\n' "$inm"
    printf '\n< HTTP/2.0 %s %s\n< Etag: %s\n' "$st" "$txt" "$etag"
    printf '< X-Ratelimit-Limit: 6600\n< X-Ratelimit-Remaining: 6000\n< X-Ratelimit-Reset: 1796000400\n< X-Ratelimit-Resource: core\n< X-Ratelimit-Used: 600\n\n'
    printf '* Request took 20ms\n'
  } >&2
fi
if [ "$inc" = 1 ]; then
  printf 'HTTP/2.0 %s %s\r\nEtag: %s\r\n' "$st" "$txt" "$etag"
  printf 'X-Ratelimit-Limit: 6600\r\nX-Ratelimit-Remaining: 6000\r\nX-Ratelimit-Reset: 1796000400\r\nX-Ratelimit-Resource: core\r\nX-Ratelimit-Used: 600\r\n\r\n'
fi
case "$st" in
  200) printf '{"ep":"%s","v":"%s"}' "$ep" "$v"; exit 0 ;;
  304) printf 'gh: HTTP 304\n' >&2; exit 1 ;;
esac
STUB
chmod +x "$T/real/gh"
printf '#!/bin/bash\ngh "$@"\nexit $?\n' > "$T/lane/my-lane.sh"; chmod +x "$T/lane/my-lane.sh"

# The jobs worker, as a fixture client: GET /api/wakes answers no wake (the
# self-echo of a comment edit writes no wake row, BH-9934).
cat > "$T/h/bin/jobs-client.sh" <<'JC'
#!/bin/bash
_jobs_req() {
  printf '%s %s\n' "$1" "$2" >> "$GH_STUB_DIR/jobs-calls.txt"
  case "$2" in "/api/wakes?since="*) printf '{"wakes":[]}'; return 0 ;; esac   # determinism: ok clock-rolling-window since= is a wake id watermark, not a time window
  return 1
}
wake_cursor_get() { return 2; }
hub_box_name() { printf 'fixture-hub'; }
JC
: > "$T/h/bin/lib/jobs/req.sh"

P0="$SHIMDIR:$T/real:/usr/bin:/bin"
NOWV=$T0
F=$((T0 + 100))    # the first fetch of every E and X entry
run() { # run <args…> — one gh call through a lane script at NOWV
  env PATH="$P0" GH_CACHE_NOW="$NOWV" "$T/lane/my-lane.sh" "$@" > "$T/out" 2> "$T/err"
  echo $? > "$T/rc"
}
calls() { local n; n=$(grep -c . "$T/real-calls.txt" 2>/dev/null); echo "${n:-0}"; }
lastcall() { tail -n 1 "$T/real-calls.txt" 2>/dev/null; }
lastserved() { cat "$LED"/*.tsv 2>/dev/null | tail -n 1 | awk -F'\t' '{print $15}'; }
setver() { printf '%s' "$2" > "$T/ver/$(printf '%s' "$1" | tr '/?=&:+' '______')"; }
reset() { # no state, no edits, clock T0, the cache knobs as env
  [ -e "$ST" ] && scratch_rm "$ST"
  mkdir -p "$ST" "$CACHE"
  rm -f "$T/real-calls.txt" "$T/jobs-calls.txt" "$T/ver/"*
  NOWV=$T0
  printf '100 0\n' > "$CACHE/.wakes"
  unset PR_RECORD_LIST_MAX_AGE_S
  export GH_CACHE_TTL_S=60 GH_CACHE_WAKE_GRACE_S=5 GH_CACHE_EVENT_MAX_S=300
}
# The fixture writers, each in the format its real writer uses (see
# tests/gh-cache-prr-stamp.bh-10460-test.sh).
sweep_row() { mkdir -p "$ST/prr-sweep"; printf '%s\t%s\n' "$1" "${2:-o_r}" >> "$ST/prr-sweep/sweeps.tsv"; }   # bin/prr-sweep.sh: T0, RKEY
mirror() { # mirror <read> <complete> <fresh> <cov> — wakes.state (_prsw_put)
  mkdir -p "$ST/pr-snapshot/o_r"
  printf '%s\t%s\t%s\t%s\n' "$1" "$2" "$3" "$4" > "$ST/pr-snapshot/o_r/wakes.state"
}
# cover_after_fetch — a complete sweep before the fetch (S0 = T0) and one after
# it (S1 = F+600), a fresh complete mirror with no wake for 7, no fix row.
cover_after_fetch() { sweep_row "$T0"; sweep_row $((F + 600)); mirror $((F + 650)) 1 1 $((T0 - 1000)); }

IC='repos/o/r/issues/7/comments?per_page=100&page=1'

# ══ E1: the REPRO. An edited comment list past EVENT_MAX under a fresh stamp ═══
reset
NOWV=$F; run api "$IC"
grep -qF '"v":"v1"' "$T/out" && [ "$(calls)" = 1 ] && ok || bad "E1.0: the first read is v1 with 1 call, got $(calls) calls: $(cat "$T/out")"
setver "$IC" v2          # the App edits a comment: new body, new ETag, no wake
cover_after_fetch
NOWV=$((F + 900)); B=$(calls); run api "$IC"
grep -qF '"v":"v2"' "$T/out" && ok || bad "E1a: want the edited body v2, got: $(cat "$T/out") (served $(lastserved))"
[ "$(calls)" = $((B + 1)) ] && ok || bad "E1b: want 1 real call, got $(( $(calls) - B ))"
[[ "$(lastcall)" == *"If-None-Match:"* ]] && ok || bad "E1c: want a conditional request, last call: $(lastcall)"
[ "$(lastserved)" = 200 ] && ok || bad "E1d: want served=200, got $(lastserved)"

# ══ E2: an unchanged list past EVENT_MAX under a fresh stamp is a 304 ════════════
reset
NOWV=$F; run api "$IC"; V1=$(cat "$T/out")
cover_after_fetch
NOWV=$((F + 900)); B=$(calls); run api "$IC"
[ "$(cat "$T/out")" = "$V1" ] && ok || bad "E2a: want the stored body, got: $(cat "$T/out")"
[ "$(calls)" = $((B + 1)) ] && [[ "$(lastcall)" == *"If-None-Match:"* ]] && ok || bad "E2b: want 1 conditional call, got $(( $(calls) - B )): $(lastcall)"
[ "$(lastserved)" = 304 ] && ok || bad "E2c: want served=304, got $(lastserved)"

# ══ E3: inside EVENT_MAX with a healthy wake feed: served from cache, 0 calls ═══
reset
NOWV=$F; run api "$IC"; V1=$(cat "$T/out")
setver "$IC" v2
NOWV=$((F + 200)); B=$(calls); run api "$IC"
[ "$(calls)" = "$B" ] && [ "$(lastserved)" = cache ] && [ "$(cat "$T/out")" = "$V1" ] && ok \
  || bad "E3: want served=cache with 0 calls inside EVENT_MAX, got $(( $(calls) - B )) calls, served $(lastserved)"

# ══ D: the decision table on ghc_sweep_covers, with the covering fixture ═════════
reset
cover_after_fetch
cov() { # cov <path> — y when the stamp vouches for an o__r~n-7 entry fetched at F
  ( . "$LIB" >/dev/null 2>&1 || exit 9; export GH_CACHE_NOW=$((F + 900)) GHC_LPATH="$1"
    ghc_sweep_covers "$CACHE" o__r~n-7 "$F" && printf y || printf n )
}
dcase() { # dcase <name> <want y|n> <path>
  local got; got=$(cov "$3")
  [ "$got" = "$2" ] && ok || bad "$1: $3 want $2, got '$got'"
}
dcase D1 n 'repos/o/r/issues/7/comments'
dcase D2 n 'repos/o/r/issues/7/comments?per_page=100&page=1'
dcase D3 n 'repos/O/R/issues/7/comments?per_page=100&page=2'
dcase D4 n 'repos/o/r/issues/7/comments?since=2026-11-30T00:00:00Z'
dcase D5 y 'repos/o/r/issues/7'
dcase D6 y 'repos/o/r/pulls/7/files'
dcase D7 y 'repos/o/r/pulls/7/comments'
dcase D8 y 'repos/o/r/issues/7/events'
dcase D9 n 'repos/o/r/pulls/7'

# ══ X1: a comment PATCH on this box, then a read past EVENT_MAX ══════════════════
reset
NOWV=$F; run api "$IC"
NOWV=$((F + 10)); run api -X PATCH repos/o/r/issues/comments/99 -f body=x
[ "$(cat "$T/rc")" = 0 ] && ok || bad "X1.0: the PATCH through the shim exits 0, got $(cat "$T/rc"): $(cat "$T/err")"
setver "$IC" v2
cover_after_fetch
NOWV=$((F + 900)); B=$(calls); run api "$IC"
[ "$(calls)" = $((B + 1)) ] && [[ "$(lastcall)" == *"If-None-Match:"* ]] && grep -qF '"v":"v2"' "$T/out" && ok \
  || bad "X1: want 1 conditional call and v2 after a comment PATCH, got $(( $(calls) - B )) calls, served $(lastserved): $(cat "$T/out")"

[ ! -e "$T/unstubbed.txt" ] && ok || bad "Z: no unstubbed endpoint over the suite, got: $(cat "$T/unstubbed.txt")"
echo "gh-cache-comment-edit.bh-11135: $PASS passed, $FAIL failed"
[ "$FAIL" = 0 ]
