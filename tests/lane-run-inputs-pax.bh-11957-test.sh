#!/bin/bash
# tests/lane-run-inputs-pax.bh-11957-test.sh — BH-11957 (F34): a lane snapshot
# never writes a file outside the lane's allow-list.
#
# The finding: one `x` header with path=flags/x, a second `x` header with only
# an mtime, then a regular member named bin/project-lane-run.sh. The validator
# read the name flags/x, tar wrote bin/project-lane-run.sh.
#
#   P  must pass: one x header with path, a GNU L name, plain ustar; the mtimes
#      of a file and of a record dir are kept; a write-back lands
#   N  must not pass, lri_fetch rc 2, the script and the old overlay unchanged:
#      two x, two L, symlink, hard link, `../`
#   W  the staged tree is walked too: with the header parser fooled (a stub that
#      lists an accepted name) the same archives are still refused
#   B  sibling: a write-back archive, on the machine (lri_fetch) and on the hub
#      (lri_apply_pending)
#
# Driven through lri_fetch and lri_apply_pending; the jobs client is a function
# stub, 0 network calls.
# Run from anywhere: bash tests/lane-run-inputs-pax.bh-11957-test.sh
set -uo pipefail
# shellcheck source=tests/lib/scratch.sh
. "$(dirname "$0")/lib/scratch.sh" || exit 1
REPO=$(cd "$(dirname "$0")/.." && pwd)
LIB="$REPO/bin/lib/lane-run-inputs.sh"
export LRI_MANIFEST_DIR="$REPO/catalog/lane-run-inputs.d"
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); echo "  ok   $1"; }
bad() { FAIL=$((FAIL+1)); echo "  FAIL $1"; }
for c in jq python3 flock; do command -v "$c" >/dev/null || { echo "FAIL: $c missing"; exit 1; }; done
mkdir -p "$T/fakebin"
printf '#!/bin/bash\necho "$*" >> "%s/curl-called"; exit 1\n' "$T" > "$T/fakebin/curl"; chmod +x "$T/fakebin/curl"
export PATH="$T/fakebin:$PATH"
LANE=blocked-resolver; P=demo

# TAR <out.tgz> <op...> — a raw archive, header by header. Ops:
#   x:<k>=<v>  a pax header   L:<name>  a GNU long name   d:<name>  a directory
#   f:<name>:<text>  a file   s:<name>:<target>  a symlink   h:<name>:<target>
# Every member has mtime 1000000000.
cat > "$T/mk.py" <<'PY'
import gzip, sys
def hdr(name, typ, size, link=b"", mtime=1000000000):
    h = bytearray(512)
    h[0:len(name)] = name
    h[100:108] = b"0000755\0" if typ in b"5" else b"0000644\0"
    h[108:116] = h[116:124] = b"0000000\0"
    h[124:136] = b"%011o\0" % size
    h[136:148] = b"%011o\0" % mtime
    h[148:156] = b" " * 8
    h[156:157] = typ
    h[157:157 + len(link)] = link
    h[257:265] = b"ustar\00000"
    h[148:156] = b"%06o\0 " % sum(h)
    return bytes(h)
def pad(b):
    return b + b"\0" * (-len(b) % 512)
out = b""
for op in sys.argv[2:]:
    k, _, r = op.encode().partition(b":")
    a, _, b = r.partition(b":")
    if k == b"x":
        n = len(r) + 3
        while len(b"%d %s\n" % (n, r)) != n:
            n += 1
        d = b"%d %s\n" % (n, r)
        out += hdr(b"PaxHeaders/x", b"x", len(d)) + pad(d)
    elif k == b"L":
        d = r + b"\0"
        out += hdr(b"././@LongLink", b"L", len(d)) + pad(d)
    elif k == b"d":
        out += hdr(a, b"5", 0)
    elif k == b"f":
        d = b.replace(b"\\n", b"\n").replace(b"\\t", b"\t")
        out += hdr(a, b"0", len(d)) + pad(d)
    elif k == b"s":
        out += hdr(a, b"2", 0, b)
    elif k == b"h":
        out += hdr(a, b"1", 0, b)
with gzip.open(sys.argv[1], "wb") as f:
    f.write(out + b"\0" * 1024)
PY
TAR() { python3 -I "$T/mk.py" "$@" || { echo "FAIL: fixture $1"; exit 1; }; }
SHA() { sha256sum "$1" | cut -d' ' -f1; }

