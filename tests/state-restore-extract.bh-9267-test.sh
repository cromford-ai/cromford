#!/bin/bash
# tests/state-restore-extract.bh-9267-test.sh — the hash proof and the bounded,
# no-follow extractor of bin/state-restore.sh (BH-9267).
#
# WHY. bin/state-restore.sh restored a snapshot with no stored sha256 ("sha256
# unverified", rc 0) and extracted it with plain `tar`: no bound on bytes,
# entries or path length, and a symlink to /etc landed in the tree that
# restore-merge then reads. An outside audit proposed an extractor that refuses
# every symlink, forces 0700 and drops owners; the orchestrator checkout tracks
# three relative symlinks (bin/lib/*/module-map.sh), so that version fails
# every restore and every standby refresh. This suite pins both halves: the
# hostile shapes are refused, and the real tree's shapes come back intact.
#
# What is proved here:
#   H1-H4  no stored sha256, a failed head-object, a malformed stored sha256
#          and a tampered object are each REFUSED (rc 1) before extraction:
#          no tree/, no SUMMARY, live unchanged;
#   X1-X20 bin/restore-archive.py called directly on archives built with
#          Python tarfile (GNU tar strips `..` and `/`, so it cannot make the
#          hostile ones): the shapes a real tree holds pass, the escapes and
#          the over-bound archives are refused, nothing lands outside --dest;
#   E1     the REAL uploader over a copy of this checkout's tracked files, then
#          the REAL restore: the three module-map.sh links resolve inside the
#          tree, every file and dir has its source mode, every file its
#          sha256, a fixture mtime is kept, env/ comes back, and as root an
#          owner 4242:4242 comes back;
#   E2-E5  hostile objects with a CORRECT sha256 are refused by the extractor
#          through the real script, with --apply: no tree/, no SUMMARY, live
#          unchanged, nothing written outside the staging dir;
#   E6     a scratch bin/ with no lib/lane-gate.sh and no registry restores
#          with the code fallbacks;
#   K1     STATE_RESTORE_MAX_FILES=3 is honoured and the refusal names it;
#   S1     --apply --standby of a real object with symlinks: rc 0, watermark
#          rc 0, report ok:true (failover eligibility);
#   S2     --standby of a hostile object: rc 1, report ok:false, <ts>.failed
#          kept, live unchanged.
# Run from anywhere: tests/state-restore-extract.bh-9267-test.sh (exit 0 = pass)
set -uo pipefail
# shellcheck source=tests/lib/scratch.sh
. "$(dirname "$0")/lib/scratch.sh" || exit 1
DIR=$(cd "$(dirname "$0")/.." && pwd)
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); }
bad() { FAIL=$((FAIL+1)); echo "FAIL: $1"; }

NOW=1789514400            # 2026-09-15T23:20:00Z, the frozen clock
TSNOW=20260915T232000Z
WDSECRET=wdsecret-fixture-9267
XA="$DIR/bin/restore-archive.py"

mkdir -p "$T/fakebin"
: > "$T/curl.log"

# ── the tools: real when the box has them, stand-ins when it does not ────────
# Copied in the style of tests/state-restore.bh-449-test.sh (not sourced).
AGE_MODE=real
for c in age age-keygen zstd; do command -v "$c" >/dev/null 2>&1 || AGE_MODE=stand-in; done
if [ "$AGE_MODE" = stand-in ] && [ "${AGE_REQUIRED:-0}" = 1 ]; then
  bad "AGE_REQUIRED=1 but one of age, age-keygen, zstd is missing"
  echo "state-restore-extract: $PASS passed, $FAIL failed"; exit 1
fi
if ! command -v age >/dev/null 2>&1; then
  cat > "$T/fakebin/age" <<'SH'
#!/bin/bash
# age stand-in: base64 in place of the cipher; -d checks the identity.
if [ "${1:-}" = "-d" ]; then
  shift; ID=""; FILE=""
  while [ $# -gt 0 ]; do
    case "$1" in -i) ID="${2:-}"; shift 2 ;; -*) shift ;; *) FILE="$1"; shift ;; esac
  done
  if [ -n "$ID" ] && ! grep -qx 'stand-in-key-material-not-a-real-identity' "$ID" 2>/dev/null; then
    echo "age: no identity matched any of the recipients" >&2; exit 1
  fi
  if [ -n "$FILE" ]; then exec base64 -d -- "$FILE"; fi
  exec base64 -d
fi
exec base64
SH
fi
if ! command -v age-keygen >/dev/null 2>&1; then
  cat > "$T/fakebin/age-keygen" <<'SH'
