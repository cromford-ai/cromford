#!/bin/bash
# tests/archie-fm-validator-bounds.bh-12075-test.sh — BH-12075 (F531). The union
# tool runs the SQL of a PR to check it. That SQL must not hold the lane, fill
# its memory or run as root. Driven through `archie-fm-union.py resolve` on a
# real conflicted index.
#
#   S1 an endless recursive CTE: rc 1 with a reason, the file is unchanged
#   S2 a cross join with no recursion: rc 1 at the deadline
#   S3 a blob over the memory limit: rc 1, and the tool itself lives
#   S4 what must still resolve: plain SQL, `recursive` as text, the real schema
#   S5 a node and a bash that never return: rc 1 at the deadline, no child left
#   S6 as root the SQL child is not root; a killed or silent child is no pass;
#      a user drop that fails is rc 2
#   S7 the bounds: junk is the default; the two settings rows are seeded
#
# Run: HARNESS_TEST_SANDBOX=1 bash tests/archie-fm-validator-bounds.bh-12075-test.sh
set -uo pipefail
. "$(dirname "$0")/lib/scratch.sh" || exit 1
. "$(dirname "$0")/lib/wait-for.sh" || exit 1
REPO=$(cd "$(dirname "$0")/.." && pwd)
PY="$REPO/bin/lib/archie-fm-union.py"
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); }
bad() { FAIL=$((FAIL+1)); echo "FAIL: $1"; }
check() { if eval "$2"; then ok; else bad "$1"; fi; }
eq()  { if [ "$2" = "$3" ]; then ok; else bad "$1: want [$3] got [$2]"; fi; }

export GIT_AUTHOR_NAME=fixture GIT_AUTHOR_EMAIL=fixture@example.invalid \
       GIT_COMMITTER_NAME=fixture GIT_COMMITTER_EMAIL=fixture@example.invalid \
       GIT_CONFIG_NOSYSTEM=1 HOME="$T/home" TMPDIR="$T/tmp"
mkdir -p "$HOME" "$TMPDIR"
unset AFM_VALIDATOR_S AFM_VALIDATOR_MB
# How long this suite waits for a tool that must stop by itself. Reaching it is
# the bug, so it is far above each deadline that a case sets.
WAIT=20

# conf <dir> <path> <base-file> <ours-file> <theirs-file> — `git merge main`
# into `br` leaves <path> conflicted.
conf() {
  local d="$1" f="$2"
  scratch_rm "$d" || exit 1; mkdir -p "$d/$(dirname "$f")"; git init -q -b main "$d"
  cp "$3" "$d/$f"; git -C "$d" add -A; git -C "$d" commit -qm base
  git -C "$d" checkout -qb br; cp "$4" "$d/$f"; git -C "$d" commit -qam ours
  git -C "$d" checkout -q main; cp "$5" "$d/$f"; git -C "$d" commit -qam theirs
  git -C "$d" checkout -q br; git -C "$d" merge -q main >/dev/null 2>&1
  [ -n "$(git -C "$d" diff --name-only --diff-filter=U)" ] || bad "setup: no conflict in $d"
}
THEIRS="INSERT INTO t VALUES ('theirs');"
# sql <name> <ours-tail> [theirs-tail] — a .sql conflict: both sides append.
sql() {
  printf 'CREATE TABLE t (k TEXT);\n' > "$T/b.sql"
  { cat "$T/b.sql"; printf '%s\n' "$2"; } > "$T/o.sql"
  { cat "$T/b.sql"; printf '%s\n' "${3:-$THEIRS}"; } > "$T/t.sql"
  conf "$T/$1" s/x.sql "$T/b.sql" "$T/o.sql" "$T/t.sql"
}
# union <dir> <path> [VAR=value ...] — RC, $T/u.out, $T/u.err; 124 = it never stopped.
union() {
  local d="$1" f="$2"; shift 2
  env "$@" timeout -k 2 "$WAIT" python3 -I "$PY" resolve "$d" "$f" > "$T/u.out" 2> "$T/u.err"; RC=$?
}
refused() { # refused <label> <dir> <path> <reason-regex>
  eq "$1: rc 1 ($(head -c 300 "$T/u.err"))" "$RC" 1
  if grep -qE "$4" "$T/u.err" && [ "$(wc -l < "$T/u.err")" = 1 ]; then ok; else bad "$1: not one line with [$4]"; fi
  if grep -q "^<<<<<<<" "$2/$3"; then ok; else bad "$1: the file lost git's markers"; fi
}
ENDLESS='WITH RECURSIVE c(x) AS (SELECT 1 UNION ALL SELECT x+1 FROM c) SELECT count(*) FROM c;'
ROWS="INSERT INTO t VALUES ('1'),('2'),('3'),('4'),('5'),('6'),('7'),('8'),('9'),('10');"
CROSS="$ROWS SELECT count(*) FROM t a,t b,t c,t d,t e,t f,t g,t h,t i,t j,t k,t l,t m;"

