#!/bin/bash
# tests/lane-run-inputs-ack.bh-10531-test.sh — BH-10531.8 (item 11): the hub
# apply of bin/lib/lane-run-inputs.sh acks a write-back only after every write
# of it landed, and _lri_members lists an archive through a bounded header
# stream.
#
#   A1  a copy whose target dir cannot be made (the parent is a file) leaves
#       the item unacked, applied-through unchanged, no temp file; once the
#       parent is fixed the next apply acks it
#   A2  a copy onto a directory (mv -fT refuses) leaves the item unacked
#   A3  a failed visited merge (the @row lock cannot be opened) leaves the
#       item unacked and the @row file unchanged
#   A4  the @row lock busy (flock fails) leaves the item unacked
#   A5  a failed lane-log write leaves the item unacked, logs-through unchanged
#   A6  a success acks, moves applied-through and logs-through, merges the
#       row, appends the log bytes, and leaves no temp file
#   M1  a plain 2-file snapshot from lri_publish lists, type and name
#   M2  symlink, hardlink, sparse, a 70 KiB pax header, a control char, a
#       name over LRI_ARCHIVE_NAME_MAX, members over LRI_ARCHIVE_MEMBERS_MAX=3
#       and bytes over LRI_ARCHIVE_EXPANDED_MAX=1024: rc 1, nothing printed
#   M3  a knob that is not a positive whole number falls back to its default
#   M4  lri_fetch of a snapshot over LRI_ARCHIVE_EXPANDED_MAX refuses (rc 2)
#       and extracts nothing
#
# As root, chmod does not stop a write, so A1 puts a FILE where the target's
# parent dir must be, and A2 puts a DIR where the target file goes.
#
# Every apply case runs the production entry points (lri_publish, lri_fetch,
# lri_checkpoint, lri_apply_pending) against a stubbed jobs client that keeps
# the worker's state in files under $T/srv/<project>. Each case uses its own
# project name, so no case reads another's state. 0 network calls.
#
# Run from anywhere: tests/lane-run-inputs-ack.bh-10531-test.sh (exit 0 = pass)
set -uo pipefail
# shellcheck source=tests/lib/scratch.sh
. "$(dirname "$0")/lib/scratch.sh" || exit 1
REPO=$(cd "$(dirname "$0")/.." && pwd)
LIB="${LRI_LIB:-$REPO/bin/lib/lane-run-inputs.sh}"
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); echo "  ok   $1"; }
bad() { FAIL=$((FAIL+1)); echo "  FAIL $1"; }
command -v jq >/dev/null 2>&1 && command -v flock >/dev/null 2>&1 && command -v python3 >/dev/null 2>&1 \
  || { echo "SKIP: jq, flock or python3 missing"; exit 0; }
unset REGISTRY_SOURCE HARNESS H LRI_ARCHIVE_EXPANDED_MAX LRI_ARCHIVE_MEMBERS_MAX LRI_ARCHIVE_EXT_HEADER_MAX LRI_ARCHIVE_NAME_MAX

LANE=acklane
VF=state/ack-visited.tsv
mkdir -p "$T/m"
printf '%s\n' 'state/ack/*.txt' "$VF" "@row $VF ackrow" > "$T/m/$LANE.rw"
export LRI_MANIFEST_DIR="$T/m"

