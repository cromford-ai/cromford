#!/bin/bash
# tests/gh-cache-wake-expire.bh-9452-test.sh — BH-9452 (part of #9417): a wake
# (or a write on this box) EXPIRES the gh shim cache entries it names, it does
# not delete them. The entry keeps its ETag, so the next read is a conditional
# request: an unchanged answer is a 304 (GitHub does not count it), a changed
# one a 200 with the new body. The knob GH_CACHE_WAKE_EXPIRE=0 deletes, as
# before.
#
# Sections: X expire through the shim, D the seam called directly, K the knob.
# Nothing touches the network: the real `gh` is a stub (the gh-shim-cache.bh-8066
# shape) and the jobs worker is a fixture jobs-client.sh. The cache clock is
# pinned through GH_CACHE_NOW. Each case resets its own scratch state.
#
# Run from anywhere: bash tests/gh-cache-wake-expire.bh-9452-test.sh   (exit 0 = pass)
set -uo pipefail
. "$(dirname "$0")/lib/scratch.sh" || exit 1
REPO=$(cd "$(dirname "$0")/.." && pwd)
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); }
bad() { FAIL=$((FAIL+1)); echo "FAIL: $1"; }
command -v jq >/dev/null || { echo "jq missing — skipping"; exit 0; }
command -v flock >/dev/null || { echo "flock missing — skipping"; exit 0; }

scratch_install_closure bin/gh-ledger/gh "$T/inst" >/dev/null || { echo "FAIL: closure install"; exit 1; }
SHIMDIR="$T/inst/bin/gh-ledger"
LIB="$T/inst/bin/lib/gh-cache.sh"

T0=1792699200   # determinism: ok pinned cache clock (2026-10-22T20:00:00Z)
export HARNESS="$T/h"
mkdir -p "$T/h/logs" "$T/h/flags" "$T/h/state" "$T/h/bin/lib/jobs" "$T/tmp" "$T/real" "$T/lane" "$T/resp"
export TMPDIR="$T/tmp"
export GH_STUB_DIR="$T"
export HARNESS_SECRET=fixture-secret-bh9452
unset GH_TOKEN GITHUB_TOKEN GH_DEBUG HARNESS_LANE HARNESS_LANE_PROJECT PROJECT GH_LEDGER_OFF \
  GH_LEDGER_DEPTH GH_LEDGER_BY_CALLER GH_CACHE_TTL_S GH_CACHE_WAKE_GRACE_S GH_CACHE_EVENT_MAX_S \
  GH_CACHE_WAKE_EXPIRE GH_CACHE_NOW GH_ETAG PR_RECORD_LIST_MAX_AGE_S
LED="$T/h/state/gh-rest-ledger"
CACHE="$T/h/state/gh-cache"

# ── the real `gh` ───────────────────────────────────────────────────────────
# The response is read from $T/resp/{status,etag,cc,body,redirect}. A request
# whose If-None-Match equals the current ETag answers 304, as GitHub does.
# `api rate_limit` is the shim's own trace-format probe and is not recorded.
cat > "$T/real/gh" <<'STUB'
#!/bin/bash
S="$GH_STUB_DIR"
[ "$*" = "api rate_limit" ] || printf '%s\n' "$*" >> "$S/real-calls.txt"
st=$(cat "$S/resp/status" 2>/dev/null); st="${st:-200}"
etag=$(cat "$S/resp/etag" 2>/dev/null)
cc=$(cat "$S/resp/cc" 2>/dev/null)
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
if [ -n "$etag" ] && [ "$inm" = "$etag" ] && [ "$st" = 200 ]; then st=304; fi
txt=OK; case "$st" in 304) txt="Not Modified" ;; 404) txt="Not Found" ;; 500) txt="Server Error" ;; esac
if [ "${GH_DEBUG:-}" = api ]; then
  {
    if [ -e "$S/resp/redirect" ]; then
      printf '* Request at 2026-10-22 20:00:00.000000 +0000 UTC m=+0.010000000\n* Request to https://api.github.com/%s\n> GET /%s HTTP/1.1\n> Host: api.github.com\n\n< HTTP/2.0 301 Moved Permanently\n< Location: https://api.github.com/%s\n\n* Request took 10ms\n' "$ep" "$ep" "$ep"
    fi
    printf '* Request at 2026-10-22 20:00:00.100000 +0000 UTC m=+0.020000000\n* Request to https://api.github.com/%s\n> GET /%s HTTP/1.1\n> Host: api.github.com\n' "$ep" "$ep"
    [ -n "$inm" ] && printf '> If-None-Match: %s\n' "$inm"
    printf '\n'
    if [ "$st" != 000 ]; then
      printf '< HTTP/2.0 %s %s\n' "$st" "$txt"
      [ -n "$cc" ] && printf '< Cache-Control: %s\n' "$cc"
      [ -n "$etag" ] && printf '< Etag: %s\n' "$etag"
      printf '< X-Ratelimit-Limit: 6600\n< X-Ratelimit-Remaining: 6000\n< X-Ratelimit-Reset: 1792702800\n< X-Ratelimit-Resource: core\n< X-Ratelimit-Used: 600\n\n'
      printf '* Request took 20ms\n'
    fi
  } >&2