# ── S1, S2, S3 ──────────────────────────────────────────────────────────────
sql s1 "$ENDLESS"; union "$T/s1" s/x.sql AFM_VALIDATOR_S=5; refused "S1 endless recursive CTE" "$T/s1" s/x.sql "validator refused: "
sql s1b "INSERT INTO t VALUES ('ours');" "$ENDLESS"; union "$T/s1b" s/x.sql AFM_VALIDATOR_S=5
refused "S1 ...in main's own copy" "$T/s1b" s/x.sql "rejects origin's own copy"
sql s2 "$CROSS"; union "$T/s2" s/x.sql AFM_VALIDATOR_S=1; refused "S2 a cross join" "$T/s2" s/x.sql "did not finish in 1 s"
sql s2c "$(printf '/* %.0s' $(seq 1 100000))"; union "$T/s2c" s/x.sql AFM_VALIDATOR_S=2
refused "S2 a text that is slow to scan" "$T/s2c" s/x.sql "validator refused: "
sql s3 'INSERT INTO t VALUES (zeroblob(900000000));'; union "$T/s3" s/x.sql; refused "S3 a 900 MB blob" "$T/s3" s/x.sql "memory"

# ── S4 ──────────────────────────────────────────────────────────────────────
sql s4 "INSERT INTO t VALUES ('with recursive c');
-- WITH RECURSIVE c(x) AS (SELECT 1)
CREATE TABLE u (id INTEGER PRIMARY KEY, k TEXT);
CREATE INDEX IF NOT EXISTS idx_u ON u(k);"
union "$T/s4" s/x.sql; eq "S4 plain SQL, with recursive as text ($(head -c 300 "$T/u.err"))" "$RC:$(cat "$T/u.out")" "0:shape=union-lines"
check "S4 ...and the file holds both sides" 'grep -q "with recursive c" "$T/s4/s/x.sql" && grep -q theirs "$T/s4/s/x.sql" && ! grep -q "^<<<<<<<" "$T/s4/s/x.sql"'
sql s4e "INSERT INTO nosuch VALUES (1);"; union "$T/s4e" s/x.sql; refused "S4 an sqlite error keeps its text" "$T/s4e" s/x.sql "sqlite: no such table: nosuch"
sql s4n 'SELECT * FROM "no
such";'; union "$T/s4n" s/x.sql; refused "S4 an sqlite error with a newline in it is one line" "$T/s4n" s/x.sql "sqlite: no such table: no such"
sql s4a "ATTACH DATABASE '$T/attached.db' AS x;"; union "$T/s4a" s/x.sql; refused "S4 ATTACH" "$T/s4a" s/x.sql "ATTACH"
check "S4 ...made no file" '[ ! -e "$T/attached.db" ]'
"$REPO/bin/schema-build.sh" --to "$T/real.sql" >/dev/null 2>&1 || bad "S4 setup: the real schema does not compose"
check "S4 setup: the composed schema is the real one ($(wc -c < "$T/real.sql") bytes)" '[ "$(wc -c < "$T/real.sql")" -gt 100000 ]'
{ cat "$T/real.sql"; echo "INSERT OR IGNORE INTO settings (key,value) VALUES ('fixture.ours','1');"; } > "$T/o.sql"
{ cat "$T/real.sql"; echo "INSERT OR IGNORE INTO settings (key,value) VALUES ('fixture.theirs','1');"; } > "$T/t.sql"
conf "$T/s4r" s/x.sql "$T/real.sql" "$T/o.sql" "$T/t.sql"; union "$T/s4r" s/x.sql
eq "S4 the real schema passes with the default bounds ($(head -c 300 "$T/u.err"))" "$RC" 0

