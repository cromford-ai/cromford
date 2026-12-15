#!/bin/bash
# bin/suite-break-sample.sh — the break-it sample of the shell suites (#10689,
# slice C2). For a seeded sample of tests/*.sh it breaks the bin/ file each
# suite runs, runs the suite, and records whether the suite fails. A suite that
# passes with its code broken does not test that code.
#
# Usage:
#   bin/suite-break-sample.sh pick  [--root <repo>] [--seed <s>] [--project <p>]
#   bin/suite-break-sample.sh run   --out <tsv> [--root <repo>] [--seed <s>] [--project <p>]
#   bin/suite-break-sample.sh table --in <tsv>  [--root <repo>] [--seed <s>] [--project <p>]
#
# pick   The sample, TSV `suite<TAB>subject<TAB>break`, in rank order. The
#        population is every tests/*.sh at HEAD of --root MINUS each suite the
#        C1 pin inventory lists (column 1 of `source-pin-inventory.sh scan
#        --root <root>`, exact match): N files. A source-text pin runs no code,
#        so no break applies to it. Each file is ranked by sha256("<seed>
#        <path>"). The walk keeps a suite only when it has a subject (below)
#        and stops at ceil(N * pct / 100) suites. One stderr line names N, the
#        pins excluded, the sample size and the files walked past.
#        If the inventory is missing or exits non-zero, pick prints
#        `could-not-run why=pin-inventory` and exits 1 with no stdout; it never
#        samples the whole tree instead. The inventory is the script beside
#        this one; the env SUITE_BREAK_PIN_INVENTORY (a path to a command,
#        a test seam, not a knob) replaces it.
# run    For each picked suite with no row in --out: write the break into a
#        snapshot of HEAD, run the suite, and (when it failed) run it again
#        unbroken as the baseline. Appends one row per suite:
#        `suite subject break result broken_rc baseline_rc seconds` (`-` = not
#        run). A second run with the same --out skips the rows present. It
#        stops starting suites after SUITE_BREAK_BUDGET_S seconds and prints
#        `suite-break-sample: incomplete: <k> of <n> not run`.
# table  The markdown table `| suite | break | result |` in rank order, the
#        `Passes with the code broken:` list, and one summary line.
#
# The subject ("the code under test"): on a code line (not blank, not a `#`
# comment), a path bin/<...> that the suite RUNS. The path is literal or after
# $DIR/ $ROOT/ $H/ $HARNESS/ $REPO/ or any ${X}/. The line runs it when a verb
# (bash sh python python3 node exec source . cp install scratch_install_closure)
# stands right before it, or the path is in command position. `S="$DIR/bin/x"`
# binds S for one level: a later run of "$S" or "${S}" names bin/x. The path
# must be a file at HEAD and breakable. A subject whose stem equals the suite
# stem wins; else the first by line order. A suite with no subject is passed
# over.
# The break: bin/lib/*.sh is emptied (`return 0 2>/dev/null || exit 0`); any
# other *.sh or extension-less bash script, *.py, *.js and *.mjs becomes an
# exit-0 stub. The file mode is kept.
#
# Isolation: run never touches the caller's checkout. It archives HEAD of
# --root into its own mktemp dir as a one-commit repo (origin/main = HEAD), and
# runs each suite there with HARNESS_TEST_SANDBOX=1, a clean env, </dev/null
# and `timeout SUITE_BREAK_TIMEOUT_S`. As root every suite runs as nobody
# through setpriv; it never runs a suite as root. Between runs the snapshot is
# restored with git checkout and git clean. The temp dir is removed on exit.
#
# Result: fails-as-expected (broken rc not 0, 124..127 or 137, baseline 0),
# passes-broken (broken rc 0), baseline-red (baseline not 0), timeout (rc 124
# on either run), could-not-run (rc 125..127 on either run, rc 137 that is not
# the timeout's kill, e.g. an OOM kill, or the break could not be written).
#
# KNOBS (catalog/lanes.d/_lib.suite-break-sample.knobs.d/). With --project the
# settings rows lib.suite-break-sample[.<project>].<lower> are applied first
# through lib_env_apply (bin/lib/lane-gate.sh). Out of range is rc 2, never
# clamped.
#   SUITE_BREAK_SAMPLE_PCT       1..100     default 5
#   SUITE_BREAK_TIMEOUT_S        1..1800    default 120
#   SUITE_BREAK_BUDGET_S         10..7200   default 540
#   SUITE_BREAK_TABLE_MAX_BYTES  1000..400000 default 60000
# SUITE_BREAK_RUN_AS (default nobody) is the user a root run switches to; uid 0
# is refused. --seed (default BH-10689) is an identifier, not a limit.
#
# Exit: pick 0 / 2 usage or knob / 3 short sample (fewer suites with a subject
# than the size) / 1 could-not-run. run 0 (also with an incomplete line) / 1
# `could-not-run why=<slug>` (no-nobody, run-as-root, no-setpriv, snapshot,
# no-git-head, restore) / 2. table 0 / 3 a picked suite has no row (rows still
# printed, no summary) / 4 over SUITE_BREAK_TABLE_MAX_BYTES (nothing printed) /
# 1 / 2.
set -uo pipefail