#!/bin/bash
OUT=""
while [ $# -gt 0 ]; do case "$1" in -o) OUT="${2:-}"; shift 2 ;; *) shift ;; esac; done
[ -n "$OUT" ] && printf 'stand-in-key-material-not-a-real-identity\n' > "$OUT"
printf 'Public key: age1standin-recipient-not-a-real-key\n' >&2
SH
fi
if ! command -v zstd >/dev/null 2>&1; then
  # tar -I zstd and `zstd -d -c` both read stdin and write stdout; cat is both.
  printf '#!/bin/bash\nexec cat\n' > "$T/fakebin/zstd"
fi
printf '#!/bin/bash\necho "(none)"\n' > "$T/fakebin/crontab"
printf '#!/bin/bash\nexit 1\n' > "$T/fakebin/git"
# curl stand-in: argv to curl.log, the --data body to curl.body (last wins).
cat > "$T/fakebin/curl" <<SH
#!/bin/bash
printf '%s\n' "\$@" >> "$T/curl.log"; echo >> "$T/curl.log"
while [ \$# -gt 0 ]; do
  case "\$1" in --data) printf '%s\n' "\${2:-}" > "$T/curl.body"; shift 2 ;; *) shift ;; esac
done
exit 0
SH
# The fake S3: put-object, head-object, list-objects-v2, get-object over a
# directory tree. $S3ROOT/fail-head makes head-object fail like the real CLI.
cat > "$T/fakebin/aws" <<SH
#!/bin/bash
S3ROOT="$T/s3"; S3META="$T/s3meta"
mkdir -p "\$S3ROOT" "\$S3META"
printf '%s\n' "\$*" >> "\$S3ROOT/calls.log"
VERB=""
if [ "\${1:-}" = s3api ]; then VERB="\${2:-}"; shift 2; fi
BUCKET=""; KEY=""; BODY=""; PREFIX=""; META=""; OUTFILE=""
while [ \$# -gt 0 ]; do
  case "\$1" in
    --bucket) BUCKET="\$2"; shift 2 ;;
    --key) KEY="\$2"; shift 2 ;;
    --body) BODY="\$2"; shift 2 ;;
    --prefix) PREFIX="\$2"; shift 2 ;;
    --metadata) META="\$2"; shift 2 ;;
    --endpoint-url|--output|--region|--continuation-token) shift 2 ;;
    --*) shift ;;
    *) OUTFILE="\$1"; shift ;;
  esac
done
case "\$VERB" in
  put-object)
    mkdir -p "\$(dirname "\$S3ROOT/\$BUCKET/\$KEY")" "\$(dirname "\$S3META/\$BUCKET/\$KEY")"
    cp "\$BODY" "\$S3ROOT/\$BUCKET/\$KEY" || exit 253
    printf '%s\n' "\${META#sha256=}" > "\$S3META/\$BUCKET/\$KEY"
    printf '{"ETag":"stub"}\n' ;;
  head-object)
    [ -f "\$S3ROOT/fail-head" ] && exit 254
    [ -f "\$S3ROOT/\$BUCKET/\$KEY" ] || exit 254
    jq -n -c --argjson n "\$(stat -c%s "\$S3ROOT/\$BUCKET/\$KEY")" \
      --rawfile s "\$S3META/\$BUCKET/\$KEY" '{ContentLength: \$n, Metadata: {sha256: (\$s | rtrimstr("\n"))}}' ;;
  list-objects-v2)
    [ -d "\$S3ROOT/\$BUCKET" ] || { printf '{"Contents":[]}\n'; exit 0; }
    find "\$S3ROOT/\$BUCKET" -type f -printf '%s\t%P\n' \
      | awk -F'\t' -v p="\$PREFIX" 'index(\$2, p) == 1' | LC_ALL=C sort -k2 \
      | jq -R -n -c '{Contents: [inputs | split("\t") | {Key: .[1], Size: (.[0] | tonumber)}]}' ;;
  get-object)
    [ -f "\$S3ROOT/\$BUCKET/\$KEY" ] || exit 254
    cp "\$S3ROOT/\$BUCKET/\$KEY" "\$OUTFILE" || exit 253
    printf '{"ContentLength":%s}\n' "\$(stat -c%s "\$OUTFILE")" ;;
  *) exit 252 ;;
esac
SH
chmod +x "$T/fakebin/"*

AGEPUB=$(PATH="$T/fakebin:$PATH" age-keygen -o "$T/age.key" 2>&1 | sed -n 's/^Public key: //p')
[ -n "$AGEPUB" ] && ok || bad "setup: age-keygen gave no public key"

tree_hashes() { find "$@" -type f 2>/dev/null | LC_ALL=C sort | xargs -r sha256sum 2>/dev/null; }
has() { grep -qF -- "$2" "$1" 2>/dev/null; }      # has <file> <literal>

# ── the hostile and edge archives: Python tarfile, one function per case ────
cat > "$T/mktar.py" <<'PY'
import io, sys, tarfile
case, out = sys.argv[1], sys.argv[2]
tf = tarfile.open(out, "w", format=tarfile.GNU_FORMAT if case.startswith("gnu") else tarfile.PAX_FORMAT)
def d(name, mode=0o755, mtime=1700000000):
    i = tarfile.TarInfo(name); i.type = tarfile.DIRTYPE; i.mode = mode; i.mtime = mtime; tf.addfile(i)
def f(name, data=b"x\n", mode=0o644, mtime=1700000000):
    i = tarfile.TarInfo(name); i.size = len(data); i.mode = mode; i.mtime = mtime
    tf.addfile(i, io.BytesIO(data))
