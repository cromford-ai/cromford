#!/bin/bash
# tests/gh-cache-cache-wake.bh-11227-test.sh — BH-11227 (BH-9452.1, part of
# #9452): the jobs worker now writes a `wakes` row of kind `cache` for a
# watched GitHub delivery that wakes no lane (a PR title edit, a label, a
# deleted comment, a new check run; worker/jobs/src/lib/wake-of-cache.js). The
# gh shim reads it through GET /api/wakes?since= like any row, and
# ghc_wake_drop expires the whole object and the repo lists, whatever the kind.
# The row's `event` never narrows the drop: the worker's minute dedupe keeps
# only the first event of a minute for one object, so a narrower drop would
# leave the entries of a coalesced second event cached. Unknown is never
# "drop less".
#
# S1 a cache row for a PR, S2 with no event, S3 for a head sha, S4 for another
# repo, S5 a write on this box, S6 a pr row whose event names one sub-resource.
# Nothing touches the network: the fixture of gh-cache-wake-expire.bh-9452
# (a stub `gh`, a fixture jobs client, a pinned cache clock).
#
# Run from anywhere: bash tests/gh-cache-cache-wake.bh-11227-test.sh   (exit 0 = pass)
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
export HARNESS_SECRET=fixture-secret-bh11227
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

cond304() { # cond304 <calls> — the last read was a conditional request answered 304
  [ "$(calls)" = "$1" ] && lastcall | grep -qF 'If-None-Match: "etag-v1"' && [ "$(served)" = 304 ]
}
SHA=abcdef0123456789abcdef0123456789abcdef01

# S1: a cache row for PR 12 (pull_request.edited) expires pulls/12 and the
# repo's open-PR list in one sync. Each next read is conditional, answered 304.
reset
run api repos/o/r/pulls/12
run api -X GET repos/o/r/pulls -f state=open
wake '{"id":101,"repo":"O/R","kind":"cache","key":"12","event":"pull_request.edited"}'
NOWV=$((T0 + 10)) run api repos/o/r/pulls/12
cond304 3 && ok || bad "S1a: pulls/12 after a cache wake is conditional and 304, got $(calls) calls, '$(served)': $(lastcall)"
rm -f "$T/wakes.json"
NOWV=$((T0 + 10)) run api -X GET repos/o/r/pulls -f state=open
cond304 4 && ok || bad "S1b: the list after a cache wake is conditional and 304, got $(calls) calls, '$(served)': $(lastcall)"
grep -q '^GET /api/wakes?since=100' "$T/jobs-calls.txt" && ok || bad "S1c: the shim read the cache row through GET /api/wakes?since=, got: $(cat "$T/jobs-calls.txt" 2>/dev/null)"   # determinism: ok since= is the wake-id cursor of the fixture .wakes file, no clock read

# S2: a cache row with no event field gives the same whole-object drop.
reset
run api repos/o/r/pulls/12/files
wake '{"id":101,"repo":"O/R","kind":"cache","key":"12"}'
NOWV=$((T0 + 10)) run api repos/o/r/pulls/12/files
cond304 2 && ok || bad "S2: a cache row with no event expires pulls/12/files, got $(calls) calls, '$(served)'"

# S3: a cache row keyed on a head sha expires that sha's entries and the lists;
# PR 12's entry is not named and stays served from the cache.
reset
run api "repos/o/r/commits/$SHA/check-runs"
run api repos/o/r/pulls/12
run api -X GET repos/o/r/pulls -f state=open
wake "{\"id\":101,\"repo\":\"O/R\",\"kind\":\"cache\",\"key\":\"$SHA\",\"event\":\"check_run.created\"}"
NOWV=$((T0 + 10)) run api "repos/o/r/commits/$SHA/check-runs"
cond304 4 && ok || bad "S3a: check-runs after a sha cache wake is conditional and 304, got $(calls) calls, '$(served)'"
rm -f "$T/wakes.json"
NOWV=$((T0 + 10)) run api repos/o/r/pulls/12
[ "$(calls)" = 4 ] && [ "$(served)" = cache ] && ok || bad "S3b: a sha cache wake leaves pulls/12 served, got $(calls) calls, '$(served)'"
NOWV=$((T0 + 10)) run api -X GET repos/o/r/pulls -f state=open
cond304 5 && ok || bad "S3c: a sha cache wake expires the repo lists, got $(calls) calls, '$(served)'"

# S4: a cache row for another repo expires nothing of O/R.
reset
run api repos/o/r/pulls/12
run api -X GET repos/o/r/pulls -f state=open
wake '{"id":101,"repo":"O/X","kind":"cache","key":"12","event":"pull_request.edited"}'
NOWV=$((T0 + 10)) run api repos/o/r/pulls/12
[ "$(calls)" = 2 ] && [ "$(served)" = cache ] && ok || bad "S4a: a cache row for O/X leaves O/R pulls/12, got $(calls) calls, '$(served)'"
NOWV=$((T0 + 10)) run api -X GET repos/o/r/pulls -f state=open
[ "$(calls)" = 2 ] && [ "$(served)" = cache ] && ok || bad "S4b: a cache row for O/X leaves the O/R list, got $(calls) calls, '$(served)'"

# S5: a write on this box (PATCH pulls/12) expires the whole n-12 object and
# the lists before it runs (the unchanged `write` rule).
reset
run api repos/o/r/pulls/12/files
run api -X GET repos/o/r/pulls -f state=open
run api -X PATCH repos/o/r/pulls/12 -f title=x
NOWV=$((T0 + 1)) run api repos/o/r/pulls/12/files
cond304 4 && ok || bad "S5a: pulls/12/files after a PATCH of pulls/12 is conditional and 304, got $(calls) calls, '$(served)': $(lastcall)"
NOWV=$((T0 + 1)) run api -X GET repos/o/r/pulls -f state=open
cond304 5 && ok || bad "S5b: the list after a PATCH of pulls/12 is conditional and 304, got $(calls) calls, '$(served)'"

# S6: a pr row whose event names one sub-resource (a review) still expires the
# whole object: pulls/12 AND pulls/12/files.
reset
run api repos/o/r/pulls/12
run api repos/o/r/pulls/12/files
wake '{"id":101,"repo":"O/R","kind":"pr","key":"12","event":"pull_request_review.submitted"}'
NOWV=$((T0 + 10)) run api repos/o/r/pulls/12
cond304 3 && ok || bad "S6a: a review wake expires pulls/12, got $(calls) calls, '$(served)'"
rm -f "$T/wakes.json"
NOWV=$((T0 + 10)) run api repos/o/r/pulls/12/files
cond304 4 && ok || bad "S6b: a review wake expires pulls/12/files too (the event never narrows the drop), got $(calls) calls, '$(served)'"

echo "gh-cache-cache-wake.bh-11227: $PASS passed, $FAIL failed"
[ "$FAIL" = 0 ]