# Code fallbacks. Each names its settings row lib.suite-break-sample.<lower>.
SUITE_BREAK_SAMPLE_PCT_DEFAULT=5           # lib.suite-break-sample.suite_break_sample_pct
SUITE_BREAK_TIMEOUT_S_DEFAULT=120          # lib.suite-break-sample.suite_break_timeout_s
SUITE_BREAK_BUDGET_S_DEFAULT=540           # lib.suite-break-sample.suite_break_budget_s
SUITE_BREAK_TABLE_MAX_BYTES_DEFAULT=60000  # lib.suite-break-sample.suite_break_table_max_bytes
SBS_SEED_DEFAULT=BH-10689

sbs_err() { echo "suite-break-sample: $*" >&2; }
usage() { sed -n '7,10p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//' >&2; exit 2; }

# sbs_classify <broken_rc|-> <baseline_rc|-> — one result word.
sbs_classify() {
  local b="$1" base="$2"
  [ "$b" = - ] && { echo could-not-run; return; }
  if [ "$b" = 124 ] || [ "$base" = 124 ]; then echo timeout; return; fi
  # 137 here is a SIGKILL that was not the timeout's (exec_suite maps that to
  # 124), e.g. an OOM kill: the suite did not fail, it was stopped.
  case "$b" in 125|126|127|137) echo could-not-run; return ;; esac
  case "$base" in 125|126|127|137) echo could-not-run; return ;; esac
  if [ "$b" = 0 ]; then echo passes-broken
  elif [ "$base" = 0 ]; then echo fails-as-expected
  else echo baseline-red; fi
}

# The pick, in one python process over `git ls-tree` and `git cat-file
# --batch` of HEAD. argv: root seed pct.
SBS_PICK_PY='
import hashlib, os, re, subprocess, sys
root, seed, pct, pins_path = sys.argv[1], sys.argv[2], int(sys.argv[3]), sys.argv[4]
pins = set()
with open(pins_path, encoding="utf-8", errors="surrogateescape") as f:
    for row in f:
        col = row.rstrip("\r\n").split("\t", 1)[0].strip("\r")
        if col:
            pins.add(col)
ls = subprocess.run(["git", "-C", root, "ls-tree", "-r", "-z", "--full-tree", "HEAD"], capture_output=True)
if ls.returncode != 0:
    print("suite-break-sample: could-not-run why=no-git-head (git ls-tree HEAD failed in %s)" % root, file=sys.stderr)
    sys.exit(1)
blobs = {}
for ent in ls.stdout.split(b"\0"):
    if not ent:
        continue
    meta, path = ent.split(b"\t", 1)
    mode, typ, sha = meta.split()
    if typ == b"blob":
        blobs[path.decode("utf-8", "surrogateescape")] = (mode.decode(), sha.decode())
allpop = sorted(p for p in blobs if re.fullmatch(r"tests/[^/]+\.sh", p))
pop = [p for p in allpop if p not in pins]
excluded = len(allpop) - len(pop)
N = len(pop)
size = (N * pct + 99) // 100
cat = subprocess.Popen(["git", "-C", root, "cat-file", "--batch"], stdin=subprocess.PIPE, stdout=subprocess.PIPE)
def blob(path):
    cat.stdin.write((blobs[path][1] + "\n").encode()); cat.stdin.flush()
    hdr = cat.stdout.readline().split()
    n = int(hdr[2]); data = cat.stdout.read(n); cat.stdout.read(1)
    return data.decode("utf-8", "replace")

