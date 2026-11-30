#!/bin/bash
# tests/git-identity-one.bh-9211-test.sh — BH-9211: ONE fleet commit identity,
# read from ONE row (HARNESS_GIT_NAME / HARNESS_GIT_EMAIL, bin/lib/deployment.sh,
# env/global.env). A pool whose global git config said `Cromford CI
# <harness@cromford.ci>` beat the row, and Vercel refused every deploy of
# its commits; a dozen scripts also carried their own default identity.
#
#   R1  gi_resolve gives the row over a global config that says otherwise
#   R2  no env override, empty HOME: operator|operator@example.com; an env row wins
#   R3  an empty row: gi_check rc 3 (the push is refused, never clean)
#   P1  the fly/builder-runner.sh identity block (lifted between its markers)
#       writes the row over a preset global and prints the `->` line; a second
#       run prints nothing
#   F1  gi_git commits as the row over a bad global and a set MC_GIT_EMAIL
#   F2  the REAL sr_apply (schema-restamp) and sp_replay (stale-parent) commit
#       as the row (sr_apply: both halves; sp_replay: the committer)
#   F3  the REAL bin/lane-checkpoint.sh with git-identity.sh gone from its tree:
#       the commit does not land and nothing is pushed
#   G1  the grep gate on a synthetic tree: every decision-rule case, each verdict
#   G2  the grep gate on the real bin/ + fly/: 0 violations
#   A1  catalog/git-identity-allow.tsv: 4 columns, class scratch|exception,
#       reason non-empty
#   A2  every allow row still matches a line in its file (no stale row)
#   A3  a row naming a file with no such line is reported stale
#
# No network. Every git config write goes to a scratch GIT_CONFIG_GLOBAL.
#   HARNESS_TEST_SANDBOX=1 bash tests/git-identity-one.bh-9211-test.sh  (exit 0 = pass)
set -uo pipefail
. "$(dirname "$0")/lib/scratch.sh" || exit 1
DIR=$(cd "$(dirname "$0")/.." && pwd)
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); }
bad() { FAIL=$((FAIL+1)); echo "FAIL: $1"; }
command -v python3 >/dev/null || { echo "FAIL: python3 missing (the gate needs it)"; exit 1; }

unset GIT_AUTHOR_NAME GIT_AUTHOR_EMAIL GIT_COMMITTER_NAME GIT_COMMITTER_EMAIL MC_GIT_NAME MC_GIT_EMAIL \
      HARNESS_GIT_NAME HARNESS_GIT_EMAIL HARNESS_DEPLOYMENT_FILE
export HOME="$T/home"; mkdir -p "$HOME"
export GIT_CONFIG_GLOBAL="$T/gitconfig" GIT_CONFIG_NOSYSTEM=1
BADN="Cromford CI"; BADE="harness@cromford.ci"
setglobal() { : > "$GIT_CONFIG_GLOBAL"; [ -n "$1" ] && git config --global user.name "$1"; [ -n "$2" ] && git config --global user.email "$2"; return 0; }
ROW_N=operator; ROW_E=operator@example.com

# The scratch tree: the libs under test and what they source, nothing else.
H="$T/h"; mkdir -p "$H"
for s in bin/lib/git-identity.sh bin/lib/schema-restamp.sh bin/lib/stale-parent.sh bin/lane-checkpoint.sh; do
  scratch_install_closure "$s" "$H" >/dev/null || { echo "FAIL: cannot install the closure of $s"; exit 1; }
done

# in_lib <cmd...> — a fresh bash that sources the scratch git-identity.sh.
in_lib() { bash -c '. "$0/bin/lib/git-identity.sh" || exit 9; '"$*" "$H"; }

