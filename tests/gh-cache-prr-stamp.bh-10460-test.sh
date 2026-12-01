#!/bin/bash
# tests/gh-cache-prr-stamp.bh-10460-test.sh — BH-10460: the gh shim cache trusts
# the prr-sweep stamp. ghc_sweep_covers (bin/lib/gh-cache-sweep.sh) vouches for
# an n-<N> entry past GH_CACHE_EVENT_MAX_S, and for a repo list entry past
# GH_CACHE_TTL_S, only when the prr-sweep lane completed a sweep of the repo
# after the fetch (state/prr-sweep/sweeps.tsv), made no fix for the PR since the
# sweep before the fetch (state/prr-sweep/fixes.tsv), and the wake mirror
# (state/pr-snapshot/<Owner>_<name>/) saw no wake for the PR since the fetch.
# The gh-cache-sweep lane, its second open-PR list, is gone.
#
# Sections: P1-P9 the cover rule through the real shim, X the seam writes no
# file, L1-L3 a repo list through the shim, K1-K5 the trust window knob, R1-R4
# the removed lane, RT a round trip through the real bin/prr-sweep.sh, B1 the
# gh call budget of one hub hour.
#
# Nothing touches the network. The real `gh` is a counting stub that answers
# repos/o/… from a fixed body; any other endpoint logs UNSTUBBED and exits 99.
# The jobs worker is a fixture jobs-client.sh. The clock is GH_CACHE_NOW.
#
# Run: HARNESS_TEST_SANDBOX=1 bash tests/gh-cache-prr-stamp.bh-10460-test.sh   (exit 0 = pass)
set -uo pipefail
. "$(dirname "$0")/lib/scratch.sh" || exit 1
REPO_ROOT=$(cd "$(dirname "$0")/.." && pwd)
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); }
bad() { FAIL=$((FAIL+1)); echo "FAIL: $1"; }
command -v jq >/dev/null || { echo "jq missing — skipping"; exit 0; }
command -v flock >/dev/null || { echo "flock missing — skipping"; exit 0; }

scratch_install_closure bin/gh-ledger/gh "$T/inst" >/dev/null || { echo "FAIL: closure install (shim)"; exit 1; }
SHIMDIR="$T/inst/bin/gh-ledger"
LIB="$T/inst/bin/lib/gh-cache.sh"
[ -r "$T/inst/bin/lib/gh-cache-sweep.sh" ] && [ -r "$T/inst/bin/lib/pr-snapshot-wakes.sh" ] && ok \
  || bad "0: the shim closure must install bin/lib/gh-cache-sweep.sh and bin/lib/pr-snapshot-wakes.sh"

T0=1792699200   # determinism: ok pinned cache clock (2026-10-22T20:00:00Z), a whole minute
export HARNESS="$T/h"
export HARNESS_ENV_DIR="$T/h/env"
mkdir -p "$T/h/logs" "$T/h/state" "$T/h/env" "$T/h/bin/lib/jobs" "$T/tmp" "$T/real" "$T/lane"
export TMPDIR="$T/tmp"
export GH_STUB_DIR="$T"
export HARNESS_SECRET=fixture-secret-bh10460
unset GH_TOKEN GITHUB_TOKEN GH_DEBUG HARNESS_LANE HARNESS_LANE_PROJECT PROJECT GH_LEDGER_OFF \
  GH_LEDGER_DEPTH GH_LEDGER_BY_CALLER GH_CACHE_TTL_S GH_CACHE_WAKE_GRACE_S GH_CACHE_EVENT_MAX_S \
  GH_CACHE_NOW GH_ETAG PR_RECORD_LIST_MAX_AGE_S LANE_GATE_CACHE_S
LED="$T/h/state/gh-rest-ledger"
ST="$T/h/state"
CACHE="$ST/gh-cache"

# ── the real `gh`: a counting stub. repos/o/… answers {"ep":…}, ETag by path;
# a matching If-None-Match is a 304. Anything else is UNSTUBBED, exit 99.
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
etag="\"e-$(printf '%s' "$ep" | tr '/?=&:+' '______')\""
st=200; [ "$inm" = "$etag" ] && st=304
txt=OK; [ "$st" = 304 ] && txt="Not Modified"
if [ "${GH_DEBUG:-}" = api ]; then
  {
    printf '* Request at 2026-10-22 20:00:00.100000 +0000 UTC m=+0.020000000\n* Request to https://api.github.com/%s\n> GET /%s HTTP/1.1\n> Host: api.github.com\n' "$ep" "$ep"
    [ -n "$inm" ] && printf '> If-None-Match: %s\n' "$inm"
    printf '\n< HTTP/2.0 %s %s\n< Etag: %s\n' "$st" "$txt" "$etag"
    printf '< X-Ratelimit-Limit: 6600\n< X-Ratelimit-Remaining: 6000\n< X-Ratelimit-Reset: 1792702800\n< X-Ratelimit-Resource: core\n< X-Ratelimit-Used: 600\n\n'
    printf '* Request took 20ms\n'
  } >&2