# The jobs client. $T/srv/snap.json, part.json and wb-<id>.json answer the GETs.
S="$T/srv"; mkdir -p "$S"
export JOBS_HTTP=200
_jobs_req() {
  case "$1 $2" in
    "GET "*/parts/*)      cat "$S/part.json" ;;
    "GET "*/writebacks/*) cat "$S/wb-${2##*/}.json" ;;
    "GET "*/writebacks)   cat "$S/wblist.json" ;;
    "GET "*)              cat "$S/snap.json" ;;
    "POST "*/ack)         printf '%s\n' "$3" >> "$S/ack"; echo '{}' ;;
    *) echo "unexpected: $1 $2" >> "$T/unexpected"; return 1 ;;
  esac
}
_jobs_req_file() { echo "unexpected: $1 $2" >> "$T/unexpected"; return 1; }
setting_get() { return 1; }
_jobs_box_name() { echo fixture-box; }
# SERVE <snap.tgz> [wb.tgz] — what the jobs API answers.
SERVE() {
  local wb='[]'
  if [ -n "${2:-}" ]; then
    jq -n --rawfile b <(base64 -w0 "$2") '{b64:$b}' > "$S/wb-1.json"
    wb=$(jq -nc --arg s "$(SHA "$2")" '[{id:1, sha:$s}]')
  fi
  jq -n --argjson w "$wb" '{writebacks:$w}' > "$S/wblist.json"
  jq -n --rawfile b <(base64 -w0 "$1") '{b64:$b}' > "$S/part.json"
  jq -n --arg s "$(SHA "$1")" --argjson w "$wb" \
    '{sha:$s, age_s:1, parts:1, truncated:false, applied_through:0, writebacks:$w}' > "$S/snap.json"
}
# L <root> <cmd...> — one call of the lib rooted at <root>. FOOL=<list> makes
# the header parser answer that list for the archives FOOL_FOR matches: the walk
# alone must then refuse.
L() { local r="$1"; shift; (
  export HARNESS="$r"; . "$LIB" || exit 99
  if [ -n "${FOOL:-}" ]; then
    eval "_real$(declare -f _lri_members)"
    # shellcheck disable=SC2254
    _lri_members() { case "$1" in $FOOL_FOR) printf '%b\n' "$FOOL" ;; *) _real_lri_members "$1" ;; esac; }
  fi
  "$@" ); }

# MACH <root> — a lane machine that already holds one overlay (flags/old).
TAR "$T/old.tgz" f:flags/old:old
MACH() {
  mkdir -p "$1/bin"; echo original > "$1/bin/project-lane-run.sh"
  SERVE "$T/old.tgz"
  FOOL="" L "$1" lri_fetch "$LANE" "$P" x > /dev/null 2>"$T/err" || { echo "FAIL: setup fetch: $(cat "$T/err")"; exit 1; }
  [ "$(cat "$1/flags/old")" = old ] || { echo "FAIL: setup overlay"; exit 1; }
}
# REFUSED <case> <snap.tgz> [wb.tgz] — rc 2, script and old overlay unchanged.
N=0
REFUSED() {
  local c="$1" r out rc before; shift
  N=$((N+1)); r="$T/m$N"; MACH "$r"
  before=$(cd "$r" && find . -path ./state/lane-run-inputs/$LANE/$P/dl -prune -o -type f -print0 | sort -z | xargs -0 sha256sum)
  SERVE "$@"
  out=$(L "$r" lri_fetch "$LANE" "$P" x 2>&1); rc=$?
  [ "$rc" = 2 ] && ok "$c: rc 2 ($out)" || bad "$c: rc=$rc ($out)"
  [ "$(cat "$r/bin/project-lane-run.sh")" = original ] && ok "$c: bin/project-lane-run.sh unchanged" \
    || bad "$c: bin/project-lane-run.sh is now: $(cat "$r/bin/project-lane-run.sh")"
  [ "$(cd "$r" && find . -path ./state/lane-run-inputs/$LANE/$P/dl -prune -o -type f -print0 | sort -z | xargs -0 sha256sum)" = "$before" ] \
    && ok "$c: the old overlay and its manifest are unchanged" || bad "$c: the tree changed: $(cd "$r" && find . -type f)"
}

echo "P: archives that must pass"
TAR "$T/good.tgz" d:builds/demo-BH-1-a/ f:builds/demo-BH-1-a/RESULT:ustar \
  x:path=flags/pax f:zz:pax L:flags/gnu f:yy:gnu f:flags/plain:plain
M="$T/pm"; MACH "$M"; SERVE "$T/good.tgz"
OUT=$(L "$M" lri_fetch "$LANE" "$P" x 2>&1); rc=$?
[ "$rc" = 0 ] && ok "P rc 0 ($OUT)" || bad "P rc=$rc ($OUT)"
for f in builds/demo-BH-1-a/RESULT=ustar flags/pax=pax flags/gnu=gnu flags/plain=plain; do
  [ "$(cat "$M/${f%=*}" 2>&1)" = "${f#*=}" ] && ok "P ${f%=*}" || bad "P ${f%=*}: $(cat "$M/${f%=*}" 2>&1)"
done
[ ! -e "$M/zz" ] && [ ! -e "$M/yy" ] && ok "P no file under the ustar name" || bad "P ustar name written"
[ ! -e "$M/flags/old" ] && ok "P the previous overlay is gone" || bad "P flags/old stays"
for f in builds/demo-BH-1-a/RESULT builds/demo-BH-1-a; do
  [ "$(stat -c %Y "$M/$f")" = 1000000000 ] && ok "P mtime of $f kept" || bad "P mtime of $f: $(stat -c %Y "$M/$f")"