echo "== R. gi_resolve reads the row only =="
setglobal "$BADN" "$BADE"
R="$T/r"; git init -q "$R"; git -C "$R" config user.email local@poison.test
OUT=$(cd "$R" && HARNESS_GIT_NAME=$ROW_N HARNESS_GIT_EMAIL=$ROW_E in_lib 'gi_resolve; printf "%s|%s" "$GI_NAME" "$GI_EMAIL"')
[ "$OUT" = "$ROW_N|$ROW_E" ] && ok || bad "R1: a global '$BADN <$BADE>' must lose to the row (got $OUT)"
OUT=$(env -i PATH="$PATH" HOME="$T/empty" GIT_CONFIG_GLOBAL="$GIT_CONFIG_GLOBAL" bash -c '. "$0/bin/lib/git-identity.sh" || exit 9; gi_resolve; printf "%s|%s" "$GI_NAME" "$GI_EMAIL"' "$H")
[ "$OUT" = "operator|operator@example.com" ] && ok || bad "R2: no env override must give the owner's row operator|operator@example.com (got $OUT)"
OUT=$(HARNESS_GIT_NAME="Row Fixture" HARNESS_GIT_EMAIL=row@fixture.test in_lib 'gi_resolve; printf "%s|%s" "$GI_NAME" "$GI_EMAIL"')
[ "$OUT" = "Row Fixture|row@fixture.test" ] && ok || bad "R2: an env row must win (got $OUT)"
# A lane that loads env/global.env AFTER it sourced the lib still gets that row.
OUT=$(in_lib 'HARNESS_GIT_EMAIL=late@fixture.test; gi_resolve; printf "%s" "$GI_EMAIL"')
[ "$OUT" = "late@fixture.test" ] && ok || bad "R2: a row set after the source must be read at call time (got $OUT)"
G="$T/g3"; git init -q "$G"; git -C "$G" -c user.name=a -c user.email=a@a.test commit -q --allow-empty -m base
B3=$(git -C "$G" rev-parse HEAD); git -C "$G" -c user.name=a -c user.email=a@a.test commit -q --allow-empty -m top
# deployment.sh fills an EMPTY env value with the default (`:=`), so an empty
# row is one emptied after the source (an env file that blanks it).
in_lib "HARNESS_GIT_EMAIL=; gi_check '$G' '$B3' >/dev/null"; RC=$?
[ "$RC" = 3 ] && ok || bad "R3: an empty row must make gi_check rc 3 (got rc $RC)"

echo "== P. the pool writes the row into global config =="
BLK=$(awk 'index($0,"# >>> git identity (BH-9211)"){f=1;next} index($0,"# <<< git identity (BH-9211)"){exit} f' "$DIR/fly/builder-runner.sh")
[ -n "$BLK" ] && grep -q gi_force_global <<<"$BLK" && ok || bad "P1: fly/builder-runner.sh has no git identity block calling gi_force_global"
setglobal "$BADN" "$BADE"
OUT=$(HARNESS="$H" bash -c "$BLK" 2>&1)
[ "$(git config --global user.name)|$(git config --global user.email)" = "$ROW_N|$ROW_E" ] && ok \
  || bad "P1: a preset global must read back as the row (got $(git config --global user.name)|$(git config --global user.email))"
[ "$OUT" = "git identity: $BADN <$BADE> -> $ROW_N <$ROW_E>" ] && ok || bad "P1: the change line is missing or wrong (got: $OUT)"
OUT=$(HARNESS="$H" bash -c "$BLK" 2>&1)
[ -z "$OUT" ] && ok || bad "P1: a second run must print nothing (got: $OUT)"
setglobal "" ""
OUT=$(HARNESS="$H" bash -c "$BLK" 2>&1)
[ "$(git config --global user.email)" = "$ROW_E" ] && [ "$OUT" = "git identity: <unset> <unset> -> $ROW_N <$ROW_E>" ] && ok \
  || bad "P1: an unset global must be set to the row (got: $OUT)"