def l(name, target):
    i = tarfile.TarInfo(name); i.type = tarfile.SYMTYPE; i.linkname = target; tf.addfile(i)
def h(name, target):
    i = tarfile.TarInfo(name); i.type = tarfile.LNKTYPE; i.linkname = target; tf.addfile(i)
def special(name, t):
    i = tarfile.TarInfo(name); i.type = t; i.devmajor = 1; i.devminor = 3; tf.addfile(i)
A = sys.argv[3] if len(sys.argv) > 3 else ""
C = {
 "x1":  lambda: (d("bin"), d("bin/lib"), f("bin/lib/module-map.sh", b"#!/bin/bash\n", 0o755),
                 d("bin/lib/mc"), l("bin/lib/mc/module-map.sh", "../module-map.sh")),
 "x2":  lambda: (d("./state"), f("./state/x", b"dot\n")),
 "x3":  lambda: (f("..foo"), f("a..b"), f("..."), d("d..e"), f("d..e/..g")),
 "x4":  lambda: (f("f", b"same inode\n"), h("hl", "f")),
 "x5":  lambda: (d("dk", 0o750, 1600000000), d("dk/dp", 0o700, 1600000100),
                 f("dk/exe", b"e\n", 0o755, 1650000000), f("dk/dp/priv", b"p\n", 0o640, 1650000100)),
 "x6":  lambda: (l("dang", "missing"), f("b"), l("a", "./b")),
 "x7":  lambda: (f("ok"), l("etc", "/etc")),
 "x8":  lambda: (d("s"), l("s/up", "../../outside")),
 "x9":  lambda: (d("x"), l("x/l", ".."), l("y", "x/l/..")),
 "x10": lambda: (d("d"), l("l", "d"), f("l/f", b"through the link\n")),
 "x11": lambda: (f("ok"), f(A + "/abs/x")),
 "x12": lambda: (f("ok"), f("../escape")),
 "x13": lambda: (f("ok"), d("a"), f("a/../../escape")),
 "x14a": lambda: (f("ok"), h("hl", "../outside")),
 "x14b": lambda: (f("ok"), h("hl", "/etc/passwd")),
 "x14c": lambda: (f("ok"), l("sl", "ok"), h("hl", "sl")),
 "x14d": lambda: (f("ok"), h("hl", "later"), f("later")),
 "bytes": lambda: (f("a", b"a" * 600), f("b", b"b" * 400)),
 "files": lambda: (d("d"), f("d/1"), f("d/2"), f("d/3"), f("d/4")),
 "path":  lambda: (f("p/" + "n" * 200 + "/" + "n" * 97),),
 "chr":   lambda: (f("ok"), special("dev", tarfile.CHRTYPE)),
 "fifo":  lambda: (f("ok"), special("pipe", tarfile.FIFOTYPE)),
 "clash": lambda: (d("c"), f("c/in"), f("c")),
 "dup":   lambda: (f("same", b"first\n"), f("same", b"second\n")),
 # GNU format: a name over 100 bytes rides in a GNU long-name header member
 "gnulong": lambda: (f("g/" + "n" * 200 + "/" + "n" * 97),),
 "gnubomb": lambda: (f("ok"), f("g/" + "n" * 5000)),
 # the E-cases: a state-backup-shaped tree plus one hostile member
 "e2": lambda: (d("state"), f("state/box-id", b"e2\n"), f("../escape", b"pwn\n")),
 "e3": lambda: (d("state"), f("state/box-id", b"e3\n"), f(A + "/pwn", b"pwn\n")),
 "e4": lambda: (d("state"), f("state/box-id", b"e4\n"), l("state/etc", "/etc")),
 "e5": lambda: (d("state"), f("state/box-id", b"e5\n"), d("state/d"), l("state/l", "d"),
                f("state/l/pwn", b"pwn\n")),
}
C[case]()
tf.close()
PY

# xr <case> [extractor args] — build the archive, extract it into a fresh
# dest beside an empty sentinel dir. XB/XF/XP/XH override the four bounds.
xr() {
  local c="$1"; shift
  X="$T/x/$c"; scratch_rm "$X"; mkdir -p "$X/dest" "$X/outside"
  python3 -I "$T/mktar.py" "$c" "$X/a.tar" "$X/outside" 2>"$X/mk.err" || { bad "setup: mktar $c: $(cat "$X/mk.err")"; return 1; }
  python3 -I "$XA" --dest "$X/dest" --max-bytes "${XB:-1000000}" --max-files "${XF:-1000}" \
    --max-path "${XP:-4096}" --max-header "${XH:-16384}" "$@" < "$X/a.tar" > "$X/out" 2> "$X/err"
  XRC=$?
}
refused() { # refused <label> <member> <reason literal>
  [ "$XRC" -eq 1 ] && ok || bad "$1: rc $XRC, want 1 ($(cat "$X/err"))"
  has "$X/err" "restore-archive: REFUSED $2: $3" && ok || bad "$1: no 'REFUSED $2: $3' line: $(cat "$X/err")"
  [ -z "$(ls -A "$X/outside")" ] && ok || bad "$1: something landed outside --dest: $(ls -A "$X/outside")"
}
passed() { [ "$XRC" -eq 0 ] && ok || bad "$1: rc $XRC, want 0 ($(cat "$X/err"))"; }