# ── S5 ──────────────────────────────────────────────────────────────────────
mkdir -p "$T/stub"
REALBASH=$(command -v bash)
printf '#!%s\n"%s" %s5075\n' "$REALBASH" "$WF_HOLD" "$$" > "$T/stub/node"; chmod +x "$T/stub/node"
printf 'const a = 1;\n' > "$T/b.js"; printf 'const a = 1;\nconst b = 2;\n' > "$T/o.js"; printf 'const a = 1;\nconst c = 3;\n' > "$T/t.js"
conf "$T/s5" x.js "$T/b.js" "$T/o.js" "$T/t.js"
gone() { [ -z "$(pgrep -f "^sleep $1\$")" ]; }
union "$T/s5" x.js AFM_VALIDATOR_S=1 PATH="$T/stub:$PATH"; refused "S5 a node that never returns" "$T/s5" x.js "node --check did not finish in 1 s"
wait_for 5 gone "$$5075" 2>/dev/null; check "S5 ...and what it started is gone" 'gone "$$5075"'
union "$T/s5" x.js; eq "S5 the real node still accepts it" "$RC" 0
mkdir -p "$T/stubsh"; cp "$T/stub/node" "$T/stubsh/bash"
printf 'a() { :; }\n' > "$T/b.sh"; { cat "$T/b.sh"; echo 'b() { :; }'; } > "$T/o.sh"; { cat "$T/b.sh"; echo 'c() { :; }'; } > "$T/t.sh"
conf "$T/s5b" x.sh "$T/b.sh" "$T/o.sh" "$T/t.sh"
union "$T/s5b" x.sh AFM_VALIDATOR_S=1 PATH="$T/stubsh:$PATH"; refused "S5 a bash that never returns" "$T/s5b" x.sh "bash -n did not finish in 1 s"

# ── S6: the child, from inside. The tool is loaded as a module. ─────────────
cat > "$T/s6.py" <<'PY'
import importlib.util, os, signal, sys
sys.dont_write_bytecode = True
spec = importlib.util.spec_from_file_location("u", sys.argv[1])
u = importlib.util.module_from_spec(spec)
spec.loader.exec_module(u)
def show(name, fn):
    try:
        print("%s=%s" % (name, u._bounded(fn, "sql")))
    except RuntimeError as e:
        print("%s=norun %s" % (name, e))
show("uid", lambda: "%d %d %s" % (os.getuid(), os.geteuid(), os.getgroups()))
show("pass", lambda: None)
show("killed", lambda: os.kill(os.getpid(), signal.SIGKILL))
show("silent", lambda: os._exit(0))
show("late", lambda: os._exit(3))
def write():
    with open(os.path.join(sys.argv[2], "w"), "w") as fh:
        fh.write("x")
show("file", write)
try:
    os.waitpid(-1, os.WNOHANG)
    print("child=left")
except ChildProcessError:
    print("child=none")
if os.getuid() == 0:
    u.pwd.getpwnam = lambda n: (_ for _ in ()).throw(KeyError(n))
    show("nodrop", lambda: None)
PY
mkdir -p "$T/w"; chmod 777 "$T/w" "$T"
timeout "$WAIT" python3 -I "$T/s6.py" "$PY" "$T/w" > "$T/s6.out" 2>"$T/s6.err"; eq "S6 the module ran ($(tail -1 "$T/s6.err"))" "$?" 0
val() { sed -n "s/^$1=//p" "$T/s6.out"; }
if [ "$(id -u)" = 0 ]; then
  eq "S6 the child is nobody, with no group" "$(val uid)" "$(id -u nobody) $(id -u nobody) []"
  check "S6 a user drop that fails is could-not-run [$(val nodrop)]" '[[ "$(val nodrop)" == "norun "*nobody* ]]'
else
  echo "SKIP: S6 not root, so the user drop does not run"
fi
eq "S6 a child that says ok is the only pass" "$(val pass)" None
for c in killed silent late file; do check "S6 $c is a refusal [$(val $c)]" '[ -n "$(val '$c')" ] && [ "$(val '$c')" != None ]'; done
eq "S6 no byte was written" "$(cat "$T/w/w" 2>/dev/null)" ""
eq "S6 every child is reaped" "$(val child)" none

# ── S7 ──────────────────────────────────────────────────────────────────────
b() { env "$@" python3 -I -c 'import importlib.util,sys
sys.dont_write_bytecode = True
s=importlib.util.spec_from_file_location("u",sys.argv[1]); u=importlib.util.module_from_spec(s); s.loader.exec_module(u); print(*u.bounds())' "$PY"; }
eq "S7 the defaults" "$(b A=1)" "10 512"
eq "S7 set" "$(b AFM_VALIDATOR_S=3 AFM_VALIDATOR_MB=256)" "3 256"
eq "S7 junk is the default" "$(b AFM_VALIDATOR_S=0 AFM_VALIDATOR_MB=x)" "10 512"
eq "S7 the seeded rows" "$(python3 -I -c 'import sqlite3,sys
c=sqlite3.connect(":memory:"); c.executescript(open(sys.argv[1]).read())
print(*["%s=%s" % r for r in c.execute("SELECT key,value FROM settings WHERE key LIKE \"archie.fm.validator%\" ORDER BY key")])' "$T/real.sql")" \
  "archie.fm.validator_mb=512 archie.fm.validator_s=10"

pkill -f "^sleep $$5075\$"   # only a red run leaves one
echo "archie-fm-validator-bounds: $PASS passed, $FAIL failed"
[ "$FAIL" = 0 ]