OUT=$(HARNESS="$T/nolib" bash -c "$BLK" 2>&1)
grep -q 'builder-runner: no .*git-identity.sh — commit identity not pinned' <<<"$OUT" && ok || bad "P1: a missing lib must say so (got: $OUT)"
setglobal "$BADN" "$BADE"
OUT=$(in_lib 'HARNESS_GIT_NAME=; HARNESS_GIT_EMAIL=; gi_force_global' 2>&1); RC=$?
[ "$RC" = 1 ] && [ "$(git config --global user.email)" = "$BADE" ] && grep -q 'row is empty' <<<"$OUT" && ok \
  || bad "P1: an empty row must write nothing and say so (rc $RC: $OUT)"

echo "== F. the commit sites commit as the row =="
setglobal "$BADN" "$BADE"
F="$T/f1"; git init -q "$F"
MC_GIT_NAME=x MC_GIT_EMAIL=x@y in_lib "gi_git -C '$F' commit -q --allow-empty -m x"
OUT=$(git -C "$F" log -1 --format='%an <%ae> | %cn <%ce>')
[ "$OUT" = "$ROW_N <$ROW_E> | $ROW_N <$ROW_E>" ] && ok || bad "F1: gi_git must commit as the row (got $OUT)"

# F2a: the real sr_apply. Main has a newer stamp than the PR's fragment.
SR="$T/sr"; SD=worker/jobs/schema.d
srg() { git -C "$SR" -c user.name=seed -c user.email=seed@fixture.test "$@"; }
mkdir -p "$SR/$SD"; git init -q -b main "$SR"
printf 'CREATE TABLE z (id INTEGER);\n' > "$SR/$SD/202610140000-bh-0-z.sql"; srg add -A; srg commit -qm base
srg checkout -qb pr
printf 'CREATE TABLE b (id INTEGER);\n' > "$SR/$SD/202610142106-bh-2-b.sql"; srg add -A; srg commit -qm pr
srg checkout -q main
printf 'CREATE TABLE a (id INTEGER);\n' > "$SR/$SD/202610150259-bh-1-a.sql"; srg add -A; srg commit -qm main-a
srg checkout -q pr
PRE=$(git -C "$SR" rev-parse HEAD)
OUT=$(SR_NOW_EPOCH=$(date -u -d '2026-10-15 09:00' +%s) bash -c '. "$0/bin/lib/schema-restamp.sh" || exit 9; sr_apply "$1" main' "$H" "$SR" 2>&1); RC=$?
[ "$RC" = 0 ] && [ "$(git -C "$SR" rev-parse HEAD)" != "$PRE" ] && ok || bad "F2: sr_apply did not commit (rc $RC: $OUT)"
OUT=$(git -C "$SR" log -1 --format='%an <%ae> | %cn <%ce>')
[ "$OUT" = "$ROW_N <$ROW_E> | $ROW_N <$ROW_E>" ] && ok || bad "F2: the sr_apply commit must be the row (got $OUT)"

# F2b: the real sp_replay. A child of a parent, replayed onto main.
SP="$T/sp"; spg() { git -C "$SP" -c user.name=child -c user.email=child@fixture.test "$@"; }
git init -q -b main "$SP"; echo base > "$SP/a"; spg add -A; spg commit -qm base
FORK=$(git -C "$SP" rev-parse HEAD)
spg checkout -qb child; echo c > "$SP/c"; spg add -A; spg commit -qm child-work
CH=$(git -C "$SP" rev-parse HEAD)
spg checkout -q main; echo m > "$SP/m"; spg add -A; spg commit -qm main-work
MC_GIT_NAME=x MC_GIT_EMAIL=x@y bash -c '. "$0/bin/lib/stale-parent.sh" || exit 9; sp_replay "$1" main "$2" "$3"' "$H" "$SP" "$FORK" "$CH" >/dev/null 2>&1; RC=$?
OUT=$(git -C "$SP" log -1 --format='%an <%ae> | %cn <%ce>')
[ "$RC" = 0 ] && [ "$OUT" = "child <child@fixture.test> | $ROW_N <$ROW_E>" ] && ok \
  || bad "F2: sp_replay must keep the author and commit as the row (rc $RC, got $OUT)"