fi
if [ "$inc" = 1 ]; then
  printf 'HTTP/2.0 %s %s\r\nEtag: %s\r\n' "$st" "$txt" "$etag"
  printf 'X-Ratelimit-Limit: 6600\r\nX-Ratelimit-Remaining: 6000\r\nX-Ratelimit-Reset: 1792702800\r\nX-Ratelimit-Resource: core\r\nX-Ratelimit-Used: 600\r\n\r\n'
fi
case "$st" in
  200) printf '{"ep":"%s"}' "$ep"; exit 0 ;;
  304) printf 'gh: HTTP 304\n' >&2; exit 1 ;;
esac
STUB
chmod +x "$T/real/gh"
printf '#!/bin/bash\ngh "$@"\nexit $?\n' > "$T/lane/my-lane.sh"; chmod +x "$T/lane/my-lane.sh"

# The jobs worker, as a fixture client: GET /api/wakes answers no wake.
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
F=$((T0 + 100))    # the fetch time of every P and L entry
N=$((T0 + 3700))   # the second read: 3600 s after the fetch, past GH_CACHE_EVENT_MAX_S
run() { # run <args…> — one gh call through a lane script at NOWV
  env PATH="$P0" GH_CACHE_NOW="$NOWV" "$T/lane/my-lane.sh" "$@" > "$T/out" 2> "$T/err"
  echo $? > "$T/rc"
}
calls() { local n; n=$(grep -c . "$T/real-calls.txt" 2>/dev/null); echo "${n:-0}"; }
lastserved() { cat "$LED"/*.tsv 2>/dev/null | tail -n 1 | awk -F'\t' '{print $15}'; }
reset() { # no state, clock T0, the cache knobs as env
  [ -e "$ST" ] && scratch_rm "$ST"
  mkdir -p "$ST" "$CACHE"
  rm -f "$T/real-calls.txt" "$T/jobs-calls.txt"
  NOWV=$T0
  printf '100 0\n' > "$CACHE/.wakes"
  unset PR_RECORD_LIST_MAX_AGE_S
  export GH_CACHE_TTL_S=60 GH_CACHE_WAKE_GRACE_S=5 GH_CACHE_EVENT_MAX_S=300
}
# The fixture writers, each in the format its real writer uses.
sweep_row() { mkdir -p "$ST/prr-sweep"; printf '%s\t%s\n' "$1" "${2:-o_r}" >> "$ST/prr-sweep/sweeps.tsv"; }   # bin/prr-sweep.sh: T0, RKEY
fix_row() { mkdir -p "$ST/prr-sweep"; printf '%s\t%s\t%s\t%s\n' "$1" "${3:-o/r}" "$2" "${4:-draft}" >> "$ST/prr-sweep/fixes.tsv"; }   # ledger_add T0 repo n field
mirror() { # mirror <read> <complete> <fresh> <cov> [dir name] — wakes.state (_prsw_put)
  mkdir -p "$ST/pr-snapshot/${5:-o_r}"
  printf '%s\t%s\t%s\t%s\n' "$1" "$2" "$3" "$4" > "$ST/pr-snapshot/${5:-o_r}/wakes.state"
}
wake_row() { printf '%s\t%s\t%s\t%s\n' "${3:-pr}" "$1" "${4:-7}" "$2" >> "$ST/pr-snapshot/${5:-o_r}/changed.tsv"; }   # kind key id at
good() { # a complete sweep before (S0 = T0) and after (S1 = T0+3600) the fetch; a good mirror
  sweep_row "$T0"; sweep_row $((T0 + 3600))
  mirror $((T0 + 3650)) 1 1 $((T0 - 1000))
}
prep() { # prep <path> — reset, the good fixture, one fetch at F
  reset; good
  NOWV=$F; run api "$1"
  NOWV=$N
}
# expect <cache|live> <name> <path> — the second read at NOWV
expect() {
  local b; b=$(calls)
  run api "$3"
  if [ "$1" = cache ]; then
    [ "$(calls)" = "$b" ] && [ "$(lastserved)" = cache ] && grep -qF '"ep":' "$T/out" && ok \
      || bad "$2: want served cache with 0 calls, got $(( $(calls) - b )) calls, served $(lastserved)"
  else
    [ "$(calls)" = $((b + 1)) ] && [[ "$(lastserved)" =~ ^(304|200)$ ]] && grep -qF '"ep":' "$T/out" && ok \
      || bad "$2: want a live read (1 call), got $(( $(calls) - b )) calls, served $(lastserved)"
  fi
}
PF='repos/o/r/pulls/12/files'
PL='repos/o/r/pulls?state=open'

# ══ P1: a fresh stamp, no fix, a good mirror, no wake: served, 0 calls ═══════
prep "$PF"; [ "$(calls)" = 1 ] && ok || bad "P1.0: the first read is 1 call, got $(calls)"
expect cache P1 "$PF"
# P1b: with no prr-sweep state the same entry is a live read (main today).
prep "$PF"; scratch_rm "$ST/prr-sweep"; expect live P1b "$PF"

# ══ P2: the wake mirror ══════════════════════════════════════════════════════
prep "$PF"; wake_row 12 $((F + 120)); expect live "P2a wake for 12 after the fetch" "$PF"
prep "$PF"; wake_row 12 $((F - 10)); expect live "P2b wake for 12 in the fetch's minute bucket" "$PF"
prep "$PF"; wake_row 12 $((T0 + 30)); expect cache "P2c wake for 12 in a bucket that ended before the fetch" "$PF"
prep "$PF"; wake_row 13 $((F + 120)); expect cache "P2d wake for 13 only" "$PF"
prep "$PF"; wake_row 12 $((F + 120)) check_run; expect live "P2e wake for 12 of another kind" "$PF"
prep "$PF"; printf 'pr\t12\t7\tsoon\n' > "$ST/pr-snapshot/o_r/changed.tsv"; expect live "P2f a row for 12 with a bad epoch" "$PF"

# ══ P3: the stamp against the fetch ══════════════════════════════════════════
prep "$PF"; : > "$ST/prr-sweep/sweeps.tsv"; sweep_row "$T0"; sweep_row "$F"; expect live "P3a S1 = fetched" "$PF"
prep "$PF"; : > "$ST/prr-sweep/sweeps.tsv"; sweep_row "$T0"; expect live "P3b S1 < fetched" "$PF"
prep "$PF"; NOWV=$((T0 + 3600 + 3900)); mirror $((NOWV - 10)) 1 1 $((T0 - 1000)); expect live "P3c now - S1 = W" "$PF"
prep "$PF"; NOWV=$((T0 + 3600 + 3899)); mirror $((NOWV - 10)) 1 1 $((T0 - 1000)); expect cache "P3d now - S1 = W - 1" "$PF"

# ══ P4: the fix ledger ═══════════════════════════════════════════════════════
prep "$PF"; fix_row "$T0" 12; expect live "P4a fix for 12 at S0" "$PF"
prep "$PF"; fix_row $((T0 + 3600)) 12; expect live "P4b fix for 12 above S0" "$PF"
prep "$PF"; fix_row "$T0" 13; expect cache "P4c fix for 13" "$PF"
prep "$PF"; fix_row "$T0" 12 o/r2; expect cache "P4d fix for o/r2 12" "$PF"
prep "$PF"; sweep_row $((T0 - 3600)); fix_row $((T0 - 3600)) 12; expect cache "P4e fix for 12 below S0" "$PF"
prep "$PF"; : > "$ST/prr-sweep/sweeps.tsv"; sweep_row $((T0 + 3600)); fix_row $((T0 - 7200)) 12; expect live "P4f no S0 and a fix for 12" "$PF"
prep "$PF"; fix_row "$T0" 12 O/R; expect live "P4g fix for 12 of O/R (case)" "$PF"

# ══ P5: a missing or unreadable stamp ════════════════════════════════════════
prep "$PF"; rm -f "$ST/prr-sweep/sweeps.tsv"; expect live "P5a sweeps.tsv missing" "$PF"
prep "$PF"; printf 'abc\to_r\n%s\n%s\to_r\tx\n' $((T0 + 3600)) $((T0 + 3600)) > "$ST/prr-sweep/sweeps.tsv"; expect live "P5b only malformed rows" "$PF"
prep "$PF"; : > "$ST/prr-sweep/sweeps.tsv"; sweep_row "$T0" o_r2; sweep_row $((T0 + 3600)) o_r2; sweep_row $((T0 + 3600)) o_rx; expect live "P5c only o_r2 and o_rx rows" "$PF"
prep "$PF"; mkdir -p "$ST/prr-sweep/fixes.tsv"; expect live "P5d fixes.tsv is a directory" "$PF"
prep "$PF"; scratch_rm "$ST/prr-sweep/sweeps.tsv"; mkdir -p "$ST/prr-sweep/sweeps.tsv"; expect live "P5e sweeps.tsv is a directory" "$PF"

# ══ P6: the wake mirror's state ══════════════════════════════════════════════
prep "$PF"; scratch_rm "$ST/pr-snapshot"; expect live "P6a mirror missing" "$PF"
prep "$PF"; mirror $((T0 + 3650)) 0 1 $((T0 - 1000)); expect live "P6b complete = 0" "$PF"
prep "$PF"; mirror $((T0 + 3650)) 1 0 $((T0 - 1000)); expect live "P6c feed_fresh = 0" "$PF"
prep "$PF"; mirror $((T0 + 3650)) 1 1 0; expect live "P6d cov = 0" "$PF"
prep "$PF"; mirror $((T0 + 3650)) 1 1 $((F + 1)); expect live "P6e cov > fetched" "$PF"
prep "$PF"; mirror "$F" 1 1 $((T0 - 1000)); expect live "P6f read = fetched" "$PF"
prep "$PF"; mirror $((T0 + 3650)) 1 1 $((T0 - 1000)) O_R; expect live "P6g case twins o_r and O_R" "$PF"
prep "$PF"; scratch_rm "$ST/pr-snapshot/o_r"; mirror $((T0 + 3650)) 1 1 $((T0 - 1000)) O_R; expect cache "P6h mirror O_R alone" "$PF"
prep "$PF"; mirror $((T0 + 3650 - 3900)) 1 1 $((T0 - 1000)); expect live "P6i read older than W" "$PF"
# P6j: an entry fetched 3 days or more before now. Every other check is good.
reset; OLD=$((T0 - 259200)); sweep_row $((OLD - 10)); sweep_row $((T0 - 100)); mirror $((T0 - 50)) 1 1 $((OLD - 1000))
NOWV=$OLD; run api "$PF"; NOWV=$T0; expect live "P6j fetched 3 days before now" "$PF"
reset; OLD=$((T0 - 259199)); sweep_row $((OLD - 10)); sweep_row $((T0 - 100)); mirror $((T0 - 50)) 1 1 $((OLD - 1000))
NOWV=$OLD; run api "$PF"; NOWV=$T0; expect cache "P6k fetched 1 s under 3 days before now" "$PF"

# ══ P7: the trust window off ═════════════════════════════════════════════════
prep "$PF"; export PR_RECORD_LIST_MAX_AGE_S=0; expect live "P7 PR_RECORD_LIST_MAX_AGE_S=0" "$PF"

# ══ P8: the bare PR read keeps the GH_CACHE_EVENT_MAX_S bound ════════════════
prep 'repos/o/r/pulls/12'; expect live "P8a bare pulls/12" 'repos/o/r/pulls/12'
prep 'repos/o/r/pulls/12?per_page=1'; expect live "P8b bare pulls/12?per_page=1" 'repos/o/r/pulls/12?per_page=1'
prep 'repos/o/r/pulls/12'; NOWV=$((F + 200)); expect cache "P8c bare pulls/12 inside the event max" 'repos/o/r/pulls/12'

# ══ P9: a sha entry is never covered ═════════════════════════════════════════
SHA=0123456789abcdef0123456789abcdef01234567
prep "repos/o/r/commits/$SHA/status"; expect live "P9 commits/<sha>/status" "repos/o/r/commits/$SHA/status"

# ══ X: the seam writes no file, covered or not ═════════════════════════════════
reset; good
snap() { find "$ST" -printf '%p %s %T@\n' 2>/dev/null | LC_ALL=C sort; }
B4=$(snap)
X=$( . "$LIB" >/dev/null 2>&1 || exit 9; export GH_CACHE_NOW=$N
     ghc_sweep_covers "$CACHE" o__r~n-12 "$F" && printf y || printf n
     ghc_sweep_covers "$CACHE" o__r~n-12 $((T0 + 3600)) && printf y || printf n
     ghc_sweep_covers "$CACHE" _~r "$F" && printf y || printf n
     ghc_sweep_covers "$CACHE" o__r~s-0123456789ab "$F" && printf y || printf n )
[ "$X" = ynnn ] && ok || bad "X1: the seam's answers, want ynnn, got '$X'"
[ "$(snap)" = "$B4" ] && ok || bad "X2: the seam wrote or changed a file under state/"
[ ! -e "$T/jobs-calls.txt" ] && ok || bad "X3: the seam made a jobs worker call: $(cat "$T/jobs-calls.txt")"
# X4: with no wake lib (_prsw_state), the seam answers rc 1.
X=$( . "$LIB" >/dev/null 2>&1 || exit 9; export GH_CACHE_NOW=$N; unset -f _prsw_state
     ghc_sweep_covers "$CACHE" o__r~n-12 "$F" && printf y || printf n )
[ "$X" = n ] && ok || bad "X4: no _prsw_state: want n, got '$X'"
# X5: a later source of pr-snapshot.sh still gets the real prs_wake_seen.
X=$( . "$LIB" >/dev/null 2>&1 || exit 9; . "$REPO_ROOT/bin/lib/pr-snapshot.sh" >/dev/null 2>&1
     declare -f prs_wake_seen | grep -c _prsw_refresh )
[ "$X" = 1 ] && ok || bad "X5: pr-snapshot.sh sourced after gh-cache.sh keeps the real prs_wake_seen, got '$X'"

# ══ L: a repo list (tag <repo>~r) through the shim ═════════════════════════════
prep "$PL"; expect cache "L1 a list with no repo fix and no repo wake" "$PL"
prep "$PL"; fix_row $((T0 + 3600)) 99; expect live "L2a a fix for another PR of the repo" "$PL"
prep "$PL"; wake_row 99 $((F + 120)); expect live "L2b a wake for another PR of the repo" "$PL"
prep "$PL"; fix_row $((T0 + 3600)) 99 o/r2; expect cache "L2c a fix in another repo" "$PL"
prep "$PL"; printf '%s\n' $((F + 10)) > "$CACHE/.rdrop.o__r"; expect live "L3a .rdrop.o__r after the fetch" "$PL"
prep "$PL"; printf '%s\n' $((F + 10)) > "$CACHE/.rdrop._all"; expect live "L3b .rdrop._all after the fetch" "$PL"
prep "$PL"; printf '%s\n' $((F - 10)) > "$CACHE/.rdrop.o__r"; expect cache "L3c .rdrop.o__r before the fetch" "$PL"

# ══ K: the trust window knob (ghc_list_max_age) ═════════════════════════════════
KD="$T/k"; mkdir -p "$KD"
lma() { ( . "$LIB" >/dev/null 2>&1 || exit 9; ghc_list_max_age "$KD" ); }
printf '60 5 %s 300 777\n' "$T0" > "$KD/.knobs"
[ "$(GH_CACHE_NOW=$((T0 + 10)) PR_RECORD_LIST_MAX_AGE_S=1234 lma)" = 1234 ] && ok || bad "K1: env wins"
[ "$(GH_CACHE_NOW=$((T0 + 10)) lma)" = 777 ] && ok || bad "K2: a fresh 5-field .knobs gives field 5, got $(GH_CACHE_NOW=$((T0 + 10)) lma)"
[ "$(GH_CACHE_NOW=$((T0 + 60)) lma)" = 3900 ] && ok || bad "K3a: a stale .knobs gives 3900"
printf '60 5 %s 300\n' "$T0" > "$KD/.knobs"
[ "$(GH_CACHE_NOW=$((T0 + 10)) lma)" = 3900 ] && ok || bad "K3b: a 4-field .knobs gives 3900"
rm -f "$KD/.knobs"
[ "$(GH_CACHE_NOW=$((T0 + 10)) lma)" = 3900 ] && ok || bad "K3c: no .knobs gives 3900"
[ "$(GH_CACHE_NOW=$((T0 + 10)) PR_RECORD_LIST_MAX_AGE_S=abc lma)" = 3900 ] && ok || bad "K4a: a non-digit env gives 3900"
printf '60 5 %s 300 -\n' "$T0" > "$KD/.knobs"
[ "$(GH_CACHE_NOW=$((T0 + 10)) lma)" = 3900 ] && ok || bad "K4b: a non-digit field 5 gives 3900"
[ "$(GH_CACHE_NOW=$((T0 + 10)) PR_RECORD_LIST_MAX_AGE_S=0 lma)" = 0 ] && ok || bad "K4c: env 0 gives 0"
# K5: ghc_knobs resolves PR_RECORD_LIST_MAX_AGE_S through lib_env_apply pr-record
# and writes it as field 5, which ghc_list_max_age then reads.
mkdir -p "$T/k5/bin/lib" "$T/k5/c"
cat > "$T/k5/bin/lib/lane-gate.sh" <<'LG'
lib_env_apply() {
  case "$1" in
    gh-ledger) export GH_CACHE_TTL_S=61 GH_CACHE_WAKE_GRACE_S=6 GH_CACHE_EVENT_MAX_S=301 ;;
    pr-record) export PR_RECORD_LIST_MAX_AGE_S=4321 ;;
  esac
}
LG
K5=$( . "$LIB" >/dev/null 2>&1 || exit 9; export HARNESS="$T/k5" GH_CACHE_NOW=$T0
      unset GH_CACHE_TTL_S GH_CACHE_WAKE_GRACE_S GH_CACHE_EVENT_MAX_S PR_RECORD_LIST_MAX_AGE_S
      ghc_knobs "$T/k5/c"; printf '%s %s %s|' "$GHC_TTL" "$GHC_GRACE" "$GHC_EVENT_MAX"
      cat "$T/k5/c/.knobs"; printf '|'; GH_CACHE_NOW=$((T0 + 5)) ghc_list_max_age "$T/k5/c" )
[ "$K5" = "61 6 301|61 6 $T0 301 4321 -
|4321" ] && ok || bad "K5: ghc_knobs writes a 6-field .knobs (field 6 GH_CACHE_WAKE_EXPIRE, unset here, BH-9452) and ghc_list_max_age reads field 5, got '$K5'"

# ══ R: the gh-cache-sweep lane is gone ═══════════════════════════════════════════
[ ! -e "$REPO_ROOT/bin/gh-cache-sweep.sh" ] && ok || bad "R1: bin/gh-cache-sweep.sh exists"
R2=$(find "$REPO_ROOT/cron" -name '*gh-cache-sweep*' 2>/dev/null)
[ -z "$R2" ] && ok || bad "R2: a gh-cache-sweep cron fragment exists: $R2"
R3=$(find "$REPO_ROOT/catalog" \( -name 'gh-cache-sweep*' -o -name 'GH_CACHE_SWEEP*.json' -o -name '*-gh-cache-sweep.json' \) 2>/dev/null)
[ -z "$R3" ] && ok || bad "R3: a gh-cache-sweep lane, knob or state-path file exists: $R3"
# catalog/lanes.json and catalog/state-paths.json are git-ignored renders that a
# box may hold from an older build; the committed sources are what R4 checks.
R4=$(cd "$REPO_ROOT" && grep -rln --exclude=lanes.json --exclude=state-paths.json 'gh-cache-sweep\.sh' bin cron catalog 2>/dev/null | LC_ALL=C sort | tr '\n' ' ')
[ "$R4" = "bin/lib/gh-cache-sweep.sh bin/lib/gh-cache.sh " ] && ok || bad "R4: only the seam and its source line name gh-cache-sweep.sh, got '$R4'"
HUB=$(HARNESS_TEST_SANDBOX=1 "$REPO_ROOT/bin/render-cron.sh" --root "$REPO_ROOT" hub 2>"$T/rc.err"); RRC=$?
[ "$RRC" = 0 ] && [ -n "$HUB" ] && ok || bad "R5a: render-cron hub rc $RRC: $(head -3 "$T/rc.err")"
grep -qF 'gh-cache-sweep' <<<"$HUB" && bad "R5b: the hub cron render still has a gh-cache-sweep line" || ok

# ══ RT: a round trip through the real bin/prr-sweep.sh ═══════════════════════════
# The fixtures follow tests/prr-sweep.bh-9939-test.sh: a stub gh that serves
# GitHub's open list, a stub jobs worker over one JSON file. PR 12's draft
# differs, so the sweep writes one fix for 12 and one sweeps.tsv row.
RT="$T/rt"; S="$RT/h"
mkdir -p "$S/bin" "$S/env" "$S/logs" "$S/state" "$S/flags" "$RT/fakebin" "$RT/tmp" "$RT/db" "$RT/gh/o_r"
if "$REPO_ROOT/bin/lanes-build.sh" --root "$REPO_ROOT" --to "$RT/lanes.json" >/dev/null 2>&1 \
   && scratch_install_closure bin/prr-sweep.sh "$S" >/dev/null; then ok; else bad "RT0: lanes-build or the prr-sweep closure install failed"; fi
rm -f "$S/bin/lib/lane-gate.sh" "$S/bin/lib/wake-lanes.sh"
: > "$S/env/global.env"; echo local > "$S/state/box-name"
printf '#!/bin/bash\necho local\n' > "$S/bin/box-name.sh"
printf '#!/bin/bash\ncase "$1" in --projects) echo r; exit 0 ;; esac\ncase "$2" in repo) echo "o/$1" ;; *) echo - ;; esac\n' > "$S/bin/fleet-conf.sh"
printf '#!/bin/bash\nexit 0\n' > "$S/bin/lane-alert.sh"
chmod +x "$S/bin/"*.sh
cat > "$S/bin/jobs-client.sh" <<EOF
_jw_now() { date -u -d "@\$(cat "$RT/now")" '+%Y-%m-%dT%H:%M:%SZ'; }
_jw_file() { local r=\${1#*repo=}; r=\${r%%&*}; printf '%s/db/%s.json' "$RT" "\${r//\//_}"; }
_jw_save() { jq -c 'del(.out)' "\$1.new" > "\$1" && jq -c '.out' "\$1.new" && rm -f "\$1.new"; }
_jobs_req() {
  local m="\$1" p="\$2" body="\${3:-}" f n
  case "\$m \$p" in
    "GET /api/pr-records?"*number=*)
      f=\$(_jw_file "\$p"); n=\${p##*number=}; n=\${n%%&*}
      [ -r "\$f" ] || { echo '{"row":null,"age_s":null}'; return 0; }
      jq -c --arg n "\$n" '{row: (.rows[\$n] // null), age_s: 10}' "\$f" ;;
    "GET /api/pr-records?"*state=open*)
      f=\$(_jw_file "\$p")
      jq -c --argjson now "\$(cat "$RT/now")" '{rows: [.rows[] | select(.state == "open")], truncated: false, missing: null, unknown: 0,
        sync: (if .sync then {synced_at: .sync, age_s: (\$now - (.sync | fromdateiso8601)), rows: 0} else null end)}' "\$f" ;;
    "PUT /api/pr-records")
      f="$RT/db/\$(jq -r '.repo | gsub("/"; "_")' <<<"\$body").json"
      jq -c --argjson b "\$body" --arg now "\$(_jw_now)" '
        (\$b.number | tostring) as \$n | (\$b.at // \$now) as \$at
        | (.rows[\$n] // {number: \$b.number, fields_at: {}}) as \$row
        | [\$b.fields | to_entries[] | select(((\$row.fields_at[.key]) // "") <= \$at)] as \$ap
        | .rows[\$n] = (\$row + (\$ap | from_entries) + {fields_at: (\$row.fields_at + (\$ap | map({key: .key, value: \$at}) | from_entries))})
        | .out = {row: .rows[\$n], applied: [\$ap[].key], stale: ([\$b.fields | keys[]] - [\$ap[].key])}' "\$f" > "\$f.new" || return 1
      _jw_save "\$f" ;;
    "POST /api/pr-record-lists")
      f="$RT/db/\$(jq -r '.repo | gsub("/"; "_")' <<<"\$body").json"
      jq -c --argjson b "\$body" --arg now "\$(_jw_now)" '(\$b.at // \$now) as \$at | .sync = \$at | .out = {synced_at: \$at}' "\$f" > "\$f.new" || return 1
      _jw_save "\$f" ;;
    *) return 1 ;;
  esac
}
_setting_key_ok() { [[ "\${1:-}" =~ ^[a-z0-9._-]+\$ ]]; }
setting_get() { return 2; }
setting_set() { return 0; }
EOF
cat > "$RT/fakebin/gh" <<EOF
#!/bin/bash
printf '%s\n' "\$*" >> "$RT/gh-calls.txt"
A="\$*"
case "\$A" in
  "api rate_limit"*) echo '{"resources":{"core":{"remaining":5000,"limit":5000,"reset":2000000000},"graphql":{"remaining":5000,"limit":5000,"reset":2000000000}}}'; exit 0 ;;
  "api -i -X GET "*) ;;
  *) exit 1 ;;
esac
p="\$5"; sub=\${p#repos/o/r/}; sub=\${sub%%\?*}
out() { printf 'HTTP/1.1 200 OK\r\n\r\n'; cat; exit 0; }
case "\$sub" in
  pulls) case "\$A" in *"page=1"*) out < "$RT/gh/o_r/open.json" ;; *) echo '[]' | out; exit 0 ;; esac ;;
  actions/runs) echo '{"total_count":0,"workflow_runs":[]}' | out; exit 0 ;;
  commits/*/status) echo '{"state":"success","statuses":[{"context":"lead-verdict","state":"success","description":"MERGE","updated_at":"2026-11-20T00:00:00Z"}]}' | out; exit 0 ;;