# The jobs client, stubbed (the tests/lane-run-inputs-rows.bh-6884-test.sh
# shape). The worker's state for project <p> lives in $T/srv/<p>.
export JOBS_HTTP=200
_srv() { local rest="${1#/api/lane-snapshots/acklane/}"; SP="${rest%%/*}"; SUB="${rest#"$SP"}"; SUB="${SUB%%\?*}"; SD="$T/srv/$SP"; mkdir -p "$SD"; }
_jobs_req() {
  _srv "$2"
  case "$1 $SUB" in
    "GET ") [ -f "$SD/snap.json" ] || return 2
      jq -s '.[0] + {writebacks: .[1].writebacks}' "$SD/snap.json" <(cat "$SD/wblist.json" 2>/dev/null || echo '{"writebacks":[]}') ;;
    "GET /parts/"*) cat "$SD/part-${SUB#/parts/}.json" ;;
    "GET /writebacks") cat "$SD/wblist.json" 2>/dev/null || echo '{"writebacks":[]}' ;;
    "GET /writebacks/"*) [ -f "$SD/wb-${SUB#/writebacks/}.json" ] || return 2; cat "$SD/wb-${SUB#/writebacks/}.json" ;;
    "POST /commit") printf '%s' "$3" | jq '{sha, parts, applied_through, age_s: 0, truncated: false}' > "$SD/snap.json"; echo '{}' ;;
    "POST /writebacks/ack") printf '%s\n' "$3" >> "$SD/ack.log"; echo '{}' ;;
    *) return 1 ;;
  esac
}
_jobs_req_file() {
  local n
  _srv "$2"
  case "$1 $SUB" in
    "PUT /parts/"*) cp "$3" "$SD/part-${SUB#/parts/}.json"; echo '{}' ;;
    "POST /writebacks") n=$(( $(find "$SD" -maxdepth 1 -name 'posted-*.json' | wc -l) + 1 ))
      cp "$3" "$SD/posted-$n.json"; echo "{\"id\":$n}" ;;
    *) return 1 ;;
  esac
}
setting_get() { return 1; }
_jobs_box_name() { echo fixture-box; }
# L <root> <cmd...> — one call of the lib in a subshell rooted at <root>.
L() { local r="$1"; shift; ( export HARNESS="$r"; . "$LIB" || exit 99; "$@" ); }
SHA() { sha256sum "$1" 2>/dev/null | cut -d' ' -f1; }

# HUB <root> <p> — a hub root with a.txt and two visited rows.
HUB() { mkdir -p "$1/state/ack" "$1/logs"
  printf 'v1\n' > "$1/state/ack/a.txt"
  printf '%s\t1\n' other "$2" > "$1/$VF"
  printf 'hub line\n' > "$1/logs/$LANE.log"; }
# SETUP <case> — hub $T/h-<case> and project p<case>: publish, fetch onto a
# fresh machine, change a.txt, add b.txt, change the row, append to the lane
# log, checkpoint, and serve that write-back as id 1. Sets HB, P, MB.
SETUP() {
  P="p$1"; HB="$T/h-$1"; MB="$T/mach-$1"
  HUB "$HB" "$P"
  L "$HB" lri_publish "$LANE" "$P" >/dev/null || { bad "$1 setup: publish failed"; return 1; }
  mkdir -p "$MB"; L "$MB" lri_fetch "$LANE" "$P" x >/dev/null || { bad "$1 setup: fetch failed"; return 1; }
  printf 'v2-%s\n' "$1" > "$MB/state/ack/a.txt"
  printf 'new-%s\n' "$1" > "$MB/state/ack/b.txt"
  printf '%s\t2\n' "$P" >> "$MB/$VF"
  mkdir -p "$MB/logs"; printf 'machine line %s\n' "$1" >> "$MB/logs/$LANE.log"
  LANE_RUN_ID="run-$1" L "$MB" lri_checkpoint "$LANE" "$P" >/dev/null || { bad "$1 setup: checkpoint failed"; return 1; }
  cp "$T/srv/$P/posted-1.json" "$T/srv/$P/wb-1.json"
  jq -n --arg s "$(jq -r .sha "$T/srv/$P/posted-1.json")" '{writebacks:[{id:1, sha:$s}]}' > "$T/srv/$P/wblist.json"
}
# APPLY — APPLIED is the output, ARC the rc.
APPLY() { APPLIED=$(L "$HB" lri_apply_pending "$LANE" "$P" 2>/dev/null); ARC=$?; }
ST() { printf '%s/state/lane-run-inputs/%s/%s' "$HB" "$LANE" "$P"; }
# UNACKED <case> — rc 1, no ack request, no applied-through, no temp file.
UNACKED() {
  [ "$ARC" = 1 ] && ok "$1 rc 1 ($APPLIED)" || bad "$1 rc=$ARC ($APPLIED)"
  [ ! -s "$T/srv/$P/ack.log" ] && ok "$1 no ack was sent" || bad "$1 acked: $(cat "$T/srv/$P/ack.log")"
  [ ! -e "$(ST)/applied-through" ] && ok "$1 applied-through unchanged (absent)" || bad "$1 applied-through: $(cat "$(ST)/applied-through")"
  TMPS=$(find "$HB" -name '*.tmp*' 2>/dev/null)
  [ -z "$TMPS" ] && ok "$1 no temp file left" || bad "$1 temp files: $TMPS"
}