# ── X1-X8: the shapes a real tree holds pass; X7, X8 refused ─────────────────
xr x1; passed X1
[ "$(readlink "$X/dest/bin/lib/mc/module-map.sh")" = ../module-map.sh ] && ok || bad "X1: the module-map.sh link is $(readlink "$X/dest/bin/lib/mc/module-map.sh")"
[ "$(readlink -e "$X/dest/bin/lib/mc/module-map.sh")" = "$(readlink -f "$X/dest/bin/lib/module-map.sh")" ] && ok || bad "X1: the link does not resolve to the in-root file"
xr x2; passed X2
[ "$(cat "$X/dest/state/x" 2>/dev/null)" = dot ] && ok || bad "X2: ./state/x did not land as state/x"
xr x3; passed X3
for n in ..foo a..b ... d..e/..g; do [ -f "$X/dest/$n" ] && ok || bad "X3: legal name '$n' was not extracted"; done
xr x4; passed X4
[ "$(stat -c %i "$X/dest/f" 2>/dev/null)" = "$(stat -c %i "$X/dest/hl" 2>/dev/null)" ] && ok || bad "X4: the in-root hard link is not the same inode"
xr x5; passed X5
[ "$(stat -c '%a %Y' "$X/dest/dk" 2>/dev/null)" = "750 1600000000" ] && ok || bad "X5: dir dk is $(stat -c '%a %Y' "$X/dest/dk"), want 750 1600000000"
[ "$(stat -c '%a %Y' "$X/dest/dk/dp" 2>/dev/null)" = "700 1600000100" ] && ok || bad "X5: dir dk/dp is $(stat -c '%a %Y' "$X/dest/dk/dp"), want 700 1600000100"
[ "$(stat -c '%a %Y' "$X/dest/dk/exe" 2>/dev/null)" = "755 1650000000" ] && ok || bad "X5: dk/exe is $(stat -c '%a %Y' "$X/dest/dk/exe"), want 755 1650000000"
[ "$(stat -c '%a %Y' "$X/dest/dk/dp/priv" 2>/dev/null)" = "640 1650000100" ] && ok || bad "X5: dk/dp/priv is $(stat -c '%a %Y' "$X/dest/dk/dp/priv"), want 640 1650000100"
xr x6; passed X6
[ -L "$X/dest/dang" ] && [ "$(readlink "$X/dest/dang")" = missing ] && ok || bad "X6: the dangling in-root link was not made"
[ "$(readlink "$X/dest/a")" = ./b ] && ok || bad "X6: a -> ./b was not made"
xr x7; refused X7 etc "symlink target is absolute"
xr x8; refused X8 s/up "symlink target leaves the root"

# ── X9: a chained escape only the realpath pass can see ─────────────────────
xr x9; refused X9 y "symlink resolves outside the root"
# ── X10: never follow a symlink while extracting ────────────────────────────
xr x10; refused X10 l/f "parent is a symlink"
[ ! -e "$X/dest/d/f" ] && ok || bad "X10: a member was written THROUGH the symlink l -> d"
# ── X11-X13: absolute names and `..` components ─────────────────────────────
xr x11; refused X11 "$X/outside/abs/x" "absolute name"
xr x12; refused X12 ../escape "a .. component"
[ ! -e "$X/escape" ] && ok || bad "X12: ../escape landed next to --dest"
xr x13; refused X13 a/../../escape "a .. component"
[ ! -e "$X/escape" ] && ok || bad "X13: a/../../escape landed next to --dest"
# ── X14: hard links that leave the root, or name no extracted file ──────────
xr x14a; refused "X14 ../outside" hl "a .. component"
xr x14b; refused "X14 /etc/passwd" hl "absolute name"
xr x14c; refused "X14 -> symlink" hl "hard link target is not an extracted regular file"
xr x14d; refused "X14 not yet extracted" hl "hard link target is not an extracted regular file"
# ── X15-X20: the three bounds, each at and over its limit ───────────────────
XB=999  xr bytes; refused X15 b "over the byte bound"
XB=1000 xr bytes; passed X16
XF=4 xr files; refused X17 d/4 "over the entry bound"
XF=5 xr files; passed X18
LONG="p/$(printf 'n%.0s' $(seq 200))/$(printf 'n%.0s' $(seq 97))"   # 300 bytes
XP=299 xr path; refused X19 "$LONG" "name longer than"
XP=300 xr path; passed X20
[ -f "$X/dest/$LONG" ] && ok || bad "X20: the max_path name was not extracted"
# X19b: the GNU long-name header itself is bounded (--max-header) before
# tarfile reads it into memory; a GNU long name inside the bound still passes.
XH=4000 xr gnubomb; refused X19b "(extended header)" "header of 5003 bytes is over 4000 bytes"
has "$X/err" STATE_RESTORE_MAX_HEADER && ok || bad "X19b: the header refusal does not name STATE_RESTORE_MAX_HEADER"
XP=300 XH=301 xr gnulong; passed X20b
[ -f "$X/dest/g/$(printf 'n%.0s' $(seq 200))/$(printf 'n%.0s' $(seq 97))" ] && ok || bad "X20b: the GNU long name was not extracted"
# devices, FIFOs, a type clash, a corrupt stream, a bad --dest
xr chr;  refused X-chr dev "character device"
xr fifo; refused X-fifo pipe "fifo"
xr clash; refused X-clash c "type clash with a directory"
xr dup; passed X-dup
[ "$(cat "$X/dest/same" 2>/dev/null)" = second ] && ok || bad "X-dup: a duplicate member did not replace the first"
mkdir -p "$T/x/corrupt/dest"
head -c 700 "$T/x/files/a.tar" > "$T/x/corrupt/a.tar"
python3 -I "$XA" --dest "$T/x/corrupt/dest" --max-bytes 1000 --max-files 100 --max-path 4096 --max-header 16384 \
  < "$T/x/corrupt/a.tar" > /dev/null 2> "$T/x/corrupt/err"; RC=$?