fi
if [ "$inc" = 1 ] && [ "$st" != 000 ]; then
  printf 'HTTP/2.0 %s %s\r\n' "$st" "$txt"
  [ -n "$cc" ] && printf 'Cache-Control: %s\r\n' "$cc"
  [ -n "$etag" ] && printf 'Etag: %s\r\n' "$etag"
  printf 'X-Ratelimit-Limit: 6600\r\nX-Ratelimit-Remaining: 6000\r\nX-Ratelimit-Reset: 1792702800\r\nX-Ratelimit-Resource: core\r\nX-Ratelimit-Used: 600\r\n\r\n'
fi
case "$st" in
  200) cat "$S/resp/body" 2>/dev/null; exit 0 ;;
  304) printf 'gh: HTTP 304\n' >&2; exit 1 ;;
  000) printf 'error connecting to api.github.com\n' >&2; exit 1 ;;
  *) printf '{"message":"fixture %s"}' "$st"; printf 'gh: fixture %s (HTTP %s)\n' "$st" "$st" >&2; exit 1 ;;
esac
STUB
chmod +x "$T/real/gh"

# A lane that calls gh by name, so the shim's parent is a script.
printf '#!/bin/bash\ngh "$@"\nexit $?\n' > "$T/lane/my-lane.sh"; chmod +x "$T/lane/my-lane.sh"

# The jobs worker, as a fixture client: 0 network. wakes.json is the answer to
# GET /api/wakes?since=; a wakes.down file makes that read fail.
cat > "$T/h/bin/jobs-client.sh" <<'JC'
#!/bin/bash
_jobs_req() {
  printf '%s %s\n' "$1" "$2" >> "$GH_STUB_DIR/jobs-calls.txt"
  case "$2" in
    "/api/wakes?since="*) [ -e "$GH_STUB_DIR/wakes.down" ] && return 1   # determinism: ok a fixture route, no clock read
                          cat "$GH_STUB_DIR/wakes.json" 2>/dev/null || printf '{"wakes":[]}'; return 0 ;;
  esac
  return 1
}
wake_cursor_get() {
  printf 'CURSOR %s\n' "$1" >> "$GH_STUB_DIR/jobs-calls.txt"
  [ -e "$GH_STUB_DIR/hub-cursor" ] || return 2
  cat "$GH_STUB_DIR/hub-cursor"
}
hub_box_name() { printf 'fixture-hub'; }
JC
: > "$T/h/bin/lib/jobs/req.sh"