# F3: the real lane-checkpoint.sh with git-identity.sh gone from its tree.
LH="$T/lh"; mkdir -p "$LH/logs" "$LH/flags"
scratch_install_closure bin/lane-checkpoint.sh "$LH" >/dev/null || { echo "FAIL: cannot install lane-checkpoint's closure"; exit 1; }
. "$DIR/tests/lib/hold-fixture.sh" || exit 1
hold_fixture_gh "$T/ghbin" || exit 1
printf 'project-5 example-org/project-5 - - 2 box-ts\n' > "$T/fleet.conf"
ckfix() { # ckfix <n> — WT/ORIGIN/BUILD: a ticket branch with one dirty file
  ORIGIN="$T/o$1.git"; WT="$T/wt$1"; BUILD="$T/b$1"; mkdir -p "$BUILD"
  printf '{"project":"project-5","ticket_id":"7","key":"TK-1"}\n' > "$BUILD/job.json"
  git init --bare -q "$ORIGIN"; git init -q -b main "$WT"
  echo base > "$WT/base.txt"; git -C "$WT" add -A; git -C "$WT" -c user.name=s -c user.email=s@s.test commit -qm base
  git -C "$WT" remote add origin "$ORIGIN"; git -C "$WT" push -q -u origin main 2>/dev/null
  git -C "$WT" checkout -qb ticket/TK-1; echo work > "$WT/work.txt"
}
ck() { PATH="$T/ghbin:$PATH" FLEET_CONF="$T/fleet.conf" CHECKPOINTS=1 HARNESS="$LH" bash "$LH/bin/lane-checkpoint.sh" "$BUILD" "$WT" ticket/TK-1 execute 2>&1; }
setglobal "$BADN" "$BADE"
ckfix 1; OUT=$(ck); RC=$?
ID=$(git -C "$ORIGIN" log -1 --format='%an <%ae> | %cn <%ce>' ticket/TK-1 2>/dev/null)
[ "$RC" = 0 ] && [ "$ID" = "$ROW_N <$ROW_E> | $ROW_N <$ROW_E>" ] && ok \
  || bad "F3: with the lib, the pushed checkpoint must be the row (rc $RC, got '$ID': $OUT)"
mv "$LH/bin/lib/git-identity.sh" "$T/gi-away"
ckfix 2; PRE=$(git -C "$WT" rev-parse HEAD); OUT=$(ck); RC=$?
[ "$RC" != 0 ] && [ "$(git -C "$WT" rev-parse HEAD)" = "$PRE" ] && ! git -C "$ORIGIN" rev-parse -q --verify ticket/TK-1 >/dev/null \
  && ok || bad "F3: with no identity lib the checkpoint must not commit or push (rc $RC: $OUT)"
mv "$T/gi-away" "$LH/bin/lib/git-identity.sh"