PFX = r"(?:\$(?:DIR|ROOT|H|HARNESS|REPO)/|\$\{[A-Za-z_]\w*\}/)"
PATH = r"bin/[A-Za-z0-9_./-]*[A-Za-z0-9_]"
TOK = re.compile(r"(?<![A-Za-z0-9_./$}-])(?:" + PFX + r")?(" + PATH + r")|\$(?:\{([A-Za-z_]\w*)\}|([A-Za-z_]\w*))(?![\w/])")
DECL = r"^\s*(?:(?:export|local|readonly|declare(?:\s+-\w+)?)\s+)?([A-Za-z_]\w*)="
BIND = re.compile(DECL + r"([\"\x27]?)(?:" + PFX + r")?(" + PATH + r")\2\s*(?:[;#].*)?$")
ASSIGN = re.compile(DECL)
VERB = re.compile(r"(?:^|[\s;&|(`!])(?:bash|sh|python3?|node|exec|source|\.|cp|install|scratch_install_closure)(?:\s+-{1,2}[A-Za-z][\w-]*)*\s+$")
CMDPOS = re.compile(r"(?:^\s*|[;&|(]\s*|`\s*|(?:^|\s)(?:then|do|else|if|elif|while|until|!|time|env|timeout\s+[\w.]+)\s+|(?:^|\s)[A-Za-z_]\w*=\S*\s+)$")

def quoted_or_comment(s):
    # True when the end of s is inside a quoted string or a comment.
    stack, dq, sq, i = [], False, False, 0
    while i < len(s):
        c = s[i]
        if sq:
            if c == "\x27": sq = False
        elif c == "\\": i += 1
        elif c == "\"": dq = not dq
        elif c == "\x27" and not dq: sq = True
        elif c == "$" and s[i + 1:i + 2] == "(":
            stack.append(dq); dq = False; i += 1
        elif c == ")" and stack and not dq: dq = stack.pop()
        elif c == "#" and not dq and (i == 0 or s[i - 1] in " \t;"): return True
        i += 1
    return dq or sq

def runs(before):
    if before[-1:] in ("\"", "\x27"):
        before = before[:-1]
    if quoted_or_comment(before):
        return False
    return bool(VERB.search(before) or CMDPOS.search(before))

def kind(p):
    mode = blobs[p][0]
    if mode not in ("100644", "100755"):
        return None
    if p.startswith("bin/lib/") and p.endswith(".sh"): return "lib"
    if p.endswith(".sh"): return "sh"
    if p.endswith(".py"): return "py"
    if p.endswith(".js") or p.endswith(".mjs"): return "js"
    if "." not in os.path.basename(p) and re.match(r"#!\S*(?:/|\s)(?:ba)?sh\b", blob(p).split("\n", 1)[0]): return "sh"
    return None

def suite_stem(p):
    b = re.sub(r"(?:-test)?\.sh$", "", os.path.basename(p))
    while True:
        nb = re.sub(r"\.(?:bh-\d+(?:\.\d+)*|[a-z]+\d+)$", "", b)
        if nb == b: return b
        b = nb

def subject(suite):
    binds, cands = {}, []
    for line in blob(suite).split("\n"):
        st = line.strip()
        if not st or st.startswith("#"):
            continue
        for m in TOK.finditer(line):
            p = m.group(1) or binds.get(m.group(2) or m.group(3))
            if p and p not in cands and runs(line[:m.start()]):
                cands.append(p)
        b = BIND.match(line)
        if b:
            binds[b.group(1)] = b.group(3)
        else:
            a = ASSIGN.match(line)
            if a: binds.pop(a.group(1), None)
    ok = [p for p in cands if p in blobs and not p.startswith("tests/") and kind(p)]
    if not ok:
        return None
    st = suite_stem(suite)
    for p in ok:
        if re.sub(r"\.(?:sh|py|js|mjs)$", "", os.path.basename(p)) == st:
            return p
    return ok[0]

ranked = sorted(pop, key=lambda p: (hashlib.sha256(("%s %s" % (seed, p)).encode()).hexdigest(), p))
kept, walked = 0, 0
out = sys.stdout
for s in ranked:
    if kept >= size:
        break
    p = subject(s)
    if p is None:
        walked += 1
        continue
    label = p + (": emptied (no functions)" if kind(p) == "lib" else ": exit-0 stub")
    out.write("%s\t%s\t%s\n" % (s, p, label))
    kept += 1