# ============================================================================
echo "A1: the target's parent dir cannot be made"
SETUP a1
scratch_rm "$HB/state/ack"; printf 'not a dir\n' > "$HB/state/ack"
APPLY; UNACKED A1
rm -f "$HB/state/ack"; mkdir -p "$HB/state/ack"
APPLY
[ "$ARC" = 0 ] && [ "$(jq -c .through "$T/srv/$P/ack.log" 2>/dev/null)" = 1 ] && ok "A1 the next apply acks it ($APPLIED)" \
  || bad "A1 retry rc=$ARC ($APPLIED) ack=$(cat "$T/srv/$P/ack.log" 2>&1)"
[ "$(cat "$HB/state/ack/b.txt" 2>/dev/null)" = new-a1 ] && ok "A1 the retry wrote b.txt" || bad "A1 b.txt: $(cat "$HB/state/ack/b.txt" 2>&1)"

# ============================================================================
echo "A2: a copy onto a directory"
SETUP a2
mkdir -p "$HB/state/ack/b.txt"
APPLY; UNACKED A2
[ -z "$(ls -A "$HB/state/ack/b.txt")" ] && ok "A2 nothing was copied into the dir" || bad "A2 dir holds: $(ls -A "$HB/state/ack/b.txt")"

# ============================================================================
echo "A3: the visited merge fails (lock cannot be opened)"
SETUP a3
mkdir -p "$HB/locks/ackrow.lock"
B3=$(SHA "$HB/$VF")
APPLY; UNACKED A3
[ "$(SHA "$HB/$VF")" = "$B3" ] && ok "A3 the @row file is unchanged" || bad "A3 @row file: $(cat "$HB/$VF")"

# ============================================================================
echo "A4: the @row lock is busy"
SETUP a4
mkdir -p "$HB/locks"
exec 7>"$HB/locks/ackrow.lock"
flock 7
B4=$(SHA "$HB/$VF")
APPLY
exec 7>&-
UNACKED A4
[ "$(SHA "$HB/$VF")" = "$B4" ] && ok "A4 the @row file is unchanged" || bad "A4 @row file: $(cat "$HB/$VF")"

# ============================================================================
echo "A5: the lane-log write fails"
SETUP a5
rm -f "$HB/logs/$LANE.log"; mkdir -p "$HB/logs/$LANE.log"
APPLY; UNACKED A5
[ ! -e "$(ST)/logs-through" ] && ok "A5 logs-through unchanged (absent)" || bad "A5 logs-through: $(cat "$(ST)/logs-through")"

# ============================================================================
echo "A6: a success acks after every write"
SETUP a6
APPLY
[ "$ARC" = 0 ] && [ "$APPLIED" = "applied=1 conflicts=0 rejected=0" ] && ok "A6 $APPLIED" || bad "A6 rc=$ARC ($APPLIED)"
[ "$(jq -c .through "$T/srv/$P/ack.log" 2>/dev/null)" = 1 ] && ok "A6 acked through 1" || bad "A6 ack: $(cat "$T/srv/$P/ack.log" 2>&1)"
[ "$(cat "$(ST)/applied-through" 2>/dev/null)" = 1 ] && ok "A6 applied-through 1" || bad "A6 applied-through: $(cat "$(ST)/applied-through" 2>&1)"
[ "$(cat "$(ST)/logs-through" 2>/dev/null)" = 1 ] && ok "A6 logs-through 1" || bad "A6 logs-through: $(cat "$(ST)/logs-through" 2>&1)"
[ "$(cat "$HB/state/ack/a.txt")" = v2-a6 ] && [ "$(cat "$HB/state/ack/b.txt")" = new-a6 ] && ok "A6 a.txt and b.txt written" \
  || bad "A6 files: $(cat "$HB/state/ack/a.txt" "$HB/state/ack/b.txt" 2>&1)"