[ "$RC" -eq 2 ] && ok || bad "X-corrupt: a truncated stream exited $RC, want 2 ($(cat "$T/x/corrupt/err"))"
python3 -I "$XA" --dest "$T/x/x2/dest" --max-bytes 1000 --max-files 100 --max-path 4096 --max-header 16384 \
  < "$T/x/x2/a.tar" > /dev/null 2> "$T/x/nonempty.err"; RC=$?
[ "$RC" -eq 2 ] && ok || bad "X-dest: a non-empty --dest exited $RC, want 2"

# ── the real objects, made by the production uploader ───────────────────────
S3ENV=$(printf 'BACKUP_S3_ENDPOINT=https://s3.test.invalid\nBACKUP_S3_BUCKET=bkt\nBACKUP_S3_ACCESS_KEY_ID=akid-fixture-9267\nBACKUP_S3_SECRET_ACCESS_KEY=sak-fixture-9267\n')
mkhub() { # mkhub <root> <box-id> <orchestrator dir>
  mkdir -p "$1/env/tokens.d" "$1/state" "$1/logs" "$1/flags" "$1/checkout"
  { printf '%s\n' "$S3ENV"; printf 'BACKUP_AGE_RECIPIENT=%s\n' "$AGEPUB"; } > "$1/env/global.env"
  printf 'token\n' > "$1/env/tokens.d/x"; chmod 600 "$1/env/tokens.d/x"
  printf '%s\n' "$2" > "$1/state/box-id"
  printf 'one alert\n' > "$1/logs/ALERTS.log"
  env PATH="$T/fakebin:$PATH" HARNESS_ROOT="$1" HARNESS_CHECKOUT="$1/checkout" \
      ORCHESTRATOR_DIR="$3" ETC_HARNESS_ENV="$T/no-such-etc" BACKUP_NOW="$NOW" \
      bash "$DIR/bin/state-backup.sh" > "$1.backup.out" 2>&1 \
    || bad "setup: state-backup.sh for $2 failed: $(tail -3 "$1.backup.out")"
  [ -f "$T/s3/bkt/$2/$TSNOW.tar.zst" ] && ok || bad "setup: no object for $2"
}
# small: a few files plus the module-map.sh symlink shape
mkdir -p "$T/orchsm/bin/lib/mc"
printf '#!/bin/bash\n' > "$T/orchsm/bin/lib/module-map.sh"; chmod 755 "$T/orchsm/bin/lib/module-map.sh"
ln -s ../module-map.sh "$T/orchsm/bin/lib/mc/module-map.sh"
mkhub "$T/h" small "$T/orchsm"
# big: a copy of this checkout's tracked files, symlinks and modes as they are
mkdir -p "$T/orchsrc"
if git -C "$DIR" rev-parse --git-dir >/dev/null 2>&1; then
  git -C "$DIR" ls-files -z > "$T/tracked.lst"
else
  (cd "$DIR" && find . -path ./.git -prune -o -path '*/node_modules' -prune -o \( -type f -o -type l \) -printf '%P\0') > "$T/tracked.lst"
fi
tar -C "$DIR" --null -T "$T/tracked.lst" -cf - 2>/dev/null | tar -C "$T/orchsrc" -xpf - 2>/dev/null
printf 'mtime fixture\n' > "$T/orchsrc/mtime-fixture.txt"; touch -d @1700000000 "$T/orchsrc/mtime-fixture.txt"
OWNER_LEG=skip
if [ "$(id -u)" -eq 0 ]; then
  printf 'owned\n' > "$T/orchsrc/owned.txt"; chown 4242:4242 "$T/orchsrc/owned.txt" && OWNER_LEG=run
fi
mkhub "$T/hb" big "$T/orchsrc"