esac
printf 'HTTP/1.1 404 Not Found\r\n\r\n{"message":"Not Found"}'
EOF
chmod +x "$RT/fakebin/gh"
jq -nc '
  def sha: tostring | ("0" * (40 - length)) + .;
  [range(1; 14) | {number: ., title: "PR \(.)", draft: false, state: "open", body: "",
    html_url: "https://github.com/o/r/pull/\(.)", created_at: "2026-11-19T00:00:00Z", updated_at: "2026-11-20T00:00:00Z",
    user: {login: "cromford[bot]"}, labels: [{name: "ai-build"}],
    head: {ref: "ticket/t-\(.)", sha: sha, repo: {full_name: "o/r"}}, base: {ref: "main", sha: ("b" * 40), repo: {default_branch: "main", full_name: "o/r"}}}]' > "$RT/gh/o_r/open.json"
jq -c '{sync: null, rows: (map({key: (.number | tostring), value: {number, state: "open", title, draft: 0,
    head_ref: .head.ref, head_sha: .head.sha, base_ref: .base.ref, labels: [.labels[].name], checks: {},
    statuses: {"lead-verdict": {state: "success", description: "MERGE", sha: .head.sha, at: "2026-11-20T00:00:00Z"}},
    fields_at: {}}}) | from_entries)}' "$RT/gh/o_r/open.json" > "$RT/db/o_r.json"