done
# A write-back: one changed rw file, one deletion.
WBF=state/blocked-resolver/demo/a.json; WBG=state/build-notes/demo/BH-1.md
BASE=".lri/base.tsv:$WBF\\t-\\n"
TAR "$T/wb-good.tgz" "f:$WBF:machine" "f:$BASE" f:.lri/deletions:
SERVE "$T/good.tgz" "$T/wb-good.tgz"
OUT=$(L "$M" lri_fetch "$LANE" "$P" x 2>&1); rc=$?
[ "$rc" = 0 ] && [ "$(cat "$M/$WBF" 2>&1)" = machine ] && ok "P a write-back lands ($OUT)" || bad "P write-back rc=$rc ($OUT)"
[ ! -e "$M/.lri" ] && ok "P no .lri in the root" || bad "P .lri copied to the root"
# The manifest names what each member was written as (a pax or GNU name ends at
# its own member), so the next fetch removes every file of this one.
SERVE "$T/old.tgz"
OUT=$(L "$M" lri_fetch "$LANE" "$P" x 2>&1); rc=$?
LEFT=$(cd "$M" && find flags builds "$WBF" -type f 2>/dev/null | sort | tr '\n' ' ')
[ "$rc" = 0 ] && [ "$LEFT" = "flags/old " ] && ok "P the next fetch leaves only its own files" || bad "P next fetch rc=$rc, left: $LEFT($OUT)"

echo "N: archives that must not pass"
EVIL=f:bin/project-lane-run.sh:evil
TAR "$T/xx.tgz" x:path=flags/x x:mtime=1 "$EVIL"
TAR "$T/ll.tgz" L:flags/a L:flags/b f:zz:evil
TAR "$T/sym.tgz" f:flags/a:a s:flags/x:../bin/project-lane-run.sh
TAR "$T/hard.tgz" f:flags/a:a h:flags/x:flags/a
TAR "$T/dots.tgz" f:flags/../bin/project-lane-run.sh:evil
TAR "$T/out.tgz" f:flags/a:a "$EVIL"
[ "$(tar -tzf "$T/xx.tgz" 2>/dev/null)" = bin/project-lane-run.sh ] && ok "N fixture: tar reads the finding's archive as bin/project-lane-run.sh" \
  || bad "N fixture: tar lists $(tar -tzf "$T/xx.tgz" 2>&1)"
for c in xx ll sym hard dots out; do REFUSED "N $c" "$T/$c.tgz"; done

echo "W: the staged tree is walked, whatever the header parser says"
FOOL='-\tflags/x'; FOOL_FOR='*/snap.tgz'
for c in xx sym hard out; do REFUSED "W $c" "$T/$c.tgz"; done
FOOL=""

echo "B: sibling, a write-back archive"
TAR "$T/wb-ll.tgz" L:$WBF L:$WBG f:zz:evil "f:$BASE" f:.lri/deletions:
TAR "$T/wb-xx.tgz" x:path=$WBF x:mtime=1 "$EVIL" "f:$BASE" f:.lri/deletions:
REFUSED "B two L" "$T/good.tgz" "$T/wb-ll.tgz"
REFUSED "B two x" "$T/good.tgz" "$T/wb-xx.tgz"
# HUB <case> <wb.tgz> — the hub refuses the same archive and writes nothing.
HUB() {
  local h="$T/hub$((N+=1))" out; mkdir -p "$h/bin" "$h/state"; echo original > "$h/bin/project-lane-run.sh"
  SERVE "$T/good.tgz" "$2"; rm -f "$S/ack"
  out=$(L "$h" lri_apply_pending "$LANE" "$P" 2>&1)
  [ "$out" = "applied=0 conflicts=0 rejected=1" ] && ok "$1: hub $out" || bad "$1: hub $out"
  [ "$(cat "$h/bin/project-lane-run.sh")" = original ] && [ ! -e "$h/$WBF" ] && ok "$1: hub tree unchanged" || bad "$1: hub tree changed"
}
HUB "B two L" "$T/wb-ll.tgz"
FOOL_FOR='*/wb*.tgz'
FOOL="-\\tstate/blocked-resolver/demo/a.json\\n-\\t.lri/base.tsv\\n-\\t.lri/deletions"
REFUSED "B walk" "$T/good.tgz" "$T/wb-xx.tgz"
HUB "B walk" "$T/wb-xx.tgz"
FOOL=""

[ ! -e "$T/curl-called" ] && ok "0 network calls" || bad "curl was called: $(cat "$T/curl-called")"
[ ! -e "$T/unexpected" ] && ok "no unexpected request" || bad "$(cat "$T/unexpected")"
echo "lane-run-inputs-pax.bh-11957: $PASS passed, $FAIL failed"
[ "$FAIL" = 0 ]