[ "$(cat "$HB/$VF")" = $'other\t1\npa6\t2' ] && ok "A6 the row merged, the other row kept" || bad "A6 rows: $(cat "$HB/$VF")"
[ "$(cat "$HB/logs/$LANE.log")" = $'hub line\nmachine line a6' ] && ok "A6 the log bytes appended once" || bad "A6 log: $(cat "$HB/logs/$LANE.log")"
TMPS=$(find "$HB" -name '*.tmp*' 2>/dev/null)
[ -z "$TMPS" ] && ok "A6 no temp file left" || bad "A6 temp files: $TMPS"

# ============================================================================
echo "M1: a plain 2-file snapshot lists"
SNAP() { local n; : > "$2"; for ((n = 0; n < $(jq -r .parts "$T/srv/$1/snap.json"); n++)); do jq -j .b64 "$T/srv/$1/part-$n.json" | base64 -d >> "$2"; done; }
SNAP pa6 "$T/m1.tgz"
GOT=$(L "$T/none" _lri_members "$T/m1.tgz"); rc=$?
[ "$rc" = 0 ] && [ "$GOT" = $'-\tstate/ack-visited.tsv\n-\tstate/ack/a.txt' ] && ok "M1 rc 0, the 2 members" || bad "M1 rc=$rc: $GOT"

# ============================================================================
echo "M2: refused archives"
# MREF <case> <archive> [VAR=value...] — rc 1 and nothing printed.
MREF() { local c="$1" a="$2" out rc; shift 2
  out=$(env "$@" bash -c '. "$1" || exit 99; _lri_members "$2"' _ "$LIB" "$a" 2>/dev/null); rc=$?
  [ "$rc" = 1 ] && [ -z "$out" ] && ok "M2 $c: rc 1, nothing listed" || bad "M2 $c: rc=$rc out=$out"; }
S="$T/src"; mkdir -p "$S"
printf 'x\n' > "$S/f1"; printf 'y\n' > "$S/f2"; printf 'z\n' > "$S/f3"; printf 'w\n' > "$S/f4"
ln -s f1 "$S/sym"; ln "$S/f1" "$S/hard"
truncate -s 1M "$S/sparse"; printf 'end' >> "$S/sparse"
head -c 2000 /dev/zero | tr '\0' 'a' > "$S/big"
tar -C "$S" --format=gnu -czf "$T/sym.tgz" f1 sym
tar -C "$S" --format=gnu -czf "$T/hard.tgz" f1 hard
tar -C "$S" --format=gnu -S -czf "$T/sparse.tgz" sparse
tar -C "$S" --format=pax --pax-option="comment=$(head -c 71680 /dev/zero | tr '\0' 'c')" -czf "$T/pax.tgz" f1
tar -C "$S" --format=gnu -czf "$T/four.tgz" f1 f2 f3 f4
tar -C "$S" --format=gnu -czf "$T/big.tgz" big f1
printf 'q\n' > "$S/bad"$'\001'"name"
tar -C "$S" --format=gnu -czf "$T/ctl.tgz" "bad"$'\001'"name"
[ "$(tar -tvzf "$T/sym.tgz" | cut -c1 | tr -d '\n')" = -l ] || bad "M2 fixture: sym.tgz has no symlink member"
[ "$(tar -tvzf "$T/hard.tgz" | cut -c1 | tr -d '\n')" = -h ] || bad "M2 fixture: hard.tgz has no hardlink member"
# tar -tv shows a GNU sparse member as `-`: read the raw type byte (156).
[ "$(gzip -dc "$T/sparse.tgz" | head -c 157 | tail -c 1)" = S ] || bad "M2 fixture: sparse.tgz has no sparse member"
MREF symlink "$T/sym.tgz"
MREF hardlink "$T/hard.tgz"
MREF sparse "$T/sparse.tgz"
# A pax sparse file is a type 0 member with GNU.sparse.* keys; a linkpath key
# in a global (g) header binds every later member. Both refuse; a global
# header with only a comment still lists.
tar -C "$S" --format=pax -S -czf "$T/pax-sparse.tgz" sparse
tar -C "$S" --format=pax --pax-option="linkpath=f2" -czf "$T/pax-glink.tgz" f1
tar -C "$S" --format=pax --pax-option="linkpath:=f2" -czf "$T/pax-xlink.tgz" f1
tar -C "$S" --format=pax --pax-option="comment=hi" -czf "$T/pax-gcomment.tgz" f1
[ "$(gzip -dc "$T/pax-glink.tgz" | head -c 157 | tail -c 1)" = g ] || bad "M2 fixture: pax-glink.tgz has no global header"
MREF "pax GNU.sparse keys" "$T/pax-sparse.tgz"
MREF "pax global linkpath" "$T/pax-glink.tgz"
MREF "pax member linkpath" "$T/pax-xlink.tgz"
OUT=$(bash -c '. "$1" || exit 99; _lri_members "$2"' _ "$LIB" "$T/pax-gcomment.tgz"); rc=$?
[ "$rc" = 0 ] && [ "$OUT" = $'-\tf1' ] && ok "M2 a global comment header lists" || bad "M2 global comment: rc=$rc $OUT"
MREF "70 KiB pax header" "$T/pax.tgz"
MREF "control char" "$T/ctl.tgz"
MREF "members over 3" "$T/four.tgz" LRI_ARCHIVE_MEMBERS_MAX=3
MREF "expanded over 1024" "$T/big.tgz" LRI_ARCHIVE_EXPANDED_MAX=1024
MREF "name over 1" "$T/four.tgz" LRI_ARCHIVE_NAME_MAX=1
MREF "not gzip" "$S/f1"
OUT=$(env LRI_ARCHIVE_MEMBERS_MAX=4 bash -c '. "$1" || exit 99; _lri_members "$2"' _ "$LIB" "$T/four.tgz"); rc=$?
[ "$rc" = 0 ] && [ "$(printf '%s\n' "$OUT" | wc -l)" = 4 ] && ok "M2 4 members at LRI_ARCHIVE_MEMBERS_MAX=4 list" || bad "M2 at cap: rc=$rc $OUT"
OUT=$(env LRI_ARCHIVE_EXT_HEADER_MAX=131072 bash -c '. "$1" || exit 99; _lri_members "$2"' _ "$LIB" "$T/pax.tgz"); rc=$?
[ "$rc" = 0 ] && [ "$OUT" = $'-\tf1' ] && ok "M2 the pax archive lists at LRI_ARCHIVE_EXT_HEADER_MAX=131072" || bad "M2 pax at raised cap: rc=$rc $OUT"