# plant <box> <case> — a hostile object with a CORRECT stored sha256
plant() {
  mkdir -p "$T/s3/bkt/$1" "$T/s3meta/bkt/$1" "$T/plant"
  python3 -I "$T/mktar.py" "$2" "$T/plant/$1.tar" "$T/abs-$1" || bad "setup: mktar $2"
  PATH="$T/fakebin:$PATH" zstd -q -c < "$T/plant/$1.tar" > "$T/s3/bkt/$1/$TSNOW.tar.zst"
  sha256sum "$T/s3/bkt/$1/$TSNOW.tar.zst" | cut -d' ' -f1 > "$T/s3meta/bkt/$1/$TSNOW.tar.zst"
}

rr() { # the production entry point, as an operator drives it
  env PATH="$T/fakebin:$PATH" HARNESS_ROOT="$T/h" ETC_HARNESS_ENV="$T/no-such-etc" \
      bash "${RR_SCRIPT:-$DIR/bin/state-restore.sh}" "$@" > "$T/rr.out" 2>&1
}
mklive() { mkdir -p "$1/logs" "$1/state" "$2"; printf 'live alert\n' > "$1/logs/ALERTS.log"; printf 'live\n' > "$1/state/box-id"; }

# ── H1-H4: no hash proof, no extraction ─────────────────────────────────────
META="$T/s3meta/bkt/small/$TSNOW.tar.zst"; OBJ="$T/s3/bkt/small/$TSNOW.tar.zst"
cp "$META" "$T/meta.good"; cp "$OBJ" "$T/obj.good"
hcase() { # hcase <label> <want literal>
  local d="$T/d-$1"
  mklive "$T/l-$1" "$T/o-$1"; local pre; pre=$(tree_hashes "$T/l-$1" "$T/o-$1")
  rr small latest --apply --dest "$d" --live "$T/l-$1" --orchestrator-live "$T/o-$1"; local rc=$?
  [ "$rc" -eq 1 ] && ok || bad "$1: rc $rc, want 1 ($(tail -3 "$T/rr.out"))"
  has "$T/rr.out" "$2" && ok || bad "$1: no '$2' line: $(grep -i sha256 "$T/rr.out")"
  [ ! -e "$d/small/$TSNOW/tree" ] && ok || bad "$1: a tree was extracted without a hash proof"
  has "$T/rr.out" SUMMARY && bad "$1: restore-merge ran without a hash proof" || ok
  [ "$(tree_hashes "$T/l-$1" "$T/o-$1")" = "$pre" ] && ok || bad "$1: live changed"
}
: > "$META";                         hcase H1 'REFUSED: sha256 unverified (no metadata) for small/'
cp "$T/meta.good" "$META"; touch "$T/s3/fail-head"
                                     hcase H2 'REFUSED: sha256 unverified (head-object rc=254) for small/'
rm -f "$T/s3/fail-head"
head -c 63 "$T/meta.good" > "$META"; hcase H3 'REFUSED: sha256 unverified (malformed metadata) for small/'
tr 'a-f' 'A-F' < "$T/meta.good" > "$META"; hcase H3-upper 'REFUSED: sha256 unverified (malformed metadata)'
cp "$T/meta.good" "$META"; printf 'x' >> "$OBJ"
                                     hcase H4 'REFUSED: sha256 mismatch for small/'
cp "$T/obj.good" "$OBJ"