jq -c '(.[] | select(.number == 12) | .draft) = true' "$RT/gh/o_r/open.json" > "$RT/x" && mv "$RT/x" "$RT/gh/o_r/open.json"
RTN=$((T0 + 86400))   # the sweep clock
echo "$RTN" > "$RT/now"
( cd "$RT" && env -i PATH="$RT/fakebin:$PATH" HOME="$RT" HARNESS="$S" TMPDIR="$RT/tmp" HARNESS_TEST_SANDBOX=1 \
    LANE_REGISTRY="$RT/lanes.json" PRR_SWEEP_NOW="$RTN" bash "$S/bin/prr-sweep.sh" project r ) > "$RT/out" 2> "$RT/err"
[ "$(cat "$S/state/prr-sweep/sweeps.tsv" 2>/dev/null)" = "$RTN	o_r" ] && ok \
  || bad "RT1: the real sweep writes one sweeps.tsv row, got '$(cat "$S/state/prr-sweep/sweeps.tsv" 2>/dev/null)' / $(head -5 "$RT/err")"
[ "$(cut -f1-3 "$S/state/prr-sweep/fixes.tsv" 2>/dev/null)" = "$RTN	o/r	12" ] && ok \
  || bad "RT2: the real sweep writes one fix row for 12, got '$(cat "$S/state/prr-sweep/fixes.tsv" 2>/dev/null)'"