echo "== G. the grep gate =="
# gate <root> <allow-file> — every commit-identity value in bin/ and fly/ shell
# must be exactly $GI_NAME, $GI_EMAIL, $HARNESS_GIT_NAME or $HARNESS_GIT_EMAIL.
# Out: `VIOLATION <path>:<n>: <line>` and `STALE <path> <fragment>`. rc 0 clean.
gate() {
  python3 -I - "$1" "$2" <<'PY'
import os, re, sys
root, allowf = sys.argv[1], sys.argv[2]
allow = []
bad = []
for n, l in enumerate(open(allowf, encoding='utf-8'), 1):
    if l.startswith('#') or not l.strip():
        continue
    c = l.rstrip('\n').split('\t')
    if len(c) != 4 or not c[0] or not c[1] or c[2] not in ('scratch', 'exception') or not c[3].strip():
        bad.append(f'BADROW {allowf}:{n}: {l.rstrip()}'); continue
    allow.append([c[0], c[1], False])
OK = {'GI_NAME', 'GI_EMAIL', 'HARNESS_GIT_NAME', 'HARNESS_GIT_EMAIL'}
OKV = {f'${v}' for v in OK} | {'${%s}' % v for v in OK}
ASSIGN = re.compile(r'(?:(?<![A-Za-z0-9_.])user\.(?:name|email)|(?<![A-Za-z0-9_])GIT_(?:AUTHOR|COMMITTER)_(?:NAME|EMAIL))=')
CONFIG = re.compile(r'\bconfig((?:\s+--?[A-Za-z][\w-]*)*)\s+user\.(?:name|email)(?=\s|$)')
ECHO = re.compile(r'\b(?:echo|printf)\s+"(?:[^"\\]|\\.)*"')
def word(s):
    s = s.lstrip()
    if not s or s[0] in '>|;&)':
        return None
    if s[0] in '"\'':
        q = s[0]; j = s.find(q, 1)
        return s[1:j] if j > 0 else s[1:]
    m = re.match(r'[^\s"\';)|&]+', s)
    return m.group(0) if m else None
def shell(p):
    if p.endswith('.sh'):
        return True
    if '.' in os.path.basename(p):
        return False
    try:
        with open(p, 'rb') as f:
            first = f.readline()
    except OSError:
        return False
    return first.startswith(b'#!') and (b'bash' in first or b'/sh' in first)
for top in ('bin', 'fly'):
    for d, _, fs in os.walk(os.path.join(root, top)):
        for f in sorted(fs):
            p = os.path.join(d, f); rel = os.path.relpath(p, root)
            if rel == 'bin/lib/git-identity.sh' or not shell(p):
                continue
            for n, line in enumerate(open(p, encoding='utf-8', errors='replace'), 1):
                if line.lstrip().startswith('#'):
                    continue
                hit = [a for a in allow if a[0] == rel and a[1] in line]
                if hit:
                    for a in hit: a[2] = True
                    continue
                code = ECHO.sub('""', line)
                vals = [word(code[m.end():]) or '' for m in ASSIGN.finditer(code)]
                for m in CONFIG.finditer(code):
                    v = word(code[m.end():])
                    if v is not None:
                        vals.append(v)
                if any(v not in OKV for v in vals):
                    bad.append(f'VIOLATION {rel}:{n}: {line.strip()}')
for a in allow:
    if not a[2]:
        bad.append(f'STALE {a[0]} {a[1]}')
print('\n'.join(bad)) if bad else None
sys.exit(1 if bad else 0)
PY
}

# G1: the synthetic tree, one file per case.
S="$T/syn"; mkdir -p "$S/bin/lib" "$S/fly"
mkcase() { printf '#!/bin/bash\n%s\n' "$2" > "$S/bin/$1.sh"; }
mkcase bad-literal      'git -c user.name=x -c user.email=harness@box commit -qm x'
mkcase bad-override     'git -c user.name="$GI_NAME" -c user.email="${MC_GIT_EMAIL:-$HARNESS_GIT_EMAIL}" commit'
mkcase bad-rowdefault   'git -c user.email=${HARNESS_GIT_EMAIL:-x@y} commit'
mkcase bad-envform      'GIT_AUTHOR_EMAIL="${GIT_AUTHOR_EMAIL:-harness@users.noreply.github.com}" git commit-tree t'
mkcase bad-configform   'git -C "$WT" config user.email migration-lane@harness.invalid'
mkcase bad-othervar     'git -c "user.email=$HARNESS_BOT_GIT_EMAIL" commit'
mkcase bad-name-only    'git -c user.name=impact-learn -c user.email="$GI_EMAIL" commit'
mkcase ok-gi            'git -c user.name="$GI_NAME" -c user.email="$GI_EMAIL" commit'
mkcase ok-row           'git -c "user.name=$HARNESS_GIT_NAME" -c "user.email=$HARNESS_GIT_EMAIL" commit'
mkcase ok-comment       '  # a -c user.email=nobody@x line in a comment'
mkcase ok-scratch       'git -c user.email=gate@harness -c user.name=gate commit -qm snap'
mkcase ok-read          'git config --global user.email >/dev/null 2>&1 || true'
mkcase ok-echo          'echo "hint: git config --global user.name ${HARNESS_GIT_NAME:-<name>}"'
mkcase ok-envrow        'gienv=(GIT_AUTHOR_NAME="$GI_NAME" GIT_AUTHOR_EMAIL="$GI_EMAIL")'
mkcase ok-suffixvar     'GIT_AUTHOR_EMAIL_SHARE="${SHARE_GIT_EMAIL:-operator@example.com}"'
printf 'git -c user.email=literal@x commit\n' > "$S/bin/notes.md"
printf '#!/bin/bash\ngit -c user.email=pool@x commit\n' > "$S/fly/pool-runner"
printf 'bin/ok-scratch.sh\tuser.email=gate@harness\tscratch\ta temp tree\n' > "$S/allow.tsv"
OUT=$(gate "$S" "$S/allow.tsv"); RC=$?
[ "$RC" = 1 ] && ok || bad "G1: the synthetic tree must fail the gate (rc $RC)"
for c in bad-literal bad-override bad-rowdefault bad-envform bad-configform bad-othervar bad-name-only; do
  [[ $OUT == *"VIOLATION bin/$c.sh:2:"* ]] && ok || bad "G1: $c must be a violation (got: $OUT)"