P0="$SHIMDIR:$T/real:/usr/bin:/bin"
NOWV=$T0
run() { # run <args…> — at cache clock NOWV, through a lane script, shim first on PATH
  env PATH="$P0" GH_CACHE_NOW="$NOWV" "$T/lane/my-lane.sh" "$@" > "$T/out" 2> "$T/err"
  echo $? > "$T/rc"
}
calls() { local n; n=$(grep -c . "$T/real-calls.txt" 2>/dev/null); echo "${n:-0}"; }
lastcall() { tail -n 1 "$T/real-calls.txt" 2>/dev/null; }
served() { cat "$LED"/*.tsv 2>/dev/null | tail -n 1 | awk -F'\t' '{print $15}'; }
setresp() { # setresp <status> <etag>
  printf '%s' "$1" > "$T/resp/status"; printf '%s' "$2" > "$T/resp/etag"; : > "$T/resp/cc"
}
wake() { printf '{"wakes":[%s]}' "$1" > "$T/wakes.json"; }
reset() { # reset [event_max] — a clean cache, the wake check armed, the knob unset (default)
  for p in "$LED" "$CACHE"; do [ -e "$p" ] && scratch_rm "$p"; done
  rm -f "$T/real-calls.txt" "$T/jobs-calls.txt" "$T/wakes.json" "$T/wakes.down" "$T/hub-cursor" \
    "$T/resp/redirect" "$T/h/logs/gh-cache.log"
  setresp 200 '"etag-v1"'
  printf '{"number":12,"title":"v1"}' > "$T/resp/body"
  NOWV=$T0
  mkdir -p "$CACHE"; printf '100 0\n' > "$CACHE/.wakes"
  export GH_CACHE_TTL_S=60 GH_CACHE_WAKE_GRACE_S=5 GH_CACHE_EVENT_MAX_S="${1:-0}"
  unset GH_CACHE_WAKE_EXPIRE
}
entry_at() { # entry_at <tag glob> — the fetch time of the one entry the glob names
  local f; for f in "$CACHE"/$1; do [ -f "$f" ] && { cut -f2 < <(head -n 1 "$f"); return 0; }; done; echo none
}

# ══ X. expire through the shim ══════════════════════════════════════════════
# X1 (the REPRO): a pr wake for 12, nothing changed on GitHub. The next read is
# ONE conditional request, answered 304 (not counted), with the stored body.
# On origin/main the wake deleted the entry: an unconditional 200.
reset
run api repos/o/r/pulls/12; cp "$T/out" "$T/out1"
wake '{"id":101,"repo":"O/R","kind":"pr","key":"12"}'
NOWV=$((T0 + 10)) run api repos/o/r/pulls/12
[ "$(calls)" = 2 ] && ok || bad "X1a: the read after a wake is one request, got $(calls)"
lastcall | grep -qF 'If-None-Match: "etag-v1"' && ok || bad "X1b: the read after a wake must be conditional, got: $(lastcall)"
[ "$(served)" = 304 ] && ok || bad "X1c: an unchanged answer is served 304, got '$(served)'"
cmp -s "$T/out" "$T/out1" && [ "$(cat "$T/rc")" = 0 ] && ok || bad "X1d: the 304 replays the stored body with rc 0, got rc $(cat "$T/rc"): $(cat "$T/out")"
rm -f "$T/wakes.json"   # the fixture feed answers every since= with the same rows
[ "$(entry_at 'o__r~n-12~*')" = $((T0 + 10)) ] && ok || bad "X1e: the 304 resets the fetch time, got $(entry_at 'o__r~n-12~*')"
NOWV=$((T0 + 20)) run api repos/o/r/pulls/12
[ "$(calls)" = 2 ] && [ "$(served)" = cache ] && ok || bad "X1f: after the 304 the entry serves from the cache again, got $(calls) calls, '$(served)'"

# X2: a pr wake for 12, and GitHub changed. The conditional read gets the 200
# with the new body, and the entry stores the new ETag. Never the old body.
reset
run api repos/o/r/pulls/12
setresp 200 '"etag-v2"'; printf '{"number":12,"title":"v2"}' > "$T/resp/body"
wake '{"id":101,"repo":"O/R","kind":"pr","key":"12"}'
NOWV=$((T0 + 10)) run api repos/o/r/pulls/12
lastcall | grep -qF 'If-None-Match: "etag-v1"' && ok || bad "X2a: the read is conditional on the old ETag, got: $(lastcall)"
rm -f "$T/wakes.json"
[ "$(served)" = 200 ] && grep -q '"v2"' "$T/out" && ok || bad "X2b: a changed answer is the 200 with the new body, got '$(served)': $(cat "$T/out")"
NOWV=$((T0 + 20)) run api repos/o/r/pulls/12
[ "$(calls)" = 2 ] && grep -q '"v2"' "$T/out" && ok || bad "X2c: the new body is cached, got $(calls) calls: $(cat "$T/out")"

# X3: a wake for PR 13 expires the repo's list; the list read is conditional.
# The pulls/12 entry is not named and stays served from the cache.
reset
run api repos/o/r/pulls/12
run api -X GET repos/o/r/pulls -f state=open
wake '{"id":101,"repo":"O/R","kind":"pr","key":"13"}'
NOWV=$((T0 + 10)) run api repos/o/r/pulls/12
[ "$(calls)" = 2 ] && [ "$(served)" = cache ] && ok || bad "X3a: a wake for 13 leaves pulls/12 served, got $(calls) calls, '$(served)'"
NOWV=$((T0 + 10)) run api -X GET repos/o/r/pulls -f state=open
[ "$(calls)" = 3 ] && lastcall | grep -qF 'If-None-Match: "etag-v1"' && [ "$(served)" = 304 ] && ok \
  || bad "X3b: the list read after the wake is conditional and 304, got $(calls) calls, '$(served)': $(lastcall)"
[ -s "$CACHE/.rdrop.o__r" ] && [ "$(cat "$CACHE/.rdrop.o__r")" = $((T0 + 10)) ] && ok \
  || bad "X3c: expiring the repo lists writes the .rdrop stamp (sweep rule C7), got '$(cat "$CACHE/.rdrop.o__r" 2>/dev/null)'"

# X4: a checks wake for a head sha expires that sha's entries only.
reset
SHA=abcdef0123456789abcdef0123456789abcdef01
run api "repos/o/r/commits/$SHA/check-runs"
run api repos/o/r/pulls/12
wake "{\"id\":101,\"repo\":\"O/R\",\"kind\":\"checks\",\"key\":\"$SHA\"}"
NOWV=$((T0 + 10)) run api "repos/o/r/commits/$SHA/check-runs"
[ "$(calls)" = 3 ] && lastcall | grep -qF 'If-None-Match: "etag-v1"' && [ "$(served)" = 304 ] && ok \
  || bad "X4a: the check-runs read after a checks wake is conditional, got $(calls) calls, '$(served)'"
NOWV=$((T0 + 10)) run api repos/o/r/pulls/12
[ "$(calls)" = 3 ] && ok || bad "X4b: a checks wake leaves pulls/12, got $(calls) calls"

# X5: a write on this box (a comment on issue 12) expires pulls/12 before it
# runs; the next read is conditional.
reset
run api repos/o/r/pulls/12
run api -X POST repos/o/r/issues/12/comments -f body=x
NOWV=$((T0 + 1)) run api repos/o/r/pulls/12
[ "$(calls)" = 3 ] && lastcall | grep -qF 'If-None-Match: "etag-v1"' && [ "$(served)" = 304 ] && ok \
  || bad "X5: the read after a write is conditional and 304, got $(calls) calls, '$(served)': $(lastcall)"

# X6: with the event bound on (EVENT_MAX 300), an expired entry past the TTL is
# never served on its age: the event branch sends a conditional request.
reset 300
run api repos/o/r/pulls/12/reviews
wake '{"id":101,"repo":"O/R","kind":"pr","key":"12"}'
NOWV=$((T0 + 100)) run api repos/o/r/pulls/12/reviews
[ "$(calls)" = 2 ] && lastcall | grep -qF 'If-None-Match: "etag-v1"' && [ "$(served)" = 304 ] && ok \
  || bad "X6a: an expired entry past the TTL is a conditional request, got $(calls) calls, '$(served)'"
rm -f "$T/wakes.json"
NOWV=$((T0 + 250)) run api repos/o/r/pulls/12/reviews
[ "$(calls)" = 2 ] && [ "$(served)" = cache ] && ok || bad "X6b: after the 304 the event bound serves it again, got $(calls) calls, '$(served)'"

# ══ K. the knob ═════════════════════════════════════════════════════════════
# K1: GH_CACHE_WAKE_EXPIRE=0 deletes, as before BH-9452: an unconditional read.
reset
export GH_CACHE_WAKE_EXPIRE=0
run api repos/o/r/pulls/12
wake '{"id":101,"repo":"O/R","kind":"pr","key":"12"}'
NOWV=$((T0 + 10)) run api repos/o/r/pulls/12
[ "$(calls)" = 2 ] && ! grep -q 'If-None-Match' <<<"$(lastcall)" && [ "$(served)" = 200 ] && ok \
  || bad "K1: the knob off deletes the entry (an unconditional 200), got $(calls) calls, '$(served)': $(lastcall)"
unset GH_CACHE_WAKE_EXPIRE
FRAG="$REPO/catalog/lanes.d/_lib.gh-ledger.knobs.d/GH_CACHE_WAKE_EXPIRE.json"
[ "$(jq -r '.env, .default, .min, .max' "$FRAG" 2>/dev/null | tr '\n' ' ')" = "GH_CACHE_WAKE_EXPIRE 1 0 1 " ] && ok \
  || bad "K2: the knob file declares GH_CACHE_WAKE_EXPIRE default 1, range 0..1"
knob() { # knob <.knobs line> [env] — prints GHC_EXPIRE
  ( unset GH_CACHE_WAKE_EXPIRE; [ -n "${2:-}" ] && export GH_CACHE_WAKE_EXPIRE="$2"
    export GH_CACHE_TTL_S=60 GH_CACHE_WAKE_GRACE_S=5 GH_CACHE_EVENT_MAX_S=0 GH_CACHE_NOW=$T0
    mkdir -p "$T/kdir"; printf '%s\n' "$1" > "$T/kdir/.knobs"
    . "$LIB" >/dev/null 2>&1 || exit 1
    ghc_knobs "$T/kdir"; printf '%s' "${GHC_EXPIRE:-unset}" )
}
[ "$(knob "60 5 $T0 300 3900")" = 1 ] && ok || bad "K3: a 5-field .knobs gives the fallback 1, got $(knob "60 5 $T0 300 3900")"
[ "$(knob "60 5 $T0 300 3900 0")" = 0 ] && ok || bad "K4: a 6th .knobs field 0 gives 0, got $(knob "60 5 $T0 300 3900 0")"
[ "$(knob "60 5 $T0 300 3900 0" 1)" = 1 ] && ok || bad "K5: an env value wins over .knobs, got $(knob "60 5 $T0 300 3900 0" 1)"
[ "$(knob "60 5 $T0 300 3900 7")" = 1 ] && ok || bad "K6: a value that is not 0 or 1 gives the fallback 1, got $(knob "60 5 $T0 300 3900 7")"

# ══ D. the seam, called directly ════════════════════════════════════════════
# D1: ghc_expire keeps the ETag, rc, status and body, and sets the fetch time to 0.
mkdir -p "$T/dd"; rm -f "$T/dd"/*
printf 'v1\t%s\t"e1"\t0\t200\nBODY-LINE\n' "$T0" > "$T/dd/o__r~n-7~a"
: > "$T/dd/o__r~n-7~b"                                  # not a v1 entry: removed
printf 'v1\t%s\t"e2"\t0\t200\nX\n' "$T0" > "$T/dd/o__r~n-70~a"
( . "$LIB" >/dev/null 2>&1; GHC_EXPIRE=1; ghc_wake_drop "$T/dd" o__r pr 7 )
[ "$(head -n 1 "$T/dd/o__r~n-7~a" | cut -f2,3,4,5 | tr '\t' ' ')" = '0 "e1" 0 200' ] && [ "$(tail -n +2 "$T/dd/o__r~n-7~a")" = BODY-LINE ] && ok \
  || bad "D1a: the expired entry keeps ETag, rc, status and body, got: $(cat "$T/dd/o__r~n-7~a")"
[ ! -e "$T/dd/o__r~n-7~b" ] && ok || bad "D1b: an entry that is not v1 is removed"
[ "$(head -n 1 "$T/dd/o__r~n-70~a" | cut -f2)" = "$T0" ] && ok || bad "D1c: n-70 is not named by key 7"
[ -z "$(ls "$T/dd" | grep '^_tmp' )" ] && ok || bad "D1d: no temp file is left, got $(ls "$T/dd")"

echo "gh-cache-wake-expire.bh-9452: $PASS passed, $FAIL failed"
[ "$FAIL" = 0 ]