mkdir -p "$S/state/pr-snapshot/o_r" "$S/state/gh-cache"
printf '%s\t1\t1\t%s\n' $((RTN + 30)) $((RTN - 5000)) > "$S/state/pr-snapshot/o_r/wakes.state"
RTX=$( . "$LIB" >/dev/null 2>&1 || exit 9; export GH_CACHE_NOW=$((RTN + 60))
       ghc_sweep_covers "$S/state/gh-cache" o__r~n-12 $((RTN - 100)) && printf y || printf n
       ghc_sweep_covers "$S/state/gh-cache" o__r~n-13 $((RTN - 100)) && printf y || printf n
       ghc_sweep_covers "$S/state/gh-cache" o__r~r $((RTN - 100)) && printf y || printf n )
[ "$RTX" = nyn ] && ok || bad "RT3: from the files the real sweep wrote: n-12 live, n-13 covered, the list live; want nyn, got '$RTX'"

# ══ B1: the gh call budget of one hub hour ═══════════════════════════════════════
# 60 reads, one a minute, over 12 PR paths and 2 list paths. With the prr-sweep
# state (x): complete sweeps at B0-1800 and B0+1800, one fix for PR 5 at
# B0+1800, a mirror the pr-snapshot lanes renew each minute. Without it (y):
# the main behaviour, where the gh-cache-sweep lane is off and nothing covers.
budget() { # budget <with|without> — prints the real gh calls of the hour
  local i p B0=$((T0 + 7200))
  reset
  if [ "$1" = with ]; then sweep_row $((B0 - 1800)); sweep_row $((B0 + 1800)); fix_row $((B0 + 1800)) 5; fi
  for i in $(seq 0 59); do
    NOWV=$((B0 + i * 60))
    mirror $((NOWV - 1)) 1 1 $((B0 - 7200))
    case $((i % 14)) in
      12) p='repos/o/r/pulls?state=open' ;;
      13) p='repos/o/r/issues?state=open' ;;
      *) p="repos/o/r/pulls/$(( i % 14 + 1 ))/files" ;;
    esac
    run api "$p"
  done
  calls
}
BX=$(budget with); BY=$(budget without)
echo "budget: calls=$BX main=$BY"
[ "$BX" -le "$BY" ] && [ "$BX" -lt "$BY" ] && ok || bad "B1: the hour with the prr-sweep stamp must cost fewer gh calls than main: calls=$BX main=$BY"

[ ! -e "$T/unstubbed.txt" ] && ok || bad "Z: no unstubbed endpoint over the suite, got: $(cat "$T/unstubbed.txt")"
echo "gh-cache-prr-stamp.bh-10460: $PASS passed, $FAIL failed"
[ "$FAIL" = 0 ]