print("suite-break-sample: pick: population %d, excluded %d source-text pins (C1 inventory), sample size %d, walked past %d with no subject (seed %s, %d%%)" % (N, excluded, size, walked, seed, pct), file=sys.stderr)
if kept < size:
    print("suite-break-sample: short: %d of %d" % (kept, size), file=sys.stderr)
    sys.exit(3)
'

SBS_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
# sbs_pick — the sample on stdout; stderr and rc as `pick`. The C1 pin
# inventory runs first; its failure is rc 1 and no sample.
sbs_pick() {
  local inv="${SUITE_BREAK_PIN_INVENTORY:-$SBS_DIR/source-pin-inventory.sh}" irc
  if [ ! -f "$inv" ] || [ ! -x "$inv" ]; then
    sbs_err "could-not-run why=pin-inventory (no executable inventory at '$inv')"; return 1
  fi
  "$inv" scan --root "$ROOT" > "$W/pins" 2> "$W/pins.err"; irc=$?
  if [ "$irc" != 0 ]; then
    # head -c 300 trims the quoted stderr to one readable line: message shape,
    # not policy, so no knob.
    sbs_err "could-not-run why=pin-inventory ('$inv scan' rc $irc: $(head -c 300 "$W/pins.err" | tr '\n' ' '))"; return 1
  fi
  python3 -I -c "$SBS_PICK_PY" "$ROOT" "$SEED" "$PCT" "$W/pins"
}

[ "${SUITE_BREAK_SOURCE_ONLY:-}" = 1 ] && return 0 2>/dev/null

VERB_ARG="${1:-}"; [ $# -gt 0 ] && shift
case "$VERB_ARG" in pick|run|table) ;; -h|--help) usage ;; *) usage ;; esac
ROOT=""; SEED="$SBS_SEED_DEFAULT"; PROJECT=""; OUT=""; IN=""
while [ $# -gt 0 ]; do
  case "$1" in
    --root)    [ $# -ge 2 ] || usage; ROOT=$2; shift 2 ;;
    --seed)    [ $# -ge 2 ] || usage; SEED=$2; shift 2 ;;
    --project) [ $# -ge 2 ] || usage; PROJECT=$2; shift 2 ;;
    --out)     [ $# -ge 2 ] || usage; OUT=$2; shift 2 ;;
    --in)      [ $# -ge 2 ] || usage; IN=$2; shift 2 ;;
    *)         usage ;;
  esac
done
[[ "$SEED" =~ ^[A-Za-z0-9._-]{1,64}$ ]] || { sbs_err "--seed must match [A-Za-z0-9._-]{1,64}: '$SEED'"; exit 2; }
if [ -z "$ROOT" ]; then
  ROOT=$(git rev-parse --show-toplevel 2>/dev/null) || ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
fi
[ -d "$ROOT" ] || { sbs_err "--root is not a directory: '$ROOT'"; exit 2; }

if [ -n "$PROJECT" ]; then
  [[ "$PROJECT" =~ ^[A-Za-z0-9._-]{1,64}$ ]] || usage
  LG="$(dirname "${BASH_SOURCE[0]}")/lib/lane-gate.sh"
  if [ -r "$LG" ]; then
    # shellcheck source=/dev/null
    . "$LG" 2>/dev/null && command -v lib_env_apply >/dev/null 2>&1 && lib_env_apply suite-break-sample "$PROJECT" >/dev/null 2>&1
  fi
fi
# knob <NAME> <min> <max> — the value (env or fallback) in range, else rc 2.
knob() {
  local name="$1" def v
  def="${name}_DEFAULT"; v="${!name:-${!def}}"
  if [[ "$v" =~ ^[0-9]{1,9}$ ]] && [ "$((10#$v))" -ge "$2" ] && [ "$((10#$v))" -le "$3" ]; then echo "$((10#$v))"; return 0; fi
  sbs_err "$name must be a whole number in $2..$3: '$v'"; return 2
}
PCT=$(knob SUITE_BREAK_SAMPLE_PCT 1 100) || exit 2
TO=$(knob SUITE_BREAK_TIMEOUT_S 1 1800) || exit 2
BUDGET=$(knob SUITE_BREAK_BUDGET_S 10 7200) || exit 2
MAXB=$(knob SUITE_BREAK_TABLE_MAX_BYTES 1000 400000) || exit 2

W=$(mktemp -d) || { sbs_err "could-not-run why=snapshot (mktemp failed)"; exit 1; }
trap 'rm -rf "$W"' EXIT