# ============================================================================
echo "M3: a bad knob value falls back"
for v in 0 abc -5; do
  OUT=$(env LRI_ARCHIVE_MEMBERS_MAX="$v" LRI_ARCHIVE_EXPANDED_MAX="$v" bash -c '. "$1" || exit 99; _lri_members "$2"' _ "$LIB" "$T/four.tgz"); rc=$?
  [ "$rc" = 0 ] && [ "$(printf '%s\n' "$OUT" | wc -l)" = 4 ] && ok "M3 '$v' falls back, 4 members list" || bad "M3 '$v': rc=$rc $OUT"
done

# ============================================================================
echo "M4: lri_fetch refuses a snapshot over LRI_ARCHIVE_EXPANDED_MAX"
P=pm4; HB="$T/h-m4"; HUB "$HB" "$P"
head -c 2000 /dev/zero | tr '\0' 'a' > "$HB/state/ack/a.txt"
L "$HB" lri_publish "$LANE" "$P" >/dev/null || bad "M4 publish failed"
mkdir -p "$T/mach-m4"
(export LRI_ARCHIVE_EXPANDED_MAX=1024; L "$T/mach-m4" lri_fetch "$LANE" "$P" x >/dev/null 2>&1); rc=$?
[ "$rc" = 2 ] && ok "M4 lri_fetch rc 2" || bad "M4 lri_fetch rc=$rc"
[ ! -e "$T/mach-m4/state/ack/a.txt" ] && [ ! -e "$T/mach-m4/$VF" ] && ok "M4 nothing extracted" || bad "M4 extracted: $(find "$T/mach-m4/state" -type f 2>&1)"
mkdir -p "$T/mach-m4b"
L "$T/mach-m4b" lri_fetch "$LANE" "$P" x >/dev/null 2>&1; rc=$?
[ "$rc" = 0 ] && [ "$(SHA "$T/mach-m4b/state/ack/a.txt")" = "$(SHA "$HB/state/ack/a.txt")" ] && ok "M4 under the default cap it fetches" || bad "M4 default fetch rc=$rc"

echo
echo "lane-run-inputs-ack: $PASS passed, $FAIL failed"
[ "$FAIL" = 0 ] || exit 1
exit 0