# ── E1: a real backup of this checkout comes back whole ─────────────────────
mklive "$T/lE1" "$T/oE1"
E1T0=$(date +%s)
rr big latest --identity "$T/age.key" --dest "$T/dE1" --live "$T/lE1" --orchestrator-live "$T/oE1"; RC=$?
echo "E1: restore of $(tr -cd '\0' < "$T/tracked.lst" | wc -c) tracked files took $(( $(date +%s) - E1T0 ))s"
TREE="$T/dE1/big/$TSNOW/tree"
[ "$RC" -eq 0 ] && ok || bad "E1: rc $RC, want 0 ($(grep -E 'REFUSED|sha256|extracted' "$T/rr.out"))"
grep -qE "^sha256 ok [0-9a-f]{64}$" "$T/rr.out" && ok || bad "E1: no 'sha256 ok' line"
has "$T/rr.out" "extracted big/$TSNOW.tar.zst -> $T/dE1/big/$TSNOW/tree" && ok || bad "E1: no 'extracted' line"
NL=0
for m in lead-review mc ms; do
  p="$TREE/orchestrator/bin/lib/$m/module-map.sh"
  [ -e "$T/orchsrc/bin/lib/$m/module-map.sh" ] || continue
  NL=$((NL + 1))
  [ -L "$p" ] && [ "$(readlink "$p")" = ../module-map.sh ] && ok || bad "E1: $m/module-map.sh is not the link ../module-map.sh"
  case "$(readlink -e "$p")" in "$TREE"/*) ok ;; *) bad "E1: $m/module-map.sh does not resolve inside the tree ($(readlink -e "$p"))" ;; esac
done
[ "$NL" -eq 3 ] && ok || bad "E1: the source copy holds $NL module-map.sh links, want 3"
( cd "$T/orchsrc" && find . -printf '%y %m %p %l\n' | LC_ALL=C sort ) > "$T/e1.src.modes"
( cd "$TREE/orchestrator" 2>/dev/null && find . -printf '%y %m %p %l\n' | LC_ALL=C sort ) > "$T/e1.dst.modes"
cmp -s "$T/e1.src.modes" "$T/e1.dst.modes" && ok || bad "E1: types, modes or link targets differ: $(diff "$T/e1.src.modes" "$T/e1.dst.modes" | head -5)"
( cd "$T/orchsrc" && find . -type f -print0 | LC_ALL=C sort -z | xargs -0 sha256sum ) > "$T/e1.src.sha"
( cd "$TREE/orchestrator" 2>/dev/null && find . -type f -print0 | LC_ALL=C sort -z | xargs -0 sha256sum ) > "$T/e1.dst.sha"
cmp -s "$T/e1.src.sha" "$T/e1.dst.sha" && ok || bad "E1: file contents differ: $(diff "$T/e1.src.sha" "$T/e1.dst.sha" | head -3)"
[ "$(stat -c %Y "$TREE/orchestrator/mtime-fixture.txt" 2>/dev/null)" = 1700000000 ] && ok || bad "E1: the fixture mtime was not kept"
[ -f "$TREE/env/global.env" ] && [ -f "$TREE/env/tokens.d/x" ] && ok || bad "E1: env/ did not come back through the extractor: $(grep env "$T/rr.out")"
[ "$(stat -c %a "$TREE/env/tokens.d/x" 2>/dev/null)" = 600 ] && ok || bad "E1: env/tokens.d/x mode is $(stat -c %a "$TREE/env/tokens.d/x" 2>/dev/null), want 600"
if [ "$OWNER_LEG" = run ]; then
  [ "$(stat -c '%u:%g' "$TREE/orchestrator/owned.txt" 2>/dev/null)" = 4242:4242 ] && ok || bad "E1: owner 4242:4242 came back as $(stat -c '%u:%g' "$TREE/orchestrator/owned.txt" 2>/dev/null)"
else
  echo "SKIP E1 owner leg: euid $(id -u) is not 0, and GNU tar keeps owners only as root too"
fi

# ── E2-E5: hostile objects with a correct sha256, through the real script ───
ecase() { # ecase <label> <box> <member literal> <reason literal>
  local d="$T/d-$1"
  mklive "$T/l-$1" "$T/o-$1"; local pre; pre=$(tree_hashes "$T/l-$1" "$T/o-$1")
  rr "$2" latest --apply --dest "$d" --live "$T/l-$1" --orchestrator-live "$T/o-$1"; local rc=$?
  [ "$rc" -eq 1 ] && ok || bad "$1: rc $rc, want 1 ($(tail -3 "$T/rr.out"))"
  has "$T/rr.out" "REFUSED: tar rc=1 extracting $2/$TSNOW.tar.zst (restore-archive: REFUSED $3: $4" \
    && ok || bad "$1: no clear refusal line: $(grep REFUSED "$T/rr.out")"
  grep -qE "^sha256 ok [0-9a-f]{64}$" "$T/rr.out" && ok || bad "$1: the hash proof did not pass first"
  [ ! -e "$d/$2/$TSNOW/tree" ] && ok || bad "$1: a tree/ exists after a refusal"
  has "$T/rr.out" "extracted $2/" && bad "$1: it claimed an extraction" || ok
  has "$T/rr.out" SUMMARY && bad "$1: restore-merge ran on a refused archive" || ok
  [ "$(tree_hashes "$T/l-$1" "$T/o-$1")" = "$pre" ] && ok || bad "$1: live changed"
}
plant e2 e2; ecase E2 e2 ../escape "a .. component"
[ ! -e "$T/d-E2/e2/$TSNOW/escape" ] && ok || bad "E2: ../escape landed beside the staging dir"
plant e3 e3; ecase E3 e3 "$T/abs-e3/pwn" "absolute name"
[ ! -e "$T/abs-e3" ] && ok || bad "E3: the absolute member was written"
plant e4 e4; ecase E4 e4 state/etc "symlink target is absolute"
plant e5 e5; ecase E5 e5 state/l/pwn "parent is a symlink"
[ ! -e "$T/d-E5/e5/$TSNOW/stage/state/d/pwn" ] && ok || bad "E5: a member was written through the symlink"

# ── E6: no lane-gate.sh, no registry: the code fallbacks restore ────────────
# The real closure, then lane-gate.sh and the registry lib removed on purpose:
# the shape tests/watchdog-url-side-lanes.bh-3322-test.sh builds. restore-merge.sh
# and restore-archive.py are run, not sourced, so the closure does not list them.
scratch_install_closure bin/state-restore.sh "$T/c6" >/dev/null || bad "setup: E6 closure install failed"
scratch_rm "$T/c6/bin/lib/lane-gate.sh"; scratch_rm "$T/c6/bin/lib/lanes-registry.sh"
cp "$DIR/bin/restore-merge.sh" "$T/c6/bin/"
[ -f "$XA" ] && cp "$XA" "$T/c6/bin/"
mklive "$T/lE6" "$T/oE6"
RR_SCRIPT="$T/c6/bin/state-restore.sh" rr small latest --dest "$T/dE6" --live "$T/lE6" --orchestrator-live "$T/oE6"; RC=$?
[ "$RC" -eq 0 ] && ok || bad "E6: a bin/ with no lane-gate.sh exited $RC, want 0 ($(grep REFUSED "$T/rr.out"))"
[ -L "$T/dE6/small/$TSNOW/tree/orchestrator/bin/lib/mc/module-map.sh" ] && ok || bad "E6: the symlink did not come back"
# E6b: the same bin/ without restore-archive.py refuses after the proof and
# never falls back to plain tar.
scratch_rm "$T/c6/bin/restore-archive.py"
RR_SCRIPT="$T/c6/bin/state-restore.sh" rr small latest --dest "$T/dE6b" --live "$T/lE6" --orchestrator-live "$T/oE6"; RC=$?
[ "$RC" -eq 1 ] && ok || bad "E6b: a bin/ with no restore-archive.py exited $RC, want 1"
has "$T/rr.out" "REFUSED: no restore-archive.py next to this script" && ok || bad "E6b: no clear refusal: $(grep REFUSED "$T/rr.out")"
[ ! -e "$T/dE6b/small/$TSNOW/tree" ] && ok || bad "E6b: a tree/ exists with no extractor"

# ── K1: the entry bound is a knob ───────────────────────────────────────────
mklive "$T/lK1" "$T/oK1"
STATE_RESTORE_MAX_FILES=3 rr small latest --dest "$T/dK1" --live "$T/lK1" --orchestrator-live "$T/oK1"; RC=$?
[ "$RC" -eq 1 ] && ok || bad "K1: STATE_RESTORE_MAX_FILES=3 exited $RC, want 1"
grep -qF 'STATE_RESTORE_MAX_FILES' <<<"$(grep 'REFUSED: tar rc=1' "$T/rr.out")" && ok || bad "K1: the refusal does not name STATE_RESTORE_MAX_FILES: $(grep REFUSED "$T/rr.out")"
STATE_RESTORE_MAX_FILES=not-a-number rr small latest --dest "$T/dK1b" --live "$T/lK1" --orchestrator-live "$T/oK1"; RC=$?
[ "$RC" -eq 0 ] && ok || bad "K1: a non-numeric knob did not fall back ($RC: $(grep REFUSED "$T/rr.out"))"
STATE_RESTORE_MAX_FILES=00 rr small latest --dest "$T/dK1c" --live "$T/lK1" --orchestrator-live "$T/oK1"; RC=$?
[ "$RC" -eq 0 ] && ok || bad "K1: a zero knob (00) did not fall back ($RC: $(grep REFUSED "$T/rr.out"))"

# ── S1, S2: the standby stream, and failover eligibility ────────────────────
SB="$T/sb"; mkdir -p "$SB/env"
printf '%s\n' "$S3ENV" > "$SB/env/global.env"
printf '%s\n' "$WDSECRET" > "$SB/env/.watchdog-secret"
rs() {
  env -u HARNESS_SECRET PATH="$T/fakebin:$PATH" HARNESS_ROOT="$SB" ETC_HARNESS_ENV="$T/no-such-etc" \
      BOX_NAME=standby-box WATCHDOG_URL=https://wd.test.invalid \
      bash "$DIR/bin/state-restore.sh" "$@" > "$T/rs.out" 2>&1
}
mklive "$T/lS1" "$T/oS1"
rs small latest --apply --standby --identity "$T/age.key" --live "$T/lS1" --orchestrator-live "$T/oS1"; RC=$?
[ "$RC" -eq 0 ] && ok || bad "S1: the standby refresh exited $RC ($(grep -E 'REFUSED|kept' "$T/rs.out"))"
[ "$(jq -r .rc "$T/lS1/state/standby-stream.json" 2>/dev/null)" = 0 ] && ok || bad "S1: the watermark rc is $(jq -r .rc "$T/lS1/state/standby-stream.json" 2>/dev/null)"
[ "$(jq -c '[.of,.ok]' "$T/curl.body" 2>/dev/null)" = '["small",true]' ] && ok || bad "S1: the report is $(cat "$T/curl.body" 2>/dev/null), want ok:true"
[ -f "$T/oS1/bin/lib/module-map.sh" ] && ok || bad "S1: the orchestrator file did not merge"
mklive "$T/lS2" "$T/oS2"; PRE=$(tree_hashes "$T/lS2/logs" "$T/oS2")
rs e4 latest --apply --standby --identity "$T/age.key" --live "$T/lS2" --orchestrator-live "$T/oS2"; RC=$?
[ "$RC" -eq 1 ] && ok || bad "S2: a hostile standby object exited $RC, want 1"
[ "$(jq -c '[.of,.ok]' "$T/curl.body" 2>/dev/null)" = '["e4",false]' ] && ok || bad "S2: the report is $(cat "$T/curl.body" 2>/dev/null), want ok:false"
[ -d "$SB/tmp/standby-restore/e4/$TSNOW.failed" ] && ok || bad "S2: the failed run dir was not kept"
[ "$(tree_hashes "$T/lS2/logs" "$T/oS2")" = "$PRE" ] && ok || bad "S2: live changed"

echo "state-restore-extract: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