if [ "$VERB_ARG" = pick ]; then
  sbs_pick; exit $?
fi

# The pick for run and table: the rows in $W/pick, N from its summary line.
sbs_pick > "$W/pick" 2> "$W/pick.err"; PRC=$?
case "$PRC" in 0|3) ;; *) cat "$W/pick.err" >&2; exit 1 ;; esac
N=$(sed -n 's/^suite-break-sample: pick: population \([0-9]*\),.*/\1/p' "$W/pick.err")
NPICK=$(grep -c . "$W/pick")

if [ "$VERB_ARG" = table ]; then
  [ -n "$IN" ] || usage
  [ -r "$IN" ] || { sbs_err "--in is not readable: '$IN'"; exit 2; }
  MISSING=$(awk -F'\t' 'FILENAME == ARGV[1] { have[$1] = 1; next } !($1 in have) { m++ } END { print m + 0 }' "$IN" "$W/pick")
  TABLE=$(awk -F'\t' -v total="$N" -v seed="$SEED" -v pct="$PCT" -v missing="$MISSING" '
    FILENAME == ARGV[1] { if (!($1 in res)) { res[$1] = $4; brk[$1] = $3 } ; next }
    !hdr { print "| suite | break | result |"; print "| --- | --- | --- |"; hdr = 1 }
    !($1 in res) { next }
    { n++; r = res[$1]; c[r]++; print "| " $1 " | " brk[$1] " | " r " |"
      if (r == "passes-broken") pb[++k] = "- " $1 " (" brk[$1] ")" }
    END {
      if (!hdr) { print "| suite | break | result |"; print "| --- | --- | --- |" }
      print ""
      head = (missing > 0) ? "Passes with the code broken (so far):" : "Passes with the code broken:"
      if (k == 0) print head " none"; else { print head; for (i = 1; i <= k; i++) print pb[i] }
      if (missing == 0) {
        print ""
        printf "suite-break-sample: %d sampled of %d suites (seed %s, %d%%), %d fail as expected, %d pass with the code broken, %d baseline red, %d timeout, %d could-not-run\n", n, total, seed, pct, c["fails-as-expected"], c["passes-broken"], c["baseline-red"], c["timeout"], c["could-not-run"]
      }
    }' "$IN" "$W/pick")
  BYTES=$(printf '%s\n' "$TABLE" | wc -c)
  if [ "$BYTES" -gt "$MAXB" ]; then
    sbs_err "table is $BYTES bytes, over SUITE_BREAK_TABLE_MAX_BYTES=$MAXB: nothing printed"; exit 4
  fi
  printf '%s\n' "$TABLE"
  if [ "$MISSING" -gt 0 ]; then sbs_err "incomplete: $MISSING of $NPICK not run"; exit 3; fi
  exit 0
fi

# ── run ──────────────────────────────────────────────────────────────────────
[ -n "$OUT" ] || usage
cat "$W/pick.err" >&2
cnr() { sbs_err "could-not-run why=$1${2:+ ($2)}"; exit 1; }
RUNPFX=()
if [ "$(id -u)" -eq 0 ]; then
  AS="${SUITE_BREAK_RUN_AS:-nobody}"
  RUID=$(id -u "$AS" 2>/dev/null) && RGID=$(id -g "$AS" 2>/dev/null) || cnr no-nobody "no user '$AS'"
  [ "$RUID" != 0 ] || cnr run-as-root "'$AS' is uid 0"
  command -v setpriv >/dev/null 2>&1 || cnr no-setpriv "setpriv is not installed"
  setpriv --reuid="$RUID" --regid="$RGID" --clear-groups true >/dev/null 2>&1 \
    || cnr no-setpriv "setpriv cannot switch to '$AS'"
  RUNPFX=(setpriv --reuid="$RUID" --regid="$RGID" --clear-groups)
fi
touch "$OUT" 2>/dev/null || { sbs_err "--out is not writable: '$OUT'"; exit 2; }
awk -F'\t' 'FILENAME == ARGV[1] { have[$1] = 1; next } !($1 in have)' "$OUT" "$W/pick" > "$W/todo"
NTODO=$(grep -c . "$W/todo")
if [ "$NTODO" = 0 ]; then sbs_err "run: 0 rows to write; $NPICK of $NPICK picked suites have a row"; exit 0; fi

# The snapshot: HEAD as a one-commit repo, origin/main = HEAD (a delta ratchet
# then reads an empty range instead of failing on "no base").
mkdir -p "$W/repo" "$W/home" "$W/tmp" || cnr snapshot
git -C "$ROOT" archive --format=tar HEAD | tar -x -C "$W/repo"; PS="${PIPESTATUS[*]}"
[ "$PS" = "0 0" ] || cnr snapshot "git archive HEAD failed"
sgit() { git -C "$W/repo" -c user.email=sample@harness -c user.name=sample -c commit.gpgsign=false "$@"; }
{ sgit init -q && sgit add -A && sgit commit -qm snapshot --no-verify && sgit update-ref refs/remotes/origin/main HEAD; } >/dev/null 2>&1 \
  || cnr snapshot "git init of the snapshot failed"
if [ "${#RUNPFX[@]}" -gt 0 ]; then
  chmod 711 "$W" && chown -R "$RUID:$RGID" "$W/repo" "$W/home" "$W/tmp" || cnr snapshot "chown to '$AS' failed"
fi

# as_user <cmd...> — the command as the run user, in a clean env.
as_user() {
  "${RUNPFX[@]}" env -i PATH="$PATH" HOME="$W/home" TMPDIR="$W/tmp" LANG=C.UTF-8 LC_ALL=C.UTF-8 \
    HARNESS_TEST_SANDBOX=1 "$@"
}
restore() {
  as_user git -c safe.directory='*' -C "$W/repo" checkout -q -- . >/dev/null 2>&1 \
    && as_user git -c safe.directory='*' -C "$W/repo" clean -fdxq >/dev/null 2>&1
}
# exec_suite <suite> — rc of one run; a kill after the timeout counts as 124.
# `-k 10` is the grace between timeout's TERM and its KILL. It is not policy (the
# limit is SUITE_BREAK_TIMEOUT_S, a knob); it only bounds how long a suite that
# ignores TERM keeps running, so it has no knob.
exec_suite() {
  local t0=$SECONDS rc
  find "$W/tmp" "$W/home" -mindepth 1 -delete 2>/dev/null
  (cd "$W/repo" && timeout -k 10 "$TO" "${RUNPFX[@]}" env -i PATH="$PATH" HOME="$W/home" TMPDIR="$W/tmp" \
    LANG=C.UTF-8 LC_ALL=C.UTF-8 HARNESS_TEST_SANDBOX=1 bash "$1" </dev/null >"$W/log" 2>&1); rc=$?
  [ "$rc" = 137 ] && [ $((SECONDS - t0)) -ge "$TO" ] && rc=124
  return "$rc"
}
# write_break <subject> <break label> — rc 0 when the break is written.
write_break() {
  local f="$W/repo/$1"
  [ -f "$f" ] && [ ! -L "$f" ] || return 1
  case "$2" in
    *": emptied (no functions)") printf 'return 0 2>/dev/null || exit 0\n' > "$f" ;;
    *) case "$1" in
         *.py)       printf 'import sys; sys.exit(0)\n' > "$f" ;;
         *.js|*.mjs) printf 'process.exit(0);\n' > "$f" ;;
         *)          printf '#!/bin/bash\nexit 0\n' > "$f" ;;
       esac ;;
  esac
}

START=$SECONDS; DONE=0
while IFS=$'\t' read -r suite subj label <&3; do
  if [ $((SECONDS - START)) -ge "$BUDGET" ]; then
    sbs_err "incomplete: $((NTODO - DONE)) of $NTODO not run (SUITE_BREAK_BUDGET_S=$BUDGET); run again with the same --out"
    exit 0
  fi
  t0=$SECONDS; brc=-; base=-
  if write_break "$subj" "$label"; then
    exec_suite "$suite"; brc=$?
    restore || cnr restore "git checkout/clean of the snapshot failed after $suite"
    case "$brc" in
      0|124|125|126|127|137) ;;
      *) exec_suite "$suite"; base=$?
         restore || cnr restore "git checkout/clean of the snapshot failed after $suite" ;;
    esac
  else
    restore || cnr restore "git checkout/clean of the snapshot failed after $suite"
  fi
  printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\n' "$suite" "$subj" "$label" "$(sbs_classify "$brc" "$base")" "$brc" "$base" "$((SECONDS - t0))" >> "$OUT"
  DONE=$((DONE + 1))
done 3< "$W/todo"
sbs_err "run: wrote $DONE rows; $NPICK of $NPICK picked suites have a row"
exit 0