done
[[ $OUT == *"VIOLATION fly/pool-runner:2:"* ]] && ok || bad "G1: an extensionless bash file under fly/ is scanned (got: $OUT)"
for c in ok-gi ok-row ok-comment ok-scratch ok-read ok-echo ok-envrow ok-suffixvar; do
  [[ $OUT != *"bin/$c.sh"* ]] && ok || bad "G1: $c must pass (got: $OUT)"
done
[[ $OUT != *notes.md* ]] && ok || bad "G1: a .md file is not scanned (got: $OUT)"
[ "$(grep -c . <<<"$OUT")" = 8 ] && ok || bad "G1: exactly the 8 bad lines are reported (got: $OUT)"

# G2: the real tree.
OUT=$(gate "$DIR" "$DIR/catalog/git-identity-allow.tsv"); RC=$?
[ "$RC" = 0 ] && ok || bad "G2: bin/ + fly/ must carry no commit identity but the row (rc $RC):
$OUT"

echo "== A. the allowlist =="
AL="$DIR/catalog/git-identity-allow.tsv"
[ -s "$AL" ] && ok || bad "A1: catalog/git-identity-allow.tsv is missing"
OUT=$(awk -F'\t' '!/^#/ && NF { if (NF != 4 || ($3 != "scratch" && $3 != "exception") || $4 !~ /[^ ]/) print FILENAME ":" NR ": " $0 }' "$AL")
[ -z "$OUT" ] && ok || bad "A1: malformed allow rows: $OUT"
NR_ROWS=$(grep -vc '^#' "$AL")
[ "$NR_ROWS" -ge 1 ] && ok || bad "A1: the allowlist holds no row"
OUT=$(gate "$DIR" "$AL" | grep '^STALE ')
[ -z "$OUT" ] && ok || bad "A2: stale allow rows: $OUT"
cp "$AL" "$T/allow-stale.tsv"
printf 'bin/lander.sh\tuser.email=never@there\tscratch\ta row with no line\n' >> "$T/allow-stale.tsv"
OUT=$(gate "$DIR" "$T/allow-stale.tsv"); RC=$?
[ "$RC" = 1 ] && [[ $OUT == *"STALE bin/lander.sh user.email=never@there"* ]] && ok || bad "A3: a row with no matching line must be STALE (rc $RC: $OUT)"
printf 'bin/x.sh\tfrag\tmaybe\treason\n' > "$T/allow-bad.tsv"
OUT=$(gate "$S" "$T/allow-bad.tsv")
[[ $OUT == *"BADROW"* ]] && ok || bad "A1: a row with an unknown class must be BADROW (got: $OUT)"

echo
echo "PASS=$PASS FAIL=$FAIL"
[ "$FAIL" -eq 0 ]
